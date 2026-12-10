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
    /// 2023 ID.4 Pro: 77 kWh usable.
    var usableKWh: Double = 77
    /// Albuquerque ~5,300 ft => ~0.85 of sea-level air density. Feeds the trip estimator.
    var airDensityRatio: Double = 0.85

    // MARK: Live state
    private(set) var connection: ConnectionState = .idle
    private(set) var energy = EnergyModel(usableKWh: 77)
    private(set) var stats = PollStats()
    private(set) var drives: [DriveLogger.DriveFile] = []

    let catalog: PIDCatalog
    let tripEstimator: any TripEstimator = PlaceholderTripEstimator()
    let logger = DriveLogger()

    private var source: (any VehicleDataSource)?
    private var consumers: [Task<Void, Never>] = []

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["useMock": true, "loggingEnabled": true])
        useMock = d.bool(forKey: "useMock")
        loggingEnabled = d.bool(forKey: "loggingEnabled")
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
                for await st in states { self?.connection = st }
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
    }

    private func ingest(_ s: TelemetrySample) async {
        energy.ingest(s)
        if loggingEnabled { await logger.log(energy.latest) }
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
