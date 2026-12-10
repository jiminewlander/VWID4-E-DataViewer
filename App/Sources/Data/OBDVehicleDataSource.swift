import Foundation
import ID4Core

struct PollStats: Sendable, Equatable {
    var requestsPerSecond: Double = 0
    var avgLatencyMs: Double = 0
    var errorsByPID: [String: Int] = [:]
    var adapterID: String = ""
}

/// Live source: OBDLink CX -> ELMSession -> PollScheduler. Reconnects with backoff.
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
            var backoff: UInt64 = 2
            while !Task.isCancelled, let self {
                do {
                    try await self.runOnce()
                } catch is CancellationError {
                    return
                } catch {
                    self.emit(.failed(String(describing: error)))
                    try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                    backoff = min(backoff * 2, 30)
                    continue
                }
                backoff = 2
            }
        }
        lock.withLock { loop = t }
    }

    func stop() async {
        let t = lock.withLock { () -> Task<Void, Never>? in let t = loop; loop = nil; return t }
        t?.cancel()
        transport.disconnect()
        emit(.idle)
    }

    private func runOnce() async throws {
        try await transport.connect()
        emit(.initializing)
        let session = ELMSession(transport: transport, catalog: catalog)
        try await session.initialize()
        emit(.streaming(name: transport.peripheralName))

        var scheduler = PollScheduler(pids: catalog.enabledPIDs)
        var stats = PollStats(adapterID: await session.adapterID)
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
                    sample[pid.field] = try await session.read(pid)
                    consecutiveTimeouts = 0
                } catch ELMError.timeout {
                    stats.errorsByPID[pid.id, default: 0] += 1
                    consecutiveTimeouts += 1
                    // Car asleep or link dead: bail out and let the outer loop reconnect.
                    if consecutiveTimeouts >= 5 { throw ELMError.timeout }
                } catch is ELMError {
                    // NO DATA / NRC on one DID shouldn't kill the session.
                    stats.errorsByPID[pid.id, default: 0] += 1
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
                onStats?(stats)
                windowStart = Date(); windowCount = 0; latencySum = 0
            }
        }
        throw CancellationError()
    }
}
