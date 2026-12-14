# Android mirror window (Phase 2): live smoke check

Date: 2026-12-14. Phone: Samsung Galaxy A54 (SM-A546E), Android 17, USB.
Build: dev build from `claude/android-mirror-phase2` via `scripts/run.sh`, iMirror 0.10.0.
Server: scrcpy-server v5.1 (pinned, checksum verified), launched as `scrcpy-imirror`.

## Results

| Check | Result | How it was checked |
|---|---|---|
| Video appears after launch | Pass | Window showed the live home screen; adb forward up 7 s after app launch (includes app start and the 2 s device poll) |
| Server runs under its nice name | Pass | `ps` on the phone showed process `scrcpy-imirror` |
| Loopback-only tunnel | Pass | `adb forward --list` showed `tcp:<port> localabstract:scrcpy_<scid>`; listener on 127.0.0.1 (spike) |
| Control toggle, click, typing | Pass | User |
| Trackpad scroll speed and direction | Pass | User ("scroll feels fine") |
| Rotation keeps touches aligned | Pass | User |
| Screenshot toolbar button | Pass | User |
| Home, Back, right-click Back | Pass | User |
| Unplug and replug | Pass | User |
| Settings leads with Android while mirroring | Pass | Controller screenshot after the round 3 fix |
| Phase 1 MCP while mirroring | Pass | `device_status` (platform android, screen awake) and `device_screenshot` returned while the mirror ran |
| Switch from iPhone to Android with both connected | Pass | User, using the toolbar switch |
| Quit leaves the phone clean | Pass | After Cmd+Q equivalent: no scrcpy process, no adb forward, pushed jar deleted by `cleanup=true` |

## Changes made during the check

- Settings now orders its groups by the active phone (user feedback).
- The adb path in Settings is shown in `~` form, which also keeps the account name out of screenshots.

## Not measured

- Glass-to-glass latency (felt responsive to the user; no instrument).
- Time to first frame after a plug-in with the app already open (only app-launch timing above).
- Switching back from Android to the iPhone was not reported; covered by unit tests.
