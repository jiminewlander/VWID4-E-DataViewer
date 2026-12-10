# ID.4 Energy (VWID4-E-DataViewer)

iOS app that reads live data from a 2023 VW ID.4 through an **OBDLink CX** (BLE) and shows Tesla-style energy use, range and trip estimates. US units only: °F, mph, Wh/mi.

Status: **skeleton**. Runs end to end on mock data. Live OBD path is written but has not touched a car yet.

## Build

```sh
open ID4Energy.xcodeproj     # open the PROJECT, not the folder
```

Pick the **ID4Energy** scheme and an iPhone simulator or your device (not "My Mac"). Set your Team under Signing & Capabilities to run on a phone; BLE needs real hardware.

The project is generated from `project.yml`. After changing it (or adding/removing files), run `brew install xcodegen && xcodegen generate` and commit the result; CI fails if they drift.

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
  ELMProtocol.swift         AT command builder + ELM/ISO-TP response parser
  PollScheduler.swift       per-DID rates, ECU grouping to minimise header switches
  EnergyModel.swift         power/speed integration, rolling Wh/mi, range
  TripEstimator.swift       TripEstimator protocol + PlaceholderTripEstimator
  MockVehicleDataSource.swift  physics-ish synthetic drive
  DriveCSV.swift            log row format
App/Sources/
  BLE/OBDLinkTransport.swift   CoreBluetooth: FFF0 service, FFF1 notify, FFF2 write, MTU chunking, '>' framing
  BLE/ELMSession.swift         init sequence, cached ECU select, UDS 0x22 reads
  Data/OBDVehicleDataSource.swift  poll loop, reconnect w/ backoff, throughput stats
  Logging/DriveLogger.swift    CSV per drive in Documents/drives (visible in Files app)
  AppModel.swift               @Observable store wiring source -> energy model -> logger
  Views/                       Live, Energy, Trip, Device
```

## OBD notes

- Link: CX GATT per OBDLink's adapter notes (FFF0/FFF1/FFF2, max MTU 247, no queued writes). First subscribe triggers iOS pairing; the CX only allows bonding for 5 min after power-on.
- Adapter config: `ATE0 ATL0 ATS0 ATH0 ATCAF1 ATAT1 ATST32`, then per ECU `ATSP6|7`, `ATCP/ATSH`, `ATCRA`, `ATFCSH/ATFCSD300000/ATFCSM1`.
- MEB BMS/gateway are 29-bit (`17FC00xx` → `17FE00xx`); some ECUs (e.g. 0x710) are 11-bit and need `10 03` first.
- **Read-only.** Only service 0x22 (and 0x10 03 where an ECU requires it) is ever sent.
- Every DID in `meb_catalog.json` is `verified: false`. Outside temp and HVAC power are placeholders and disabled until found on the car. Validate SoC, V, A and temps against the car's display before trusting the numbers. `packCurrent` sign is unconfirmed.

## Not in v1

ABRP telemetry push, routing/charger planning, CarPlay/widgets, weather API (wind is a manual slider for now), self-calibrating trip model (separate workstream; plugs in via `TripEstimator`).
