import ActivityKit
import SwiftUI

/// Shared between the app (starts/updates the activity) and the ID4Widgets extension (renders it).
/// Keep this file dependency-free: the extension does not link ID4Core.
struct DriveActivityAttributes: ActivityAttributes {
    /// Everything that changes during a drive. Values are pre-rounded by the app so
    /// equal-looking states compare equal and don't burn updates.
    struct ContentState: Codable, Hashable {
        var socPercent: Double?
        /// Rolling 30 mi Wh/mi (falls back to drive average).
        var whPerMi: Double?
        var rangeMi: Double?
        /// Only set while a trip is being tracked.
        var arrivalSoCPercent: Double?
        var tripRemainingMi: Double?
        var connected: Bool
        var isMock: Bool
        /// true while TripEstimator is the uncalibrated placeholder.
        var placeholderModel: Bool

        var hasTrip: Bool { arrivalSoCPercent != nil }
    }

    var vehicleName: String
}

/// Colours + formatting for the activity views. Duplicated from the app Theme on purpose
/// so the extension stays tiny.
enum ActivityPalette {
    static let bg = Color(red: 0x0E / 255, green: 0x11 / 255, blue: 0x16 / 255)
    static let text = Color(red: 0xE8 / 255, green: 0xEC / 255, blue: 0xF2 / 255)
    static let muted = Color(red: 0x9A / 255, green: 0xA4 / 255, blue: 0xB2 / 255)
    static let drive = Color(red: 1, green: 0xB0 / 255, blue: 0x4A / 255)
    static let accent = Color(red: 0x5A / 255, green: 0xB0 / 255, blue: 1)
    static let warn = Color(red: 1, green: 0x7A / 255, blue: 0x6B / 255)

    static func socColor(_ soc: Double?) -> Color {
        guard let soc else { return muted }
        return soc < 10 ? warn : accent
    }
}

enum ActivityFmt {
    static let dash = "–"
    static func int(_ v: Double?) -> String {
        guard let v, v.isFinite else { return dash }
        return String(Int(v.rounded()))
    }
    static func pct(_ v: Double?) -> String { v.map { int(max($0, 0)) + "%" } ?? dash }
    static func whmi(_ v: Double?) -> String { int(v) }
    static func miles(_ v: Double?) -> String { v.map { int($0) + " mi" } ?? dash }
}
