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
        // Until enough history exists, label and scale to what we have (honest, and the line isn't a dot).
        let have = e.availableMi(window: window)
        let shown = have < window ? max(have, 0.5) : window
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
                            Text(have < window ? "Average · last \(Fmt.num(have, have < 10 ? 1 : 0)) of \(Fmt.num(window)) mi"
                                              : "Average · last \(Fmt.num(window)) mi").dsLabel()
                            Numeral(value: Fmt.num(avg), unit: "Wh/mi", font: DS.Typo.display)
                        }
                        Spacer()
                    }

                    if series.isEmpty {
                        Text("Drive a bit: the graph starts after 0.2 mi and fills in every 0.1 mi.")
                            .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                            .frame(maxWidth: .infinity, minHeight: 180)
                    } else {
                        Chart {
                            ForEach(series) { p in
                                if series.count == 1 {
                                    PointMark(x: .value("mi ago", -p.distanceAgoMi), y: .value("Wh/mi", p.whPerMi))
                                        .foregroundStyle(Palette.consume)
                                }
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
                        .chartXScale(domain: -shown...0)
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

                Hairline()

                VStack(alignment: .leading, spacing: DS.Space.l) {
                    HStack(alignment: .firstTextBaseline) {
                        Text("Recent drives").dsLabel()
                        Spacer()
                        Text("\(Fmt.num(e.totalDistanceMi)) mi tracked")
                            .font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
                    }
                    let recent = model.recentDrives(limit: 15)
                    if recent.isEmpty {
                        Text(model.useMock ? "Mock drives aren't saved. Real drives are kept across app restarts."
                                           : "Drives are saved here (and survive app restarts) once you've gone 0.1 mi.")
                            .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                    }
                    ForEach(recent) { d in
                        DriveRow(drive: d, inProgress: d.id == model.currentDrive?.id && model.isStreaming)
                    }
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

private struct DriveRow: View {
    let drive: DriveSummary
    let inProgress: Bool

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(inProgress ? "Now" : drive.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))
                    .font(DS.Typo.body).foregroundStyle(Palette.primary)
                Text(detail).font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
            }
            Spacer()
            Numeral(value: Fmt.num(drive.whPerMi), unit: "Wh/mi")
        }
    }

    private var detail: String {
        var parts = ["\(Fmt.num(drive.distanceMi, 1)) mi", "\(Fmt.num(drive.energyKWh, 1)) kWh"]
        if let a = drive.startSoC, let b = drive.endSoC { parts.append("\(Fmt.num(a))→\(Fmt.num(b))%") }
        if let t = drive.minOutsideTempC { parts.append(Fmt.tempF(fromC: t)) }
        if drive.energyKWh > 0, drive.hvacKWh > 0 { parts.append("climate \(Fmt.num(drive.hvacKWh / drive.energyKWh * 100))%") }
        return parts.joined(separator: " · ")
    }
}
