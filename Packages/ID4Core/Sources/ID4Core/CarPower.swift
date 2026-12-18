import Foundation

/// Decides when the car has gone to sleep (stop polling) and when it is back (resume), so the CX can
/// stay plugged in without keeping MEB modules awake. Every UDS request is a CAN frame and can wake the
/// gateway, so while the car is off the traffic is ATRV, which the adapter answers itself, plus one
/// rate-limited BMS read (`busProbeInterval`) to catch L1 charging.
public enum CarPower {
    /// 12 V at or above this means the DC-DC is charging, i.e. the HV system is up (driving, charging,
    /// preconditioning). Car logs: 14.0-15.45 V with the DC-DC on; a resting AGM sits ~12.4-12.9 V.
    public static let dcdcOnVolts = 13.2
    /// While asleep, wake only on a rise of this much above the lowest reading since sleeping. Right after
    /// shutdown the 12 V decays slowly from ~14.5 V; this keeps that tail from counting as a wake.
    public static let wakeRiseVolts = 0.4
    /// Consecutive unanswered reads (timeout / NO DATA / CAN ERROR) before the bus counts as asleep.
    public static let silentReadsToSleep = 6
    /// ATRV cadence: cross-check for 465D while awake, wake probe while asleep.
    public static let voltageInterval: TimeInterval = 30
    /// While the 12 V says "off", at most one UDS read (BMS 7448) this often. ATRV alone can't see an L1
    /// charge: the DC-DC idles and the 12 V sits at ~12.9 V like a parked car (2026-12-17). One frame per
    /// 10 min is the cost of logging charge sessions; watch the resting 12 V if it ever looks worse.
    public static let busProbeInterval: TimeInterval = 600

    /// Parses an ATRV reply ("ATRV\r14.2V" with echo, or "12.6V"). nil for "?" or junk.
    public static func parseATRV(_ raw: String) -> Double? {
        let lines = raw.split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
        for l in lines.reversed() where l.hasSuffix("V") && !l.hasPrefix("AT") {
            if let v = Double(l.dropLast()), v > 3, v < 30 { return v }
        }
        return nil
    }
}

/// Counts unanswered reads. An NRC or a short reply still means the ECU is awake.
public struct BusSleepWatch: Sendable {
    public enum Outcome: Sendable { case answered, silent }

    public private(set) var silentStreak = 0
    private var silentECUs: Set<String> = []

    public init() {}

    public static func outcome(for error: Error) -> Outcome {
        guard let e = error as? ELMError else { return .silent }
        switch e {
        case .noData, .timeout, .adapterError, .notConnected: return .silent
        case .negativeResponse, .decodeFailed, .notAvailable, .unexpectedResponse: return .answered
        }
    }

    /// Returns true once the bus looks asleep: `silentReadsToSleep` misses in a row across at least two
    /// ECUs (one module napping, e.g. Climatronic, isn't the car being off).
    @discardableResult
    public mutating func record(_ o: Outcome, ecu: String) -> Bool {
        switch o {
        case .answered:
            silentStreak = 0
            silentECUs = []
            return false
        case .silent:
            silentStreak += 1
            silentECUs.insert(ecu)
            return isAsleep
        }
    }

    public var isAsleep: Bool { silentStreak >= CarPower.silentReadsToSleep && silentECUs.count >= 2 }

    public mutating func reset() { silentStreak = 0; silentECUs = [] }
}

/// While asleep: wake when the 12 V says the DC-DC came on.
public struct WakeWatch: Sendable {
    public private(set) var lowest: Double?

    public init(startingAt v: Double? = nil) { lowest = v }

    public mutating func shouldWake(_ v: Double) -> Bool {
        lowest = min(lowest ?? v, v)
        return v >= max(CarPower.dcdcOnVolts, (lowest ?? v) + CarPower.wakeRiseVolts)
    }
}

/// 12 V over-voltage alert: above `threshold` continuously for `sustain`, cleared below `clearBelow`.
/// Feed it ATRV (the CX's reading at the OBD pin). 465D reads ~0.9 V above ATRV (15.33 vs 14.4-14.5 V on
/// the same 2026-12-15 drive), so it is a DC-DC setpoint/offset, not the battery, and would false-alarm.
public struct OverVoltageWatch: Sendable {
    public static let threshold = 15.5
    public static let clearBelow = 15.3
    public static let sustain: TimeInterval = 120

    public private(set) var aboveSince: Date?
    public private(set) var alerting = false
    public private(set) var peak: Double?

    public init() {}

    @discardableResult
    public mutating func update(_ v: Double, at t: Date) -> Bool {
        if v > Self.threshold {
            if aboveSince == nil { aboveSince = t }
            peak = max(peak ?? v, v)
            if let s = aboveSince, t.timeIntervalSince(s) >= Self.sustain { alerting = true }
        } else {
            aboveSince = nil
            if v < Self.clearBelow { alerting = false; peak = nil }
        }
        return alerting
    }
}

/// One phone GPS fix, for the session log and drive CSV (climbs measured instead of looked up).
public struct GPSFix: Sendable, Equatable {
    public var timestamp: Date
    public var latitude: Double
    public var longitude: Double
    /// Metres above mean sea level; nil without a valid vertical fix.
    public var altitudeM: Double?
    public var horizontalAccuracyM: Double
    public var verticalAccuracyM: Double?
    public var speedKph: Double?
    public var courseDeg: Double?

    public init(timestamp: Date, latitude: Double, longitude: Double, altitudeM: Double?,
                horizontalAccuracyM: Double, verticalAccuracyM: Double?, speedKph: Double?, courseDeg: Double?) {
        self.timestamp = timestamp
        self.latitude = latitude
        self.longitude = longitude
        self.altitudeM = altitudeM
        self.horizontalAccuracyM = horizontalAccuracyM
        self.verticalAccuracyM = verticalAccuracyM
        self.speedKph = speedKph
        self.courseDeg = courseDeg
    }

    /// `lat=35.084120 lon=-106.650400 alt=1619.4 vacc=3.2 hacc=4.8 spd=52.3 crs=270`. Missing values are "-".
    public var logLine: String {
        func f(_ v: Double?, _ d: Int) -> String { v.map { String(format: "%.\(d)f", $0) } ?? "-" }
        return "lat=\(f(latitude, 6)) lon=\(f(longitude, 6)) alt=\(f(altitudeM, 1)) vacc=\(f(verticalAccuracyM, 1)) "
            + "hacc=\(f(horizontalAccuracyM, 1)) spd=\(f(speedKph, 1)) crs=\(f(courseDeg, 0))"
    }

    public var sample: TelemetrySample {
        var s = TelemetrySample(timestamp: timestamp)
        s[.latitude] = latitude
        s[.longitude] = longitude
        s[.gpsAltitudeM] = altitudeM
        s[.gpsSpeedKph] = speedKph
        return s
    }
}
