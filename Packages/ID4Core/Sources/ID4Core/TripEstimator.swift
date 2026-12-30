import Foundation

public struct TripInput: Sendable, Equatable {
    public var distanceMi: Double
    public var cruiseMph: Double
    public var outsideTempF: Double
    /// Positive = headwind component along the route.
    public var headwindMph: Double
    public var hvacKW: Double
    public var hvacOn: Bool
    public var startSoCPercent: Double
    public var usableKWh: Double
    /// Optional: the driver's recent rolling Wh/mi, for estimators that calibrate.
    public var observedWhPerMi: Double?
    /// Air density vs. sea-level standard. ~0.85 at Albuquerque's ~5,300 ft; aero scales linearly with it.
    public var airDensityRatio: Double
    /// Road-level wind whose direction relative to travel is unknown (no route yet).
    /// Averaged over all headings it still costs energy: E[(v + w·cosθ)²] = v² + w²/2.
    public var undirectedWindMph: Double
    /// Pack temperature if known (OBD). nil = assume it tracks outside temp (worst case).
    public var batteryTempF: Double?
    /// Destination height minus start height, m. 0 = flat or unknown. Hills in between are not included.
    public var netClimbM: Double

    public init(distanceMi: Double, cruiseMph: Double, outsideTempF: Double, headwindMph: Double,
                hvacKW: Double, hvacOn: Bool, startSoCPercent: Double, usableKWh: Double = EnergyModel.kWhPerFullSoC,
                observedWhPerMi: Double? = nil, airDensityRatio: Double = 1,
                undirectedWindMph: Double = 0, batteryTempF: Double? = nil,
                netClimbM: Double = 0) {
        self.distanceMi = distanceMi
        self.cruiseMph = cruiseMph
        self.outsideTempF = outsideTempF
        self.headwindMph = headwindMph
        self.hvacKW = hvacKW
        self.hvacOn = hvacOn
        self.startSoCPercent = startSoCPercent
        self.usableKWh = usableKWh
        self.observedWhPerMi = observedWhPerMi
        self.airDensityRatio = airDensityRatio
        self.undirectedWindMph = undirectedWindMph
        self.batteryTempF = batteryTempF
        self.netClimbM = netClimbM
    }
}

public struct TripEstimate: Sendable, Equatable {
    public struct Line: Sendable, Equatable, Identifiable {
        /// What the energy goes to, so trip tracking can compare projection vs actual by bucket.
        public enum Kind: String, Sendable, CaseIterable {
            case driving, wind, climb, coldBattery, climate, accessories
        }
        public var id: String { label }
        public var label: String
        public var kWh: Double
        public var kind: Kind
        public init(label: String, kWh: Double, kind: Kind = .driving) {
            self.label = label; self.kWh = kWh; self.kind = kind
        }
    }

    public func kWh(_ kind: Line.Kind) -> Double {
        breakdown.filter { $0.kind == kind }.map(\.kWh).reduce(0, +)
    }

    public var totalKWh: Double
    public var arrivalSoCPercent: Double
    public var whPerMi: Double
    public var durationHours: Double
    public var breakdown: [Line]
    /// +/- percentage points on arrival SoC.
    public var uncertaintyPercent: Double
    /// true while the real model (separate workstream) is not wired in.
    public var isPlaceholder: Bool

    public init(totalKWh: Double, arrivalSoCPercent: Double, whPerMi: Double, durationHours: Double,
                breakdown: [Line], uncertaintyPercent: Double, isPlaceholder: Bool) {
        self.totalKWh = totalKWh
        self.arrivalSoCPercent = arrivalSoCPercent
        self.whPerMi = whPerMi
        self.durationHours = durationHours
        self.breakdown = breakdown
        self.uncertaintyPercent = uncertaintyPercent
        self.isPlaceholder = isPlaceholder
    }
}

/// Seam for the energy/range model being designed separately. Swap the implementation, keep the UI.
public protocol TripEstimator: Sendable {
    func estimate(_ input: TripInput) -> TripEstimate
}

/// PLACEHOLDER. Same physics-lite guess as the mockup: 95 Wh/mi rolling+drivetrain,
/// 165 Wh/mi aero at 65 mph scaling with v^2, +0.4%/°F below 60°F, HVAC kW x hours.
/// Not calibrated. Replace with the real model.
public struct PlaceholderTripEstimator: TripEstimator {
    public init() {}

    public func estimate(_ i: TripInput) -> TripEstimate {
        let v = max(i.cruiseMph, 5)
        let roll = 95.0
        let aero0 = 165 * pow(v / 65, 2) * i.airDensityRatio
        let aeroW = aero0 * pow(max(v + i.headwindMph, 0) / v, 2)
        let coldFactor = 1 + max(0, 60 - i.outsideTempF) * 0.004
        let hours = i.distanceMi / v

        let base = i.distanceMi * (roll + aero0) / 1000
        let wind = i.distanceMi * (aeroW - aero0) / 1000
        let cold = (base + wind) * (coldFactor - 1)
        let hvac = i.hvacOn ? i.hvacKW * hours : 0
        let total = base + wind + cold + hvac

        let startKWh = i.startSoCPercent / 100 * i.usableKWh
        let arrival = (startKWh - total) / i.usableKWh * 100
        return TripEstimate(
            totalKWh: total,
            arrivalSoCPercent: arrival,
            whPerMi: i.distanceMi > 0 ? total * 1000 / i.distanceMi : 0,
            durationHours: hours,
            breakdown: [
                .init(label: "Driving (still air, 60°F+)", kWh: base, kind: .driving),
                .init(label: "Wind", kWh: wind, kind: .wind),
                .init(label: "Cold penalty", kWh: cold, kind: .coldBattery),
                .init(label: "Cabin HVAC", kWh: hvac, kind: .climate),
            ],
            uncertaintyPercent: 6,
            isPlaceholder: true
        )
    }
}
