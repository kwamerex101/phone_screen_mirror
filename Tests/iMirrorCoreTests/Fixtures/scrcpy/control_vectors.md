# scrcpy v5.1 control protocol vectors

Source: Genymobile/scrcpy tag `v5.1`, read at raw.githubusercontent.com/Genymobile/scrcpy/v5.1/<path>.
scrcpy is Apache-2.0, Copyright (C) Genymobile and contributors. The vectors marked
"verbatim" are copied from scrcpy's own tests; the others are derived from the
serializer by hand and cross-checked against it (marked "derived").

Files consulted:

- `server/src/main/java/com/genymobile/scrcpy/control/ControlMessage.java` (type ids)
- `server/src/main/java/com/genymobile/scrcpy/control/ControlMessageReader.java` (server-side layouts, limits)
- `server/src/test/java/com/genymobile/scrcpy/control/ControlMessageReaderTest.java`
- `app/src/control_msg.h`, `app/src/control_msg.c` (client-side serializer, constants)
- `app/tests/test_control_msg_serialize.c` (verbatim vectors)
- `app/src/mouse_sdk.c`, `app/src/input_manager.c` (how scrcpy fills the touch fields)
- `server/src/main/java/com/genymobile/scrcpy/control/Controller.java`, `PositionMapper.java`
- `server/src/main/java/com/genymobile/scrcpy/control/DeviceMessageWriter.java`, `DeviceMessage.java`

All integers are big-endian. Every client-to-server message starts with a 1-byte type.

## Type ids (client to server)

| id | name | used by iMirror |
|---|---|---|
| 0 | INJECT_KEYCODE | yes |
| 1 | INJECT_TEXT | yes |
| 2 | INJECT_TOUCH_EVENT | yes |
| 3 | INJECT_SCROLL_EVENT | yes |
| 4 | BACK_OR_SCREEN_ON | yes |
| 5 | EXPAND_NOTIFICATION_PANEL | no |
| 6 | EXPAND_SETTINGS_PANEL | no |
| 7 | COLLAPSE_PANELS | no |
| 8 | GET_CLIPBOARD | no |
| 9 | SET_CLIPBOARD | no |
| 10 | SET_DISPLAY_POWER | no |
| 11 | ROTATE_DEVICE | no |
| 12 | UHID_CREATE | no |
| 13 | UHID_INPUT | no |
| 14 | UHID_DESTROY | no |
| 15 | OPEN_HARD_KEYBOARD_SETTINGS | no |
| 16 | START_APP | no |
| 17 | RESET_VIDEO | yes (spec section 12, item 7: a v5.1 message exists) |
| 18 | CAMERA_SET_TORCH | no |
| 19 | CAMERA_ZOOM_IN | no |
| 20 | CAMERA_ZOOM_OUT | no |
| 21 | RESIZE_DISPLAY | no |
| 22 | SCAN_FILE | no |

## Layouts

### INJECT_KEYCODE (14 bytes)

`type(1)=0 | action(1) | keycode(4) | repeat(4) | metastate(4)`

- action: `AKEY_EVENT_ACTION_DOWN`=0, `UP`=1 (Android `KeyEvent.ACTION_*`).
- keycodes (Android `KeyEvent.KEYCODE_*`): HOME 3, BACK 4, DPAD_UP 19, DPAD_DOWN 20, DPAD_LEFT 21,
  DPAD_RIGHT 22, TAB 61, ENTER 66, DEL 67 (backspace), ESCAPE 111, FORWARD_DEL 112, WAKEUP 224.
  `AKEYCODE_ENTER` = 0x42 is confirmed by the verbatim vector below; the others are Android constants.
- metastate: Android `META_*` mask, 0 for none (`SHIFT_ON` 0x01, `SHIFT_LEFT_ON` 0x40).

### INJECT_TEXT (5 + n bytes)

`type(1)=1 | length(4) | utf8 bytes(length)`

- Maximum 300 **bytes** (`SC_CONTROL_MSG_INJECT_TEXT_MAX_LENGTH`, `INJECT_TEXT_MAX_LENGTH`). The scrcpy client
  truncates at a UTF-8 character boundary (`sc_str_utf8_truncation_index`); it does not split into several
  messages, so iMirror must chunk on character boundaries itself.
- The server types the text character by character through key events (`Controller.injectText`), so characters
  without a key mapping may be dropped (the server logs "Could not inject char").

### INJECT_TOUCH_EVENT (32 bytes)

`type(1)=2 | action(1) | pointerId(8) | x(4) | y(4) | screenWidth(2) | screenHeight(2) | pressure(2) | actionButton(4) | buttons(4)`

- action: Android `MotionEvent.ACTION_*`: DOWN 0, UP 1, MOVE 2, CANCEL 3.
- pointerId (signed 64-bit, `control_msg.h`): `SC_POINTER_ID_MOUSE` = -1 (0xFFFFFFFFFFFFFFFF),
  `SC_POINTER_ID_GENERIC_FINGER` = -2 (0xFFFFFFFFFFFFFFFE), `SC_POINTER_ID_VIRTUAL_FINGER` = -3
  (pinch-to-zoom helper). iMirror should use -2 for a finger. A real finger id is the SDL finger id.
- x, y, screenWidth, screenHeight: x and y are signed 32-bit pixels in the video frame; width and height are
  the current video size (the session packet size). **The server drops the event if the screen size differs
  from its current video size** (`PositionMapper.map` returns null), for example just after a rotation.
- pressure: unsigned 16-bit fixed point, `u = int(f * 65536)`, 1.0 is 0xFFFF, 0.0 is 0x0000.
- actionButton, buttons: Android `MotionEvent.BUTTON_*` masks: PRIMARY 1, SECONDARY 2, TERTIARY 4.
- How scrcpy fills a left-button mouse click (`mouse_sdk.c`, pointer id -1): DOWN with pressure 1.0,
  actionButton PRIMARY, buttons PRIMARY; MOVE with pressure 1.0, actionButton 0, buttons PRIMARY; UP with
  pressure 0.0, actionButton PRIMARY, buttons 0. A real touch (`process_touch`) sends buttons 0 and
  actionButton 0. The server treats a pointer-id -1 event with only the primary button as a finger touch.

### INJECT_SCROLL_EVENT (21 bytes)

`type(1)=3 | x(4) | y(4) | screenWidth(2) | screenHeight(2) | hscroll(2) | vscroll(2) | buttons(4)`

- hscroll and vscroll: the client accepts floats in [-16, 16], divides by 16, clamps to [-1, 1] and encodes a
  signed 16-bit fixed point value `int16 = int(f * 32768)` (1.0 becomes 0x7FFF, -1.0 becomes 0x8000).
  Example: vscroll +1.0 is 1/16, which encodes as 0x0800; -1.0 is 0xF800.
- The values are passed to Android as `AXIS_HSCROLL` and `AXIS_VSCROLL` unchanged, so positive vscroll is
  wheel-up (content moves down). The scrcpy client passes SDL's wheel deltas straight through.
- Same screen-size rule as touch.

### BACK_OR_SCREEN_ON (2 bytes)

`type(1)=4 | action(1)` with action 0 (down) or 1 (up). Server (`Controller.pressBackOrTurnScreenOn`): if the
screen is on it injects KEYCODE_BACK with the given action; if the screen is off it presses POWER, on action DOWN
only (the UP is ignored).

### RESET_VIDEO (1 byte)

`type(1)=17`, no payload. Server `Controller.resetVideo` calls
`CaptureControl.reset(RESET_REASON_CLIENT_RESET)`, which interrupts the encoder so the capture session restarts
and emits a new config packet and key frame. Not exercised in the spike (no control message was sent to the
phone), so the exact packet sequence after a reset is unverified.

## Server-to-client messages on the control socket (device messages)

Types: CLIPBOARD 0 (`type | length(4) | utf8`), ACK_CLIPBOARD 1 (`type | sequence(8)`), UHID_OUTPUT 2
(`type | id(2) | size(2) | data`).

The server sends nothing unprompted when `clipboard_autosync=false`: the only senders are the clipboard
change listener (registered only when autosync is on), the replies to GET_CLIPBOARD and SET_CLIPBOARD, and
UHID output. In the live spike (control socket connected, read-only, 8 s and 5 s) zero bytes arrived.
Even so, keep a reader draining the socket (spec section 12, item 8).

## Video socket constants (for the stream parser)

- Codec ids (`video/VideoCodec.java`): h264 = 0x68323634 ("h264"), h265 = 0x68323635 ("h265"),
  av1 = 0x00617631, vp8 = 0x00767038, vp9 = 0x00767039. Written as a 4-byte big-endian int after the device name.
  A codec id of 0 or 1 means the stream is disabled (0) or a configuration error (1), per `Streamer.writeDisableStream`.
- Device name: `DesktopConnection.sendDeviceMeta`: a fixed 64-byte field, UTF-8, truncated at a character
  boundary to at most 63 bytes, zero padded. The string is `android.os.Build.MODEL` (`Device.getDeviceName`),
  for example `SM-A546E`; it is not the marketing name and not the serial. (The server log line also shows
  the manufacturer, but only the model goes on the wire.)
- Packet header (`Streamer`): 12 bytes. Either a session header `flags(4) | width(4) | height(4)` where flags
  has the top bit set (bit 0 means client resize), or `ptsAndFlags(8) | size(4)` where bit 62 is config, bit 61
  is key frame and the low 61 bits are the pts in microseconds. Config packets always have pts bits 0.
- With `tunnel_forward=true` the server accepts the video socket first and writes the dummy byte (a single
  0x00) to the first accepted socket only; the control socket gets no dummy byte.
- Video payloads are Annex-B (start codes `00 00 00 01`); the config packet carries SPS and PPS.

## Byte vectors

Notation: hex bytes. "verbatim" = copied from `app/tests/test_control_msg_serialize.c` (v5.1).

### Keycode

- verbatim, ENTER up, repeat 5, SHIFT_ON|SHIFT_LEFT_ON (14 bytes):
  `00 01 00 00 00 42 00 00 00 05 00 00 00 41`
- derived, HOME down: `00 00 00 00 00 03 00 00 00 00 00 00 00 00`
- derived, HOME up: `00 01 00 00 00 03 00 00 00 00 00 00 00 00`
- derived, WAKEUP down (224 = 0xE0): `00 00 00 00 00 e0 00 00 00 00 00 00 00 00`

### Text

- verbatim, "hello, world!" (18 bytes): `01 00 00 00 0d 68 65 6c 6c 6f 2c 20 77 6f 72 6c 64 21`
- derived, "abc": `01 00 00 00 03 61 62 63`
- derived, "e acute" (U+00E9, 2 UTF-8 bytes): `01 00 00 00 02 c3 a9`
- verbatim (shape), 300 times "a": `01 00 00 01 2c` followed by 300 bytes 0x61 (305 bytes in total)

### Touch

- verbatim, DOWN, pointer 0x1234567887654321, (100, 200) on 1080x1920, pressure 1.0, PRIMARY/PRIMARY (32 bytes):
  `02 00 12 34 56 78 87 65 43 21 00 00 00 64 00 00 00 c8 04 38 07 80 ff ff 00 00 00 01 00 00 00 01`
- derived, finger (-2) DOWN at (540, 1170) on 1080x2340, pressure 1.0, buttons 0:
  `02 00 ff ff ff ff ff ff ff fe 00 00 02 1c 00 00 04 92 04 38 09 24 ff ff 00 00 00 00 00 00 00 00`
- derived, finger MOVE to (540, 1000):
  `02 02 ff ff ff ff ff ff ff fe 00 00 02 1c 00 00 03 e8 04 38 09 24 ff ff 00 00 00 00 00 00 00 00`
- derived, finger UP at (540, 900), pressure 0.0:
  `02 01 ff ff ff ff ff ff ff fe 00 00 02 1c 00 00 03 84 04 38 09 24 00 00 00 00 00 00 00 00 00 00`
- derived, mouse (-1) left DOWN at (540, 1170), pressure 1.0, PRIMARY/PRIMARY (what scrcpy itself sends):
  `02 00 ff ff ff ff ff ff ff ff 00 00 02 1c 00 00 04 92 04 38 09 24 ff ff 00 00 00 01 00 00 00 01`

### Scroll

- verbatim, (260, 1026) on 1080x1920, hscroll +16, vscroll -16, buttons 1 (21 bytes):
  `03 00 00 01 04 00 00 04 02 04 38 07 80 7f ff 80 00 00 00 00 01`
- derived, scroll up by 1.0 at (540, 1170) on 1080x2340, buttons 0:
  `03 00 00 02 1c 00 00 04 92 04 38 09 24 00 00 08 00 00 00 00 00`
- derived, scroll down by 1.0 at the same point:
  `03 00 00 02 1c 00 00 04 92 04 38 09 24 00 00 f8 00 00 00 00 00`

### Back or screen on

- verbatim, UP: `04 01`
- derived, DOWN: `04 00`

### Reset video

- verbatim (`test_serialize_reset_video`): `11`
