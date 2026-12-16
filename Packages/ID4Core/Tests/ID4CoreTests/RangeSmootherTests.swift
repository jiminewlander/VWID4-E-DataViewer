import XCTest
@testable import ID4Core

final class RangeSmootherTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 2_000_000)

    func testFirstValueShowsImmediately() {
        var r = RangeSmoother()
        XCTAssertEqual(r.update(222.4, at: t0), 222)
        XCTAssertNil(RangeSmoother().shown)
    }

    func testJitterStaysPut() {
        // 2026-12-16 drive: raw 222 -> 220 within a minute. Alternating +/-2 mi every 5 s must not move the number.
        var r = RangeSmoother()
        r.update(221, at: t0)
        for i in 1...60 {
            r.update(i.isMultiple(of: 2) ? 223 : 219, at: t0.addingTimeInterval(Double(i) * 5))
            XCTAssertEqual(r.shown, 221)
        }
    }

    func testRealDropComesThrough() {
        // A sustained 10 mi drop shows within a few minutes, in steps no smaller than the deadband.
        var r = RangeSmoother()
        r.update(220, at: t0)
        var shownValues: Set<Double> = [220]
        for i in 1...120 { if let s = r.update(210, at: t0.addingTimeInterval(Double(i) * 5)) { shownValues.insert(s) } }
        XCTAssertLessThanOrEqual(r.shown!, 211)
        XCTAssertLessThan(shownValues.count, 9, "steps, not a mile-by-mile tick")
    }

    func testLongGapJumps() {
        var r = RangeSmoother()
        r.update(150, at: t0)
        XCTAssertEqual(r.update(230, at: t0.addingTimeInterval(8 * 3600)), 230, "overnight charge: no slow ease-in")
    }

    func testIgnoresNil() {
        var r = RangeSmoother()
        r.update(200, at: t0)
        XCTAssertEqual(r.update(nil, at: t0.addingTimeInterval(5)), 200)
        XCTAssertEqual(r.update(.nan, at: t0.addingTimeInterval(10)), 200)
    }
}
