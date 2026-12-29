import Foundation

public enum Units {
    public static let kmPerMile = 1.609344
    public static let mpsPerMph = 0.44704
    public static let metersPerMile = 1609.344
    public static func cToF(_ c: Double) -> Double { c * 9 / 5 + 32 }
    public static func fToC(_ f: Double) -> Double { (f - 32) * 5 / 9 }
}

/// Integrates power and speed into distance/energy, and derives Wh/mi + range.
/// Two layers: per-drive counters (reset each drive) and a rolling, distance-indexed history that
/// spans drives and app restarts (see `EnergyHistory`), so "last 10/30/100 mi" keeps building up.
/// Not thread-safe: own it from one actor.
public struct EnergyModel: Sendable {
    public struct Point: Sendable, Equatable, Codable {
        public var distanceMi: Double   // cumulative over all tracked driving
        public var energyKWh: Double    // cumulative, net (regen subtracts)
        public init(distanceMi: Double, energyKWh: Double) {
            self.distanceMi = distanceMi
            self.energyKWh = energyKWh
        }
    }

    /// kWh per 100% of the dash (HMI) SoC. Car-measured: 2AB8 energy / HMI SoC = 66.6-67.1 kWh over 4 reads
    /// (2026-12-14/15), and integrated pack energy matches 2AB8 deltas within 1.5-6%. The old 77 kWh overstated
    /// remaining energy and range by ~15%. 2AB2 (71.8 kWh) includes a bottom buffer the dash SoC doesn't show.
    public static let kWhPerFullSoC = 66.7

    /// Converts dash SoC % to kWh (see `kWhPerFullSoC`). Name kept for the existing call sites.
    public var usableKWh: Double
    /// 2AB8 is polled every 30 s; older than this, fall back to SoC x usableKWh.
    public var energyContentMaxAge: TimeInterval = 120
    /// Gaps longer than this are not integrated (dropped BLE link, app suspended).
    public var maxGap: TimeInterval = 5

    public private(set) var latest = TelemetrySample(timestamp: .distantPast)
    public private(set) var driveDistanceMi: Double = 0
    public private(set) var driveEnergyKWh: Double = 0
    /// Cabin climate only (PTC heater + A/C compressor): 0364 minus battery heater and base aux. See `HVACSplit`.
    public private(set) var driveHvacKWh: Double = 0
    /// HV battery heater energy this drive (DID 1620). nil until the car has reported that DID.
    public private(set) var driveConditioningKWh: Double?
    /// Live cabin climate draw, kW, smoothed over `cabinSmoothingSeconds` so the warm-up surge
    /// (6-7 kW for the first minutes on a cold morning) doesn't dominate a whole-trip projection.
    /// nil until the car has reported 0364.
    public private(set) var liveCabinKW: Double?
    public var cabinSmoothingSeconds: TimeInterval = 300
    /// Lifetime counters behind `history`; only ever grow.
    public private(set) var totalDistanceMi: Double = 0
    public private(set) var totalEnergyKWh: Double = 0
    public private(set) var history: [Point] = []

    private var lastTimestamp: Date?
    /// When 2AB8 last arrived (merged samples keep old values, so track freshness separately).
    private var energyContentAt: Date?
    private var lastHistoryDistance: Double = -1
    /// Keep one point per 0.1 mi; 100 mi window = ~1000 points.
    private let historyResolutionMi = 0.1
    private let historyMaxMi = 150.0

    public init(usableKWh: Double = EnergyModel.kWhPerFullSoC) {
        self.usableKWh = usableKWh
    }

    /// `integrate: false` (charge session in progress) updates the live values only: charge energy must not land
    /// in the drive counters or the rolling Wh/mi history (a 10 kWh overnight charge would wreck the averages).
    public mutating func ingest(_ partial: TelemetrySample, integrate: Bool = true) {
        let merged = latest.merging(partial)
        defer { latest = merged }
        if partial[.energyContentKWh] != nil { energyContentAt = partial.timestamp }
        let split = HVACSplit(merged)
        if merged[.batteryHeaterA] != nil, driveConditioningKWh == nil { driveConditioningKWh = 0 }
        guard let prev = lastTimestamp else {
            lastTimestamp = merged.timestamp
            if let split, liveCabinKW == nil { liveCabinKW = split.cabinKW }
            return
        }
        let dt = merged.timestamp.timeIntervalSince(prev)
        guard dt > 0 else { return }
        lastTimestamp = merged.timestamp
        guard dt <= maxGap, integrate else { return }

        let hours = dt / 3600
        if let kw = merged.packPowerKW { driveEnergyKWh += kw * hours; totalEnergyKWh += kw * hours }
        if let split {
            driveHvacKWh += split.cabinKW * hours
            if driveConditioningKWh != nil { driveConditioningKWh! += split.batteryHeaterKW * hours }
            let a = 1 - exp(-dt / max(cabinSmoothingSeconds, 1))
            liveCabinKW = liveCabinKW.map { $0 + a * (split.cabinKW - $0) } ?? split.cabinKW
        }
        if let kph = merged[.speedKph] {
            let d = kph / Units.kmPerMile * hours
            driveDistanceMi += d
            totalDistanceMi += d
        }

        if totalDistanceMi - lastHistoryDistance >= historyResolutionMi {
            history.append(Point(distanceMi: totalDistanceMi, energyKWh: totalEnergyKWh))
            lastHistoryDistance = totalDistanceMi
            if let first = history.first, totalDistanceMi - first.distanceMi > historyMaxMi {
                history.removeFirst(max(1, history.count / 10))
            }
        }
    }

    /// Starts a new drive. The rolling history (and so the 10/30/100 mi averages) carries over.
    public mutating func resetDrive() {
        driveDistanceMi = 0; driveEnergyKWh = 0; driveHvacKWh = 0
        driveConditioningKWh = driveConditioningKWh.map { _ in 0 }
        lastTimestamp = nil
    }

    /// Clears everything, history included (mock mode, tests).
    public mutating func resetAll() {
        self = EnergyModel(usableKWh: usableKWh)
    }

    // MARK: Persistence

    public var historySnapshot: EnergyHistory {
        EnergyHistory(points: history, totalDistanceMi: totalDistanceMi, totalEnergyKWh: totalEnergyKWh)
    }

    /// Load saved rolling history (call before the first sample).
    public mutating func restore(_ h: EnergyHistory) {
        history = h.points
        totalDistanceMi = max(h.totalDistanceMi, h.points.last?.distanceMi ?? 0)
        totalEnergyKWh = h.points.isEmpty ? h.totalEnergyKWh : max(h.totalEnergyKWh, h.points.last!.energyKWh)
        lastHistoryDistance = history.last?.distanceMi ?? -1
    }

    /// Continue a drive that was interrupted by an app restart.
    public mutating func restoreDrive(distanceMi: Double, energyKWh: Double, hvacKWh: Double) {
        driveDistanceMi = distanceMi; driveEnergyKWh = energyKWh; driveHvacKWh = hvacKWh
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

    /// Miles of history actually available for a window (<= `miles`).
    public func availableMi(window miles: Double) -> Double {
        guard let first = history.first, let last = history.last else { return 0 }
        return min(miles, last.distanceMi - first.distanceMi)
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
        /// Bucket midpoint, miles before the latest point.
        public var distanceAgoMi: Double
        public var whPerMi: Double
    }

    /// Series for charting: Wh/mi per bucket over the last `miles`, or over the history that exists
    /// if that's shorter (a 0.7 mi drive still gives a line, not one lonely bucket).
    /// Buckets are never narrower than the 0.1 mi history resolution.
    public func series(miles: Double, buckets: Int = 20) -> [SeriesPoint] {
        guard let first = history.first, let last = history.last, buckets > 0 else { return [] }
        let span = min(miles, last.distanceMi - first.distanceMi)
        guard span >= 2 * historyResolutionMi else { return [] }
        let step = max(span / Double(buckets), historyResolutionMi)
        let floor = last.distanceMi - span
        var out: [SeriesPoint] = []
        var hi = last.distanceMi
        while hi - floor > step / 2 {
            let lo = max(hi - step, floor)
            if let a = history.last(where: { $0.distanceMi <= lo + 1e-9 }) ?? history.first,
               let b = history.last(where: { $0.distanceMi <= hi + 1e-9 }),
               b.distanceMi - a.distanceMi > historyResolutionMi / 2 {
                out.append(SeriesPoint(distanceAgoMi: last.distanceMi - (a.distanceMi + b.distanceMi) / 2,
                                       whPerMi: (b.energyKWh - a.energyKWh) * 1000 / (b.distanceMi - a.distanceMi)))
            }
            hi = lo
        }
        return out.reversed()
    }

    /// Remaining energy: the BMS's own energy-content reading (2AB8) while it's fresh, else dash SoC x usableKWh.
    public var remainingKWh: Double? {
        freshEnergyContentKWh ?? latest[.socPercent].map { $0 / 100 * usableKWh }
    }

    /// `remainingKWh` is the car's own reading right now, not the SoC fallback.
    public var remainingIsFromCar: Bool { freshEnergyContentKWh != nil }

    private var freshEnergyContentKWh: Double? {
        guard let e = latest[.energyContentKWh], e > 0, let at = energyContentAt,
              latest.timestamp.timeIntervalSince(at) <= energyContentMaxAge else { return nil }
        return e
    }

    public func projectedRangeMi(windowMi: Double = 30) -> Double? {
        guard let kwh = remainingKWh, let whmi = rollingWhPerMi(miles: windowMi) ?? driveWhPerMi, whmi > 50 else { return nil }
        return kwh * 1000 / whmi
    }
}

/// Splits the HV auxiliary power DID (0364) into what it's spent on.
/// Car-verified 2026-12-15 (heater-on drive, 26F): 0364 = cabin PTC/compressor + battery heater + ~0.2 kW base
/// (DC-DC/12 V, pumps). Least-squares fit over the drive: 0364 = 0.098*0801raw + 0.336*1620A + 0.18 kW, R^2 0.99.
/// Uses 0364 as the single source of truth and subtracts the battery heater (1620 A x pack V) and the base load,
/// so cabin + heater + base always add back up to 0364.
public struct HVACSplit: Sendable, Equatable {
    /// Heater-off baseline seen on 2026-12-14 (0364 avg 0.24 kW, 0360 x V 0.27 kW) and in the fit's intercept.
    public static let defaultBaseKW = 0.2
    /// Used for the battery heater's kW when pack voltage hasn't arrived yet.
    public static let nominalPackV = 360.0

    public var totalKW: Double
    public var cabinKW: Double
    public var batteryHeaterKW: Double
    public var baseKW: Double

    public init?(_ s: TelemetrySample, baseKW: Double = HVACSplit.defaultBaseKW) {
        guard let total = s[.hvacPowerKW], total.isFinite else { return nil }
        let t = max(total, 0)
        let base = min(max(baseKW, 0), t)
        let heaterRaw = max(s[.batteryHeaterA] ?? 0, 0) * (s[.packVoltage] ?? Self.nominalPackV) / 1000
        let heater = min(heaterRaw, t - base)
        self.totalKW = t
        self.baseKW = base
        self.batteryHeaterKW = heater
        self.cabinKW = max(t - base - heater, 0)
    }
}

/// Rolling history as saved to disk.
public struct EnergyHistory: Codable, Sendable, Equatable {
    public var points: [EnergyModel.Point]
    public var totalDistanceMi: Double
    public var totalEnergyKWh: Double
    public init(points: [EnergyModel.Point] = [], totalDistanceMi: Double = 0, totalEnergyKWh: Double = 0) {
        self.points = points
        self.totalDistanceMi = totalDistanceMi
        self.totalEnergyKWh = totalEnergyKWh
    }
}
