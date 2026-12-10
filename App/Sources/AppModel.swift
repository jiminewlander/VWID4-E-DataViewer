import Foundation
import Observation
import ID4Core

@MainActor
@Observable
final class AppModel {
    // MARK: Settings (persisted)
    var useMock: Bool {
        didSet { UserDefaults.standard.set(useMock, forKey: "useMock"); Task { await restart() } }
    }
    var loggingEnabled: Bool {
        didSet { UserDefaults.standard.set(loggingEnabled, forKey: "loggingEnabled") }
    }
    /// Start the Lock Screen / CarPlay Live Activity automatically once data is streaming.
    var liveActivityAutoStart: Bool {
        didSet { UserDefaults.standard.set(liveActivityAutoStart, forKey: "liveActivityAutoStart") }
    }
    /// 2023 ID.4 Pro: 77 kWh usable.
    var usableKWh: Double = 77
    /// Albuquerque ~5,300 ft => ~0.85 of sea-level air density. Feeds the trip estimator.
    var airDensityRatio: Double = 0.85

    // MARK: Live state
    private(set) var connection: ConnectionState = .idle
    private(set) var energy = EnergyModel(usableKWh: 77)
    private(set) var stats = PollStats()
    private(set) var drives: [DriveLogger.DriveFile] = []
    /// Trip being tracked on the Live Activity (arrival SoC). nil = show range instead.
    private(set) var activeTrip: TripPlan?

    let catalog: PIDCatalog
    let tripEstimator: any TripEstimator = PlaceholderTripEstimator()
    let logger = DriveLogger()
    let liveActivity = LiveActivityController()
    private(set) var liveActivityError: String?
    private var isForeground = true

    private var source: (any VehicleDataSource)?
    private var consumers: [Task<Void, Never>] = []

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["useMock": true, "loggingEnabled": true, "liveActivityAutoStart": true])
        useMock = d.bool(forKey: "useMock")
        loggingEnabled = d.bool(forKey: "loggingEnabled")
        liveActivityAutoStart = d.bool(forKey: "liveActivityAutoStart")
        catalog = (try? PIDCatalog.bundledMEB()) ?? PIDCatalog(version: 0, vehicle: "missing", ecus: [:], pids: [])
    }

    var latest: TelemetrySample { energy.latest }

    func start() async {
        let src: any VehicleDataSource
        if useMock {
            src = MockVehicleDataSource(hz: 4, timeScale: 1)
        } else {
            let obd = OBDVehicleDataSource(catalog: catalog)
            obd.onStats = { [weak self] s in Task { @MainActor in self?.stats = s } }
            src = obd
        }
        source = src
        let samples = src.samples()
        let states = src.connectionStates()
        consumers = [
            Task { [weak self] in
                for await s in samples { await self?.ingest(s) }
            },
            Task { [weak self] in
                for await st in states { self?.connectionChanged(st) }
            },
        ]
        await src.start()
    }

    func restart() async {
        await stopSource()
        energy.resetDrive()
        await start()
    }

    func reconnect() async { await restart() }

    private func stopSource() async {
        consumers.forEach { $0.cancel() }
        consumers = []
        await source?.stop()
        source = nil
        await logger.endDrive()
        await liveActivity.end()
    }

    private func ingest(_ s: TelemetrySample) async {
        energy.ingest(s)
        activeTrip?.advance(driveDistanceMi: energy.driveDistanceMi)
        liveActivity.update(liveActivityState())
        if loggingEnabled { await logger.log(energy.latest) }
    }

    private func connectionChanged(_ st: ConnectionState) {
        let wasStreaming = isStreaming
        connection = st
        if isStreaming && !wasStreaming { liveActivity.resetDismissal() }
        liveActivity.update(liveActivityState(), force: true)
        autoStartLiveActivityIfNeeded()
    }

    var isStreaming: Bool {
        if case .streaming = connection { return true }
        return false
    }

    // MARK: Live Activity (Lock Screen, Dynamic Island, CarPlay on iOS 26)

    func scenePhaseChanged(active: Bool) {
        isForeground = active
        if active { autoStartLiveActivityIfNeeded() }
    }

    func startLiveActivity() {
        do {
            try liveActivity.start(vehicleName: "ID.4", state: liveActivityState())
            liveActivityError = nil
        } catch {
            liveActivityError = error.localizedDescription
        }
    }

    func endLiveActivity() async { await liveActivity.end() }

    /// ActivityKit only accepts new requests from the foreground, so this runs on connect and on app activation.
    private func autoStartLiveActivityIfNeeded() {
        guard liveActivityAutoStart, isForeground, isStreaming, !liveActivity.isActive,
              !liveActivity.dismissedByUser else { return }
        startLiveActivity()
    }

    func startTrip(_ plan: TripPlan) {
        var p = plan
        p.advance(driveDistanceMi: energy.driveDistanceMi)  // baseline only; progress starts at 0
        activeTrip = p
        if !liveActivity.isActive { startLiveActivity() }
        liveActivity.update(liveActivityState(), force: true)
    }

    func endTrip() {
        activeTrip = nil
        liveActivity.update(liveActivityState(), force: true)
    }

    /// Rounded so that visually identical states compare equal and don't spend an update.
    func liveActivityState() -> DriveActivityAttributes.ContentState {
        let soc = latest[.socPercent]
        let whmi = energy.rollingWhPerMi(miles: 30) ?? energy.driveWhPerMi
        var arrival: Double?, remaining: Double?, placeholder = true
        if let trip = activeTrip {
            remaining = trip.remainingMi
            if soc != nil {
                let est = tripEstimate(distanceMi: trip.remainingMi, cruiseMph: trip.cruiseMph,
                                       outsideTempF: trip.outsideTempF, headwindMph: trip.headwindMph,
                                       hvacKW: trip.hvacKW, hvacOn: trip.hvacOn)
                arrival = est.arrivalSoCPercent
                placeholder = est.isPlaceholder
            }
        }
        return .init(socPercent: soc?.rounded(), whPerMi: whmi?.rounded(),
                     rangeMi: energy.projectedRangeMi()?.rounded(), arrivalSoCPercent: arrival?.rounded(),
                     tripRemainingMi: remaining?.rounded(), connected: isStreaming, isMock: useMock,
                     placeholderModel: placeholder)
    }

    func refreshDrives() async { drives = await logger.drives() }

    func tripEstimate(distanceMi: Double, cruiseMph: Double, outsideTempF: Double,
                      headwindMph: Double, hvacKW: Double, hvacOn: Bool) -> TripEstimate {
        tripEstimator.estimate(TripInput(
            distanceMi: distanceMi, cruiseMph: cruiseMph, outsideTempF: outsideTempF,
            headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn,
            startSoCPercent: latest[.socPercent] ?? 80, usableKWh: usableKWh,
            observedWhPerMi: energy.rollingWhPerMi(miles: 30), airDensityRatio: airDensityRatio))
    }
}

/// A trip the user asked to track live. Inputs mirror the Trip screen; progress comes from
/// integrated drive distance, and survives `EnergyModel.resetDrive()` (reconnects) by tracking deltas.
struct TripPlan: Equatable, Sendable {
    var distanceMi: Double
    var cruiseMph: Double
    var outsideTempF: Double
    var headwindMph: Double
    var hvacKW: Double
    var hvacOn: Bool
    private(set) var drivenMi: Double = 0
    private var lastDriveDistanceMi: Double?

    init(distanceMi: Double, cruiseMph: Double, outsideTempF: Double, headwindMph: Double,
         hvacKW: Double, hvacOn: Bool) {
        self.distanceMi = distanceMi
        self.cruiseMph = cruiseMph
        self.outsideTempF = outsideTempF
        self.headwindMph = headwindMph
        self.hvacKW = hvacKW
        self.hvacOn = hvacOn
    }

    var remainingMi: Double { max(distanceMi - drivenMi, 0) }

    mutating func advance(driveDistanceMi d: Double) {
        defer { lastDriveDistanceMi = d }
        guard let last = lastDriveDistanceMi else { return }
        // Counter went backwards = drive was reset on reconnect; just rebase.
        if d > last { drivenMi += d - last }
    }
}
