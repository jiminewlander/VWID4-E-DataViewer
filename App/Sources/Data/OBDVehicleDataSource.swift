import CoreBluetooth
import Foundation
import ID4Core

/// Per-DID health, shown on the Device screen so a car test says *why* a DID fails.
struct PIDStatus: Sendable, Equatable {
    var okCount = 0
    var errorCount = 0
    var lastValue: Double?
    var lastError: String?
    var lastOK: Date?
    var lastErrorAt: Date?

    /// The most recent outcome was an error.
    var failingNow: Bool {
        guard let e = lastErrorAt else { return false }
        return lastOK.map { e > $0 } ?? true
    }
}

struct PollStats: Sendable, Equatable {
    var requestsPerSecond: Double = 0
    var avgLatencyMs: Double = 0
    var pidStatus: [String: PIDStatus] = [:]
    var adapterID: String = ""
    var staleReplies = 0
    /// CX's own ATRV reading (12 V at the OBD pin), refreshed every ~30 s awake or asleep.
    var adapterVoltage: Double?
    var adapterVoltageAt: Date?
    /// Bus went quiet (car off): no UDS requests until the 12 V says the DC-DC is back.
    var carAsleep = false
}

/// Progress of the user-started battery probe, for the Device screen.
enum BatteryProbeStatus: Sendable, Equatable {
    case idle
    case requested
    case running(done: Int, total: Int, label: String)
    /// `file` is nil if the report could not be written.
    case finished(BatteryProbeReport, file: URL?)
    case refused(String)

    var isBusy: Bool {
        switch self {
        case .requested, .running: true
        case .idle, .finished, .refused: false
        }
    }
}

/// Probe reports live apart from the raw session logs: no GPS in them, and never pruned.
enum ProbeReports {
    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("battery-probes", isDirectory: true)
    }

    static func save(_ report: BatteryProbeReport, appInfo: String) -> URL? {
        let f = DateFormatter()
        f.dateFormat = "yyyyMMdd-HHmmss"
        f.locale = Locale(identifier: "en_US_POSIX")
        let url = directory.appendingPathComponent("battery-probe-\(f.string(from: report.startedAt)).csv")
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(report.csv(appInfo: appInfo).utf8).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Newest first.
    static func list() -> [URL] {
        ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? [])
            .filter { $0.pathExtension == "csv" }
            .sorted { $0.lastPathComponent > $1.lastPathComponent }
    }
}

enum SessionLogs {
    static var directory: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("obd-logs", isDirectory: true)
    }
}

/// Tiny lock-protected counter for the BLE-queue traffic tap.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    func increment() { lock.withLock { n += 1 } }
    var value: Int { lock.withLock { n } }
}

/// Live source: OBDLink CX -> ELMSession -> PollScheduler. Reconnects on its own (see `recovery`).
final class OBDVehicleDataSource: VehicleDataSource, @unchecked Sendable {
    let name = "OBDLink CX"
    let catalog: PIDCatalog
    var onStats: (@Sendable (PollStats) -> Void)?
    var onProbe: (@Sendable (BatteryProbeStatus) -> Void)?

    private let transport = OBDLinkTransport()
    private let lock = NSLock()
    private var sampleCont: AsyncStream<TelemetrySample>.Continuation?
    private var stateCont: AsyncStream<ConnectionState>.Continuation?
    private var loop: Task<Void, Never>?
    private var currentLog: SessionLog?
    private var nudged = false
    /// Last single-UDS "is the bus up?" probe (see `CarPower.busProbeInterval`). Kept across sessions so
    /// the CX's car-off reconnect churn can't turn it into a frame every couple of minutes.
    private var lastBusProbe: Date?
    /// Charge session in progress: sparse polling (see PollScheduler.setChargeMode).
    private var chargeMode = false
    /// Battery probe asked for by the user, picked up by the poll loop. The value is "include the sweep".
    private var probeRequest: Bool?
    private var probeCancelled = false

    init(catalog: PIDCatalog) {
        self.catalog = catalog
        transport.onStateChange = { [weak self] s in self?.emit(s) }
    }

    func samples() -> AsyncStream<TelemetrySample> {
        AsyncStream { c in lock.withLock { sampleCont = c } }
    }

    func connectionStates() -> AsyncStream<ConnectionState> {
        AsyncStream { c in lock.withLock { stateCont = c }; c.yield(.idle) }
    }

    private func emit(_ s: ConnectionState) { lock.withLock { stateCont }?.yield(s) }
    private func emit(_ s: TelemetrySample) { lock.withLock { sampleCont }?.yield(s) }

    func start() async {
        await stop()
        let t = Task { [weak self] in
            var backoff: Double = 2
            while !Task.isCancelled, let self {
                do {
                    try await self.runOnce()
                } catch is CancellationError {
                    return
                } catch {
                    if Task.isCancelled { return }
                    let (state, delay) = Self.recovery(for: error, backoff: backoff)
                    self.emit(state)
                    try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
                    backoff = min(backoff * 2, 30)
                    continue
                }
                backoff = 2
            }
        }
        lock.withLock { loop = t }
    }

    /// What to show and how long to wait after a session ends. Losing the adapter or the car is
    /// normal (walked away, car off), so it's a calm `.waiting`; only Bluetooth itself is an error.
    static func recovery(for error: Error, backoff: Double) -> (ConnectionState, Double) {
        if let t = error as? OBDLinkTransport.TransportError {
            switch t {
            case .disconnected, .busy:
                // Retry right away: connect() parks a pending connection that fires when the CX is back.
                return (.waiting("Disconnected · reconnecting"), 1)
            case .connectTimeout:
                return (.waiting("Looking for OBDLink CX"), backoff)
            case .bluetoothUnavailable(let st):
                switch st {
                case .poweredOff: return (.failed("Bluetooth is off"), backoff)
                case .unauthorized: return (.failed("Bluetooth permission denied (Settings › ID.4 Energy)"), 30)
                case .unsupported: return (.failed("Bluetooth LE not supported"), 30)
                default: return (.waiting("Waiting for Bluetooth"), backoff)
                }
            }
        }
        if let e = error as? ELMError {
            switch e {
            case .notConnected: return (.waiting("Disconnected · reconnecting"), 1)
            case .timeout: return (.waiting("Car not responding · retrying"), backoff)
            default: return (.waiting("Adapter reset · retrying (\(e.description))"), backoff)
            }
        }
        return (.waiting("Reconnecting (\(String(describing: error)))"), backoff)
    }

    /// Phone GPS fix into the current session log (no-op between sessions).
    func recordGPS(_ fix: GPSFix) {
        lock.withLock { currentLog }?.record(.gps, fix.logLine)
    }

    /// App note (e.g. ABRP send results) into the current session log (no-op between sessions).
    func recordInfo(_ line: String) {
        lock.withLock { currentLog }?.record(.info, line)
    }

    /// App prediction into the current session log (no-op between sessions).
    func recordPrediction(_ line: String) {
        lock.withLock { currentLog }?.record(.pred, line)
    }

    /// App came to the foreground: if polling is paused for a sleeping car, re-check the 12 V now
    /// instead of waiting out the probe interval.
    func nudge() { lock.withLock { nudged = true } }

    /// Set by the app when a charge / parked-conditioning session starts or ends.
    func setChargeMode(_ on: Bool) { lock.withLock { chargeMode = on } }

    /// Run the battery probe once, between polls. Only does something while a session is streaming.
    func requestBatteryProbe(sweep: Bool) {
        lock.withLock { probeRequest = sweep; probeCancelled = false }
        onProbe?(.requested)
    }

    func cancelBatteryProbe() { lock.withLock { probeCancelled = true } }

    private func takeProbeRequest() -> Bool? {
        lock.withLock { let r = probeRequest; probeRequest = nil; return r }
    }

    /// Manual Reconnect: forget the remembered adapter and scan fresh.
    func forgetAdapter() { transport.forgetRememberedAdapter() }

    func stop() async {
        let t = lock.withLock { () -> Task<Void, Never>? in let t = loop; loop = nil; return t }
        t?.cancel()
        transport.disconnect()
        emit(.idle)
    }

    private func runOnce() async throws {
        // Connect first: a pending connect can sit for hours and shouldn't leave empty log files.
        try await transport.connect()
        do {
            try await runSession()
        } catch {
            // Car asleep / adapter wedged with the BLE link still up: drop it so the next connect()
            // starts from a clean GATT subscription instead of reusing a half-dead one.
            if !(error is CancellationError) { transport.disconnect() }
            throw error
        }
    }

    private func runSession() async throws {
        let log = SessionLog(directory: SessionLogs.directory,
                             header: "ID4Energy OBD session, catalog v\(catalog.version), \(catalog.vehicle)")
        lock.withLock { currentLog = log }
        defer { transport.onTraffic = nil; lock.withLock { currentLog = nil }; log.close() }
        do {
            try await streamSession(log)
        } catch {
            // Without this the log just stops (2026-12-16: the CX dropped BLE ~5-45 s after the car was
            // switched off, and both logs ended mid-poll with no reason).
            var why = String(describing: error)
            if error is CancellationError { why = "stopped" }
            // Same BLE drop, two paths: the disconnect callback (.disconnected) or the next send finding no
            // peripheral (.notConnected, 2026-12-17 charge log). Label both the same.
            if let t = error as? OBDLinkTransport.TransportError, case .disconnected = t {
                why = "BLE link dropped (adapter asleep or out of range)"
            }
            if let e = error as? ELMError, case .notConnected = e {
                why = "BLE link dropped (adapter asleep or out of range)"
            }
            log.record(.info, "session ended: \(why)")
            if takeProbeRequest() != nil { onProbe?(.refused("The adapter disconnected before the test started.")) }
            throw error
        }
    }

    private func streamSession(_ log: SessionLog) async throws {
        let staleCounter = Counter()
        transport.onTraffic = { kind, text in
            if kind == .stale || kind == .unsolicited { staleCounter.increment() }
            log.record(kind, text)
        }
        log.record(.info, "connected to \(transport.peripheralName)")
        emit(.initializing)
        let session = ELMSession(transport: transport, catalog: catalog)
        try await session.initialize()
        let adapter = await session.adapterID
        log.record(.info, "adapter: \(adapter)")
        // STN PowerSave: why the CX last slept/woke and its active triggers (read-only, logged via the tap).
        // 2026-12-17 it dropped BLE ~2.5 min after the 12 V fell to 12.9 V while charging on L1.
        await session.adapterQuery("STSLLT")
        await session.adapterQuery("STSLCS")

        var scheduler = PollScheduler(pids: catalog.enabledPIDs, blocks: PollScheduler.protocolBlocks(catalog))
        var appliedChargeMode = false
        var stats = PollStats(adapterID: adapter)
        var windowStart = Date(), windowCount = 0, latencySum = 0.0
        var busWatch = BusSleepWatch()
        /// non-nil = car asleep, polling paused
        var wake: WakeWatch?
        var asleepSince = Date()
        let peripheralName = transport.peripheralName

        /// ATRV: adapter-only, no CAN traffic. A timeout here means the adapter itself is gone: throw.
        func probeVoltage() async throws -> Double? {
            let v = try await session.batteryVoltage()
            stats.adapterVoltage = v
            stats.adapterVoltageAt = Date()
            if let v { log.record(.ok, "atrv adapterVoltage=\(v)") }
            return v
        }

        /// One BMS 7448 read to tell "parked, DC-DC off" from "charging on L1 with the DC-DC idle": both
        /// read ~12.9 V on ATRV (2026-12-17: 14.2 -> 12.9 V right after the charger started, BMS still
        /// answering). nil = not due (rate-limited) or no 7448 in the catalog; true = the car is in a
        /// non-standby mode (1 driving, 4/6 charging). A reply of 0 (standby) counts as asleep: the frame
        /// itself may have woken the BMS, and polling a parked car would keep it awake.
        let busProbePID = catalog.enabledPIDs.first { $0.ecu == "bms" && $0.did == "7448" }
        func busAnswers() async throws -> Bool? {
            guard let pid = busProbePID else { return nil }
            let due = lock.withLock { () -> Bool in
                if let t = lastBusProbe, Date().timeIntervalSince(t) < CarPower.busProbeInterval { return false }
                lastBusProbe = Date()
                return true
            }
            guard due else { return nil }
            do {
                let r = try await session.read(pid)
                log.record(.ok, "\(pid.id) \(pid.field.rawValue)=\(r.value) (bus probe)")
                emit(TelemetrySample(timestamp: Date(), values: [pid.field: r.value]))
                return r.value != 0
            } catch is CancellationError {
                throw CancellationError()
            } catch OBDLinkTransport.TransportError.disconnected {
                throw OBDLinkTransport.TransportError.disconnected
            } catch ELMError.notConnected {
                throw ELMError.notConnected
            } catch {
                let reason = (error as? ELMError)?.description ?? String(describing: error)
                log.record(.err, "\(pid.id) bus probe: \(reason)")
                return false   // silent or refused: stay asleep, ATRV still watches for the DC-DC
            }
        }

        func sleepLabel(_ v: Double?) -> String {
            "Car off · polling paused" + (v.map { String(format: " · 12 V %.1f V", $0) } ?? "")
        }

        func enterSleep(_ v: Double?, reason: String) {
            lock.withLock { lastBusProbe = Date() }   // the bus just went quiet; next probe in 10 min
            wake = WakeWatch(startingAt: v)
            asleepSince = Date()
            busWatch.reset()
            stats.carAsleep = true
            log.record(.info, "car asleep (\(reason)); polling paused, ATRV only")
            emit(.waiting(sleepLabel(v)))
            onStats?(stats)
            log.flush()
        }

        func resume(_ why: String) {
            wake = nil
            busWatch.reset()
            stats.carAsleep = false
            scheduler = PollScheduler(pids: catalog.enabledPIDs, blocks: PollScheduler.protocolBlocks(catalog))
            appliedChargeMode = false
            log.record(.info, "car awake (\(why)); polling resumed")
            emit(.streaming(name: peripheralName))
            onStats?(stats)
        }

        // Car already off (CX reconnected in the driveway): don't send a single UDS frame.
        // Exception: one rate-limited BMS read, because an L1 charge also sits at ~12.9 V.
        if let v = try? await probeVoltage(), v < CarPower.dcdcOnVolts {
            if try await busAnswers() == true {
                log.record(.info, String(format: "12 V %.2f V at connect but BMS answers (charging?); polling", v))
                emit(.streaming(name: peripheralName))
                onStats?(stats)
            } else {
                enterSleep(v, reason: String(format: "12 V %.2f V at connect, DC-DC off", v))
            }
        } else {
            emit(.streaming(name: peripheralName))
            onStats?(stats)
        }

        while !Task.isCancelled {
            if let sweep = takeProbeRequest() {
                if wake != nil {
                    onProbe?(.refused("The car is off. Turn it on, stay in Park, and try again."))
                } else {
                    try await runBatteryProbe(session: session, log: log, sweep: sweep)
                    busWatch.reset()
                    // Polling was paused: restart the throughput window so it doesn't average in the gap.
                    windowStart = Date(); windowCount = 0; latencySum = 0
                }
                continue
            }

            if var w = wake {
                // 30 s probes for the first 10 min (quick errands), then every 5 min so the CX can idle.
                let interval: TimeInterval = Date().timeIntervalSince(asleepSince) < 600 ? CarPower.voltageInterval : 300
                lock.withLock { nudged = false }
                let until = Date().addingTimeInterval(interval)
                while Date() < until, !lock.withLock({ nudged }) {
                    try await Task.sleep(nanoseconds: 1_000_000_000)
                }
                guard let v = try await probeVoltage() else {
                    // No ATRV on this adapter: nothing to watch, so fall back to a bus read every 5 min.
                    if Date().timeIntervalSince(asleepSince) >= 300 { resume("no ATRV, periodic retry") }
                    continue
                }
                if w.shouldWake(v) {
                    resume(String(format: "12 V %.2f V, DC-DC on", v))
                } else if try await busAnswers() == true {
                    resume(String(format: "BMS answers with 12 V %.2f V (charging?)", v))
                } else {
                    wake = w
                    emit(.waiting(sleepLabel(v)))
                    onStats?(stats)
                    log.flush()
                }
                continue
            }

            if let at = stats.adapterVoltageAt, Date().timeIntervalSince(at) < CarPower.voltageInterval {
                // not due
            } else if let v = try? await probeVoltage() {   // a glitch here shouldn't end the drive
                emit(TelemetrySample(timestamp: Date(), values: [.adapterVoltage: v]))
            }

            let wantCharge = lock.withLock { chargeMode }
            if wantCharge != appliedChargeMode {
                scheduler.setChargeMode(wantCharge)
                appliedChargeMode = wantCharge
                log.record(.info, wantCharge ? "charge mode: sparse polling (15 s per DID, Clima 60 s)" : "charge mode off: normal polling")
            }

            let now = Date()
            guard let batch = scheduler.nextBatch(now: now, currentECU: await session.selectedECU) else {
                let wait = min(scheduler.timeUntilNextDue(now: now), CarPower.voltageInterval)
                try await Task.sleep(nanoseconds: UInt64(max(0.01, wait) * 1_000_000_000))
                continue
            }
            var sample = TelemetrySample(timestamp: Date())
            for pid in batch.pids {
                let t0 = Date()
                do {
                    let r = try await session.read(pid)
                    sample[pid.field] = r.value
                    stats.pidStatus[pid.id, default: PIDStatus()].okCount += 1
                    stats.pidStatus[pid.id]?.lastValue = r.value
                    stats.pidStatus[pid.id]?.lastOK = Date()
                    log.record(.ok, "\(pid.id) \(pid.field.rawValue)=\(r.value)")
                    busWatch.record(.answered, ecu: pid.ecu)
                    // Charge over (or a probe-woken BMS): standby with the DC-DC off = parked. Stop polling
                    // so we don't hold the car awake; silence alone may never come while we keep asking.
                    if pid.id == busProbePID?.id, r.value == 0,
                       let v = stats.adapterVoltage, v < CarPower.dcdcOnVolts {
                        enterSleep(v, reason: String(format: "car mode 0 (standby) with 12 V %.2f V", v))
                        break
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch OBDLinkTransport.TransportError.disconnected {
                    throw OBDLinkTransport.TransportError.disconnected
                } catch ELMError.notConnected {
                    throw ELMError.notConnected
                } catch {
                    // NO DATA / NRC / decode on one DID shouldn't kill the session; a silent streak means car off.
                    let reason = (error as? ELMError)?.description ?? String(describing: error)
                    stats.pidStatus[pid.id, default: PIDStatus()].errorCount += 1
                    stats.pidStatus[pid.id]?.lastError = reason
                    stats.pidStatus[pid.id]?.lastErrorAt = Date()
                    log.record(.err, "\(pid.id) \(pid.field.rawValue): \(reason)")
                    if busWatch.record(BusSleepWatch.outcome(for: error), ecu: pid.ecu) {
                        let streak = busWatch.silentStreak
                        let v = try await probeVoltage()
                        if let v, v >= CarPower.dcdcOnVolts {
                            // DC-DC still on but nobody answers: either the shutdown tail or a wedged
                            // adapter. Reconnect (full ATZ) like before; the next connect re-checks the 12 V.
                            log.record(.info, String(format: "bus quiet (%d misses) with 12 V %.2f V: reconnecting", streak, v))
                            throw ELMError.timeout
                        }
                        enterSleep(v, reason: "\(streak) unanswered reads")
                        break
                    }
                }
                scheduler.markPolled(pid, at: Date())
                windowCount += 1
                latencySum += Date().timeIntervalSince(t0)
            }
            sample.timestamp = Date()
            if !sample.values.isEmpty { emit(sample) }

            let elapsed = Date().timeIntervalSince(windowStart)
            if elapsed >= 2 {
                stats.requestsPerSecond = Double(windowCount) / elapsed
                stats.avgLatencyMs = windowCount > 0 ? latencySum / Double(windowCount) * 1000 : 0
                stats.staleReplies = staleCounter.value
                onStats?(stats)
                log.flush()
                windowStart = Date(); windowCount = 0; latencySum = 0
            }
        }
        throw CancellationError()
    }

    // MARK: Battery probe (user-started, parked, read-only)

    /// Reads the parked check fresh from the car, never from cached samples.
    private func probeRefusal(session: ELMSession) async throws -> String? {
        func read(_ field: TelemetryField) async throws -> Result<Double, ELMError> {
            guard let pid = catalog.enabledPIDs.first(where: { $0.field == field }) else { return .failure(.noData) }
            do { return .success(try await session.read(pid).value) } catch let e as ELMError {
                if e == .notConnected { throw e }
                return .failure(e)
            }
        }
        let speed: ProbeParkedCheck.Speed
        switch try await read(.speedKph) {
        case .success(let v): speed = .kph(v)
        case .failure(.notAvailable): speed = .notAvailable
        case .failure(let e): speed = .failed(e.description)
        }
        guard speed != .kph(0) else { return nil }
        return ProbeParkedCheck.refusal(speed: speed, mode: try? await read(.carMode).get())
    }

    /// Runs the plan and always saves what was read, even if the link drops halfway. Rethrows only errors
    /// that end the session anyway.
    private func runBatteryProbe(session: ELMSession, log: SessionLog, sweep: Bool) async throws {
        var steps = BatteryProbePlan.core + (sweep ? BatteryProbePlan.sweep : [])
        var report = BatteryProbeReport(startedAt: Date())
        var silent = 0

        func finish(_ early: String?) {
            report.stoppedEarly = early
            log.record(.info, "battery probe ended: \(early ?? "complete"), \(report.results.count)/\(steps.count) requests")
            log.flush()
            guard !report.results.isEmpty else {
                onProbe?(.refused(early ?? "Nothing was read."))
                return
            }
            let file = ProbeReports.save(report, appInfo: "catalog v\(catalog.version)")
            onProbe?(.finished(report, file: file))
        }

        log.record(.info, "battery probe: \(steps.count) read-only requests, normal polling paused")
        do {
            var i = 0
            while i < steps.count {
                let step = steps[i]
                defer { i += 1 }
                try Task.checkCancellation()
                if lock.withLock({ probeCancelled }) { return finish("stopped by you") }
                if i % 20 == 0 {
                    if let why = try await probeRefusal(session: session) { return finish(why) }
                    onProbe?(.running(done: i, total: steps.count, label: step.label))
                }
                do {
                    let payload = try await session.probe(step)
                    report.results.append(.init(step: step, at: Date(), outcome: .answered(payload)))
                    silent = 0
                    if step.decode == .dtcs, let codes = DiagnosticTroubleCode.parse(payload) {
                        steps.insert(contentsOf: BatteryProbePlan.faultDetails(codes), at: i + 1)
                    }
                } catch let e as ELMError {
                    if e == .notConnected { throw e }
                    report.results.append(.init(step: step, at: Date(), outcome: .failed(e.description)))
                    silent = BusSleepWatch.outcome(for: e) == .silent ? silent + 1 : 0
                    // A refusal (NRC) is an answer. Silence means the car went to sleep or the adapter is stuck.
                    if silent >= CarPower.silentReadsToSleep { return finish("the car stopped answering") }
                }
            }
            finish(nil)
        } catch {
            finish(error is CancellationError ? "stopped" : "the adapter disconnected")
            throw error
        }
    }
}
