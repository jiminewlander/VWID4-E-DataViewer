import Foundation

/// Buckets shown on the trip energy screen. Projection lines and live counters both map onto these.
public enum TripEnergyCategory: String, CaseIterable, Sendable, Identifiable {
    /// Wheels: rolling, aero, wind, cold-pack penalty, regen net.
    case driving
    /// Cabin HVAC (PTC heater + compressor): HV aux power (0364) minus battery heater and base load.
    case climate
    /// HV battery heater while driving (DID 1620). nil when the car hasn't reported it (mock, old catalogs).
    case conditioning
    /// 12 V, screens, pumps. Not measured: estimated as a constant load over trip time.
    case other

    public var id: String { rawValue }

    static func of(_ kind: TripEstimate.Line.Kind) -> TripEnergyCategory {
        switch kind {
        case .driving, .wind, .climb, .coldBattery: .driving
        case .climate: .climate
        case .accessories: .other
        }
    }
}

/// Trip projection snapshotted at trip start, plus what actually happened since.
/// Feed it the EnergyModel's cumulative counters; it tracks deltas, so reconnects
/// (which reset those counters) rebase instead of corrupting the trip.
///
/// The projection is linear in distance until routing adds grade/speed per segment:
/// the physics model is steady-cruise, so every load scales with miles at constant speed.
public struct TripTracker: Sendable {
    public struct Point: Sendable, Equatable, Identifiable {
        public var id: Double { miles }
        public var miles: Double
        public var socPercent: Double
        public init(miles: Double, socPercent: Double) { self.miles = miles; self.socPercent = socPercent }
    }

    /// Stretch of the drive that used less (or more) battery than projected. Drives chart shading.
    public struct Band: Sendable, Equatable, Identifiable {
        public var id: Int
        public var points: [Point]
        public var betterThanProjection: Bool
    }

    public struct CategoryLine: Sendable, Equatable, Identifiable {
        public var id: TripEnergyCategory { category }
        public var category: TripEnergyCategory
        /// Actual so far, % of usable battery. nil = no signal for this bucket yet.
        public var actualPercent: Double?
        /// Projection pro-rated to distance driven, % of usable battery.
        public var projectedPercent: Double
        /// actual − projected (positive = used more than projected). nil when actual is nil.
        public var deltaPercent: Double? { actualPercent.map { $0 - projectedPercent } }
        public var isEstimated: Bool
    }

    // MARK: Snapshot at start

    public let input: TripInput
    public let projection: TripEstimate
    public var distanceMi: Double { input.distanceMi }
    public var startSoCPercent: Double { input.startSoCPercent }
    public var usableKWh: Double { input.usableKWh }
    /// Constant load used for the unmeasured "other" bucket. Matches VehicleParams.auxKW.
    public var auxKW: Double

    // MARK: Actuals

    public private(set) var points: [Point]
    public private(set) var drivenMi: Double = 0
    public private(set) var packKWh: Double = 0
    public private(set) var climateKWh: Double = 0
    /// Battery heater energy. nil until a conditioning counter has been fed in.
    public private(set) var conditioningKWh: Double?
    public private(set) var elapsedHours: Double = 0
    public private(set) var currentSoCPercent: Double

    private var last: (distance: Double, energy: Double, hvac: Double, conditioning: Double, time: Date)?
    private let pointSpacingMi = 0.25

    public init(input: TripInput, estimator: some TripEstimator, auxKW: Double = VehicleParams().auxKW) {
        self.input = input
        self.projection = estimator.estimate(input)
        self.auxKW = auxKW
        self.currentSoCPercent = input.startSoCPercent
        self.points = [Point(miles: 0, socPercent: input.startSoCPercent)]
    }

    /// - Parameters: the EnergyModel's cumulative drive counters and the latest BMS SoC (nil = derive from energy).
    public mutating func update(driveDistanceMi d: Double, driveEnergyKWh e: Double, driveHvacKWh h: Double,
                                driveConditioningKWh c: Double? = nil, socPercent: Double?, at time: Date) {
        if c != nil, conditioningKWh == nil { conditioningKWh = 0 }
        let cc = c ?? 0
        defer { last = (d, e, h, cc, time) }
        guard let l = last else { return }
        // Any counter going backwards = EnergyModel was reset (reconnect). Rebase, don't integrate.
        guard d >= l.distance, h >= l.hvac, cc >= l.conditioning, time >= l.time else { return }
        let dt = time.timeIntervalSince(l.time)
        guard dt <= 30 else { return }   // app suspended / link dropped: skip the gap

        drivenMi += d - l.distance
        packKWh += e - l.energy
        climateKWh += h - l.hvac
        if conditioningKWh != nil { conditioningKWh! += cc - l.conditioning }
        elapsedHours += dt / 3600
        currentSoCPercent = socPercent ?? (startSoCPercent - packKWh / usableKWh * 100)

        if drivenMi - (points.last?.miles ?? 0) >= pointSpacingMi {
            points.append(Point(miles: drivenMi, socPercent: currentSoCPercent))
        }
    }

    // MARK: Projection vs actual

    public var progress: Double { distanceMi > 0 ? min(drivenMi / distanceMi, 1) : 0 }
    public var remainingMi: Double { max(distanceMi - drivenMi, 0) }

    /// Close enough to the planned distance to call it arrived: routes and the speed-integrated distance differ
    /// a little (2026-12-30: a 10.8 mi route was 10.3 mi driven). 5% of the trip, kept within 0.1...0.5 mi.
    public var isDistanceCovered: Bool {
        drivenMi > 0.1 && remainingMi <= min(max(distanceMi * 0.05, 0.1), 0.5) + 1e-9
    }

    /// Snapshotted projection: SoC at `miles` into the trip.
    public func projectedSoC(atMi miles: Double) -> Double {
        guard distanceMi > 0 else { return startSoCPercent }
        return startSoCPercent - projection.totalKWh * min(max(miles, 0), distanceMi) / distanceMi / usableKWh * 100
    }

    public var projectedArrivalSoC: Double { projection.arrivalSoCPercent }

    /// Battery used so far, % points (start SoC − now).
    public var consumedPercent: Double { startSoCPercent - currentSoCPercent }
    /// What the projection says should be used by now.
    public var projectedConsumedPercent: Double { startSoCPercent - projectedSoC(atMi: drivenMi) }
    /// Negative = beating the projection.
    public var deltaVsProjectionPercent: Double { consumedPercent - projectedConsumedPercent }

    /// actual/projected energy so far, blended toward 1 early in the trip so one hill doesn't swing it.
    public var adaptationFactor: Double {
        let projected = projectedConsumedPercent
        guard projected > 0.3 else { return 1 }
        let ratio = consumedPercent / projected
        let w = drivenMi / (drivenMi + 15)
        return min(max(1 + w * (ratio - 1), 0.5), 2)
    }

    /// Live re-projection: the model on the remaining distance from the current SoC, scaled by how
    /// this trip is actually going. Re-runs the estimator so weather/HVAC edits can be passed in.
    public func liveArrivalSoC(estimator: some TripEstimator, overrides: TripInput? = nil) -> Double {
        guard remainingMi > 0.05 else { return currentSoCPercent }
        var i = overrides ?? input
        // Only the ends are known, so the height change is spread evenly over the trip.
        i.netClimbM *= distanceMi > 0 ? remainingMi / distanceMi : 0
        i.distanceMi = remainingMi
        i.startSoCPercent = currentSoCPercent
        let remainingKWh = estimator.estimate(i).totalKWh * adaptationFactor
        return currentSoCPercent - remainingKWh / usableKWh * 100
    }

    /// Projection buckets vs actuals, both pro-rated to distance driven, as % of usable battery.
    public var categories: [CategoryLine] {
        let pct = { (kWh: Double) in kWh / self.usableKWh * 100 }
        var projected: [TripEnergyCategory: Double] = [:]
        for line in projection.breakdown {
            projected[TripEnergyCategory.of(line.kind), default: 0] += line.kWh * progress
        }
        let other = auxKW * elapsedHours
        let driving = packKWh - climateKWh - (conditioningKWh ?? 0) - other
        return TripEnergyCategory.allCases.map { c in
            let actual: Double? = switch c {
            case .driving: pct(driving)
            case .climate: pct(climateKWh)
            case .conditioning: conditioningKWh.map(pct)
            case .other: pct(other)
            }
            return CategoryLine(category: c, actualPercent: actual, projectedPercent: pct(projected[c] ?? 0),
                                isEstimated: c == .other)
        }
    }

    /// Projection line of one kind, pro-rated to distance driven, % of battery (wind, cold pack).
    public func projectedToDatePercent(_ kind: TripEstimate.Line.Kind) -> Double {
        projection.kWh(kind) * progress / usableKWh * 100
    }

    /// Splits the actual trace into ~`segmentMi` stretches, flagged better/worse than projected.
    /// Adjacent bands share their boundary point so shaded areas join without gaps.
    public func bands(segmentMi: Double = 3) -> [Band] {
        guard points.count > 1 else { return [] }
        var out: [Band] = []
        var current: [Point] = [points[0]]
        func close() {
            guard let a = current.first, let b = current.last, b.miles > a.miles else { return }
            let used = a.socPercent - b.socPercent
            let projectedUsed = projectedSoC(atMi: a.miles) - projectedSoC(atMi: b.miles)
            out.append(Band(id: out.count, points: current, betterThanProjection: used <= projectedUsed))
        }
        for p in points.dropFirst() {
            current.append(p)
            if p.miles - current[0].miles >= segmentMi {
                close()
                current = [p]
            }
        }
        if current.count > 1 { close() }
        return out
    }
}

/// A trip set before the car is connected starts from an assumed (or old) charge. This says when the car has
/// reported enough to take the starting snapshot again. 2026-12-30: a trip set before the first readings assumed
/// 80% while the car was at 73.5%, so the live arrival estimate ran up to 4 points low for the whole drive.
public struct TripStartGate: Sendable {
    public private(set) var waiting: Bool
    private var hasSoC = false
    private var hasPackTemp = false

    public init(waiting: Bool) { self.waiting = waiting }

    /// Feed raw samples, not merged ones: merged values can be hours old. True once: re-snapshot now.
    /// Pack temperature is polled slowly, so don't hold out for it once the car is moving.
    public mutating func update(_ s: TelemetrySample) -> Bool {
        guard waiting else { return false }
        if s[.socPercent] != nil { hasSoC = true }
        if s[.packTempMinC] != nil { hasPackTemp = true }
        guard hasSoC, hasPackTemp || (s[.speedKph] ?? 0) > 1 else { return false }
        waiting = false
        return true
    }
}

/// Ends a tracked trip by itself: distance covered and the car has stood still for a while. 2027-01-01: a 1.5 mi
/// trip nobody ended kept running through the next drive an hour later.
public struct TripArrivalGate: Sendable {
    /// Longer than most red lights, shorter than the ~75 s between stopping and the CX dropping Bluetooth.
    public static let stillSeconds: TimeInterval = 60
    public static let stillKph = 1.0
    private var stoppedAt: Date?

    public init() {}

    /// Feed raw samples, not merged ones: a merged speed can be old. True = arrived, end the trip.
    public mutating func update(_ s: TelemetrySample, distanceCovered: Bool) -> Bool {
        guard let kph = s[.speedKph] else { return false }
        guard kph <= Self.stillKph else { stoppedAt = nil; return false }
        let since = stoppedAt ?? s.timestamp
        stoppedAt = since
        return distanceCovered && s.timestamp.timeIntervalSince(since) >= Self.stillSeconds
    }
}

// MARK: - Simulated trip (mock mode, previews, CI screenshots)

extension TripTracker {
    public struct Simulated: Sendable {
        public var tracker: TripTracker
        public var endSoCPercent: Double
    }

    /// Runs the mock drive cycle offline for `drivenMi` so the trip screen has a realistic trace
    /// without waiting an hour. The mock car's physics differ from the estimator's on purpose
    /// (stops, speed swings, sea-level air), so actual and projection diverge like real life.
    public static func simulated(input: TripInput, estimator: some TripEstimator, drivenMi: Double,
                                 startDate: Date = Date()) -> Simulated {
        var tracker = TripTracker(input: input, estimator: estimator)
        var sim = DriveSimulator(socPercent: input.startSoCPercent)
        var energy = EnergyModel(usableKWh: input.usableKWh)
        var t = startDate.addingTimeInterval(-drivenMi / 50 * 3600)
        let dt = 1.0
        var steps = 0
        while energy.driveDistanceMi < drivenMi && steps < 200_000 {
            t += dt
            steps += 1
            energy.ingest(sim.step(dt: dt, at: t))
            tracker.update(driveDistanceMi: energy.driveDistanceMi, driveEnergyKWh: energy.driveEnergyKWh,
                           driveHvacKWh: energy.driveHvacKWh, driveConditioningKWh: energy.driveConditioningKWh,
                           socPercent: energy.latest[.socPercent], at: t)
        }
        return Simulated(tracker: tracker, endSoCPercent: sim.socPercent)
    }
}
