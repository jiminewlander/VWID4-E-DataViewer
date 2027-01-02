import SwiftUI
import ID4Core

/// Trip inputs for v1. Live weather seeds temp/wind/HVAC; sliders stay as overrides. Routing comes later.
struct TripView: View {
    @Environment(AppModel.self) private var model
    @State private var distanceMi: Double = 98
    @State private var cruiseMph: Double = 65
    @State private var outsideF: Double = 34
    @State private var headwindMph: Double = 8
    @State private var hvacKW: Double = 2.3
    @State private var hvacOn = true
    @State private var seededTemp = false
    /// Road wind with unknown direction (heading "Any"). Cleared when you pick a heading.
    @State private var undirectedWindMph: Double = 0
    @State private var headingDeg: Double = -1          // -1 = Any
    @State private var seededWeather = false
    @State private var destination: TripDestination?

    /// The route's length once a destination is picked, else the slider.
    private var tripMi: Double { destination?.distanceMi ?? distanceMi }

    var body: some View {
        let est = model.tripEstimate(distanceMi: tripMi, cruiseMph: cruiseMph, outsideTempF: outsideF,
                                     headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn,
                                     undirectedWindMph: undirectedWindMph,
                                     netClimbM: destination?.netClimbM ?? 0)
        let arrival = est.arrivalSoCPercent
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xl) {
                ScreenHeader("Trip")

                if let tracker = model.tripTracker {
                    TripEnergySection(tracker: tracker)
                    Hairline()
                    Text("Plan").dsLabel()
                } else if model.useMock {
                    Button {
                        Task { await model.startSimulatedTrip() }
                    } label: {
                        Label("Preview with a simulated 98 mi trip", systemImage: "chart.line.downtrend.xyaxis")
                            .font(DS.Typo.body)
                    }
                    .tint(Palette.accent)
                }

                Card {
                    VStack(alignment: .leading, spacing: DS.Space.l) {
                        weatherRow
                        DestinationPicker(destination: $destination)
                        if destination == nil {
                            LabeledSlider(title: "Distance", value: $distanceMi, range: 1...300, step: 1, unit: "mi")
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Cruise speed").dsLabel()
                            Picker("Cruise speed", selection: $cruiseMph) {
                                ForEach([25.0, 35, 45, 55, 60, 65, 70, 75, 80], id: \.self) { Text("\(Int($0))").tag($0) }
                            }
                            .pickerStyle(.segmented)
                            Text("In town, pick your average while moving: about 25 mph on city streets.")
                                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                        }
                        LabeledSlider(title: "Outside", value: $outsideF, range: -10...110, step: 1, unit: "°F")
                        LabeledSlider(title: "Headwind (− = tailwind)", value: $headwindMph, range: -30...30, step: 1, unit: "mph")
                        if undirectedWindMph > 0 {
                            Text("+ \(Fmt.num(undirectedWindMph)) mph wind, direction unknown (pick a heading above)")
                                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                        }
                        Toggle(isOn: $hvacOn) {
                            Text("Cabin HVAC \(Fmt.num(hvacKW, 1)) kW").font(DS.Typo.body).monospacedDigit()
                        }
                        .tint(Palette.accent)
                        if let live = model.liveHvacKW {
                            HStack {
                                Text("Car now: \(Fmt.num(live, 1)) kW (5 min avg)")
                                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
                                Spacer()
                                Button("Use live") { useLiveHvac() }.font(DS.Typo.caption).tint(Palette.accent)
                            }
                        }
                        if hvacOn {
                            LabeledSlider(title: "HVAC power", value: $hvacKW, range: 0...6, step: 0.1, unit: "kW", digits: 1)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: DS.Space.m) {
                    HStack {
                        Text("Arrive with").dsLabel()
                        Spacer()
                        if est.isPlaceholder { Flag("Placeholder model", color: Palette.secondary) }
                    }
                    HStack(alignment: .firstTextBaseline, spacing: DS.Space.m) {
                        Numeral(value: Fmt.num(max(arrival, 0)), unit: "%", font: DS.Typo.hero,
                                color: arrival < 10 ? Palette.warn : Palette.primary)
                        Spacer()
                        VStack(alignment: .trailing, spacing: DS.Space.xxs) {
                            Text("±\(Fmt.num(est.uncertaintyPercent))%")
                            Text(Fmt.whmi(est.whPerMi))
                        }
                        .font(DS.Typo.body).foregroundStyle(Palette.secondary).monospacedDigit()
                    }
                    ThinBar(fraction: max(arrival, 0) / 100, color: arrival < 10 ? Palette.warn : Palette.accent)
                    Text("\(model.latest[.socPercent].map { "Now \(Fmt.num($0))%" } ?? "Assumes 80% until the car connects") · \(duration(est.durationHours)) at \(Int(cruiseMph)) mph")
                        .font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
                }

                VStack(alignment: .leading, spacing: DS.Space.m) {
                    ForEach(est.breakdown) { line in
                        HStack {
                            Text(line.label).foregroundStyle(Palette.secondary)
                            Spacer()
                            Text("\(line.kWh >= 0 ? "" : "−")\(Fmt.num(abs(line.kWh), 1)) kWh")
                                .foregroundStyle(Palette.primary).monospacedDigit()
                        }
                        .font(DS.Typo.body)
                    }
                    Hairline()
                    HStack {
                        Text("Trip total").foregroundStyle(Palette.primary)
                        Spacer()
                        Text("\(Fmt.num(est.totalKWh, 1)) kWh").foregroundStyle(Palette.primary).monospacedDigit()
                    }
                    .font(DS.Typo.body.weight(.medium))
                }

                Card {
                    VStack(alignment: .leading, spacing: DS.Space.s) {
                        if let trip = model.activeTrip {
                            HStack {
                                Label("Tracking live", systemImage: "car.side")
                                    .font(DS.Typo.body.weight(.medium)).foregroundStyle(Palette.accent)
                                Spacer()
                                Text("\(Fmt.miles(trip.remainingMi)) of \(Fmt.miles(trip.distanceMi)) left")
                                    .font(DS.Typo.body).foregroundStyle(Palette.secondary).monospacedDigit()
                            }
                            HStack {
                                Button("Update with these inputs") { model.startTrip(currentPlan) }
                                Spacer()
                                Button("End trip", role: .destructive) { model.endTrip() }
                            }
                            .font(DS.Typo.body)
                            .tint(Palette.accent)
                        } else {
                            Button {
                                model.startTrip(currentPlan)
                            } label: {
                                Label("Track on Lock Screen & CarPlay", systemImage: "car.badge.gearshape")
                                    .font(DS.Typo.body.weight(.medium))
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, DS.Space.xs)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(Palette.accent)
                            .buttonBorderShape(.roundedRectangle(radius: DS.Radius.control))
                            Text("Shows arrival SoC as a Live Activity, counting down distance as you drive. Ends by itself about a minute after you arrive and stop.")
                                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                        }
                        if let err = model.liveActivityError {
                            Text(err).font(DS.Typo.caption).foregroundStyle(Palette.warn)
                        }
                    }
                }

                Text("Air density \(Fmt.num(model.densityRatio(tempF: outsideF), 2))× sea level from \(model.weather == nil ? "altitude" : "live pressure"). Height counts only from start to destination, not hills in between. Heights: Copernicus DEM via Open-Meteo.")
                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
            }
            .padding(DS.Space.screen)
        }
        .background(Palette.bg)
        .onAppear {
            // Seed outside temp from the car once, if we have it.
            if !seededTemp, let c = model.latest[.outsideTempC] {
                outsideF = Units.cToF(c).rounded()
                seededTemp = true
            }
            if !seededWeather { useLiveHvac() }
            if !seededWeather { applyWeather() }
        }
        .onChange(of: model.weather) { _, _ in
            if !seededWeather { applyWeather() }
        }
        .onChange(of: headingDeg) { _, _ in applyWeather() }
        .task { await model.refreshWeather() }
    }

    // MARK: Weather

    private static let headings: [(String, Double)] = [
        ("Any", -1), ("N", 0), ("NE", 45), ("E", 90), ("SE", 135), ("S", 180), ("SW", 225), ("W", 270), ("NW", 315),
    ]

    private var tripHours: Double { tripMi / max(cruiseMph, 5) }

    @ViewBuilder private var weatherRow: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            if let wx = model.tripWeather(hours: tripHours) {
                HStack(alignment: .firstTextBaseline) {
                    Image(systemName: "wind").foregroundStyle(Palette.secondary)
                    Text("\(Fmt.num(Units.cToF(wx.temperatureC)))°F · \(Fmt.num(wx.roadWindMps / Units.mpsPerMph)) mph from \(Self.compass(wx.windFromDeg))")
                        .font(DS.Typo.body).foregroundStyle(Palette.primary).monospacedDigit()
                    Spacer()
                    Button("Apply") { applyWeather() }.font(DS.Typo.body).tint(Palette.accent)
                }
                HStack {
                    Text("Heading").dsLabel()
                    Picker("Heading", selection: $headingDeg) {
                        ForEach(Self.headings.indices, id: \.self) { i in
                            Text(Self.headings[i].0).tag(Self.headings[i].1)
                        }
                    }
                    .pickerStyle(.menu).tint(Palette.accent)
                    Spacer()
                    Text(model.weatherStatus).font(DS.Typo.caption).foregroundStyle(Palette.tertiary).lineLimit(1)
                }
            } else {
                Text(model.weatherStatus).font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
            }
        }
    }

    /// Seed temp, wind and cabin HVAC from the forecast averaged over the trip's hours.
    private func applyWeather() {
        guard let wx = model.tripWeather(hours: tripHours) else { return }
        seededWeather = true
        outsideF = Units.cToF(wx.temperatureC).rounded()
        let roadMph = wx.roadWindMps / Units.mpsPerMph
        if headingDeg >= 0 {
            headwindMph = AirPhysics.headwind(speed: roadMph, windFromDeg: wx.windFromDeg, headingDeg: headingDeg).rounded()
            undirectedWindMph = 0
        } else {
            headwindMph = 0
            undirectedWindMph = roadMph.rounded()
        }
        // Live draw from the car beats the UA model whenever it's streaming.
        let kw = model.liveHvacKW
            ?? CabinClimate().steadyStateKW(outsideC: wx.temperatureC, solarFraction: wx.solarFraction)
        hvacKW = min((kw * 10).rounded() / 10, 6)
        hvacOn = kw >= 0.1
    }

    private func useLiveHvac() {
        guard let kw = model.liveHvacKW else { return }
        hvacKW = min((kw * 10).rounded() / 10, 6)
        hvacOn = kw >= 0.1
    }

    private static func compass(_ deg: Double) -> String {
        let pts = ["N", "NE", "E", "SE", "S", "SW", "W", "NW"]
        return pts[Int(((deg.truncatingRemainder(dividingBy: 360) + 360 + 22.5) / 45)) % 8]
    }

    private var currentPlan: TripPlan {
        TripPlan(distanceMi: tripMi, cruiseMph: cruiseMph, outsideTempF: outsideF,
                 headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn, undirectedWindMph: undirectedWindMph,
                 netClimbM: destination?.netClimbM ?? 0)
    }

    private func duration(_ h: Double) -> String {
        let mins = Int((h * 60).rounded())
        return "\(mins / 60)h \(mins % 60)m"
    }
}

/// Search box plus recents. Picking a place fills in the driving distance and the height change.
private struct DestinationPicker: View {
    @Environment(AppModel.self) private var model
    @Binding var destination: TripDestination?
    @State private var query = ""
    @State private var results: [TripPlace] = []
    @State private var busy = false
    @State private var message: String?

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.s) {
            Text("Destination").dsLabel()
            if let d = destination {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: DS.Space.xxs) {
                        Text(d.place.name).font(DS.Typo.body).foregroundStyle(Palette.primary).lineLimit(1)
                        Text("\(Fmt.num(d.distanceMi, 1)) mi · \(height(d.netClimbM))")
                            .font(DS.Typo.caption).foregroundStyle(Palette.tertiary).monospacedDigit()
                    }
                    Spacer()
                    Button("Clear") { destination = nil }.font(DS.Typo.body).tint(Palette.accent)
                }
            } else {
                HStack {
                    TextField("Optional: adds the climb or descent", text: $query)
                        .font(DS.Typo.body).submitLabel(.search).autocorrectionDisabled()
                        .onSubmit { Task { await search() } }
                    if busy { ProgressView() }
                }
                ForEach(query.isEmpty ? model.recentPlaces : results) { place in
                    Button { Task { await pick(place) } } label: {
                        VStack(alignment: .leading, spacing: DS.Space.xxs) {
                            Text(place.name).font(DS.Typo.body).foregroundStyle(Palette.accent)
                            if !place.detail.isEmpty {
                                Text(place.detail).font(DS.Typo.caption).foregroundStyle(Palette.tertiary).lineLimit(1)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .buttonStyle(.plain)
                    .disabled(busy)
                }
                if let message {
                    Text(message).font(DS.Typo.caption).foregroundStyle(Palette.warn)
                }
            }
        }
    }

    private func height(_ m: Double?) -> String {
        guard let m else { return "height unavailable, assuming flat" }
        let ft = abs(m) / 0.3048
        return ft < 10 ? "level" : "\(m > 0 ? "up" : "down") \(Fmt.num(ft)) ft"
    }

    private func search() async {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty, !busy else { return }
        busy = true
        message = nil
        results = await model.findPlaces(q)
        if results.isEmpty { message = "Nothing found. Check the spelling or your signal." }
        busy = false
    }

    private func pick(_ place: TripPlace) async {
        guard !busy else { return }
        busy = true
        message = nil
        if let d = await model.planDestination(place) {
            destination = d
            query = ""
            results = []
        } else {
            message = "No route from here. Check your signal and location permission."
        }
        busy = false
    }
}

struct LabeledSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let unit: String
    var digits = 0

    var body: some View {
        VStack(alignment: .leading, spacing: DS.Space.xxs) {
            HStack(alignment: .firstTextBaseline) {
                Text(title).dsLabel()
                Spacer()
                Text("\(Fmt.num(value, digits)) \(unit)")
                    .font(DS.Typo.body).foregroundStyle(Palette.primary).monospacedDigit()
            }
            Slider(value: $value, in: range, step: step).tint(Palette.accent)
        }
    }
}
