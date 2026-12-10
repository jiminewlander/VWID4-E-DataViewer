import Charts
import SwiftUI
import ID4Core

struct EnergyView: View {
    @Environment(AppModel.self) private var model
    @State private var window: Double = 30

    var body: some View {
        let e = model.energy
        let series = e.series(miles: window)
        let avg = e.rollingWhPerMi(miles: window)
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xl) {
                ScreenHeader("Energy")

                Picker("Window", selection: $window) {
                    Text("10 mi").tag(10.0)
                    Text("30 mi").tag(30.0)
                    Text("100 mi").tag(100.0)
                }
                .pickerStyle(.segmented)

                // Hero: average over the window, then the graph.
                VStack(alignment: .leading, spacing: DS.Space.m) {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: DS.Space.xs) {
                            Text("Average · last \(Fmt.num(window)) mi").dsLabel()
                            Numeral(value: Fmt.num(avg), unit: "Wh/mi", font: DS.Typo.display)
                        }
                        Spacer()
                    }

                    if series.isEmpty {
                        Text("Drive a bit: the graph fills in every 0.1 mi.")
                            .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                            .frame(maxWidth: .infinity, minHeight: 180)
                    } else {
                        Chart {
                            ForEach(series) { p in
                                AreaMark(x: .value("mi ago", -p.distanceAgoMi), y: .value("Wh/mi", p.whPerMi))
                                    .foregroundStyle(Palette.consume.opacity(0.06))
                                LineMark(x: .value("mi ago", -p.distanceAgoMi), y: .value("Wh/mi", p.whPerMi))
                                    .foregroundStyle(Palette.consume)
                                    .lineStyle(StrokeStyle(lineWidth: DS.Stroke.chartLine, lineJoin: .round))
                            }
                            if let avg {
                                RuleMark(y: .value("avg", avg))
                                    .foregroundStyle(Palette.accent)
                                    .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                            }
                        }
                        .chartXScale(domain: -window...0)
                        .chartXAxis {
                            AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                                AxisValueLabel().font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                            }
                        }
                        .chartYAxis {
                            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Palette.hairline)
                                AxisValueLabel().font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                            }
                        }
                        .frame(height: 180)
                    }
                }

                Hairline()

                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("Projected range").dsLabel()
                        Numeral(value: Fmt.num(e.projectedRangeMi(windowMi: window)), unit: "mi",
                                font: DS.Typo.large, color: Palette.accent)
                    }
                    Spacer()
                    Text("\(Fmt.num(e.remainingKWh, 1)) kWh left\nat \(Fmt.num(window)) mi avg")
                        .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                        .multilineTextAlignment(.trailing).monospacedDigit()
                }

                Hairline()

                VStack(alignment: .leading, spacing: DS.Space.l) {
                    Text("This drive · \(Fmt.num(e.driveEnergyKWh, 1)) kWh").dsLabel()
                    SplitRow(label: "Driving + other", kwh: max(0, e.driveEnergyKWh - e.driveHvacKWh),
                             total: e.driveEnergyKWh, color: Palette.consume)
                    SplitRow(label: "Climate (PTC heat / AC)", kwh: e.driveHvacKWh,
                             total: e.driveEnergyKWh, color: Palette.accent)
                }
            }
            .padding(DS.Space.screen)
        }
        .background(Palette.bg)
    }
}

private struct SplitRow: View {
    let label: String
    let kwh: Double
    let total: Double
    let color: Color

    var body: some View {
        let pct = total > 0 ? kwh / total : 0
        VStack(alignment: .leading, spacing: DS.Space.s) {
            HStack {
                Text(label).foregroundStyle(Palette.primary)
                Spacer()
                Text("\(Fmt.num(kwh, 1)) kWh · \(Fmt.num(pct * 100))%")
                    .foregroundStyle(Palette.secondary).monospacedDigit()
            }
            .font(DS.Typo.body)
            ThinBar(fraction: pct, color: color)
        }
    }
}
