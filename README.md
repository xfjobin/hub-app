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
  - `notify.set {items: [{id, at, title, body}], ask, skip}` → `{status, scheduled}`: replaces the pending
    notifications with the items still ahead (`at` is ISO 8601 with offset; earliest first, at most 60 in all),
    keeping the `drive:` and `brief:` ones only the background refresh makes and the `snz:` ones (In 1 hour). Permission is asked only when `ask: true`;
    before that, nothing is scheduled. Never asked at launch. `skip` (optional, ids) is stored: the background
    refresh won't schedule those ids (e.g. a bin night the page already knows is done).
  - `notify.pending` → `[{id, at, title, body}]`, soonest first.
  - `notify.refresh` → `{status, scheduled, kept}` or `{error}`: runs the background refresh now.
- Background refresh (`Hub/Refresher.swift`, background mode `fetch`, task `com.xfjobin.hub.refresh`): when
  the app goes to the background it asks iOS for a refresh an hour later at the earliest. **iOS decides when
  (and whether) it runs: it is not a guaranteed alert.** Each run fetches `GET <base>/api/hub/notify-plan`
  (Bearer token) — `{items: [{id, at, title, body}], parts: {bins, chores, drive}, now}` — and, for each kind
  whose part is `true` (ids `bin:`, `ch:`, `drive:`), replaces that kind's pending alerts with the plan's,
  minus the stored `skip` ids; a kind that is `false` keeps what it has. When the plan has `badge` (a count: Hub reminders due or overdue plus today's chores), the run also sets
  the app icon badge to it (same rule as `badge.set`). Never asks for permission; nothing
  changes when notifications aren't allowed, there's no link, or the server answers an error (an older
  server answers 404).
- Alerts that wait (`Hub/Alerts.swift`): reminders (`rm:`), chores (`ch:`) and bins (`bin:`) are Time Sensitive and carry
  **Done** and **In 1 hour**; they leave the lock screen once the thing is ticked, on the alert or in the Hub (`open` in the
  plan). Done posts to `/api/hub/alerts/done`, and waits for network when there is none. The Daily Brief's alert (`brief:`,
  planned by the server, times in the Hub's Settings) has **Play**. A tap opens the tab the alert is about.
  - `notify.style` → `{style: "persistent" | "temporary" | "none", timeSensitive}`: the Banner Style set in iPhone Settings
    (no app can change it); `notify.settings` opens that page; `notify.acts` → `{bins}` ticked from an alert, once.
  - Time Sensitive needs the entitlement in `project.yml`; the archive gets it through an ad-hoc signature before the export.
- Haptics and the app icon badge, same bridge:
  - `haptic {style}` → `true`; style `"light"` (default), `"medium"` or `"success"`.
  - `badge.set {count}` → `{status, count}`: sets the badge only when notifications are authorized or
    provisional (never asks); otherwise `count` is the last one stored. `badge.get` → that last count (0 if none).
- French and English (`Hub/Translator.swift`), same bridge:
  - `translate {texts, from, to}` → the texts translated on the phone with Apple's Translation framework
    (iOS 18 and later; `from: ""` detects the language). The first use of a language pair can show iOS's
    download sheet. On iOS 17, or on any error, the page asks the server (`POST /api/hub/translate`) instead.
  - `lang.set {lang}` → `true`: stores the Hub's language (`"en"` or `"fr"`) so the background refresh asks
    for `notify-plan?lang=fr` and the alerts it schedules are in French too.
- Lock on past briefs (they talk money), same bridge: `auth {reason}` → `{ok}` or `{ok: false, cancelled, error}`:
  Face ID, with the iPhone passcode as the fallback. The page keeps only the newest brief open and asks this before
  it plays an older one or shows its captions; it locks again when the app goes to the background.
- Film for Claude (`Hub/Film*.swift`), opened by the page's camera button (`film.open`), the Home Screen quick action, Siri or
  the Action button. It films right away, 1080p with sound, into the app's own folder (not Photos, not in iCloud backups).
  After stop, on the phone: Whisper large-v3-turbo writes down the words (WhisperKit; the model is one 630 MB download from
  Hugging Face, asked for only on Wi-Fi unless he says otherwise), cut at the pauses so French and English each keep their
  language; then the sharpest pictures are chosen for what he says, where he holds still, and every few seconds, without
  repeating a view. Only the words and pictures go to the Hub server (`/api/hub/film`, calendar-mcp `hub_film.py`), where
  Claude reads them with `hub_video`. Unfinished videos continue the next time the app opens.
- Links outside the Hub open in Safari; a rotated link asks for the new one.
- Siri and Shortcuts: "Play today's brief in Hub" opens the app and plays the newest brief; "Open Hub today" opens Today.
  For the drive, put it on the Action button: Settings > Action Button > Shortcut > Hub > Play today's brief.

## Build and ship

No Mac needed. Every push to `main` runs `.github/workflows/app.yml` on a GitHub Mac runner:

1. **build**: XcodeGen makes the project from `project.yml`, xcodebuild builds an unsigned `Hub.ipa`.
2. **simulator**: `Tests/run_sim.sh` runs the app in an iPhone simulator against
   `Tests/mock_hub.py` (a copy of the Hub page in `Tests/fixtures/hub/` plus a 45-second test
   episode), presses play, and checks the audio position advances; the `notify` case schedules two
   notifications through the bridge and reads them back; the `badge` case sets the badge to 3 and reads it back; the `bgrefresh` case schedules alerts through
   the page, runs `notify.refresh` against the mock's plan and checks only the covered kinds were replaced.
   The script also checks the built Info.plist has the refresh task id and the `fetch` background mode.
   A failed case runs once more before it counts.
3. **testflight**: archives, signs with an Apple-managed certificate and uploads to App Store
   Connect; the build shows up in TestFlight ("Me" group). Needs the repo secrets
   `ASC_KEY_ID`, `ASC_ISSUER_ID`, `ASC_KEY_P8` (App Store Connect API key, Admin).

When the Hub page changes in calendar-mcp, refresh the test copy:
`cp ../calendar-mcp/hub_static/index.html ../calendar-mcp/hub_static/sw.js Tests/fixtures/hub/`.

## Test hooks

`-hubLink <url>` (an http://127.0.0.1 link is allowed for tests), `-hubAutoplay YES`, `-hubTestJS '<script>'` and
`-hubIntent play|today` (acts as if the Siri intent had just run) and `-hubNotifyTest 1` (`notify.set` with
`ask: true` asks for provisional permission: no system prompt) are launch arguments used only by the simulator test.
