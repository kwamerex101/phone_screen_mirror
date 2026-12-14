# scrcpy protocol fixtures

Real bytes from scrcpy server **v5.1** (Genymobile/scrcpy, Apache-2.0), captured on 2026-12-14 from a
Samsung Galaxy A54 (model string `SM-A546E`, Android 17) over USB with the Phase 2 launch options. Tests read
these files by path from `#filePath` (the target excludes `Fixtures`, so they are not bundled).

Server pin: `scripts/fetch-scrcpy-server.sh` (SHA-256 `7adb82c9...1739`, taken from the release's published
`SHA256SUMS.txt`, recorded in `SECURITY-AUDIT.md`). A bump of the version means re-capturing `video_head.bin`
and re-copying the vectors in `control_vectors.md`.

## Files

| file | content |
|---|---|
| `video_head.bin` | the first 29,300 bytes of the video socket, cut on a packet boundary (details below) |
| `control_vectors.md` | control message type ids, layouts, constants and byte vectors from the v5.1 sources and tests |

## How `video_head.bin` was captured

Handled by hand (a throwaway script, not committed), following spec section 4:

1. `adb -s <serial> push tools/scrcpy-server/scrcpy-server-v5.1 /data/local/tmp/scrcpy-server-imirror.jar`
2. `adb -s <serial> shell pkill -f scrcpy-server-imirror.jar` (nothing to kill, exit status 1)
3. `adb -s <serial> forward tcp:0 localabstract:scrcpy_<scid as %08x>`
4. launch, with `<scid>` a random 31-bit value in hex:

```
adb -s <serial> shell CLASSPATH=/data/local/tmp/scrcpy-server-imirror.jar app_process / com.genymobile.scrcpy.Server 5.1 \
  scid=<hex> log_level=info tunnel_forward=true audio=false control=true video_codec=h264 max_fps=60 \
  video_bit_rate=8000000 stay_awake=false power_off_on_close=false clipboard_autosync=false cleanup=true \
  send_device_meta=true send_frame_meta=true send_dummy_byte=true send_stream_meta=true max_size=480
```

**`max_size=480` was added for this capture only**, so the file holds a small low-resolution frame (220x480)
instead of a full 1080x2340 screen. The production option list has no `max_size`. A second run without
`max_size` (the exact production list) was also accepted and streamed 1080x2340; that capture was not kept.

The serial is not recorded anywhere in the repo.

Server log (the whole output; no warnings or errors):

```
[server] INFO: Device: [samsung] samsung SM-A546E (Android 17)
```

Bring-up: the forwarded local port accepted a connection immediately; the dummy byte arrived about 0.4 to 0.6 s
after launch (connect, read, retry every 100 ms). The control socket connected afterwards and stayed silent
(0 bytes) while only read, as expected with `clipboard_autosync=false`. No control message was sent to the phone.

### Listener binding (spec section 9)

While the forward was up, `lsof -nP -iTCP:<port> -sTCP:LISTEN` showed:

```
COMMAND  PID       USER   FD   TYPE  DEVICE SIZE/OFF NODE NAME
adb     3934 <user>   12u  IPv4  ...      0t0  TCP 127.0.0.1:54361 (LISTEN)
```

The listener is the adb server, bound to **127.0.0.1** only (checked on both runs).

### Layout of `video_head.bin`

| offset | size | content |
|---|---|---|
| 0 | 1 | dummy byte `00` |
| 1 | 64 | device name, `SM-A546E` then zero padding (`Build.MODEL`) |
| 65 | 4 | codec id `68 32 36 34` ("h264") |
| 69 | 12 | session packet: flags `80 00 00 00`, width 220, height 480 |
| 81 | 12 + 37 | config packet (flag bit 62 set, pts 0), SPS and PPS in Annex-B |
| 130 | 12 + 26,843 | key frame packet (bit 61 set, pts 6373757308 us) |
| 26,985 | 12 + 1,297 | first delta frame |
| 28,294 onward | 9 small delta frames | 106 bytes, then eight of 99 bytes; the file ends exactly on a packet boundary at byte 29,300 |

In total: 1 session packet, 1 config packet, 1 key frame, 10 delta frames. The payloads are Annex-B
(`00 00 00 01` start codes; the config packet starts `00 00 00 01 67 64 00 1e`: SPS, H.264 High profile level 3.0).

The frame holds real screen pixels of the phone's home screen (time, a weather widget, app icons).

## Differences from the spec found by the spike

- v5.1 renamed the server option `send_codec_meta` to `send_stream_meta`. Unknown keys are only logged as a
  warning, so the old name would silently keep the default. Spec section 4 is corrected.
- Nothing else changed: v5.1 exists, runs on the A54, and every option in the list is accepted.
- `RESET_VIDEO` exists (type 17, no payload). See `control_vectors.md`.
- Teardown was clean: `cleanup=true` removed the pushed jar from `/data/local/tmp` when the server exited, no
  scrcpy process remained, and `adb forward --list` had no entry for the phone.
