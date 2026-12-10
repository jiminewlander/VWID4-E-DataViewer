import SwiftUI
import ID4Core

/// Short alias for the palette in view code. Edit values in Shared/DesignTokens.swift.
typealias Palette = DS.Palette

/// User-selectable appearance. Default follows the system (dark at night, light by day).
/// Also settable at launch: `-appearance dark|light|system` (used by CI screenshots).
enum Appearance: String, CaseIterable, Identifiable {
    case system, dark, light
    var id: String { rawValue }
    var label: String { rawValue.capitalized }
    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .dark: .dark
        case .light: .light
        }
    }
}

/// Flat surface, no border. Separation comes from spacing and a slightly lifted fill.
struct Card<Content: View>: View {
    var padding: CGFloat = DS.Space.l
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Palette.surface, in: RoundedRectangle(cornerRadius: DS.Radius.card, style: .continuous))
    }
}

/// Screen title row: quiet, left aligned, optional trailing accessory.
struct ScreenHeader<Trailing: View>: View {
    let title: String
    @ViewBuilder var trailing: Trailing
    var body: some View {
        HStack(alignment: .center) {
            Text(title).font(DS.Typo.screenTitle).foregroundStyle(Palette.primary)
            Spacer()
            trailing
        }
        .padding(.bottom, DS.Space.xs)
    }
}

extension ScreenHeader where Trailing == EmptyView {
    init(_ title: String) { self.init(title: title) { EmptyView() } }
}

/// Big number + small unit on a shared baseline.
struct Numeral: View {
    let value: String
    var unit: String? = nil
    var font: Font = DS.Typo.value
    var color: Color = Palette.primary
    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: DS.Space.xs) {
            Text(value).font(font).monospacedDigit().foregroundStyle(color)
                .lineLimit(1).minimumScaleFactor(0.6)
            if let unit { Text(unit).font(DS.Typo.unit).foregroundStyle(Palette.secondary) }
        }
    }
}

/// Label over a light numeral, no card chrome. Lay several out in a grid.
struct Metric: View {
    let title: String
    let value: String
    var unit: String? = nil
    var detail: String? = nil
    var color: Color = Palette.primary
    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text(title).dsLabel()
            Numeral(value: value, unit: unit, color: color)
            if let detail {
                Text(detail).font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// Full-width 1pt rule in the hairline colour.
struct Hairline: View {
    var body: some View { Rectangle().fill(Palette.hairline).frame(height: 1) }
}

/// Thin capsule progress bar (replaces the default ProgressView look).
struct ThinBar: View {
    let fraction: Double
    var color: Color = Palette.primary
    var body: some View {
        GeometryReader { g in
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.hairline)
                Capsule().fill(color).frame(width: g.size.width * min(max(fraction, 0), 1))
            }
        }
        .frame(height: DS.Stroke.bar)
    }
}

/// Uppercase pill for status flags (MOCK, UNVERIFIED, PLACEHOLDER MODEL).
struct Flag: View {
    let text: String
    var color: Color = Palette.secondary
    init(_ text: String, color: Color = Palette.secondary) { self.text = text; self.color = color }
    var body: some View {
        Text(text)
            .font(DS.Typo.label).tracking(DS.Typo.labelTracking).textCase(.uppercase)
            .foregroundStyle(color)
            .padding(.horizontal, DS.Space.s).padding(.vertical, DS.Space.xxs + 1)
            .overlay(Capsule().stroke(color.opacity(0.5), lineWidth: 1))
    }
}

/// Display formatting. US units only for v1: °F, mph, Wh/mi.
enum Fmt {
    static let dash = "–"
    static func num(_ v: Double?, _ digits: Int = 0) -> String {
        guard let v, v.isFinite else { return dash }
        return v.formatted(.number.precision(.fractionLength(digits)))
    }
    static func tempF(fromC c: Double?) -> String { c.map { num(Units.cToF($0)) + "°F" } ?? dash }
    static func mph(fromKph k: Double?) -> String { k.map { num($0 / Units.kmPerMile) + " mph" } ?? dash }
    static func whmi(_ v: Double?) -> String { v.map { num($0) + " Wh/mi" } ?? dash }
    static func miles(_ v: Double?, _ digits: Int = 0) -> String { v.map { num($0, digits) + " mi" } ?? dash }
    static func kw(_ v: Double?, signed: Bool = false) -> String {
        guard let v else { return dash }
        return (signed && v > 0 ? "+" : "") + num(v, 1)
    }
}
