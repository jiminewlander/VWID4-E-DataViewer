import Foundation

/// Picks which DIDs to request next. Groups by ECU so header switches (6-7 AT round trips each) stay rare.
/// Budget reality over BLE + ISO-TP: ~15-25 req/s total, so keep 4 Hz items few.
public struct PollScheduler: Sendable {
    public let pids: [PIDDefinition]
    /// ECU key -> block name. ECUs in one block are read back to back, and anything in the block that is
    /// at least half-way to due rides along. Used for the 11-bit Clima/AKKU ECUs: each visit costs a full
    /// ATSP6 -> ATSP7 re-select (Dec 14 log: ~236 switches, ~33% of bus time), so make one visit do it all.
    public let blocks: [String: String]
    private var lastPolled: [String: Date] = [:]
    /// Charge mode: cap every DID at this rate (nil = catalog rates). L1 power is steady for hours, and every
    /// request is a CAN frame, so a charge session polls ~1/15 Hz instead of ~9 req/s.
    public var maxHz: Double?
    /// ECUs capped at a quarter of `maxHz` while capped (Climatronic: let it nap unless we're preheating).
    public var slowECUs: Set<String> = []

    /// Sparse profile for charging: 15 s per DID, Climatronic every 60 s.
    public static let chargeMaxHz = 1.0 / 15

    public mutating func setChargeMode(_ on: Bool, slowECUs: Set<String> = ["climate"]) {
        maxHz = on ? Self.chargeMaxHz : nil
        self.slowECUs = on ? slowECUs : []
    }

    /// Rate actually used for `p` under the current cap.
    public func effectiveHz(_ p: PIDDefinition) -> Double {
        guard let cap = maxHz else { return p.pollHz }
        return min(p.pollHz, slowECUs.contains(p.ecu) ? cap / 4 : cap)
    }

    public init(pids: [PIDDefinition], blocks: [String: String] = [:]) {
        self.pids = pids.filter { $0.enabled && $0.pollHz > 0 }
        self.blocks = blocks
    }

    /// One block for every ECU that needs a protocol switch away from the default (29-bit) protocol.
    public static func protocolBlocks(_ catalog: PIDCatalog) -> [String: String] {
        catalog.ecus.filter { $0.value.proto == .can11bit500 }.mapValues { _ in "can11" }
    }

    private func overdue(_ p: PIDDefinition, now: Date) -> TimeInterval {
        guard let last = lastPolled[p.id] else { return .infinity }
        return now.timeIntervalSince(last) - 1 / effectiveHz(p)
    }

    /// Due PIDs on the ECU with the most overdue item (plus its block, if any). Empty when nothing is due.
    public func nextBatch(now: Date, currentECU: String?) -> (ecu: String, pids: [PIDDefinition])? {
        let due = pids.filter { overdue($0, now: now) >= 0 }
        guard !due.isEmpty else { return nil }
        let worst = due.max { overdue($0, now: now) < overdue($1, now: now) }!
        let worstOverdue = overdue(worst, now: now)
        // Stay on the current ECU unless another ECU is >0.5 s further behind. Avoids ping-pong without starving.
        if let cur = currentECU, cur != worst.ecu, worstOverdue.isFinite {
            let here = due.filter { $0.ecu == cur }
            if let best = here.map({ overdue($0, now: now) }).max(), worstOverdue - best < 0.5 {
                return (cur, withBlock(here, ecu: cur, now: now))
            }
        }
        return (worst.ecu, withBlock(due.filter { $0.ecu == worst.ecu }, ecu: worst.ecu, now: now))
    }

    /// Adds block mates that are at least half-way to due, ordered so each ECU's reads stay together
    /// and the chosen ECU goes first.
    private func withBlock(_ batch: [PIDDefinition], ecu: String, now: Date) -> [PIDDefinition] {
        guard let block = blocks[ecu] else { return batch }
        let ids = Set(batch.map(\.id))
        let extra = pids.filter { p in
            !ids.contains(p.id) && blocks[p.ecu] == block && overdue(p, now: now) >= -0.5 / effectiveHz(p)
        }
        let all = batch + extra
        var order: [String] = [ecu]
        for p in all where !order.contains(p.ecu) { order.append(p.ecu) }
        return order.flatMap { e in all.filter { $0.ecu == e } }
    }

    public mutating func markPolled(_ pid: PIDDefinition, at date: Date) {
        lastPolled[pid.id] = date
    }

    /// Time until the next item is due, for sleeping between batches.
    public func timeUntilNextDue(now: Date) -> TimeInterval {
        pids.map { -overdue($0, now: now) }.min().map { max(0, $0) } ?? 1
    }
}
