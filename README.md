# ID.4 Energy (VWID4-E-DataViewer)

iOS app that reads live data from a 2023 VW ID.4 through an **OBDLink CX** (BLE) and shows Tesla-style energy use, range and trip estimates. US units only: °F, mph, Wh/mi.

Status: **skeleton**. Runs end to end on mock data. Live OBD path is written but has not touched a car yet.

## Build

```sh
open ID4Energy.xcodeproj     # open the PROJECT, not the folder
```

Pick the **ID4Energy** scheme and an iPhone simulator or your device (not "My Mac"). BLE needs real hardware.

**Signing (one time per Mac):** put your team ID in a gitignored file so Xcode never edits `project.pbxproj` (which made `git pull` fail):

```sh
cp Config/Local.xcconfig.example Config/Local.xcconfig
# edit it: DEVELOPMENT_TEAM = <your 10-char team ID>
```

Team ID: Xcode > Settings > Accounts > your Apple ID > Team (a free Personal Team works), or developer.apple.com/account > Membership details. `Config/Signing.xcconfig` includes it for both targets. **Don't pick the team in Signing & Capabilities**; if Xcode already shows your team there, leave it. If `git status` ever shows `project.pbxproj` modified, `git checkout -- ID4Energy.xcodeproj/project.pbxproj`.

The project is generated from `project.yml`. After changing it (or adding/removing files), run `brew install xcodegen && xcodegen generate` and commit the result; CI fails if they drift. `scripts/match-xcode.sh` runs after each generate and applies the edits Xcode makes on opening the project. If Xcode still changes a line, add it there.

```sh
swift test --package-path Packages/ID4Core   # core logic tests, no simulator needed
```

Requires Xcode 15.3+ / iOS 17. The app starts in **mock mode**; flip it off in Device to use the CX.

## Layout

```
Packages/ID4Core/           pure Swift, unit-tested, no UIKit/CoreBluetooth
  Telemetry.swift           TelemetrySample, ConnectionState, VehicleDataSource protocol
  PIDCatalog.swift          ECU addressing + DID decoders, loaded from JSON
  Resources/meb_catalog.json   MEB DIDs (ALL UNVERIFIED)
  BatteryProbe.swift        user-started battery health probe: request plan, read-only gate, report
  BatteryProbeCSV.swift     reads saved test reports back in, so old tests count as history
  BatteryHealth.swift       verdict, trend and known fault codes from all tests; every threshold is in BatteryGuide
  SessionLog.swift          raw adapter traffic log, one file per connection
  PredictionLog.swift       PRED lines in that log: what the app predicted, for scoring against the real drive
  ELMProtocol.swift         AT command builder + ELM/ISO-TP response parser
  PollScheduler.swift       per-DID rates, ECU grouping to minimise header switches
  EnergyModel.swift         power/speed integration, rolling Wh/mi, range
  TripEstimator.swift       TripEstimator protocol + PlaceholderTripEstimator
  PhysicsTripEstimator.swift  v0.1 physics model (aero w/ live air density + wind, rolling, cold pack, HVAC/aux kW×h)
  AirPhysics.swift          air density (temp/pressure/RH), ISA pressure, wind geometry, PTC cabin HVAC load
  Weather.swift             Open-Meteo + NWS clients, 0.1° × 30 min cache (disk), offline stale fallback
  MockVehicleDataSource.swift  physics-ish synthetic drive
  DriveCSV.swift            log row format
App/Sources/
  BLE/OBDLinkTransport.swift   CoreBluetooth: FFF0 service, FFF1 notify, FFF2 write, MTU chunking, '>' framing
  BLE/ELMSession.swift         init sequence, cached ECU select, UDS 0x22 reads
  Data/OBDVehicleDataSource.swift  poll loop, reconnect w/ backoff, throughput stats
  Logging/DriveLogger.swift    CSV per drive in Documents/drives (visible in Files app)
  AppModel.swift               @Observable store wiring source -> energy model -> logger
  LiveActivity/LiveActivityController.swift  start/update/end the drive Live Activity (local updates, throttled)
  Views/                       Live, Energy, Trip, Device
Shared/DriveActivityAttributes.swift   ActivityAttributes + ContentState, compiled into app AND extension
Widgets/Sources/               ID4Widgets extension: Lock Screen, Dynamic Island, CarPlay (.small) layouts
```

## Live Activity (Lock Screen, Dynamic Island, CarPlay)

Shows SoC, rolling 30 mi Wh/mi, and range, or projected arrival SoC while a trip is tracked (Trip → *Track on Lock Screen & CarPlay*). Auto-starts when the CX starts streaming (toggle in Device).

- **CarPlay:** iOS 26 shows third-party Live Activities on the CarPlay dashboard with no CarPlay entitlement. The extension opts into `.supplementalActivityFamilies([.small])` so CarPlay (and Apple Watch Smart Stack) get a 3-number layout instead of the compact Dynamic Island views. A full CarPlay app (templates) needs Apple's Driving Task entitlement and is out of scope.
- **Updates are local**, no APNs server. `bluetooth-central` keeps the poll loop running while locked; each sample calls `update()`, which forwards at most every 10 s (or immediately on link up/down). Stale date is 2 min, so a dead link greys the activity out.
- **Gotchas:** ActivityKit only *starts* an activity from the foreground (auto-start retries when the app becomes active). Max lifetime is ~8 h active. Swiping it away suppresses auto-start until the next connection. The extension targets iOS 18+; the app still runs on 17 without the activity.
- **Signing (free Personal Team works):** the extension is a second bundle ID, `com.jiminewlander.id4energy.widgets`. Both targets (ID4Energy and ID4Widgets) get the team from `Config/Local.xcconfig` (see Build). No App Group, push, or special entitlement is needed, because all data rides in the activity's `ContentState`. Free-team limits still apply: re-run from Xcode every 7 days, and the extension counts toward the 10 App IDs / 7 days limit.

## Weather

Trip screen pulls the forecast for the phone's location (city-level, When-In-Use) and averages it over the trip's hours: temp, 10 m wind × 0.7 height factor, surface pressure → air density. *Apply* seeds the sliders; pick a heading to turn wind into a head/tailwind, or leave *Any* and the model charges the direction-averaged cost (v² + w²/2).

- **Sources:** Open-Meteo (no key) first, NWS `/points → forecastHourly` as US backup (no pressure, so ISA at grid elevation). `WeatherService(openMeteoBase:)` takes a self-hosted Open-Meteo URL for the homelab.
- **Cost:** cached per 0.1° cell, network at most every 30 min per cell; cache persists in Caches so a no-signal start still has the last forecast (≤24 h, shown as *Offline*).
- **No weather at all:** density falls back to ISA pressure at the last GPS altitude, else 1,620 m (ABQ).

## Destination and height

Picking a destination on the Trip screen fills in the driving distance (Apple Maps) and adds the height change from start to destination. Hills in between are not counted; that needs an elevation profile of the route.

- **Heights:** Open-Meteo's elevation API (Copernicus GLO-90, 90 m grid), one call for both ends so the map's offset cancels. If the lookup fails the estimate assumes flat and says so.
- **What leaves the phone:** the search text and both route ends go to Apple Maps. Both ends rounded to 0.001° (~100 m) go to Open-Meteo. The last 4 destinations are kept on the phone only.
- **Checked** on 29 past drives, using GPS heights: median miss 16% -> 6%, drives within 15%: 11 -> 24.

## ABRP live data

The CX is single-client BLE, so ABRP can't read it while this app is connected. Instead the app pushes what it already polls to ABRP's telemetry API (`POST api.iternio.com/1/tlm/send`, backlog via `tlm/bulk`): every 5 s while driving, every 30 s during a charge/climate session, only while connected with the car awake, never in mock mode. Code: `ID4Core/ABRPTelemetry.swift` (field mapping, queue, uploader), wiring in `AppModel` (ABRP section), UI in Device.

- **Developer API key (one-time):** free at abetterrouteplanner.com/resources/api > Manage your telemetry API keys. Put it in `Config/Local.xcconfig` as `ABRP_API_KEY = <key>` (gitignored; reaches the app via Info.plist `ABRPAPIKey`). Or paste it on the phone in Device > ABRP live data (Keychain).
- **User token:** ABRP app > your car > Live Data > generic/token option. Paste in Device > ABRP live data. Stored in the Keychain (this device only), never logged.
- **Fields:** soc (HMI 028C), soe (2AB8), power/current (+ = out of pack), voltage, speed (F40D, GPS fallback), batt/ext/cabin temp, hvac_power (0364), odometer, is_charging (energy into the pack while parked, not just "plugged"), is_dcfc, is_parked, lat/lon/elevation/heading from phone GPS (≤15 s old). capacity/soh are left out: 2AB2 includes a buffer. Optional car model code in settings; empty = the car in the token's ABRP profile.
- Offline: points queue up to 10 min / 120 points, older ones are dropped. A 401/403 or token error stops sending until the token or key changes.

## OBD notes

- Link: CX GATT per OBDLink's adapter notes (FFF0/FFF1/FFF2, max MTU 247, no queued writes). First subscribe triggers iOS pairing; the CX only allows bonding for 5 min after power-on.
- Adapter config: `ATZ ATE1 ATL0 ATS0 ATH0 ATCAF1 ATAT1 ATST64 ATI STI`, then per ECU `ATSP6|7`, `ATCP/ATSH`, `ATCRA`, `ATFCSH/ATFCSD300000/ATFCSM1`.
- **Echo stays on on purpose.** The transport only accepts a reply whose first line is the echoed command; anything else is logged as `STALE` and dropped. Without this, one leftover or late reply shifts every later reply by one request (that's what broke the first car test: the CX still had buffered OBD frames, and every DID got its neighbour's reply).
- ECUs (catalog v2): BMS `17FC007B` (V, A, SoC, temps, speed), gateway `17FC0076` (odometer, HV aux power), DC-DC `17FC00B9` (12 V), Climatronic 11-bit `746/7B0` (outside temp).
- **Raw logs:** every connection writes `Documents/obd-logs/obd-session-*.log` (TX/RX/STALE/TIMEOUT/OK/ERR lines). Share from Device → Raw OBD logs, or grab them in the Files app.
- **Predictions** are in the same log as `PRED` lines (no location in them). `start`: range shown and the Trip model's Wh/mi at 15–75 mph when the car first moves. `tick`: range (and live arrival, if a trip is tracked) every mile. `trip` / `trip-end`: a tracked trip's inputs and projection (`auto=1`: ended by itself, distance covered and stopped for 60 s). The speed curve lets a drive with no destination be scored at its real distance and speed. Mock drives and charge sessions are not logged.
- Device → Poll catalog shows per-DID last value, ok/err counts and the last error (`NRC 0x31 requestOutOfRange` = ECU doesn't know the DID, `No data` = nothing answered on that header, `Timeout` = adapter never sent a prompt).
- **Read-only.** Only service 0x22 (and 0x10 03 where an ECU requires it) is ever sent, plus 0x19 02/04/06 (read stored fault codes and their recorded details) during the battery test. It never clears codes, writes, or asks for security access.
- **Battery health** (Device → Battery health; run the test with the car on, in Park, heat/AC off): one-shot read of per-cell voltages, module temperatures, capacity, odometer, BMS software version and fault codes, turned into a verdict, cell map, trend and plain-English faults. A sweep of unlisted BMS DIDs is under Advanced. Reports go to `Documents/battery-probes/*.csv` (raw hex + decoded, no GPS, no VIN), and that folder *is* the history.
  - Limits: only VW's 70% capacity limit is official. The 50 mV cell-spread limit is a guideline from used-EV testers (Generational, Midtronics). Tests under load, at low charge or on a cold pack are never held against the battery, "Talk to your dealer" for cells or capacity takes two tests at least 12 h apart, and the trend only compares tests within 8 °C and 15% charge.
  - Fault meanings are listed per BMS part number, with a source. Anything else shows as unknown.
  - Checked on one car: a 2023 ID.4 Pro (BMS `0Z1915184J`).
- Every DID in `meb_catalog.json` is `verified: false`. Sources: evDash `CarVWID3.cpp`, WiCAN `ev_meb.json`, and the community "VW MEB UDS PIDs list". Validate SoC, V, A and temps against the car's display before trusting the numbers.

## Not in v1

Routing/charger planning, full CarPlay app / home-screen widgets, weather API (wind is a manual slider for now), self-calibrating trip model (separate workstream; plugs in via `TripEstimator`).
