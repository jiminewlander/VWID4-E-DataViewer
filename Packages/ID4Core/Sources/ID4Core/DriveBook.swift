import Foundation

/// One finished (or in-progress) drive, as listed on the Energy tab.
public struct DriveSummary: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var start: Date
    public var end: Date
    public var distanceMi: Double = 0
    public var energyKWh: Double = 0
    public var hvacKWh: Double = 0
    public var startSoC: Double?
    public var endSoC: Double?
    public var startOdometerKm: Double?
    public var endOdometerKm: Double?
    public var minOutsideTempC: Double?
    public var maxOutsideTempC: Double?

    public init(id: UUID = UUID(), start: Date) {
        self.id = id
        self.start = start
        self.end = start
    }

    public var whPerMi: Double? { distanceMi > 0.2 ? energyKWh * 1000 / distanceMi : nil }
    public var duration: TimeInterval { end.timeIntervalSince(start) }
}

/// Everything that survives an app restart: the rolling Wh/mi history plus the drive list.
/// Plain Codable JSON (one small file) rather than SwiftData: ~1,500 history points and a few
/// hundred drives is <200 KB, needs no queries, and stays readable in the Files app.
public struct DriveBook: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    /// A sample this long after the last one starts a new drive; shorter gaps (BLE dropout,
    /// a quick stop) continue the same drive.
    public static let newDriveAfter: TimeInterval = 10 * 60
    /// Drives shorter than this (sitting in the driveway with the CX connected) aren't listed.
    public static let minDriveMi = 0.1
    public static let maxDrives = 1000

    public var version = DriveBook.currentVersion
    public var history = EnergyHistory()
    /// Finished drives, newest first.
    public var drives: [DriveSummary] = []
    public var current: DriveSummary?

    public init() {}

    /// True if a sample at `t` belongs to a new drive (none yet, or the last one went quiet).
    public func needsNewDrive(at t: Date) -> Bool {
        guard let c = current else { return true }
        return t.timeIntervalSince(c.end) > Self.newDriveAfter
    }

    /// Close the current drive (kept only if it covered real distance).
    public mutating func finishCurrent() {
        defer { current = nil }
        guard let c = current, c.distanceMi >= Self.minDriveMi else { return }
        drives.insert(c, at: 0)
        if drives.count > Self.maxDrives { drives.removeLast(drives.count - Self.maxDrives) }
    }

    public mutating func beginDrive(at t: Date) {
        finishCurrent()
        current = DriveSummary(start: t)
    }

    /// Copy the model's drive counters and latest readings into the current drive.
    public mutating func update(from e: EnergyModel) {
        guard var c = current else { return }
        let s = e.latest
        c.end = max(c.end, s.timestamp)
        c.distanceMi = e.driveDistanceMi
        c.energyKWh = e.driveEnergyKWh
        c.hvacKWh = e.driveHvacKWh
        if let soc = s[.socPercent] { if c.startSoC == nil { c.startSoC = soc }; c.endSoC = soc }
        if let odo = s[.odometerKm], odo > 0 { if c.startOdometerKm == nil { c.startOdometerKm = odo }; c.endOdometerKm = odo }
        if let t = s[.outsideTempC] {
            c.minOutsideTempC = min(c.minOutsideTempC ?? t, t)
            c.maxOutsideTempC = max(c.maxOutsideTempC ?? t, t)
        }
        current = c
        history = e.historySnapshot
    }

    // MARK: File I/O

    public static func load(from url: URL) -> DriveBook? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let book = try? d.decode(DriveBook.self, from: data), book.version <= currentVersion else { return nil }
        return book
    }

    public func save(to url: URL) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try e.encode(self).write(to: url, options: .atomic)
    }
}
