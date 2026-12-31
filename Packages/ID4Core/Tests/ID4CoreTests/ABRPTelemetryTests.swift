import XCTest
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif
@testable import ID4Core

final class ABRPTelemetryTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_800_000_000)

    private func driving() -> TelemetrySample {
        TelemetrySample(timestamp: t0, values: [
            .socPercent: 62, .energyContentKWh: 41.4, .packVoltage: 380, .packCurrent: 40,
            .speedKph: 88.4, .packTempMinC: 8, .packTempMaxC: 10, .outsideTempC: 3,
            .cabinTempC: 19.5, .hvacPowerKW: 1.234, .odometerKm: 12345.67,
        ])
    }

    private func fix(age: TimeInterval = 2) -> GPSFix {
        GPSFix(timestamp: t0.addingTimeInterval(-age), latitude: 10.1234567, longitude: -20.7654321,
               altitudeM: 1650.4, horizontalAccuracyM: 5, verticalAccuracyM: 4, speedKph: 87, courseDeg: 271.6)
    }

    func testDrivingPointUnitsAndSigns() {
        let p = ABRPTelemetry.point(from: driving(), fix: fix(), chargeSessionActive: false, now: t0)
        XCTAssertEqual(p.utc, 1_800_000_000)
        XCTAssertEqual(p.values["soc"], 62)
        XCTAssertEqual(p.values["soe"], 41.4)
        XCTAssertEqual(p.values["power"], 15.2, "380 V x 40 A discharge = +15.2 kW (ABRP: + = output)")
        XCTAssertEqual(p.values["current"], 40)
        XCTAssertEqual(p.values["speed"], 88.4)
        XCTAssertEqual(p.values["batt_temp"], 9)
        XCTAssertEqual(p.values["ext_temp"], 3)
        XCTAssertEqual(p.values["hvac_power"], 1.23)
        XCTAssertEqual(p.values["odometer"], 12345.7)
        XCTAssertEqual(p.values["is_charging"], 0)
        XCTAssertNil(p.values["is_dcfc"])
        XCTAssertEqual(p.values["is_parked"], 0)
        XCTAssertEqual(p.values["lat"], 10.123457)
        XCTAssertEqual(p.values["lon"], -20.765432)
        XCTAssertEqual(p.values["elevation"], 1650)
        XCTAssertEqual(p.values["heading"], 272)
        XCTAssertNil(p.values["capacity"], "2AB2 includes a buffer; don't send it")
        XCTAssertNil(p.values["soh"])
        XCTAssertNil(p.carModel)
    }

    func testStaleOrMissingGPSIsLeftOut() {
        let stale = ABRPTelemetry.point(from: driving(), fix: fix(age: 60), chargeSessionActive: false, now: t0)
        XCTAssertNil(stale.values["lat"])
        XCTAssertNil(stale.values["lon"])
        let none = ABRPTelemetry.point(from: driving(), fix: nil, chargeSessionActive: false, now: t0)
        XCTAssertNil(none.values["lat"])
    }

    func testGPSSpeedFillsInWhenCarSpeedUnavailable() {
        var s = driving()
        s[.speedKph] = nil   // F40D = 255 is mapped to "not available"
        let p = ABRPTelemetry.point(from: s, fix: fix(), chargeSessionActive: false, now: t0)
        XCTAssertEqual(p.values["speed"], 87)
    }

    func testL1ChargingIsChargingNotDC() {
        var s = driving()
        s[.speedKph] = 0
        s[.packCurrent] = -3.2
        s[.carMode] = CarMode.acCharging
        let p = ABRPTelemetry.point(from: s, fix: nil, chargeSessionActive: true, now: t0)
        XCTAssertEqual(p.values["is_charging"], 1)
        XCTAssertEqual(p.values["is_dcfc"], 0)
        XCTAssertEqual(p.values["is_parked"], 1)
        XCTAssertEqual(p.values["power"]!, -1.22, accuracy: 0.001, "negative = into the pack")
    }

    func testPluggedPreheatFromPackIsNotCharging() {
        // Dec 16: 7448 = 4 while preheating after the charge finished; energy came out of the pack.
        var s = driving()
        s[.speedKph] = 0
        s[.packCurrent] = 15
        s[.carMode] = CarMode.acCharging
        let p = ABRPTelemetry.point(from: s, fix: nil, chargeSessionActive: true, now: t0)
        XCTAssertEqual(p.values["is_charging"], 0)
        XCTAssertEqual(p.values["is_parked"], 1)
    }

    func testDCFastCharge() {
        var s = driving()
        s[.speedKph] = 0
        s[.packCurrent] = -250
        let p = ABRPTelemetry.point(from: s, fix: nil, chargeSessionActive: true, now: t0)
        XCTAssertEqual(p.values["is_dcfc"], 1)
    }

    func testJSONHasIntFlagsAndCarModel() throws {
        var p = ABRPTelemetry.point(from: driving(), fix: nil, chargeSessionActive: false, now: t0)
        p.carModel = "volkswagen:id4:test"
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(p.jsonString().utf8)) as? [String: Any])
        XCTAssertEqual(obj["utc"] as? Int, 1_800_000_000)
        XCTAssertEqual(obj["car_model"] as? String, "volkswagen:id4:test")
        XCTAssertTrue(p.jsonString().contains("\"is_charging\":0"))
    }

    func testSendRequestShape() throws {
        let p = ABRPPoint(utc: 1, values: ["soc": 50])
        let r = ABRPTelemetry.sendRequest(point: p, token: "ab+c/d=", apiKey: "KEY-1")
        XCTAssertEqual(r.url, ABRPTelemetry.sendURL)
        XCTAssertEqual(r.httpMethod, "POST")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "APIKEY KEY-1")
        let body = String(decoding: try XCTUnwrap(r.httpBody), as: UTF8.self)
        XCTAssertTrue(body.hasPrefix("token=ab%2Bc%2Fd%3D&tlm="), body)
        XCTAssertTrue(body.contains("%22soc%22%3A50"), body)
        XCTAssertFalse(r.url!.absoluteString.contains("token"), "token never in the URL")
    }

    func testBulkRequestShape() throws {
        let pts = [ABRPPoint(utc: 1, values: ["soc": 50]), ABRPPoint(utc: 6, values: ["soc": 49])]
        let r = ABRPTelemetry.bulkRequest(points: pts, token: "tok", apiKey: "k")
        let obj = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(r.httpBody)) as? [String: Any])
        let data = try XCTUnwrap(obj["data"] as? [[String: Any]])
        XCTAssertEqual(data.first?["token"] as? String, "tok")
        XCTAssertEqual((data.first?["tlm_list"] as? [[String: Any]])?.count, 2)
    }

    func testOutcomes() {
        func o(_ c: Int, _ b: String) -> ABRPTelemetry.Outcome { ABRPTelemetry.outcome(status: c, body: Data(b.utf8)) }
        XCTAssertEqual(o(200, #"{"status":"ok","missing":"..."}"#), .ok)
        if case .rejected = o(401, "") {} else { XCTFail() }
        if case .rejected = o(200, #"{"status":"error","errors":"Invalid token"}"#) {} else { XCTFail() }
        if case .dropped = o(200, #"{"status":"error","errors":"bad utc"}"#) {} else { XCTFail() }
        if case .retry = o(503, "") {} else { XCTFail() }
    }

    func testCadence() {
        var c = ABRPCadence()
        XCTAssertTrue(c.shouldSend(at: t0, parked: false))
        XCTAssertFalse(c.shouldSend(at: t0.addingTimeInterval(4), parked: false))
        XCTAssertTrue(c.shouldSend(at: t0.addingTimeInterval(5), parked: false))
        XCTAssertFalse(c.shouldSend(at: t0.addingTimeInterval(20), parked: true))
        XCTAssertTrue(c.shouldSend(at: t0.addingTimeInterval(35), parked: true))
    }

    func testQueueDropsStaleAndCaps() {
        var q = ABRPQueue()
        q.append(ABRPPoint(utc: Int(t0.timeIntervalSince1970)), now: t0)
        q.append(ABRPPoint(utc: Int(t0.timeIntervalSince1970) + 1000), now: t0.addingTimeInterval(1000))
        XCTAssertEqual(q.count, 1, "first point is older than 15 min")
        XCTAssertEqual(q.droppedCount, 1)
        let base = t0.addingTimeInterval(2000)
        for i in 0..<200 { q.append(ABRPPoint(utc: Int(base.timeIntervalSince1970) + i), now: base.addingTimeInterval(Double(i))) }
        XCTAssertEqual(q.count, ABRPQueue.capacity)
    }

    // MARK: Uploader

    private final class FakeServer: @unchecked Sendable {
        let lock = NSLock()
        var replies: [Result<(Int, String), Error>] = []
        var requests: [URLRequest] = []
        func handle(_ r: URLRequest) throws -> (Data, Int) {
            lock.lock(); defer { lock.unlock() }
            requests.append(r)
            let next = replies.isEmpty ? .success((200, #"{"status":"ok"}"#)) : replies.removeFirst()
            let (code, body) = try next.get()
            return (Data(body.utf8), code)
        }
    }

    func testUploaderQueuesOfflineThenFlushesAsBulk() async {
        let server = FakeServer()
        server.replies = [.failure(URLError(.notConnectedToInternet))]
        let up = ABRPUploader(transport: { try server.handle($0) })
        await up.configure(token: "tok", apiKey: "key")
        let now = Date()
        await up.enqueue(ABRPPoint(utc: Int(now.timeIntervalSince1970)), now: now)
        var st = await up.currentStatus()
        XCTAssertEqual(st.queued, 1)
        if case .retrying = st.state {} else { XCTFail("\(st.state)") }
        // Within backoff: queued, not sent.
        await up.enqueue(ABRPPoint(utc: Int(now.timeIntervalSince1970) + 5), now: now.addingTimeInterval(1))
        XCTAssertEqual(server.requests.count, 1)
        // After backoff: both go in one bulk call.
        await up.flush(now: now.addingTimeInterval(10))
        st = await up.currentStatus()
        XCTAssertEqual(st.queued, 0)
        XCTAssertEqual(st.sentCount, 2)
        XCTAssertEqual(server.requests.last?.url, ABRPTelemetry.bulkURL)
    }

    func testUploaderStopsOnRejectedTokenUntilReconfigured() async {
        let server = FakeServer()
        server.replies = [.success((401, #"{"status":"error"}"#))]
        let up = ABRPUploader(transport: { try server.handle($0) })
        await up.configure(token: "bad", apiKey: "key")
        let now = Date()
        await up.enqueue(ABRPPoint(utc: Int(now.timeIntervalSince1970)), now: now)
        await up.enqueue(ABRPPoint(utc: Int(now.timeIntervalSince1970) + 5), now: now)
        XCTAssertEqual(server.requests.count, 1, "no more calls after a rejection")
        let rejected = await up.currentStatus().state
        if case .rejected = rejected {} else { XCTFail("\(rejected)") }
        await up.configure(token: "good", apiKey: "key")
        await up.enqueue(ABRPPoint(utc: Int(now.timeIntervalSince1970) + 10), now: now)
        XCTAssertEqual(server.requests.count, 2)
        let state = await up.currentStatus().state
        XCTAssertEqual(state, .sending)
    }

    func testUploaderNeverSendsWithoutCredentials() async {
        let server = FakeServer()
        let up = ABRPUploader(transport: { try server.handle($0) })
        await up.configure(token: "", apiKey: "key")
        await up.enqueue(ABRPPoint(utc: 1))
        XCTAssertTrue(server.requests.isEmpty)
    }

    // MARK: Diagnostics (log lines, get_telemetry)

    func testLogLineHasFieldNamesNotValuesOrToken() {
        var p = ABRPTelemetry.point(from: driving(), fix: fix(), chargeSessionActive: false, now: t0)
        p.values["lat"] = 10.123457
        let body = Data(#"{"status":"ok","missing":"is_dcfc","echo":"secret-tok"}"#.utf8)
        let line = ABRPTelemetry.logLine(count: 1, keys: p.values.keys.sorted(), outcome: .ok, body: body, token: "secret-tok")
        XCTAssertTrue(line.hasPrefix("ABRP send n=1 fields="), line)
        XCTAssertTrue(line.contains("lat,lon"), line)
        XCTAssertFalse(line.contains("10.12"), "no coordinates in the log")
        XCTAssertFalse(line.contains("secret-tok"), "no token in the log")
        XCTAssertTrue(line.contains("missing"), line)
    }

    func testUploaderLogsFieldChangesErrorsAndOncePerMinute() async {
        let server = FakeServer()
        let up = ABRPUploader(transport: { try server.handle($0) })
        let lines = LockedLines()
        await up.setLogHandler { lines.append($0) }
        await up.configure(token: "tok", apiKey: "key")
        let now = Date()
        for i in 0..<12 {   // 1 min of 5 s points, same fields
            await up.enqueue(ABRPPoint(utc: Int(now.timeIntervalSince1970) + i * 5, values: ["soc": 50]),
                             now: now.addingTimeInterval(Double(i * 5)))
        }
        XCTAssertEqual(lines.all.count, 1)
        await up.enqueue(ABRPPoint(utc: Int(now.timeIntervalSince1970) + 60, values: ["soc": 50, "lat": 1, "lon": 2]),
                         now: now.addingTimeInterval(60))
        XCTAssertEqual(lines.all.count, 2, "field set changed")
        XCTAssertTrue(lines.all[1].contains("lat,lon,soc"), lines.all[1])
    }

    func testGetTelemetryRequestAndSummary() {
        let r = ABRPTelemetry.getTelemetryRequest(token: "a+b", apiKey: "k")
        XCTAssertEqual(r.httpMethod, "GET")
        XCTAssertEqual(r.url?.query, "token=a%2Bb")
        XCTAssertEqual(r.value(forHTTPHeaderField: "Authorization"), "APIKEY k")

        let now = Date(timeIntervalSince1970: 1_000_000)
        let body = Data(#"{"status":"ok","result":[{"utc":992800,"soc":68,"lat":1.5,"lon":2.5,"elevation":1675,"power":-0.4}]}"#.utf8)
        let s = ABRPTelemetry.summarizeStored(code: 200, body: body, now: now)
        XCTAssertTrue(s.contains("point from 2 h ago"), s)
        XCTAssertTrue(s.contains("position: yes"), s)
        XCTAssertTrue(s.contains("elevation 1675 m"), s)
        XCTAssertFalse(s.contains("1.5"), "coordinates not shown")

        let noPos = ABRPTelemetry.summarizeStored(code: 200, body: Data(#"{"status":"ok","result":{"utc":999990,"soc":68}}"#.utf8), now: now)
        XCTAssertTrue(noPos.contains("position: NO"), noPos)
        XCTAssertTrue(noPos.contains("10 s ago"), noPos)

        let err = ABRPTelemetry.summarizeStored(code: 401, body: Data(#"{"error":"bad tok"}"#.utf8), now: now, token: "tok")
        XCTAssertTrue(err.hasPrefix("HTTP 401"), err)
        XCTAssertFalse(err.contains("tok\""), err)
    }

    private final class LockedLines: @unchecked Sendable {
        private let lock = NSLock()
        private var lines: [String] = []
        func append(_ s: String) { lock.lock(); lines.append(s); lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return lines }
    }
}
