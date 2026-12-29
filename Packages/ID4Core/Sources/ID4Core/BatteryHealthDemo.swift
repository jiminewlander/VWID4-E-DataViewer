import Foundation

public extension BatteryProbeReport {
    /// A made-up test, encoded as the car would answer it. For screenshots and unit tests only.
    static func synthetic(at start: Date, capacityKWh: Double = 71.5, soc: Double = 70, tempC: Double = 20,
                          amps: Double = 1, offsetsMV: [Int: Double] = [69: -6, 96: -4, 19: 3],
                          faults: [UInt8]? = [0xFF, 0x00, 0xA6, 0x24, 0x2E], partNumber: String = "0Z1915184J",
                          odometerKm: Int = 30_000, cellCount: Int = 96) -> BatteryProbeReport {
        let base = 3.88
        func be(_ v: Double, _ n: Int) -> [UInt8] {
            let i = UInt64(max(0, v.rounded()))
            return (0..<n).reversed().map { UInt8(truncatingIfNeeded: i >> (8 * UInt64($0))) }
        }
        func offset(_ n: Int) -> Double { offsetsMV[n] ?? Double((n * 7) % 5 - 2) * 0.8 }
        let all = (1...cellCount).map { ($0, offset($0)) }
        let hi = all.max { $0.1 < $1.1 }!, lo = all.min { $0.1 < $1.1 }!
        let sum = all.reduce(0) { $0 + base + $1.1 / 1000 }

        var r = BatteryProbeReport(startedAt: start)
        for (i, step) in BatteryProbePlan.core.enumerated() {
            var p: [UInt8]?
            switch (step.group, step.request) {
            case (.cell, _):
                let n = step.index!
                p = n <= cellCount ? be((base + offset(n) / 1000 - 1) * 1000, 2) : [0x0F, 0xFE]
            case (_, "221E3B"): p = be(sum * 4, 2)
            case (_, "221E3D"): p = be((1500 - amps) * 100, 4)
            case (_, "221E33"): p = be((base + hi.1 / 1000) * 4096, 2) + [0, UInt8(hi.0)]
            case (_, "221E34"): p = be((base + lo.1 / 1000) * 4096, 2) + [0, UInt8(lo.0)]
            case (_, "22028C"): p = be((soc + 6.1947) / 0.4425, 1)
            case (.temperature, _) where step.index != nil: p = be((tempC + 40) * 8, 2)
            case (_, "22F187"): p = Array(partNumber.utf8)
            case (_, "22295A"): p = be(Double(odometerKm), 3)
            case (_, "222AB2"): p = be(capacityKWh * 1_310_770, 4)
            case (.faults, _): p = faults
            default: p = nil
            }
            r.results.append(.init(step: step, at: start.addingTimeInterval(Double(i) * 0.06),
                                   outcome: p.map { .answered($0) } ?? .failed("No data")))
        }
        return r
    }

    /// Eight roughly monthly tests of a healthy car, one of them in a cold spell.
    static func demoHistory(endingAt end: Date) -> [BatteryProbeReport] {
        let temps = [22.0, 27, 30, 26, 24, 19, 4, 21]
        let caps = [72.9, 72.8, 72.8, 72.5, 72.4, 72.2, 70.9, 72.1]
        return temps.indices.map { i in
            synthetic(at: end.addingTimeInterval(Double(i - 7) * 30.4 * 86400), capacityKWh: caps[i],
                      soc: 66 + Double(i % 3) * 4, tempC: temps[i],
                      offsetsMV: [69: -6.5 - Double(i % 3) * 0.7, 96: -5 - Double(i % 2), 67: -4, 19: 3, 42: 2.6],
                      odometerKm: 21_000 + i * 1_300)
        }
    }
}
