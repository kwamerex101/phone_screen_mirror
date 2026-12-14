# Changelog

## 0.10.0 - 2026-12-14

- Mirror and control a USB-connected Android phone in the main window. It shows
  live video and takes click, drag, scroll wheel, typing, Home, Back (right-click
  also goes Back), and screenshots. It also embeds in Warp.
- Pick the phone automatically. When an iPhone and an Android phone are both
  connected, a toolbar switch chooses which one to mirror.
- Bundle the scrcpy 5.1 server (Apache-2.0, checksum-pinned) and its license. The
  app pushes it to the phone over adb and reaches it through a loopback-only
  forward. Install adb with `brew install --cask android-platform-tools`.
- Not yet supported on Android: audio, wireless debugging, and live-streamed
  drags (a drag is sent when you release the mouse). Typing characters that
  scrcpy's text injection cannot produce (some accented letters, emoji) may be
  dropped silently; plain text types fine.
- New background work: the app checks for devices every 2 seconds, lists iPhones
  through go-ios at launch, and, on a Mac with adb installed, polls adb, which
  starts adb's background server if it is not already running.

### MCP server and install

- Add an Android row to the MCP install section in Settings. It registers an
  `imirror-android` server and writes `IMIRROR_ADB` into the config when it
  finds adb.
- Update the bundled MCP server to 1.4.0 (see below).

### MCP server 1.4.0

- Add an `imirror-android` profile (`IMIRROR_TARGET=android`) that drives one
  USB-connected Android phone over adb. It was developed against a Samsung
  Galaxy A54 on Android 17. No live-device verification has been recorded yet.
- Add 30 platform-neutral `device_*` tools on every profile. The `ios_*` names
  stay on the `imirror` and `imirror-sim` profiles as deprecated aliases, to be
  removed in 1.5.0.
- Show `sim_*` tools only on the simulator profile.
- Android limits: USB only (wireless debugging, `adb connect`, and remote adb
  servers are refused), `device_type` accepts ASCII only, and the clipboard
  tools are unsupported for now.

## 0.9.0 - 2026-11-08

- Redesign the Settings popover with glass styling and two control mode cards.
- Default to Direct USB for live video. Set up Wired Control to tap, swipe, type,
  and go Home without WebDriverAgent on supported Apple silicon Macs with
  macOS 27, Xcode 27, and an iPhone on iOS 27 or later.
- Keep WebDriverAgent available for XCTest control and accessibility tools.
- Route wired touches to the active screen on devices with multiple displays.
- Omit the experimental Bluetooth control option after pairing tests on the Duo.
- Correct the runner build target for Xcode SDKs with a minimum of iOS 15.

## 0.8.0 - 2026-11-06

- Add native USB video capture with direct AVFoundation preview. One tested
  phone averaged about 55 FPS; an isolated capture probe reached 59.4 FPS.
  Frame rates vary with device and workload.
- Adapt the preview to the phone's current screen size and orientation, with
  refreshed touch geometry after display changes.
- Keep WDA MJPEG video as a fallback and correct its stream orientation.
- Retain only the newest pending video update while the UI is busy. Order USB
  availability and frame updates together, and reject ambiguous multi-phone
  USB capture so video and control do not select different phones.
- Fix a window-close crash caused by a deferred callback accessing a released
  window, and cancel callbacks during shutdown.
- Recover MJPEG connections when their forwarded port becomes available later.
- Preserve actionable runner-install errors and classify the complete installer
  output before shortening it for display.
- Preserve video while WDA control reconnects. Avoid redundant XML snapshots
  after a classified WDA source transport failure.
- Improve runner builds for current Xcode SDKs and retain the correct signing
  identity when branding a runner built for another team.
- Update the bundled MCP server to 1.3.1.

Fast USB capture may route iPhone audio to the Mac. iMirror does not add audio
playback. WDA control still requires a runner signed for the connected device.
