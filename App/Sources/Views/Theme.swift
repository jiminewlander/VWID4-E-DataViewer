import SwiftUI
import ID4Core

enum Theme {
    static let bg = Color(hex: 0x0E1116)
    static let card = Color(hex: 0x171B22)
    static let stroke = Color(hex: 0x252B35)
    static let text = Color(hex: 0xE8ECF2)
    static let muted = Color(hex: 0x9AA4B2)
    static let drive = Color(hex: 0xFFB04A)    // consumption
    static let accent = Color(hex: 0x5AB0FF)   // range / regen / selection
    static let warn = Color(hex: 0xFF7A6B)
}

extension Color {
    init(hex: UInt32) {
        self.init(red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255, blue: Double(hex & 0xFF) / 255)
    }
}

struct Card<Content: View>: View {
    var radius: CGFloat = 14
    @ViewBuilder var content: Content
    var body: some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.card, in: RoundedRectangle(cornerRadius: radius))
            .overlay(RoundedRectangle(cornerRadius: radius).stroke(Theme.stroke))
    }
}

struct Metric: View {
    let title: String
    let value: String
    var detail: String? = nil
    var color: Color = Theme.text
    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: 4) {
                Text(title).font(.caption).foregroundStyle(Theme.muted)
                Text(value).font(.system(size: 24, weight: .bold)).foregroundStyle(color).monospacedDigit()
                if let detail { Text(detail).font(.caption).foregroundStyle(Theme.muted) }
            }
        }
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
