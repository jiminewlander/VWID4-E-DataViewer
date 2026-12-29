import Charts
import SwiftUI
import ID4Core

/// Owner's view of the battery test: verdict, cell map, trend, faults. Raw numbers live under Advanced.
struct BatteryHealthView: View {
    @Environment(AppModel.self) private var model
    @State private var cell: SelectedCell?
    @State private var showAdvanced = false

    struct SelectedCell: Identifiable { let id: Int }

    var body: some View {
        let h = model.batteryHealth
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xl) {
                VerdictCard(health: h)
                TestControl()
                if let c = h.current {
                    Hairline()
                    CellMap(reading: c) { cell = SelectedCell(id: $0) }
                    Hairline()
                    TrendSection(health: h)
                }
                if let c = h.faults {
                    Hairline()
                    FaultSection(faults: c)
                }
                Hairline()
                DisclosureGroup(isExpanded: $showAdvanced) {
                    AdvancedSection().padding(.top, DS.Space.m)
                } label: {
                    Text("Advanced").font(DS.Typo.body).foregroundStyle(Palette.primary)
                }
                Text("This is a guide, not a warranty result. Only VW's own battery test counts for a claim. The one official limit here is VW's 70% capacity; the cell limits are guidelines from used-EV testing companies.")
                    .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
            }
            .padding(DS.Space.screen)
        }
        .background(Palette.bg)
        .navigationTitle("Battery health")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { if model.batteryHealthIsDemo { Flag("Demo", color: Palette.warn) } }
        .task { await model.refreshBatteryHealth() }
        .sheet(item: $cell) { CellDetail(number: $0.id, health: model.batteryHealth) }
    }
}

// MARK: Verdict

extension BatteryVerdict.Level {
    var symbol: String {
        switch self {
        case .healthy: "checkmark.circle"
        case .incomplete: "questionmark.circle"
        case .watch: "eye.circle"
        case .dealer: "wrench.and.screwdriver"
        }
    }
    var color: Color {
        switch self {
        case .healthy: Palette.accent
        case .incomplete: Palette.secondary
        case .watch, .dealer: Palette.warn
        }
    }
}

private struct VerdictCard: View {
    let health: BatteryHealth

    var body: some View {
        let v = health.verdict
        Card {
            VStack(alignment: .leading, spacing: DS.Space.m) {
                HStack(spacing: DS.Space.m) {
                    Image(systemName: v.level.symbol).font(DS.Typo.large).foregroundStyle(v.level.color)
                        .accessibilityHidden(true)
                    Text(v.title).font(DS.Typo.screenTitle).foregroundStyle(Palette.primary)
                }
                Text(v.reason).font(DS.Typo.body).foregroundStyle(Palette.primary)
                Text(v.nextStep).font(DS.Typo.body).foregroundStyle(Palette.secondary)
                ForEach(v.notes, id: \.self) { n in
                    Text(n).font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                }
                if let c = health.current {
                    Text("Tested \(c.date.formatted(date: .abbreviated, time: .shortened))")
                        .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: Running a test

private struct TestControl: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            switch model.probeStatus {
            case .requested:
                ProgressView("Starting the test").font(DS.Typo.body)
            case .running(let done, let total, _):
                ProgressView(value: Double(done), total: Double(max(total, 1))) {
                    Text("Testing. Stay in Park.").font(DS.Typo.body)
                }
                Button("Stop", role: .destructive) { model.cancelBatteryProbe() }
            case .refused(let why):
                Text(why).font(DS.Typo.caption).foregroundStyle(Palette.warn)
            case .finished(_, let file) where file == nil:
                Text("The result couldn't be saved, so it won't be in your history.")
                    .font(DS.Typo.caption).foregroundStyle(Palette.warn)
            case .finished, .idle:
                EmptyView()
            }
            if !model.probeStatus.isBusy {
                Button { model.startBatteryProbe(sweep: false) } label: {
                    Text("Run battery test").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .disabled(!model.canProbeBattery)
                Text(hint).font(DS.Typo.caption).foregroundStyle(Palette.secondary)
            }
        }
        .tint(Palette.accent)
    }

    private var hint: String {
        if model.useMock { return "Turn off mock data on the Device screen to test your car." }
        if !model.canProbeBattery { return "Connect to the car first: car on, in Park, adapter plugged in." }
        let due = model.batteryHealth.current != nil && model.batteryHealth.isDue(now: Date())
        return (due ? "It's been over a month, so a new test is due. " : "")
            + "Takes about 20 seconds in Park. Turn the heat or AC off first. It only reads, and changes nothing in the car."
    }
}

// MARK: Cell map

private enum CellShade: CaseIterable {
    case near, slight, more, past

    init(offsetMV: Double) {
        switch abs(offsetMV) {
        case ..<5: self = .near
        case ..<10: self = .slight
        case ..<BatteryGuide.cellMV: self = .more
        default: self = .past
        }
    }
    /// Blue deepens with distance; red only past the guideline, so a healthy pack never looks alarming.
    var fill: Color {
        switch self {
        case .near: Palette.hairline
        case .slight: Palette.accent.opacity(0.30)
        case .more: Palette.accent.opacity(0.60)
        case .past: Palette.warn.opacity(0.70)
        }
    }
    var label: String {
        switch self {
        case .near: "under 5"
        case .slight: "5–10"
        case .more: "10–\(Int(BatteryGuide.cellMV))"
        case .past: "\(Int(BatteryGuide.cellMV))+ mV"
        }
    }
}

private struct CellMap: View {
    let reading: BatteryReading
    let onTap: (Int) -> Void
    private let columns = Array(repeating: GridItem(.flexible(), spacing: DS.Space.xs), count: 8)

    var body: some View {
        let weakest = reading.weakest?.number
        VStack(alignment: .leading, spacing: DS.Space.m) {
            Text("Cells").dsLabel()
            if let w = reading.weakest {
                Text("Cell \(w.number) is the lowest, \(Fmt.num(abs(w.offsetMV))) mV below the middle cell. Tap a cell for its history.")
                    .font(DS.Typo.body).foregroundStyle(Palette.primary)
            }
            LazyVGrid(columns: columns, spacing: DS.Space.xs) {
                ForEach(reading.cells) { c in
                    Button { onTap(c.number) } label: {
                        Text("\(c.number)")
                            .font(c.number == weakest ? DS.Typo.caption.bold() : DS.Typo.caption).monospacedDigit()
                            .foregroundStyle(Palette.primary)
                            .frame(maxWidth: .infinity, minHeight: 32)
                            .background(CellShade(offsetMV: c.offsetMV).fill, in: RoundedRectangle(cornerRadius: 5))
                            .overlay {
                                if c.number == weakest {
                                    RoundedRectangle(cornerRadius: 5).strokeBorder(Palette.primary, lineWidth: 2)
                                }
                            }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Cell \(c.number), \(CellDetail.distance(c.offsetMV))\(c.number == weakest ? ", lowest cell" : "")")
                }
            }
            HStack(spacing: DS.Space.m) {
                ForEach(CellShade.allCases, id: \.self) { s in
                    HStack(spacing: DS.Space.xs) {
                        RoundedRectangle(cornerRadius: 3).fill(s.fill).frame(width: 14, height: 14)
                        Text(s.label)
                    }
                }
            }
            .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
            Text("Color is the distance from the middle cell. The outline marks the lowest one. Numbers are the car's own and don't show where a cell sits in the pack.")
                .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
        }
    }
}

private struct CellDetail: View {
    let number: Int
    let health: BatteryHealth
    @Environment(\.dismiss) private var dismiss

    static func distance(_ mv: Double) -> String {
        let r = mv.rounded()
        return r == 0 ? "level with the middle cell" : "\(Fmt.num(abs(r))) mV \(r < 0 ? "below" : "above") the middle cell"
    }

    var body: some View {
        let points: [TrendPoint] = health.readings.compactMap { r in
            guard r.cellProblem == nil, let c = r.cell(number) else { return nil }
            return TrendPoint(date: r.date, value: c.offsetMV, comparable: health.trend.comparable.contains(r.date))
        }
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.l) {
                    if let c = health.current?.cell(number) {
                        Numeral(value: String(format: "%.3f", c.volts), unit: "V", font: DS.Typo.large)
                        Text("In the latest test: \(Self.distance(c.offsetMV)).")
                            .font(DS.Typo.body).foregroundStyle(Palette.primary)
                    }
                    let top = max(BatteryGuide.cellMV + 5, (points.map { abs($0.value) }.max() ?? 0) + 5)
                    TrendChart(title: "Distance from the middle cell, mV", points: points, domain: -top...top,
                               guide: -BatteryGuide.cellMV, guideLabel: "guideline")
                    ForEach(points.reversed()) { p in
                        HStack {
                            Text(p.date.formatted(date: .abbreviated, time: .shortened)).foregroundStyle(Palette.secondary)
                            Spacer()
                            Text("\(Fmt.num(p.value, 1)) mV").foregroundStyle(Palette.primary).monospacedDigit()
                        }
                        .font(DS.Typo.body)
                    }
                    Text("What matters is a cell that keeps falling further behind, not one low reading.")
                        .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                }
                .padding(DS.Space.screen)
            }
            .background(Palette.bg)
            .navigationTitle("Cell \(number)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
        .presentationDetents([.medium, .large])
    }
}

// MARK: Trend

private struct TrendPoint: Identifiable {
    var date: Date
    var value: Double
    var comparable: Bool
    var id: Date { date }
}

private struct TrendChart: View {
    let title: String
    let points: [TrendPoint]
    let domain: ClosedRange<Double>
    var guide: Double?
    var guideLabel = ""

    var body: some View {
        // At least a month wide, so two tests a minute apart don't look like a trend.
        let end = (points.last?.date ?? Date()).addingTimeInterval(2 * 86400)
        let start = min((points.first?.date ?? end).addingTimeInterval(-2 * 86400), end.addingTimeInterval(-32 * 86400))
        VStack(alignment: .leading, spacing: DS.Space.s) {
            Text(title).font(DS.Typo.caption).foregroundStyle(Palette.secondary)
            Chart {
                if let guide {
                    RuleMark(y: .value("Limit", guide))
                        .foregroundStyle(Palette.warn)
                        .lineStyle(StrokeStyle(lineWidth: 1, dash: [3, 4]))
                        .annotation(position: .top, alignment: .leading, spacing: 2) {
                            Text(guideLabel).font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                        }
                }
                ForEach(points.filter(\.comparable)) { p in
                    LineMark(x: .value("Date", p.date), y: .value(title, p.value))
                        .foregroundStyle(Palette.accent)
                        .lineStyle(StrokeStyle(lineWidth: DS.Stroke.chartLine, lineJoin: .round))
                }
                ForEach(points) { p in
                    PointMark(x: .value("Date", p.date), y: .value(title, p.value))
                        .symbolSize(50)
                        .foregroundStyle(p.comparable ? Palette.accent : Palette.tertiary)
                }
            }
            .chartXScale(domain: start...end)
            .chartYScale(domain: domain)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: 4)) { _ in
                    AxisValueLabel(format: .dateTime.month(.abbreviated).day())
                        .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                }
            }
            .chartYAxis {
                AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { _ in
                    AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5)).foregroundStyle(Palette.hairline)
                    AxisValueLabel().font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                }
            }
            .frame(height: 120)
        }
    }
}

private struct TrendSection: View {
    let health: BatteryHealth

    var body: some View {
        let usable = health.readings.filter { $0.cellProblem == nil }
        let percent = health.current?.capacityPercent != nil
        let capacity = points(usable) { percent ? $0.capacityPercent : $0.capacityKWh }
        let spread = points(usable, \.spreadMV)
        let weakest = health.current?.weakest?.number
        let drift = points(usable) { r in weakest.flatMap { r.cell($0)?.offsetMV } }
        VStack(alignment: .leading, spacing: DS.Space.l) {
            Text("Trend").dsLabel()
            Text(health.trend.summary).font(DS.Typo.body).foregroundStyle(Palette.primary)
            if !capacity.isEmpty {
                if percent {
                    TrendChart(title: "Capacity, % of new (the car's own estimate)", points: capacity,
                               domain: min(60, (capacity.map(\.value).min() ?? 60) - 5)...105,
                               guide: BatteryGuide.warrantyPercent, guideLabel: "VW warranty limit")
                } else {
                    TrendChart(title: "Capacity, kWh (the car's own estimate)", points: capacity,
                               domain: 0...((capacity.map(\.value).max() ?? 80) * 1.1))
                }
            }
            TrendChart(title: "Gap between highest and lowest cell, mV", points: spread,
                       domain: 0...max(BatteryGuide.spreadMV + 15, (spread.map(\.value).max() ?? 0) + 10),
                       guide: BatteryGuide.spreadMV, guideLabel: "guideline")
            if let weakest {
                TrendChart(title: "Cell \(weakest) (lowest), distance from the middle cell, mV", points: drift,
                           domain: min(-BatteryGuide.cellMV - 5, (drift.map(\.value).min() ?? 0) - 5)...10,
                           guide: -BatteryGuide.cellMV, guideLabel: "guideline")
            }
            if capacity.contains(where: { !$0.comparable }) || spread.contains(where: { !$0.comparable }) {
                Text("Gray points were taken at a different temperature or charge, so they aren't compared.")
                    .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
            }
            DisclosureGroup {
                ForEach(health.readings.reversed()) { TestRow(reading: $0).padding(.top, DS.Space.m) }
            } label: {
                Text("All tests (\(health.readings.count))").font(DS.Typo.body).foregroundStyle(Palette.primary)
            }
        }
    }

    private func points(_ r: [BatteryReading], _ f: (BatteryReading) -> Double?) -> [TrendPoint] {
        r.compactMap { x in f(x).map { TrendPoint(date: x.date, value: $0, comparable: health.trend.comparable.contains(x.date)) } }
    }
}

private struct TestRow: View {
    let reading: BatteryReading

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(reading.date.formatted(date: .abbreviated, time: .shortened))
                .font(DS.Typo.body).foregroundStyle(Palette.primary)
            Text(detail).font(DS.Typo.caption).foregroundStyle(Palette.secondary).monospacedDigit()
            if let p = reading.cellProblem {
                Text("Not used. \(p)").font(DS.Typo.caption).foregroundStyle(Palette.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var detail: String {
        var parts: [String] = []
        if let p = reading.capacityPercent { parts.append("~\(Fmt.num(p))%") }
        if let k = reading.capacityKWh { parts.append("\(Fmt.num(k, 1)) kWh") }
        if let s = reading.spreadMV { parts.append("\(Fmt.num(s)) mV gap") }
        if let t = reading.tempC { parts.append(Fmt.tempF(fromC: t)) }
        if let s = reading.socPercent { parts.append("\(Fmt.num(s))% charged") }
        if let o = reading.odometerKm { parts.append("\(Fmt.num(o / Units.kmPerMile)) mi") }
        return parts.joined(separator: " · ")
    }
}

// MARK: Faults

private struct FaultSection: View {
    let faults: [BatteryFault]

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            Text("Fault codes").dsLabel()
            if faults.isEmpty {
                Text("None stored in the battery computer.").font(DS.Typo.body).foregroundStyle(Palette.primary)
            }
            ForEach(faults) { f in
                VStack(alignment: .leading, spacing: DS.Space.xs) {
                    Text(f.known?.title ?? "Unknown code").font(DS.Typo.body.bold()).foregroundStyle(Palette.primary)
                    Text(f.known?.meaning ?? "This app doesn't know what this code means. A dealer can look it up by its number.")
                        .font(DS.Typo.body).foregroundStyle(Palette.primary)
                    if let s = f.known?.seriousness {
                        Text(s).font(DS.Typo.body).foregroundStyle(Palette.primary)
                    }
                    Text("\(f.code.failingNow ? "Active during the last test" : "Stored, but not active during the last test"). Found in \(f.seenIn) of \(f.testsRead) test\(f.testsRead == 1 ? "" : "s"), first on \(f.firstSeen.formatted(date: .abbreviated, time: .omitted)).")
                        .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                    Text("VW number \(f.code.code)\(f.known.map { " · \($0.workshopName)" } ?? "")")
                        .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

// MARK: Advanced

private struct AdvancedSection: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.m) {
            if case .finished(let r, _) = model.probeStatus { summary(r) }
            Button("Run test with full ID scan") { model.startBatteryProbe(sweep: true) }
                .disabled(!model.canProbeBattery)
            Text("The scan also asks about unlisted battery values. It takes longer and only helps when looking for new data.")
                .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
            if !model.probeReports.isEmpty { Text("Raw reports").dsLabel() }
            ForEach(model.probeReports, id: \.self) { url in
                ShareLink(item: url) {
                    Label(url.lastPathComponent, systemImage: "square.and.arrow.up").font(DS.Typo.body)
                }
            }
            Text("Reports hold no location or VIN. They are also in Files › On My iPhone › ID.4 Energy › battery-probes, and any report copied there joins your history.")
                .font(DS.Typo.caption).foregroundStyle(Palette.secondary)
        }
        .font(DS.Typo.body)
        .tint(Palette.accent)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func summary(_ r: BatteryProbeReport) -> some View {
        row("Cells answering", "\(r.cells.count)")
        if let m = r.repeatabilityMV { row("Change between passes", "\(Fmt.num(m)) mV") }
        if let sum = r.cellSumV, let p = r.packV { row("Cell sum · pack", "\(Fmt.num(sum, 1)) · \(Fmt.num(p, 1)) V") }
        if let a = r.packA { row("Average current", "\(Fmt.num(a, 1)) A") }
        if let lo = r.moduleTempsC.min(), let hi = r.moduleTempsC.max() {
            row("Module temps", "\(Fmt.tempF(fromC: lo)) to \(Fmt.tempF(fromC: hi))")
        }
        if r.sweepAnswered > 0 { row("Unlisted IDs answering", "\(r.sweepAnswered)") }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(Palette.secondary)
            Spacer()
            Text(v).foregroundStyle(Palette.primary).monospacedDigit()
        }
    }
}
