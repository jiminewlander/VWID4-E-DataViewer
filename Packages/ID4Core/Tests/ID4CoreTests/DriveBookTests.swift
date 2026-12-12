import XCTest
@testable import ID4Core

final class DriveBookTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    /// 1 Hz samples at `mph` and `kw` for `seconds`.
    private func drive(_ m: inout EnergyModel, from start: Date, seconds: Int, mph: Double = 30, kw: Double = 9,
                       soc: Double = 75, odoKm: Double = 29_955, book: inout DriveBook) {
        for i in 0..<seconds {
            let t = start.addingTimeInterval(Double(i))
            if book.needsNewDrive(at: t) {
                if book.current != nil { m.resetDrive() }
                book.beginDrive(at: t)
            }
            m.ingest(TelemetrySample(timestamp: t, values: [.speedKph: mph * Units.kmPerMile, .packVoltage: 400,
                                                             .packCurrent: kw * 1000 / 400, .socPercent: soc,
                                                             .odometerKm: odoKm, .outsideTempC: 9]))
            book.update(from: m)
        }
    }

    func testShortDriveStillDrawsALine() {
        // The car-test bug: 0.7 mi drive, 30 mi window -> chart had a single bucket and drew nothing.
        var m = EnergyModel()
        var book = DriveBook()
        drive(&m, from: t0, seconds: 84, book: &book)   // 30 mph * 84 s = 0.7 mi
        XCTAssertEqual(m.driveDistanceMi, 0.7, accuracy: 0.02)
        for window in [10.0, 30, 100] {
            let s = m.series(miles: window)
            XCTAssertGreaterThanOrEqual(s.count, 2, "window \(window)")
            XCTAssertLessThanOrEqual(s.map(\.distanceAgoMi).max()!, 0.7)
            s.forEach { XCTAssertEqual($0.whPerMi, 300, accuracy: 15) }
        }
        XCTAssertEqual(m.availableMi(window: 30), 0.65, accuracy: 0.1)
    }

    func testSeriesBucketsOverLongHistory() {
        var m = EnergyModel()
        var book = DriveBook()
        drive(&m, from: t0, seconds: 3600 * 2, mph: 60, kw: 18, book: &book)   // 120 mi at 300 Wh/mi
        let s = m.series(miles: 100)
        XCTAssertEqual(s.count, 20)
        XCTAssertEqual(s.first!.distanceAgoMi, 97.5, accuracy: 0.2)
        s.forEach { XCTAssertEqual($0.whPerMi, 300, accuracy: 3) }
    }

    func testDriveBoundaryAndHistoryCarriesOver() {
        var m = EnergyModel()
        var book = DriveBook()
        drive(&m, from: t0, seconds: 600, book: &book)                                   // 5 mi
        // 2 min BLE dropout: same drive.
        drive(&m, from: t0.addingTimeInterval(720), seconds: 600, book: &book)           // +5 mi
        XCTAssertEqual(book.current!.distanceMi, 10, accuracy: 0.1)
        XCTAssertTrue(book.drives.isEmpty)
        // Next morning: new drive, rolling history keeps the old miles.
        drive(&m, from: t0.addingTimeInterval(86_400), seconds: 120, book: &book)        // 1 mi
        XCTAssertEqual(book.drives.count, 1)
        XCTAssertEqual(book.drives[0].distanceMi, 10, accuracy: 0.1)
        XCTAssertEqual(book.drives[0].whPerMi!, 300, accuracy: 5)
        XCTAssertEqual(book.drives[0].startSoC, 75)
        XCTAssertEqual(book.drives[0].endOdometerKm, 29_955)
        XCTAssertEqual(m.driveDistanceMi, 1, accuracy: 0.05)
        XCTAssertEqual(m.availableMi(window: 30), 11, accuracy: 0.2)
        XCTAssertEqual(m.rollingWhPerMi(miles: 30)!, 300, accuracy: 5)
    }

    func testTinyDrivesAreNotListed() {
        var book = DriveBook()
        var m = EnergyModel()
        drive(&m, from: t0, seconds: 60, mph: 0, book: &book)   // parked with CX connected
        book.finishCurrent()
        XCTAssertTrue(book.drives.isEmpty)
    }

    func testRoundTripThroughDiskRestoresAverages() throws {
        var m = EnergyModel()
        var book = DriveBook()
        drive(&m, from: t0, seconds: 1200, book: &book)   // 10 mi
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("drivebook-\(UUID().uuidString)/drive-book.json")
        try book.save(to: url)
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        let loaded = try XCTUnwrap(DriveBook.load(from: url))
        XCTAssertEqual(loaded, book)
        var m2 = EnergyModel()
        m2.restore(loaded.history)
        let c = try XCTUnwrap(loaded.current)
        m2.restoreDrive(distanceMi: c.distanceMi, energyKWh: c.energyKWh, hvacKWh: c.hvacKWh)
        XCTAssertEqual(m2.rollingWhPerMi(miles: 10)!, m.rollingWhPerMi(miles: 10)!, accuracy: 1e-9)
        XCTAssertEqual(m2.series(miles: 10), m.series(miles: 10))

        // Keeps accumulating on top after restart (no jump back to 0 distance).
        var book2 = loaded
        drive(&m2, from: t0.addingTimeInterval(1260), seconds: 120, book: &book2)
        XCTAssertEqual(m2.totalDistanceMi, m.totalDistanceMi + 1, accuracy: 0.05)
        XCTAssertEqual(book2.current!.distanceMi, 11, accuracy: 0.1)
        XCTAssertEqual(m2.history.last!.distanceMi, m2.totalDistanceMi, accuracy: 0.1)
    }

    func testCorruptFileLoadsAsNil() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bad-\(UUID().uuidString).json")
        try Data("{not json".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        XCTAssertNil(DriveBook.load(from: url))
    }
}
