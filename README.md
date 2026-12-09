# Hub iPhone app

A native iPhone app around the Hub (`hub.py` + `hub_static/`).

v1 (Dec 9 2026, TestFlight from build 1): the Hub full screen in a web view the app owns.
- Real app icon, no Safari bars, opens straight to the Hub.
- The Hub link lives in the Keychain, so iOS can't clear it the way it clears a
  Home Screen web app's storage after a few days unused.
- Audio background mode + a playback audio session: the brief keeps playing with
  the screen locked and with the silent switch on.
- Links outside the Hub (news sources) open in Safari; a rotated link asks for the new one.
- The page gets `<html data-app="ios">`, the hook for native parts later.

Next (after TestFlight is live): native Brief player (offline download, lock-screen controls, synced captions),
then native Today/Week/News over the JSON API (`/api/hub/...`, Bearer token).

## Build

No Mac needed. Pushing a change under `ios/` runs `.github/workflows/ios.yml` on a
GitHub Mac runner: XcodeGen makes the project from `project.yml`, xcodebuild builds
it unsigned, and `Hub.ipa` lands on the `ios-latest` release.

## Install

Free Apple ID: Sideloadly on the PC signs and installs `Hub.ipa` (USB the first
time, Wi-Fi after). Free signing lasts 7 days, then re-sign with Sideloadly.
Paid Apple Developer account: signed builds and TestFlight, valid a year.
