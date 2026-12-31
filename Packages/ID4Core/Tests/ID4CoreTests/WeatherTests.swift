import XCTest
@testable import ID4Core

final class AirPhysicsTests: XCTestCase {
    func testISASeaLevelDensity() {
        XCTAssertEqual(AirPhysics.density(tempC: 15, pressureHPa: 1013.25), 1.225, accuracy: 0.001)
    }

    func testAlbuquerquePressureAndDensity() {
        // ~1,620 m: ~833 hPa, ~18% thinner air than ISA sea level.
        let p = AirPhysics.standardPressureHPa(elevationM: 1620)
        XCTAssertEqual(p, 833, accuracy: 3)
        XCTAssertEqual(AirPhysics.densityRatio(tempC: 15, pressureHPa: p), 0.82, accuracy: 0.01)
    }

    func testColdAirIsDenser() {
        let warm = AirPhysics.density(tempC: 25, pressureHPa: 1013.25)
        let cold = AirPhysics.density(tempC: -10, pressureHPa: 1013.25)
        XCTAssertEqual(cold / warm, 1.13, accuracy: 0.01)
    }

    func testHumidityLowersDensitySlightly() {
        let dry = AirPhysics.density(tempC: 30, pressureHPa: 1000)
        let wet = AirPhysics.density(tempC: 30, pressureHPa: 1000, relativeHumidity: 100)
        XCTAssertLessThan(wet, dry)
        XCTAssertGreaterThan(wet / dry, 0.97)
    }

    func testWindGeometry() {
        // Wind FROM north, driving TO north = full headwind.
        XCTAssertEqual(AirPhysics.headwind(speed: 10, windFromDeg: 0, headingDeg: 0), 10, accuracy: 1e-9)
        XCTAssertEqual(AirPhysics.headwind(speed: 10, windFromDeg: 0, headingDeg: 180), -10, accuracy: 1e-9)
        XCTAssertEqual(AirPhysics.headwind(speed: 10, windFromDeg: 0, headingDeg: 90), 0, accuracy: 1e-9)
        XCTAssertEqual(AirPhysics.crosswind(speed: 10, windFromDeg: 0, headingDeg: 90), 10, accuracy: 1e-9)
        // SW wind (from 225) while driving NE (45) is a tailwind.
        XCTAssertEqual(AirPhysics.headwind(speed: 10, windFromDeg: 225, headingDeg: 45), -10, accuracy: 1e-9)
    }

    func testCabinClimatePTC() {
        let c = CabinClimate()
        // UA 80 W/K (2026-12-15 car data): 1.68 kW of heat at 0 °C ambient / 21 °C setpoint; PTC COP 0.95 → ~1.77 kW electric.
        XCTAssertEqual(c.steadyStateKW(outsideC: 0), 80 * 21 / 0.95 / 1000, accuracy: 0.01)
        XCTAssertEqual(c.steadyStateKW(outsideC: 21), 0, accuracy: 1e-9)
        let shade = c.steadyStateKW(outsideC: 35, solarFraction: 0)
        let sun = c.steadyStateKW(outsideC: 35, solarFraction: 1)
        XCTAssertEqual(shade, 80 * 14 / 2.5 / 1000, accuracy: 0.01)
        XCTAssertEqual(sun - shade, 0.2, accuracy: 0.01)
    }
}

final class PhysicsTripEstimatorTests: XCTestCase {
    let est = PhysicsTripEstimator()

    func input(mph: Double = 65, tempF: Double = 68, density: Double = 1, head: Double = 0, omni: Double = 0,
               hvacKW: Double = 0, battF: Double? = nil) -> TripInput {
        TripInput(distanceMi: 100, cruiseMph: mph, outsideTempF: tempF, headwindMph: head,
                  hvacKW: hvacKW, hvacOn: hvacKW > 0, startSoCPercent: 90, usableKWh: 77,
                  airDensityRatio: density, undirectedWindMph: omni, batteryTempF: battF)
    }

    func ratio(tempF: Double, hPa: Double) -> Double {
        AirPhysics.densityRatio(tempC: Units.fToC(tempF), pressureHPa: hPa)
    }

    func testDocSanityCheckSeaLevel65() {
        // Car-fit params (CdA 0.55, Crr 0.0095, 2026-12-15; 0.5 kW moving loss, 2026-12-21;
        // 8 Wh/mi freeway stop-and-go, 2026-12-29): 65 mph, 20 °C,
        // sea level, no wind → ~261 Wh/mi incl. aux with a warm pack (0.3 kW, 2026-12-30).
        // (256 before stop-and-go; doc prior with CdA 0.71 was ~284).
        let e = est.estimate(input(density: ratio(tempF: 68, hPa: 1013.25)))
        XCTAssertFalse(e.isPlaceholder)
        XCTAssertEqual(e.whPerMi, 261, accuracy: 4)
        XCTAssertEqual(e.breakdown.map(\.kWh).reduce(0, +), e.totalKWh, accuracy: 1e-9)
    }

    func testAlbuquerqueAltitude() {
        // ~18% thinner air drops 65 mph from ~261 to ~236 Wh/mi (68 °F so no cold-battery term). The Dec 16
        // freeway up/down pair averaged within ~5% of this once grade is taken out (wind unknown).
        let e = est.estimate(input(tempF: 68, density: ratio(tempF: 68, hPa: 833)))
        XCTAssertEqual(e.whPerMi, 236, accuracy: 4)
    }

    func testHeadwindCostsMoreThanTailwindSaves() {
        let still = est.estimate(input()).totalKWh
        let head = est.estimate(input(head: 10)).totalKWh
        let tail = est.estimate(input(head: -10)).totalKWh
        XCTAssertGreaterThan(head, still)
        XCTAssertLessThan(tail, still)
        XCTAssertGreaterThan(head + tail, 2 * still)   // v² is convex: out-and-back with wind costs net energy
    }

    func testUndirectedWindEqualsHeadingAverage() {
        // E[(v + w cosθ)²] over N/E/S/W == v² + w²/2 exactly.
        let w = 12.0
        let compass = [w, 0, -w, 0].map { est.estimate(input(head: $0)).totalKWh }
        let mean = compass.reduce(0, +) / 4
        XCTAssertEqual(est.estimate(input(omni: w)).totalKWh, mean, accuracy: 1e-9)
        XCTAssertGreaterThan(mean, est.estimate(input()).totalKWh)
    }

    func testExtremeTailwindDoesNotGoNegative() {
        let e = est.estimate(input(mph: 20, head: -60))
        XCTAssertGreaterThan(e.totalKWh, 0)
    }

    func testHVACIsTimeBased() {
        // Same 2.6 kW over 100 mi: 25 mph takes 2.6× as long as 65 mph.
        let fast = est.estimate(input(mph: 65, hvacKW: 2.6))
        let slow = est.estimate(input(mph: 25, hvacKW: 2.6))
        let hvac: (TripEstimate) -> Double = { $0.breakdown.first { $0.label == "Cabin HVAC" }!.kWh }
        XCTAssertEqual(hvac(slow) / hvac(fast), 65.0 / 25.0, accuracy: 1e-9)
        XCTAssertEqual(hvac(fast) * 1000 / 100, 40, accuracy: 1)   // doc: ~40 Wh/mi at 65 mph
    }

    func testMovingLossIsTimeBasedAndInDriving() {
        var noLoss = VehicleParams(); noLoss.drivetrainLossKW = 0; noLoss.drivetrainLossWarmKW = 0
        let base = PhysicsTripEstimator(params: noLoss)
        // Cold pack: 100 mi at 25 mph = 4 h x 0.5 kW = 2.0 kWh; warm pack 0.3 kW = 1.2 kWh. Booked under Driving,
        // not a new line. Blended between 8 and 10 C so the estimate doesn't jump mid-drive.
        for (packC, kw) in [(2.0, 0.5), (8, 0.5), (9, 0.4), (10, 0.3), (30, 0.3)] {
            for mph in [25.0, 65.0] {
                var i = input(mph: mph); i.batteryTempF = Units.cToF(packC)
                let extra = est.estimate(i).kWh(.driving) - base.estimate(i).kWh(.driving)
                XCTAssertEqual(extra, kw * 100 / mph, accuracy: 1e-9, "\(packC) C, \(mph) mph")
            }
        }
        XCTAssertEqual(est.estimate(input()).breakdown.count, base.estimate(input()).breakdown.count)
    }

    func testStopAndGoIsATownCost() {
        var none = VehicleParams(); none.stopGoTownWhPerMi = 0; none.stopGoFreewayWhPerMi = 0
        let steady = PhysicsTripEstimator(params: none)
        for (mph, wh) in [(15.0, 48.0), (25, 48), (45, 48), (52.5, 28), (60, 8), (75, 8)] {
            let i = input(mph: mph)
            XCTAssertEqual(est.estimate(i).whPerMi - steady.estimate(i).whPerMi, wh, accuracy: 1e-9, "\(mph) mph")
            XCTAssertEqual(est.estimate(i).breakdown.first { $0.label == "Stop-and-go" }!.kWh, wh / 10, accuracy: 1e-9)
        }
    }

    func testNetClimb() {
        let flat = est.estimate(input(mph: 25))
        XCTAssertNil(flat.breakdown.first { $0.kind == .climb }, "no destination, no line")
        // 2150 kg x 9.81 x 55 m = 0.322 kWh: all of it going up, 90% back coming down.
        for (m, kWh, label) in [(55.0, 0.322, "Climb"), (-55, -0.290, "Descent")] {
            var i = input(mph: 25)
            i.netClimbM = m
            let e = est.estimate(i)
            XCTAssertEqual(e.totalKWh - flat.totalKWh, kWh, accuracy: 0.001)
            XCTAssertEqual(e.breakdown.first { $0.kind == .climb }?.label, label)
            XCTAssertEqual(e.breakdown.map(\.kWh).reduce(0, +), e.totalKWh, accuracy: 1e-9)
        }
    }

    func testColdBatteryPenalty() {
        let warm = est.estimate(input(tempF: 68))
        let cold = est.estimate(input(tempF: 32))
        let line = cold.breakdown.first { $0.label == "Cold battery" }!.kWh
        let drive = cold.breakdown.prefix(2).map(\.kWh).reduce(0, +)
        // 32 °F = 0 °C pack: 0.006/°C below 8 °C (refit to three Dec 14/15 car drives).
        XCTAssertEqual(line / drive, 0.006 * 8, accuracy: 1e-6)
        XCTAssertEqual(warm.breakdown.first { $0.label == "Cold battery" }!.kWh, 0)
        // Warm pack (preconditioned on the plug) removes it.
        let precond = est.estimate(input(tempF: 32, battF: 70))
        XCTAssertEqual(precond.breakdown.first { $0.label == "Cold battery" }!.kWh, 0)
    }
}

final class WeatherParsingTests: XCTestCase {
    let cell = WeatherCell(latitude: 35.0844, longitude: -106.6504)

    func testCellRounding() {
        XCTAssertEqual(cell.description, "35.1,-106.7")
        XCTAssertEqual(WeatherCell(latitude: 35.12, longitude: -106.66), cell)
    }

    static let openMeteoJSON = """
    {"latitude":35.1,"longitude":-106.7,"elevation":1619.0,
     "hourly":{"time":[1797000000,1797003600],
      "temperature_2m":[2.5,4.0],"relative_humidity_2m":[40,35],
      "wind_speed_10m":[6.0,8.0],"wind_direction_10m":[225,270],
      "surface_pressure":[834.2,833.9],"cloud_cover":[10,null],"is_day":[0,1]}}
    """

    func testOpenMeteoParse() throws {
        let f = try OpenMeteo.parse(Data(Self.openMeteoJSON.utf8), cell: cell, fetchedAt: Date(timeIntervalSince1970: 1797000000))
        XCTAssertEqual(f.source, .openMeteo)
        XCTAssertEqual(f.elevationM, 1619)
        XCTAssertEqual(f.hours.count, 2)
        let h = f.hours[0]
        XCTAssertEqual(h.temperatureC, 2.5)
        XCTAssertEqual(h.windSpeedMps, 6)
        XCTAssertEqual(h.windFromDeg, 225)
        XCTAssertEqual(h.surfacePressureHPa, 834.2)
        XCTAssertEqual(h.isDay, false)
        XCTAssertEqual(h.solarFraction, 0)
        XCTAssertNil(f.hours[1].cloudCoverPercent)
        XCTAssertEqual(h.roadWindMps, 4.2, accuracy: 1e-9)
    }

    func testOpenMeteoRequestUsesSIAndCellCentre() {
        let r = OpenMeteo.request(cell: cell, base: URL(string: "http://homelab:8080")!)
        let q = r.url!.absoluteString
        XCTAssertTrue(q.hasPrefix("http://homelab:8080/v1/forecast?"))
        XCTAssertTrue(q.contains("latitude=35.1"))
        XCTAssertTrue(q.contains("longitude=-106.7"))
        XCTAssertTrue(q.contains("wind_speed_unit=ms"))
        XCTAssertTrue(q.contains("surface_pressure"))
    }

    static let nwsHourlyJSON = """
    {"properties":{"elevation":{"unitCode":"wmoUnit:m","value":1615.4},
     "periods":[
      {"startTime":"2026-12-10T13:00:00-07:00","temperature":41,"temperatureUnit":"F",
       "windSpeed":"5 to 15 mph","windDirection":"SW","relativeHumidity":{"value":30}},
      {"startTime":"2026-12-10T14:00:00-07:00","temperature":43,"temperatureUnit":"F",
       "windSpeed":"10 mph","windDirection":"WNW","relativeHumidity":{"value":28}}]}}
    """

    func testNWSParse() throws {
        let f = try NWS.parseHourly(Data(Self.nwsHourlyJSON.utf8), cell: cell, fetchedAt: Date())
        XCTAssertEqual(f.source, .nws)
        XCTAssertEqual(f.elevationM ?? 0, 1615.4, accuracy: 1e-9)
        let h = f.hours[0]
        XCTAssertEqual(h.temperatureC, 5, accuracy: 0.01)
        XCTAssertEqual(h.windSpeedMps, 10 * 0.44704, accuracy: 1e-9)   // mean of 5–15 mph
        XCTAssertEqual(h.windFromDeg, 225)
        XCTAssertEqual(f.hours[1].windFromDeg, 292.5)
        XCTAssertNil(h.surfacePressureHPa)
        // No pressure from NWS → ISA at grid elevation.
        XCTAssertEqual(f.pressureHPa(for: h, fallbackElevationM: 0), 835, accuracy: 3)
        XCTAssertEqual(h.time, ISO8601DateFormatter().date(from: "2026-12-10T20:00:00Z"))
    }

    func testNWSPointsParse() throws {
        let json = #"{"properties":{"forecastHourly":"https://api.weather.gov/gridpoints/ABQ/51,45/forecast/hourly"}}"#
        XCTAssertEqual(try NWS.parseForecastURL(Data(json.utf8)).absoluteString,
                       "https://api.weather.gov/gridpoints/ABQ/51,45/forecast/hourly")
    }

    func testForecastAverageAndNearest() {
        let t0 = Date(timeIntervalSince1970: 1_800_000_000)
        let f = WeatherForecast(cell: cell, source: .openMeteo, fetchedAt: t0, elevationM: nil, hours: [
            WeatherSnapshot(time: t0, temperatureC: 0, windSpeedMps: 4, windFromDeg: 350),
            WeatherSnapshot(time: t0 + 3600, temperatureC: 10, windSpeedMps: 8, windFromDeg: 10),
            WeatherSnapshot(time: t0 + 7200, temperatureC: 20, windSpeedMps: 6, windFromDeg: 90),
        ])
        XCTAssertEqual(f.snapshot(at: t0 + 3000)?.temperatureC, 10)
        XCTAssertNil(f.snapshot(at: t0 + 6 * 3600))
        let a = f.average(from: t0, duration: 3600)!
        XCTAssertEqual(a.temperatureC, 5, accuracy: 1e-9)
        XCTAssertEqual(a.windSpeedMps, 6, accuracy: 1e-9)
        // Vector mean of 350° and 10° is north, not 180°.
        XCTAssertTrue(a.windFromDeg < 10 || a.windFromDeg > 350)
    }
}

final class WeatherServiceTests: XCTestCase {
    actor Counter {
        var urls: [String] = []
        func add(_ u: String) { urls.append(u) }
    }

    final class Clock: @unchecked Sendable {
        var now: Date
        init(_ d: Date) { now = d }
    }

    static func ok(_ s: String) -> (Data, URLResponse) {
        (Data(s.utf8), HTTPURLResponse(url: URL(string: "https://x")!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    static let t0 = Date(timeIntervalSince1970: 1797000000)

    func testNetClimbLooksUpBothEndsRounded() async {
        let c = Counter()
        let svc = WeatherService(fetch: { r in
            await c.add(r.url!.absoluteString)
            return Self.ok("{\"elevation\":[1622.0,1674.5]}")
        })
        let climb = await svc.netClimbM(from: HeightPoint(latitude: 35.123456, longitude: -106.654321),
                                        to: HeightPoint(latitude: 35.2, longitude: -106.5))
        XCTAssertEqual(climb, 52.5)
        let url = await c.urls.first?.removingPercentEncoding
        XCTAssertEqual(url, "https://api.open-meteo.com/v1/elevation?latitude=35.123,35.200&longitude=-106.654,-106.500")
    }

    func testNetClimbIsNilWhenLookupFails() async {
        let p = HeightPoint(latitude: 35, longitude: -106)
        for body in ["{\"error\":true,\"reason\":\"x\"}", "{\"elevation\":[1622.0]}", "{\"elevation\":[1622.0,null]}"] {
            let climb = await WeatherService(fetch: { _ in Self.ok(body) }).netClimbM(from: p, to: p)
            XCTAssertNil(climb, body)
        }
        let offline = await WeatherService(fetch: { _ in throw URLError(.notConnectedToInternet) }).netClimbM(from: p, to: p)
        XCTAssertNil(offline)
    }

    func testCachesPerCellThenRefreshes() async {
        let c = Counter()
        let clock = Clock(Self.t0)
        let svc = WeatherService(fetch: { r in
            await c.add(r.url!.absoluteString)
            return Self.ok(WeatherParsingTests.openMeteoJSON)
        }, now: { clock.now })

        let a = await svc.forecast(latitude: 35.08, longitude: -106.66)
        let b = await svc.forecast(latitude: 35.11, longitude: -106.66)   // same 0.1° cell
        XCTAssertEqual(a?.forecast.source, .openMeteo)
        XCTAssertEqual(b?.isStale, false)
        var n = await c.urls.count
        XCTAssertEqual(n, 1)

        clock.now = Self.t0 + 31 * 60
        _ = await svc.forecast(latitude: 35.08, longitude: -106.66)
        n = await c.urls.count
        XCTAssertEqual(n, 2)
    }

    func testFallsBackToNWS() async {
        let svc = WeatherService(fetch: { r in
            let u = r.url!.absoluteString
            if u.contains("open-meteo") { throw URLError(.notConnectedToInternet) }
            if u.contains("/points/") {
                XCTAssertNotNil(r.value(forHTTPHeaderField: "User-Agent"))
                return Self.ok(#"{"properties":{"forecastHourly":"https://api.weather.gov/gridpoints/ABQ/1,1/forecast/hourly"}}"#)
            }
            return Self.ok(WeatherParsingTests.nwsHourlyJSON)
        }, now: { ISO8601DateFormatter().date(from: "2026-12-10T20:10:00Z")! })
        let r = await svc.forecast(latitude: 35.08, longitude: -106.66)
        XCTAssertEqual(r?.forecast.source, .nws)
    }

    func testOfflineServesStaleCacheFromDisk() async throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("wx-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        let clock = Clock(Self.t0)

        let online = WeatherService(fetch: { _ in Self.ok(WeatherParsingTests.openMeteoJSON) },
                                    cacheFile: file, now: { clock.now })
        _ = await online.forecast(latitude: 35.08, longitude: -106.66)

        // New process, no network, 45 min later.
        clock.now = Self.t0 + 45 * 60
        let offline = WeatherService(fetch: { _ in throw URLError(.notConnectedToInternet) },
                                     cacheFile: file, now: { clock.now })
        let r = await offline.forecast(latitude: 35.08, longitude: -106.66)
        XCTAssertEqual(r?.isStale, true)
        XCTAssertEqual(r?.forecast.hours.count, 2)

        // Nothing cached for another cell → nil, caller falls back to altitude default.
        let none = await offline.forecast(latitude: 40, longitude: -105)
        XCTAssertNil(none)
    }

    func testHTTPErrorIsFailure() async {
        let svc = WeatherService(fetch: { r in
            (Data(), HTTPURLResponse(url: r.url!, statusCode: 429, httpVersion: nil, headerFields: nil)!)
        }, useNWS: false, now: { Self.t0 })
        let r = await svc.forecast(latitude: 35.08, longitude: -106.66)
        XCTAssertNil(r)
    }
}
