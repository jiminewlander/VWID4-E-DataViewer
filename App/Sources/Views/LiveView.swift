import SwiftUI
import ID4Core

struct LiveView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.latest
        let e = model.energy
        let kw = s.packPowerKW
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xl) {
                ScreenHeader(title: "Live") {
                    StatusPill(state: model.connection, isMock: model.useMock)
                }

                if !model.useMock, !model.isStreaming {
                    ConnectionHint(state: model.connection)
                }

                if let alert = model.voltageAlert {
                    Label(alert, systemImage: "bolt.trianglebadge.exclamationmark")
                        .font(DS.Typo.caption).foregroundStyle(Palette.warn)
                }

                // Hero: the one big number.
                // Charging flips the sign so it matches the Charge tab: + = into the pack. Driving keeps
                // + = drawn from the pack (regen negative), like Tesla's power meter.
                let charging = model.activeCharge != nil
                let shownKW = charging ? kw.map { -$0 } : kw
                VStack(alignment: .leading, spacing: DS.Space.s) {
                    Text(charging ? ((kw ?? 0) < 0 ? "Charging" : "Parked · from pack")
                         : (kw ?? 0) < 0 ? "Regen" : "Power").dsLabel()
                    Numeral(value: Fmt.kw(shownKW, signed: true), unit: "kW", font: DS.Typo.hero,
                            color: (kw ?? 0) < 0 ? Palette.regen : Palette.consume)
                    PowerBar(kw: kw ?? 0)
                    if charging {
                        Text((kw ?? 0) < 0 ? "Into the pack · see Charge tab" : "Drawn from the pack while plugged in")
                            .font(DS.Typo.body).foregroundStyle(Palette.secondary)
                    } else {
                        Text("\(Fmt.whmi(e.instantWhPerMi)) · \(Fmt.mph(fromKph: s[.speedKph]))")
                            .font(DS.Typo.body).foregroundStyle(Palette.secondary).monospacedDigit()
                    }
                }

                // Primary trio.
                HStack(alignment: .top, spacing: DS.Space.l) {
                    Metric(title: "Battery", value: s[.socPercent].map { Fmt.num($0) } ?? Fmt.dash, unit: "%",
                           detail: e.remainingKWh.map { "\(Fmt.num($0, 1)) kWh" },
                           color: Palette.soc(s[.socPercent]))
                    Metric(title: "Range", value: Fmt.num(e.projectedRangeMi()), unit: "mi",
                           detail: "30 mi avg", color: Palette.accent)
                    Metric(title: "Wh/mi", value: Fmt.num(e.rollingWhPerMi(miles: 30) ?? e.driveWhPerMi),
                           detail: "last 30 mi")
                }

                Hairline()

                LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                          alignment: .leading, spacing: DS.Space.xl) {
                    Metric(title: "HV pack", value: s[.packVoltage].map { Fmt.num($0) } ?? Fmt.dash, unit: "V",
                           detail: s[.packCurrent].map { Fmt.num($0) + " A" })
                    Metric(title: "Pack temp", value: Fmt.tempF(fromC: s[.packTempMaxC]),
                           detail: "min \(Fmt.tempF(fromC: s[.packTempMinC]))")
                    Metric(title: "Climate", value: HVACSplit(s).map { Fmt.num($0.cabinKW, 1) } ?? Fmt.dash, unit: "kW",
                           detail: hvacWhPerMi(e).map { "\(Fmt.num($0)) Wh/mi" })
                    Metric(title: "Outside", value: Fmt.tempF(fromC: s[.outsideTempC]),
                           detail: "car sensor")
                }

                Hairline()

                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("This drive").dsLabel()
                        Text("\(Fmt.miles(e.driveDistanceMi, 1)) · \(Fmt.num(e.driveEnergyKWh, 1)) kWh")
                            .font(DS.Typo.body).foregroundStyle(Palette.secondary).monospacedDigit()
                    }
                    Spacer()
                    Numeral(value: Fmt.num(e.driveWhPerMi), unit: "Wh/mi")
                }

                if !model.useMock {
                    Text("Values come from unverified community DIDs. Cross-check against the car's display.")
                        .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                }
            }
            .padding(DS.Space.screen)
        }
        .background(Palette.bg)
    }

    private func hvacWhPerMi(_ e: EnergyModel) -> Double? {
        guard e.driveDistanceMi > 0.2 else { return nil }
        return e.driveHvacKWh * 1000 / e.driveDistanceMi
    }
}

/// Thin bidirectional bar: regen grows left of the tick, drive grows right.
struct PowerBar: View {
    let kw: Double
    let regenMax = 60.0, driveMax = 150.0

    var body: some View {
        GeometryReader { g in
            let w = g.size.width
            let zero = w * regenMax / (regenMax + driveMax)
            let clamped = min(max(kw, -regenMax), driveMax)
            let len = abs(clamped) / (regenMax + driveMax) * w
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.hairline).frame(height: DS.Stroke.bar)
                Capsule().fill(clamped < 0 ? Palette.regen : Palette.consume)
                    .frame(width: len, height: DS.Stroke.bar)
                    .offset(x: clamped < 0 ? zero - len : zero)
                Rectangle().fill(Palette.tertiary).frame(width: 1, height: 12).offset(x: zero - 0.5)
            }
            .frame(maxHeight: .infinity)
            .animation(.easeOut(duration: 0.2), value: clamped)
        }
        .frame(height: 12)
        .accessibilityLabel("Power \(Int(kw)) kilowatts")
    }
}

struct StatusPill: View {
    let state: ConnectionState
    let isMock: Bool

    var body: some View {
        HStack(spacing: DS.Space.s) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(isMock ? "Mock data" : state.label).lineLimit(1)
        }
        .font(DS.Typo.caption)
        .foregroundStyle(Palette.secondary)
    }

    private var color: Color {
        switch state {
        case .streaming: Palette.accent
        case .failed: Palette.warn
        case .waiting: Palette.secondary
        default: Palette.tertiary
        }
    }
}

/// One calm line under the header while not streaming. Values below are the last ones seen.
struct ConnectionHint: View {
    let state: ConnectionState

    var body: some View {
        Text(text)
            .font(DS.Typo.caption)
            .foregroundStyle(isError ? Palette.warn : Palette.tertiary)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var isError: Bool { if case .failed = state { return true }; return false }

    private var text: String {
        switch state {
        case .failed(let why): "\(why). Showing last values."
        case .idle: "Not connected. Showing last values."
        default: "Reconnects on its own when the CX is in range and the car is on. Showing last values."
        }
    }
}
