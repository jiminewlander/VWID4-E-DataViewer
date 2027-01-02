import Foundation
import Observation
import CoreLocation
import MapKit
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
    /// Push live data to ABRP (opt-in). Needs a user token (Keychain) and a developer API key.
    var abrpEnabled: Bool {
        didSet { UserDefaults.standard.set(abrpEnabled, forKey: "abrpEnabled"); abrpSettingsChanged() }
    }
    /// Optional ABRP vehicle typecode. Empty = ABRP uses the car picked in the token's profile.
    var abrpCarModel: String {
        didSet { UserDefaults.standard.set(abrpCarModel, forKey: "abrpCarModel") }
    }
    /// kWh per 100% dash SoC (car-measured 66.7, see EnergyModel.kWhPerFullSoC). Range uses live 2AB8 when fresh.
    var usableKWh: Double = EnergyModel.kWhPerFullSoC
    /// Used for ISA pressure when there's no forecast and no GPS altitude: Albuquerque ~1,620 m.
    var fallbackElevationM: Double = 1620

    // MARK: Weather (Open-Meteo, NWS backup, cached per 0.1° cell)
    private(set) var weather: WeatherResult?
    private(set) var weatherStatus = "Weather: waiting for location"
    private var weatherRefreshing = false
    let weatherService = WeatherService(cacheFile: FileManager.default
        .urls(for: .cachesDirectory, in: .userDomainMask).first?.appendingPathComponent("weather-cache.json"))
    private let location = LocationFix()
    /// Drive-time GPS (altitude for climbs), only while the car is awake and streaming.
    private let gps = DriveGPS()
    private(set) var lastFix: GPSFix?

    // MARK: 12 V health. ATRV (CX at the OBD pin) is the real 12 V; 465D reads ~0.9 V high, shown for reference.
    private var adapterVoltWatch = OverVoltageWatch()
    /// Shareable one-row-per-drive CSV, rewritten on refreshDrives().
    private(set) var driveHistoryURL: URL?

    // MARK: Live state
    private(set) var connection: ConnectionState = .idle
    private(set) var energy = EnergyModel()
    /// Range as shown on Live and the Live Activity: smoothed + deadbanded so it doesn't twitch every poll.
    private(set) var displayRangeMi: Double?
    private var rangeSmoother = RangeSmoother()
    private(set) var stats = PollStats()
    private(set) var drives: [DriveLogger.DriveFile] = []
    /// Rolling history + drive list. Persisted to disk in real (OBD) mode only; mock gets a scratch copy.
    private(set) var book = DriveBook()
    private var bookIsPersistent = false
    private var bookDirty = false
    private var bookSavedAt = Date.distantPast
    static let bookURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("drive-book.json")
    private(set) var sessionLogs: [SessionLog.File] = []

    // MARK: Battery probe (user-started, parked; reports in Documents/battery-probes)
    private(set) var probeStatus: BatteryProbeStatus = .idle
    private(set) var probeReports: [URL] = []
    /// Built from every report in that folder, so tests from before the health screen count too.
    private(set) var batteryHealth = BatteryHealth(readings: [])
    /// `-demoBattery YES` at launch: made-up history for CI screenshots, never saved.
    let batteryHealthIsDemo = UserDefaults.standard.bool(forKey: "demoBattery")

    // MARK: Charging (sessions persisted next to the drive book; mock mode gets a scratch copy)
    private(set) var chargeBook = ChargeBook()
    private(set) var chargeTracker = ChargeTracker()
    private var chargeBookIsPersistent = false
    private var chargeBookDirty = false
    private var chargeBookSavedAt = Date.distantPast
    private var chargeModeSent = false
    static let chargeBookURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("charge-book.json")
    static let chargeActiveURL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("charge-active.json")
    /// The finished-session book needs a write (session ended, edited); the active file is handled separately.
    private var chargeSessionsDirty = false
    /// Shareable one-row-per-session CSV, rewritten on refreshDrives().
    private(set) var chargeHistoryURL: URL?
    /// Trip being tracked on the Live Activity (arrival SoC). nil = show range instead.
    private(set) var activeTrip: TripPlan?
    /// Projection snapshotted at trip start + actual SoC trace, for the trip energy chart.
    private(set) var tripTracker: TripTracker?
    /// Set when the trip was started without fresh readings from the car.
    @ObservationIgnored private var tripStart = TripStartGate(waiting: false)
    /// Ends the tracked trip once its distance is covered and the car is parked.
    @ObservationIgnored private var tripArrival = TripArrivalGate()
    /// Stops waiting once this connection has delivered charge and pack temperature.
    @ObservationIgnored private var carReadings = TripStartGate(waiting: true)
    /// Logs predictions next to the raw data, so real drives can score them.
    @ObservationIgnored private var predictions = PredictionRecorder()

    let catalog: PIDCatalog
    let tripEstimator: any TripEstimator = PhysicsTripEstimator()
    let logger = DriveLogger()
    let liveActivity = LiveActivityController()
    private(set) var liveActivityError: String?
    private var isForeground = true

    // MARK: ABRP live data (token + key override in Keychain; never logged)
    private(set) var abrpStatus = ABRPStatus()
    private(set) var abrpHasToken = false
    private(set) var abrpKeySource: ABRPKeySource = .missing
    /// Result of the last "Check what ABRP has" (Device), nil until asked.
    private(set) var abrpStoredSummary: String?
    private(set) var abrpChecking = false
    enum ABRPKeySource { case build, override, missing }
    private let abrp = ABRPUploader()
    private let keychain = KeychainStore(service: "com.jiminewlander.id4energy.abrp")
    private var abrpCadence = ABRPCadence()
    private static let abrpTokenAccount = "userToken"
    private static let abrpKeyAccount = "apiKeyOverride"
    /// Developer key baked in from Config/Local.xcconfig (ABRP_API_KEY) via Info.plist. Empty in CI builds.
    private static var buildABRPKey: String {
        let k = (Bundle.main.object(forInfoDictionaryKey: "ABRPAPIKey") as? String ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return k.hasPrefix("$(") ? "" : k
    }

    private var source: (any VehicleDataSource)?
    private var consumers: [Task<Void, Never>] = []

    init() {
        let d = UserDefaults.standard
        d.register(defaults: ["useMock": true, "loggingEnabled": true, "liveActivityAutoStart": true,
                              "abrpEnabled": false])
        useMock = d.bool(forKey: "useMock")
        abrpEnabled = d.bool(forKey: "abrpEnabled")
        abrpCarModel = d.string(forKey: "abrpCarModel") ?? ""
        loggingEnabled = d.bool(forKey: "loggingEnabled")
        liveActivityAutoStart = d.bool(forKey: "liveActivityAutoStart")
        catalog = (try? PIDCatalog.bundledMEB()) ?? PIDCatalog(version: 0, vehicle: "missing", ecus: [:], pids: [])
        gps.onFix = { [weak self] f in self?.gpsFix(f) }
        let uploader = abrp
        Task { [weak self] in
            await uploader.setStatusHandler { [weak self] s in Task { @MainActor [weak self] in self?.abrpStatus = s } }
            await uploader.setLogHandler { [weak self] line in
                Task { @MainActor [weak self] in (self?.source as? OBDVehicleDataSource)?.recordInfo(line) }
            }
            self?.abrpSettingsChanged()
        }
    }

    private func gpsFix(_ f: GPSFix) {
        lastFix = f
        (source as? OBDVehicleDataSource)?.recordGPS(f)
    }

    /// Set when the 12 V at the OBD pin (ATRV) has been above 15.5 V for 2 min.
    var voltageAlert: String? {
        guard adapterVoltWatch.alerting, let p = adapterVoltWatch.peak else { return nil }
        return "12 V above \(Fmt.num(OverVoltageWatch.threshold, 1)) V for 2+ min (peak \(String(format: "%.2f", p)) V at OBD pin)"
    }

    var latest: TelemetrySample { energy.latest }

    func start() async {
        await start(mockStartSoC: nil)
    }

    private func start(mockStartSoC: Double?) async {
        loadBook()
        let src: any VehicleDataSource
        if useMock {
            if mockStartSoC == nil, activeTrip == nil, UserDefaults.standard.bool(forKey: "demoTrip") {
                await startSimulatedTrip()   // `-demoTrip YES` at launch (CI screenshots)
                return
            }
            src = MockVehicleDataSource(hz: 4, timeScale: 1, startSoCPercent: mockStartSoC ?? 68)
        } else {
            let obd = OBDVehicleDataSource(catalog: catalog)
            obd.onStats = { [weak self] s in Task { @MainActor in self?.statsChanged(s) } }
            obd.onProbe = { [weak self] s in Task { @MainActor in self?.probeChanged(s) } }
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
        Task { await refreshWeather() }
    }

    func restart() async {
        await stopSource()
        await start()
    }

    /// Manual Reconnect: also forgets the remembered adapter so a fresh scan can find a different CX.
    /// The drive in progress continues (same 10 min rule as an automatic reconnect).
    func reconnect() async {
        (source as? OBDVehicleDataSource)?.forgetAdapter()
        await restart()
    }

    private func stopSource() async {
        consumers.forEach { $0.cancel() }
        consumers = []
        await source?.stop()
        source = nil
        gps.stop()
        saveBook(force: true)
        saveChargeBook(force: true)   // an active session is kept and resumed on the next start
        chargeModeSent = false
        await logger.endDrive()
        await liveActivity.end()
    }

    /// Needs a live, awake car; the poll loop re-checks that it is parked before and during the run.
    var canProbeBattery: Bool { isStreaming && !useMock && !stats.carAsleep && !probeStatus.isBusy }

    func startBatteryProbe(sweep: Bool) {
        guard canProbeBattery else { return }
        (source as? OBDVehicleDataSource)?.requestBatteryProbe(sweep: sweep)
    }

    func cancelBatteryProbe() { (source as? OBDVehicleDataSource)?.cancelBatteryProbe() }

    private func probeChanged(_ s: BatteryProbeStatus) {
        probeStatus = s
        if case .finished(let report, let file) = s {
            // A report that couldn't be saved still gets its verdict, until the next reload.
            let unsaved = file == nil ? [BatteryReading(report)] : []
            Task { await refreshBatteryHealth(adding: unsaved) }
        }
    }

    func refreshBatteryHealth(adding extra: [BatteryReading] = []) async {
        probeReports = ProbeReports.list()
        let urls = probeReports, demo = batteryHealthIsDemo
        batteryHealth = await Task.detached(priority: .userInitiated) {
            if demo { return BatteryHealth(readings: BatteryProbeReport.demoHistory(endingAt: Date()).map(BatteryReading.init)) }
            let saved = urls.compactMap { url in
                (try? String(contentsOf: url, encoding: .utf8)).flatMap(BatteryProbeReport.init(csv:)).map(BatteryReading.init)
            }
            return BatteryHealth(readings: saved + extra)
        }.value
    }

    private func statsChanged(_ s: PollStats) {
        stats = s
        // Car went to sleep (charge complete / unplugged and locked): the session is over.
        if s.carAsleep, chargeTracker.active != nil { finishCharge() }
        abrpRefreshIdle()
    }

    // MARK: Drive book (persisted history)

    /// (Re)load history for the current mode. Real mode reads disk; mock starts empty so demo data
    /// never pollutes real averages.
    private func loadBook() {
        loadChargeBook()
        rangeSmoother.reset(); displayRangeMi = nil
        energy = EnergyModel(usableKWh: usableKWh)
        bookDirty = false
        guard !useMock else { book = DriveBook(); bookIsPersistent = false; return }
        let url = Self.bookURL
        if let b = DriveBook.load(from: url) {
            book = b
        } else {
            if FileManager.default.fileExists(atPath: url.path) {   // unreadable: keep it aside, don't overwrite
                try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("bad-\(Int(Date().timeIntervalSince1970))"))
            }
            book = DriveBook()
        }
        bookIsPersistent = true
        if book.current != nil, book.needsNewDrive(at: Date()) { book.finishCurrent(); bookDirty = true }  // ended while app was closed
        energy.restore(book.history)
        if let c = book.current {
            energy.restoreDrive(distanceMi: c.distanceMi, energyKWh: c.energyKWh, hvacKWh: c.hvacKWh)
        }
    }

    /// Debounced: at most every 30 s while driving, immediately on disconnect/background/stop.
    private func saveBook(force: Bool = false) {
        guard bookIsPersistent, bookDirty, force || Date().timeIntervalSince(bookSavedAt) > 30 else { return }
        do {
            try book.save(to: Self.bookURL)
            bookDirty = false
            bookSavedAt = Date()
        } catch {
            bookSavedAt = Date()   // disk full etc.: retry on the next window, don't spin
        }
    }

    /// Finished drives, newest first, and the one in progress (if any).
    var finishedDrives: [DriveSummary] { book.drives }
    var currentDrive: DriveSummary? { book.current }

    func recentDrives(limit: Int) -> [DriveSummary] {
        var out: [DriveSummary] = []
        if let c = book.current, c.distanceMi >= DriveBook.minDriveMi { out.append(c) }
        out.append(contentsOf: book.drives.prefix(limit))
        return Array(out.prefix(limit))
    }

    private func ingest(_ s: TelemetrySample) async {
        let wasCharging = chargeTracker.active != nil
        if let done = chargeTracker.ingest(energy.latest.merging(s)) { chargeFinished(done) }
        let charging = chargeTracker.active != nil
        if charging != wasCharging { await logger.endDrive() }   // charge sessions get their own CSV
        syncChargeMode()
        if charging {
            // Parked and charging / preconditioning: live values only, no drive or Wh/mi history.
            energy.ingest(s, integrate: false)
            chargeBook.active = chargeTracker.active
            chargeBookDirty = true
            saveChargeBook()
        } else {
            if book.needsNewDrive(at: s.timestamp) {
                // Bluetooth can drop before the car has stood still long enough: a new drive settles it.
                if tripTracker?.isDistanceCovered == true { endTrip(automatic: true) }
                if book.current != nil { energy.resetDrive() }
                book.beginDrive(at: s.timestamp)
                predictions.rearm()
                await logger.endDrive()   // one CSV per drive
            }
            energy.ingest(s)
            book.update(from: energy)
            bookDirty = true
            saveBook()
        }
        _ = carReadings.update(s)
        if tripStart.update(s), let plan = activeTrip { snapshotTrip(plan) }
        activeTrip?.advance(driveDistanceMi: energy.driveDistanceMi)
        tripTracker?.update(driveDistanceMi: energy.driveDistanceMi, driveEnergyKWh: energy.driveEnergyKWh,
                            driveHvacKWh: energy.driveHvacKWh, driveConditioningKWh: energy.driveConditioningKWh,
                            socPercent: latest[.socPercent], at: latest.timestamp)
        if tripArrival.update(s, distanceCovered: tripTracker?.isDistanceCovered ?? false) { endTrip(automatic: true) }
        displayRangeMi = rangeSmoother.update(energy.projectedRangeMi(), at: s.timestamp)
        if !charging { logPredictions() }
        abrpTick(at: s.timestamp)
        liveActivity.update(liveActivityState())
        if let v = s[.adapterVoltage] { adapterVoltWatch.update(v, at: s.timestamp) }
        if loggingEnabled {
            var row = energy.latest
            if let f = lastFix, abs(f.timestamp.timeIntervalSince(row.timestamp)) < 10 { row = row.merging(f.sample) }
            row.timestamp = energy.latest.timestamp
            await logger.log(row)
        }
    }

    private func connectionChanged(_ st: ConnectionState) {
        let wasStreaming = isStreaming
        connection = st
        if wasStreaming && !isStreaming { saveBook(force: true); saveChargeBook(force: true) }
        expireStaleCharge()
        if isStreaming && !wasStreaming {
            liveActivity.resetDismissal()
            carReadings = TripStartGate(waiting: true)
            predictions.rearm()   // new log file, or the car woke up for another drive
        }
        if isStreaming && !useMock { gps.start() } else { gps.stop() }
        liveActivity.update(liveActivityState(), force: true)
        autoStartLiveActivityIfNeeded()
        abrpRefreshIdle()
    }

    var isStreaming: Bool {
        if case .streaming = connection { return true }
        return false
    }

    // MARK: Live Activity (Lock Screen, Dynamic Island, CarPlay on iOS 26)

    func scenePhaseChanged(active: Bool) {
        isForeground = active
        if !active { saveBook(force: true); saveChargeBook(force: true) }
        if active {
            expireStaleCharge()
            (source as? OBDVehicleDataSource)?.nudge()   // car asleep? re-check the 12 V now
            if isStreaming && !useMock { gps.start() }   // may not have been allowed to start in the background
            autoStartLiveActivityIfNeeded()
            Task { await refreshWeather() }   // cheap: the service only hits the network every 30 min per cell
        }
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

    // MARK: Destination (route length from Apple Maps, height change from Open-Meteo)

    private static let recentPlacesKey = "recentPlaces"
    private(set) var recentPlaces: [TripPlace] = UserDefaults.standard.data(forKey: AppModel.recentPlacesKey)
        .flatMap { try? JSONDecoder().decode([TripPlace].self, from: $0) } ?? []

    /// Up to 5 matches, near the phone first. Empty = nothing found or offline.
    func findPlaces(_ query: String) async -> [TripPlace] {
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = query
        if let fix = await location.current() {
            request.region = MKCoordinateRegion(
                center: CLLocationCoordinate2D(latitude: fix.latitude, longitude: fix.longitude),
                latitudinalMeters: 80_000, longitudinalMeters: 80_000)
        }
        guard let found = try? await MKLocalSearch(request: request).start() else { return [] }
        return found.mapItems.prefix(5).map { item in
            let c = item.placemark.coordinate
            return TripPlace(name: item.name ?? query, detail: item.placemark.title ?? "",
                             latitude: c.latitude, longitude: c.longitude)
        }
    }

    /// Driving distance and height change from here to `place`. nil = no route (offline, no location).
    func planDestination(_ place: TripPlace) async -> TripDestination? {
        let request = MKDirections.Request()
        request.source = MKMapItem.forCurrentLocation()
        request.destination = MKMapItem(placemark: MKPlacemark(
            coordinate: CLLocationCoordinate2D(latitude: place.latitude, longitude: place.longitude)))
        request.transportType = .automobile
        guard let route = try? await MKDirections(request: request).calculate().routes.first,
              route.polyline.pointCount > 1 else { return nil }
        // Ends of the route itself: where the car really starts and stops, not the middle of a building.
        let points = route.polyline.points()
        let a = points[0].coordinate, b = points[route.polyline.pointCount - 1].coordinate
        let climb = await weatherService.netClimbM(from: HeightPoint(latitude: a.latitude, longitude: a.longitude),
                                                   to: HeightPoint(latitude: b.latitude, longitude: b.longitude))
        remember(place)
        return TripDestination(place: place, distanceMi: route.distance / Units.metersPerMile, netClimbM: climb)
    }

    private func remember(_ place: TripPlace) {
        recentPlaces = Array(([place] + recentPlaces.filter { $0.id != place.id }).prefix(4))
        UserDefaults.standard.set(try? JSONEncoder().encode(recentPlaces), forKey: Self.recentPlacesKey)
    }

    /// Starts (or restarts) a tracked trip. Snapshots the projection now; the chart compares against it.
    func startTrip(_ plan: TripPlan) {
        // `latest` keeps old values across a disconnect, so only readings since this connection count.
        let fresh = isStreaming && !carReadings.waiting
        tripStart = TripStartGate(waiting: !fresh && !useMock)
        snapshotTrip(plan)
        if !liveActivity.isActive { startLiveActivity() }
        liveActivity.update(liveActivityState(), force: true)
    }

    private func snapshotTrip(_ plan: TripPlan) {
        var p = plan
        p.advance(driveDistanceMi: energy.driveDistanceMi)  // baseline only; progress starts at 0
        activeTrip = p
        var tracker = TripTracker(input: tripInput(for: p, distanceMi: p.distanceMi), estimator: tripEstimator)
        tracker.update(driveDistanceMi: energy.driveDistanceMi, driveEnergyKWh: energy.driveEnergyKWh,
                       driveHvacKWh: energy.driveHvacKWh, driveConditioningKWh: energy.driveConditioningKWh,
                            socPercent: latest[.socPercent], at: latest.timestamp)
        tripTracker = tracker
        predictions.tripChanged()
    }

    /// Mock mode only: fast-forwards the mock drive 60 mi into a 98 mi trip, then hands off to the
    /// live mock at the simulated SoC so the chart keeps growing.
    func startSimulatedTrip(drivenMi: Double = 60) async {
        guard useMock else { return }
        await stopSource()
        let plan = TripPlan(distanceMi: 98, cruiseMph: 65, outsideTempF: 34, headwindMph: 8,
                            hvacKW: 2.3, hvacOn: true, drivenMi: drivenMi)
        var input = tripInput(for: plan, distanceMi: plan.distanceMi)
        input.startSoCPercent = 90
        input.batteryTempF = Units.cToF(15.5)   // mock pack temp
        let sim = TripTracker.simulated(input: input, estimator: tripEstimator, drivenMi: drivenMi)
        activeTrip = plan
        tripTracker = sim.tracker
        await start(mockStartSoC: sim.endSoCPercent)
    }

    func endTrip(automatic: Bool = false) {
        if let t = tripTracker {
            (source as? OBDVehicleDataSource)?.recordPrediction(PredictionRecorder.tripEndLine(t, automatic: automatic))
        }
        activeTrip = nil
        tripTracker = nil
        tripStart = TripStartGate(waiting: false)
        liveActivity.update(liveActivityState(), force: true)
    }

    /// Rounded so that visually identical states compare equal and don't spend an update.
    func liveActivityState() -> DriveActivityAttributes.ContentState {
        let soc = latest[.socPercent]
        let whmi = energy.rollingWhPerMi(miles: 30) ?? energy.driveWhPerMi
        var arrival: Double?, remaining: Double?, placeholder = true
        if let trip = activeTrip {
            remaining = trip.remainingMi
            if let tracker = tripTracker {
                arrival = tracker.liveArrivalSoC(estimator: tripEstimator, overrides: liveOverrides(for: tracker.input))
                placeholder = tracker.projection.isPlaceholder
            } else if soc != nil {
                let est = tripEstimate(distanceMi: trip.remainingMi, cruiseMph: trip.cruiseMph,
                                       outsideTempF: trip.outsideTempF, headwindMph: trip.headwindMph,
                                       hvacKW: trip.hvacKW, hvacOn: trip.hvacOn,
                                       undirectedWindMph: trip.undirectedWindMph)
                arrival = est.arrivalSoCPercent
                placeholder = est.isPlaceholder
            }
        }
        return .init(socPercent: soc?.rounded(), whPerMi: whmi?.rounded(),
                     rangeMi: displayRangeMi ?? energy.projectedRangeMi()?.rounded(), arrivalSoCPercent: arrival?.rounded(),
                     tripRemainingMi: remaining?.rounded(), connected: isStreaming, isMock: useMock,
                     placeholderModel: placeholder)
    }

    func refreshDrives() async {
        drives = await logger.drives()
        sessionLogs = SessionLog.list(in: SessionLogs.directory)
        await refreshBatteryHealth()
        driveHistoryURL = writeDriveHistory()
        chargeHistoryURL = writeChargeHistory()
    }

    // MARK: ABRP live data

    var abrpReady: Bool { abrpHasToken && abrpKeySource != .missing }

    /// Saves (or with nil/empty, removes) the ABRP user token from ABRP's Live Data setup.
    func setABRPToken(_ token: String?) {
        keychain.set(token?.trimmingCharacters(in: .whitespacesAndNewlines), for: Self.abrpTokenAccount)
        abrpSettingsChanged()
    }

    /// Optional: a developer key pasted on the phone instead of built in from Local.xcconfig.
    func setABRPKeyOverride(_ key: String?) {
        keychain.set(key?.trimmingCharacters(in: .whitespacesAndNewlines), for: Self.abrpKeyAccount)
        abrpSettingsChanged()
    }

    /// Reads back what ABRP stored for the token (tlm/get_telemetry), for checking position etc.
    func checkABRP() async {
        guard !abrpChecking else { return }
        abrpChecking = true
        defer { abrpChecking = false }
        abrpStoredSummary = await abrp.fetchStored()
    }

    private func abrpSettingsChanged() {
        let token = keychain.string(for: Self.abrpTokenAccount) ?? ""
        let override = keychain.string(for: Self.abrpKeyAccount) ?? ""
        let key = override.isEmpty ? Self.buildABRPKey : override
        abrpHasToken = !token.isEmpty
        abrpKeySource = !override.isEmpty ? .override : (key.isEmpty ? .missing : .build)
        abrpCadence.reset()
        let enabled = abrpEnabled
        let ready = abrpReady
        let hasToken = abrpHasToken
        Task {
            await abrp.configure(token: token, apiKey: key)
            if !enabled { await abrp.setOff() }
            else if !hasToken { await abrp.setNeedsSetup("Add your ABRP user token") }
            else if !ready { await abrp.setNeedsSetup("No ABRP API key in this build") }
            else { abrpRefreshIdle() }
        }
    }

    /// Why nothing is being sent right now, when that's the case.
    private func abrpRefreshIdle() {
        guard abrpEnabled, abrpReady else { return }
        let why: String?
        if useMock { why = "Paused: mock data is never sent" }
        else if !isStreaming { why = "Waiting for the car" }
        else if stats.carAsleep { why = "Car off" }
        else { why = nil }
        guard let why else { return }
        Task { await abrp.setIdle(why) }
    }

    /// Hands ABRP a point every 5 s while driving, 30 s during a charge/climate session.
    /// Real data only, only while connected with the car awake.
    private func abrpTick(at t: Date) {
        guard abrpEnabled, abrpReady, !useMock, isStreaming, !stats.carAsleep,
              latest[.socPercent] != nil else { return }
        let session = chargeTracker.active != nil
        guard abrpCadence.shouldSend(at: t, parked: session) else { return }
        let p = ABRPTelemetry.point(from: energy.latest, fix: lastFix, chargeSessionActive: session,
                                    now: t, carModel: abrpCarModel.trimmingCharacters(in: .whitespaces))
        let uploader = abrp
        Task { await uploader.enqueue(p) }
    }

    // MARK: Charging

    /// Session in progress (charging, or parked with climate running), nil otherwise.
    var activeCharge: ChargeSession? { chargeTracker.active }

    /// True while the active session is still getting fresh data (not just waiting out a dropout).
    var chargeIsLive: Bool {
        guard let a = chargeTracker.active else { return false }
        return isStreaming && Date().timeIntervalSince(a.end) < 120
    }

    private func loadChargeBook() {
        chargeTracker = ChargeTracker()
        chargeBookDirty = false
        guard !useMock else {
            chargeBook = ChargeBook()
            chargeBookIsPersistent = false
            if UserDefaults.standard.bool(forKey: "demoCharge") {   // `-demoCharge YES` (CI screenshots)
                chargeBook.add(.demoL1(endingAt: Date().addingTimeInterval(-1800)))
            }
            return
        }
        let url = Self.chargeBookURL
        if let b = ChargeBook.load(from: url) {
            chargeBook = b
        } else {
            if FileManager.default.fileExists(atPath: url.path) {
                try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("bad-\(Int(Date().timeIntervalSince1970))"))
            }
            chargeBook = ChargeBook()
        }
        chargeBookIsPersistent = true
        chargeBook.active = ChargeBook.loadActive(from: Self.chargeActiveURL)
        if let a = chargeBook.active {
            chargeTracker.resume(a, now: Date())
            if chargeTracker.active == nil {   // went stale while the app was closed: close it out as it was
                var t = ChargeTracker()
                t.resume(a, now: a.end)
                if let done = t.finish() { chargeBook.add(done) }
                chargeBook.active = nil
                chargeBookDirty = true
                chargeSessionsDirty = true
            }
        }
    }

    /// Active session: its own small file, at most once a minute. Finished sessions: only when they change.
    private func saveChargeBook(force: Bool = false) {
        guard chargeBookIsPersistent else { return }
        if chargeSessionsDirty {
            var b = chargeBook
            b.active = nil
            if (try? b.save(to: Self.chargeBookURL)) != nil { chargeSessionsDirty = false }
        }
        guard chargeBookDirty, force || Date().timeIntervalSince(chargeBookSavedAt) > 60 else { return }
        if (try? ChargeBook.saveActive(chargeBook.active, to: Self.chargeActiveURL)) != nil { chargeBookDirty = false }
        chargeBookSavedAt = Date()
    }

    private func chargeFinished(_ done: ChargeSession) {
        chargeBook.add(done)
        chargeBook.active = nil
        chargeBookDirty = true
        chargeSessionsDirty = true
        saveChargeBook(force: true)
    }

    /// Close the active session now (car asleep).
    private func finishCharge() {
        let a = chargeTracker.active
        if let done = chargeTracker.finish() { chargeFinished(done) }
        else if a != nil { chargeBook.active = nil; chargeBookDirty = true; saveChargeBook(force: true) }
        syncChargeMode()
    }

    /// No data for a long time (dropout, app suspended): close the session at its last sample.
    private func expireStaleCharge() {
        guard let a = chargeTracker.active, Date().timeIntervalSince(a.end) > ChargeTracker.maxSilence else { return }
        finishCharge()
    }

    /// Tell the OBD source to poll sparsely while a session is active.
    private func syncChargeMode() {
        let on = chargeTracker.active != nil
        guard on != chargeModeSent else { return }
        chargeModeSent = on
        (source as? OBDVehicleDataSource)?.setChargeMode(on)
    }

    func setWallKWh(_ kwh: Double?, for id: UUID) {
        chargeBook.setWallKWh(kwh, for: id)
        if chargeTracker.active?.id == id { chargeTracker.setWallKWh(kwh) }
        chargeBookDirty = true
        chargeSessionsDirty = true
        saveChargeBook(force: true)
    }

    func deleteCharge(_ id: UUID) {
        chargeBook.delete(id)
        chargeSessionsDirty = true
        saveChargeBook(force: true)
    }

    private func writeChargeHistory() -> URL? {
        guard !chargeBook.sessions.isEmpty || chargeBook.active != nil else { return nil }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        f.locale = Locale(identifier: "en_US_POSIX")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("id4-charge-history-\(f.string(from: Date()))\(useMock ? "-mock" : "").csv")
        do {
            try Data(ChargeHistoryCSV.document(chargeBook).utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// All drives in the book as CSV in the temp folder, named by date so the shared file is self-describing.
    private func writeDriveHistory() -> URL? {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd"
        f.locale = Locale(identifier: "en_US_POSIX")
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("id4-drive-history-\(f.string(from: Date()))\(useMock ? "-mock" : "").csv")
        do {
            try Data(DriveHistoryCSV.document(book).utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Live cabin climate draw from the car (0364 minus battery heater and base load, smoothed ~5 min).
    /// nil when not streaming or the car hasn't reported 0364: callers fall back to the UA model.
    var liveHvacKW: Double? {
        guard isStreaming, let kw = energy.liveCabinKW else { return nil }
        return kw
    }

    /// Trip input with live HVAC and pack temp swapped in, for re-projecting the rest of a tracked trip.
    /// nil = nothing live to add, use the snapshot as is.
    func liveOverrides(for input: TripInput) -> TripInput? {
        guard let kw = liveHvacKW else { return nil }
        var i = input
        i.hvacKW = kw
        i.hvacOn = kw >= 0.1
        if let c = latest[.packTempMinC] { i.batteryTempF = Units.cToF(c) }
        return i
    }

    func tripEstimate(distanceMi: Double, cruiseMph: Double, outsideTempF: Double,
                      headwindMph: Double, hvacKW: Double, hvacOn: Bool,
                      undirectedWindMph: Double = 0, netClimbM: Double = 0) -> TripEstimate {
        tripEstimator.estimate(tripInput(distanceMi: distanceMi, cruiseMph: cruiseMph, outsideTempF: outsideTempF,
                                         headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn,
                                         undirectedWindMph: undirectedWindMph, netClimbM: netClimbM))
    }

    func tripInput(for p: TripPlan, distanceMi: Double) -> TripInput {
        tripInput(distanceMi: distanceMi, cruiseMph: p.cruiseMph, outsideTempF: p.outsideTempF,
                  headwindMph: p.headwindMph, hvacKW: p.hvacKW, hvacOn: p.hvacOn,
                  undirectedWindMph: p.undirectedWindMph, netClimbM: p.netClimbM)
    }

    func tripInput(distanceMi: Double, cruiseMph: Double, outsideTempF: Double,
                   headwindMph: Double, hvacKW: Double, hvacOn: Bool,
                   undirectedWindMph: Double = 0, netClimbM: Double = 0) -> TripInput {
        TripInput(
            distanceMi: distanceMi, cruiseMph: cruiseMph, outsideTempF: outsideTempF,
            headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn,
            startSoCPercent: latest[.socPercent] ?? 80, usableKWh: usableKWh,
            observedWhPerMi: energy.rollingWhPerMi(miles: 30),
            airDensityRatio: densityRatio(tempF: outsideTempF),
            undirectedWindMph: undirectedWindMph,
            batteryTempF: latest[.packTempMinC].map(Units.cToF),
            netClimbM: netClimbM)
    }

    // MARK: Weather

    /// Fetch (or reuse cached) forecast for the phone's location. Offline: last cached forecast
    /// (≤24 h, flagged stale), else nil and density falls back to ISA at `fallbackElevationM`.
    func refreshWeather() async {
        guard !weatherRefreshing else { return }
        weatherRefreshing = true
        defer { weatherRefreshing = false }
        guard let fix = await location.current() else {
            weatherStatus = location.denied ? "Weather: location off (Settings › ID.4 Energy)" : "Weather: no location fix"
            return
        }
        if let altitude = fix.altitudeM { fallbackElevationM = altitude }
        if let r = await weatherService.forecast(latitude: fix.latitude, longitude: fix.longitude) {
            weather = r
            let age = Int(Date().timeIntervalSince(r.forecast.fetchedAt) / 60)
            weatherStatus = r.isStale ? "Offline: \(r.forecast.source.rawValue) from \(age) min ago"
                                      : "\(r.forecast.source.rawValue) · \(r.forecast.cell)"
        } else {
            weatherStatus = weather == nil ? "Weather unavailable (offline). Using altitude default." : "Weather refresh failed"
        }
    }

    // MARK: Prediction log

    private func logPredictions() {
        guard let obd = source as? OBDVehicleDataSource else { return }   // mock drives aren't evidence
        let lines = predictions.update(
            .init(energy: energy, shownRangeMi: displayRangeMi), trip: tripTracker,
            arrivalSoC: tripTracker.map { $0.liveArrivalSoC(estimator: tripEstimator, overrides: liveOverrides(for: $0.input)) },
            input: untouchedTripInput(), estimator: tripEstimator)
        lines.forEach(obd.recordPrediction)
    }

    /// The Trip screen's inputs as it fills them in by itself: forecast temp and wind (heading "Any"), live
    /// cabin draw. Same rules as TripView.applyWeather/useLiveHvac. Distance and speed are up to the caller.
    private func untouchedTripInput() -> TripInput {
        let wx = tripWeather(hours: 0.5)
        let tempC = wx?.temperatureC ?? latest[.outsideTempC] ?? 15
        let kw = liveHvacKW ?? CabinClimate().steadyStateKW(outsideC: tempC, solarFraction: wx?.solarFraction ?? 0)
        return tripInput(distanceMi: 1, cruiseMph: 65, outsideTempF: Units.cToF(tempC), headwindMph: 0,
                         hvacKW: kw, hvacOn: kw >= 0.1,
                         undirectedWindMph: (wx?.roadWindMps ?? 0) / Units.mpsPerMph)
    }

    /// Mean forecast over the next `hours` (trip ETA window), or nil without weather.
    func tripWeather(hours: Double) -> WeatherSnapshot? {
        weather?.forecast.average(from: Date(), duration: hours * 3600)
    }

    /// Air density vs ISA sea level at `tempF`, using live surface pressure when we have it.
    func densityRatio(tempF: Double) -> Double {
        let pressure: Double
        if let f = weather?.forecast, let s = f.snapshot(at: Date()) ?? f.hours.last {
            pressure = f.pressureHPa(for: s, fallbackElevationM: fallbackElevationM)
        } else {
            pressure = AirPhysics.standardPressureHPa(elevationM: fallbackElevationM)
        }
        let rh = weather?.forecast.snapshot(at: Date())?.relativeHumidity
        return AirPhysics.densityRatio(tempC: Units.fToC(tempF), pressureHPa: pressure, relativeHumidity: rh)
    }

    /// Current air density ratio at the forecast (or car) temperature. ~0.82 in ABQ.
    var airDensityRatio: Double {
        let c = weather?.forecast.snapshot(at: Date())?.temperatureC ?? latest[.outsideTempC] ?? 15
        return densityRatio(tempF: Units.cToF(c))
    }
}

// MARK: - One-shot location

/// City-level fix (1 km) is plenty: weather is cached on a ~11 km grid. Last fix is persisted
/// so a cold start with no GPS still gets the cached forecast.
@MainActor
final class LocationFix: NSObject, CLLocationManagerDelegate {
    struct Fix: Sendable { var latitude: Double; var longitude: Double; var altitudeM: Double? }

    private let manager = CLLocationManager()
    private var waiters: [CheckedContinuation<Fix?, Never>] = []
    private static let key = "lastLocationFix"

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyKilometer
    }

    var denied: Bool { [.denied, .restricted].contains(manager.authorizationStatus) }

    private var saved: Fix? {
        guard let a = UserDefaults.standard.array(forKey: Self.key) as? [Double], a.count >= 2 else { return nil }
        return Fix(latitude: a[0], longitude: a[1], altitudeM: a.count > 2 ? a[2] : nil)
    }

    func current() async -> Fix? {
        if denied { return saved }
        if let l = manager.location, -l.timestamp.timeIntervalSinceNow < 600 { return Self.fix(l) }
        let fix: Fix? = await withCheckedContinuation { c in
            waiters.append(c)
            guard waiters.count == 1 else { return }
            if manager.authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()   // requestLocation fires from the auth callback
            } else {
                manager.requestLocation()
            }
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(15))
                self?.finish(nil)
            }
        }
        return fix ?? saved
    }

    nonisolated private static func fix(_ l: CLLocation) -> Fix {
        Fix(latitude: l.coordinate.latitude, longitude: l.coordinate.longitude,
            altitudeM: l.verticalAccuracy >= 0 ? l.altitude : nil)
    }

    private func finish(_ f: Fix?) {
        if let f {
            UserDefaults.standard.set([f.latitude, f.longitude] + (f.altitudeM.map { [$0] } ?? []), forKey: Self.key)
        }
        let w = waiters
        waiters = []
        w.forEach { $0.resume(returning: f) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let f = locations.last.map(Self.fix)
        Task { @MainActor in self.finish(f) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.finish(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard !self.waiters.isEmpty else { return }
            switch self.manager.authorizationStatus {
            case .authorizedWhenInUse, .authorizedAlways: self.manager.requestLocation()
            case .denied, .restricted: self.finish(nil)
            default: break
            }
        }
    }
}

/// A search result or recent destination. Recents are kept on the phone only.
struct TripPlace: Codable, Identifiable, Equatable, Sendable {
    var id: String { "\(name)|\(latitude)|\(longitude)" }
    var name: String
    var detail: String
    var latitude: Double
    var longitude: Double
}

struct TripDestination: Equatable, Sendable {
    var place: TripPlace
    var distanceMi: Double
    /// nil = the height lookup failed; the estimate then assumes flat.
    var netClimbM: Double?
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
    /// Road-level wind with unknown direction (heading "Any"); see TripInput.
    var undirectedWindMph: Double = 0
    /// Destination height minus start height; 0 without a destination.
    var netClimbM: Double = 0
    private(set) var drivenMi: Double = 0
    private var lastDriveDistanceMi: Double?

    init(distanceMi: Double, cruiseMph: Double, outsideTempF: Double, headwindMph: Double,
         hvacKW: Double, hvacOn: Bool, undirectedWindMph: Double = 0, netClimbM: Double = 0,
         drivenMi: Double = 0) {
        self.drivenMi = drivenMi
        self.distanceMi = distanceMi
        self.cruiseMph = cruiseMph
        self.outsideTempF = outsideTempF
        self.headwindMph = headwindMph
        self.hvacKW = hvacKW
        self.hvacOn = hvacOn
        self.undirectedWindMph = undirectedWindMph
        self.netClimbM = netClimbM
    }

    var remainingMi: Double { max(distanceMi - drivenMi, 0) }

    mutating func advance(driveDistanceMi d: Double) {
        defer { lastDriveDistanceMi = d }
        guard let last = lastDriveDistanceMi else { return }
        // Counter went backwards = drive was reset on reconnect; just rebase.
        if d > last { drivenMi += d - last }
    }
}

// MARK: - Drive GPS


/// Continuous GPS while the car is awake and streaming, so the session log records altitude and climbs
/// are measured instead of looked up. Stopped whenever the car is off to save the phone's battery.
///
/// Background: needs UIBackgroundModes `location`. With When-In-Use permission iOS only lets updates
/// *start* in the foreground (they then continue in the background with the blue status pill), so if the
/// CX reconnects while the phone is locked, GPS starts the next time the app is opened.
@MainActor
final class DriveGPS: NSObject, CLLocationManagerDelegate {
    var onFix: ((GPSFix) -> Void)?
    private(set) var running = false
    private let manager = CLLocationManager()

    override init() {
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
        manager.distanceFilter = kCLDistanceFilterNone
        manager.activityType = .automotiveNavigation
        manager.pausesLocationUpdatesAutomatically = false
    }

    func start() {
        guard !running else { return }
        switch manager.authorizationStatus {
        case .denied, .restricted: return
        case .notDetermined: manager.requestWhenInUseAuthorization()
        default: break
        }
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        running = true
    }

    func stop() {
        guard running else { return }
        manager.stopUpdatingLocation()
        manager.allowsBackgroundLocationUpdates = false
        running = false
    }

    nonisolated private static func fix(_ l: CLLocation) -> GPSFix {
        GPSFix(timestamp: l.timestamp, latitude: l.coordinate.latitude, longitude: l.coordinate.longitude,
               altitudeM: l.verticalAccuracy >= 0 ? l.altitude : nil,
               horizontalAccuracyM: l.horizontalAccuracy,
               verticalAccuracyM: l.verticalAccuracy >= 0 ? l.verticalAccuracy : nil,
               speedKph: l.speed >= 0 ? l.speed * 3.6 : nil,
               courseDeg: l.course >= 0 ? l.course : nil)
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let fixes = locations.filter { $0.horizontalAccuracy >= 0 }.map(Self.fix)
        Task { @MainActor in fixes.forEach { self.onFix?($0) } }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {}

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            // Permission granted after start() asked: begin now if we're meant to be running.
            if self.running, [.authorizedWhenInUse, .authorizedAlways].contains(self.manager.authorizationStatus) {
                self.manager.startUpdatingLocation()
            }
        }
    }
}
