import SwiftUI
import ID4Core

struct DeviceView: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack {
            List {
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
                                Text(pid.field.rawValue).font(.subheadline)
                                Text("\(model.catalog.ecus[pid.ecu]?.name ?? pid.ecu) · 22 \(pid.did) · \(Fmt.num(pid.pollHz, pid.pollHz < 1 ? 2 : 0)) Hz")
                                    .font(.caption).foregroundStyle(Theme.muted)
                            }
                            Spacer()
                            if !pid.enabled {
                                badge("OFF", Theme.muted)
                            } else if !pid.verified {
                                badge("UNVERIFIED", Theme.warn)
                            }
                            if let n = model.stats.errorsByPID[pid.id], n > 0 {
                                badge("\(n) err", Theme.warn)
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
                        Text(err).font(.caption).foregroundStyle(Theme.warn)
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
                                Text(d.url.lastPathComponent).font(.subheadline)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(d.bytes), countStyle: .file))
                                    .font(.caption).foregroundStyle(Theme.muted)
                            }
                        }
                    }
                    if model.drives.isEmpty {
                        Text("No drives logged yet").foregroundStyle(Theme.muted)
                    }
                }

                Section("Later (v2)") {
                    Label("ABRP live telemetry", systemImage: "arrow.up.right.circle").foregroundStyle(Theme.muted)
                    Label("Routing + charger planning", systemImage: "map").foregroundStyle(Theme.muted)
                    Label("Full CarPlay app (needs Apple's Driving Task entitlement)", systemImage: "car").foregroundStyle(Theme.muted)
                }
            }
            .navigationTitle("Device")
            .task { await model.refreshDrives() }
            .refreshable { await model.refreshDrives() }
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack { Text(k).foregroundStyle(Theme.muted); Spacer(); Text(v).multilineTextAlignment(.trailing) }
            .font(.subheadline)
    }

    private func badge(_ t: String, _ c: Color) -> some View {
        Text(t).font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(c.opacity(0.18), in: Capsule())
            .foregroundStyle(c)
    }
}
