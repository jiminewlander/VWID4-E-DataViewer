import XCTest
@testable import ID4Core

final class ELMParserTests: XCTestCase {
    func testSingleFrame() throws {
        let p = try ELMResponseParser.readDIDPayload(raw: "621E3B0620\r\r>", did: "1E3B")
        XCTAssertEqual(p, [0x06, 0x20])
    }

    func testSingleFrameWithSpaces() throws {
        let p = try ELMResponseParser.readDIDPayload(raw: "62 02 8C AA \r>", did: "028C")
        XCTAssertEqual(p, [0xAA])
    }

    func testMultiFrame() throws {
        let raw = "00B\r0:621E3D000249\r1:F0AABBCCDDEEFF\r\r>"
        let p = try ELMResponseParser.readDIDPayload(raw: raw, did: "1E3D")
        // 0x0B = 11 bytes total: 62 1E 3D + 8 data bytes
        XCTAssertEqual(p, [0x00, 0x02, 0x49, 0xF0, 0xAA, 0xBB, 0xCC, 0xDD])
    }

    func testResponsePendingThenPositive() throws {
        let p = try ELMResponseParser.readDIDPayload(raw: "7F2278\r621E3B0001\r>", did: "1E3B")
        XCTAssertEqual(p, [0x00, 0x01])
    }

    func testNegativeResponse() {
        XCTAssertThrowsError(try ELMResponseParser.readDIDPayload(raw: "7F2231\r>", did: "1E3B")) {
            XCTAssertEqual($0 as? ELMError, .negativeResponse(service: 0x22, nrc: 0x31))
        }
    }

    func testNoData() {
        XCTAssertThrowsError(try ELMResponseParser.readDIDPayload(raw: "SEARCHING...\rNO DATA\r>", did: "1E3B")) {
            XCTAssertEqual($0 as? ELMError, .noData)
        }
    }

    func testAdapterError() {
        XCTAssertThrowsError(try ELMResponseParser.messages(from: "CAN ERROR\r>")) {
            XCTAssertEqual($0 as? ELMError, .adapterError("CAN ERROR"))
        }
    }
}

final class CommandTests: XCTestCase {
    let bms = ECUAddress(name: "BMS", proto: .can29bit500, txHeader: "17FC007B", rxAddress: "17FE007B")
    let pd = ECUAddress(name: "PD", proto: .can11bit500, txHeader: "710", rxAddress: "77A", needsExtendedSession: true)

    func test29BitSelect() {
        XCTAssertEqual(ELMCommands.select(bms, previous: nil),
                       ["ATSP7", "ATCP17", "ATSHFC007B", "ATCRA17FE007B", "ATFCSH17FC007B", "ATFCSD300000", "ATFCSM1"])
    }

    func testSameProtocolSkipsATSP() {
        XCTAssertFalse(ELMCommands.select(bms, previous: bms).contains { $0.hasPrefix("ATSP") })
    }

    func test11BitWithSession() {
        let c = ELMCommands.select(pd, previous: bms)
        XCTAssertEqual(c.first, "ATSP6")
        XCTAssertTrue(c.contains("ATSH710"))
        XCTAssertEqual(c.last, "1003")
    }
}

final class DecoderTests: XCTestCase {
    func testUnsignedScale() {
        XCTAssertEqual(DIDDecoder(length: 2, scale: 0.25).decode([0x06, 0x20]), 392)
    }

    func testCurrentOffset() {
        // 150000 raw = 0 A; 154700 = +47 A
        let d = DIDDecoder(length: 4, scale: 0.01, offset: -1500)
        XCTAssertEqual(d.decode([0x00, 0x02, 0x49, 0xF0])!, 0, accuracy: 1e-9)
        XCTAssertEqual(d.decode([0x00, 0x02, 0x5C, 0x4C])!, 47, accuracy: 1e-9)
    }

    func testSigned() {
        XCTAssertEqual(DIDDecoder(length: 2, signed: true).decode([0xFF, 0xFE]), -2)
        XCTAssertEqual(DIDDecoder(length: 1, signed: true).decode([0x80]), -128)
    }

    func testShortPayload() {
        XCTAssertNil(DIDDecoder(byteOffset: 1, length: 2).decode([0x01, 0x02]))
    }
}

final class CatalogTests: XCTestCase {
    func testBundledCatalogLoadsAndIsUnverified() throws {
        let c = try PIDCatalog.bundledMEB()
        XCTAssertFalse(c.pids.isEmpty)
        XCTAssertTrue(c.pids.allSatisfy { !$0.verified }, "community DIDs must ship unverified")
        for p in c.pids { XCTAssertNotNil(c.ecus[p.ecu], "unknown ECU \(p.ecu)") }
    }
}

final class SchedulerTests: XCTestCase {
    func pid(_ ecu: String, _ did: String, _ hz: Double) -> PIDDefinition {
        PIDDefinition(field: .packVoltage, ecu: ecu, did: did, decoder: DIDDecoder(length: 1),
                      pollHz: hz, verified: false, enabled: true, source: "test", notes: nil)
    }

    func testGroupsByECUAndRespectsRate() {
        var s = PollScheduler(pids: [pid("bms", "0001", 4), pid("bms", "0002", 4), pid("gw", "0003", 1)])
        let t0 = Date(timeIntervalSince1970: 0)
        let b1 = s.nextBatch(now: t0, currentECU: nil)!
        XCTAssertTrue(b1.pids.allSatisfy { $0.ecu == b1.ecu })
        b1.pids.forEach { s.markPolled($0, at: t0) }
        let b2 = s.nextBatch(now: t0, currentECU: b1.ecu)!
        XCTAssertNotEqual(b2.ecu, b1.ecu)
        b2.pids.forEach { s.markPolled($0, at: t0) }
        XCTAssertNil(s.nextBatch(now: t0.addingTimeInterval(0.1), currentECU: nil))
        XCTAssertEqual(s.nextBatch(now: t0.addingTimeInterval(0.3), currentECU: nil)?.ecu, "bms")
    }
}

final class EnergyModelTests: XCTestCase {
    func testConstantCruise() {
        var m = EnergyModel(usableKWh: 77)
        let t0 = Date(timeIntervalSince1970: 0)
        // 60 mph, 18 kW => 300 Wh/mi
        let kph = 60 * Units.kmPerMile
        for i in 0...3600 {
            m.ingest(TelemetrySample(timestamp: t0.addingTimeInterval(Double(i)),
                                     values: [.speedKph: kph, .packVoltage: 400, .packCurrent: 45, .socPercent: 50]))
        }
        XCTAssertEqual(m.driveDistanceMi, 60, accuracy: 0.1)
        XCTAssertEqual(m.driveWhPerMi!, 300, accuracy: 1)
        XCTAssertEqual(m.rollingWhPerMi(miles: 10)!, 300, accuracy: 1)
        XCTAssertEqual(m.instantWhPerMi!, 300, accuracy: 1)
        XCTAssertEqual(m.projectedRangeMi()!, 38.5 * 1000 / 300, accuracy: 1)
    }

    func testGapNotIntegrated() {
        var m = EnergyModel()
        let t0 = Date(timeIntervalSince1970: 0)
        let v: [TelemetryField: Double] = [.speedKph: 100, .packVoltage: 400, .packCurrent: 50]
        m.ingest(TelemetrySample(timestamp: t0, values: v))
        m.ingest(TelemetrySample(timestamp: t0.addingTimeInterval(60), values: v))
        XCTAssertEqual(m.driveDistanceMi, 0)
    }
}

final class TripEstimatorTests: XCTestCase {
    func testPlaceholderMatchesMockupBallpark() {
        let e = PlaceholderTripEstimator().estimate(TripInput(
            distanceMi: 98, cruiseMph: 65, outsideTempF: 34, headwindMph: 8,
            hvacKW: 2.3, hvacOn: true, startSoCPercent: 68))
        XCTAssertTrue(e.isPlaceholder)
        XCTAssertGreaterThan(e.whPerMi, 260)
        XCTAssertLessThan(e.whPerMi, 400)
        XCTAssertEqual(e.breakdown.map(\.kWh).reduce(0, +), e.totalKWh, accuracy: 1e-9)
    }
}

final class CSVTests: XCTestCase {
    func testRowColumnCountMatchesHeader() {
        let s = TelemetrySample(timestamp: Date(timeIntervalSince1970: 0), values: [.packVoltage: 400, .packCurrent: 10])
        let row = DriveCSV.row(s)
        XCTAssertEqual(row.split(separator: ",", omittingEmptySubsequences: false).count,
                       DriveCSV.header.split(separator: ",").count)
        XCTAssertTrue(row.hasSuffix(",4.000"))
    }
}
