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

    func testInvalidMarker() {
        // F40D sends 0xFF (255 kph) while parked and climatising: "not available", not a speed.
        let d = DIDDecoder(length: 1, invalidRaw: [0xFF])
        XCTAssertTrue(d.isNotAvailable([0xFF]))
        XCTAssertNil(d.decode([0xFF]))
        XCTAssertFalse(d.isNotAvailable([0x30]))
        XCTAssertEqual(d.decode([0x30]), 48)
        XCTAssertFalse(DIDDecoder(length: 1).isNotAvailable([0xFF]))
        XCTAssertEqual(BusSleepWatch.outcome(for: ELMError.notAvailable), .answered, "car is awake when it answers")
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

    func testHVACPowerDropsParkedSpikes() throws {
        // One-sample 12.7 / 25.4 kW readings while parked, with 0360 showing ~0.14 kW (car logs 2026-12-18 and 12-29).
        let c = try PIDCatalog.bundledMEB()
        let d = try XCTUnwrap(c.pids.first { $0.did == "0364" }).decoder
        XCTAssertNil(d.decode([0x00, 0x7F]))
        XCTAssertNil(d.decode([0x00, 0xFE]))
        XCTAssertEqual(try XCTUnwrap(d.decode([0x00, 0x2E])), 4.6, accuracy: 1e-9)
        XCTAssertEqual(try XCTUnwrap(d.decode([0x00, 0x44])), 6.8, accuracy: 1e-9)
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

    func testRemainingUsesFreshEnergyContentElseSoC() {
        var m = EnergyModel()
        let t0 = Date(timeIntervalSince1970: 0)
        m.ingest(TelemetrySample(timestamp: t0, values: [.socPercent: 66.8, .energyContentKWh: 44.5]))
        XCTAssertEqual(m.remainingKWh!, 44.5, accuracy: 1e-9)
        // 2AB8 goes stale (no new reading for > 2 min): fall back to dash SoC x 66.7 kWh.
        m.ingest(TelemetrySample(timestamp: t0.addingTimeInterval(200), values: [.socPercent: 66.0]))
        XCTAssertEqual(m.remainingKWh!, 66.0 / 100 * EnergyModel.kWhPerFullSoC, accuracy: 1e-9)
        // The fallback agrees with the car's own reading to within ~1 kWh (Dec 15: 44.5 kWh at 66.8%).
        XCTAssertEqual(66.8 / 100 * EnergyModel.kWhPerFullSoC, 44.5, accuracy: 1)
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
        XCTAssertEqual(coldShare(Units.cToF(1.5)), 0.039, accuracy: 0.002) // mild: cold-soak/regen cap not modelled here
        XCTAssertEqual(coldShare(Units.cToF(-60)), 0.35, accuracy: 1e-9)   // capped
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

    func testCatalogSpeedHasInvalidMarker() throws {
        let p = try pid(.speedKph)
        XCTAssertTrue(p.decoder.isNotAvailable([0xFF]))
        XCTAssertEqual(p.decoder.decode([0x64]), 100)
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
        // Dec 15 log: 0800 = 3 frames, 0801/2AB8 = 2, the rest single-frame
        let expected = ["0800": 3, "0801": 2, "2AB8": 2, "2613": 1, "2AB2": 1, "0360": 1, "1E33": 1, "1E34": 1, "1620": 1]
        for (did, n) in expected { XCTAssertEqual(c.pids.first { $0.did == did }?.responses, n, did) }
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

    /// 2026-12-17: ~20 car-off reconnect logs (1.6 KB each) evicted the drive home. Idle logs must not
    /// push out drives, and the file being opened must never be deleted.
    func testIdleReconnectsCannotEvictDrives() {
        func file(_ i: Int, _ bytes: Int) -> SessionLog.File {
            SessionLog.File(url: URL(fileURLWithPath: String(format: "/tmp/obd-session-20261217-%06d.log", i)),
                            created: Date(timeIntervalSince1970: Double(i)), bytes: bytes)
        }
        let drive = file(100, 2_400_000)
        let idles = (101...130).map { file($0, 1_611) }
        let current = file(131, 120)
        let listing = ([current] + idles.reversed() + [drive])   // newest first, like list(in:)
        let victims = Set(SessionLog.pruneVictims(listing, sparing: current.url).map(\.url))
        XCTAssertFalse(victims.contains(drive.url))
        XCTAssertFalse(victims.contains(current.url))
        XCTAssertEqual(victims.count, idles.count - SessionLog.keepIdle)
        // the newest idle logs are the ones kept
        XCTAssertFalse(victims.contains(idles.last!.url))
        XCTAssertTrue(victims.contains(idles.first!.url))
    }

    func testDataLogsKeepNewest() {
        let files = (0..<(SessionLog.keepData + 3)).reversed().map {
            SessionLog.File(url: URL(fileURLWithPath: "/tmp/d\($0).log"), created: .distantPast, bytes: 50_000)
        }
        let victims = SessionLog.pruneVictims(files)
        XCTAssertEqual(victims.map(\.url.lastPathComponent), ["d2.log", "d1.log", "d0.log"])
    }
}

final class PollBlockTests: XCTestCase {
    func pid(_ ecu: String, _ did: String, _ hz: Double) -> PIDDefinition {
        PIDDefinition(field: .packVoltage, ecu: ecu, did: did, decoder: DIDDecoder(length: 1),
                      pollHz: hz, verified: false, enabled: true, source: "test", notes: nil)
    }

    func testBundledCatalogBlocksOnly11Bit() throws {
        let b = PollScheduler.protocolBlocks(try PIDCatalog.bundledMEB())
        XCTAssertEqual(Set(b.keys), ["climate", "akku"])
    }

    func testClimaAndAkkuReadInOneVisit() {
        let blocks = ["climate": "can11", "akku": "can11"]
        var s = PollScheduler(pids: [pid("bms", "1E3B", 4), pid("climate", "2609", 1.0 / 30),
                                     pid("akku", "2AB8", 1.0 / 30), pid("akku", "2AB2", 1.0 / 300)],
                              blocks: blocks)
        let t0 = Date(timeIntervalSince1970: 0)
        // First pass: everything unpolled. Drain until the 11-bit block shows up; it must carry both ECUs.
        var t = t0
        var sawBlock = false
        for _ in 0..<4 {
            guard let b = s.nextBatch(now: t, currentECU: nil) else { break }
            if b.pids.contains(where: { $0.ecu == "climate" || $0.ecu == "akku" }) {
                XCTAssertEqual(Set(b.pids.map(\.ecu)), ["climate", "akku"])
                // ECU reads stay contiguous: no climate after akku started
                let ecus = b.pids.map(\.ecu)
                XCTAssertEqual(ecus.first, b.ecu)
                XCTAssertEqual(zip(ecus, ecus.dropFirst()).filter { $0 != $1 }.count, 1)
                sawBlock = true
            }
            b.pids.forEach { s.markPolled($0, at: t) }
            t = t.addingTimeInterval(0.01)
        }
        XCTAssertTrue(sawBlock)
        // 31 s later only 2609 is strictly due on climate, but 2AB8 (due too) and nothing else rides along.
        let later = t0.addingTimeInterval(31)
        var b: (ecu: String, pids: [PIDDefinition])?
        repeat {
            b = s.nextBatch(now: later, currentECU: "bms")
            if let x = b, x.ecu == "bms" { x.pids.forEach { s.markPolled($0, at: later) } } else { break }
        } while true
        let dids = Set(b?.pids.map(\.did) ?? [])
        XCTAssertTrue(dids.isSuperset(of: ["2609", "2AB8"]))
        XCTAssertFalse(dids.contains("2AB2"), "2AB2 is only 10% of the way to due")
    }

    func testHalfDueBlockMateRidesAlong() {
        let blocks = ["climate": "can11", "akku": "can11"]
        var s = PollScheduler(pids: [pid("climate", "2609", 1.0 / 30), pid("akku", "2AB8", 1.0 / 30)], blocks: blocks)
        let t0 = Date(timeIntervalSince1970: 0)
        s.markPolled(s.pids[0], at: t0)
        s.markPolled(s.pids[1], at: t0.addingTimeInterval(10))
        let b = s.nextBatch(now: t0.addingTimeInterval(30), currentECU: nil)!
        XCTAssertEqual(b.ecu, "climate")
        XCTAssertEqual(b.pids.map(\.did), ["2609", "2AB8"])   // 2AB8 is 20 of 30 s along
    }
}

final class CarPowerTests: XCTestCase {
    func testParseATRV() {
        XCTAssertEqual(CarPower.parseATRV("ATRV\r14.2V\r\r"), 14.2)
        XCTAssertEqual(CarPower.parseATRV("12.6V"), 12.6)
        XCTAssertNil(CarPower.parseATRV("ATRV\r?\r"))
        XCTAssertNil(CarPower.parseATRV(""))
    }

    func testSleepNeedsStreakAcrossTwoECUs() {
        var w = BusSleepWatch()
        for _ in 0..<10 { XCTAssertFalse(w.record(.silent, ecu: "climate")) }   // one module napping
        XCTAssertTrue(w.record(.silent, ecu: "bms"))
        w.reset()
        for i in 0..<5 { w.record(.silent, ecu: i % 2 == 0 ? "bms" : "gateway") }
        w.record(.answered, ecu: "bms")                                         // NRC = awake
        XCTAssertEqual(w.silentStreak, 0)
        XCTAssertFalse(w.isAsleep)
    }

    func testOutcomeClassification() {
        XCTAssertEqual(BusSleepWatch.outcome(for: ELMError.noData), .silent)
        XCTAssertEqual(BusSleepWatch.outcome(for: ELMError.timeout), .silent)
        XCTAssertEqual(BusSleepWatch.outcome(for: ELMError.adapterError("CAN ERROR")), .silent)
        XCTAssertEqual(BusSleepWatch.outcome(for: ELMError.negativeResponse(service: 0x22, nrc: 0x31)), .answered)
    }

    func testWakeIgnoresShutdownDecayButCatchesDCDC() {
        var w = WakeWatch(startingAt: 14.4)          // just shut down, DC-DC tail
        for v in [14.3, 14.0, 13.6, 13.1, 12.8] { XCTAssertFalse(w.shouldWake(v), "\(v)") }
        XCTAssertFalse(w.shouldWake(13.1))           // +0.3, not enough
        XCTAssertTrue(w.shouldWake(14.1))            // DC-DC on
        var parked = WakeWatch(startingAt: 12.7)
        XCTAssertFalse(parked.shouldWake(13.0))      // rise but below DC-DC level
        XCTAssertTrue(parked.shouldWake(13.9))
    }

    func testOverVoltageNeedsSustain() {
        var o = OverVoltageWatch()
        let t0 = Date(timeIntervalSince1970: 0)
        XCTAssertFalse(o.update(15.6, at: t0))
        XCTAssertFalse(o.update(15.6, at: t0.addingTimeInterval(60)))
        XCTAssertFalse(o.update(15.45, at: t0.addingTimeInterval(70)))   // dip resets the timer
        XCTAssertFalse(o.update(15.6, at: t0.addingTimeInterval(80)))
        XCTAssertTrue(o.update(15.7, at: t0.addingTimeInterval(200)))
        XCTAssertTrue(o.update(15.4, at: t0.addingTimeInterval(210)))    // hysteresis
        XCTAssertFalse(o.update(15.2, at: t0.addingTimeInterval(220)))
    }

    func testGPSLogLineAndSample() {
        let f = GPSFix(timestamp: Date(timeIntervalSince1970: 0), latitude: 35.08412, longitude: -106.6504,
                       altitudeM: 1619.44, horizontalAccuracyM: 4.8, verticalAccuracyM: 3.2,
                       speedKph: nil, courseDeg: 270)
        XCTAssertEqual(f.logLine, "lat=35.084120 lon=-106.650400 alt=1619.4 vacc=3.2 hacc=4.8 spd=- crs=270")
        XCTAssertEqual(f.sample[.gpsAltitudeM], 1619.44)
        XCTAssertNil(f.sample[.gpsSpeedKph])
    }
}

final class DriveHistoryCSVTests: XCTestCase {
    func testDocumentOldestFirstWithCurrent() {
        var book = DriveBook()
        var a = DriveSummary(start: Date(timeIntervalSince1970: 0))
        a.end = a.start.addingTimeInterval(1200); a.distanceMi = 6.4; a.energyKWh = 2.26; a.hvacKWh = 1.21
        a.minOutsideTempC = -4; a.maxOutsideTempC = -2; a.startSoC = 70.8
        var b = DriveSummary(start: Date(timeIntervalSince1970: 86_400)); b.distanceMi = 5
        book.drives = [b, a]                       // newest first in the book
        var c = DriveSummary(start: Date(timeIntervalSince1970: 200_000)); c.distanceMi = 1
        book.current = c
        let lines = DriveHistoryCSV.document(book).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 4)
        let cols = DriveHistoryCSV.header.split(separator: ",").count
        for l in lines { XCTAssertEqual(l.split(separator: ",", omittingEmptySubsequences: false).count, cols) }
        XCTAssertTrue(lines[1].hasPrefix("1970-01-01T00:00:00Z,"))
        XCTAssertTrue(lines[1].contains(",20.0,6.40,2.260,353,1.210,70.8,,,,24.8,28.4,0"))
        XCTAssertTrue(lines[3].hasSuffix(",1"))
    }
}
