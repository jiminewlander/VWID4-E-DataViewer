import SwiftUI
import ID4Core

struct DeviceView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("appearance") private var appearance: Appearance = .system

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
                Section("Display") {
                    Picker("Appearance", selection: $appearance) {
                        ForEach(Appearance.allCases) { Text($0.label).tag($0) }
                    }
                    .pickerStyle(.segmented)
                }

                Section("Adapter") {
                    row("Source", model.useMock ? "Mock ID.4" : "OBDLink CX (BLE)")
                    row("State", model.connection.label)
                    if !model.useMock {
                        row("Adapter", model.stats.adapterID.isEmpty ? Fmt.dash : model.stats.adapterID)
                        row("Throughput", "\(Fmt.num(model.stats.requestsPerSecond, 1)) req/s · \(Fmt.num(model.stats.avgLatencyMs)) ms")
                    }
                    Toggle("Use mock data", isOn: $model.useMock)
                    Button("Reconnect") { Task { await model.reconnect() } }
                }

                Section {
                    ForEach(model.catalog.pids) { pid in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(pid.field.rawValue).font(DS.Typo.body)
                                Text("\(model.catalog.ecus[pid.ecu]?.name ?? pid.ecu) · 22 \(pid.did) · \(Fmt.num(pid.pollHz, pid.pollHz < 1 ? 2 : 0)) Hz")
                                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                            }
                            Spacer()
                            if !pid.enabled {
                                Flag("Off", color: Palette.tertiary)
                            } else if !pid.verified {
                                Flag("Unverified", color: Palette.warn)
                            }
                            if let n = model.stats.errorsByPID[pid.id], n > 0 {
                                Flag("\(n) err", color: Palette.warn)
                            }
                        }
                    }
                } header: {
                    Text("Poll catalog")
                } footer: {
                    Text("Community-sourced MEB DIDs. Validate each against the car's own display before trusting it.")
                }

                Section {
                    row("Status", model.liveActivity.isActive ? "Showing" : "Off")
                    Toggle("Start automatically when connected", isOn: $model.liveActivityAutoStart)
                    if model.liveActivity.isActive {
                        Button("End Live Activity", role: .destructive) { Task { await model.endLiveActivity() } }
                    } else {
                        Button("Start Live Activity") { model.startLiveActivity() }
                    }
                    if let err = model.liveActivityError {
                        Text(err).font(DS.Typo.caption).foregroundStyle(Palette.warn)
                    }
                } header: {
                    Text("Live Activity")
                } footer: {
                    Text("SoC, Wh/mi and range (or arrival SoC while a trip is tracked) on the Lock Screen, Dynamic Island and, on iOS 26, CarPlay. Updates stop if the Bluetooth link drops; the activity greys out after 2 min.")
                }

                Section("Logging") {
                    Toggle("Log drives locally (CSV)", isOn: $model.loggingEnabled)
                    ForEach(model.drives) { d in
                        ShareLink(item: d.url) {
                            HStack {
                                Text(d.url.lastPathComponent).font(DS.Typo.body)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(d.bytes), countStyle: .file))
                                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                            }
                        }
                    }
                    if model.drives.isEmpty {
                        Text("No drives logged yet").foregroundStyle(Palette.secondary)
                    }
                }

                Section("Later (v2)") {
                    Label("ABRP live telemetry", systemImage: "arrow.up.right.circle").foregroundStyle(Palette.secondary)
                    Label("Routing + charger planning", systemImage: "map").foregroundStyle(Palette.secondary)
                    Label("Full CarPlay app (needs Apple's Driving Task entitlement)", systemImage: "car").foregroundStyle(Palette.secondary)
                }
            }
            .scrollContentBackground(.hidden)
            .background(Palette.bg)
            .listSectionSpacing(DS.Space.xl)
            .tint(Palette.accent)
            .navigationTitle("Device")
            .task { await model.refreshDrives() }
            .refreshable { await model.refreshDrives() }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(Palette.secondary)
            Spacer()
            Text(v).foregroundStyle(Palette.primary).multilineTextAlignment(.trailing).monospacedDigit()
        }
        .font(DS.Typo.body)
    }
}
