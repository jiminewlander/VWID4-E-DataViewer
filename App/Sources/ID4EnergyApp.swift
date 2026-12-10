import SwiftUI

@main
struct ID4EnergyApp: App {
    @State private var model = AppModel()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            RootView()
                .environment(model)
                .preferredColorScheme(.dark)
                .task { await model.start() }
                .onChange(of: scenePhase) { _, phase in model.scenePhaseChanged(active: phase == .active) }
        }
    }
}

struct RootView: View {
    var body: some View {
        TabView {
            LiveView().tabItem { Label("Live", systemImage: "gauge.with.dots.needle.67percent") }
            EnergyView().tabItem { Label("Energy", systemImage: "chart.xyaxis.line") }
            TripView().tabItem { Label("Trip", systemImage: "map") }
            DeviceView().tabItem { Label("Device", systemImage: "antenna.radiowaves.left.and.right") }
        }
        .tint(Theme.accent)
    }
}
