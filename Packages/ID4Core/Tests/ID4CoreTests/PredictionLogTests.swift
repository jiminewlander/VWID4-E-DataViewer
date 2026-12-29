import XCTest
@testable import ID4Core

final class PredictionLogTests: XCTestCase {
    private let estimator = PhysicsTripEstimator()
    private var input = TripInput(distanceMi: 1, cruiseMph: 65, outsideTempF: 45, headwindMph: 0, hvacKW: 1, hvacOn: true,
                                  startSoCPercent: 70, airDensityRatio: 0.84, undirectedWindMph: 5, batteryTempF: 50)

    private func now(_ mi: Double, kph: Double = 50, soc: Double? = 70, fromCar: Bool = true) -> PredictionRecorder.Now {
        var n = PredictionRecorder.Now(energy: EnergyModel(), shownRangeMi: 210)
        n.driveDistanceMi = mi; n.speedKph = kph; n.socPercent = soc
        n.remainingKWh = 46.7; n.remainingFromCar = fromCar
        return n
    }

    private func feed(_ r: inout PredictionRecorder, _ n: PredictionRecorder.Now, trip: TripTracker? = nil) -> [String] {
        r.update(n, trip: trip, arrivalSoC: 41.24, input: input, estimator: estimator)
    }

    private func value(_ key: String, in line: String) -> String? {
        line.split(separator: " ").first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) }
    }

    func testStartWaitsForMovementThenTicksEveryMile() {
        var r = PredictionRecorder()
        XCTAssertEqual(feed(&r, now(0, kph: 0)), [], "parked: nothing to predict yet")
        let start = feed(&r, now(0.01))
        XCTAssertEqual(start.count, 1)
        XCTAssertTrue(start[0].hasPrefix("start d=0.01 soc=70.0 kwh=46.700 src=2AB8 rng=210 "))
        XCTAssertEqual(feed(&r, now(0.9)), [])
        XCTAssertEqual(feed(&r, now(1.02)).first?.hasPrefix("tick d=1.02 "), true)
        XCTAssertEqual(feed(&r, now(1.5)), [])
        XCTAssertEqual(feed(&r, now(2.03)).count, 1)
    }

    func testStartCurveMatchesTheTripModel() throws {
        var r = PredictionRecorder()
        let line = try XCTUnwrap(feed(&r, now(0.01)).first)
        for mph in PredictionRecorder.curveMph {
            var i = input
            i.cruiseMph = mph
            i.distanceMi = 98   // the logged 10 mi curve must hold for any distance
            let logged = try XCTUnwrap(value("m\(Int(mph))", in: line).flatMap(Double.init))
            XCTAssertEqual(logged, estimator.estimate(i).whPerMi, accuracy: 0.051)
        }
        XCTAssertEqual(value("omni", in: line), "5.0")
        XCTAssertEqual(value("hvac", in: line), "1.00")
    }

    func testStartWaitsForCarEnergyButNotForever() {
        var r = PredictionRecorder()
        XCTAssertEqual(feed(&r, now(5.0, fromCar: false)), [])
        XCTAssertEqual(feed(&r, now(5.2, fromCar: false)), [])
        XCTAssertEqual(feed(&r, now(5.31, fromCar: false)).first?.contains("src=soc"), true)
        XCTAssertEqual(feed(&r, now(5.4)), [], "only one start")
    }

    func testNoSoCNoStart() {
        var r = PredictionRecorder()
        XCTAssertEqual(feed(&r, now(3, soc: nil)), [])
    }

    func testRearmLogsStartAndTripAgain() {
        // BLE drop mid-drive: the new log file needs its own start and the trip it belongs to.
        var r = PredictionRecorder()
        let trip = TripTracker(input: input, estimator: estimator)
        XCTAssertEqual(feed(&r, now(0.01), trip: trip).map { String($0.prefix(5)) }, ["trip ", "start"])
        XCTAssertEqual(feed(&r, now(0.5), trip: trip), [])
        r.rearm()
        XCTAssertEqual(feed(&r, now(4), trip: trip).map { String($0.prefix(5)) }, ["trip ", "start"])
    }

    func testTripIsLoggedWhenChangedEvenWhileParked() {
        var r = PredictionRecorder()
        XCTAssertEqual(feed(&r, now(0, kph: 0)), [])
        r.tripChanged()
        input.distanceMi = 98
        let trip = TripTracker(input: input, estimator: estimator)
        let lines = feed(&r, now(0, kph: 0), trip: trip)
        XCTAssertEqual(lines.count, 1)
        XCTAssertEqual(value("dist", in: lines[0]), "98.0")
        XCTAssertEqual(value("pkwh", in: lines[0]), String(format: "%.3f", trip.projection.totalKWh))
        XCTAssertEqual(feed(&r, now(0, kph: 0), trip: trip), [])
    }

    func testTickCarriesLiveArrival() {
        var r = PredictionRecorder()
        let trip = TripTracker(input: input, estimator: estimator)
        _ = feed(&r, now(0.01), trip: trip)
        XCTAssertEqual(value("tarr", in: feed(&r, now(1.1), trip: trip)[0]), "41.2")
    }

    func testCounterResetKeepsTicking() {
        var r = PredictionRecorder()
        _ = feed(&r, now(6))
        XCTAssertEqual(feed(&r, now(0.1)), [])   // new drive without a rearm
        XCTAssertEqual(feed(&r, now(1.2)).count, 1)
    }

    func testRemainingIsFromCarOnlyWhileFresh() {
        let t0 = Date(timeIntervalSince1970: 1_000_000)
        var e = EnergyModel()
        e.ingest(TelemetrySample(timestamp: t0, values: [.socPercent: 50]))
        XCTAssertFalse(e.remainingIsFromCar)
        e.ingest(TelemetrySample(timestamp: t0 + 1, values: [.energyContentKWh: 33]))
        XCTAssertTrue(e.remainingIsFromCar)
        XCTAssertEqual(e.remainingKWh, 33)
        e.ingest(TelemetrySample(timestamp: t0 + 200, values: [.socPercent: 50]))
        XCTAssertFalse(e.remainingIsFromCar)
        XCTAssertEqual(e.remainingKWh!, 33.35, accuracy: 0.001)
    }
}
