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

    private let transport = OBDLinkTransport()
    private let lock = NSLock()
    private var sampleCont: AsyncStream<TelemetrySample>.Continuation?
    private var stateCont: AsyncStream<ConnectionState>.Continuation?
    private var loop: Task<Void, Never>?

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
        defer { transport.onTraffic = nil; log.close() }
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
        emit(.streaming(name: transport.peripheralName))

        var scheduler = PollScheduler(pids: catalog.enabledPIDs)
        var stats = PollStats(adapterID: adapter)
        onStats?(stats)
        var windowStart = Date(), windowCount = 0, latencySum = 0.0
        var consecutiveTimeouts = 0

        while !Task.isCancelled {
            let now = Date()
            guard let batch = scheduler.nextBatch(now: now, currentECU: await session.selectedECU) else {
                let wait = scheduler.timeUntilNextDue(now: now)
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
                    consecutiveTimeouts = 0
                } catch is CancellationError {
                    throw CancellationError()
                } catch OBDLinkTransport.TransportError.disconnected {
                    throw OBDLinkTransport.TransportError.disconnected
                } catch ELMError.notConnected {
                    throw ELMError.notConnected
                } catch {
                    // NO DATA / NRC / decode on one DID shouldn't kill the session; a timeout streak does.
                    let reason = (error as? ELMError)?.description ?? String(describing: error)
                    stats.pidStatus[pid.id, default: PIDStatus()].errorCount += 1
                    stats.pidStatus[pid.id]?.lastError = reason
                    stats.pidStatus[pid.id]?.lastErrorAt = Date()
                    log.record(.err, "\(pid.id) \(pid.field.rawValue): \(reason)")
                    if case ELMError.timeout = error {
                        consecutiveTimeouts += 1
                        // Car asleep or link dead: bail out and let the outer loop reconnect.
                        if consecutiveTimeouts >= 5 { throw ELMError.timeout }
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
}
