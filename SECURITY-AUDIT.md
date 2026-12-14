# Dependency Security Audit

Record of every third-party dependency introduced, how it was vetted, and the
residual risk accepted. Re-run the scans on every version bump.

Scanner: `osv-scanner` 2.6.0 (Google, OSV database). Toolchain: Go 1.27.1.
Audit date: 2026-10-09.

## Policy (enforced)

Source-available · pinned to exact tag **and** verified commit hash · scanned
with `osv-scanner` · built from source (no prebuilt-binary trust) · loopback-only
at runtime. No `curl | sh`, no unsigned binaries.

## Dependencies

### WebDriverAgent — appium/WebDriverAgent
- Version: **v16.14.2**, commit `d15c0b2dbaa850fa712fba817e51cf8d5026d9f2` (verified).
- License: Apache-2.0.
- Role: on-device XCUITest control app (runs on the iPhone).
- Scan result: **No issues found.**
- Build: by the user in Xcode, signed with their paid Apple Developer account.
- Since v14 the project's deployment floor is iOS 15.0 (was 12.0). The build
  scripts' `proj_floor` follows it.

### go-ios — danielpaulus/go-ios
- Version: **v1.3.2**, commit `2fb34682ef12db97c9fafdf99f1dd1d3522604ad` (verified).
- License: MIT.
- Role: USB transport — tunnel (iOS 17+), launch WDA, forward port 8100. Runs on
  the Mac. We build ONLY the root `ios` CLI; the `ncm/` and `restapi/`
  submodules are not built or run.
- Built from source with `GOWORK=off` (root module only), cross-compiled for
  both `arm64` and `amd64` (`CGO_ENABLED=0`) and `lipo`-merged into a universal2
  binary by `scripts/build-go-ios.sh` — still source-built, no prebuilt-binary
  trust. Patched transitive deps (only crypto and net are pinned; Go's
  minimum-version selection raises the rest):

  | Package | Pinned in tag | Patched to | Status |
  |---|---|---|---|
  | golang.org/x/crypto | 0.52.0 | 0.57.0 | ✅ fixed (one residual, see below) |
  | golang.org/x/net | 0.55.0 | 0.60.0 | ✅ fixed |
  | golang.org/x/text | 0.37.0 | 0.42.0 | ✅ fixed |
  | golang.org/x/mod | 0.35.0 | 0.41.0 | ✅ fixed |
  | golang.org/x/sys | 0.45.0 | 0.48.0 | ✅ fixed |
  | stdlib | go 1.26.0 directive | built w/ Go 1.27.1 | ✅ moot (newer than all fixes) |
  | github.com/quic-go/quic-go | 0.59.1 | 0.59.1 | ✅ fixed upstream |

  The quic-go 0.49.1 residual recorded for v1.1.0 is gone: go-ios v1.3.x moved
  to the `quic.Conn` API and ships quic-go 0.59.1, past every listed advisory.

#### Residual risk: GO-2026-5932 (x/crypto/openpgp)
Flagged against every x/crypto version: the `openpgp` package is deprecated
and has no fix. **Accepted because** nothing in the built root module imports
`golang.org/x/crypto/openpgp` (verified by grep), so the vulnerable code is not
compiled into the binary. The `restapi/` submodule has many stale-dep findings
but is not built or shipped.

### scrcpy server (Genymobile/scrcpy v5.1, Apache-2.0)
- Pushed to the phone and run by the Android mirror (`app_process`, shell user).
  Never built from source here: the release asset `scrcpy-server-v5.1` is
  downloaded by `scripts/fetch-scrcpy-server.sh` into `tools/scrcpy-server/`.
- **Pinned SHA-256** `7adb82c9634e015df3b34d7eef44a2a0fde4cd2a5d302a886e438e47f15c1739`
  (734514 bytes). Source of the checksum: the release's published
  `https://github.com/Genymobile/scrcpy/releases/download/v5.1/SHA256SUMS.txt`,
  which agrees with the asset digest GitHub shows for the release. The release
  `SHA256SUMS.txt.asc` PGP signature was not verified (no scrcpy signing key is
  trusted on this machine). The script exits non-zero on a mismatch.
- `LICENSE` is fetched from the `v5.1` tag
  (`https://raw.githubusercontent.com/Genymobile/scrcpy/v5.1/LICENSE`); scrcpy
  publishes no checksum for it, so the pinned SHA-256
  `01c12035bf35af37241298dc7ad538eb2a07e5c940437bc6876feeaa9d1951d0` was computed
  from the file at the tag.
- The server only listens on a per-session abstract socket on the phone; the Mac
  reaches it through `adb forward` bound to 127.0.0.1 (listener verified with
  `lsof` during the spike, see `Tests/iMirrorCoreTests/Fixtures/scrcpy/README.md`).
- What runs on the phone: only that one jar, via `app_process` as the adb shell
  user, with no root. It is pushed to `/data/local/tmp/scrcpy-server-imirror.jar`
  and scrcpy's own `cleanup=true` helper deletes it when the server exits (observed
  on the Galaxy A54 in the spike). That is best effort on the phone: after a hard
  kill the jar may be left behind, and the next launch overwrites it. iMirror
  installs no APK and changes no phone settings.
- Cleanup: iMirror removes the `adb forward` when the session stops or the app quits,
  the server child is terminated, and a stale server from a previous session is
  killed before the next launch.
- The protocol requires an exact client/server version match, so a bump means
  changing the script, `ScrcpyProtocol.serverVersion`, and the captured fixtures.

## Runtime security

- WDA's HTTP server (:8100) has **no authentication**. Only ever reached over
  USB-forwarded loopback. iMirror's WDAClient hard-rejects any non-127.0.0.1 host.
- Control is OFF by default; the user must explicitly connect + enable it.
