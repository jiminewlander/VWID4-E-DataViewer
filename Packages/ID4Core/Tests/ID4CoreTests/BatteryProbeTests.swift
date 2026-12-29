import XCTest
@testable import ID4Core

final class BatteryProbeTests: XCTestCase {
    func testEveryPlannedRequestIsReadOnlyAndOnAKnownECU() throws {
        let ecus = try PIDCatalog.bundledMEB().ecus
        for s in BatteryProbePlan.core + BatteryProbePlan.sweep {
            XCTAssertTrue(UDSReadOnly.allows(s.command), s.command)
            XCTAssertTrue(UDSReadOnly.allows(s.request), s.request)
            XCTAssertNotNil(ecus[s.ecu], s.ecu)
        }
    }

    func testGateBlocksEverythingElse() {
        for c in ["14FFFFFF", "2E1E4000", "31010203", "1003", "2701", "1101", "190", "1901FF", "19020D1", "190600A624", "1903", "190800A624FF", "ATZ", "22", "221E40FF", "22 1E40"] {
            XCTAssertFalse(UDSReadOnly.allows(c), c)
        }
    }

    func testPlanCoverage() {
        let cells = BatteryProbePlan.cells(1)
        XCTAssertEqual(cells.first?.command, "221E401")
        XCTAssertEqual(cells[95].request, "221E9F")
        XCTAssertEqual(cells.last?.request, "221EAB")
        XCTAssertEqual(BatteryProbePlan.temperatures.map(\.request).suffix(3), ["221EBD", "227425", "227426"])
        let core = Set(BatteryProbePlan.core.map(\.request))
        XCTAssertTrue(core.isDisjoint(with: BatteryProbePlan.sweep.map(\.request)))
    }

    func testParkedCheck() {
        XCTAssertNil(ProbeParkedCheck.refusal(speed: .kph(0), mode: 1))
        XCTAssertNotNil(ProbeParkedCheck.refusal(speed: .kph(1), mode: 1))
        XCTAssertNil(ProbeParkedCheck.refusal(speed: .notAvailable, mode: 4))
        XCTAssertNotNil(ProbeParkedCheck.refusal(speed: .notAvailable, mode: 1))
        XCTAssertNotNil(ProbeParkedCheck.refusal(speed: .notAvailable, mode: nil))
        XCTAssertNotNil(ProbeParkedCheck.refusal(speed: .failed("No data"), mode: 0))
    }

    private func dtcStep() -> BatteryProbeStep { BatteryProbePlan.core.first { $0.group == .faults }! }

    func testFaultCodes() throws {
        let none = try ELMResponseParser.probePayload(raw: "5902FF", step: dtcStep())
        XCTAssertEqual(DiagnosticTroubleCode.parse(none), [])
        // Two codes, multi-frame: 59 02 FF | 0A A6 1A 09 | D1 00 87 08
        let two = try ELMResponseParser.probePayload(raw: "00B\r0:5902FF0AA61A\r1:09D1008708AAAA", step: dtcStep())
        let codes = try XCTUnwrap(DiagnosticTroubleCode.parse(two))
        XCTAssertEqual(codes.map(\.code), ["697882 (0AA61A)", "13697159 (D10087)"])
        XCTAssertTrue(codes[0].failingNow && codes[0].confirmed)
        XCTAssertFalse(codes[1].failingNow)
        XCTAssertThrowsError(try ELMResponseParser.probePayload(raw: "7F1922", step: dtcStep())) {
            XCTAssertEqual($0 as? ELMError, .negativeResponse(service: 0x19, nrc: 0x22))
        }
        XCTAssertNil(DiagnosticTroubleCode.parse([0xFF, 0x0A, 0xA6]))
    }

    /// Reply from the car, 2026-12-29.
    func testCarFaultCodeAndItsDetailRequests() throws {
        let c = try XCTUnwrap(DiagnosticTroubleCode.parse([0xFF, 0x00, 0xA6, 0x24, 0x2E]))
        XCTAssertEqual(c.map(\.code), ["42532 (00A624)"])
        XCTAssertFalse(c[0].failingNow)
        XCTAssertTrue(c[0].confirmed && c[0].pending)
        let steps = BatteryProbePlan.faultDetails(c)
        XCTAssertEqual(steps.map(\.command), ["190600A624FF", "190400A624FF"])
        XCTAssertTrue(steps.allSatisfy { UDSReadOnly.allows($0.command) })
        XCTAssertEqual(try ELMResponseParser.probePayload(raw: "590600A6242E", step: steps[0]), [0x00, 0xA6, 0x24, 0x2E])
        XCTAssertThrowsError(try ELMResponseParser.probePayload(raw: "590400A6242E", step: steps[0]))
        // A detail reply must not replace the code list.
        var r = BatteryProbeReport(startedAt: Date())
        r.results.append(.init(step: dtcStep(), at: Date(), outcome: .answered([0xFF, 0x00, 0xA6, 0x24, 0x2E])))
        r.results.append(.init(step: steps[0], at: Date(), outcome: .answered([0, 0xA6, 0x24, 0x2E, 1])))
        XCTAssertEqual(r.faultCodes?.count, 1)
    }

    func testReport() {
        let t = Date(timeIntervalSince1970: 0)
        var r = BatteryProbeReport(startedAt: t)
        XCTAssertNil(r.faultCodes)
        func add(_ s: BatteryProbeStep, _ p: [UInt8]) { r.results.append(.init(step: s, at: t, outcome: .answered(p))) }
        let p1 = BatteryProbePlan.cells(1), p2 = BatteryProbePlan.cells(2)
        add(p1[0], [0x0A, 0xF0]); add(p2[0], [0x0A, 0xF2])   // 3.800, 3.802
        add(p1[1], [0x0A, 0xD2]); add(p2[1], [0x0A, 0xD2])   // 3.770
        add(p1[2], [0xFF, 0xFF]); add(p1[3], [0, 0])         // unused slots
        r.results.append(.init(step: dtcStep(), at: t, outcome: .failed("NRC, refused")))
        XCTAssertEqual(r.cells.map(\.number), [1, 2])
        XCTAssertEqual(r.spreadMV!, 31, accuracy: 0.01)
        XCTAssertEqual(r.repeatabilityMV!, 2, accuracy: 0.01)
        XCTAssertEqual(r.lowest?.number, 2)
        XCTAssertNil(r.faultCodes)   // refused must not read as "no faults"
        let csv = r.csv(appInfo: "test")
        XCTAssertTrue(csv.contains("221E40,1,Cell 1,ok,0AF0,volts=3.8 V"))
        XCTAssertTrue(csv.contains("\"NRC, refused\""))
        XCTAssertTrue(csv.contains("volts=implausible"))
    }

    func testCapacityMatchesCatalogDecoder() throws {
        let raw: [UInt8] = [0x05, 0x9D, 0x8A, 0x00]   // ~71.9 kWh
        let pid = try XCTUnwrap(PIDCatalog.bundledMEB().pids.first { $0.did == "2AB2" })
        let step = BatteryProbePlan.core.first { $0.request == "222AB2" }!
        let v = BatteryProbeResult(step: step, at: Date(), outcome: .answered(raw)).value("capacity")
        XCTAssertEqual(v!, pid.decoder.decode(raw)!, accuracy: 0.001)
    }
}
