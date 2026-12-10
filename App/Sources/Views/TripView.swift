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
            VStack(alignment: .leading, spacing: 12) {
                Text("Trip").font(.largeTitle.bold())

                Card {
                    VStack(alignment: .leading, spacing: 12) {
                        LabeledSlider(title: "Distance", value: $distanceMi, range: 5...300, step: 1, unit: "mi")
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Cruise speed").font(.caption).foregroundStyle(Theme.muted)
                            Picker("Cruise speed", selection: $cruiseMph) {
                                ForEach([55.0, 60, 65, 70, 75, 80], id: \.self) { Text("\(Int($0))").tag($0) }
                            }
                            .pickerStyle(.segmented)
                        }
                        LabeledSlider(title: "Outside", value: $outsideF, range: -10...110, step: 1, unit: "°F")
                        LabeledSlider(title: "Headwind (− = tailwind)", value: $headwindMph, range: -30...30, step: 1, unit: "mph")
                        Toggle(isOn: $hvacOn) {
                            Text("Cabin HVAC \(Fmt.num(hvacKW, 1)) kW").font(.subheadline)
                        }
                        if hvacOn {
                            LabeledSlider(title: "HVAC power", value: $hvacKW, range: 0...6, step: 0.1, unit: "kW", digits: 1)
                        }
                    }
                }

                Card(radius: 18) {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Arrive with").font(.caption).foregroundStyle(Theme.muted)
                            Spacer()
                            if est.isPlaceholder {
                                Text("PLACEHOLDER MODEL").font(.caption2.bold())
                                    .padding(.horizontal, 6).padding(.vertical, 2)
                                    .background(Theme.warn.opacity(0.2), in: Capsule())
                                    .foregroundStyle(Theme.warn)
                            }
                        }
                        HStack(alignment: .firstTextBaseline, spacing: 10) {
                            Text("\(Fmt.num(max(arrival, 0)))%")
                                .font(.system(size: 52, weight: .bold)).monospacedDigit()
                                .foregroundStyle(arrival < 10 ? Theme.warn : Theme.accent)
                            Text("±\(Fmt.num(est.uncertaintyPercent))% · \(Fmt.whmi(est.whPerMi))")
                                .font(.subheadline).foregroundStyle(Theme.muted)
                        }
                        ProgressView(value: min(max(arrival, 0), 100), total: 100)
                            .tint(arrival < 10 ? Theme.warn : Theme.accent)
                        Text("Now \(Fmt.num(model.latest[.socPercent]))% · \(duration(est.durationHours)) at \(Int(cruiseMph)) mph")
                            .font(.caption).foregroundStyle(Theme.muted)
                        Divider().overlay(Theme.stroke)
                        ForEach(est.breakdown) { line in
                            HStack {
                                Text(line.label).foregroundStyle(Theme.text.opacity(0.85))
                                Spacer()
                                Text("\(line.kWh >= 0 ? "" : "−")\(Fmt.num(abs(line.kWh), 1)) kWh").monospacedDigit()
                            }
                            .font(.subheadline)
                        }
                        HStack {
                            Text("Trip total").bold()
                            Spacer()
                            Text("\(Fmt.num(est.totalKWh, 1)) kWh").bold().monospacedDigit()
                        }
                        .font(.subheadline)
                    }
                }

                Card {
                    VStack(alignment: .leading, spacing: 8) {
                        if let trip = model.activeTrip {
                            HStack {
                                Label("Tracking live", systemImage: "car.side")
                                    .font(.subheadline.bold()).foregroundStyle(Theme.accent)
                                Spacer()
                                Text("\(Fmt.miles(trip.remainingMi)) of \(Fmt.miles(trip.distanceMi)) left")
                                    .font(.subheadline).monospacedDigit()
                            }
                            HStack {
                                Button("Update with these inputs") { model.startTrip(currentPlan) }
                                Spacer()
                                Button("End trip", role: .destructive) { model.endTrip() }
                            }
                            .font(.subheadline)
                        } else {
                            Button {
                                model.startTrip(currentPlan)
                            } label: {
                                Label("Track on Lock Screen & CarPlay", systemImage: "car.badge.gearshape")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            Text("Shows arrival SoC as a Live Activity, counting down distance as you drive.")
                                .font(.caption).foregroundStyle(Theme.muted)
                        }
                        if let err = model.liveActivityError {
                            Text(err).font(.caption).foregroundStyle(Theme.warn)
                        }
                    }
                }

                Text("Air density set to \(Fmt.num(model.airDensityRatio, 2))× sea level (ABQ altitude). Real model with weather + self-calibration is in progress.")
                    .font(.caption2).foregroundStyle(Theme.muted)
            }
            .padding(16)
        }
        .background(Theme.bg)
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
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title).font(.caption).foregroundStyle(Theme.muted)
                Spacer()
                Text("\(Fmt.num(value, digits)) \(unit)").font(.subheadline).monospacedDigit()
            }
            Slider(value: $value, in: range, step: step)
        }
    }
}
