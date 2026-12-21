import Foundation

/// What a parked session turned out to be. Decided from 7448 (car mode) when the car reports it, else from power.
public enum ChargeKind: String, Codable, Sendable {
    case ac            // Level 1 / Level 2 (on-board charger)
    case dc            // DC fast
    case conditioning  // parked with the heater/AC running and no charge going in (preheat on the pack)

    public var label: String {
        switch self {
        case .ac: "AC charge"
        case .dc: "DC fast charge"
        case .conditioning: "Preconditioning"
        }
    }
}

/// 7448 car operation mode (evDash CarVWID3): 0 standby, 1 driving, 4 AC charging, 6 DC charging. Car: reads 4 on 120 V L1 (AC, 2026-12-15), 1 while driving and stopped at lights in D (2026-12-21); 0/6 not yet seen.
public enum CarMode {
    public static let standby = 0.0, driving = 1.0, acCharging = 4.0, dcCharging = 6.0
}

/// One point on a charge curve, kept about once a minute.
public struct ChargePoint: Codable, Sendable, Equatable, Identifiable {
    public var t: Date
    public var socPercent: Double?
    /// Net pack power, kW. Positive = INTO the pack (charging). Negative = drawn from the pack (preheat on L1).
    public var packKW: Double
    /// Net energy into the pack since the session started, kWh (integrated).
    public var addedKWh: Double
    public var packTempC: Double?
    /// All HV aux (0364): cabin PTC + compressor + battery heater + base, kW.
    public var hvacKW: Double?

    public var id: Date { t }

    public init(t: Date, socPercent: Double?, packKW: Double, addedKWh: Double, packTempC: Double?, hvacKW: Double?) {
        self.t = t
        self.socPercent = socPercent
        self.packKW = packKW
        self.addedKWh = addedKWh
        self.packTempC = packTempC
        self.hvacKW = hvacKW
    }
}

/// A charge (or plugged/parked preconditioning) session. Pack-side numbers only: what reached the battery.
/// The wall side comes from the user (EVSE app or a plug-in meter) for efficiency.
public struct ChargeSession: Codable, Sendable, Identifiable, Equatable {
    public var id: UUID
    public var start: Date
    public var end: Date
    public var kind: ChargeKind
    public var startSoC: Double?
    public var endSoC: Double?
    /// 2AB8 energy content at start / latest, kWh.
    public var startEnergyKWh: Double?
    public var endEnergyKWh: Double?
    /// 1E32 BMS lifetime charged counter at start / latest. Car 2026-12-15 (L1): delta over 61 s = 0.913 kW vs 1E3B x 1E3D = 0.92 kW, so bytes 8-11 / 8583.07 is DC kWh into the pack. Still only shown when plausible.
    public var startCumChargedKWh: Double?
    public var endCumChargedKWh: Double?
    /// Integrated pack energy going in (charging) and coming out (preheat etc.) while parked, kWh. Both >= 0.
    public var integratedInKWh: Double = 0
    public var integratedOutKWh: Double = 0
    /// Integrated 0364 (all HV aux) over the session, kWh.
    public var hvacKWh: Double = 0
    /// Time with energy actually going in, for a fair average charge power.
    public var chargingSeconds: TimeInterval = 0
    public var peakChargeKW: Double = 0
    public var minPackTempC: Double?
    public var maxPackTempC: Double?
    public var minOutsideTempC: Double?
    public var maxOutsideTempC: Double?
    /// Energy at the wall for this session, entered by the user (EVSE app, Kill-A-Watt, utility meter).
    public var wallKWh: Double?
    public var points: [ChargePoint] = []

    public init(id: UUID = UUID(), start: Date, kind: ChargeKind) {
        self.id = id
        self.start = start
        self.end = start
        self.kind = kind
    }

    public var duration: TimeInterval { end.timeIntervalSince(start) }
    public var netIntegratedKWh: Double { integratedInKWh - integratedOutKWh }

    /// 2AB8 delta, the car's own energy bookkeeping. nil without two readings.
    public var energyDeltaKWh: Double? {
        guard let a = startEnergyKWh, let b = endEnergyKWh else { return nil }
        return b - a
    }

    /// 1E32 delta, shown only when it's in the same ballpark as what we integrated (the decode is unverified).
    public var bmsChargedKWh: Double? {
        guard let a = startCumChargedKWh, let b = endCumChargedKWh else { return nil }
        let d = b - a
        guard d >= 0, d <= max(1, integratedInKWh * 2 + 0.5) else { return nil }
        return d
    }

    /// SoC delta x kWh per dash %. Coarse (0.44% steps = 0.3 kWh), last resort.
    public var socDeltaKWh: Double? {
        guard let a = startSoC, let b = endSoC else { return nil }
        return (b - a) / 100 * EnergyModel.kWhPerFullSoC
    }

    /// Best estimate of net energy added to the pack: 2AB8 delta once it has moved (it ticks in ~0.1 kWh steps
    /// every 30 s), else our integration.
    public var packAddedKWh: Double {
        if let d = energyDeltaKWh, abs(d) >= 0.3 || duration > 1800 { return d }
        return netIntegratedKWh
    }

    /// Pack kWh / wall kWh. On 120 V L1 expect roughly 0.80-0.88 (charger losses plus the car's own
    /// ~0.2-0.3 kW of awake load over many hours).
    public var efficiency: Double? {
        guard let w = wallKWh, w > 0.05 else { return nil }
        return packAddedKWh / w
    }

    /// Mean power while energy was going in, kW.
    public var avgChargeKW: Double? {
        chargingSeconds > 60 ? integratedInKWh / (chargingSeconds / 3600) : nil
    }

    public var latestPoint: ChargePoint? { points.last }

    /// Hours to reach `targetSoC` at `kw` into the pack. nil when already there or not charging.
    public static func hoursTo(targetSoC: Double, from soc: Double?, kw: Double?) -> Double? {
        guard let soc, let kw, kw > 0.2, soc < targetSoC else { return nil }
        return (targetSoC - soc) / 100 * EnergyModel.kWhPerFullSoC / kw
    }
}

/// Detects charge / parked-conditioning sessions from merged telemetry and accumulates them.
///
/// Start (car parked: speed <= `parkedKph` and 7448 not reading driving):
///  - 7448 says AC/DC charging: immediately, or
///  - pack current <= `chargeCurrentA` (into the pack) for `confirmSeconds`, or
///  - HV aux (0364) >= `conditioningKW` for `confirmSeconds` (preheat/cool, plugged or not).
/// End: the car moves, or none of those hold for `quietSeconds`, or data stops for `maxSilence` (car asleep).
///
/// 120 V L1 is the design case: ~1.4 kW at the wall, ~1.1-1.3 kW into the pack, 3-4 A at ~380 V, for
/// 8-15 hours. Polling is sparse during a session, so integration tolerates gaps up to `maxGap`.
public struct ChargeTracker: Sendable {
    public static let parkedKph = 1.0
    public static let movingKph = 3.0
    /// Into-pack current (app convention: negative = charging). L1 nets ~-3 A, so -1 A is a clear signal
    /// above BMS noise while parked (a parked car idles at +0.5..+1 A).
    public static let chargeCurrentA = -1.0
    public static let conditioningKW = 1.0
    public static let confirmSeconds: TimeInterval = 60
    public static let quietSeconds: TimeInterval = 300
    /// Integrate across sample gaps up to this (sparse charge polling is ~15 s per DID).
    public static let maxGap: TimeInterval = 180
    /// No data this long = car asleep / app suspended: close the session at the last sample.
    public static let maxSilence: TimeInterval = 20 * 60
    public static let pointInterval: TimeInterval = 60
    public static let maxPoints = 1500
    /// Sessions shorter than this, or with less energy than this either way, aren't kept.
    public static let minDuration: TimeInterval = 180
    public static let minEnergyKWh = 0.05

    public private(set) var active: ChargeSession?
    private var candidateSince: Date?
    private var quietSince: Date?
    private var last: TelemetrySample?

    public init() {}

    /// Continue a session saved before an app restart (only if it isn't stale).
    public mutating func resume(_ s: ChargeSession, now: Date) {
        guard now.timeIntervalSince(s.end) < Self.maxSilence else { return }
        active = s
    }

    /// User-entered wall energy for the session in progress.
    public mutating func setWallKWh(_ kwh: Double?) { active?.wallKWh = kwh }

    /// Feed the MERGED sample (latest value of every field). Returns a session that just finished, if any.
    public mutating func ingest(_ s: TelemetrySample) -> ChargeSession? {
        var finished: ChargeSession?
        let t = s.timestamp
        if let l = last, t.timeIntervalSince(l.timestamp) > Self.maxSilence, active != nil {
            finished = finish(at: l.timestamp)
        }
        defer { last = s }

        let speed = s[.speedKph] ?? 0
        let mode = s[.carMode]
        let pluggedByMode = mode == CarMode.acCharging || mode == CarMode.dcCharging
        // 7448 = 1 is the car in drive (confirmed 2026-12-21): a red light with the heater on is not a session.
        let parked = speed <= Self.parkedKph && mode != CarMode.driving
        let chargingNow = pluggedByMode || (parked && (s[.packCurrent] ?? 0) <= Self.chargeCurrentA)
        let conditioningNow = parked && (s[.hvacPowerKW] ?? 0) >= Self.conditioningKW
        let engaged = chargingNow || conditioningNow

        guard var a = active else {
            guard engaged else { candidateSince = nil; return finished }
            let since = candidateSince ?? t
            candidateSince = since
            if pluggedByMode || t.timeIntervalSince(since) >= Self.confirmSeconds {
                var new = ChargeSession(start: since, kind: chargingNow ? (mode == CarMode.dcCharging ? .dc : .ac) : .conditioning)
                new.end = t
                Self.record(s, into: &new, first: true)
                active = new
                candidateSince = nil
                quietSince = nil
            }
            return finished
        }

        if speed > Self.movingKph {
            return finish(at: last?.timestamp ?? t) ?? finished
        }

        // Integrate from the previous sample using its power (left Riemann; steady loads, so fine).
        if let l = last {
            let dt = t.timeIntervalSince(l.timestamp)
            if dt > 0, dt <= Self.maxGap {
                let h = dt / 3600
                if let p = l.packPowerKW {
                    let into = -p
                    if into > 0 {
                        a.integratedInKWh += into * h
                        a.chargingSeconds += dt
                    } else {
                        a.integratedOutKWh += -into * h
                    }
                }
                if let aux = l[.hvacPowerKW] { a.hvacKWh += max(0, aux) * h }
            }
        }
        if let p = s.packPowerKW { a.peakChargeKW = max(a.peakChargeKW, -p) }
        // Upgrade the kind as evidence comes in.
        if mode == CarMode.dcCharging || a.peakChargeKW > 12 { a.kind = .dc }
        else if a.kind == .conditioning, chargingNow, a.integratedInKWh > 0.02 || pluggedByMode { a.kind = .ac }
        a.end = t
        Self.record(s, into: &a, first: false)
        active = a

        if engaged {
            quietSince = nil
        } else {
            let q = quietSince ?? t
            quietSince = q
            if t.timeIntervalSince(q) >= Self.quietSeconds { return finish(at: q) ?? finished }
        }
        return finished
    }

    /// Close the active session (car asleep, app stopping). Returns it if it's worth keeping.
    public mutating func finish(at t: Date? = nil) -> ChargeSession? {
        defer { active = nil; quietSince = nil; candidateSince = nil }
        guard var a = active else { return nil }
        if let t, t > a.start, t < a.end { a.end = t }
        guard a.duration >= Self.minDuration,
              a.integratedInKWh >= Self.minEnergyKWh || a.integratedOutKWh >= Self.minEnergyKWh * 2 else { return nil }
        return a
    }

    private static func record(_ s: TelemetrySample, into a: inout ChargeSession, first: Bool) {
        if let soc = s[.socPercent] { if a.startSoC == nil { a.startSoC = soc }; a.endSoC = soc }
        if let e = s[.energyContentKWh] { if a.startEnergyKWh == nil { a.startEnergyKWh = e }; a.endEnergyKWh = e }
        if let c = s[.cumulativeChargedKWh] { if a.startCumChargedKWh == nil { a.startCumChargedKWh = c }; a.endCumChargedKWh = c }
        if let lo = s[.packTempMinC] { a.minPackTempC = min(a.minPackTempC ?? lo, lo) }
        if let hi = s[.packTempMaxC] { a.maxPackTempC = max(a.maxPackTempC ?? hi, hi) }
        if let o = s[.outsideTempC] {
            a.minOutsideTempC = min(a.minOutsideTempC ?? o, o)
            a.maxOutsideTempC = max(a.maxOutsideTempC ?? o, o)
        }
        guard let p = s.packPowerKW else { return }
        let due = first || a.points.last.map { s.timestamp.timeIntervalSince($0.t) >= pointInterval } ?? true
        guard due else { return }
        a.points.append(ChargePoint(t: s.timestamp, socPercent: s[.socPercent], packKW: -p, addedKWh: a.netIntegratedKWh,
                                    packTempC: s[.packTempMaxC] ?? s[.packTempMinC], hvacKW: s[.hvacPowerKW]))
        if a.points.count > maxPoints {
            // Thin the older half 2:1 so a 24 h+ session keeps its shape and the recent minutes stay detailed.
            let half = a.points.count / 2
            let old = a.points[..<half].enumerated().filter { $0.offset % 2 == 0 }.map(\.element)
            a.points = old + a.points[half...]
        }
    }
}

/// Finished charge sessions plus the one in progress, persisted next to the drive book. The app writes the
/// session in progress to its own small file (every minute) and this book only when a session ends or is edited.
public struct ChargeBook: Codable, Sendable, Equatable {
    public static let currentVersion = 1
    public static let maxSessions = 300
    /// Older sessions keep their summary but drop the curve (~40 KB each for a 10 h L1 night).
    public static let curvesKept = 50

    public var version = ChargeBook.currentVersion
    /// Newest first.
    public var sessions: [ChargeSession] = []
    public var active: ChargeSession?

    public init() {}

    public mutating func add(_ s: ChargeSession) {
        sessions.removeAll { $0.id == s.id }
        sessions.insert(s, at: 0)
        if sessions.count > Self.maxSessions { sessions.removeLast(sessions.count - Self.maxSessions) }
        for i in sessions.indices.dropFirst(Self.curvesKept) where !sessions[i].points.isEmpty { sessions[i].points = [] }
    }

    public mutating func setWallKWh(_ kwh: Double?, for id: UUID) {
        if active?.id == id { active?.wallKWh = kwh }
        if let i = sessions.firstIndex(where: { $0.id == id }) { sessions[i].wallKWh = kwh }
    }

    public mutating func delete(_ id: UUID) {
        sessions.removeAll { $0.id == id }
    }

    public static func load(from url: URL) -> ChargeBook? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        guard let book = try? d.decode(ChargeBook.self, from: data), book.version <= currentVersion else { return nil }
        return book
    }

    public func save(to url: URL) throws {
        try Self.write(self, to: url)
    }

    static func write<T: Encodable>(_ value: T, to url: URL) throws {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try e.encode(value).write(to: url, options: .atomic)
    }

    /// The session in progress on its own (small, rewritten every minute while charging). nil removes the file.
    public static func saveActive(_ s: ChargeSession?, to url: URL) throws {
        guard let s else {
            if FileManager.default.fileExists(atPath: url.path) { try FileManager.default.removeItem(at: url) }
            return
        }
        try write(s, to: url)
    }

    public static func loadActive(from url: URL) -> ChargeSession? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(ChargeSession.self, from: data)
    }
}

/// One row per charge session for the shareable export.
public enum ChargeHistoryCSV {
    public static let header = [
        "start_iso8601", "end_iso8601", "kind", "duration_h", "start_soc_pct", "end_soc_pct",
        "pack_added_kwh", "energy_2ab8_delta_kwh", "integrated_in_kwh", "integrated_out_kwh", "bms_1e32_delta_kwh",
        "avg_charge_kw", "peak_charge_kw", "hvac_kwh", "wall_kwh", "efficiency_pct",
        "min_pack_temp_f", "max_pack_temp_f", "min_outside_temp_f", "in_progress",
    ].joined(separator: ",")

    private static let iso = Date.ISO8601FormatStyle()

    public static func row(_ s: ChargeSession, inProgress: Bool = false) -> String {
        func f(_ v: Double?, _ digits: Int) -> String { v.map { String(format: "%.\(digits)f", $0) } ?? "" }
        return [
            s.start.formatted(iso), s.end.formatted(iso), s.kind.rawValue, f(s.duration / 3600, 2),
            f(s.startSoC, 1), f(s.endSoC, 1), f(s.packAddedKWh, 3), f(s.energyDeltaKWh, 2),
            f(s.integratedInKWh, 3), f(s.integratedOutKWh, 3), f(s.bmsChargedKWh, 3),
            f(s.avgChargeKW, 2), f(s.peakChargeKW, 2), f(s.hvacKWh, 3), f(s.wallKWh, 2),
            f(s.efficiency.map { $0 * 100 }, 1),
            f(s.minPackTempC.map(Units.cToF), 1), f(s.maxPackTempC.map(Units.cToF), 1),
            f(s.minOutsideTempC.map(Units.cToF), 1), inProgress ? "1" : "0",
        ].joined(separator: ",")
    }

    /// Oldest first, plus the session in progress.
    public static func document(_ book: ChargeBook) -> String {
        var rows = book.sessions.reversed().map { row($0) }
        if let a = book.active { rows.append(row(a, inProgress: true)) }
        return ([header] + rows).joined(separator: "\n") + "\n"
    }
}

public extension ChargeSession {
    /// Synthetic 120 V overnight session for mock mode / CI screenshots: ~1.2 kW into the pack for 9 h,
    /// then a 15 min plugged-in preheat that draws ~5 kW net from the pack (PTC 6 kW > 1.4 kW wall).
    static func demoL1(endingAt end: Date) -> ChargeSession {
        let hours = 9.0
        let start = end.addingTimeInterval(-hours * 3600 - 900)
        var s = ChargeSession(start: start, kind: .ac)
        var soc = 41.0, energy = 41.0 / 100 * EnergyModel.kWhPerFullSoC, added = 0.0, temp = 4.0
        s.startSoC = soc; s.startEnergyKWh = energy
        s.startCumChargedKWh = 9_412.0
        let steps = Int(hours * 60) + 15
        for i in 0...steps {
            let t = start.addingTimeInterval(Double(i) * 60)
            let preheat = i > Int(hours * 60)
            let kw = preheat ? -4.9 : 1.18 + 0.03 * sin(Double(i) / 37) - (i < 20 ? 0.25 : 0)
            let aux = preheat ? 6.3 : 0.24
            if i > 0 {
                added += kw / 60
                if kw > 0 { s.integratedInKWh += kw / 60; s.chargingSeconds += 60 } else { s.integratedOutKWh += -kw / 60 }
                s.hvacKWh += aux / 60
                energy += kw / 60
                soc = energy / EnergyModel.kWhPerFullSoC * 100
                temp += preheat ? 0.02 : 0.004
            }
            s.peakChargeKW = max(s.peakChargeKW, kw)
            s.points.append(ChargePoint(t: t, socPercent: soc, packKW: kw, addedKWh: added, packTempC: temp, hvacKW: aux))
        }
        s.end = s.points.last!.t
        s.endSoC = soc; s.endEnergyKWh = energy
        s.endCumChargedKWh = 9_412.0 + s.integratedInKWh * 1.01
        s.minPackTempC = 4; s.maxPackTempC = temp
        s.minOutsideTempC = -3; s.maxOutsideTempC = 2
        s.wallKWh = 12.6
        return s
    }
}
