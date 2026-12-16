import Foundation

/// CAN addressing for one ECU.
public struct ECUAddress: Codable, Hashable, Sendable {
    public enum CANProtocol: String, Codable, Sendable {
        case can11bit500 = "6"   // ATSP6, ISO 15765-4 11-bit 500k
        case can29bit500 = "7"   // ATSP7, ISO 15765-4 29-bit 500k
    }

    public var name: String
    public var proto: CANProtocol
    /// Request header, hex. 3 digits for 11-bit (e.g. "710"), 8 for 29-bit (e.g. "17FC007B").
    public var txHeader: String
    /// Response CAN ID to filter on (ATCRA).
    public var rxAddress: String
    /// Some ECUs only answer 0x22 inside the extended session (10 03). Read-only either way.
    public var needsExtendedSession: Bool

    public init(name: String, proto: CANProtocol, txHeader: String, rxAddress: String, needsExtendedSession: Bool = false) {
        self.name = name
        self.proto = proto
        self.txHeader = txHeader
        self.rxAddress = rxAddress
        self.needsExtendedSession = needsExtendedSession
    }
}

/// How to turn the bytes after `62 DID DID` into an engineering value.
/// value = raw * scale + offset
public struct DIDDecoder: Codable, Hashable, Sendable {
    public var byteOffset: Int
    public var length: Int
    public var signed: Bool
    public var scale: Double
    public var offset: Double
    /// Raw values the ECU sends for "signal not available". F40D answers 0xFF (= 255 kph) while the car is
    /// parked and climatising (car test 2026-12-16), which ended charge sessions and added phantom miles.
    public var invalidRaw: [UInt64]?

    public init(byteOffset: Int = 0, length: Int, signed: Bool = false, scale: Double = 1, offset: Double = 0,
                invalidRaw: [UInt64]? = nil) {
        self.byteOffset = byteOffset
        self.length = length
        self.signed = signed
        self.scale = scale
        self.offset = offset
        self.invalidRaw = invalidRaw
    }

    private func raw(_ payload: [UInt8]) -> UInt64? {
        guard length > 0, length <= 8, byteOffset >= 0, payload.count >= byteOffset + length else { return nil }
        var raw: UInt64 = 0
        for b in payload[byteOffset..<(byteOffset + length)] { raw = (raw << 8) | UInt64(b) }
        return raw
    }

    /// The ECU answered, but with its "not available" marker.
    public func isNotAvailable(_ payload: [UInt8]) -> Bool {
        guard let invalidRaw, let r = raw(payload) else { return false }
        return invalidRaw.contains(r)
    }

    /// nil if the reply is too short or carries the "not available" marker.
    public func decode(_ payload: [UInt8]) -> Double? {
        guard let raw = raw(payload), !(invalidRaw?.contains(raw) ?? false) else { return nil }
        let value: Double
        if signed {
            let bits = UInt64(length * 8)
            let signBit: UInt64 = 1 << (bits - 1)
            value = raw & signBit != 0 ? Double(Int64(bitPattern: raw | ~((signBit << 1) &- 1))) : Double(raw)
        } else {
            value = Double(raw)
        }
        return value * scale + offset
    }
}

public struct PIDDefinition: Codable, Hashable, Sendable, Identifiable {
    public var id: String { "\(ecu)-\(did)" }
    public var field: TelemetryField
    /// Key into `PIDCatalog.ecus`.
    public var ecu: String
    /// 2-byte UDS data identifier, hex ("1E3B").
    public var did: String
    public var decoder: DIDDecoder
    public var pollHz: Double
    /// false until checked against the car's own display. UI should flag unverified values.
    public var verified: Bool
    /// Disabled entries are kept for reference but never polled.
    public var enabled: Bool
    public var source: String
    public var notes: String?
    /// Expected reply frames (ELM/STN response-count suffix, e.g. "221E3B1"). The adapter returns as soon as
    /// that many frames arrive instead of waiting out ATST. Set only where the reply length is known
    /// from a car log: too low truncates a multi-frame reply. nil = wait for the timeout.
    public var responses: Int? = nil
}

public struct PIDCatalog: Codable, Sendable {
    public var version: Int
    public var vehicle: String
    public var ecus: [String: ECUAddress]
    public var pids: [PIDDefinition]

    public init(version: Int, vehicle: String, ecus: [String: ECUAddress], pids: [PIDDefinition]) {
        self.version = version
        self.vehicle = vehicle
        self.ecus = ecus
        self.pids = pids
    }

    public var enabledPIDs: [PIDDefinition] { pids.filter(\.enabled) }

    public static func load(from data: Data) throws -> PIDCatalog {
        try JSONDecoder().decode(PIDCatalog.self, from: data)
    }

    /// Catalog shipped in the bundle. Can be overridden by a user copy in Documents later.
    public static func bundledMEB() throws -> PIDCatalog {
        guard let url = Bundle.module.url(forResource: "meb_catalog", withExtension: "json") else {
            throw CocoaError(.fileNoSuchFile)
        }
        return try load(from: Data(contentsOf: url))
    }
}
