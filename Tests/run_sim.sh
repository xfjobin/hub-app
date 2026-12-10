#!/bin/bash
# Simulator test: build the app for the iPhone simulator, point it at the mock Hub
# (real page, 45-second test episode), press play, and check the audio position advances.
# Leaves screenshots and the app's own audio log in Tests/out/.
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
LINK="http://127.0.0.1:8765/hub/$TOKEN/"
MOCK=""
trap 'kill $MOCK 2>/dev/null || true; xcrun simctl shutdown "$UDID" || true' EXIT
xcrun simctl install "$UDID" "$APP"
xcrun simctl privacy "$UDID" grant reminders com.xfjobin.hub || true

# One case: a page (fixtures dir), launch arguments, and the least audio position the run must reach.
# A failed case runs once more (one timing flake must not turn main red): "PASS (retry)" or "FAIL (twice)";
# the first attempt's log is kept as Tests/out/<name>-debug-try1.txt.
# The result of each case is posted as a commit status (sim/<name>) so it can be read without the logs.
RESULTS=""
VERDICT=""
attempt() {
  local name=$1 page=$2 need=$3; shift 3
  kill $MOCK 2>/dev/null || true; sleep 0.5
  rm -f Tests/app-debug.txt
  MOCK_STATIC="Tests/fixtures/$page" python3 Tests/mock_hub.py 8765 > "Tests/out/mock-$name.log" 2>&1 &
  MOCK=$!; sleep 1
  xcrun simctl terminate "$UDID" com.xfjobin.hub 2>/dev/null || true
  xcrun simctl uninstall "$UDID" com.xfjobin.hub; xcrun simctl install "$UDID" "$APP"   # fresh storage per case
  xcrun simctl privacy "$UDID" grant reminders com.xfjobin.hub || true
  xcrun simctl launch "$UDID" com.xfjobin.hub -hubLink "$LINK" "$@"
  sleep 12; xcrun simctl io "$UDID" screenshot "Tests/out/$name-1.png"
  sleep 20; xcrun simctl io "$UDID" screenshot "Tests/out/$name-2.png"
  cp Tests/app-debug.txt "Tests/out/$name-debug.txt" 2>/dev/null || echo "(no app debug log)" > "Tests/out/$name-debug.txt"
  echo "----- app audio log ($name) -----"; cat "Tests/out/$name-debug.txt"
  VERDICT=$(python3 - "$name" "$need" <<'PY'
import re, sys
name, need = sys.argv[1], float(sys.argv[2])
log = open(f"Tests/out/{name}-debug.txt").read()
ts = [float(x) for x in re.findall(r"(?:snapshot|timeupdate#\d+) \| t=([\d.]+)", log)]
wd = log.count("watchdog:")
ok = "playing |" in log and ts and max(ts) >= need
print(("PASS" if ok else "FAIL") + f" max t={max(ts) if ts else 0:.1f} need {need:g}, watchdog {wd}x")
PY
)
}

run_case() {
  local name=$1 page=$2 need=$3; shift 3
  echo "===== case $name (page $page, needs t >= $need) ====="
  attempt "$name" "$page" "$need" "$@"
  local verdict=$VERDICT
  if [[ $verdict == FAIL* ]]; then
    echo "$name: $verdict (first try), running it once more"
    mv "Tests/out/$name-debug.txt" "Tests/out/$name-debug-try1.txt"
    attempt "$name" "$page" "$need" "$@"
    if [[ $VERDICT == FAIL* ]]; then verdict="FAIL (twice) ${VERDICT#FAIL }"; else verdict="PASS (retry) ${VERDICT#PASS }"; fi
  fi
  echo "$name: $verdict"
  RESULTS="$RESULTS$name: $verdict"$'\n'
  if [ -n "${GITHUB_TOKEN:-}" ]; then
    local state=success; [[ $verdict == FAIL* ]] && state=failure
    curl -s -o /dev/null -X POST -H "Authorization: Bearer $GITHUB_TOKEN" \
      "https://api.github.com/repos/$GITHUB_REPOSITORY/statuses/$GITHUB_SHA" \
      -d "{\"state\":\"$state\",\"context\":\"sim/$name\",\"description\":\"${verdict:0:130}\"}" || true
  fi
}

PLAY="setTimeout(() => { showTab('brief'); togglePlay(); }, 4000);"
RESUME="try { localStorage.setItem('pos:2026-12-09', '15'); localStorage.setItem('ep', '\"2026-12-09\"'); } catch (e) {}"
# 1. play from the start (the case that always worked)
run_case play-from-0 hub 5 -hubTestJS "$PLAY"
# 2. resume from a saved position, then play (before Dec 9's fix the clock froze here)
run_case resume hub 20 -hubTestJS "$RESUME $PLAY"
# 3. seek while paused (tap a caption), then play
run_case paused-seek hub 33 -hubTestJS "setTimeout(() => { showTab('brief'); seekTo(30, false); }, 4000); setTimeout(() => togglePlay(), 6000);"
# 4. seek while playing
run_case playing-seek hub 33 -hubTestJS "$PLAY setTimeout(() => seekTo(30, false), 10000);"
# 5. "Play today's brief" (Siri / Action button) on a cold launch: no test script, the app's own intent path plays it
run_case intent-play hub 5 -hubIntent play

echo "===== results ====="; printf "%s" "$RESULTS"
if printf "%s" "$RESULTS" | grep -q ": FAIL"; then exit 1; fi
