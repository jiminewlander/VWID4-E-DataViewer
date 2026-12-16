import Charts
import SwiftUI
import ID4Core

/// Charge tab: the session in progress (or the parked car's live pack power), the last session's curve,
/// and the history. Built for 120 V L1: ~1.2 kW into the pack over 8-15 hours.
struct ChargeView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: DS.Space.xl) {
                    ScreenHeader(title: "Charge") {
                        StatusPill(state: model.connection, isMock: model.useMock)
                    }

                    if let a = model.activeCharge {
                        ActiveChargeHeader(session: a, live: model.chargeIsLive)
                        ChargeDetail(session: a, inProgress: true)
                    } else {
                        if model.isStreaming, (model.latest[.speedKph] ?? 0) <= ChargeTracker.parkedKph { ParkedPowerCard() }
                        if let last = model.chargeBook.sessions.first {
                            Text("Last session · \(last.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))")
                                .dsLabel()
                            ChargeDetail(session: last, inProgress: false)
                        } else {
                            Text("Plug in with the CX connected and the app open. A session starts after a minute of charge going in, and also logs a plugged-in preheat.")
                                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                        }
                    }

                    Hairline()
                    history
                }
                .padding(DS.Space.screen)
            }
            .background(Palette.bg)
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(for: UUID.self) { id in ChargeSessionScreen(id: id) }
            .task { await model.refreshDrives() }
        }
    }

    private var history: some View {
        VStack(alignment: .leading, spacing: DS.Space.l) {
            HStack(alignment: .firstTextBaseline) {
                Text("Sessions").dsLabel()
                Spacer()
                if let url = model.chargeHistoryURL {
                    ShareLink(item: url) {
                        Label("CSV", systemImage: "square.and.arrow.up").font(DS.Typo.caption)
                    }
                }
            }
            let sessions = model.chargeBook.sessions
            if sessions.isEmpty {
                Text(model.useMock ? "Mock mode doesn't save sessions. Real sessions are kept across app restarts."
                                   : "Finished sessions show up here.")
                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
            }
            ForEach(sessions.prefix(30)) { s in
                NavigationLink(value: s.id) { ChargeRow(session: s) }
                    .buttonStyle(.plain)
            }
        }
    }
}

// MARK: - Live

/// Session in progress: live pack power (fresher than the once-a-minute curve) and time to target.
private struct ActiveChargeHeader: View {
    @Environment(AppModel.self) private var model
    let session: ChargeSession
    let live: Bool

    var body: some View {
        let s = model.latest
        let into = live ? s.packPowerKW.map { -$0 } : nil
        let drawing = (into ?? 0) < -0.05
        let rate = (into ?? 0) > 0.2 ? into : session.avgChargeKW
        VStack(alignment: .leading, spacing: DS.Space.s) {
            HStack {
                Text(drawing ? "Plugged in · drawing from pack" : session.kind.label).dsLabel()
                Spacer()
                if !live { Flag("No data", color: Palette.warn) }
            }
            Numeral(value: Fmt.kw(into, signed: true), unit: "kW", font: DS.Typo.hero,
                    color: drawing ? Palette.warn : Palette.accent)
            Text(drawing ? "Climate \(Fmt.num(s[.hvacPowerKW], 1)) kW is more than the charger supplies, so the pack covers the rest."
                         : "Net into the pack (after the car's own awake load).")
                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
            HStack(alignment: .top, spacing: DS.Space.l) {
                Metric(title: "Battery", value: Fmt.num(s[.socPercent] ?? session.endSoC), unit: "%",
                       color: Palette.soc(s[.socPercent] ?? session.endSoC))
                Metric(title: "To 80%", value: Fmt.hours(ChargeSession.hoursTo(targetSoC: 80, from: s[.socPercent] ?? session.endSoC, kw: rate)),
                       detail: rate.map { "at \(Fmt.num($0, 2)) kW" })
                Metric(title: "To 100%", value: Fmt.hours(ChargeSession.hoursTo(targetSoC: 100, from: s[.socPercent] ?? session.endSoC, kw: rate)))
            }
        }
    }
}

/// No session: what the parked car is doing right now. This is the plugged-in preheat measurement when the
/// car doesn't flag the session itself: net pack power plus the climate draw.
private struct ParkedPowerCard: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        let s = model.latest
        let into = s.packPowerKW.map { -$0 }
        Card {
            VStack(alignment: .leading, spacing: DS.Space.s) {
                Text("Parked · net pack power").dsLabel()
                Numeral(value: Fmt.kw(into, signed: true), unit: "kW", font: DS.Typo.large,
                        color: (into ?? 0) < 0 ? Palette.warn : Palette.accent)
                Text("+ = into the pack. Climate (0364) \(Fmt.num(s[.hvacPowerKW], 1)) kW · \(Fmt.num(s[.packVoltage])) V · \(Fmt.num(s[.packCurrent], 1)) A")
                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
            }
        }
    }
}

// MARK: - Session detail (live or finished)

struct ChargeDetail: View {
    @Environment(AppModel.self) private var model
    let session: ChargeSession
    let inProgress: Bool
    @State private var axis: CurveAxis = .time
    enum CurveAxis: String { case time, soc }

    var body: some View {
        let s = session
        VStack(alignment: .leading, spacing: DS.Space.xl) {
            VStack(alignment: .leading, spacing: DS.Space.xs) {
                Text(inProgress ? "Added so far" : "Added to pack").dsLabel()
                Numeral(value: Fmt.num(s.packAddedKWh, 1), unit: "kWh", font: DS.Typo.display)
                Text(summary).font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
            }

            if s.points.count >= 2 {
                Card { curve }
            }

            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)],
                      alignment: .leading, spacing: DS.Space.xl) {
                Metric(title: "Car counter", value: Fmt.num(s.energyDeltaKWh, 1), unit: "kWh", detail: "2AB8 change")
                Metric(title: "Integrated", value: Fmt.num(s.netIntegratedKWh, 2), unit: "kWh",
                       detail: "in \(Fmt.num(s.integratedInKWh, 2)) · out \(Fmt.num(s.integratedOutKWh, 2))")
                Metric(title: "Avg power", value: Fmt.num(s.avgChargeKW, 2), unit: "kW",
                       detail: "peak \(Fmt.num(s.peakChargeKW, 2)) kW")
                Metric(title: "Pack temp", value: Fmt.tempF(fromC: s.maxPackTempC),
                       detail: "from \(Fmt.tempF(fromC: s.minPackTempC))")
                Metric(title: "Climate + aux", value: Fmt.num(s.hvacKWh, 2), unit: "kWh", detail: "0364, while parked")
                if let b = s.bmsChargedKWh {
                    Metric(title: "BMS counter", value: Fmt.num(b, 2), unit: "kWh", detail: "1E32 · BMS lifetime")
                } else {
                    Metric(title: "Outside", value: Fmt.tempF(fromC: s.minOutsideTempC),
                           detail: s.maxOutsideTempC.map { "to \(Fmt.tempF(fromC: $0))" })
                }
            }

            WallEnergyCard(session: s)
        }
    }

    private var summary: String {
        let s = session
        var parts: [String] = []
        if let a = s.startSoC, let b = s.endSoC { parts.append("\(Fmt.num(a))→\(Fmt.num(b))%") }
        parts.append(Fmt.hours(s.duration / 3600) )
        if s.integratedOutKWh > 0.05 { parts.append("\(Fmt.num(s.integratedOutKWh, 2)) kWh drawn by climate") }
        return parts.joined(separator: " · ")
    }

    private var curve: some View {
        let pts = session.points
        return VStack(alignment: .leading, spacing: DS.Space.m) {
            HStack {
                Text("Pack power, kW").dsLabel()
                Spacer()
                Picker("Axis", selection: $axis) {
                    Text("Time").tag(CurveAxis.time)
                    Text("SoC").tag(CurveAxis.soc)
                }
                .pickerStyle(.segmented).frame(width: 140)
            }
            Chart {
                ForEach(pts) { p in
                    if axis == .time {
                        BarMark(x: .value("time", p.t, unit: .minute), y: .value("kW", p.packKW))
                            .foregroundStyle(p.packKW < 0 ? Palette.warn : Palette.accent)
                    } else if let soc = p.socPercent {
                        PointMark(x: .value("SoC", soc), y: .value("kW", p.packKW))
                            .symbolSize(10)
                            .foregroundStyle(p.packKW < 0 ? Palette.warn : Palette.accent)
                    }
                }
                RuleMark(y: .value("zero", 0)).foregroundStyle(Palette.hairline)
            }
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
            .frame(height: 160)

            if axis == .time {
                Text("Battery %").dsLabel()
                Chart {
                    ForEach(pts) { p in
                        if let soc = p.socPercent {
                            LineMark(x: .value("time", p.t), y: .value("SoC", soc))
                                .foregroundStyle(Palette.accent)
                                .lineStyle(StrokeStyle(lineWidth: DS.Stroke.chartLine, lineJoin: .round))
                        }
                    }
                }
                .chartYScale(domain: .automatic(includesZero: false))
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
                .frame(height: 110)
            }
        }
    }
}

/// Wall-side kWh from the EVSE app or a plug-in meter -> charge efficiency. Saved when editing ends.
private struct WallEnergyCard: View {
    @Environment(AppModel.self) private var model
    let session: ChargeSession
    @State private var text = ""
    @FocusState private var focused: Bool

    var body: some View {
        Card {
            VStack(alignment: .leading, spacing: DS.Space.m) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: DS.Space.xs) {
                        Text("Efficiency").dsLabel()
                        Numeral(value: Fmt.num(session.efficiency.map { $0 * 100 }), unit: "%",
                                font: DS.Typo.large, color: Palette.accent)
                    }
                    Spacer()
                    VStack(alignment: .trailing, spacing: DS.Space.xs) {
                        Text("Wall kWh").dsLabel()
                        TextField("e.g. 12.6", text: $text)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .font(DS.Typo.value).monospacedDigit()
                            .frame(width: 110)
                            .focused($focused)
                    }
                }
                Text(caption).font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
            }
        }
        .onAppear { text = session.wallKWh.map { Fmt.num($0, 2) } ?? "" }
        .onChange(of: session.id) { _, _ in text = session.wallKWh.map { Fmt.num($0, 2) } ?? "" }
        .onChange(of: focused) { _, isFocused in if !isFocused { commit() } }
        .toolbar {
            ToolbarItemGroup(placement: .keyboard) {
                Spacer()
                Button("Done") { focused = false }
            }
        }
    }

    private var caption: String {
        if let w = session.wallKWh, w > 0 {
            return "\(Fmt.num(w - session.packAddedKWh, 2)) kWh lost between the wall and the pack. 120 V L1 usually lands around 80-88%."
        }
        return "Enter the session's kWh from your EVSE app or a plug-in meter to see charge losses."
    }

    private func commit() {
        let v = Double(text.replacingOccurrences(of: ",", with: "."))
        let value = (v ?? 0) > 0 ? v : nil
        guard value != session.wallKWh else { return }
        model.setWallKWh(value, for: session.id)
    }
}

// MARK: - History

private struct ChargeRow: View {
    let session: ChargeSession

    var body: some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(session.start.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day().hour().minute()))
                    .font(DS.Typo.body).foregroundStyle(Palette.primary)
                Text(detail).font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
            }
            Spacer()
            Numeral(value: Fmt.num(session.packAddedKWh, 1), unit: "kWh")
            Image(systemName: "chevron.right").font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
        }
        .contentShape(Rectangle())
    }

    private var detail: String {
        var parts = [session.kind.label, Fmt.hours(session.duration / 3600)]
        if let a = session.startSoC, let b = session.endSoC { parts.append("\(Fmt.num(a))→\(Fmt.num(b))%") }
        if let e = session.efficiency { parts.append("\(Fmt.num(e * 100))% eff") }
        return parts.joined(separator: " · ")
    }
}

private struct ChargeSessionScreen: View {
    @Environment(AppModel.self) private var model
    @Environment(\.dismiss) private var dismiss
    let id: UUID

    var body: some View {
        ScrollView {
            if let s = model.chargeBook.sessions.first(where: { $0.id == id }) {
                VStack(alignment: .leading, spacing: DS.Space.xl) {
                    ChargeDetail(session: s, inProgress: false)
                    Button("Delete session", role: .destructive) {
                        model.deleteCharge(id)
                        dismiss()
                    }
                    .font(DS.Typo.body)
                }
                .padding(DS.Space.screen)
            }
        }
        .background(Palette.bg)
        .navigationTitle(model.chargeBook.sessions.first(where: { $0.id == id })?.kind.label ?? "Session")
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension Fmt {
    /// "9 h 15 m", "42 m", or a dash.
    static func hours(_ h: Double?) -> String {
        guard let h, h.isFinite, h >= 0 else { return dash }
        let mins = Int((h * 60).rounded())
        return mins >= 60 ? "\(mins / 60) h \(mins % 60) m" : "\(mins) m"
    }
}
