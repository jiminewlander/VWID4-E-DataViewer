import SwiftUI
import ID4Core

struct DeviceView: View {
    @Environment(AppModel.self) private var model
    @AppStorage("appearance") private var appearance: Appearance = .system
    @State private var abrpTokenEntry = ""
    @State private var abrpKeyEntry = ""
    @AppStorage("probeSweep") private var probeSweep = true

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
                        row("12 V (CX at OBD pin)", volts(model.stats.adapterVoltage))
                        row("DC-DC 465D (reads ~0.9 V high)", volts(model.latest[.lowVoltageBattery]))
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

                if !model.useMock { probeSection(model) }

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
                    // Drives first: car-off reconnect logs (~1.6 KB each) used to fill the whole list.
                    ForEach(model.sessionLogs.filter { $0.bytes >= SessionLog.idleBytes }.prefix(15)) { logRow($0) }
                    let idle = model.sessionLogs.filter { $0.bytes < SessionLog.idleBytes }
                    if !idle.isEmpty {
                        DisclosureGroup("Car-off reconnects (\(idle.count))") {
                            ForEach(idle) { logRow($0) }
                        }
                        .font(DS.Typo.body)
                    }
                } header: {
                    Text("Raw OBD logs")
                } footer: {
                    Text("Every command and reply from the adapter, one file per connection. Share one after a car test. Pull to refresh. Car-off reconnects keep only the newest \(SessionLog.keepIdle) so they can't push out drives; all logs are also in Files › On My iPhone › ID.4 Energy › obd-logs.")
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

                abrpSection(model)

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

    @ViewBuilder
    private func probeSection(_ model: AppModel) -> some View {
        Section {
            switch model.probeStatus {
            case .requested:
                row("Status", "Starting")
            case .running(let done, let total, let label):
                ProgressView(value: Double(done), total: Double(max(total, 1))) {
                    Text("Reading \(label)").font(DS.Typo.body)
                }
                Button("Stop", role: .destructive) { model.cancelBatteryProbe() }
            case .refused(let why):
                Text(why).font(DS.Typo.caption).foregroundStyle(Palette.warn)
            case .finished(let r, let file):
                probeSummary(r)
                if file == nil {
                    Text("The report couldn't be saved.").font(DS.Typo.caption).foregroundStyle(Palette.warn)
                }
            case .idle:
                EmptyView()
            }
            if !model.probeStatus.isBusy {
                Toggle("Also scan unlisted battery IDs", isOn: $probeSweep)
                Button("Run battery test") { model.startBatteryProbe(sweep: probeSweep) }
                    .disabled(!model.canProbeBattery)
            }
            ForEach(model.probeReports.prefix(10), id: \.self) { url in
                ShareLink(item: url) {
                    Label(url.lastPathComponent, systemImage: "square.and.arrow.up").font(DS.Typo.body)
                }
            }
        } header: {
            Text("Battery test")
        } footer: {
            Text("Car on, in Park. Asks the battery module for cell voltages, temperatures, capacity and stored fault codes. It only reads: nothing is cleared or changed. Live data pauses until it finishes, and it stops if the car moves. Values are unverified. Reports contain no location or VIN.")
        }
    }

    @ViewBuilder
    private func probeSummary(_ r: BatteryProbeReport) -> some View {
        if let why = r.stoppedEarly {
            Text("Stopped early: \(why)").font(DS.Typo.caption).foregroundStyle(Palette.warn)
        }
        row("Cells answering", "\(r.cells.count)")
        if let s = r.spreadMV, let h = r.highest, let l = r.lowest {
            row("Cell spread", "\(Fmt.num(s)) mV · high #\(h.number) · low #\(l.number)")
        }
        if let m = r.repeatabilityMV { row("Change between passes", "\(Fmt.num(m)) mV") }
        if let sum = r.cellSumV, let p = r.packV { row("Cell sum · pack", "\(Fmt.num(sum, 1)) · \(Fmt.num(p, 1)) V") }
        if let lo = r.moduleTempsC.min(), let hi = r.moduleTempsC.max() {
            row("Module temps", "\(r.moduleTempsC.count) · \(Fmt.num(lo * 9 / 5 + 32)) to \(Fmt.num(hi * 9 / 5 + 32)) °F")
        }
        if let c = r.capacityKWh { row("Capacity (car's estimate)", "\(Fmt.num(c, 1)) kWh") }
        if let codes = r.faultCodes {
            row("Battery fault codes", codes.isEmpty ? "None" : codes.map(\.code).joined(separator: ", "))
        } else {
            row("Battery fault codes", "Not readable")
        }
        if r.sweepAnswered > 0 { row("Unlisted IDs answering", "\(r.sweepAnswered)") }
    }

    @ViewBuilder
    private func abrpSection(_ model: AppModel) -> some View {
        @Bindable var model = model
        Section {
            Toggle("Send live data to ABRP", isOn: $model.abrpEnabled)
            if model.abrpEnabled {
                row("Status", model.abrpStatus.label)
                if let ok = model.abrpStatus.lastOK {
                    HStack {
                        Text("Last accepted").foregroundStyle(Palette.secondary)
                        Spacer()
                        Text(ok, style: .relative).foregroundStyle(Palette.primary).monospacedDigit()
                    }
                    .font(DS.Typo.body)
                }
                if model.abrpStatus.sentCount > 0 || model.abrpStatus.queued > 0 {
                    row("Points sent · queued", "\(model.abrpStatus.sentCount) · \(model.abrpStatus.queued)")
                }
                if model.abrpStatus.dropped > 0 {
                    row("Dropped (older than 15 min)", "\(model.abrpStatus.dropped)")
                }
                if let err = model.abrpStatus.lastError {
                    Text(err).font(DS.Typo.caption).foregroundStyle(Palette.warn)
                }
            }

            if model.abrpHasToken {
                HStack {
                    Label("User token saved", systemImage: "key.fill").foregroundStyle(Palette.primary)
                    Spacer()
                    Button("Remove", role: .destructive) { model.setABRPToken(nil) }
                        .buttonStyle(.borderless)
                }
                .font(DS.Typo.body)
            } else {
                HStack {
                    SecureField("ABRP user token", text: $abrpTokenEntry)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Save") { model.setABRPToken(abrpTokenEntry); abrpTokenEntry = "" }
                        .buttonStyle(.borderless)
                        .disabled(abrpTokenEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            switch model.abrpKeySource {
            case .build:
                row("API key", "Built in")
            case .override:
                HStack {
                    Text("API key").foregroundStyle(Palette.secondary)
                    Spacer()
                    Text("Entered on phone").foregroundStyle(Palette.primary)
                    Button("Remove", role: .destructive) { model.setABRPKeyOverride(nil) }
                        .buttonStyle(.borderless)
                }
                .font(DS.Typo.body)
            case .missing:
                HStack {
                    SecureField("ABRP API key", text: $abrpKeyEntry)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("Save") { model.setABRPKeyOverride(abrpKeyEntry); abrpKeyEntry = "" }
                        .buttonStyle(.borderless)
                        .disabled(abrpKeyEntry.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }

            TextField("Car model code (optional)", text: $model.abrpCarModel)
                .textInputAutocapitalization(.never).autocorrectionDisabled()
                .font(DS.Typo.body)
        } header: {
            Text("ABRP live data")
        } footer: {
            Text("While the CX is connected and the car is awake, sends SoC, 2AB8 energy, power, speed, temps, HVAC draw, charging state and the phone's GPS position to A Better Route Planner: every 5 s driving, every 30 s while charging or climatising. Mock data is never sent. Get the user token in the ABRP app under the car's Live Data settings (generic/token option). Leave the car model empty to use the car in your ABRP profile. The token is kept in the iPhone Keychain and never written to logs.")
        }
    }

    private func logRow(_ f: SessionLog.File) -> some View {
        ShareLink(item: f.url) {
            HStack {
                Text(f.url.lastPathComponent).font(DS.Typo.body)
                Spacer()
                Text(ByteCountFormatter.string(fromByteCount: Int64(f.bytes), countStyle: .file))
                    .font(DS.Typo.caption).foregroundStyle(Palette.tertiary)
            }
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
