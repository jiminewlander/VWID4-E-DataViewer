import XCTest
@testable import ID4Core

final class ChargeTrackerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 2_000_000)

    /// Merged sample: parked unless `kph` says otherwise. Current in app convention (negative = into pack).
    private func sample(_ sec: Double, amps: Double, volts: Double = 380, kph: Double = 0, soc: Double = 50,
                        aux: Double = 0.25, mode: Double? = nil, energy: Double? = nil) -> TelemetrySample {
        var s = TelemetrySample(timestamp: t0.addingTimeInterval(sec),
                                values: [.packVoltage: volts, .packCurrent: amps, .speedKph: kph,
                                         .socPercent: soc, .hvacPowerKW: aux, .packTempMinC: 4, .packTempMaxC: 5])
        s[.carMode] = mode
        s[.energyContentKWh] = energy
        return s
    }

    /// Feed every `step` s from `from` to `to` (exclusive); returns any finished sessions.
    @discardableResult
    private func run(_ t: inout ChargeTracker, from: Double, to: Double, step: Double = 15,
                     _ make: (Double) -> TelemetrySample) -> [ChargeSession] {
        var out: [ChargeSession] = []
        var sec = from
        while sec < to {
            if let done = t.ingest(make(sec)) { out.append(done) }
            sec += step
        }
        return out
    }

    func testLevel1SessionFromPackCurrent() {
        // 120 V L1: -3.2 A x 380 V = 1.216 kW into the pack, sparse 15 s polling, 2 hours.
        var t = ChargeTracker()
        run(&t, from: 0, to: 45) { self.sample($0, amps: -3.2) }
        XCTAssertNil(t.active, "needs a full minute before it counts")
        run(&t, from: 45, to: 7200) { self.sample($0, amps: -3.2) }
        let a = try! XCTUnwrap(t.active)
        XCTAssertEqual(a.kind, .ac)
        XCTAssertEqual(a.start, t0, "session is backdated to when charging was first seen")
        let expectedIn: Double = 1.216 * Double(7200 - 60 - 15) / 3600
        XCTAssertEqual(a.integratedInKWh, expectedIn, accuracy: 0.02)
        XCTAssertEqual(a.avgChargeKW!, 1.216, accuracy: 0.01)
        XCTAssertEqual(a.integratedOutKWh, 0)
        XCTAssertGreaterThan(a.points.count, 100)
        XCTAssertLessThanOrEqual(a.points.count, 7200 / 60 + 1)

        // Charge stops (car idles at +0.6 A): closes after 5 quiet minutes, ending when it went quiet.
        let done = run(&t, from: 7200, to: 7200 + 400) { self.sample($0, amps: 0.6) }
        XCTAssertEqual(done.count, 1)
        XCTAssertNil(t.active)
        XCTAssertEqual(done[0].end, t0.addingTimeInterval(7200))
    }

    func testCarModeStartsImmediatelyAndMarksDC() {
        var t = ChargeTracker()
        _ = t.ingest(sample(0, amps: -0.5, mode: CarMode.acCharging))   // current too small on its own
        XCTAssertEqual(t.active?.kind, .ac)
        _ = t.ingest(sample(15, amps: -120, volts: 390, mode: CarMode.dcCharging))
        XCTAssertEqual(t.active?.kind, .dc)
    }

    func testPluggedInPreheatDrawsFromPackAndKeepsSession() {
        // 30 min of L1, then a 6.3 kW PTC preheat: 1.2 kW from the wall can't cover it, pack supplies ~5 kW.
        var t = ChargeTracker()
        run(&t, from: 0, to: 1800) { self.sample($0, amps: -3.2) }
        let id = t.active?.id
        let done = run(&t, from: 1800, to: 2700) { self.sample($0, amps: 13, aux: 6.3) }
        XCTAssertTrue(done.isEmpty, "climate load keeps the session open")
        let a = try! XCTUnwrap(t.active)
        XCTAssertEqual(a.id, id)
        XCTAssertEqual(a.kind, .ac)
        // Split up: newer Xcode times out type-checking the one-line literal mix.
        let outKW: Double = 13.0 * 380.0 / 1000.0
        let expectedOut: Double = outKW * 885.0 / 3600.0
        XCTAssertEqual(a.integratedOutKWh, expectedOut, accuracy: 0.03)
        let heatKWh: Double = 6.3 * 885.0 / 3600.0
        let baseKWh: Double = 0.25 * 1740.0 / 3600.0
        XCTAssertEqual(a.hvacKWh, heatKWh + baseKWh, accuracy: 0.01)
        XCTAssertTrue(a.points.contains { $0.packKW < 0 })
    }

    func testParkedPreheatWithoutPlugIsConditioning() {
        var t = ChargeTracker()
        run(&t, from: 0, to: 600) { self.sample($0, amps: 17, aux: 6.5) }
        XCTAssertEqual(t.active?.kind, .conditioning)
    }

    func testDrivingRegenNeverStartsASession() {
        var t = ChargeTracker()
        run(&t, from: 0, to: 600, step: 1) { self.sample($0, amps: -60, kph: 50) }
        XCTAssertNil(t.active)
    }

    func testRedLightWithHeaterInDriveIsNotConditioning() {
        // Dec 21 drive: stopped ~90 s at a light, 7448 = 1, PTC 1.2 kW. Used to start a conditioning session.
        var t = ChargeTracker()
        run(&t, from: 0, to: 120, step: 1) { self.sample($0, amps: 4, aux: 1.2, mode: CarMode.driving) }
        XCTAssertNil(t.active)
        run(&t, from: 120, to: 300, step: 1) { self.sample($0, amps: -2, aux: 1.2, mode: CarMode.driving) }
        XCTAssertNil(t.active, "pack current noise at a stop in D doesn't count as charging either")
    }

    func testDrivingAwayEndsSession() {
        var t = ChargeTracker()
        run(&t, from: 0, to: 900) { self.sample($0, amps: -3.2) }
        XCTAssertNotNil(t.active)
        let done = run(&t, from: 900, to: 930) { self.sample($0, amps: 20, kph: 20) }
        XCTAssertEqual(done.count, 1)
        XCTAssertNil(t.active)
    }

    func testSilenceClosesSessionAtLastSample() {
        var t = ChargeTracker()
        run(&t, from: 0, to: 900) { self.sample($0, amps: -3.2) }
        let lastT = t0.addingTimeInterval(885)
        let done = t.ingest(sample(900 + ChargeTracker.maxSilence + 60, amps: 0.5))
        XCTAssertEqual(done?.end, lastT)
    }

    func testShortBlipIsDropped() {
        var t = ChargeTracker()
        run(&t, from: 0, to: 120) { self.sample($0, amps: -3.2) }
        XCTAssertNotNil(t.active)
        XCTAssertNil(t.finish(), "2 minutes / 0.02 kWh isn't a session")
    }

    func testEnergyCounterDeltaPreferredOnceItMoves() {
        var t = ChargeTracker()
        run(&t, from: 0, to: 3600) { sec in self.sample(sec, amps: -3.2, energy: 30.0 + 1.2 * sec / 3600.0) }
        let a = try! XCTUnwrap(t.active)
        XCTAssertEqual(a.energyDeltaKWh!, 1.2 * (3585 - 60) / 3600, accuracy: 0.001)
        XCTAssertEqual(a.packAddedKWh, a.energyDeltaKWh!, accuracy: 1e-9)
        var w = a
        w.wallKWh = 1.4
        XCTAssertEqual(w.efficiency!, a.energyDeltaKWh! / 1.4, accuracy: 1e-9)
    }

    func testHoursToTarget() {
        // 60% -> 80% = 20% x 66.7 kWh = 13.3 kWh at 1.2 kW = ~11.1 h
        XCTAssertEqual(ChargeSession.hoursTo(targetSoC: 80, from: 60, kw: 1.2)!, 11.12, accuracy: 0.05)
        XCTAssertNil(ChargeSession.hoursTo(targetSoC: 80, from: 85, kw: 1.2))
        XCTAssertNil(ChargeSession.hoursTo(targetSoC: 80, from: 60, kw: -4))
    }

    func testBookKeepsCurvesForRecentSessionsOnly() throws {
        var b = ChargeBook()
        for i in 0..<(ChargeBook.curvesKept + 5) {
            b.add(ChargeSession.demoL1(endingAt: t0.addingTimeInterval(Double(i) * 86_400)))
        }
        XCTAssertEqual(b.sessions.count, ChargeBook.curvesKept + 5)
        XCTAssertFalse(b.sessions[0].points.isEmpty)
        XCTAssertTrue(b.sessions.last!.points.isEmpty)
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).json")
        try b.save(to: url)
        XCTAssertEqual(ChargeBook.load(from: url), b)
    }

    func testDemoSessionLooksLikeL1() {
        let s = ChargeSession.demoL1(endingAt: t0)
        XCTAssertEqual(s.avgChargeKW!, 1.18, accuracy: 0.05)
        XCTAssertGreaterThan(s.integratedOutKWh, 1)   // the preheat tail
        XCTAssertEqual(s.efficiency!, s.packAddedKWh / 12.6, accuracy: 1e-9)
        XCTAssertNotNil(s.bmsChargedKWh)
    }

    func testChargeHistoryCSVColumns() {
        var b = ChargeBook()
        b.add(.demoL1(endingAt: t0))
        b.active = ChargeSession(start: t0, kind: .ac)
        let lines = ChargeHistoryCSV.document(b).split(separator: "\n").map(String.init)
        XCTAssertEqual(lines.count, 3)
        let cols = ChargeHistoryCSV.header.split(separator: ",").count
        for l in lines { XCTAssertEqual(l.split(separator: ",", omittingEmptySubsequences: false).count, cols) }
    }
}

final class ChargePollingTests: XCTestCase {
    func testChargeModeCapsRates() {
        let pids = [
            PIDDefinition(field: .packVoltage, ecu: "bms", did: "1E3B", decoder: DIDDecoder(length: 2),
                          pollHz: 4, verified: false, enabled: true, source: "t", notes: nil),
            PIDDefinition(field: .outsideTempC, ecu: "climate", did: "2609", decoder: DIDDecoder(length: 1),
                          pollHz: 0.2, verified: false, enabled: true, source: "t", notes: nil),
            PIDDefinition(field: .usableCapacityKWh, ecu: "akku", did: "2AB2", decoder: DIDDecoder(length: 4),
                          pollHz: 1.0 / 300, verified: false, enabled: true, source: "t", notes: nil),
        ]
        var s = PollScheduler(pids: pids)
        s.setChargeMode(true)
        XCTAssertEqual(s.effectiveHz(pids[0]), 1.0 / 15, accuracy: 1e-9)
        XCTAssertEqual(s.effectiveHz(pids[1]), 1.0 / 60, accuracy: 1e-9)   // Climatronic naps
        XCTAssertEqual(s.effectiveHz(pids[2]), 1.0 / 300, accuracy: 1e-9)  // already slower: unchanged
        // Polled just now: nothing due for 15 s.
        let t = Date(timeIntervalSince1970: 0)
        pids.forEach { s.markPolled($0, at: t) }
        XCTAssertNil(s.nextBatch(now: t.addingTimeInterval(10), currentECU: nil))
        XCTAssertEqual(s.nextBatch(now: t.addingTimeInterval(16), currentECU: nil)?.pids.map(\.did), ["1E3B"])
        s.setChargeMode(false)
        XCTAssertEqual(s.effectiveHz(pids[0]), 4)
    }

    func testChargeEnergyStaysOutOfDriveAndHistory() {
        var m = EnergyModel()
        let t0 = Date(timeIntervalSince1970: 0)
        for i in 0..<600 {
            m.ingest(TelemetrySample(timestamp: t0.addingTimeInterval(Double(i)),
                                     values: [.packVoltage: 380, .packCurrent: -3.2, .speedKph: 0]),
                     integrate: false)
        }
        XCTAssertEqual(m.driveEnergyKWh, 0)
        XCTAssertEqual(m.totalEnergyKWh, 0)
        XCTAssertEqual(m.latest.packPowerKW!, -1.216, accuracy: 1e-9)
    }

    func testCatalogHasChargeDIDs() throws {
        let c = try PIDCatalog.bundledMEB()
        XCTAssertGreaterThanOrEqual(c.version, 6)
        let mode = try XCTUnwrap(c.pids.first { $0.field == .carMode })
        XCTAssertEqual(mode.did, "7448")
        XCTAssertEqual(mode.decoder.decode([0x04, 0x00]), 4)
        let cum = try XCTUnwrap(c.pids.first { $0.field == .cumulativeChargedKWh })
        // 10,000 kWh * 8583.07 = 85,830,712 = 0x051D_AC38 at bytes 8-11
        let payload: [UInt8] = [0, 0, 0, 0, 0, 0, 0, 0, 0x05, 0x1D, 0xAC, 0x38, 0, 0, 0, 0]
        XCTAssertEqual(cum.decoder.decode(payload)!, 10_000, accuracy: 0.01)
    }
}
