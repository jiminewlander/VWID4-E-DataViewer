import Foundation

/// CSV layout for drive logs. Stable column order; empty cell = no reading yet.
public enum DriveCSV {
    public static let fields: [TelemetryField] = TelemetryField.allCases

    public static var header: String {
        (["timestamp_iso8601"] + fields.map(\.rawValue) + ["packPowerKW"]).joined(separator: ",")
    }

    private static let iso = Date.ISO8601FormatStyle(includingFractionalSeconds: true)

    public static func row(_ s: TelemetrySample) -> String {
        func fmt(_ v: Double?) -> String { v.map { String(format: "%.3f", $0) } ?? "" }
        return ([s.timestamp.formatted(iso)] + fields.map { fmt(s[$0]) } + [fmt(s.packPowerKW)])
            .joined(separator: ",")
    }
}
