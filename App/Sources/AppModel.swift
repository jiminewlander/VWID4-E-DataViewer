import Foundation
import Observation
import CoreLocation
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

    // MARK: 12 V health (465D from the DC-DC vs the CX's own ATRV)
    private var dcdcVoltWatch = OverVoltageWatch()
    private var adapterVoltWatch = OverVoltageWatch()
    /// Shareable one-row-per-drive CSV, rewritten on refreshDrives().
    private(set) var driveHistoryURL: URL?

    // MARK: Live state
    private(set) var connection: ConnectionState = .idle
    private(set) var energy = EnergyModel(usableKWh: 77)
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
    /// Trip being tracked on the Live Activity (arrival SoC). nil = show range instead.
    private(set) var activeTrip: TripPlan?
    /// Projection snapshotted at trip start + actual SoC trace, for the trip energy chart.
    private(set) var tripTracker: TripTracker?

    let catalog: PIDCatalog
    let tripEstimator: any TripEstimator = PhysicsTripEstimator()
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
        gps.onFix = { [weak self] f in self?.gpsFix(f) }
    }

    private func gpsFix(_ f: GPSFix) {
        lastFix = f
        (source as? OBDVehicleDataSource)?.recordGPS(f)
    }

    /// Set when either 12 V reading has been above 15.5 V for 2 min. Text names the source(s) and peak.
    var voltageAlert: String? {
        var parts: [String] = []
        if dcdcVoltWatch.alerting, let p = dcdcVoltWatch.peak { parts.append(String(format: "DC-DC %.2f V", p)) }
        if adapterVoltWatch.alerting, let p = adapterVoltWatch.peak { parts.append(String(format: "CX %.2f V", p)) }
        guard !parts.isEmpty else { return nil }
        return "12 V above \(Fmt.num(OverVoltageWatch.threshold, 1)) V for 2+ min (" + parts.joined(separator: ", ") + ")"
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
        await logger.endDrive()
        await liveActivity.end()
    }

    // MARK: Drive book (persisted history)

    /// (Re)load history for the current mode. Real mode reads disk; mock starts empty so demo data
    /// never pollutes real averages.
    private func loadBook() {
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
        if book.needsNewDrive(at: s.timestamp) {
            if book.current != nil { energy.resetDrive() }
            book.beginDrive(at: s.timestamp)
            await logger.endDrive()   // one CSV per drive
        }
        energy.ingest(s)
        book.update(from: energy)
        bookDirty = true
        saveBook()
        activeTrip?.advance(driveDistanceMi: energy.driveDistanceMi)
        tripTracker?.update(driveDistanceMi: energy.driveDistanceMi, driveEnergyKWh: energy.driveEnergyKWh,
                            driveHvacKWh: energy.driveHvacKWh, driveConditioningKWh: energy.driveConditioningKWh,
                            socPercent: latest[.socPercent], at: latest.timestamp)
        liveActivity.update(liveActivityState())
        if let v = s[.lowVoltageBattery] { dcdcVoltWatch.update(v, at: s.timestamp) }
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
        if wasStreaming && !isStreaming { saveBook(force: true) }
        if isStreaming && !wasStreaming { liveActivity.resetDismissal() }
        if isStreaming && !useMock { gps.start() } else { gps.stop() }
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
        if !active { saveBook(force: true) }
        if active {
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

    /// Starts (or restarts) a tracked trip. Snapshots the projection now; the chart compares against it.
    func startTrip(_ plan: TripPlan) {
        var p = plan
        p.advance(driveDistanceMi: energy.driveDistanceMi)  // baseline only; progress starts at 0
        activeTrip = p
        var tracker = TripTracker(input: tripInput(for: p, distanceMi: p.distanceMi), estimator: tripEstimator)
        tracker.update(driveDistanceMi: energy.driveDistanceMi, driveEnergyKWh: energy.driveEnergyKWh,
                       driveHvacKWh: energy.driveHvacKWh, driveConditioningKWh: energy.driveConditioningKWh,
                            socPercent: latest[.socPercent], at: latest.timestamp)
        tripTracker = tracker
        if !liveActivity.isActive { startLiveActivity() }
        liveActivity.update(liveActivityState(), force: true)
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

    func endTrip() {
        activeTrip = nil
        tripTracker = nil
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
                     rangeMi: energy.projectedRangeMi()?.rounded(), arrivalSoCPercent: arrival?.rounded(),
                     tripRemainingMi: remaining?.rounded(), connected: isStreaming, isMock: useMock,
                     placeholderModel: placeholder)
    }

    func refreshDrives() async {
        drives = await logger.drives()
        sessionLogs = SessionLog.list(in: SessionLogs.directory)
        driveHistoryURL = writeDriveHistory()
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
                      undirectedWindMph: Double = 0) -> TripEstimate {
        tripEstimator.estimate(tripInput(distanceMi: distanceMi, cruiseMph: cruiseMph, outsideTempF: outsideTempF,
                                         headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn,
                                         undirectedWindMph: undirectedWindMph))
    }

    func tripInput(for p: TripPlan, distanceMi: Double) -> TripInput {
        tripInput(distanceMi: distanceMi, cruiseMph: p.cruiseMph, outsideTempF: p.outsideTempF,
                  headwindMph: p.headwindMph, hvacKW: p.hvacKW, hvacOn: p.hvacOn,
                  undirectedWindMph: p.undirectedWindMph)
    }

    func tripInput(distanceMi: Double, cruiseMph: Double, outsideTempF: Double,
                   headwindMph: Double, hvacKW: Double, hvacOn: Bool,
                   undirectedWindMph: Double = 0) -> TripInput {
        TripInput(
            distanceMi: distanceMi, cruiseMph: cruiseMph, outsideTempF: outsideTempF,
            headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn,
            startSoCPercent: latest[.socPercent] ?? 80, usableKWh: usableKWh,
            observedWhPerMi: energy.rollingWhPerMi(miles: 30),
            airDensityRatio: densityRatio(tempF: outsideTempF),
            undirectedWindMph: undirectedWindMph,
            batteryTempF: latest[.packTempMinC].map(Units.cToF))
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
    private(set) var drivenMi: Double = 0
    private var lastDriveDistanceMi: Double?

    init(distanceMi: Double, cruiseMph: Double, outsideTempF: Double, headwindMph: Double,
         hvacKW: Double, hvacOn: Bool, undirectedWindMph: Double = 0, drivenMi: Double = 0) {
        self.drivenMi = drivenMi
        self.distanceMi = distanceMi
        self.cruiseMph = cruiseMph
        self.outsideTempF = outsideTempF
        self.headwindMph = headwindMph
        self.hvacKW = hvacKW
        self.hvacOn = hvacOn
        self.undirectedWindMph = undirectedWindMph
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
