#!/usr/bin/env bash
# Build ID4Energy for an iPhone simulator, run it on mock data, and screenshot every tab
# in dark and light. Output: ./screenshots/<tab>-<appearance>.png
# Usage: scripts/sim-screenshots.sh   (macOS + Xcode only; CI runs it on every push)
set -euo pipefail

OUT=${OUT:-screenshots}
BUNDLE=com.jiminewlander.id4energy
SETTLE=${SETTLE:-25}   # seconds of mock driving before each shot so charts have data

# Newest available iPhone simulator (prefer a non-Pro/Max/Plus/SE size, 6.1"/6.3").
UDID=$(xcrun simctl list devices available -j | python3 -c '
import json, re, sys
d = json.load(sys.stdin)["devices"]
cands = []
for rt, devs in d.items():
    if "iOS" not in rt: continue
    ver = tuple(int(x) for x in re.findall(r"\d+", rt.split("iOS")[-1]))
    for x in devs:
        n = x["name"]
        if n.startswith("iPhone") and not re.search(r"Max|Plus|SE|mini|Air|e$", n):
            cands.append((ver, "Pro" not in n, n, x["udid"]))
cands.sort()
print(cands[-1][3])')
echo "Simulator: $UDID"

xcrun simctl boot "$UDID" 2>/dev/null || true
xcrun simctl bootstatus "$UDID" -b

xcodebuild build -project ID4Energy.xcodeproj -scheme ID4Energy \
  -destination "id=$UDID" -derivedDataPath build/sim \
  CODE_SIGNING_ALLOWED=NO -quiet

APP=$(find build/sim/Build/Products -maxdepth 2 -name 'ID4Energy.app' -type d | head -1)
xcrun simctl install "$UDID" "$APP"
# Pre-answer the location prompt so it does not cover every screenshot.
xcrun simctl privacy "$UDID" grant location "$BUNDLE" || true
xcrun simctl location "$UDID" set 35.0844,-106.6504 || true   # Albuquerque
xcrun simctl status_bar "$UDID" override --time "9:41" --batteryState charged --batteryLevel 100 \
  --cellularBars 4 --wifiBars 3 || true

mkdir -p "$OUT"
for appearance in dark light; do
  xcrun simctl ui "$UDID" appearance "$appearance"
  for tab in live energy trip device; do
    xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
    xcrun simctl launch "$UDID" "$BUNDLE" -startTab "$tab" -appearance "$appearance" >/dev/null
    sleep "$SETTLE"
    xcrun simctl io "$UDID" screenshot "$OUT/$tab-$appearance.png"
    echo "shot $tab-$appearance"
  done
  # Charge tab with a synthetic 120 V overnight session (plus a plugged-in preheat at the end).
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE" -startTab charge -demoCharge YES -appearance "$appearance" >/dev/null
  sleep 10
  xcrun simctl io "$UDID" screenshot "$OUT/charge-$appearance.png"
  echo "shot charge-$appearance"
  # Battery health with a made-up eight-month history.
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE" -startTab device -demoBattery YES -appearance "$appearance" >/dev/null
  sleep 10
  xcrun simctl io "$UDID" screenshot "$OUT/battery-$appearance.png"
  echo "shot battery-$appearance"
  # Trip energy chart: mock drive fast-forwarded 60 mi into a 98 mi trip.
  xcrun simctl terminate "$UDID" "$BUNDLE" 2>/dev/null || true
  xcrun simctl launch "$UDID" "$BUNDLE" -startTab trip -demoTrip YES -appearance "$appearance" >/dev/null
  sleep 10
  xcrun simctl io "$UDID" screenshot "$OUT/tripchart-$appearance.png"
  echo "shot tripchart-$appearance"
done
