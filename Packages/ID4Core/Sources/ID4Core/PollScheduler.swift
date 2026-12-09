import Foundation

/// Picks which DIDs to request next. Groups by ECU so header switches (6-7 AT round trips each) stay rare.
/// Budget reality over BLE + ISO-TP: ~15-25 req/s total, so keep 4 Hz items few.
public struct PollScheduler: Sendable {
    public let pids: [PIDDefinition]
    private var lastPolled: [String: Date] = [:]

    public init(pids: [PIDDefinition]) {
        self.pids = pids.filter { $0.enabled && $0.pollHz > 0 }
    }

    private func overdue(_ p: PIDDefinition, now: Date) -> TimeInterval {
        guard let last = lastPolled[p.id] else { return .infinity }
        return now.timeIntervalSince(last) - 1 / p.pollHz
    }

    /// Due PIDs on the ECU with the most overdue item. Empty when nothing is due.
    public func nextBatch(now: Date, currentECU: String?) -> (ecu: String, pids: [PIDDefinition])? {
        let due = pids.filter { overdue($0, now: now) >= 0 }
        guard !due.isEmpty else { return nil }
        let worst = due.max { overdue($0, now: now) < overdue($1, now: now) }!
        let worstOverdue = overdue(worst, now: now)
        // Stay on the current ECU unless another ECU is >0.5 s further behind. Avoids ping-pong without starving.
        if let cur = currentECU, cur != worst.ecu, worstOverdue.isFinite {
            let here = due.filter { $0.ecu == cur }
            if let best = here.map({ overdue($0, now: now) }).max(), worstOverdue - best < 0.5 {
                return (cur, here)
            }
        }
        return (worst.ecu, due.filter { $0.ecu == worst.ecu })
    }

    public mutating func markPolled(_ pid: PIDDefinition, at date: Date) {
        lastPolled[pid.id] = date
    }

    /// Time until the next item is due, for sleeping between batches.
    public func timeUntilNextDue(now: Date) -> TimeInterval {
        pids.map { -overdue($0, now: now) }.min().map { max(0, $0) } ?? 1
    }
}
