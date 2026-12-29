import Foundation

public extension BatteryProbeReport {
    /// Reads a report written by `csv(appInfo:)`, so every test ever run on the phone counts as history.
    /// Values are decoded again from the raw hex: an older app version's decoded column is ignored.
    init?(csv text: String) {
        var start: Date?
        var early: String?
        var rows: [[String]] = []
        for line in text.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("# started ") {
                let rest = line.dropFirst("# started ".count)
                guard let comma = rest.firstIndex(of: ",") else { return nil }
                start = ISO8601DateFormatter().date(from: String(rest[..<comma]))
                let state = rest[rest.index(after: comma)...].trimmingCharacters(in: .whitespaces)
                if state != "complete" {
                    early = state.hasPrefix("stopped early: ") ? String(state.dropFirst("stopped early: ".count)) : state
                }
            } else if !line.hasPrefix("#"), !line.hasPrefix("seconds,") {
                rows.append(Self.splitCSV(line))
            }
        }
        guard let start else { return nil }
        self.init(startedAt: start)
        stoppedEarly = early

        var plan: [String: BatteryProbeStep] = [:]
        for s in BatteryProbePlan.core + BatteryProbePlan.sweep where plan[s.request] == nil { plan[s.request] = s }
        for r in rows {
            // A file cut off mid-write ends in a short row; keep what came before it.
            guard r.count >= 8, let sec = Double(r[0]), let group = BatteryProbeStep.Group(rawValue: r[1]) else { continue }
            var step = plan[r[3]] ?? BatteryProbeStep(group: group, label: r[5], ecu: r[2], request: r[3], decode: .raw)
            step.pass = Int(r[4]) ?? 1
            let outcome: BatteryProbeResult.Outcome
            if r[6] == "ok" {
                guard let bytes = Self.bytes(r[7]) else { continue }
                outcome = .answered(bytes)
            } else {
                outcome = .failed(r[6])
            }
            results.append(.init(step: step, at: start.addingTimeInterval(sec), outcome: outcome))
        }
        if results.isEmpty { return nil }
    }

    private static func bytes(_ hex: String) -> [UInt8]? {
        let c = Array(hex)
        guard c.count % 2 == 0 else { return nil }
        var out: [UInt8] = []
        for i in stride(from: 0, to: c.count, by: 2) {
            guard let b = UInt8(String(c[i...i + 1]), radix: 16) else { return nil }
            out.append(b)
        }
        return out
    }

    private static func splitCSV(_ line: String) -> [String] {
        var out: [String] = [], cur = "", quoted = false
        let c = Array(line)
        var i = 0
        while i < c.count {
            if quoted {
                if c[i] == "\"" {
                    if i + 1 < c.count, c[i + 1] == "\"" { cur.append("\""); i += 1 } else { quoted = false }
                } else { cur.append(c[i]) }
            } else if c[i] == "\"" {
                quoted = true
            } else if c[i] == "," {
                out.append(cur); cur = ""
            } else {
                cur.append(c[i])
            }
            i += 1
        }
        out.append(cur)
        return out
    }
}
