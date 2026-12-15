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
                        // Cross-check vs the VW app (km DID shown in miles, raw km alongside).
                        row("Odometer", model.latest[.odometerKm].map {
                            "\(Fmt.num($0 / Units.kmPerMile)) mi · \(Fmt.num($0)) km"
                        } ?? Fmt.dash)
                        if model.stats.staleReplies > 0 {
                            row("Stale replies dropped", "\(model.stats.staleReplies)")
                        }
                    }
                    Toggle("Use mock data", isOn: $model.useMock)
                    Button("Reconnect") { Task { await model.reconnect() } }
                }

                if !model.useMock {
                    Section {
                        row("Car", model.stats.carAsleep ? "Off · polling paused" : (model.isStreaming ? "Awake" : Fmt.dash))
                        row("DC-DC (465D)", volts(model.latest[.lowVoltageBattery]))
                        row("CX at OBD pin (ATRV)", volts(model.stats.adapterVoltage))
                        if let a = model.latest[.lowVoltageBattery], let b = model.stats.adapterVoltage, !model.stats.carAsleep {
                            row("Difference", String(format: "%+.2f V", a - b))
                        }
                        if let alert = model.voltageAlert {
                            Label(alert, systemImage: "bolt.trianglebadge.exclamationmark")
                                .font(DS.Typo.caption).foregroundStyle(Palette.warn)
                        }
                    } header: {
                        Text("12 V battery")
                    } footer: {
                        Text("Two independent readings: the DC-DC converter's own report and the adapter's voltmeter. A gap over ~0.3 V means one is off. Alert if either stays above 15.5 V for 2 min (cold AGM charging already reached 15.45 V at 28°F). While the car is off, only the adapter is asked (every 30 s, then every 5 min), so no modules are woken.")
                    }
                }

                Section {
                    ForEach(model.catalog.pids) { pid in
                        pidRow(pid, status: model.stats.pidStatus[pid.id])
                    }
                } header: {
                    Text("Poll catalog")
                } footer: {
                    Text("Community-sourced MEB DIDs. Each row shows the last value or the last error (NRC = the ECU refused, No data = nobody answered, Timeout = adapter never replied). Validate values against the car's own display before trusting them.")
                }

                Section {
                    if model.sessionLogs.isEmpty {
                        Text("No sessions yet").foregroundStyle(Palette.secondary)
                    }
                    ForEach(model.sessionLogs.prefix(10)) { f in
                        ShareLink(item: f.url) {
                            HStack {
                                Text(f.url.lastPathComponent).font(DS.Typo.body)
                                Spacer()
                                Text(ByteCountFormatter.string(fromByteCount: Int64(f.bytes), countStyle: .file))
                                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
                            }
                        }
                    }
                } header: {
                    Text("Raw OBD logs")
                } footer: {
                    Text("Every command and reply from the adapter, one file per connection. Share one after a car test. Pull to refresh.")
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
                    if let url = model.driveHistoryURL {
                        ShareLink(item: url) {
                            Label("Export drive history (CSV, \(model.finishedDrives.count + (model.currentDrive == nil ? 0 : 1)) drives)",
                                  systemImage: "square.and.arrow.up")
                        }
                    }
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

    private func pidRow(_ pid: PIDDefinition, status: PIDStatus?) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .firstTextBaseline) {
                Text(pid.field.rawValue).font(DS.Typo.body)
                Spacer()
                if !pid.enabled {
                    Flag("Off", color: Palette.tertiary)
                } else if let s = status, s.okCount > 0, !s.failingNow {
                    Flag("OK \(s.okCount)", color: Palette.accent)
                } else if let s = status, s.errorCount > 0 {
                    Flag("\(s.errorCount) err", color: Palette.warn)
                } else if !pid.verified {
                    Flag("Unverified", color: Palette.tertiary)
                }
            }
            Text("\(model.catalog.ecus[pid.ecu]?.name ?? pid.ecu) · 22 \(pid.did) · \(Fmt.num(pid.pollHz, pid.pollHz < 1 ? 2 : 0)) Hz")
                .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
            if let s = status {
                if let v = s.lastValue {
                    Text("Last: \(Fmt.num(v, 2))\(s.errorCount > 0 ? " · \(s.okCount) ok / \(s.errorCount) err" : "")")
                        .font(DS.Typo.caption).foregroundStyle(Palette.secondary).monospacedDigit()
                }
                if let e = s.lastError, s.failingNow || s.okCount == 0 {
                    Text(e).font(DS.Typo.caption).foregroundStyle(Palette.warn)
                }
            }
        }
    }

    private func volts(_ v: Double?) -> String { v.map { String(format: "%.2f V", $0) } ?? Fmt.dash }

    private func row(_ k: String, _ v: String) -> some View {
        HStack {
            Text(k).foregroundStyle(Palette.secondary)
            Spacer()
            Text(v).foregroundStyle(Palette.primary).multilineTextAlignment(.trailing).monospacedDigit()
        }
        .font(DS.Typo.body)
    }
}
