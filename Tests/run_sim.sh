#!/bin/bash
# Simulator test: build the app for the iPhone simulator, point it at the mock Hub
# (real page, 45-second test episode), press play, and check the audio position advances.
# Leaves screenshots and the app's own audio log in ios/Tests/out/.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p Tests/out
xcodegen generate
xcodebuild -project Hub.xcodeproj -scheme Hub -configuration Debug -sdk iphonesimulator \
  -destination 'generic/platform=iOS Simulator' -derivedDataPath build/sim \
  CODE_SIGNING_ALLOWED=NO -quiet build
APP=build/sim/Build/Products/Debug-iphonesimulator/Hub.app

RUNTIME=$(xcrun simctl list runtimes -j | python3 -c '
import json, sys
r = [x for x in json.load(sys.stdin)["runtimes"] if x.get("isAvailable") and x.get("platform") == "iOS"]
print(sorted(r, key=lambda x: [int(p) for p in x["version"].split(".")])[-1]["identifier"])')
DEVTYPE=$(xcrun simctl list devicetypes -j | python3 -c '
import json, re, sys
d = [x for x in json.load(sys.stdin)["devicetypes"] if re.fullmatch(r"iPhone \d+", x["name"])]
print(sorted(d, key=lambda x: int(x["name"].split()[1]))[-1]["identifier"])')
echo "runtime $RUNTIME, device $DEVTYPE"
UDID=$(xcrun simctl create hubtest "$DEVTYPE" "$RUNTIME")
xcrun simctl boot "$UDID"
xcrun simctl bootstatus "$UDID" -b > /dev/null

TOKEN=test000000000000000000000000000000000000
python3 Tests/mock_hub.py 8765 > Tests/out/mock.log 2>&1 &
MOCK=$!
trap 'kill $MOCK 2>/dev/null || true; xcrun simctl shutdown "$UDID" || true' EXIT
sleep 1

xcrun simctl install "$UDID" "$APP"
xcrun simctl privacy "$UDID" grant reminders com.xfjobin.hub || true
xcrun simctl launch "$UDID" com.xfjobin.hub -hubLink "http://127.0.0.1:8765/hub/$TOKEN/" -hubAutoplay YES
sleep 10; xcrun simctl io "$UDID" screenshot Tests/out/1-after-play.png
sleep 15; xcrun simctl io "$UDID" screenshot Tests/out/2-later.png
cp Tests/app-debug.txt Tests/out/app-debug.txt 2>/dev/null || echo "(no app debug log)" > Tests/out/app-debug.txt
echo "----- app audio log -----"; cat Tests/out/app-debug.txt
python3 - <<'PY'
import re, sys
log = open("Tests/out/app-debug.txt").read()
ts = [float(x) for x in re.findall(r"snapshot \| t=([\d.]+)", log)]
playing = "playing |" in log
print("audio position at each snapshot:", ts, "| playing event:", playing)
if not playing:
    sys.exit("FAIL: audio never started")
if not ts or max(ts) < 5:
    sys.exit("FAIL: audio position did not advance")
print("PASS: audio plays and the position advances")
PY
