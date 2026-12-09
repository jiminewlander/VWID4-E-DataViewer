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
            VStack(alignment: .leading, spacing: 12) {
                Text("Energy").font(.largeTitle.bold())

                Picker("Window", selection: $window) {
                    Text("10 mi").tag(10.0)
                    Text("30 mi").tag(30.0)
                    Text("100 mi").tag(100.0)
                }
                .pickerStyle(.segmented)

                Card(radius: 18) {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Wh/mi over distance")
                            Spacer()
                            Text("avg \(Fmt.whmi(avg))")
                        }
                        .font(.caption).foregroundStyle(Theme.muted)

                        if series.isEmpty {
                            Text("Drive a bit: the graph fills in every 0.1 mi.")
                                .font(.footnote).foregroundStyle(Theme.muted)
                                .frame(maxWidth: .infinity, minHeight: 170)
                        } else {
                            Chart {
                                ForEach(series) { p in
                                    AreaMark(x: .value("mi ago", -p.distanceAgoMi), y: .value("Wh/mi", p.whPerMi))
                                        .foregroundStyle(Theme.drive.opacity(0.12))
                                    LineMark(x: .value("mi ago", -p.distanceAgoMi), y: .value("Wh/mi", p.whPerMi))
                                        .foregroundStyle(Theme.drive)
                                        .lineStyle(StrokeStyle(lineWidth: 2.5, lineJoin: .round))
                                }
                                if let avg {
                                    RuleMark(y: .value("avg", avg))
                                        .foregroundStyle(Theme.accent)
                                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                                }
                            }
                            .chartXScale(domain: -window...0)
                            .chartXAxisLabel("mi")
                            .frame(height: 170)
                        }
                    }
                }

                Card(radius: 18) {
                    HStack {
                        VStack(alignment: .leading) {
                            Text("Projected range").font(.caption).foregroundStyle(Theme.muted)
                            Text(Fmt.miles(e.projectedRangeMi(windowMi: window)))
                                .font(.system(size: 40, weight: .bold)).foregroundStyle(Theme.accent).monospacedDigit()
                        }
                        Spacer()
                        Text("\(Fmt.num(e.remainingKWh, 1)) kWh left\nat \(Fmt.num(window)) mi avg")
                            .font(.caption).foregroundStyle(Theme.muted).multilineTextAlignment(.trailing)
                    }
                }

                Card(radius: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Where the energy went (this drive, \(Fmt.num(e.driveEnergyKWh, 1)) kWh)")
                            .font(.caption).foregroundStyle(Theme.muted)
                        SplitRow(label: "Driving + other", kwh: max(0, e.driveEnergyKWh - e.driveHvacKWh),
                                 total: e.driveEnergyKWh, color: Theme.drive)
                        SplitRow(label: "Climate (PTC heat / AC)", kwh: e.driveHvacKWh,
                                 total: e.driveEnergyKWh, color: Theme.accent)
                    }
                }
            }
            .padding(16)
        }
        .background(Theme.bg)
    }
}

private struct SplitRow: View {
    let label: String
    let kwh: Double
    let total: Double
    let color: Color

    var body: some View {
        let pct = total > 0 ? kwh / total : 0
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                Spacer()
                Text("\(Fmt.num(kwh, 1)) kWh · \(Fmt.num(pct * 100))%").foregroundStyle(Theme.muted)
            }
            .font(.subheadline)
            ProgressView(value: min(max(pct, 0), 1)).tint(color)
        }
    }
}
