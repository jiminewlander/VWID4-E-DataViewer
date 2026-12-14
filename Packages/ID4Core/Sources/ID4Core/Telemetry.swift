import Foundation

/// Signals the app understands. Catalog entries map a DID onto one of these.
public enum TelemetryField: String, Codable, CaseIterable, Sendable {
    case socPercent          // displayed / BMS SoC, %
    case packVoltage         // HV pack, V
    case packCurrent         // HV pack, A. Positive = discharge (drive), negative = charge/regen
    case packTempMinC
    case packTempMaxC
    case hvacPowerKW         // climate compressor + PTC heater, kW
    case outsideTempC
    case speedKph
    case odometerKm
    case lowVoltageBattery   // 12 V, V
    // Catalog v3 candidates (logged raw for now, not used by the energy model yet)
    case cellVoltMaxV        // highest cell, V
    case cellVoltMinV        // lowest cell, V
    case batteryHeaterA      // HV battery PTC heater current, A (battery heater only, not cabin)
    case hvAuxCurrentA       // HV auxiliary current, A (x pack V should match hvacPowerKW)
    case cabinTempC          // interior temperature, degC
    case compressorKW        // A/C compressor electrical power, kW
    case ptcAirRaw           // cabin PTC air heater, raw byte 0 (scale unknown; full reply is in the session log)
    case energyContentKWh    // HV energy content right now, kWh
    case usableCapacityKWh   // BMS-reported max energy content, kWh (SoH = this / 77 nominal)
}

/// One merged snapshot. Fields are optional because each DID polls at its own rate.
public struct TelemetrySample: Sendable, Equatable {
    public var timestamp: Date
    public var values: [TelemetryField: Double]

    public init(timestamp: Date = Date(), values: [TelemetryField: Double] = [:]) {
        self.timestamp = timestamp
        self.values = values
    }

    public subscript(_ f: TelemetryField) -> Double? {
        get { values[f] }
        set { values[f] = newValue }
    }

    /// Pack power in kW. Positive = consuming.
    public var packPowerKW: Double? {
        guard let v = self[.packVoltage], let a = self[.packCurrent] else { return nil }
        return v * a / 1000
    }

    /// Merge newer values on top of this snapshot.
    public func merging(_ other: TelemetrySample) -> TelemetrySample {
        TelemetrySample(timestamp: max(timestamp, other.timestamp),
                        values: values.merging(other.values) { _, new in new })
    }
}

public enum ConnectionState: Equatable, Sendable {
    case idle
    case scanning
    case connecting(name: String)
    case initializing
    case streaming(name: String)
    /// Not connected, but retrying on its own (adapter out of range, car asleep). Not an error.
    case waiting(String)
    case failed(String)

    public var label: String {
        switch self {
        case .idle: "Idle"
        case .scanning: "Scanning"
        case .connecting(let n): "Connecting to \(n)"
        case .initializing: "Initializing adapter"
        case .streaming(let n): n
        case .waiting(let why): why
        case .failed(let e): "Error: \(e)"
        }
    }
}

/// Anything that can feed telemetry: the OBDLink CX, the mock, or a log replay later.
public protocol VehicleDataSource: AnyObject, Sendable {
    var name: String { get }
    /// Emits partial samples as values arrive. Consumers merge them.
    func samples() -> AsyncStream<TelemetrySample>
    func connectionStates() -> AsyncStream<ConnectionState>
    func start() async
    func stop() async
}
