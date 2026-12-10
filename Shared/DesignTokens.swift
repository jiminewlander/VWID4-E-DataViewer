import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Design tokens: the ONE place to tweak colours, type and spacing.
/// Compiled into both the app and the ID4Widgets extension, so the Live Activity matches the app.
///
/// Look: restrained, instrument-cluster style. Near-black / near-white surfaces that follow
/// system appearance, three grey text tiers, a single accent, big thin numerals, lots of air.
/// Rules of thumb:
///  - Consumption / normal values are plain `primary` text. Colour is information, not decoration.
///  - `accent` = range, regen, selection, "good". The only hue on screen in normal driving.
///  - `warn` is reserved for problems (low SoC, errors, unverified data). If it's on screen, it matters.
enum DS {
    // MARK: Colour (each is light / dark)
    enum Palette {
        static let bg        = Color.adaptive(light: 0xF2F2F4, dark: 0x000000)
        static let surface   = Color.adaptive(light: 0xFFFFFF, dark: 0x141416)
        static let hairline  = Color.adaptive(light: 0xDEDEE2, dark: 0x2A2A2E)
        static let primary   = Color.adaptive(light: 0x111113, dark: 0xF5F5F7)
        static let secondary = Color.adaptive(light: 0x6E6E74, dark: 0x9C9CA3)
        static let tertiary  = Color.adaptive(light: 0xA8A8AE, dark: 0x5E5E64)
        static let accent    = Color.adaptive(light: 0x2C6BED, dark: 0x4D8DFF)
        static let warn      = Color.adaptive(light: 0xD83A2E, dark: 0xFF5A4F)

        /// Drive power / Wh/mi: deliberately uncoloured.
        static let consume = primary
        /// Regen (negative power).
        static let regen = accent

        static func soc(_ percent: Double?) -> Color {
            guard let percent else { return tertiary }
            return percent < 10 ? warn : primary
        }
    }

    // MARK: Type
    /// Numerals use thin/light SF with tabular digits so values don't jitter while updating.
    enum Typo {
        static let hero    = Font.system(size: 88, weight: .thin)     // the one number per screen
        static let display = Font.system(size: 56, weight: .thin)
        static let large   = Font.system(size: 34, weight: .light)
        static let value   = Font.system(size: 26, weight: .light)
        static let body    = Font.system(size: 15, weight: .regular)
        static let unit    = Font.system(size: 17, weight: .light)
        static let label   = Font.system(size: 11, weight: .medium)   // UPPERCASE + tracking
        static let caption = Font.system(size: 12, weight: .regular)
        static let screenTitle = Font.system(size: 28, weight: .semibold)

        static let labelTracking: CGFloat = 1.2
    }

    // MARK: Spacing / shape
    enum Space {
        static let xxs: CGFloat = 2
        static let xs: CGFloat = 4
        static let s: CGFloat = 8
        static let m: CGFloat = 12
        static let l: CGFloat = 16
        static let xl: CGFloat = 24
        static let xxl: CGFloat = 40
        /// Screen edge inset.
        static let screen: CGFloat = 20
    }

    enum Radius {
        static let card: CGFloat = 16
        static let control: CGFloat = 10
    }

    enum Stroke {
        static let bar: CGFloat = 4        // power / progress bars: thin
        static let chartLine: CGFloat = 1.5
    }
}

extension Color {
    init(hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }

    /// Resolves per light/dark trait at render time (works in the app and in Live Activities).
    static func adaptive(light: UInt32, dark: UInt32) -> Color {
        #if canImport(UIKit)
        return Color(UIColor { traits in
            UIColor(Color(hex: traits.userInterfaceStyle == .dark ? dark : light))
        })
        #else
        return Color(hex: dark)
        #endif
    }
}

extension Text {
    /// Small uppercase tracked label ("STATE OF CHARGE").
    func dsLabel() -> some View {
        self.font(DS.Typo.label)
            .tracking(DS.Typo.labelTracking)
            .textCase(.uppercase)
            .foregroundStyle(DS.Palette.secondary)
    }
}
