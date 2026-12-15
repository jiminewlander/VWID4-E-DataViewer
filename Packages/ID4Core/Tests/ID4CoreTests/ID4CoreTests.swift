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

    let gw = ECUAddress(name: "GW", proto: .can29bit500, txHeader: "17FC0076", rxAddress: "17FE0076")
    let clim = ECUAddress(name: "Clima", proto: .can11bit500, txHeader: "746", rxAddress: "7B0")

    func testCachedSelectSendsOnlyChangedCommands() {
        let first = ELMCommands.select(bms, from: nil)
        XCTAssertEqual(first.commands,
                       ["ATSP7", "ATCP17", "ATSHFC007B", "ATCRA17FE007B", "ATFCSH17FC007B", "ATFCSD300000", "ATFCSM1"])
        // BMS -> gateway: same protocol, priority and FC data, so only header, filter and FC header change.
        let toGW = ELMCommands.select(gw, from: first.state)
        XCTAssertEqual(toGW.commands, ["ATSHFC0076", "ATCRA17FE0076", "ATFCSH17FC0076"])
        // Re-selecting the same ECU costs nothing.
        XCTAssertEqual(ELMCommands.select(gw, from: toGW.state).commands, [])
    }

    func testProtocolSwitchResendsEverything() {
        let s29 = ELMCommands.select(bms, from: nil).state
        let to11 = ELMCommands.select(clim, from: s29)
        XCTAssertEqual(to11.commands, ["ATSP6", "ATSH746", "ATCRA7B0", "ATFCSH746", "ATFCSD300000", "ATFCSM1"])
        XCTAssertEqual(ELMCommands.select(bms, from: to11.state).commands.first, "ATSP7")
        XCTAssertTrue(ELMCommands.select(bms, from: to11.state).commands.contains("ATCP17"))
    }

    func testReadDIDResponseCount() {
        XCTAssertEqual(ELMCommands.readDID("1e3b"), "221E3B")
        XCTAssertEqual(ELMCommands.readDID("1E3B", responses: 1), "221E3B1")
        XCTAssertEqual(ELMCommands.readDID("1E3D", responses: 2), "221E3D2")
        XCTAssertEqual(ELMCommands.readDID("1E3B", responses: 0), "221E3B")
    }

    func testResponseCountEchoStillMatches() {
        XCTAssertTrue(ELMEcho.matches("221E3B1\r621E3B05BE\r", command: "221E3B1"))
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

    // Values from the 2026-12-15 heater-on car log: 0364 6.8 kW with the battery heater at 3.5 A, 370 V.
    func testHVACSplitAddsBackUpToTotal() {
        let s = TelemetrySample(values: [.hvacPowerKW: 6.8, .batteryHeaterA: 3.5, .packVoltage: 370])
        let h = HVACSplit(s)!
        XCTAssertEqual(h.batteryHeaterKW, 1.295, accuracy: 1e-9)
        XCTAssertEqual(h.baseKW, 0.2, accuracy: 1e-9)
        XCTAssertEqual(h.cabinKW, 6.8 - 1.295 - 0.2, accuracy: 1e-9)
        XCTAssertEqual(h.cabinKW + h.batteryHeaterKW + h.baseKW, h.totalKW, accuracy: 1e-9)
    }

    func testHVACSplitHeaterOffAndClamps() {
        // Heater off, 0364 at its 0.2 kW floor: nothing for the cabin.
        XCTAssertEqual(HVACSplit(TelemetrySample(values: [.hvacPowerKW: 0.2]))!.cabinKW, 0, accuracy: 1e-9)
        // Battery heater reading bigger than the total (sample skew) never goes negative.
        let h = HVACSplit(TelemetrySample(values: [.hvacPowerKW: 1.0, .batteryHeaterA: 10, .packVoltage: 370]))!
        XCTAssertEqual(h.cabinKW, 0, accuracy: 1e-9)
        XCTAssertEqual(h.batteryHeaterKW, 0.8, accuracy: 1e-9)
        XCTAssertNil(HVACSplit(TelemetrySample(values: [.packVoltage: 370])))
    }

    func testCabinAndConditioningIntegrateAndLiveCabinSmooths() {
        var m = EnergyModel()
        let t0 = Date(timeIntervalSince1970: 0)
        // 10 min warm-up at 6.8 kW total with the battery heater on, then 50 min at 2.0 kW total, heater off.
        for i in 0...3600 {
            let warm = i < 600
            m.ingest(TelemetrySample(timestamp: t0.addingTimeInterval(Double(i)),
                                     values: [.speedKph: 50, .packVoltage: 370, .packCurrent: 20,
                                              .hvacPowerKW: warm ? 6.8 : 2.0, .batteryHeaterA: warm ? 3.5 : 0]))
        }
        let warmCabin = 6.8 - 1.295 - 0.2, steadyCabin = 2.0 - 0.2
        XCTAssertEqual(m.driveHvacKWh, warmCabin / 6 + steadyCabin * 5 / 6, accuracy: 0.01)
        XCTAssertEqual(m.driveConditioningKWh!, 1.295 / 6, accuracy: 0.01)
        // 50 min after the surge (10 time constants) the smoothed value has settled on the steady draw.
        XCTAssertEqual(m.liveCabinKW!, steadyCabin, accuracy: 0.01)
    }

    func testNoBatteryHeaterDIDMeansNoConditioningSignal() {
        var m = EnergyModel()
        let t0 = Date(timeIntervalSince1970: 0)
        for i in 0...10 {
            m.ingest(TelemetrySample(timestamp: t0.addingTimeInterval(Double(i)), values: [.hvacPowerKW: 2.3]))
        }
        XCTAssertNil(m.driveConditioningKWh)
        XCTAssertEqual(m.liveCabinKW!, 2.1, accuracy: 1e-9)
    }
}

final class TripEstimatorTests: XCTestCase {
    func testColdPackPenaltyMatchesCarFitAndCaps() {
        let est = PhysicsTripEstimator()
        func coldShare(_ packF: Double) -> Double {
            let e = est.estimate(TripInput(distanceMi: 10, cruiseMph: 30, outsideTempF: packF, headwindMph: 0,
                                           hvacKW: 0, hvacOn: false, startSoCPercent: 80, batteryTempF: packF))
            return e.kWh(.coldBattery) / e.kWh(.driving)
        }
        XCTAssertEqual(coldShare(Units.cToF(8)), 0, accuracy: 1e-9)       // at/above ref: no penalty
        XCTAssertEqual(coldShare(Units.cToF(1.5)), 0.117, accuracy: 0.002) // Dec 15 pack ~1.5C: ~+12%
        XCTAssertEqual(coldShare(Units.cToF(-30)), 0.35, accuracy: 1e-9)   // capped
    }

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

final class EchoSyncTests: XCTestCase {
    func testMatchesOwnEcho() {
        XCTAssertTrue(ELMEcho.matches("221E3B\r621E3B05F4\r\r", command: "221E3B"))
        XCTAssertEqual(ELMEcho.strip("221E3B\r621E3B05F4\r\r", command: "221E3B"), "621E3B05F4")
    }

    func testRejectsLeftoverFromFirstCarTest() {
        // What the CX actually returned to our ATZ on 2026-12-12: buffered OBD frames from before we connected.
        let stale = "18DAF10A037F0111\r18DAF10503410D00\r18DAF10103410D00\r\r"
        XCTAssertFalse(ELMEcho.matches(stale, command: "ATZ"))
        XCTAssertFalse(ELMEcho.isResetBanner(stale))
        // ...and the shifted reply that landed on STI.
        XCTAssertFalse(ELMEcho.matches("ATSP7\rOK\r\r", command: "STI"))
    }

    func testPreviousDIDReplyIsNotTakenForNext() {
        XCTAssertFalse(ELMEcho.matches("221E3B\r621E3B05F4\r\r", command: "221E3D"))
    }

    func testResetBannerWithStrayByte() {
        XCTAssertTrue(ELMEcho.isResetBanner("\u{0}ATZ\r\r\rELM327 v1.4b\r\r"))
        XCTAssertTrue(ELMEcho.matches("\u{0}ATZ\r\r\rELM327 v1.4b\r\r", command: "ATZ"))
    }

    func testAdapterIdentity() {
        XCTAssertEqual(ELMEcho.adapterIdentity(ati: "ELM327 v1.4b", sti: "STN2255 v5.10.3"), "STN2255 v5.10.3")
        XCTAssertEqual(ELMEcho.adapterIdentity(ati: "ELM327 v1.5", sti: "?"), "ELM327 v1.5")
    }

    func testInitKeepsEchoOn() {
        XCTAssertTrue(ELMCommands.initSequence.contains("ATE1"))
        XCTAssertFalse(ELMCommands.initSequence.contains("ATE0"))
        XCTAssertEqual(ELMCommands.initSequence.first, "ATZ")
    }

    func testErrorDescriptions() {
        XCTAssertEqual(ELMError.negativeResponse(service: 0x22, nrc: 0x31).description,
                       "NRC 0x31 requestOutOfRange (DID unknown) (svc 0x22)")
        XCTAssertEqual(ELMError.noData.description, "No data (ECU silent)")
    }
}

final class CatalogV2Tests: XCTestCase {
    func pid(_ f: TelemetryField) throws -> PIDDefinition {
        try XCTUnwrap(try PIDCatalog.bundledMEB().pids.first { $0.field == f })
    }

    func testPackTempHasNoMinus40() throws {
        // 0x02C7 = 711 -> 711/64 = 11.1 C (v1 decoded this as -28.9 C / -20 F)
        XCTAssertEqual(try pid(.packTempMaxC).decoder.decode([0x02, 0xC7, 0x05])!, 11.109, accuracy: 0.01)
    }

    func testCurrentPositiveIsDischarge() throws {
        // raw 149200 (0x000246D0) = 8 A out of the pack
        XCTAssertEqual(try pid(.packCurrent).decoder.decode([0x00, 0x02, 0x46, 0xD0])!, 8, accuracy: 1e-9)
        // raw 152000 = 20 A into the pack (regen / charge)
        XCTAssertEqual(try pid(.packCurrent).decoder.decode([0x00, 0x02, 0x51, 0xC0])!, -20, accuracy: 1e-9)
    }

    func testSpeedComesFromBMS() throws {
        XCTAssertEqual(try pid(.speedKph).ecu, "bms")
    }

    func testV3CellVoltage() throws {
        // 0x3D70 = 15728 -> 3.84 V
        XCTAssertEqual(try pid(.cellVoltMaxV).decoder.decode([0x3D, 0x70])!, 3.84, accuracy: 0.001)
        XCTAssertEqual(try pid(.cellVoltMinV).did, "1E34")
    }

    func testV3CompressorWatts() throws {
        // jolt's "on" sample: b5b6 = 2618 W
        let p = [0x51, 0x24, 0xC0, 0x24, 0xC0, 0x0A, 0x3A, 0x0E].map(UInt8.init)
        XCTAssertEqual(try pid(.compressorKW).decoder.decode(p)!, 2.618, accuracy: 1e-9)
    }

    func testV3CapacityAndCabin() throws {
        // 72.8 kWh * 1310.77 * 1000 = 95,424,056 = 0x05B0_0E38
        XCTAssertEqual(try pid(.usableCapacityKWh).decoder.decode([0x05, 0xB0, 0x0E, 0x38])!, 72.8, accuracy: 0.001)
        XCTAssertEqual(try pid(.cabinTempC).decoder.decode([0x01, 0x40])!, 24, accuracy: 1e-9)  // 320/5 - 40
    }

    func testResponseCountsOnlyWhereReplyLengthIsKnown() throws {
        let c = try PIDCatalog.bundledMEB()
        XCTAssertEqual(c.pids.first { $0.did == "1E3D" }?.responses, 2)   // 8-byte payload = 2 CAN frames
        XCTAssertNil(c.pids.first { $0.did == "0800" }?.responses)        // multi-frame, length unknown
        XCTAssertEqual(Set(c.pids.map(\.id)).count, c.pids.count, "duplicate ecu-did ids")
    }

    func testOutsideTempEnabledOn11BitClimate() throws {
        let c = try PIDCatalog.bundledMEB()
        let p = try pid(.outsideTempC)
        XCTAssertTrue(p.enabled)
        XCTAssertEqual(c.ecus[p.ecu]?.proto, .can11bit500)
        XCTAssertEqual(p.decoder.decode([0x78])!, 10, accuracy: 1e-9)   // 120/2 - 50
    }
}

final class SessionLogTests: XCTestCase {
    func testWritesVisibleCR() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let log = SessionLog(directory: dir, header: "test")
        log.record(.tx, "221E3B")
        log.record(.rx, "221E3B\r621E3B05F4\r")
        log.close()
        let text = try String(contentsOf: log.url, encoding: .utf8)
        XCTAssertTrue(text.contains(" TX 221E3B"))
        XCTAssertTrue(text.contains(" RX 221E3B\\r621E3B05F4\\r"))
        XCTAssertEqual(SessionLog.list(in: dir).count, 1)
    }
}
