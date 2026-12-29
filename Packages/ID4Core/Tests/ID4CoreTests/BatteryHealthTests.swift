import XCTest
@testable import ID4Core

final class BatteryHealthTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)
    private func day(_ d: Double) -> Date { t0.addingTimeInterval(d * 86400) }
    private func health(_ r: [BatteryProbeReport]) -> BatteryHealth { .init(readings: r.map(BatteryReading.init)) }

    func testNoTestsYet() {
        let h = health([])
        XCTAssertEqual(h.verdict.level, .incomplete)
        XCTAssertNil(h.faults)
        XCTAssertTrue(h.isDue(now: t0))
    }

    func testHealthyPackWithKnownFault() throws {
        let h = health([.synthetic(at: t0)])
        XCTAssertEqual(h.verdict.level, .healthy, h.verdict.reason)
        XCTAssertEqual(h.verdict.reason, "All 96 cells are within about 9 mV of each other, with about 93% of the original capacity.")
        XCTAssertEqual(h.verdict.notes, [])
        XCTAssertEqual(h.current?.weakest?.number, 69)
        XCTAssertEqual(try XCTUnwrap(h.current?.odometerKm), 30_000)
        XCTAssertEqual(h.faults?.first?.known?.title, "Communication timeout")
        XCTAssertFalse(h.isDue(now: day(29)))
        XCTAssertTrue(h.isDue(now: day(31)))
    }

    /// Reports from before this screen existed must load, whatever their decoded column says.
    func testCSVRoundTrip() throws {
        var r = BatteryProbeReport.synthetic(at: t0)
        r.results.append(.init(step: .init(group: .faults, label: "Extended, data", ecu: "bms", request: "190600A624FF", decode: .raw),
                               at: t0.addingTimeInterval(20), outcome: .failed("NRC 0x31, \"no\"")))
        r.stoppedEarly = "the car stopped answering, twice"
        let csv = r.csv(appInfo: "test")
        let back = try XCTUnwrap(BatteryProbeReport(csv: csv))
        XCTAssertEqual(back.csv(appInfo: "test"), csv)
        XCTAssertEqual(BatteryReading(back).cells, BatteryReading(r).cells)
        XCTAssertEqual(back.stoppedEarly, r.stoppedEarly)
        XCTAssertNotNil(BatteryProbeReport(csv: csv.replacingOccurrences(of: "\n", with: "\r\n")))
        XCTAssertNotNil(BatteryProbeReport(csv: String(csv.prefix(3000))))   // cut off mid-write
        XCTAssertNil(BatteryProbeReport(csv: "time,speed\n1,2\n"))
        // Written by the first version of the test, which mislabelled the code.
        let old = """
        # started 2026-12-29T18:00:08Z, complete
        seconds,group,ecu,request,pass,label,result,raw_hex,decoded
        16.89,faults,bms,19020D,1,Battery module fault codes,ok,FF00A6242E,P00A6-24 status 2E
        """
        XCTAssertEqual(BatteryProbeReport(csv: old)?.faultCodes?.map(\.number), [42532])
    }

    func testOneBadTestIsNeverADealerVerdict() {
        let bad = [30: -90.0]
        XCTAssertEqual(health([.synthetic(at: t0, offsetsMV: bad)]).verdict.level, .watch)
        // Run twice in a row: still one piece of evidence.
        XCTAssertEqual(health([.synthetic(at: t0, offsetsMV: bad), .synthetic(at: t0.addingTimeInterval(60), offsetsMV: bad)]).verdict.level, .watch)
        XCTAssertEqual(health([.synthetic(at: t0, offsetsMV: bad), .synthetic(at: day(3), offsetsMV: bad)]).verdict.level, .dealer)
        XCTAssertEqual(health([.synthetic(at: t0, offsetsMV: bad), .synthetic(at: day(3))]).verdict.level, .healthy)
    }

    func testConditionsThatSkewAreNotBlamedOnTheBattery() {
        XCTAssertEqual(health([.synthetic(at: t0, soc: 12, offsetsMV: [30: -90])]).verdict.level, .incomplete)
        XCTAssertEqual(health([.synthetic(at: t0, amps: 60)]).verdict.level, .incomplete)
        XCTAssertEqual(health([.synthetic(at: t0, capacityKWh: 52, tempC: 0)]).verdict.level, .incomplete)
        let cold = health([.synthetic(at: t0, tempC: 2)]).verdict
        XCTAssertEqual(cold.level, .healthy)
        XCTAssertTrue(cold.notes.contains { $0.contains("36°F") })
    }

    func testCapacityAgainstWarrantyLimit() {
        XCTAssertEqual(health([.synthetic(at: t0, capacityKWh: 56)]).verdict.level, .watch)      // 73%
        XCTAssertEqual(health([.synthetic(at: t0, capacityKWh: 52)]).verdict.level, .watch)      // 68%, once
        XCTAssertEqual(health([.synthetic(at: t0, capacityKWh: 52), .synthetic(at: day(4), capacityKWh: 52)]).verdict.level, .dealer)
    }

    func testFaults() {
        let unknown: [UInt8] = [0xFF, 0x01, 0x02, 0x03, 0x08], active: [UInt8] = [0xFF, 0x01, 0x02, 0x03, 0x09]
        XCTAssertEqual(health([.synthetic(at: t0, faults: [0xFF])]).verdict.level, .healthy)
        let u = health([.synthetic(at: t0, faults: unknown)])
        XCTAssertEqual(u.verdict.level, .watch)
        XCTAssertNil(u.faults?.first?.known)
        XCTAssertEqual(health([.synthetic(at: t0, faults: active), .synthetic(at: day(2), faults: active)]).verdict.level, .dealer)
        XCTAssertEqual(health([.synthetic(at: t0, faults: [0xFF, 0x00, 0xA6, 0x24, 0x88])]).verdict.level, .dealer)   // warning light
        // The same number from another battery computer is not explained.
        let other = health([.synthetic(at: t0, partNumber: "0Z1915184X")])
        XCTAssertNil(other.faults?.first?.known)
        // Unreadable must not pass as "none".
        let unread = health([.synthetic(at: t0, faults: nil)])
        XCTAssertNil(unread.faults)
        XCTAssertEqual(unread.verdict.level, .incomplete)
        XCTAssertEqual(health([.synthetic(at: t0), .synthetic(at: day(1))]).faults?.first?.seenIn, 2)
    }

    func testIncompleteTestKeepsThePreviousVerdict() {
        var stopped = BatteryProbeReport.synthetic(at: day(1))
        stopped.results = Array(stopped.results.prefix(40))
        stopped.stoppedEarly = "stopped by you"
        XCTAssertEqual(health([stopped]).verdict.level, .incomplete)
        let h = health([.synthetic(at: t0), stopped])
        XCTAssertEqual(h.verdict.level, .healthy)
        XCTAssertEqual(h.current?.date, t0)
        XCTAssertTrue(h.verdict.notes.contains { $0.contains("stopped by you") })
        // One cell that didn't answer.
        var gap = BatteryProbeReport.synthetic(at: t0)
        gap.results.removeAll { $0.step.group == .cell && $0.step.index == 96 }
        XCTAssertNotNil(BatteryReading(gap).cellProblem)
    }

    func testTrend() {
        XCTAssertTrue(health([.synthetic(at: t0), .synthetic(at: t0.addingTimeInterval(60))]).trend.summary.contains("1 test day "))
        func run(_ v: [Double]) -> BatteryHealth {
            health(v.enumerated().map { .synthetic(at: day(Double($0.offset) * 30), offsetsMV: [69: $0.element]) })
        }
        XCTAssertTrue(run([-6, -7, -6, -7, -6]).trend.summary.hasPrefix("Steady"))
        XCTAssertEqual(run([-6, -7, -6, -7, -20]).verdict.level, .healthy)   // one odd test
        let drift = run([-6, -7, -8, -17, -20])
        XCTAssertEqual(drift.verdict.level, .watch)
        XCTAssertTrue(drift.trend.summary.contains("Cell 69"), drift.trend.summary)
        let fade = health([73, 73, 72.8, 69.5, 69].enumerated().map { .synthetic(at: day(Double($0.offset) * 30), capacityKWh: $0.element) })
        XCTAssertEqual(fade.verdict.level, .watch)
        // Same drop, but only because it got cold: not comparable, so no trend is claimed.
        let winter = health([73, 73, 73, 69, 69].enumerated().map {
            .synthetic(at: day(Double($0.offset) * 30), capacityKWh: $0.element, tempC: $0.offset < 3 ? 22 : 2)
        })
        XCTAssertEqual(winter.verdict.level, .healthy)
        XCTAssertEqual(winter.trend.comparable.count, 2)
    }

    /// The load rose from 1 to 10 A while the car was read on 2026-12-29, sinking later cells by ~10 mV.
    func testLoadDriftDuringTheReadIsRemoved() {
        var r = BatteryProbeReport.synthetic(at: t0, offsetsMV: [69: -6])
        let end = r.results.first { $0.step.did == "1E33" && $0.step.pass == 3 }!.at
        for i in r.results.indices {
            let x = r.results[i], sag = min(1, x.at.timeIntervalSince(t0) / end.timeIntervalSince(t0)) * 0.012
            guard case .answered(let p) = x.outcome else { continue }
            let raw = Int(p[0]) << 8 | Int(p.count > 1 ? p[1] : 0)
            let new: Int
            if x.step.group == .cell, raw != 0x0FFE { new = raw - Int((sag * 1000).rounded()) }
            else if x.step.did == "1E33" || x.step.did == "1E34" { new = raw - Int((sag * 4096).rounded()) }
            else { continue }
            r.results[i].outcome = .answered([UInt8(new >> 8), UInt8(new & 0xFF)] + p.dropFirst(2))
        }
        let b = BatteryReading(r)
        XCTAssertEqual(b.weakest?.number, 69)
        XCTAssertEqual(b.weakest!.offsetMV, -6, accuracy: 1.5)
        XCTAssertEqual(b.cell(1)!.offsetMV - b.cell(96)!.offsetMV, 0, accuracy: 3)
    }

    func testDemoHistory() {
        let h = health(BatteryProbeReport.demoHistory(endingAt: t0))
        XCTAssertEqual(h.readings.count, 8)
        XCTAssertEqual(h.verdict.level, .healthy)
        XCTAssertTrue(h.trend.summary.hasPrefix("Steady"), h.trend.summary)
    }
}
