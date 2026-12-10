import SwiftUI
import ID4Core

struct LiveView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.latest
        let e = model.energy
        ScrollView {
            VStack(spacing: 12) {
                HStack {
                    Text("Live").font(.largeTitle.bold())
                    Spacer()
                    StatusPill(state: model.connection, isMock: model.useMock)
                }

                Card(radius: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Pack power").font(.subheadline).foregroundStyle(Theme.muted)
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(Fmt.kw(s.packPowerKW, signed: true))
                                .font(.system(size: 56, weight: .bold)).monospacedDigit()
                                .foregroundStyle((s.packPowerKW ?? 0) < 0 ? Theme.accent : Theme.drive)
                            Text("kW").font(.title3).foregroundStyle(Theme.muted)
                        }
                        PowerBar(kw: s.packPowerKW ?? 0)
                        Text("Instant \(Fmt.whmi(e.instantWhPerMi)) · \(Fmt.mph(fromKph: s[.speedKph]))")
                            .font(.subheadline).foregroundStyle(Theme.text.opacity(0.8))
                    }
                }

                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 10) {
                    Metric(title: "State of charge", value: s[.socPercent].map { Fmt.num($0) + "%" } ?? Fmt.dash,
                           detail: e.remainingKWh.map { "\(Fmt.num($0, 1)) of \(Fmt.num(model.usableKWh)) kWh" })
                    Metric(title: "Est. range", value: Fmt.miles(e.projectedRangeMi()),
                           detail: "at \(Fmt.whmi(e.rollingWhPerMi(miles: 30) ?? e.driveWhPerMi)) (30 mi)",
                           color: Theme.accent)
                    Metric(title: "HV pack", value: s[.packVoltage].map { Fmt.num($0) + " V" } ?? Fmt.dash,
                           detail: s[.packCurrent].map { Fmt.num($0) + " A" })
                    Metric(title: "Pack temp", value: Fmt.tempF(fromC: s[.packTempMaxC]),
                           detail: "min \(Fmt.tempF(fromC: s[.packTempMinC]))")
                    Metric(title: "Climate", value: s[.hvacPowerKW].map { Fmt.num($0, 1) + " kW" } ?? Fmt.dash,
                           detail: hvacWhPerMi(e).map { "\(Fmt.num($0)) Wh/mi" })
                    Metric(title: "Outside", value: Fmt.tempF(fromC: s[.outsideTempC]),
                           detail: "Wind: weather API (todo)")
                }

                Card {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("This drive").font(.caption).foregroundStyle(Theme.muted)
                            Text("\(Fmt.miles(e.driveDistanceMi, 1)) · \(Fmt.num(e.driveEnergyKWh, 1)) kWh")
                                .font(.headline).monospacedDigit()
                        }
                        Spacer()
                        Text(Fmt.whmi(e.driveWhPerMi)).font(.title3.bold()).monospacedDigit()
                    }
                }

                if !model.useMock {
                    Text("Values come from unverified community DIDs. Cross-check against the car's display.")
                        .font(.caption2).foregroundStyle(Theme.muted)
                }
            }
            .padding(16)
        }
        .background(Theme.bg)
    }

    private func hvacWhPerMi(_ e: EnergyModel) -> Double? {
        guard e.driveDistanceMi > 0.2 else { return nil }
        return e.driveHvacKWh * 1000 / e.driveDistanceMi
    }
}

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
                Capsule().fill(Theme.stroke).frame(height: 8)
                Capsule().fill(clamped < 0 ? Theme.accent : Theme.drive)
                    .frame(width: len, height: 8)
                    .offset(x: clamped < 0 ? zero - len : zero)
                Rectangle().fill(Theme.muted).frame(width: 2, height: 18).offset(x: zero - 1)
            }
            .frame(maxHeight: .infinity)
            .animation(.easeOut(duration: 0.2), value: clamped)
        }
        .frame(height: 18)
        .accessibilityLabel("Power \(Int(kw)) kilowatts")
    }
}

struct StatusPill: View {
    let state: ConnectionState
    let isMock: Bool

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(isMock ? "Mock data" : state.label).lineLimit(1)
        }
        .font(.caption)
        .foregroundStyle(Theme.muted)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(Theme.card, in: Capsule())
        .overlay(Capsule().stroke(Theme.stroke))
    }

    private var color: Color {
        switch state {
        case .streaming: Theme.accent
        case .failed: Theme.warn
        default: Theme.muted
        }
    }
}
