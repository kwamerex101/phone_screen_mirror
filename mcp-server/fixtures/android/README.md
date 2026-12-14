# Android adb fixtures

Real adb output, scrubbed (see below), captured from a physical device, used by the unit tests for the Android backend parsers. No device is needed to run the tests.

- Device: Samsung Galaxy A54 (SM-A546E), Android 17, SDK 37
- Captured: 2026-12-14 with adb 37.0.1
- Display: 1080x2340 physical, no size override, rotation 0 portrait, 1 landscape

## Files

| File | Source command |
| --- | --- |
| `devices.txt` | `adb devices` |
| `wm_size.txt` | `adb exec-out wm size` |
| `wm_size_override.txt` | Hand-made: `wm_size.txt` plus an `Override size: 720x1560` line (the phone has no override) |
| `dumpsys_display.txt` | `adb exec-out dumpsys display`, portrait, kept whole |
| `dumpsys_display_landscape.txt` | Same, landscape (`mCurrentOrientation=1`) |
| `dumpsys_window_focus.txt` | `adb exec-out dumpsys window` filtered with `grep -E 'mCurrentFocus\|mFocusedApp'`, portrait |
| `dumpsys_window_focus_landscape.txt` | Same, landscape |
| `dumpsys_power_awake.txt` | `adb shell dumpsys power`, first lines (`mWakefulness=Awake`), screen on, battery level line removed |
| `dumpsys_window_keyguard_hidden.txt` | `adb shell dumpsys window`, the DisplayPolicy lines around `isKeyguardShowing=false`, unlocked phone |
| `getprop.txt` | `adb exec-out getprop`, trimmed to `ro.product.model`, `ro.product.manufacturer`, `ro.build.version.release`, `ro.build.version.sdk` |
| `ui_list.xml` | `uiautomator dump` of the Settings app, portrait (`rotation="0"`) |
| `ui_landscape.xml` | `uiautomator dump` of Settings, landscape (`rotation="1"`) |
| `ui_permission_dialog.xml` | `uiautomator dump` of a runtime permission prompt: "Allow YouTube to send you notifications?" (notification permission), package `com.google.android.permissioncontroller`, buttons `Allow` (`permission_allow_button`) and `Don't allow` (`permission_deny_button`) |

## Notes

- The asleep and locked cases of the screen-state parser have no fixture: they are the awake fixtures with `mWakefulness=Asleep` or `isKeyguardShowing=true`, edited inline in the tests (the phone was not locked to capture them).
- `ui_list.xml` and `ui_landscape.xml` show the Developer options page of Settings (a SubSettings screen), not the top-level Settings list, because that was the page Settings resumed on. It is still a real Settings list with scrollable rows.
- Rotation fields on this device: `dumpsys display` carries `mCurrentOrientation` (0 portrait, 1 landscape); the physical `DisplayDeviceInfo` `rotation 0` stays 0 in both. `wm size` reports the physical size in both orientations. The uiautomator root `<hierarchy rotation="N">` also carries it.
- Dumps were collected with `adb exec-out` to avoid CRLF conversion. uiautomator wrote to `/data/local/tmp/imirror_dump.xml`, deleted afterwards.

## Scrubbed

- Device serial replaced with `R5CT00000000` everywhere.
- The built-in display unique id and port id replaced with `1111111111111111111`.
- A grep for emails, phone numbers and the serial found nothing else personal. No Wi-Fi or Bluetooth names appeared in the captured pages. The Settings pages captured contain no account name, so no other placeholders were needed.
