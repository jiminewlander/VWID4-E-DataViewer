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

/// One row per drive from the DriveBook, for the shareable history export (Excel / pandas).
/// Imperial units to match the app, plus km/°C raw values where the car reports them.
public enum DriveHistoryCSV {
    public static let header = [
        "start_iso8601", "end_iso8601", "duration_min", "distance_mi", "energy_kwh", "wh_per_mi",
        "hvac_kwh", "start_soc_pct", "end_soc_pct", "start_odometer_km", "end_odometer_km",
        "min_outside_temp_f", "max_outside_temp_f", "in_progress",
    ].joined(separator: ",")

    private static let iso = Date.ISO8601FormatStyle()

    public static func row(_ d: DriveSummary, inProgress: Bool = false) -> String {
        func f(_ v: Double?, _ digits: Int) -> String { v.map { String(format: "%.\(digits)f", $0) } ?? "" }
        return [
            d.start.formatted(iso), d.end.formatted(iso), f(d.duration / 60, 1), f(d.distanceMi, 2),
            f(d.energyKWh, 3), f(d.whPerMi, 0), f(d.hvacKWh, 3), f(d.startSoC, 1), f(d.endSoC, 1),
            f(d.startOdometerKm, 0), f(d.endOdometerKm, 0),
            f(d.minOutsideTempC.map(Units.cToF), 1), f(d.maxOutsideTempC.map(Units.cToF), 1),
            inProgress ? "1" : "0",
        ].joined(separator: ",")
    }

    /// Oldest first, so a spreadsheet reads top to bottom in time order. Includes the drive in progress.
    public static func document(_ book: DriveBook) -> String {
        var rows = book.drives.reversed().map { row($0) }
        if let c = book.current, c.distanceMi >= DriveBook.minDriveMi { rows.append(row(c, inProgress: true)) }
        return ([header] + rows).joined(separator: "\n") + "\n"
    }
}
