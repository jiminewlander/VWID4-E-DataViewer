import Foundation

/// Air density, wind geometry and cabin climate load. SI in, SI out.
public enum AirPhysics {
    public static let g = 9.80665
    /// ISA sea level, 15 °C, 1013.25 hPa.
    public static let rhoSeaLevel = 1.225
    public static let standardSeaLevelHPa = 1013.25
    static let rDry = 287.05       // J/(kg·K)
    static let rVapor = 461.495    // J/(kg·K)

    /// Forecast wind is at 10 m; the car sits in the lowest ~1.5 m. Log-profile estimate (guess).
    public static let windHeightFactor = 0.7

    /// ISA barometric formula, troposphere. Used when no live pressure (NWS, offline).
    public static func standardPressureHPa(elevationM h: Double) -> Double {
        standardSeaLevelHPa * pow(1 - 2.25577e-5 * h, 5.25588)
    }

    /// Saturation vapour pressure over water, hPa (Magnus/Tetens).
    static func saturationVaporHPa(tempC t: Double) -> Double {
        6.1078 * pow(10, 7.5 * t / (t + 237.3))
    }

    /// Moist-air density, kg/m³. Humidity lowers it slightly (<1% except hot+humid).
    public static func density(tempC: Double, pressureHPa: Double, relativeHumidity: Double? = nil) -> Double {
        let tK = tempC + 273.15
        let pv = (relativeHumidity.map { min(max($0, 0), 100) / 100 } ?? 0) * saturationVaporHPa(tempC: tempC)
        let pd = pressureHPa - pv
        return (pd * 100) / (rDry * tK) + (pv * 100) / (rVapor * tK)
    }

    public static func densityRatio(tempC: Double, pressureHPa: Double, relativeHumidity: Double? = nil) -> Double {
        density(tempC: tempC, pressureHPa: pressureHPa, relativeHumidity: relativeHumidity) / rhoSeaLevel
    }

    /// Along-track wind component, positive = headwind. Wind direction is where it blows FROM
    /// (meteorological), heading is where the car drives TO. Both degrees true, 0 = N.
    public static func headwind(speed: Double, windFromDeg: Double, headingDeg: Double) -> Double {
        speed * cos((windFromDeg - headingDeg) * .pi / 180)
    }

    /// Unsigned cross-track component.
    public static func crosswind(speed: Double, windFromDeg: Double, headingDeg: Double) -> Double {
        abs(speed * sin((windFromDeg - headingDeg) * .pi / 180))
    }
}

/// Cabin HVAC steady-state draw. US ID.4 has no heat pump: PTC resistive heat, COP ~0.95.
/// Time-based (kW), so slow trips correctly cost more per mile.
public struct CabinClimate: Sendable, Equatable {
    /// Cabin heat loss incl. fresh air. Was 125 (guess). 2026-12-15 car data: ~1.5 kW cabin PTC held a
    /// still-warming cabin at 18.6C with -3.5C outside, so true UA is <= ~65 W/K. 80 keeps some margin.
    /// Only the fallback now: when the car is streaming, the trip model uses live 0364 instead.
    public var uaWPerK = 80.0
    public var copHeat = 0.95
    public var copCool = 2.5          // (guess)
    public var maxSolarKW = 0.5       // clear-sky daytime gain (guess)

    public init() {}

    /// - Parameters:
    ///   - solarFraction: 0...1, e.g. daytime × (1 − cloud cover). Only adds A/C load.
    public func steadyStateKW(outsideC: Double, setpointC: Double = 21, solarFraction: Double = 0) -> Double {
        let dT = setpointC - outsideC
        if dT > 0 {
            return uaWPerK * dT / copHeat / 1000
        }
        let solar = maxSolarKW * 1000 * min(max(solarFraction, 0), 1)
        let load = uaWPerK * -dT + solar
        return load / copCool / 1000
    }
}
