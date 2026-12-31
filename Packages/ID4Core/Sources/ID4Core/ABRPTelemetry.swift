import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

// ABRP (A Better Route Planner) live data push.
//
// The OBDLink CX is single-client BLE, so ABRP can't read it while this app is connected. Instead the app
// sends what it already polls to ABRP's telemetry API:
//   POST https://api.iternio.com/1/tlm/send    form body: token=<user token>&tlm=<JSON object>
//   POST https://api.iternio.com/1/tlm/bulk    JSON body: {"data":[{"token":..., "tlm_list":[...]}]}
//   header  Authorization: APIKEY <developer key>
// Docs: documenter.gw.postman.com/view/metadata/SWTK5a8w (Telemetry API v1). Conventions from there:
// utc in epoch seconds; power and current positive = out of the pack (driving), negative = charging;
// speed km/h; temps degC; soe kWh; one point every ~5 s while driving, never slower than every 30 s;
// speed + power + is_charging at least every 10 s for ABRP's consumption calibration.
// Most outcomes are HTTP 200 with {"status": "ok" | ...}; HTTP errors mean a bad key or bad call.

/// One telemetry point, already in ABRP units and sign conventions.
public struct ABRPPoint: Sendable, Equatable {
    public var utc: Int
    /// ABRP key -> number. Booleans are sent as 1/0 (the API accepts either).
    public var values: [String: Double]
    /// ABRP vehicle typecode (tlm/get_carmodels_list). nil = ABRP uses the car in the token's profile.
    public var carModel: String?

    public init(utc: Int, values: [String: Double] = [:], carModel: String? = nil) {
        self.utc = utc
        self.values = values
        self.carModel = carModel
    }

    public var timestamp: Date { Date(timeIntervalSince1970: TimeInterval(utc)) }

    /// JSON object for the `tlm` parameter. Keys sorted so requests are stable (and testable).
    public func jsonObject() -> [String: Any] {
        var o: [String: Any] = ["utc": utc]
        for (k, v) in values {
            // Whole numbers (flags, utc-like counters) as Int so the JSON reads `1`, not `1.0`.
            if v == v.rounded(), abs(v) < 1e9, Self.integerKeys.contains(k) { o[k] = Int(v) } else { o[k] = v }
        }
        if let m = carModel, !m.isEmpty { o["car_model"] = m }
        return o
    }

    public func jsonString() -> String {
        let data = (try? JSONSerialization.data(withJSONObject: jsonObject(), options: [.sortedKeys])) ?? Data("{}".utf8)
        return String(decoding: data, as: UTF8.self)
    }

    static let integerKeys: Set<String> = ["is_charging", "is_dcfc", "is_parked"]
}

public enum ABRPTelemetry {
    public static let sendURL = URL(string: "https://api.iternio.com/1/tlm/send")!
    public static let bulkURL = URL(string: "https://api.iternio.com/1/tlm/bulk")!

    /// GPS older than this isn't attached (keeps a stale position off a moving car).
    public static let maxFixAge: TimeInterval = 15

    /// Maps the merged live sample (+ latest phone GPS fix) onto ABRP fields. Only values we have are sent.
    ///
    /// - soc: dash/HMI SoC (028C), which is what ABRP asks for.
    /// - soe: 2AB8 remaining energy, the car's own kWh figure (verified ~66.7 kWh per 100% HMI).
    /// - capacity / soh are left out on purpose: 2AB2 (71.9 kWh) includes a bottom buffer, so
    ///   2AB2/77 would tell ABRP the pack is 7% degraded when it isn't.
    /// - is_charging: energy going INTO the pack while parked (not just plugged in: 7448 stays "AC
    ///   charging" through a plugged preheat after the charge is done, and that heat comes from the pack).
    public static func point(from s: TelemetrySample, fix: GPSFix?, chargeSessionActive: Bool,
                             now: Date = Date(), carModel: String? = nil) -> ABRPPoint {
        var v: [String: Double] = [:]
        v["soc"] = s[.socPercent]
        v["soe"] = s[.energyContentKWh]
        if let p = s.packPowerKW { v["power"] = round(p, 2) }        // app: + = consuming = ABRP + = output
        if let a = s[.packCurrent] { v["current"] = round(a, 1) }    // same sign convention as power
        if let volts = s[.packVoltage] { v["voltage"] = round(volts, 1) }
        let speed = s[.speedKph]
        if let speed { v["speed"] = round(speed, 1) }
        if let lo = s[.packTempMinC], let hi = s[.packTempMaxC] { v["batt_temp"] = round((lo + hi) / 2, 1) }
        else if let t = s[.packTempMinC] ?? s[.packTempMaxC] { v["batt_temp"] = round(t, 1) }
        v["ext_temp"] = s[.outsideTempC]
        v["cabin_temp"] = s[.cabinTempC]
        if let h = s[.hvacPowerKW] { v["hvac_power"] = round(h, 2) }
        if let odo = s[.odometerKm] { v["odometer"] = round(odo, 1) }

        let parked = (speed ?? 0) <= ChargeTracker.parkedKph
        let charging = parked && (s[.packCurrent] ?? 0) <= ChargeTracker.chargeCurrentA
        v["is_charging"] = charging ? 1 : 0
        if charging {
            let dc = s[.carMode] == CarMode.dcCharging || (s.packPowerKW.map { -$0 > 12 } ?? false)
            v["is_dcfc"] = dc ? 1 : 0
        }
        if chargeSessionActive { v["is_parked"] = 1 }
        else if let speed, speed > ChargeTracker.movingKph { v["is_parked"] = 0 }

        if let f = fix, abs(now.timeIntervalSince(f.timestamp)) <= maxFixAge, f.horizontalAccuracyM >= 0,
           f.horizontalAccuracyM <= 100 {
            v["lat"] = round(f.latitude, 6)
            v["lon"] = round(f.longitude, 6)
            if let alt = f.altitudeM, (f.verticalAccuracyM ?? 99) <= 30 { v["elevation"] = round(alt, 0) }
            if let c = f.courseDeg { v["heading"] = round(c, 0) }
            if v["speed"] == nil, let gs = f.speedKph { v["speed"] = round(gs, 1) }
        }
        let utc = Int(s.timestamp.timeIntervalSince1970.rounded())
        return ABRPPoint(utc: utc, values: v, carModel: carModel)
    }

    static func round(_ x: Double, _ places: Int) -> Double {
        let m = pow(10, Double(places))
        return (x * m).rounded() / m
    }

    /// `application/x-www-form-urlencoded` value: everything but unreserved chars is escaped.
    static func formEscape(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        // `.alphanumerics` includes non-ASCII letters; restrict to ASCII.
        return s.unicodeScalars.map { u -> String in
            if u.isASCII, allowed.contains(u) { return String(u) }
            return String(u).utf8.map { String(format: "%%%02X", $0) }.joined()
        }.joined()
    }

    public static let getTelemetryURL = URL(string: "https://api.iternio.com/1/tlm/get_telemetry")!

    /// What ABRP has stored for this token (diagnostics). GET per the docs, so the token is in the query:
    /// HTTPS-only, and the URL is never logged.
    public static func getTelemetryRequest(token: String, apiKey: String) -> URLRequest {
        var c = URLComponents(url: getTelemetryURL, resolvingAgainstBaseURL: false)!
        c.percentEncodedQuery = "token=\(formEscape(token))"
        var r = URLRequest(url: c.url!, timeoutInterval: 15)
        r.httpMethod = "GET"
        r.setValue("APIKEY \(apiKey)", forHTTPHeaderField: "Authorization")
        return r
    }

    /// One line for the Device screen from a get_telemetry reply. The reply's exact shape isn't documented
    /// ("latest telemetry as a subset of properties"), so this looks for the first object holding utc/soc.
    public static func summarizeStored(code: Int, body: Data, now: Date = Date(), token: String = "") -> String {
        let json = try? JSONSerialization.jsonObject(with: body)
        func find(_ o: Any?, depth: Int) -> [String: Any]? {
            if let d = o as? [String: Any] {
                if d["utc"] != nil || d["soc"] != nil || d["lat"] != nil { return d }
                guard depth > 0 else { return nil }
                for k in ["result", "telemetry", "tlm", "data"] { if let f = find(d[k], depth: depth - 1) { return f } }
                for v in d.values { if let f = find(v, depth: depth - 1) { return f } }
            } else if let a = o as? [Any], depth > 0 {
                for v in a { if let f = find(v, depth: depth - 1) { return f } }
            }
            return nil
        }
        guard code == 200, let t = find(json, depth: 3) else {
            var raw = String(decoding: body.prefix(300), as: UTF8.self)
            if !token.isEmpty { raw = raw.replacingOccurrences(of: token, with: "<token>") }
            return "HTTP \(code): \(raw.isEmpty ? "empty reply" : raw)"
        }
        func num(_ k: String) -> Double? {
            if let d = t[k] as? Double { return d }
            if let i = t[k] as? Int { return Double(i) }
            if let s = t[k] as? String { return Double(s) }
            return nil
        }
        var parts: [String] = []
        if let utc = num("utc") {
            let age = now.timeIntervalSince(Date(timeIntervalSince1970: utc))
            parts.append(age < 120 ? "point from \(Int(age)) s ago"
                         : age < 7200 ? "point from \(Int(age / 60)) min ago" : "point from \(Int(age / 3600)) h ago")
        }
        if let soc = num("soc") { parts.append("SoC \(Int(soc.rounded()))%") }
        parts.append(num("lat") != nil && num("lon") != nil ? "position: yes" : "position: NO")
        if let e = num("elevation") { parts.append("elevation \(Int(e.rounded())) m") }
        if let p = num("power") { parts.append(String(format: "power %.1f kW", p)) }
        let keys = t.keys.filter { !["lat", "lon"].contains($0) }.sorted()
        return parts.joined(separator: " · ") + "\nFields: " + keys.joined(separator: ", ")
    }

    /// Session-log line for one send. Field NAMES only (no values, so no coordinates), never the token.
    public static func logLine(count: Int, keys: [String], outcome: Outcome, body: Data, token: String) -> String {
        let result: String
        switch outcome {
        case .ok: result = "ok"
        case .rejected(let m): result = "rejected (\(m))"
        case .retry(let m): result = "retry (\(m))"
        case .dropped(let m): result = "dropped (\(m))"
        }
        var line = "ABRP send n=\(count) fields=\(keys.joined(separator: ",")) -> \(result)"
        // ABRP sometimes adds hints next to status (e.g. which priority fields were missing): keep them.
        if let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            let extra = json.filter { $0.key != "status" && $0.key != "result" }
            if !extra.isEmpty, let d = try? JSONSerialization.data(withJSONObject: extra, options: [.sortedKeys]) {
                var e = String(decoding: d.prefix(200), as: UTF8.self)
                if !token.isEmpty { e = e.replacingOccurrences(of: token, with: "<token>") }
                line += " reply=\(e)"
            }
        }
        return line
    }

    public static func sendRequest(point: ABRPPoint, token: String, apiKey: String) -> URLRequest {
        var r = URLRequest(url: sendURL, timeoutInterval: 15)
        r.httpMethod = "POST"
        r.setValue("APIKEY \(apiKey)", forHTTPHeaderField: "Authorization")
        r.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        r.httpBody = Data("token=\(formEscape(token))&tlm=\(formEscape(point.jsonString()))".utf8)
        return r
    }

    public static func bulkRequest(points: [ABRPPoint], token: String, apiKey: String) -> URLRequest {
        var r = URLRequest(url: bulkURL, timeoutInterval: 20)
        r.httpMethod = "POST"
        r.setValue("APIKEY \(apiKey)", forHTTPHeaderField: "Authorization")
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let body: [String: Any] = ["data": [["token": token, "tlm_list": points.map { $0.jsonObject() }]]]
        r.httpBody = try? JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
        return r
    }

    public enum Outcome: Equatable, Sendable {
        case ok
        /// Key or token refused: stop until the user changes settings.
        case rejected(String)
        /// Network trouble, 5xx, or an unexpected reply: keep the points and back off.
        case retry(String)
        /// ABRP answered but didn't accept these points (bad data): drop them, carry on.
        case dropped(String)
    }

    /// Classifies a reply. Never includes the request (token) in the message.
    public static func outcome(status code: Int, body: Data) -> Outcome {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let status = json?["status"] as? String
        let detail = [status, (json?["errors"]).map { "\($0)" }, (json?["error"]).map { "\($0)" }]
            .compactMap { $0 }.joined(separator: ": ")
        let msg = detail.isEmpty ? "HTTP \(code)" : "HTTP \(code) \(detail)"
        switch code {
        case 200..<300:
            if status == "ok" { return .ok }
            let lower = detail.lowercased()
            if lower.contains("token") || lower.contains("api key") || lower.contains("apikey")
                || lower.contains("unauthor") || lower.contains("forbidden") {
                return .rejected(String(msg.prefix(160)))
            }
            return .dropped(String(msg.prefix(160)))
        case 401, 403: return .rejected(String(msg.prefix(160)))
        case 400, 404, 413, 422: return .dropped(String(msg.prefix(160)))
        default: return .retry(String(msg.prefix(160)))
        }
    }
}

/// How often to hand a point to the uploader: every 5 s while driving, every 30 s parked/charging
/// (ABRP's slowest recommended rate; L1 charging barely moves). Pure so it's testable.
public struct ABRPCadence: Sendable {
    public static let drivingInterval: TimeInterval = 5
    public static let parkedInterval: TimeInterval = 30
    public private(set) var lastAt: Date?

    public init() {}

    public mutating func shouldSend(at t: Date, parked: Bool) -> Bool {
        let interval = parked ? Self.parkedInterval : Self.drivingInterval
        if let l = lastAt, t.timeIntervalSince(l) < interval, t >= l { return false }
        lastAt = t
        return true
    }

    public mutating func reset() { lastAt = nil }
}

/// Small offline buffer. Points older than `maxAge` are useless to ABRP's live view and calibration
/// windows, so they're dropped rather than replayed; the newest `capacity` points are kept.
public struct ABRPQueue: Sendable {
    public static let capacity = 120              // 10 min at 5 s
    public static let maxAge: TimeInterval = 15 * 60
    public private(set) var points: [ABRPPoint] = []
    public private(set) var droppedCount = 0

    public init() {}

    public var isEmpty: Bool { points.isEmpty }
    public var count: Int { points.count }

    public mutating func append(_ p: ABRPPoint, now: Date) {
        points.append(p)
        prune(now: now)
    }

    public mutating func prune(now: Date) {
        let before = points.count
        points.removeAll { now.timeIntervalSince($0.timestamp) > Self.maxAge }
        if points.count > Self.capacity { points.removeFirst(points.count - Self.capacity) }
        droppedCount += before - points.count
    }

    /// Oldest-first batch to send next.
    public func batch(max n: Int) -> [ABRPPoint] { Array(points.prefix(n)) }

    public mutating func removeFirst(_ n: Int) { points.removeFirst(min(n, points.count)) }

    public mutating func removeAll() { points.removeAll() }
}

/// What the Device screen shows. No token, no coordinates.
public struct ABRPStatus: Sendable, Equatable {
    public enum State: Equatable, Sendable {
        case off
        case needsSetup(String)
        case idle(String)          // enabled, nothing to send right now (car off, not connected)
        case sending
        case retrying(String)
        case rejected(String)
    }
    public var state: State = .off
    public var lastOK: Date?
    public var sentCount = 0
    public var queued = 0
    public var dropped = 0
    public var lastError: String?

    public init() {}

    public var label: String {
        switch state {
        case .off: "Off"
        case .needsSetup(let why): why
        case .idle(let why): why
        case .sending: "Sending"
        case .retrying(let why): "Retrying: \(why)"
        case .rejected(let why): "Stopped: \(why)"
        }
    }
}

/// Sends queued points one request at a time, with backoff. The HTTP call is injected for tests.
public actor ABRPUploader {
    public typealias Transport = @Sendable (URLRequest) async throws -> (Data, Int)

    public static let maxBulk = 60

    private let transport: Transport
    private var queue = ABRPQueue()
    private var token = ""
    private var apiKey = ""
    private var status = ABRPStatus()
    private var flushing = false
    private var backoff: TimeInterval = 0
    private var retryAt: Date?
    private var rejected = false
    private var onStatus: @Sendable (ABRPStatus) -> Void
    private var onLog: @Sendable (String) -> Void = { _ in }
    private var lastLoggedFields: [String] = []
    private var lastLoggedOK: Date?
    /// Successful sends with an unchanged field list are logged at most this often.
    public static let okLogInterval: TimeInterval = 60

    public init(transport: Transport? = nil, onStatus: @escaping @Sendable (ABRPStatus) -> Void = { _ in }) {
        self.transport = transport ?? { req in
            let (data, resp) = try await URLSession.shared.data(for: req)
            return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
        }
        self.onStatus = onStatus
    }

    /// Receives one line per notable send (field set changed, error, or once a minute). For the session log.
    public func setLogHandler(_ h: @escaping @Sendable (String) -> Void) { onLog = h }

    /// Asks ABRP what it has stored for this token (Device > Check what ABRP has).
    public func fetchStored(now: Date = Date()) async -> String {
        guard !token.isEmpty, !apiKey.isEmpty else { return "Needs a token and an API key" }
        do {
            let (data, code) = try await transport(ABRPTelemetry.getTelemetryRequest(token: token, apiKey: apiKey))
            return ABRPTelemetry.summarizeStored(code: code, body: data, now: now, token: token)
        } catch {
            return "Couldn't reach ABRP: \(Self.describe(error))"
        }
    }

    private func log(count: Int, keys: [String], outcome: ABRPTelemetry.Outcome, body: Data, now: Date) {
        if outcome == .ok, keys == lastLoggedFields, let l = lastLoggedOK, now.timeIntervalSince(l) < Self.okLogInterval {
            return
        }
        if outcome == .ok { lastLoggedOK = now }
        lastLoggedFields = keys
        onLog(ABRPTelemetry.logLine(count: count, keys: keys, outcome: outcome, body: body, token: token))
    }

    public func setStatusHandler(_ h: @escaping @Sendable (ABRPStatus) -> Void) {
        onStatus = h
        publish()
    }

    /// New credentials clear a previous rejection. Empty values = not configured.
    public func configure(token: String, apiKey: String) {
        let t = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let k = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        if t != self.token || k != self.apiKey { rejected = false; backoff = 0; retryAt = nil }
        self.token = t
        self.apiKey = k
    }

    public func setIdle(_ why: String) {
        guard !rejected else { return }
        if case .retrying = status.state, !queue.isEmpty { return }
        status.state = .idle(why)
        publish()
    }

    public func setOff() {
        queue.removeAll()
        rejected = false
        backoff = 0
        retryAt = nil
        status.state = .off
        publish()
    }

    public func setNeedsSetup(_ why: String) {
        status.state = .needsSetup(why)
        publish()
    }

    public func currentStatus() -> ABRPStatus { status }

    public func enqueue(_ p: ABRPPoint, now: Date = Date()) async {
        guard !rejected, !token.isEmpty, !apiKey.isEmpty else { return }
        queue.append(p, now: now)
        await flush(now: now)
    }

    /// Sends what's queued unless a request is in flight or we're backing off.
    public func flush(now: Date = Date()) async {
        guard !flushing, !rejected, !queue.isEmpty else { publish(); return }
        if let r = retryAt, now < r { publish(); return }
        flushing = true
        defer { flushing = false }
        queue.prune(now: now)
        while !queue.isEmpty, !rejected {
            let batch = queue.batch(max: Self.maxBulk)
            let req = batch.count == 1
                ? ABRPTelemetry.sendRequest(point: batch[0], token: token, apiKey: apiKey)
                : ABRPTelemetry.bulkRequest(points: batch, token: token, apiKey: apiKey)
            let outcome: ABRPTelemetry.Outcome
            var body = Data()
            do {
                let (data, code) = try await transport(req)
                body = data
                outcome = ABRPTelemetry.outcome(status: code, body: data)
            } catch {
                outcome = .retry(Self.describe(error))
            }
            log(count: batch.count, keys: Set(batch.flatMap { $0.values.keys }).sorted(), outcome: outcome, body: body, now: now)
            switch outcome {
            case .ok:
                queue.removeFirst(batch.count)
                status.sentCount += batch.count
                status.lastOK = Date()
                status.lastError = nil
                status.state = .sending
                backoff = 0
                retryAt = nil
            case .dropped(let why):
                // A bad backlog batch shouldn't block live data: drop it, keep going with what's left.
                queue.removeFirst(batch.count)
                status.lastError = why
                status.state = .sending
            case .rejected(let why):
                rejected = true
                queue.removeAll()
                status.lastError = why
                status.state = .rejected(why.contains("401") || why.contains("403") ? "ABRP refused the key or token" : why)
            case .retry(let why):
                backoff = min(max(backoff * 2, 5), 120)
                retryAt = now.addingTimeInterval(backoff)
                status.lastError = why
                status.state = .retrying(why)
                publish()
                return
            }
        }
        publish()
    }

    private func publish() {
        status.queued = queue.count
        status.dropped = queue.droppedCount
        onStatus(status)
    }

    static func describe(_ error: Error) -> String {
        if let u = error as? URLError {
            switch u.code {
            case .notConnectedToInternet, .networkConnectionLost, .dataNotAllowed: return "offline"
            case .timedOut: return "timed out"
            default: return "network error \(u.code.rawValue)"
            }
        }
        return "network error"
    }
}
