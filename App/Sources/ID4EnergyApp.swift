import SwiftUI

@main
struct ID4EnergyApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage("appearance") private var appearance: Appearance = .system

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(appearance.colorScheme)
                .task { await model.start() }
                .onChange(of: scenePhase) { _, phase in model.scenePhaseChanged(active: phase == .active) }
        }
    }
}

enum AppTab: String, CaseIterable { case live, energy, charge, trip, device }

struct RootView: View {
    /// `-startTab energy` at launch picks the first tab (CI screenshots); otherwise Live.
    @State private var tab = AppTab(rawValue: UserDefaults.standard.string(forKey: "startTab") ?? "") ?? .live

    var body: some View {
        TabView(selection: $tab) {
            LiveView().tag(AppTab.live)
                .tabItem { Label("Live", systemImage: "gauge.with.dots.needle.67percent") }
            EnergyView().tag(AppTab.energy)
                .tabItem { Label("Energy", systemImage: "chart.xyaxis.line") }
            ChargeView().tag(AppTab.charge)
                .tabItem { Label("Charge", systemImage: "bolt.car") }
            TripView().tag(AppTab.trip)
                .tabItem { Label("Trip", systemImage: "map") }
            DeviceView().tag(AppTab.device)
                .tabItem { Label("Device", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .tint(Palette.accent)
    }
}
