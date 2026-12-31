import Foundation

/// Start values from the Energy & Range Model v0.1 doc (2023 ID.4 Pro RWD, 19" wheels).
/// Values marked guess get replaced by on-device calibration (RLS, not yet built).
public struct VehicleParams: Sendable, Equatable, Codable {
    public var massKg = 2150.0          // curb 2,068 + driver/cargo (guess, user-set)
    /// Effective CdA at etaDrive 0.88. Fit 2026-12-15 on ~5 min of I-40 at 112 kph with GPS grade (+1.3%):
    /// 0.51, stable across windows; 0.57-0.64 if the true drivetrain efficiency is higher or Crr lower; wind unknown.
    /// 0.55 + crr 0.0095 reproduce both measured 52 m work->home climbs (52 / 59 m implied). Was 0.71 (Cd 0.28 x 2.55 guess).
    public var cdA = 0.55
    /// Fit from the Dec 14 city climb (cold tires); was 0.009.
    public var crr = 0.0095
    public var etaDrive = 0.88          // battery → wheel (guess)
    public var auxKW = 0.30             // 12 V, screens, pumps (guess)
    /// Drivetrain loss while moving, on top of auxKW (motor/inverter no-load losses the 1/etaDrive slope misses).
    /// Refit 2026-12-21 by replaying 20 GPS-logged drives (Dec 15-21, pack 2-16 C) with regen at 0.90, scored against
    /// both the car's 2AB8 energy counter and pack V x I, which disagree by ~4%. Total bias: 0.7 kW gave +5.6% / +1.9%,
    /// 0.5 kW gives +2.5% / -1.2%, 0.4 kW +0.9% / -2.7%. 0.7 was the Dec 16 fit to 5 drives.
    /// Not separable from etaDrive on this data (0.92 fits 2AB8 about as well).
    public var drivetrainLossKW = 0.50
    /// The same loss with a warmer pack, blended in between the two pack temperatures below. At 0.5 the replay read
    /// 4-5% high whenever the pack was at 9 C or more, on 8 drives up to Dec 21 and again on 3 later ones.
    /// Refit 2026-12-30 on 32 drives against 2AB8: last 10 drives +3.7% -> +1.5%, all 32 +2.3% -> +0.9%.
    /// The warmest pack so far was 16 C, and pack V x I showed a smaller excess (+1.2% on the later 3).
    public var drivetrainLossWarmKW = 0.30
    public var lossColdPackC = 8.0
    public var lossWarmPackC = 10.0
    /// Stop-and-go: battery energy lost to braking and speed swings on top of steady cruise, Wh/mi, against average
    /// moving speed. Measured 2026-12-29 from the speed traces of 27 drives in 2-mile windows with hills removed:
    /// flat at ~48 below 45 mph, ~8 above 58 mph. Fitted to the commute alone it was 43 and to the other drives 53.
    /// Without it, the model read 24% low over those drives.
    public var stopGoTownWhPerMi = 48.0
    public var stopGoFreewayWhPerMi = 8.0
    public var stopGoTownMaxMph = 45.0
    public var stopGoFreewayMinMph = 60.0
    /// Battery energy per unit of height energy (m g h) between start and destination: going up, and got back going
    /// down. Set from physics, not fitted: 1/etaDrive (1.14) is the ceiling for a climb, part of which only means less
    /// braking, and 0.90 is the replay's regen efficiency. Checked 2026-12-30 on 29 drives with GPS heights: median
    /// miss 16% -> 6%, drives within 15%: 11 -> 24. Total bias stays within 1%.
    public var climbFactor = 1.0
    public var descentFactor = 0.9
    /// Cold-pack drive penalty: alpha x (ref - packC), capped. Car drives vs the refit model:
    /// pack 6C +4%, pack 2.5C (warm car, uphill) 0%, pack 1.5C (cold-soaked, downhill, regen capped) +15%.
    /// So the big hit is cold-soak + regen cap, not pack temp alone; keep a mild slope until a route model
    /// can carry regen limits. 0.006 -> ~4% at 1.5C, ~10% at -10C. (PR 12 had 0.018, too strong.)
    public var batteryAlphaPerC = 0.006
    public var batteryRefC = 8.0
    public var batteryPenaltyMax = 0.35

    public init() {}

    func drivetrainLossKW(packC: Double) -> Double {
        let x = (packC - lossColdPackC) / max(lossWarmPackC - lossColdPackC, 0.1)
        return drivetrainLossKW + (drivetrainLossWarmKW - drivetrainLossKW) * min(max(x, 0), 1)
    }

    func stopGoWhPerMi(mph: Double) -> Double {
        let x = (mph - stopGoTownMaxMph) / max(stopGoFreewayMinMph - stopGoTownMaxMph, 1)
        return stopGoTownWhPerMi + (stopGoFreewayWhPerMi - stopGoTownWhPerMi) * min(max(x, 0), 1)
    }
}

/// Steady-cruise physics model plus a measured stop-and-go loss: aero (live air density, wind), rolling, cold-battery penalty,
/// HVAC and aux as time-based loads. SI internally; TripInput/TripEstimate stay in US units.
/// Height counts only as destination minus start; hills in between need a route's elevation profile.
public struct PhysicsTripEstimator: TripEstimator {
    public var params: VehicleParams

    public init(params: VehicleParams = .init()) { self.params = params }

    public func estimate(_ i: TripInput) -> TripEstimate {
        let p = params
        let mph = max(i.cruiseMph, 5)
        let v = mph * Units.mpsPerMph
        let distM = max(i.distanceMi, 0) * Units.metersPerMile
        let hours = i.distanceMi / mph
        let rho = AirPhysics.rhoSeaLevel * i.airDensityRatio
        let head = i.headwindMph * Units.mpsPerMph
        let omni = i.undirectedWindMph * Units.mpsPerMph
        let jPerKWh = 3.6e6

        let fRoll = p.crr * p.massKg * AirPhysics.g
        let fAeroStill = 0.5 * rho * p.cdA * v * v
        let vRel = v + head
        let fAeroWind = 0.5 * rho * p.cdA * (vRel * abs(vRel) + omni * omni / 2)
        // A tailwind faster than the car can push wheel force negative; steady cruise can't bank that.
        let fStill = fRoll + fAeroStill
        let fWind = max(fRoll + fAeroWind, 0)

        // The moving loss is propulsion, so it sits in the driving line and the cold-pack factor applies to it.
        let battC = Units.fToC(i.batteryTempF ?? i.outsideTempF)
        let moving = p.drivetrainLossKW(packC: battC) * hours
        let driveStill = fStill * distM / p.etaDrive / jPerKWh + moving
        let driveWind = fWind * distM / p.etaDrive / jPerKWh + moving
        let wind = driveWind - driveStill

        let stopGo = p.stopGoWhPerMi(mph: mph) * max(i.distanceMi, 0) / 1000

        let cold = (driveWind + stopGo) * min(p.batteryAlphaPerC * max(0, p.batteryRefC - battC), p.batteryPenaltyMax)
        // hvacKW is cabin-only (live: 0364 minus battery heater and base; fallback: CabinClimate UA model),
        // so it doesn't double-count auxKW.
        let hvac = i.hvacOn ? max(i.hvacKW, 0) * hours : 0
        let aux = p.auxKW * hours
        let heightKWh = p.massKg * AirPhysics.g * i.netClimbM / jPerKWh
        let climb = heightKWh * (heightKWh > 0 ? p.climbFactor : p.descentFactor)
        let total = driveStill + stopGo + wind + climb + cold + hvac + aux

        let startKWh = i.startSoCPercent / 100 * i.usableKWh
        let arrival = (startKWh - total) / i.usableKWh * 100
        // No route profile: ±15% of trip energy, floor 2 pts. Tightens once RLS lands.
        let unc = max(2, total / i.usableKWh * 100 * 0.15)

        let climbLine: [TripEstimate.Line] = i.netClimbM == 0 ? []
            : [.init(label: i.netClimbM > 0 ? "Climb" : "Descent", kWh: climb, kind: .climb)]

        return TripEstimate(
            totalKWh: total,
            arrivalSoCPercent: arrival,
            whPerMi: i.distanceMi > 0 ? total * 1000 / i.distanceMi : 0,
            durationHours: hours,
            breakdown: [
                .init(label: "Driving (still air)", kWh: driveStill, kind: .driving),
                .init(label: "Stop-and-go", kWh: stopGo, kind: .driving),
                .init(label: "Wind", kWh: wind, kind: .wind),
            ] + climbLine + [
                .init(label: "Cold battery", kWh: cold, kind: .coldBattery),
                .init(label: "Cabin HVAC", kWh: hvac, kind: .climate),
                .init(label: "Accessories", kWh: aux, kind: .accessories),
            ],
            uncertaintyPercent: unc,
            isPlaceholder: false
        )
    }
}
