import Foundation

/// One-shot, user-started battery health probe: asks the BMS for per-cell voltages, module temperatures,
/// capacity and stored fault codes, and keeps every raw reply. It exists to learn what the 2023 ID.4
/// actually answers before any health screen is designed, so ALL decoders here are unverified.
///
/// Read-only by construction: only 0x22 (ReadDataByIdentifier) and 0x19 02/04/06 (ReadDTCInformation: list,
/// snapshot, extended data) can be sent. No clears (0x14), writes (0x2E), routines (0x31), sessions (0x10) or security (0x27).
///
/// DID sources: spot2000 "VW MEB UDS PIDs list" v164, evDash CarVWID3, jolt meb.js, OBDb Volkswagen-ID.4.
/// None of them lists a BMS state-of-health DID, hence the optional sweep of the unlisted neighbours.
public enum UDSReadOnly {
    /// The gate every probe request passes before it reaches the adapter. An optional trailing
    /// ELM response-count digit is allowed on 0x22.
    public static func allows(_ command: String) -> Bool {
        let c = command.uppercased()
        guard c.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { return false }
        if c.hasPrefix("22") { return c.count == 6 || c.count == 7 }
        if c.hasPrefix("1902") { return c.count == 6 }
        if c.hasPrefix("1904") || c.hasPrefix("1906") { return c.count == 12 }   // + 3-byte DTC + record number
        return false
    }
}

public struct ProbeField: Sendable, Hashable {
    public var name: String
    public var decoder: DIDDecoder
    public var unit: String
    /// Outside this the value is treated as a marker or a wrong formula, not a reading.
    public var plausible: ClosedRange<Double>

    public init(_ name: String, _ decoder: DIDDecoder, _ unit: String, _ plausible: ClosedRange<Double>) {
        self.name = name; self.decoder = decoder; self.unit = unit; self.plausible = plausible
    }

    public func value(_ payload: [UInt8]) -> Double? {
        decoder.decode(payload).flatMap { plausible.contains($0) ? $0 : nil }
    }
}

public struct BatteryProbeStep: Sendable, Hashable {
    public enum Group: String, Sendable {
        case snapshot, cell, temperature, capacity, limits, identity, faults, sweep
    }
    public enum Decode: Sendable, Hashable {
        case fields([ProbeField])
        case ascii
        case dtcs
        case raw
    }

    public var group: Group
    public var label: String
    /// Key into `PIDCatalog.ecus`.
    public var ecu: String
    /// Hex request without the response-count suffix: "221E40" or "19020D".
    public var request: String
    public var decode: Decode
    /// Cell or sensor number (1-based), and which pass over the cells this is.
    public var index: Int?
    public var pass: Int = 1
    /// The reply is known to fit one frame, so the adapter needn't wait out its timeout.
    public var singleFrame = false

    public var did: String? { request.hasPrefix("22") ? String(request.dropFirst(2)) : nil }
    public var command: String { singleFrame ? request + "1" : request }
}

public enum BatteryProbePlan {
    /// The largest MEB pack layout is 108 in series; the 82 kWh pack should answer for 96.
    public static let cellSlots = 108

    private static func u(_ off: Int, _ len: Int, _ scale: Double, _ offset: Double = 0, signed: Bool = false) -> DIDDecoder {
        DIDDecoder(byteOffset: off, length: len, signed: signed, scale: scale, offset: offset)
    }

    private static func bms(_ g: BatteryProbeStep.Group, _ label: String, _ did: String, _ f: [ProbeField],
                            index: Int? = nil, pass: Int = 1, single: Bool = false) -> BatteryProbeStep {
        BatteryProbeStep(group: g, label: label, ecu: "bms", request: "22" + did,
                         decode: f.isEmpty ? .raw : .fields(f), index: index, pass: pass, singleFrame: single)
    }

    /// Pack state around the cell reads: lets the cell values be checked against 1E33/1E34 and pack volts,
    /// and shows whether the load changed while the cells were being read one at a time.
    static func snapshot(_ pass: Int) -> [BatteryProbeStep] {
        let cellV: ClosedRange<Double> = 2.0...4.5
        return [
            bms(.snapshot, "Pack voltage", "1E3B", [ProbeField("pack", u(0, 2, 0.25), "V", 200...500)], pass: pass, single: true),
            bms(.snapshot, "Pack current (+ = discharge)", "1E3D",
                [ProbeField("current", u(0, 4, -0.01, 1500), "A", -600...600)], pass: pass),
            bms(.snapshot, "Highest cell", "1E33",
                [ProbeField("volts", u(0, 2, 1 / 4096), "V", cellV), ProbeField("cell", u(3, 1, 1), "#", 0...108)], pass: pass, single: true),
            bms(.snapshot, "Lowest cell", "1E34",
                [ProbeField("volts", u(0, 2, 1 / 4096), "V", cellV), ProbeField("cell", u(3, 1, 1), "#", 0...108)], pass: pass, single: true),
        ]
    }

    static func cells(_ pass: Int) -> [BatteryProbeStep] {
        (0..<cellSlots).map { i in
            bms(.cell, "Cell \(i + 1)", String(format: "%04X", 0x1E40 + i),
                [ProbeField("volts", u(0, 2, 0.001, 1), "V", 2.0...4.5)], index: i + 1, pass: pass, single: true)
        }
    }

    static var temperatures: [BatteryProbeStep] {
        let dids = (0..<16).map { 0x1EAE + $0 } + [0x7425, 0x7426]
        return dids.enumerated().map { i, d in
            bms(.temperature, "Temp point \(i + 1)", String(format: "%04X", d),
                [ProbeField("temp", u(0, 2, 0.125, -40), "C", -40...90)], index: i + 1, single: true)
        }
    }

    static var details: [BatteryProbeStep] {
        [
            bms(.snapshot, "Dash state of charge", "028C", [ProbeField("soc", u(0, 1, 0.4425, -6.1947), "%", -7...107)], single: true),
            bms(.snapshot, "Highest cell state of charge", "1E2C", [ProbeField("soc", u(0, 2, 0.01), "%", 0...100)]),
            bms(.snapshot, "Lowest cell state of charge", "1E2D", [ProbeField("soc", u(0, 2, 0.01), "%", 0...100)]),
            bms(.temperature, "Hottest point", "1E0E", [ProbeField("temp", u(0, 2, 1 / 64), "C", -40...90),
                                                        ProbeField("sensor", u(3, 1, 1), "#", 0...32)], single: true),
            bms(.temperature, "Coldest point", "1E0F", [ProbeField("temp", u(0, 2, 1 / 64), "C", -40...90),
                                                        ProbeField("sensor", u(3, 1, 1), "#", 0...32)], single: true),
            bms(.temperature, "Coolant out / in", "189D", [ProbeField("out", u(0, 2, 1 / 64), "C", -40...90),
                                                           ProbeField("in", u(2, 2, 1 / 64), "C", -40...90)]),
            bms(.limits, "Charge current limit", "1E1B", [ProbeField("limit", u(0, 2, 0.2), "A", 0...2000)]),
            bms(.limits, "Discharge current limit", "1E1C", [ProbeField("limit", u(0, 2, 0.2), "A", 0...2000)]),
            bms(.capacity, "Lifetime energy", "1E32",
                [ProbeField("charged", u(8, 4, 1 / 8583.07123641215), "kWh", 0...400_000),
                 ProbeField("discharged", u(12, 4, 1 / 8583.07123641215, signed: true), "kWh", -400_000...400_000)]),
            BatteryProbeStep(group: .identity, label: "Part number", ecu: "bms", request: "22F187", decode: .ascii),
            BatteryProbeStep(group: .identity, label: "Software version", ecu: "bms", request: "22F189", decode: .ascii),
            BatteryProbeStep(group: .identity, label: "Hardware number", ecu: "bms", request: "22F191", decode: .ascii),
            // 0x0D = failing now | pending | confirmed. 0xFF would add every test that simply hasn't run.
            BatteryProbeStep(group: .faults, label: "Battery module fault codes", ecu: "bms", request: "19020D", decode: .dtcs),
            // Gateway: the mileage a trend or a dealer conversation needs. Can't be filled in afterwards.
            BatteryProbeStep(group: .snapshot, label: "Odometer", ecu: "gateway", request: "22295A",
                             decode: .fields([ProbeField("odometer", u(0, 3, 1), "km", 1...2_000_000)]), singleFrame: true),
            BatteryProbeStep(group: .capacity, label: "Capacity (car's estimate)", ecu: "akku", request: "222AB2",
                             decode: .fields([ProbeField("capacity", u(0, 4, 1 / 1_310_770), "kWh", 20...120)])),
            BatteryProbeStep(group: .capacity, label: "Energy remaining", ecu: "akku", request: "222AB8",
                             decode: .fields([ProbeField("energy", u(2, 2, 0.025), "kWh", 0...120)])),
            BatteryProbeStep(group: .capacity, label: "Energy information", ecu: "akku", request: "221512",
                             decode: .fields([ProbeField("energy", u(0, 2, 0.025), "kWh", 0...120)])),
            BatteryProbeStep(group: .capacity, label: "Charge counters", ecu: "akku", request: "22123A",
                             decode: .fields([ProbeField("q1", u(0, 4, 0.1), "Ah", 0...1_000_000),
                                              ProbeField("q2", u(4, 4, 0.1), "Ah", 0...1_000_000)])),
        ]
    }

    /// Cells twice: the difference between passes is the noise floor a real outlier has to beat.
    public static var core: [BatteryProbeStep] {
        snapshot(1) + cells(1) + snapshot(2) + cells(2) + snapshot(3) + temperatures + details
    }

    /// What the module recorded with each stored code. VW extended data usually carries an occurrence count
    /// and the odometer/time of the event; layout unverified on MEB, so these stay raw.
    public static func faultDetails(_ codes: [DiagnosticTroubleCode]) -> [BatteryProbeStep] {
        codes.prefix(8).flatMap { c in
            [("Extended data", "1906"), ("Snapshot", "1904")].map { name, service in
                BatteryProbeStep(group: .faults, label: "\(name) for \(c.code)", ecu: "bms",
                                 request: service + String(format: "%06X", c.number) + "FF", decode: .raw)
            }
        }
    }

    /// Unlisted DIDs next to the known pack values, raw only. No public source names a state-of-health DID,
    /// so if the car has one this is where it would show up.
    public static var sweep: [BatteryProbeStep] {
        let known = Set(core.filter { $0.ecu == "bms" }.compactMap(\.did))
        return (Array(0x1E00...0x1E3F) + Array(0x1EAC...0x1EFF) + Array(0x7420...0x744F))
            .map { String(format: "%04X", $0) }
            .filter { !known.contains($0) }
            .map { bms(.sweep, "Unlisted \($0)", $0, []) }
    }
}

/// The probe runs only while the car is demonstrably standing still.
public enum ProbeParkedCheck {
    public enum Speed: Sendable, Equatable { case kph(Double), notAvailable, failed(String) }

    /// nil = OK to run. `mode` is BMS 7448 (0 standby, 1 drive-ready, 4 AC, 6 DC).
    public static func refusal(speed: Speed, mode: Double?) -> String? {
        switch speed {
        case .kph(let v):
            return v == 0 ? nil : "The car is moving. Park and try again."
        case .notAvailable:
            // 0xFF was only ever seen parked and climatising on the plug (2026-12-16).
            guard let mode, mode != 1 else { return "The car isn't reporting its speed, so I can't confirm it's parked." }
            return nil
        case .failed(let why):
            return "Couldn't confirm the car is parked (\(why))."
        }
    }
}

public struct DiagnosticTroubleCode: Sendable, Hashable {
    /// The 3-byte number exactly as the module sends it. VW modules use internal numbers here, and a tester
    /// looks the P-code up in VW's data (VCDS scans: 4713 is U0121, 5523 is P1570). So the SAE bit layout
    /// must NOT be applied: the car's 00A624 (2026-12-29) would wrongly read as P00A6, an intake air sensor.
    public var number: Int
    /// e.g. "42532 (00A624)", the form a VCDS/ODIS printout can be matched against.
    public var code: String { "\(number) (\(String(format: "%06X", number)))" }
    public var status: UInt8
    public var failingNow: Bool { status & 0x01 != 0 }
    public var pending: Bool { status & 0x04 != 0 }
    public var confirmed: Bool { status & 0x08 != 0 }
    /// The module asks for a warning light.
    public var warningLight: Bool { status & 0x80 != 0 }

    /// Bytes after `59 02`: availability mask, then 4 bytes per code. nil if the length doesn't fit.
    public static func parse(_ payload: [UInt8]) -> [DiagnosticTroubleCode]? {
        guard !payload.isEmpty, (payload.count - 1) % 4 == 0 else { return nil }
        return stride(from: 1, to: payload.count, by: 4).map { i in
            DiagnosticTroubleCode(
                number: Int(payload[i]) << 16 | Int(payload[i + 1]) << 8 | Int(payload[i + 2]),
                status: payload[i + 3])
        }
    }
}

public extension ELMResponseParser {
    /// Data bytes after the positive-response echo of a probe request (62 DID, or 59 + sub-function).
    static func probePayload(raw: String, step: BatteryProbeStep) throws -> [UInt8] {
        if let did = step.did { return try readDIDPayload(raw: raw, did: did) }
        let sub = try hexBytes(step.request).dropFirst().first
        for msg in try messages(from: raw).reversed() {
            if msg.count >= 3, msg[0] == 0x7F {
                if msg[2] == 0x78 { continue }
                throw ELMError.negativeResponse(service: msg[1], nrc: msg[2])
            }
            if msg.count >= 3, msg[0] == 0x59, msg[1] == sub { return Array(msg.dropFirst(2)) }
        }
        throw ELMError.unexpectedResponse(raw)
    }
}

public struct BatteryProbeResult: Sendable, Equatable {
    public enum Outcome: Sendable, Equatable { case answered([UInt8]), failed(String) }
    public var step: BatteryProbeStep
    public var at: Date
    public var outcome: Outcome

    public init(step: BatteryProbeStep, at: Date, outcome: Outcome) {
        self.step = step; self.at = at; self.outcome = outcome
    }

    public var payload: [UInt8]? { if case .answered(let p) = outcome { p } else { nil } }

    public func value(_ field: String) -> Double? {
        guard let payload, case .fields(let fs) = step.decode else { return nil }
        return fs.first { $0.name == field }?.value(payload)
    }

    /// Decoded text, or "" when the reply is raw, too short or implausible (the hex is always kept).
    public var decoded: String {
        guard let payload else { return "" }
        switch step.decode {
        case .raw: return ""
        case .ascii:
            return String(decoding: payload.filter { (0x20...0x7E).contains($0) }, as: UTF8.self)
                .trimmingCharacters(in: .whitespaces)
        case .dtcs:
            guard let d = DiagnosticTroubleCode.parse(payload) else { return "" }
            return d.isEmpty ? "none" : d.map { "\($0.code) status \(String(format: "%02X", $0.status))" }.joined(separator: "; ")
        case .fields(let fs):
            return fs.map { f in
                f.value(payload).map { "\(f.name)=\(String(format: "%.4g", locale: Locale(identifier: "en_US_POSIX"), $0)) \(f.unit)" }
                    ?? "\(f.name)=implausible"
            }.joined(separator: "; ")
        }
    }
}

public struct BatteryProbeReport: Sendable, Equatable {
    public var startedAt: Date
    public var results: [BatteryProbeResult] = []
    /// nil = ran to the end.
    public var stoppedEarly: String?

    public init(startedAt: Date) { self.startedAt = startedAt }

    public struct Cell: Sendable, Equatable { public var number: Int; public var volts: Double }

    /// One entry per answering cell, averaged over the passes.
    public var cells: [Cell] {
        var sums: [Int: (Double, Int)] = [:]
        for r in results where r.step.group == .cell {
            guard let n = r.step.index, let v = r.value("volts") else { continue }
            let s = sums[n] ?? (0, 0)
            sums[n] = (s.0 + v, s.1 + 1)
        }
        return sums.map { Cell(number: $0.key, volts: $0.value.0 / Double($0.value.1)) }.sorted { $0.number < $1.number }
    }

    public var highest: Cell? { cells.max { $0.volts < $1.volts } }
    public var lowest: Cell? { cells.min { $0.volts < $1.volts } }
    public var spreadMV: Double? {
        guard let h = highest, let l = lowest, cells.count > 1 else { return nil }
        return (h.volts - l.volts) * 1000
    }

    /// Largest change of any single cell between passes: spread below this means nothing.
    public var repeatabilityMV: Double? {
        var byCell: [Int: [Double]] = [:]
        for r in results where r.step.group == .cell {
            if let n = r.step.index, let v = r.value("volts") { byCell[n, default: []].append(v) }
        }
        return byCell.values.filter { $0.count > 1 }.map { ($0.max()! - $0.min()!) * 1000 }.max()
    }

    /// Sum of the cells against the pack voltage. Within ~1% means the cell formula and count are right.
    public var cellSumV: Double? { cells.isEmpty ? nil : cells.reduce(0) { $0 + $1.volts } }
    public var packV: Double? { mean("1E3B", "pack") }
    public var packA: Double? { mean("1E3D", "current") }

    private func mean(_ did: String, _ field: String) -> Double? {
        let v = results.filter { $0.step.did == did }.compactMap { $0.value(field) }
        return v.isEmpty ? nil : v.reduce(0, +) / Double(v.count)
    }

    public var moduleTempsC: [Double] {
        results.filter { $0.step.group == .temperature && $0.step.index != nil }.compactMap { $0.value("temp") }
    }

    public var capacityKWh: Double? { mean("2AB2", "capacity") }

    /// nil = the module didn't answer or the reply made no sense, which is NOT the same as "no faults".
    public var faultCodes: [DiagnosticTroubleCode]? {
        results.last { $0.step.decode == .dtcs }?.payload.flatMap(DiagnosticTroubleCode.parse)
    }

    public var sweepAnswered: Int { results.filter { $0.step.group == .sweep && $0.payload != nil }.count }

    /// CSV with a commented summary. Holds no GPS and no VIN, unlike the raw session log.
    public func csv(appInfo: String) -> String {
        let loc = Locale(identifier: "en_US_POSIX")
        func n(_ v: Double?, _ d: Int) -> String { v.map { String(format: "%.\(d)f", locale: loc, $0) } ?? "-" }
        let iso = ISO8601DateFormatter()
        var out = [
            "# ID4Energy battery probe, \(appInfo). All decoders unverified.",
            "# started \(iso.string(from: startedAt)), \(stoppedEarly.map { "stopped early: \($0)" } ?? "complete")",
            "# cells \(cells.count), spread \(n(spreadMV, 0)) mV, repeatability \(n(repeatabilityMV, 0)) mV, "
                + "highest #\(highest?.number.description ?? "-"), lowest #\(lowest?.number.description ?? "-")",
            "# cell sum \(n(cellSumV, 1)) V, pack \(n(packV, 1)) V, current \(n(packA, 1)) A",
            "seconds,group,ecu,request,pass,label,result,raw_hex,decoded",
        ]
        for r in results {
            let hex: String, result: String
            switch r.outcome {
            case .answered(let p): result = "ok"; hex = p.map { String(format: "%02X", $0) }.joined()
            case .failed(let why): result = why; hex = ""
            }
            out.append([n(r.at.timeIntervalSince(startedAt), 2), r.step.group.rawValue, r.step.ecu, r.step.request,
                        "\(r.step.pass)", r.step.label, result, hex, r.decoded].map(Self.quote).joined(separator: ","))
        }
        return out.joined(separator: "\n") + "\n"
    }

    private static func quote(_ s: String) -> String {
        let flat = s.replacingOccurrences(of: "\r", with: " ").replacingOccurrences(of: "\n", with: " ")
        return flat.contains(where: { $0 == "," || $0 == "\"" }) ? "\"" + flat.replacingOccurrences(of: "\"", with: "\"\"") + "\"" : flat
    }
}
