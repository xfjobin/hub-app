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
# Background refresh needs its task id and the fetch background mode in the built Info.plist.
BGID=$(/usr/libexec/PlistBuddy -c 'Print :BGTaskSchedulerPermittedIdentifiers:0' "$APP/Info.plist" 2>/dev/null || true)
[ "$BGID" = com.xfjobin.hub.refresh ] || { echo "Info.plist: BGTaskSchedulerPermittedIdentifiers is '$BGID'"; exit 1; }
MODES=$(/usr/libexec/PlistBuddy -c 'Print :UIBackgroundModes' "$APP/Info.plist" 2>/dev/null || true)
grep -qw fetch <<< "$MODES" || { echo "Info.plist: UIBackgroundModes lacks fetch: $MODES"; exit 1; }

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
# With EXPECT='<regex>' set (EXPECT=... run_case ...), the app log must match it instead of the audio check.
# A failed case runs once more (one timing flake must not turn main red): "PASS (retry)" or "FAIL (twice)";
# the first attempt's log is kept as Tests/out/<name>-debug-try1.txt.
# The result of each case is posted as a commit status (sim/<name>) so it can be read without the logs.
RESULTS=""
VERDICT=""
attempt() {
  local name=$1 page=$2 need=$3; shift 3
  kill $MOCK 2>/dev/null || true; sleep 0.5
  local dbg=${DEBUGFILE:-Tests/app-debug.txt}
  rm -f "$dbg"
  MOCK_STATIC="Tests/fixtures/$page" python3 Tests/mock_hub.py 8765 > "Tests/out/mock-$name.log" 2>&1 &
  MOCK=$!
  # The app starts once the mock Hub answers; the wait is printed, so a slow runner doesn't read as a broken page.
  local t0=$SECONDS
  until curl -s -o /dev/null -m 2 "$LINK"; do
    if [ $((SECONDS - t0)) -ge 60 ]; then echo "mock Hub not answering after 60 s"; break; fi
    sleep 0.5
  done
  echo "mock Hub up after $((SECONDS - t0)) s"
  xcrun simctl terminate "$UDID" com.xfjobin.hub 2>/dev/null || true
  xcrun simctl uninstall "$UDID" com.xfjobin.hub; xcrun simctl install "$UDID" "$APP"   # fresh storage per case
  xcrun simctl privacy "$UDID" grant reminders com.xfjobin.hub || true
  local launched; launched=$(date +%H:%M:%S)
  xcrun simctl launch "$UDID" com.xfjobin.hub -hubLink "$LINK" "$@"
  sleep 12; xcrun simctl io "$UDID" screenshot "Tests/out/$name-1.png"
  sleep 20; xcrun simctl io "$UDID" screenshot "Tests/out/$name-2.png"
  cp "$dbg" "Tests/out/$name-debug.txt" 2>/dev/null || echo "(no app debug log)" > "Tests/out/$name-debug.txt"
  echo "----- first requests ($name), launched $launched -----"; grep "\[mock\]" "Tests/out/mock-$name.log" | head -12 | cut -c1-110 || true
  echo "----- app audio log ($name) -----"; cat "Tests/out/$name-debug.txt"
  VERDICT=$(python3 - "$name" "$need" "${EXPECT:-}" <<'PY'
import re, sys
name, need, expect = sys.argv[1], float(sys.argv[2]), sys.argv[3]
log = open(f"Tests/out/{name}-debug.txt").read()
if expect:
    m = re.search(expect, log)
    seen = [l.split(" | ")[0][:80] for l in log.splitlines() if re.search(expect.split()[0], l)]
    saw = (seen[-1] if seen else "nothing").replace('"', "'").replace("\\", "/")
    print(("PASS" if m else "FAIL") + f" expect '{expect}'" + ("" if m else f", saw {saw}"))
    raise SystemExit
ts = [float(x) for x in re.findall(r"(?:snapshot|timeupdate#\d+) \| t=([\d.]+)", log)]
wd = log.count("watchdog:")
ok = "playing |" in log and ts and max(ts) >= need
print(("PASS" if ok else "FAIL") + f" max t={max(ts) if ts else 0:.1f} need {need:g}, watchdog {wd}x")
PY
)
}

run_case() {
  local name=$1 page=$2 need=$3; shift 3
  # A branch named test/only-<case> runs just that case (quicker while working on it).
  if [[ ${GITHUB_REF_NAME:-} == test/only-* && $name != "${GITHUB_REF_NAME#test/only-}" ]]; then return 0; fi
  local needs="t >= $need"; [ -n "${EXPECT:-}" ] && needs="log matching '$EXPECT'"
  echo "===== case $name (page $page, needs $needs) ====="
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
# 6. local notifications through the bridge: ask (provisional in test mode), schedule two for tomorrow, read them back
NOTIFY=$(cat <<'JS'
window.hubNotifyCase = () => {
  const t0 = Date.now(), pad = n => String(n).padStart(2, '0');
  const iso = d => { const o = -d.getTimezoneOffset(), a = Math.abs(o);
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}:00` +
      `${o >= 0 ? '+' : '-'}${pad(Math.floor(a / 60))}:${pad(a % 60)}`; };
  const at = h => { const d = new Date(Date.now() + 864e5); d.setHours(h, 0, 0, 0); return iso(d); };
  const bridge = (op, args = {}) => window.webkit.messageHandlers.hub.postMessage({op, ...args});
  const run = async () => {
    try {
      const r = await bridge('notify.set', {ask: true, items: [
        {id: 'test-10', at: at(10), title: 'Test at 10:00', body: 'notify test'},
        {id: 'test-19', at: at(19), title: 'Test at 19:00', body: 'notify test'}]});
      const p = await bridge('notify.pending');
      window.hubLog(`notify pending=${p.length} scheduled=${r.scheduled} status=${r.status} first=${p[0] && p[0].at}`);
    } catch (e) { window.hubLog('notify error ' + (e && e.message || e)); }
  };
  const wait = () => {
    if (window.hubLog && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hub) return run();
    if (Date.now() - t0 > 15000) return console.log('notify error page not ready');
    setTimeout(wait, 300);
  };
  wait();
};
window.hubNotifyCase();
JS
)
EXPECT='notify pending=2 scheduled=2' run_case notify hub 0 -hubNotifyTest 1 -hubTestJS "$NOTIFY"
# 7. app icon badge through the bridge: allow notifications (provisional in test mode), set 3, read it back
# (The script must not start with "(" or "{": launch arguments are read as property lists, so it would not be a string.)
BADGE=$(cat <<'JS'
window.hubBadgeCase = () => {
  const t0 = Date.now();
  // Each call gives up after 8 s, so a stuck op shows up in the log by name.
  const bridge = (op, args = {}) => Promise.race([
    window.webkit.messageHandlers.hub.postMessage({op, ...args}),
    new Promise((_, no) => setTimeout(() => no(new Error('timeout ' + op)), 8000))]);
  const run = async () => {
    try {
      const a = await bridge('notify.set', {ask: true, items: []});
      window.hubLog(`badge step notify status=${a.status}`);
      const r = await bridge('badge.set', {count: 3});
      window.hubLog(`badge step set count=${r.count} status=${r.status}`);
      await bridge('haptic', {style: 'success'});
      const n = await bridge('badge.get');
      window.hubLog(`badge=${n} set=${r.count} status=${r.status}`);
    } catch (e) { window.hubLog('badge error ' + (e && e.message || e)); }
  };
  const wait = () => {
    if (window.hubLog && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hub) return run();
    if (Date.now() - t0 > 15000) return;
    setTimeout(wait, 300);
  };
  wait();
};
window.hubBadgeCase();
JS
)
EXPECT='badge=3 ' run_case badge hub 0 -hubNotifyTest 1 -hubTestJS "$BADGE"
# 8. background refresh through the bridge: the page schedules ch:keep, bin:stale, drive:old and skips bin:skipme;
# notify.refresh fetches the mock's plan (bins and drive covered, chores not) and replaces bin: and drive: only.
BG=$(cat <<'JS'
window.hubBgCase = () => {
  const t0 = Date.now(), pad = n => String(n).padStart(2, '0');
  const iso = d => { const o = -d.getTimezoneOffset(), a = Math.abs(o);
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}:00` +
      `${o >= 0 ? '+' : '-'}${pad(Math.floor(a / 60))}:${pad(a % 60)}`; };
  const at = (h, m) => { const d = new Date(Date.now() + 864e5); d.setHours(h, m, 0, 0); return iso(d); };
  // Each call gives up after 8 s, so a stuck op shows up in the log by name.
  const bridge = (op, args = {}) => Promise.race([
    window.webkit.messageHandlers.hub.postMessage({op, ...args}),
    new Promise((_, no) => setTimeout(() => no(new Error('timeout ' + op)), 8000))]);
  const run = async () => {
    try {
      const a = await bridge('notify.set', {ask: true, skip: ['bin:skipme'], items: [
        {id: 'ch:keep', at: at(10, 0), title: 'Chores', body: 'bg test'},
        {id: 'bin:stale', at: at(18, 0), title: 'Old bin', body: 'bg test'},
        {id: 'drive:old', at: at(18, 30), title: 'Old drive', body: 'bg test'}]});
      window.hubLog(`bg step set scheduled=${a.scheduled} status=${a.status}`);
      const r = await bridge('notify.refresh');
      window.hubLog(`bg step refresh ${JSON.stringify(r)}`);
      const p = await bridge('notify.pending');
      window.hubLog('bg ids=' + p.map(x => x.id).sort().join(','));
    } catch (e) { window.hubLog('bg error ' + (e && e.message || e)); }
  };
  const wait = () => {
    if (window.hubLog && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hub) return run();
    if (Date.now() - t0 > 15000) return;
    setTimeout(wait, 300);
  };
  wait();
};
window.hubBgCase();
JS
)
EXPECT='bg ids=bin:next,ch:keep,drive:next ' run_case bgrefresh hub 0 -hubNotifyTest 1 -hubTestJS "$BG"

# 9. alerts (Alerts.swift): the kinds' buttons and level, Done (reaches the server, takes the reminder's other alerts
# along; waits its turn without network), In 1 hour (survives a new plan), a bin ticked from its alert, a tap on the
# brief's alert opens the Brief tab. The mock's plan covers bins and drive only, so ch:, rm: and brief: stay the page's.
ALERTS=$(cat <<'JS'
window.hubAlertsCase = () => {
  const t0 = Date.now(), pad = n => String(n).padStart(2, '0');
  const iso = d => { const o = -d.getTimezoneOffset(), a = Math.abs(o);
    return `${d.getFullYear()}-${pad(d.getMonth() + 1)}-${pad(d.getDate())}T${pad(d.getHours())}:${pad(d.getMinutes())}:00` +
      `${o >= 0 ? '+' : '-'}${pad(Math.floor(a / 60))}:${pad(a % 60)}`; };
  const at = (h, m) => { const d = new Date(Date.now() + 864e5); d.setHours(h, m, 0, 0); return iso(d); };
  const bridge = (op, args = {}) => Promise.race([
    window.webkit.messageHandlers.hub.postMessage({op, ...args}),
    new Promise((_, no) => setTimeout(() => no(new Error('timeout ' + op)), 8000))]);
  const item = (id, h, m) => ({id, at: at(h, m), title: id, body: 'alerts test'});
  const press = (id, action) => bridge('notify.press', {id, action, day: '2026-12-29'});
  const run = async () => {
    try {
      window.syncNotifySoon = () => {};
      await bridge('notify.set', {ask: true, items: [item('rm:aa:0', 9, 0), item('rm:aa:1', 11, 0), item('rm:offline:0', 9, 30),
        item('ch:2026-12-29', 10, 0), item('bin:2026-12-30', 19, 0), item('brief:2026-12-29', 4, 20)]});
      const st = await bridge('notify.style');
      window.hubLog(`alerts style=${typeof st.style} ${await press('rm:aa:0', 'hub.done')}`);
      window.hubLog('alerts later ' + await press('ch:2026-12-29', 'hub.later'));
      window.hubLog('alerts bin ' + await press('bin:2026-12-30', 'hub.done') + ' ' + (await bridge('notify.acts')).bins.join() + '/' + (await bridge('notify.acts')).bins.length);
      window.hubLog('alerts offline ' + await press('rm:offline:0', 'hub.done'));
      const soon = new Date(Date.now() + 2500).toISOString().slice(0, 19) + 'Z';   // two that fire now: the ticked one leaves the lock screen
      await bridge('notify.set', {items: ['rm:stay:0', 'rm:gone:0'].map(id => ({id, at: soon, title: id, body: 'alerts test'}))});
      await new Promise(r => setTimeout(r, 5000));
      const d0 = (await bridge('notify.delivered')).join();
      await bridge('notify.refresh');
      window.hubLog('alerts shown=' + d0 + ' left=' + (await bridge('notify.delivered')).join());
      await bridge('notify.set', {items: [item('ch:2026-12-31', 10, 0)]});
      const p = await bridge('notify.pending');
      window.hubLog('alerts ids=' + p.map(x => x.id).sort().join(','));
      window.hubLog('alerts tap ' + await press('brief:2026-12-29', 'tap'));
      setTimeout(() => window.hubLog('alerts tab=' + document.body.dataset.tab + ' toast=' + document.querySelector('#toast').textContent), 3500);
    } catch (e) { window.hubLog('alerts error ' + (e && e.message || e)); }
  };
  const wait = () => {
    if (window.hubLog && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.hub && document.body.dataset.tab) return run();
    if (Date.now() - t0 > 15000) return;
    setTimeout(wait, 300);
  };
  wait();
};
window.hubAlertsCase();
JS
)
EXPECT='alerts style=string sent hub.todo ts waiting=0(?s:.*)alerts later later hub.todo ts(?s:.*)alerts bin bin hub.todo ts waiting=0 2026-12-30/0(?s:.*)alerts offline queued hub.todo ts waiting=1(?s:.*)alerts shown=rm:gone:0,rm:stay:0 left=rm:stay:0(?s:.*)alerts ids=brief:2026-12-29,ch:2026-12-31,drive:next,snz:ch:2026-12-29(?s:.*)alerts tap open hub.brief active(?s:.*)alerts tab=brief toast=\S' \
  run_case alerts hub 0 -hubNotifyTest 1 -hubTestJS "$ALERTS"

# 10. PC Remote: pair with a mock PC (same protocol as remote.py in the PC connector), show its screen,
# type "hello" and read the PC's clipboard. The screenshots show the remote with a request from Claude.
python3 -m venv build/remote-venv && build/remote-venv/bin/pip install -q cryptography
build/remote-venv/bin/python Tests/mock_remote.py 8766 > Tests/out/mock-pc.log 2>&1 &
RMOCK=$!; sleep 2
RLINK=$(head -1 Tests/out/remote-link.txt)
DEBUGFILE=Tests/remote-debug.txt EXPECT='remote typed=hello(?s:.*)remote ok paired=1 frame=\d+x\d+ clip=from-pc(?s:.*)remote2 diff full=\d+ tiles=[1-9]\d* same=[1-9]\d* size=480x270(?s:.*)remote2 upload=ok 400000(?s:.*)remote2 download=ok 1800(?s:.*)remote2 sound=on(?s:.*)remote2 crypto wrongpc=1 changed=1 restart=1 sessions=[23](?s:.*)remote2 done' \
  run_case remote hub 0 -remoteTest "$RLINK"
kill $RMOCK 2>/dev/null || true
echo "----- mock PC log -----"; tail -40 Tests/out/mock-pc.log
# On test/ branches, put small copies of the remote's screenshots in the log (base64 JPEG) to look at them.
if [[ ${GITHUB_REF_NAME:-} == test/* ]]; then
  for n in 1 2; do
    [ -f "Tests/out/remote-$n.png" ] || continue
    sips -s format jpeg -s formatOptions 55 -Z 1000 "Tests/out/remote-$n.png" --out "build/remote-$n.jpg" > /dev/null
    echo "SHOT$n $(base64 -i "build/remote-$n.jpg" | tr -d '\n')"
  done
fi

# 11. Film for Claude: a made-up video (three views, French then English then both, spoken by the Mac's own voices) goes
# through the real path: sound, Whisper, pictures, then the mock Hub. -filmModel picks a smaller Whisper here; a branch
# named test/only-film uses the real one. The words, times and pictures are left in Tests/out/film-*.
film_case() {
  if [[ ${GITHUB_REF_NAME:-} == test/only-* && ${GITHUB_REF_NAME} != test/only-film* ]]; then return 0; fi
  echo "===== case film ====="
  local model=openai_whisper-base limit=420
  [[ ${GITHUB_REF_NAME:-} == test/only-film* ]] && { model=openai_whisper-large-v3-v20240930_626MB; limit=1200; }
  command -v ffmpeg > /dev/null || brew install -q ffmpeg > /dev/null 2>&1
  bash Tests/make_film.sh build/film
  local kinds="talk silent" compare=0
  [[ ${GITHUB_REF_NAME:-} == test/only-film* ]] && { kinds="talk silent noisy bangs"; compare=1; }
  for kind in $kinds; do
    kill $MOCK 2>/dev/null || true; sleep 0.5
    rm -f Tests/out/film-*.jpg Tests/out/film-meta.json
    MOCK_STATIC="Tests/fixtures/hub" python3 Tests/mock_hub.py 8765 > "Tests/out/mock-film.log" 2>&1 &
    MOCK=$!
    local log="$PWD/Tests/out/film-$kind.txt"; rm -f "$log"
    xcrun simctl terminate "$UDID" com.xfjobin.hub 2>/dev/null || true
    [ $kind = talk ] && { xcrun simctl uninstall "$UDID" com.xfjobin.hub; xcrun simctl install "$UDID" "$APP"; }
    xcrun simctl privacy "$UDID" grant reminders com.xfjobin.hub || true
    if [ $kind = talk ]; then      # the camera button on the page
      xcrun simctl launch "$UDID" com.xfjobin.hub -hubLink "$LINK"; sleep 12
      xcrun simctl io "$UDID" screenshot "Tests/out/film-$kind-0.png"; xcrun simctl terminate "$UDID" com.xfjobin.hub
    fi
    local t0=$SECONDS shots=0
    xcrun simctl launch "$UDID" com.xfjobin.hub -hubLink "$LINK" -filmTest "$PWD/build/film/$kind.mov" -filmModel "$model" -filmCompare $compare -filmLog "$log"
    until grep -qE "sent words=(ready|none|failed)|failed:" "$log" 2>/dev/null; do
      if [ $((SECONDS - t0)) -ge $limit ]; then echo "no result after $limit s"; break; fi
      if [ $shots = 0 ] && [ $((SECONDS - t0)) -ge 15 ]; then shots=1; xcrun simctl io "$UDID" screenshot "Tests/out/film-$kind-1.png"; fi
      sleep 2
    done
    sleep 3; xcrun simctl io "$UDID" screenshot "Tests/out/film-$kind-2.png"
    echo "film $kind took $((SECONDS - t0)) s with $model"; cat "$log" 2>/dev/null; cat Tests/out/film-meta.json 2>/dev/null; echo
    local verdict; verdict=$(python3 Tests/check_film.py $kind || true)
    echo "film-$kind: $verdict"; RESULTS="$RESULTS""film-$kind: $verdict"$'\n'
    if [ -n "${GITHUB_TOKEN:-}" ]; then
      local state=success; [[ $verdict == PASS* ]] || state=failure
      curl -s -o /dev/null -X POST -H "Authorization: Bearer $GITHUB_TOKEN" \
        "https://api.github.com/repos/$GITHUB_REPOSITORY/statuses/$GITHUB_SHA" \
        -d "$(python3 -c 'import json,sys; print(json.dumps({"state": sys.argv[1], "context": sys.argv[2], "description": sys.argv[3][:130]}))' $state "sim/film-$kind" "$verdict")" || true
    fi
    if [[ ${GITHUB_REF_NAME:-} == test/* ]]; then
      for f in Tests/out/film-$kind-*.png Tests/out/film-[0-9]*.jpg; do
        [ -f "$f" ] || continue
        sips -s format jpeg -s formatOptions 50 -Z 700 "$f" --out build/shot.jpg > /dev/null
        echo "SHOT $kind $(basename "$f") $(base64 -i build/shot.jpg | tr -d '\n')"
      done
    fi
  done
}
film_case

echo "===== results ====="; printf "%s" "$RESULTS"
if printf "%s" "$RESULTS" | grep -q ": FAIL"; then exit 1; fi
