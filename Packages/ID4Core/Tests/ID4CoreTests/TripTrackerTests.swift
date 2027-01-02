import XCTest
@testable import ID4Core

final class TripTrackerTests: XCTestCase {
    private let input = TripInput(distanceMi: 100, cruiseMph: 60, outsideTempF: 34, headwindMph: 5,
                                  hvacKW: 2, hvacOn: true, startSoCPercent: 90)
    private let est = PhysicsTripEstimator()

    func testProjectionIsLinearFromStartToArrival() {
        let t = TripTracker(input: input, estimator: est)
        XCTAssertEqual(t.projectedSoC(atMi: 0), 90, accuracy: 1e-9)
        XCTAssertEqual(t.projectedSoC(atMi: 100), t.projectedArrivalSoC, accuracy: 1e-9)
        XCTAssertEqual(t.projectedSoC(atMi: 50), (90 + t.projectedArrivalSoC) / 2, accuracy: 1e-9)
        XCTAssertEqual(t.projectedSoC(atMi: 500), t.projectedArrivalSoC, accuracy: 1e-9)  // clamped
    }

    func testOnProjectionGivesZeroDeltaAndUnchangedLiveArrival() {
        var t = TripTracker(input: input, estimator: est)
        let perMiKWh = t.projection.totalKWh / 100
        let t0 = Date(timeIntervalSince1970: 0)
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 90, at: t0)
        for mi in 1...40 {
            let d = Double(mi)
            t.update(driveDistanceMi: d, driveEnergyKWh: d * perMiKWh, driveHvacKWh: d * 0.03,
                     socPercent: t.projectedSoC(atMi: d), at: t0.addingTimeInterval(d * 20))
        }
        XCTAssertEqual(t.drivenMi, 40, accuracy: 1e-9)
        XCTAssertEqual(t.deltaVsProjectionPercent, 0, accuracy: 1e-9)
        XCTAssertEqual(t.adaptationFactor, 1, accuracy: 1e-9)
        XCTAssertEqual(t.liveArrivalSoC(estimator: est), t.projectedArrivalSoC, accuracy: 1e-6)
    }

    func testUsingLessThanProjectedRaisesLiveArrival() {
        var t = TripTracker(input: input, estimator: est)
        let t0 = Date(timeIntervalSince1970: 0)
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 90, at: t0)
        let thrifty = t.projection.totalKWh / 100 * 0.8
        for mi in 1...50 {
            let d = Double(mi)
            t.update(driveDistanceMi: d, driveEnergyKWh: d * thrifty, driveHvacKWh: 0, socPercent: nil,
                     at: t0.addingTimeInterval(d * 20))
        }
        XCTAssertLessThan(t.deltaVsProjectionPercent, 0)
        XCTAssertLessThan(t.adaptationFactor, 1)
        XCTAssertGreaterThan(t.liveArrivalSoC(estimator: est), t.projectedArrivalSoC)
        XCTAssertTrue(t.bands().allSatisfy(\.betterThanProjection))
    }

    func testCounterResetRebasesInsteadOfGoingBackwards() {
        var t = TripTracker(input: input, estimator: est)
        let t0 = Date(timeIntervalSince1970: 0)
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 90, at: t0)
        t.update(driveDistanceMi: 10, driveEnergyKWh: 3, driveHvacKWh: 0.3, socPercent: 86, at: t0 + 10)
        // Reconnect: EnergyModel counters back to 0.
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 86, at: t0 + 20)
        t.update(driveDistanceMi: 5, driveEnergyKWh: 1.5, driveHvacKWh: 0.1, socPercent: 84, at: t0 + 30)
        XCTAssertEqual(t.drivenMi, 15, accuracy: 1e-9)
        XCTAssertEqual(t.packKWh, 4.5, accuracy: 1e-9)
        XCTAssertEqual(t.climateKWh, 0.4, accuracy: 1e-9)
    }

    func testCategoriesSumToPackEnergy() {
        let s = TripTracker.simulated(input: input, estimator: est, drivenMi: 30)
        let t = s.tracker
        XCTAssertGreaterThanOrEqual(t.drivenMi, 30)
        let actual = t.categories.compactMap(\.actualPercent).reduce(0, +)
        XCTAssertEqual(actual, t.packKWh / t.usableKWh * 100, accuracy: 1e-9)
        let projected = t.categories.map(\.projectedPercent).reduce(0, +)
        XCTAssertEqual(projected, t.projectedConsumedPercent, accuracy: 1e-6)
        XCTAssertNil(t.categories.first { $0.category == .conditioning }?.actualPercent)
        XCTAssertGreaterThan(t.categories.first { $0.category == .climate }!.actualPercent!, 0)
        XCTAssertLessThan(s.endSoCPercent, 90)
        XCTAssertEqual(t.currentSoCPercent, s.endSoCPercent, accuracy: 0.01)
        XCTAssertGreaterThan(t.points.count, 100)
    }

    func testConditioningBucketUsesBatteryHeaterAndKeepsSum() {
        var t = TripTracker(input: input, estimator: est)
        let t0 = Date(timeIntervalSince1970: 0)
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, driveConditioningKWh: 0, socPercent: 90, at: t0)
        t.update(driveDistanceMi: 5, driveEnergyKWh: 2.0, driveHvacKWh: 0.6, driveConditioningKWh: 0.25,
                 socPercent: 87.5, at: t0 + 20)
        XCTAssertEqual(t.conditioningKWh!, 0.25, accuracy: 1e-9)
        let byCat = Dictionary(uniqueKeysWithValues: t.categories.map { ($0.category, $0.actualPercent) })
        XCTAssertEqual(byCat[.conditioning]!!, 0.25 / t.usableKWh * 100, accuracy: 1e-9)
        let sum = t.categories.compactMap(\.actualPercent).reduce(0, +)
        XCTAssertEqual(sum, t.packKWh / t.usableKWh * 100, accuracy: 1e-9)
    }

    func testLiveHvacOverrideMovesReprojection() {
        var t = TripTracker(input: input, estimator: est)
        let t0 = Date(timeIntervalSince1970: 0)
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 90, at: t0)
        var hot = input; hot.hvacKW = 6
        var off = input; off.hvacKW = 0; off.hvacOn = false
        XCTAssertLessThan(t.liveArrivalSoC(estimator: est, overrides: hot), t.liveArrivalSoC(estimator: est))
        XCTAssertGreaterThan(t.liveArrivalSoC(estimator: est, overrides: off), t.liveArrivalSoC(estimator: est))
    }

    func testLiveArrivalCountsOnlyTheClimbStillAhead() {
        var i = input
        i.distanceMi = 100
        i.netClimbM = 400
        var t = TripTracker(input: i, estimator: est)
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: i.startSoCPercent, at: t0)
        XCTAssertEqual(t.liveArrivalSoC(estimator: est), t.projectedArrivalSoC, accuracy: 1e-9)
        // Halfway and exactly on projection: the arrival estimate must not move.
        t.update(driveDistanceMi: 50, driveEnergyKWh: t.projection.totalKWh / 2, driveHvacKWh: 0,
                 socPercent: t.projectedSoC(atMi: 50), at: t0 + 10)
        XCTAssertEqual(t.liveArrivalSoC(estimator: est), t.projectedArrivalSoC, accuracy: 1e-6)
    }

    func testStartGateWaitsForFreshReadingsThenFiresOnce() {
        func s(_ v: [TelemetryField: Double]) -> TelemetrySample { TelemetrySample(values: v) }
        var g = TripStartGate(waiting: true)
        XCTAssertFalse(g.update(s([.packVoltage: 380])))
        XCTAssertFalse(g.update(s([.socPercent: 73.5])), "pack temperature still to come")
        XCTAssertTrue(g.update(s([.packTempMinC: 10.6])))
        XCTAssertFalse(g.update(s([.socPercent: 73.0])), "only once")

        var moving = TripStartGate(waiting: true)
        XCTAssertFalse(moving.update(s([.speedKph: 20])), "no charge reading, nothing to start from")
        XCTAssertTrue(moving.update(s([.socPercent: 73.5, .speedKph: 20])))

        var live = TripStartGate(waiting: false)
        XCTAssertFalse(live.update(s([.socPercent: 73.5, .packTempMinC: 10])))
    }

    func testAssumedStartChargeSkewsArrivalAndRealStartFixesIt() {
        // The 2026-12-30 drive home: 80% assumed, 73.5% real.
        let t0 = Date(timeIntervalSince1970: 0)
        func arrival(start: Double) -> (live: Double, projected: Double) {
            var i = input
            i.distanceMi = 10.8
            i.startSoCPercent = start
            var t = TripTracker(input: i, estimator: est)
            t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 73.5, at: t0)
            let used = t.projection.totalKWh / t.usableKWh * 100
            t.update(driveDistanceMi: 5.4, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 73.5 - used / 2, at: t0 + 10)
            return (t.liveArrivalSoC(estimator: est), 73.5 - used)
        }
        XCTAssertEqual(arrival(start: 73.5).live, arrival(start: 73.5).projected, accuracy: 1e-6)
        XCTAssertLessThan(arrival(start: 80).live, arrival(start: 80).projected - 0.5)
    }

    private func tripDriven(_ miles: Double, of distance: Double) -> TripTracker {
        var i = input
        i.distanceMi = distance
        var t = TripTracker(input: i, estimator: est)
        let t0 = Date(timeIntervalSince1970: 0)
        t.update(driveDistanceMi: 0, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 80, at: t0)
        t.update(driveDistanceMi: miles, driveEnergyKWh: 0, driveHvacKWh: 0, socPercent: 79, at: t0 + 10)
        return t
    }

    func testDistanceCoveredAllowsForRouteMismatchButNotEarlyStops() {
        XCTAssertTrue(tripDriven(1.77, of: 1.47).isDistanceCovered, "2027-01-01 errand")
        XCTAssertTrue(tripDriven(10.3, of: 10.8).isDistanceCovered, "2026-12-30 drive home")
        XCTAssertFalse(tripDriven(1.2, of: 1.47).isDistanceCovered)
        XCTAssertFalse(tripDriven(97, of: 100).isDistanceCovered, "a long trip isn't over 3 mi out")
        XCTAssertFalse(tripDriven(0, of: 0.1).isDistanceCovered, "not before it has started")
    }

    func testArrivalNeedsDistanceAndAMinuteStandingStill() {
        let t0 = Date(timeIntervalSince1970: 0)
        func s(_ sec: Double, _ kph: Double?) -> TelemetrySample {
            TelemetrySample(timestamp: t0 + sec, values: kph.map { [.speedKph: $0] } ?? [.packVoltage: 380])
        }
        var g = TripArrivalGate()
        XCTAssertFalse(g.update(s(0, 0), distanceCovered: false))
        XCTAssertFalse(g.update(s(300, 0), distanceCovered: false), "a long stop midway")
        XCTAssertFalse(g.update(s(310, 40), distanceCovered: true), "still driving")
        XCTAssertFalse(g.update(s(320, 0), distanceCovered: true))
        XCTAssertFalse(g.update(s(365, 0), distanceCovered: true), "red light near the destination")
        XCTAssertFalse(g.update(s(370, 20), distanceCovered: true))
        XCTAssertFalse(g.update(s(380, 0), distanceCovered: true), "the minute starts over")
        XCTAssertFalse(g.update(s(445, nil), distanceCovered: true), "only a fresh speed reading counts")
        XCTAssertTrue(g.update(s(446, 0), distanceCovered: true))
    }
}
