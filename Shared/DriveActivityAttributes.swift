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

/// Live Activity colours: thin aliases over the shared design tokens (Shared/DesignTokens.swift),
/// so the Lock Screen / CarPlay tile matches the app.
enum ActivityPalette {
    static let bg = DS.Palette.bg
    static let text = DS.Palette.primary
    static let muted = DS.Palette.secondary
    static let drive = DS.Palette.consume
    static let accent = DS.Palette.accent
    static let warn = DS.Palette.warn

    static func socColor(_ soc: Double?) -> Color { DS.Palette.soc(soc) }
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
