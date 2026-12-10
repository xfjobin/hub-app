# Hub (iPhone app)

Xavier's Hub as a native iPhone app. The Hub itself (server, JSON API, web page) lives in
`xfjobin/calendar-mcp` (`hub.py`, `hub_static/`) and is served at
https://xavier-calendar-mcp.fly.dev/hub/<token>/.

## What the app does

- The Hub full screen in a web view the app owns: real app icon, no Safari bars.
- The Hub link lives in the Keychain, so iOS can't clear it like a Home Screen web app.
- Audio background mode: the brief keeps playing with the screen locked.
- Live Reminders from the phone (EventKit) through a small bridge the page calls:
  `webkit.messageHandlers.hub.postMessage({op: "reminders" | "complete", ...})`.
- Local notifications the page schedules through the same bridge (`Hub/Notifier.swift`):
  - `notify.status` → `"authorized" | "provisional" | "denied" | "notDetermined"`.
  - `notify.set {items: [{id, at, title, body}], ask}` → `{status, scheduled}`: replaces every pending
    notification with the items still ahead (`at` is ISO 8601 with offset; earliest first, at most 60).
    Permission is asked only when `ask: true`; before that, nothing is scheduled. Never asked at launch.
  - `notify.pending` → `[{id, at, title, body}]`, soonest first.
- Haptics and the app icon badge, same bridge:
  - `haptic {style}` → `true`; style `"light"` (default), `"medium"` or `"success"`.
  - `badge.set {count}` → `{status, count}`: sets the badge only when notifications are authorized or
    provisional (never asks); otherwise `count` is the last one stored. `badge.get` → that last count (0 if none).
- Links outside the Hub open in Safari; a rotated link asks for the new one.
- Siri and Shortcuts: "Play today's brief in Hub" opens the app and plays the newest brief; "Open Hub today" opens Today.
  For the drive, put it on the Action button: Settings > Action Button > Shortcut > Hub > Play today's brief.

## Build and ship

No Mac needed. Every push to `main` runs `.github/workflows/app.yml` on a GitHub Mac runner:

1. **build**: XcodeGen makes the project from `project.yml`, xcodebuild builds an unsigned `Hub.ipa`.
2. **simulator**: `Tests/run_sim.sh` runs the app in an iPhone simulator against
   `Tests/mock_hub.py` (a copy of the Hub page in `Tests/fixtures/hub/` plus a 45-second test
   episode), presses play, and checks the audio position advances; the `notify` case schedules two
   notifications through the bridge and reads them back; the `badge` case sets the badge to 3 and reads it back. A failed case runs once more before it counts.
3. **testflight**: archives, signs with an Apple-managed certificate and uploads to App Store
   Connect; the build shows up in TestFlight ("Me" group). Needs the repo secrets
   `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (App Store Connect API key, Admin).

When the Hub page changes in calendar-mcp, refresh the test copy:
`cp ../calendar-mcp/hub_static/index.html ../calendar-mcp/hub_static/sw.js Tests/fixtures/hub/`.

## Test hooks

`-hubLink <url>` (an http://127.0.0.1 link is allowed for tests), `-hubAutoplay YES`, `-hubTestJS '<script>'` and
`-hubIntent play|today` (acts as if the Siri intent had just run) and `-hubNotifyTest 1` (`notify.set` with
`ask: true` asks for provisional permission: no system prompt) are launch arguments used only by the simulator test.
