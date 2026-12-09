import Foundation

/// Builds ELM327/STN command strings. Pure, so it is unit-testable without hardware.
public enum ELMCommands {
    /// Adapter init. ATZ is slow (~1 s); the session gives it a longer timeout.
    public static let initSequence: [String] = [
        "ATZ",       // reset
        "ATE0",      // echo off
        "ATL0",      // linefeeds off
        "ATS0",      // spaces off (smaller BLE payloads)
        "ATH0",      // headers off: one ECU addressed at a time, filtered by ATCRA
        "ATCAF1",    // auto-format: ELM handles ISO-TP PCI bytes
        "ATAT1",     // adaptive timing
        "ATST32",    // 50 * 4 ms = 200 ms response timeout
        "ATSP7",     // most MEB ECUs we poll are 29-bit
        "STI",       // STN identify; harmless "?" on clones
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

    public static func readDID(_ did: String) -> String { "22" + did.uppercased() }
}

public enum ELMError: Error, Equatable, Sendable {
    case noData
    case adapterError(String)       // "?", "CAN ERROR", "BUFFER FULL", ...
    case negativeResponse(service: UInt8, nrc: UInt8)
    case unexpectedResponse(String)
    case timeout
    case notConnected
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
            .filter { !$0.isEmpty && $0 != "SEARCHING..." && !$0.hasPrefix("BUS INIT") }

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
