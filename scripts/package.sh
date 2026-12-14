#!/usr/bin/env bash
# Package iMirror as a distributable DMG.
#
# - Builds a release .app (bundles go-ios + icon).
# - Signs with a Developer ID Application identity if one is installed (hardened
#   runtime + camera entitlement, nested go-ios signed too); otherwise falls back
#   to ad-hoc signing (works locally, will warn under Gatekeeper elsewhere).
# - Builds a DMG via hdiutil.
# - Notarizes + staples if a notarytool keychain profile is provided via
#   NOTARY_PROFILE; otherwise prints the exact commands to run.
#
# Usage:
#   ./scripts/package.sh                 # auto-detect signing identity
#   NOTARY_PROFILE=ListenToMe ./scripts/package.sh   # also notarize + staple
#   WITH_WDA=build/WebDriverAgent.ipa ./scripts/package.sh
#
# One-time notary profile setup (per machine):
#   xcrun notarytool store-credentials ListenToMe \
#       --apple-id <apple-id> --team-id 6697RW78AJ   (prompts for the app-specific password)
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GOIOS="${IMIRROR_IOS_BIN:-$ROOT/tools/go-ios/bin/ios}"
if [[ -n "${IMIRROR_IOS_BIN:-}" && ( ! -f "$GOIOS" || ! -x "$GOIOS" ) ]]; then
    echo "IMIRROR_IOS_BIN is not an executable file: $GOIOS" >&2
    exit 1
fi

APP="$ROOT/build/iMirror.app"
if [[ -e "$GOIOS" && "$GOIOS" -ef "$APP/Contents/Resources/ios" ]]; then
    echo "IMIRROR_IOS_BIN must be outside the app being rebuilt." >&2
    exit 1
fi
DMG="$ROOT/build/iMirror.dmg"
ENT="$ROOT/Resources/iMirror.entitlements"

echo "==> swift build (release, universal2: arm64 + x86_64)"
swift build -c release --arch arm64 --arch x86_64
BIN="$(swift build -c release --arch arm64 --arch x86_64 --show-bin-path)/iMirror"

echo "==> assembling app"
rm -rf "$APP"; mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"
cp "$BIN" "$APP/Contents/MacOS/iMirror"
cp "$ROOT/Resources/Info.plist" "$APP/Contents/Info.plist"
[[ -f "$ROOT/Resources/AppIcon.icns" ]] && cp "$ROOT/Resources/AppIcon.icns" "$APP/Contents/Resources/AppIcon.icns"
[[ -f "$GOIOS" && -x "$GOIOS" ]] && cp "$GOIOS" "$APP/Contents/Resources/ios"

# One-DMG-everywhere gate: every shipped native binary must be universal2, or
# the DMG would silently fail to launch on one architecture. Fail loudly here,
# before signing/notarizing, rather than in a user's hands.
assert_universal() {
    local f="$1"
    local archs; archs="$(lipo -archs "$f" 2>/dev/null || true)"
    case "$archs" in
        *x86_64*arm64*|*arm64*x86_64*) echo "    universal ($archs): $f" ;;
        *) echo "NOT universal ($archs): $f" >&2
           echo "    (rebuild go-ios with scripts/build-go-ios.sh; build the app with --arch arm64 --arch x86_64)" >&2
           exit 1 ;;
    esac
}
echo "==> verifying universal binaries"
assert_universal "$APP/Contents/MacOS/iMirror"
if [[ -f "$APP/Contents/Resources/ios" ]]; then
    assert_universal "$APP/Contents/Resources/ios"
else
    echo "    WARNING: go-ios not bundled — DMG cannot drive a device on any arch" >&2
fi

# Bundle the MCP server so the in-app one-click MCP install works from a DMG.
mkdir -p "$APP/Contents/Resources/mcp-server"
cp "$ROOT/mcp-server/imirror_mcp.py" "$ROOT/mcp-server/wda_bringup.py" "$ROOT/mcp-server/android_backend.py" "$APP/Contents/Resources/mcp-server/"
mkdir -p "$APP/Contents/Resources/scripts"
cp "$ROOT/scripts/setup-coredevice.sh" "$APP/Contents/Resources/scripts/"

[[ -f "$ROOT/mcp-server/requirements.txt" ]] && \
    cp "$ROOT/mcp-server/requirements.txt" "$APP/Contents/Resources/mcp-server/" || true

# Optional: bundle a pre-signed branded WDA .ipa so first run installs it with no Xcode.
if [[ -n "${WITH_WDA:-}" ]]; then
    [[ -f "$WITH_WDA" ]] || { echo "WITH_WDA=$WITH_WDA not found" >&2; exit 1; }
    cp "$WITH_WDA" "$APP/Contents/Resources/WebDriverAgent.ipa"
    echo "    bundled WDA ipa: $WITH_WDA"
fi

# Third-party license notices (WDA BSD-3-Clause, go-ios MIT) — required for redistribution.
mkdir -p "$APP/Contents/Resources/licenses"
cp "$ROOT/tools/WebDriverAgent/LICENSE" "$APP/Contents/Resources/licenses/WebDriverAgent-LICENSE.txt" 2>/dev/null || true
cp "$ROOT/tools/go-ios/LICENSE"        "$APP/Contents/Resources/licenses/go-ios-LICENSE.txt" 2>/dev/null || true

# scrcpy server (Apache-2.0) for the Android mirror. The controller looks for exactly
# Resources/tools/scrcpy-server.jar, and the license must ship with it. Both are
# fetched and checksum-verified by scripts/fetch-scrcpy-server.sh.
SCRCPY_VERSION="$(sed -n 's/^VERSION="\(.*\)"$/\1/p' "$ROOT/scripts/fetch-scrcpy-server.sh")"
SCRCPY_SERVER="$ROOT/tools/scrcpy-server/scrcpy-server-v${SCRCPY_VERSION}"
SCRCPY_LICENSE="$ROOT/tools/scrcpy-server/LICENSE"
if [[ -z "$SCRCPY_VERSION" || ! -f "$SCRCPY_SERVER" || ! -f "$SCRCPY_LICENSE" ]]; then
    echo "scrcpy server or LICENSE missing in tools/scrcpy-server/." >&2
    echo "Run scripts/fetch-scrcpy-server.sh first." >&2
    exit 1
fi
mkdir -p "$APP/Contents/Resources/tools"
cp "$SCRCPY_SERVER"  "$APP/Contents/Resources/tools/scrcpy-server.jar"
cp "$SCRCPY_LICENSE" "$APP/Contents/Resources/licenses/scrcpy-LICENSE.txt"
for f in tools/scrcpy-server.jar licenses/scrcpy-LICENSE.txt; do
    [[ -s "$APP/Contents/Resources/$f" ]] || { echo "bundle check failed: Contents/Resources/$f missing or empty" >&2; exit 1; }
done

# Bundle the WDA source + sim bring-up script so the "iOS Simulator" Enable flow
# works from a packaged app (SimulatorController stages these into Application
# Support and runs sim-wda-up.sh from there). Mirrors the repo layout so the
# script's $ROOT-relative paths resolve. Only present when the source is vendored.
if [[ -d "$ROOT/tools/WebDriverAgent" ]]; then
    echo "==> bundling WDA source + sim scripts (for in-app simulator build)"
    mkdir -p "$APP/Contents/Resources/tools" "$APP/Contents/Resources/scripts"
    # Exclude the vendored clone's .git — tools/ is populated by `git clone`, so a
    # plain cp -R would seal WDA's whole git history into the signed app (and every
    # staged copy). rsync ships with macOS.
    rsync -a --exclude='.git' "$ROOT/tools/WebDriverAgent/" "$APP/Contents/Resources/tools/WebDriverAgent/"
    cp "$ROOT/scripts/sim-wda-up.sh"      "$APP/Contents/Resources/scripts/"
    cp "$ROOT/scripts/make_ios_icon.swift" "$APP/Contents/Resources/scripts/"
fi

# Pick a signing identity — by its SHA-1 hash, not its name. Two "Developer ID
# Application" certs with the same subject (e.g. after a renewal) make a
# name-based --sign ambiguous and codesign aborts; the hash is unique.
IDENTITY="$(security find-identity -v -p codesigning 2>/dev/null \
            | grep "Developer ID Application" | head -1 | grep -oE '[0-9A-F]{40}' | head -1 || true)"
IDENTITY_NAME="$(security find-identity -v -p codesigning 2>/dev/null \
            | grep "Developer ID Application" | head -1 | grep -oE '"[^"]+"' | tr -d '"' || true)"

if [[ -n "$IDENTITY" ]]; then
    echo "==> signing with: $IDENTITY_NAME [$IDENTITY] (hardened runtime)"
    # Sign nested helper first, then the app (deep is discouraged; sign inside-out).
    [[ -f "$APP/Contents/Resources/ios" ]] && \
        codesign --force --options runtime --timestamp --sign "$IDENTITY" "$APP/Contents/Resources/ios"
    codesign --force --options runtime --timestamp \
        --entitlements "$ENT" --sign "$IDENTITY" "$APP"
    codesign --verify --deep --strict --verbose=2 "$APP"
    SIGNED=1
else
    echo "==> no Developer ID identity found — ad-hoc signing (local use only)"
    [[ -f "$APP/Contents/Resources/ios" ]] && codesign --force --sign - "$APP/Contents/Resources/ios"
    codesign --force --sign - --entitlements "$ENT" "$APP"
    SIGNED=0
fi

echo "==> building DMG"
rm -f "$DMG"
STAGE="$(mktemp -d)"
cp -R "$APP" "$STAGE/"
cp "$ROOT/CHANGELOG.md" "$STAGE/CHANGELOG.md"
ln -s /Applications "$STAGE/Applications"
# hdiutil's own size estimate for -srcfolder can come out too small on APFS and fail
# with "No space left on device"; give it the staged size plus headroom.
STAGE_MB="$(du -sm "$STAGE" | cut -f1)"
hdiutil create -volname "iMirror" -srcfolder "$STAGE" -size "$(( STAGE_MB * 2 + 50 ))m" -ov -format UDZO "$DMG" >/dev/null
rm -rf "$STAGE"
echo "    $DMG"

if [[ "$SIGNED" == 1 ]]; then
    if [[ -n "${NOTARY_PROFILE:-}" ]]; then
        echo "==> notarizing (profile: $NOTARY_PROFILE)"
        xcrun notarytool submit "$DMG" --keychain-profile "$NOTARY_PROFILE" --wait
        echo "==> stapling"
        xcrun stapler staple "$DMG"
        xcrun stapler validate "$DMG"
        echo "Done — notarized + stapled DMG ready for distribution."
    else
        cat <<EOF
==> signed but NOT notarized. To notarize:
    xcrun notarytool submit "$DMG" --keychain-profile <profile> --wait
    xcrun stapler staple "$DMG"
(see header of this script for one-time store-credentials setup)
EOF
    fi
else
    echo "==> ad-hoc DMG built (opens locally; other Macs will see a Gatekeeper warning)."
    echo "    For distribution, install a 'Developer ID Application' cert and re-run."
fi
