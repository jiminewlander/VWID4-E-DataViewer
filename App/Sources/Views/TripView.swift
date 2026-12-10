import SwiftUI
import ID4Core

/// Manual trip inputs for v1. Routing + weather lookup replace the sliders later.
struct TripView: View {
    @Environment(AppModel.self) private var model
    @State private var distanceMi: Double = 98
    @State private var cruiseMph: Double = 65
    @State private var outsideF: Double = 34
    @State private var headwindMph: Double = 8
    @State private var hvacKW: Double = 2.3
    @State private var hvacOn = true
    @State private var seededTemp = false

    var body: some View {
        let est = model.tripEstimate(distanceMi: distanceMi, cruiseMph: cruiseMph, outsideTempF: outsideF,
                                     headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn)
        let arrival = est.arrivalSoCPercent
        ScrollView {
            VStack(alignment: .leading, spacing: DS.Space.xl) {
                ScreenHeader("Trip")

                Card {
                    VStack(alignment: .leading, spacing: DS.Space.l) {
                        LabeledSlider(title: "Distance", value: $distanceMi, range: 5...300, step: 1, unit: "mi")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Cruise speed").dsLabel()
                            Picker("Cruise speed", selection: $cruiseMph) {
                                ForEach([55.0, 60, 65, 70, 75, 80], id: \.self) { Text("\(Int($0))").tag($0) }
                            }
                            .pickerStyle(.segmented)
                        }
                        LabeledSlider(title: "Outside", value: $outsideF, range: -10...110, step: 1, unit: "°F")
                        LabeledSlider(title: "Headwind (− = tailwind)", value: $headwindMph, range: -30...30, step: 1, unit: "mph")
                        Toggle(isOn: $hvacOn) {
                            Text("Cabin HVAC \(Fmt.num(hvacKW, 1)) kW").font(DS.Typo.body).monospacedDigit()
                        }
                        .tint(Palette.accent)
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
                    Text("Now \(Fmt.num(model.latest[.socPercent]))% · \(duration(est.durationHours)) at \(Int(cruiseMph)) mph")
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
                            Text("Shows arrival SoC as a Live Activity, counting down distance as you drive.")
                                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                        }
                        if let err = model.liveActivityError {
                            Text(err).font(DS.Typo.caption).foregroundStyle(Palette.warn)
                        }
                    }
                }

                Text("Air density set to \(Fmt.num(model.airDensityRatio, 2))× sea level (ABQ altitude). Real model with weather + self-calibration is in progress.")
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
        }
    }

    private var currentPlan: TripPlan {
        TripPlan(distanceMi: distanceMi, cruiseMph: cruiseMph, outsideTempF: outsideF,
                 headwindMph: headwindMph, hvacKW: hvacKW, hvacOn: hvacOn)
    }

    private func duration(_ h: Double) -> String {
        let mins = Int((h * 60).rounded())
        return "\(mins / 60)h \(mins % 60)m"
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
