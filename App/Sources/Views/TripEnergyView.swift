import SwiftUI
import Charts
import ID4Core

/// Projected vs actual battery % over a tracked trip: projection snapshotted at start (grey),
/// actual SoC trace (accent, shaded where it beat or missed the projection), and a live
/// re-projection from here to the destination. Below: consumption by bucket vs projection, and tips.
struct TripEnergySection: View {
    @Environment(AppModel.self) private var model
    let tracker: TripTracker

    var body: some View {
        let live = tracker.liveArrivalSoC(estimator: model.tripEstimator,
                                          overrides: model.liveOverrides(for: tracker.input))
        VStack(alignment: .leading, spacing: DS.Space.xl) {
            headline
            Card { chart(live: live) }
            consumption
            tips
        }
    }

    // MARK: Headline

    private var headline: some View {
        let delta = tracker.deltaVsProjectionPercent
        let better = delta <= 0
        return VStack(alignment: .leading, spacing: DS.Space.xs) {
            Text("Trip energy").dsLabel()
            Numeral(value: Fmt.num(tracker.consumedPercent, 1), unit: "% used", font: DS.Typo.display)
            Text(abs(delta) < 0.05 ? "On projection"
                 : "\(Fmt.num(abs(delta), 1))% \(better ? "less" : "more") than projected")
                .font(DS.Typo.body.weight(.medium))
                .foregroundStyle(better ? Palette.accent : Palette.warn)
                .monospacedDigit()
            Text("\(Fmt.miles(tracker.drivenMi, 1)) of \(Fmt.miles(tracker.distanceMi)) · started at \(Fmt.num(tracker.startSoCPercent))%")
                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
        }
    }

    // MARK: Chart

    private func chart(live: Double) -> some View {
        let d = tracker.distanceMi
        let lowest = min(live, tracker.projectedArrivalSoC, tracker.currentSoCPercent)
        let yLo = max(0, (floor((lowest - 5) / 10) * 10))
        let yHi = min(100, ceil((tracker.startSoCPercent + 2) / 10) * 10)
        let bands = tracker.bands()

        return VStack(alignment: .leading, spacing: DS.Space.m) {
            Text("Battery %").dsLabel()
            Chart {
                // Shading under the actual trace: accent where it beat projection, warn where it didn't.
                ForEach(bands) { band in
                    ForEach(band.points) { p in
                        AreaMark(x: .value("mi", p.miles),
                                 yStart: .value("floor", yLo), yEnd: .value("SoC", p.socPercent),
                                 series: .value("band", "b\(band.id)"))
                            .foregroundStyle((band.betterThanProjection ? Palette.accent : Palette.warn).opacity(0.14))
                    }
                }
                // Projection snapshotted at trip start.
                ForEach([0.0, d], id: \.self) { mi in
                    LineMark(x: .value("mi", mi), y: .value("SoC", tracker.projectedSoC(atMi: mi)),
                             series: .value("series", "projection"))
                        .foregroundStyle(Palette.secondary)
                        .lineStyle(StrokeStyle(lineWidth: DS.Stroke.chartLine))
                }
                // Actual.
                ForEach(tracker.points) { p in
                    LineMark(x: .value("mi", p.miles), y: .value("SoC", p.socPercent),
                             series: .value("series", "actual"))
                        .foregroundStyle(Palette.accent)
                        .lineStyle(StrokeStyle(lineWidth: 2, lineJoin: .round))
                }
                // Live re-projection from here to the destination.
                if tracker.remainingMi > 0.05 {
                    ForEach([TripTracker.Point(miles: tracker.drivenMi, socPercent: tracker.currentSoCPercent),
                             TripTracker.Point(miles: d, socPercent: live)]) { pt in
                        LineMark(x: .value("mi", pt.miles), y: .value("SoC", pt.socPercent),
                                 series: .value("series", "live"))
                            .foregroundStyle(Palette.accent.opacity(0.6))
                            .lineStyle(StrokeStyle(lineWidth: DS.Stroke.chartLine, dash: [4, 4]))
                    }
                }
                PointMark(x: .value("mi", tracker.drivenMi), y: .value("SoC", tracker.currentSoCPercent))
                    .foregroundStyle(Palette.accent)
                    .symbolSize(50)
                RuleMark(x: .value("destination", d))
                    .foregroundStyle(Palette.hairline)
                    .lineStyle(StrokeStyle(lineWidth: 1))
            }
            .chartXScale(domain: 0...max(d, 1))
            .chartYScale(domain: yLo...yHi)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisValueLabel().font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 4)) { v in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Palette.hairline)
                    AxisValueLabel { Text("\(Int(v.as(Double.self) ?? 0))%") }
                        .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                }
            }
            .frame(height: 200)

            HStack(alignment: .firstTextBaseline) {
                Text("Miles driven").font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                Spacer()
            }

            Hairline()

            HStack(alignment: .top, spacing: DS.Space.l) {
                legend(color: Palette.secondary, dashed: false, title: "Projected arrival",
                       value: tracker.projectedArrivalSoC)
                legend(color: Palette.accent, dashed: true, title: "Live projection", value: live)
            }
        }
    }

    private func legend(color: Color, dashed: Bool, title: String, value: Double) -> some View {
        VStack(alignment: .leading, spacing: DS.Space.xs) {
            HStack(spacing: DS.Space.s) {
                Path { p in p.move(to: .init(x: 0, y: 1)); p.addLine(to: .init(x: 16, y: 1)) }
                    .stroke(color, style: StrokeStyle(lineWidth: 2, dash: dashed ? [3, 3] : []))
                    .frame(width: 16, height: 2)
                Text(title).dsLabel()
            }
            Numeral(value: Fmt.num(max(value, 0)), unit: "%", font: DS.Typo.value,
                    color: value < 10 ? Palette.warn : Palette.primary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Consumption vs projection

    private var consumption: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            HStack {
                Text("Consumption").dsLabel()
                Spacer()
                Text("vs projection").dsLabel()
            }
            ForEach(tracker.categories) { line in
                HStack(spacing: DS.Space.m) {
                    Image(systemName: icon(line.category))
                        .font(.system(size: 17, weight: .light))
                        .foregroundStyle(Palette.secondary)
                        .frame(width: 28)
                    VStack(alignment: .leading, spacing: DS.Space.xxs) {
                        Text(title(line.category)).font(DS.Typo.body).foregroundStyle(Palette.primary)
                        Text(line.actualPercent.map { "\(line.isEstimated ? "~" : "")\(Fmt.num($0, 1))%" } ?? "No signal yet")
                            .font(DS.Typo.caption).foregroundStyle(Palette.secondary).monospacedDigit()
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: DS.Space.xs) {
                        Text(line.deltaPercent.map(signed) ?? Fmt.dash)
                            .font(DS.Typo.body).monospacedDigit()
                            .foregroundStyle(deltaColor(line.deltaPercent))
                        DeviationBar(delta: line.deltaPercent)
                            .frame(width: 96)
                    }
                }
                .padding(.vertical, DS.Space.xs)
                if line.category != TripEnergyCategory.allCases.last { Hairline() }
            }
        }
    }

    // MARK: Tips

    @ViewBuilder private var tips: some View {
        let items = rangeTips
        if !items.isEmpty {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text("Range tips").dsLabel()
                ForEach(items, id: \.self) { t in
                    HStack(alignment: .top, spacing: DS.Space.s) {
                        Circle().fill(Palette.tertiary).frame(width: 4, height: 4).padding(.top, 8)
                        Text(t).font(DS.Typo.body).foregroundStyle(Palette.secondary)
                    }
                }
            }
        }
    }

    private var rangeTips: [String] {
        var out: [String] = []
        let i = tracker.input
        let wind = tracker.projectedToDatePercent(.wind)
        if abs(wind) >= 0.1 {
            let costs = wind > 0 ? "cost" : "saved"
            if abs(i.headwindMph) >= 1 {
                let kind = i.headwindMph > 0 ? "headwind" : "tailwind"
                out.append("\(Fmt.num(abs(i.headwindMph))) mph \(kind) \(costs) about \(Fmt.num(abs(wind), 1))% so far.")
            } else {
                out.append("\(Fmt.num(i.undirectedWindMph)) mph wind (direction unknown) \(costs) about \(Fmt.num(abs(wind), 1))% so far.")
            }
        }
        let cold = tracker.projectedToDatePercent(.coldBattery)
        if cold >= 0.1 {
            out.append("Cold pack (\(Fmt.num(i.batteryTempF ?? i.outsideTempF))°F) added about \(Fmt.num(cold, 1))%. Preconditioning on the plug before leaving recovers most of it.")
        }
        if let climate = tracker.categories.first(where: { $0.category == .climate })?.actualPercent,
           climate >= 1, tracker.consumedPercent > 0 {
            let share = climate / tracker.consumedPercent * 100
            out.append("Cabin heat is \(Fmt.num(share))% of this trip's energy. Seat and wheel heat use a fraction of the PTC heater's draw.")
        }
        return out
    }

    // MARK: Helpers

    private func signed(_ v: Double) -> String {
        (v > 0.05 ? "+" : v < -0.05 ? "−" : "") + Fmt.num(abs(v), 1) + "%"
    }

    private func deltaColor(_ v: Double?) -> Color {
        guard let v, abs(v) >= 0.05 else { return Palette.secondary }
        return v < 0 ? Palette.accent : Palette.warn
    }

    private func icon(_ c: TripEnergyCategory) -> String {
        switch c {
        case .driving: "car.side"
        case .climate: "fan"
        case .conditioning: "battery.100.bolt"
        case .other: "ellipsis.circle"
        }
    }

    private func title(_ c: TripEnergyCategory) -> String {
        switch c {
        case .driving: "Driving"
        case .climate: "Climate (PTC heat)"
        case .conditioning: "Battery conditioning"
        case .other: "Accessories"
        }
    }
}

/// Centered deviation bar: zero tick in the middle, accent fill left when under projection,
/// warn fill right when over. Full scale ±3% of battery.
struct DeviationBar: View {
    let delta: Double?
    var fullScale = 3.0

    var body: some View {
        GeometryReader { g in
            let w = g.size.width, mid = w / 2
            let frac = min(abs(delta ?? 0) / fullScale, 1)
            let len = mid * frac
            ZStack(alignment: .leading) {
                Capsule().fill(Palette.hairline).frame(height: 2).offset(y: 1)
                Rectangle().fill(Palette.tertiary).frame(width: 1, height: 8).offset(x: mid - 0.5, y: -2)
                if let delta, len > 0.5 {
                    Capsule().fill(delta < 0 ? Palette.accent : Palette.warn)
                        .frame(width: len, height: DS.Stroke.bar)
                        .offset(x: delta < 0 ? mid - len : mid)
                }
            }
            .frame(height: 8, alignment: .center)
        }
        .frame(height: 8)
    }
}
