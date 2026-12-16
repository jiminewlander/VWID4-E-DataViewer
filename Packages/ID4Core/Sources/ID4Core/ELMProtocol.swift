import Foundation

/// Builds ELM327/STN command strings. Pure, so it is unit-testable without hardware.
public enum ELMCommands {
    /// Adapter init. ATZ is slow (~1 s); the session gives it a longer timeout.
    /// Echo stays ON on purpose: the transport pairs each reply with its request by the echoed command,
    /// so a late or leftover reply (first car test: the CX still had buffered OBD frames from before
    /// we connected) can never be handed to the wrong request.
    public static let initSequence: [String] = [
        "ATZ",       // reset (session waits for the "ELM327" banner, not the echo)
        "ATE1",      // echo ON: used to sync replies to requests
        "ATL0",      // linefeeds off
        "ATS0",      // spaces off (smaller BLE payloads)
        "ATH0",      // headers off: one ECU addressed at a time, filtered by ATCRA
        "ATCAF1",    // auto-format: ELM handles ISO-TP PCI bytes
        "ATAT1",     // adaptive timing
        "ATST64",    // 100 * 4 ms = 400 ms max response wait (adaptive timing shortens it)
        "ATSP7",     // most MEB ECUs we poll are 29-bit
        "ATI",       // ELM version string
        "STI",       // STN identify (e.g. "STN2255 v5.10.3"); "?" on clones
    ]

    /// Commands to point the adapter at `ecu`. Pass the currently selected ECU to skip a protocol switch.
    public static func select(_ ecu: ECUAddress, previous: ECUAddress?) -> [String] {
        var cmds: [String] = []
        if previous?.proto != ecu.proto { cmds.append("ATSP\(ecu.proto.rawValue)") }
        let tx = ecu.txHeader.uppercased()
        switch ecu.proto {
        case .can29bit500:
            precondition(tx.count == 8, "29-bit header must be 8 hex digits")
            cmds.append("ATCP\(tx.prefix(2))")   // priority / top bits
            cmds.append("ATSH\(tx.suffix(6))")
        case .can11bit500:
            cmds.append("ATSH\(tx)")
        }
        cmds.append("ATCRA\(ecu.rxAddress.uppercased())")
        cmds.append("ATFCSH\(tx)")
        cmds.append("ATFCSD300000")   // flow control: CTS, block size 0, STmin 0
        cmds.append("ATFCSM1")        // use the custom FC header/data above
        if ecu.needsExtendedSession { cmds.append("1003") }
        return cmds
    }

    /// Header-select commands that differ from what the adapter already has. Dec 12 log: 37% of adapter time
    /// went to re-sending ATCP/ATFCSD/ATFCSM on every BMS<->gateway switch. A protocol switch (or unknown
    /// state) resends everything, since ATSP may reset header/FC settings.
    public static func select(_ ecu: ECUAddress, from state: ELMAdapterState?) -> (commands: [String], state: ELMAdapterState) {
        let tx = ecu.txHeader.uppercased()
        let target: ELMAdapterState
        switch ecu.proto {
        case .can29bit500:
            precondition(tx.count == 8, "29-bit header must be 8 hex digits")
            target = ELMAdapterState(proto: ecu.proto, priority: String(tx.prefix(2)), header: String(tx.suffix(6)),
                                     rxFilter: ecu.rxAddress.uppercased(), fcHeader: tx, fcConfigured: true)
        case .can11bit500:
            target = ELMAdapterState(proto: ecu.proto, priority: nil, header: tx,
                                     rxFilter: ecu.rxAddress.uppercased(), fcHeader: tx, fcConfigured: true)
        }
        let full = state == nil || state?.proto != ecu.proto
        var cmds: [String] = []
        if full { cmds.append("ATSP\(ecu.proto.rawValue)") }
        if let cp = target.priority, full || state?.priority != cp { cmds.append("ATCP\(cp)") }
        if full || state?.header != target.header { cmds.append("ATSH\(target.header)") }
        if full || state?.rxFilter != target.rxFilter { cmds.append("ATCRA\(target.rxFilter)") }
        if full || state?.fcHeader != target.fcHeader { cmds.append("ATFCSH\(target.fcHeader)") }
        if full || state?.fcConfigured != true {
            cmds.append("ATFCSD300000")
            cmds.append("ATFCSM1")
        }
        if ecu.needsExtendedSession { cmds.append("1003") }
        return (cmds, target)
    }

    /// `responses` appends the ELM response-count digit ("221E3B1") so the adapter doesn't wait out ATST.
    public static func readDID(_ did: String, responses: Int? = nil) -> String {
        var cmd = "22" + did.uppercased()
        if let n = responses, (1...9).contains(n) { cmd += String(n) }
        return cmd
    }
}

/// Header/filter/flow-control settings the adapter currently holds.
public struct ELMAdapterState: Equatable, Sendable {
    public var proto: ECUAddress.CANProtocol
    public var priority: String?   // ATCP, 29-bit only
    public var header: String      // ATSH
    public var rxFilter: String    // ATCRA
    public var fcHeader: String    // ATFCSH
    public var fcConfigured: Bool  // ATFCSD300000 + ATFCSM1 sent
}

/// Echo-based request/reply pairing. Pure so it can be tested without BLE.
public enum ELMEcho {
    private static func lines(_ raw: String) -> [String] {
        raw.split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    private static func norm(_ s: String) -> String { s.uppercased().filter { !$0.isWhitespace } }

    /// True when `raw` (text before a `>` prompt) is the reply to `command`, i.e. its first line is the echo.
    /// `hasSuffix` tolerates a stray byte before the echo right after a reset.
    public static func matches(_ raw: String, command: String) -> Bool {
        guard let first = lines(raw).first else { return false }
        let c = norm(command)
        return !c.isEmpty && norm(first).hasSuffix(c)
    }

    /// Drop the echo line; return the rest joined with "\r".
    public static func strip(_ raw: String, command: String) -> String {
        var ls = lines(raw)
        if let first = ls.first, norm(first).hasSuffix(norm(command)) { ls.removeFirst() }
        return ls.joined(separator: "\r")
    }

    /// ATZ reply check: the reset banner, regardless of echo state before the reset.
    public static func isResetBanner(_ raw: String) -> Bool { raw.uppercased().contains("ELM") }

    /// Short adapter label for the UI: STI if the chip is an STN, else ATI, else "".
    public static func adapterIdentity(ati: String, sti: String) -> String {
        let s = sti.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty, s != "?", !s.uppercased().contains("OK") { return s.replacingOccurrences(of: "\r", with: " ") }
        return ati.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "\r", with: " ")
    }
}

public enum ELMError: Error, Equatable, Sendable, CustomStringConvertible {
    case noData
    case adapterError(String)       // "?", "CAN ERROR", "BUFFER FULL", ...
    case negativeResponse(service: UInt8, nrc: UInt8)
    case unexpectedResponse(String)
    case decodeFailed(payloadBytes: Int)
    /// ECU answered with its "signal not available" value (see `DIDDecoder.invalidRaw`).
    case notAvailable
    case timeout
    case notConnected

    public var description: String {
        switch self {
        case .noData: "No data (ECU silent)"
        case .adapterError(let e): "Adapter: \(e)"
        case .negativeResponse(let svc, let nrc):
            String(format: "NRC 0x%02X %@ (svc 0x%02X)", nrc, UDSNRC.name(nrc), svc)
        case .unexpectedResponse(let r):
            "Unexpected: \(r.replacingOccurrences(of: "\r", with: " ").prefix(40))"
        case .decodeFailed(let n): "Reply too short (\(n) data bytes)"
        case .notAvailable: "Not available (ECU sent its invalid marker)"
        case .timeout: "Timeout (no prompt)"
        case .notConnected: "Not connected"
        }
    }
}

/// ISO 14229 negative response codes we're likely to see on 0x22.
public enum UDSNRC {
    public static func name(_ nrc: UInt8) -> String {
        switch nrc {
        case 0x10: "generalReject"
        case 0x11: "serviceNotSupported"
        case 0x12: "subFunctionNotSupported"
        case 0x13: "incorrectLength"
        case 0x14: "responseTooLong"
        case 0x21: "busyRepeatRequest"
        case 0x22: "conditionsNotCorrect"
        case 0x31: "requestOutOfRange (DID unknown)"
        case 0x33: "securityAccessDenied"
        case 0x78: "responsePending"
        case 0x7E: "subFunctionNotSupportedInActiveSession"
        case 0x7F: "serviceNotSupportedInActiveSession"
        default: "unknown"
        }
    }
}

public enum ELMResponseParser {
    private static let adapterErrors = ["?", "CAN ERROR", "BUFFER FULL", "BUS ERROR", "BUS BUSY",
                                        "DATA ERROR", "FB ERROR", "LV RESET", "STOPPED", "UNABLE TO CONNECT", "ACT ALERT"]

    /// Turn raw adapter text (everything before the `>` prompt) into ISO-TP payloads, one per message.
    /// Handles single frames and the CAF multi-frame form:
    ///   00A
    ///   0:621E3D000249
    ///   1:F0AABBCC
    public static func messages(from raw: String) throws -> [[UInt8]] {
        let lines = raw
            .replacingOccurrences(of: ">", with: "")
            .split(whereSeparator: { $0 == "\r" || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
            .filter { !$0.isEmpty && $0 != "SEARCHING..." && !$0.hasPrefix("BUS INIT") && $0 != "OK" }

        if lines.contains("NO DATA") { throw ELMError.noData }
        if let err = lines.first(where: { l in adapterErrors.contains(where: { l.hasPrefix($0) }) }) {
            throw ELMError.adapterError(err)
        }

        var out: [[UInt8]] = []
        var multiLength: Int?
        var multiBytes: [UInt8] = []

        func flushMulti() {
            if let n = multiLength {
                out.append(Array(multiBytes.prefix(n)))
                multiLength = nil
                multiBytes = []
            }
        }

        for line in lines {
            let compact = line.replacingOccurrences(of: " ", with: "")
            if compact.count == 3, let n = Int(compact, radix: 16), !compact.contains(":") {
                flushMulti()
                multiLength = n
            } else if let colon = compact.firstIndex(of: ":"), multiLength != nil {
                multiBytes += try hexBytes(String(compact[compact.index(after: colon)...]))
            } else {
                flushMulti()
                out.append(try hexBytes(compact))
            }
        }
        flushMulti()
        return out
    }

    /// Parse a UDS 0x22 reply and return the data bytes after the DID echo.
    /// Skips 0x78 "response pending" negatives.
    public static func readDIDPayload(raw: String, did: String) throws -> [UInt8] {
        let didBytes = try hexBytes(did)
        let msgs = try messages(from: raw)
        for msg in msgs.reversed() {
            if msg.count >= 3, msg[0] == 0x7F {
                if msg[2] == 0x78 { continue }
                throw ELMError.negativeResponse(service: msg[1], nrc: msg[2])
            }
            if msg.count >= 3, msg[0] == 0x62, Array(msg[1...2]) == didBytes {
                return Array(msg.dropFirst(3))
            }
        }
        throw ELMError.unexpectedResponse(raw)
    }

    public static func hexBytes(_ s: String) throws -> [UInt8] {
        let chars = Array(s.filter { !$0.isWhitespace })
        guard chars.count % 2 == 0 else { throw ELMError.unexpectedResponse(s) }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(chars.count / 2)
        var i = 0
        while i < chars.count {
            guard let b = UInt8(String(chars[i...i + 1]), radix: 16) else { throw ELMError.unexpectedResponse(s) }
            bytes.append(b)
            i += 2
        }
        return bytes
    }
}
