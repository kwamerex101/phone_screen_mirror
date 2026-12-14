# Android Phase 1 live smoke test (2026-12-14)

Device: Samsung Galaxy A54 (SM-A546E), Android 17 (SDK 37), 1080x2340 pixels, over USB adb.
Backend: `IMIRROR_TARGET=android`, MCP server 1.4.0. Test file: `mcp-server/test_android_live.py`.

Run with:

    IMIRROR_ANDROID_LIVE=1 IMIRROR_ANDROID_SERIAL=<serial> \
      mcp-server/.venv/bin/python -m pytest mcp-server/test_android_live.py -v -s

Result of the final run: 12 passed, 0 failed (about 175 s). Unit suites: 410 passed; the live file is skipped (12 skipped) without `IMIRROR_ANDROID_LIVE=1`.

## Checks

| Check | Result | What was seen |
|---|---|---|
| status ready | pass | ready, platform android, Android 17, SM-A546E, pixels |
| window size and orientation | pass | portrait 1080x2340; LANDSCAPE gave 2340x1080; AUTO set auto_rotate true |
| screenshot is PNG | pass | PNG magic bytes, about 210 KB in Settings |
| source text non-empty | pass | compact tree with `norm=` frames |
| launch Settings, app_state | pass | force-stopped, relaunched on the top-level list, state `foreground` |
| find_and_tap on a navigation row, then back | pass | "About phone" (reached by `ios_scroll_to`), 6 rounds, always left the list and returned |
| type `wifi` in Settings search | pass | field `AutoCompleteTextView` label `wifi` |
| type `100%sure` in Settings search | pass | field label read `100%sure` exactly, so the literal `%s` split works on a real device |
| open_url https://example.com | pass | Chrome in the foreground, then home |
| terminate Settings | pass | state `not-running` |
| recorded run | pass | `report.html` written, contains the note |
| rotation restored | pass | see below |

## Timings (ms, 5 or more samples each)

| Operation | n | Median | Range |
|---|---|---|---|
| `ios_source` (uiautomator dump) | 5 | 2510 | 2471 to 2621 |
| `ios_screenshot` (screencap) | 5 | 452 | 447 to 481 |
| `ios_find_and_tap` (dump plus tap) | 6 | 2674 | 2574 to 2740 |
| `ios_press_button("back")` | 6 | 93 | 78 to 118 |

A plain tap is not timed on its own: no harmless empty spot was allowed, so a tap is measured as part of `find_and_tap`, which is dominated by the dump (about 2.5 s). Another run showed a screenshot median of 1126 ms with 1.4 MB frames when the phone was on the launcher, so screencap cost depends on screen content.

## Behaviour that differed from expectations

- Settings search runs in another package (`com.android.settings.intelligence`, `SearchActivity`). While it is open, `ios_app_state("com.android.settings")` reports `not-running` (no Settings pid). The test only checks Settings state before opening search and after leaving it.
- The first back press in the search UI may only dismiss the keyboard, so the test presses back until the search panel is gone (at most 4).
- The search input is an `AutoCompleteTextView`, not an `EditText`, and its typed text appears in the `label` attribute.
- The Samsung launcher is portrait-only: `orientation("LANDSCAPE")` on the home screen did not rotate (one failed run, a test bug). The test now opens Settings first and polls for the rotation.
- After `orientation("AUTO")` the display stays in landscape while the phone lies flat (the sensor gives no portrait signal) until the next orientation event. `AUTO` restores the setting, not the current rotation.
- The "About phone" row is below the fold, so `ios_scroll_to` was needed (2 to 6 swipes).

## Orientation restore

Before the run: `accelerometer_rotation=1`, `user_rotation=0`. The module fixture re-applies the saved values with adb and asserts the read-back; after the final run it read `accelerometer_rotation=1`, `user_rotation=0`. These were read back again after the run, and a final nudge (auto off, user_rotation 0, auto on) returned the display to portrait with the same stored values.

## Product bugs

None found. All failures during development were test bugs (wrong field type, launcher not rotating) and were fixed in the test.

## Safety notes

Only Settings (top-level list, About phone page, search field) and a browser URL were touched. No toggles, no Developer options, Connections, Accounts or Security rows, no other app, nothing installed or sent.
