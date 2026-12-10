import Foundation

public enum Units {
    public static let kmPerMile = 1.609344
    public static let mpsPerMph = 0.44704
    public static let metersPerMile = 1609.344
    public static func cToF(_ c: Double) -> Double { c * 9 / 5 + 32 }
    public static func fToC(_ f: Double) -> Double { (f - 32) * 5 / 9 }
}

/// Integrates power and speed into distance/energy, and derives Wh/mi + range.
/// Distance-indexed so "last 10/30/100 mi" windows are cheap. Not thread-safe: own it from one actor.
public struct EnergyModel: Sendable {
    public struct Point: Sendable, Equatable {
        public var distanceMi: Double   // cumulative
        public var energyKWh: Double    // cumulative, net (regen subtracts)
    }

    public var usableKWh: Double
    /// Gaps longer than this are not integrated (dropped BLE link, app suspended).
    public var maxGap: TimeInterval = 5

    public private(set) var latest = TelemetrySample(timestamp: .distantPast)
    public private(set) var driveDistanceMi: Double = 0
    public private(set) var driveEnergyKWh: Double = 0
    public private(set) var driveHvacKWh: Double = 0
    public private(set) var history: [Point] = []

    private var lastTimestamp: Date?
    private var lastHistoryDistance: Double = -1
    /// Keep one point per 0.1 mi; 100 mi window = ~1000 points.
    private let historyResolutionMi = 0.1
    private let historyMaxMi = 150.0

    public init(usableKWh: Double = 77) {
        self.usableKWh = usableKWh
    }

    public mutating func ingest(_ partial: TelemetrySample) {
        let merged = latest.merging(partial)
        defer { latest = merged }
        guard let prev = lastTimestamp else { lastTimestamp = merged.timestamp; return }
        let dt = merged.timestamp.timeIntervalSince(prev)
        guard dt > 0 else { return }
        lastTimestamp = merged.timestamp
        guard dt <= maxGap else { return }

        let hours = dt / 3600
        if let kw = merged.packPowerKW { driveEnergyKWh += kw * hours }
        if let hv = merged[.hvacPowerKW] { driveHvacKWh += hv * hours }
        if let kph = merged[.speedKph] { driveDistanceMi += kph / Units.kmPerMile * hours }

        if driveDistanceMi - lastHistoryDistance >= historyResolutionMi {
            history.append(Point(distanceMi: driveDistanceMi, energyKWh: driveEnergyKWh))
            lastHistoryDistance = driveDistanceMi
            if let first = history.first, driveDistanceMi - first.distanceMi > historyMaxMi {
                history.removeFirst(max(1, history.count / 10))
            }
        }
    }

    public mutating func resetDrive() {
        driveDistanceMi = 0; driveEnergyKWh = 0; driveHvacKWh = 0
        history = []; lastHistoryDistance = -1; lastTimestamp = nil
    }

    // MARK: Derived

    public var speedMph: Double? { latest[.speedKph].map { $0 / Units.kmPerMile } }

    /// Instantaneous Wh/mi. nil below ~3 mph where it blows up.
    public var instantWhPerMi: Double? {
        guard let kw = latest.packPowerKW, let mph = speedMph, mph > 3 else { return nil }
        return kw * 1000 / mph
    }

    public var driveWhPerMi: Double? {
        driveDistanceMi > 0.2 ? driveEnergyKWh * 1000 / driveDistanceMi : nil
    }

    /// Wh/mi over the last `miles` of distance. Falls back to whatever history exists.
    public func rollingWhPerMi(miles: Double) -> Double? {
        guard let last = history.last else { return nil }
        let start = history.last(where: { last.distanceMi - $0.distanceMi >= miles }) ?? history.first!
        let d = last.distanceMi - start.distanceMi
        guard d > 0.2 else { return nil }
        return (last.energyKWh - start.energyKWh) * 1000 / d
    }

    public struct SeriesPoint: Sendable, Equatable, Identifiable {
        public var id: Double { distanceAgoMi }
        public var distanceAgoMi: Double
        public var whPerMi: Double
    }

    /// Series for charting: Wh/mi per bucket over the last `miles`.
    public func series(miles: Double, buckets: Int = 20) -> [SeriesPoint] {
        guard let last = history.last, buckets > 0 else { return [] }
        let step = miles / Double(buckets)
        var out: [SeriesPoint] = []
        for i in 0..<buckets {
            let hi = last.distanceMi - Double(i) * step
            let lo = hi - step
            guard let a = history.last(where: { $0.distanceMi <= lo }),
                  let b = history.last(where: { $0.distanceMi <= hi }),
                  b.distanceMi - a.distanceMi > 0.05 else { continue }
            out.append(SeriesPoint(distanceAgoMi: last.distanceMi - hi,
                                   whPerMi: (b.energyKWh - a.energyKWh) * 1000 / (b.distanceMi - a.distanceMi)))
        }
        return out.reversed()
    }

    public var remainingKWh: Double? { latest[.socPercent].map { $0 / 100 * usableKWh } }

    public func projectedRangeMi(windowMi: Double = 30) -> Double? {
        guard let kwh = remainingKWh, let whmi = rollingWhPerMi(miles: windowMi) ?? driveWhPerMi, whmi > 50 else { return nil }
        return kwh * 1000 / whmi
    }
}
