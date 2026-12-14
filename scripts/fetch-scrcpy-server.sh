#!/usr/bin/env bash
# Download the pinned scrcpy server (and scrcpy's LICENSE) into tools/scrcpy-server/
# and verify their SHA-256. Exits non-zero on any mismatch.
#
# The server SHA-256 is the one published with the release:
#   https://github.com/Genymobile/scrcpy/releases/download/v5.1/SHA256SUMS.txt
# (also shown as the asset digest on https://github.com/Genymobile/scrcpy/releases/tag/v5.1).
# The LICENSE hash was computed from the file at the v5.1 tag (no published checksum).
#
# Bumping the version means: change VERSION and both hashes here,
# ScrcpyProtocol.serverVersion, and re-capture the protocol fixtures.
set -euo pipefail

VERSION="5.1"
SERVER_SHA256="7adb82c9634e015df3b34d7eef44a2a0fde4cd2a5d302a886e438e47f15c1739"
LICENSE_SHA256="01c12035bf35af37241298dc7ad538eb2a07e5c940437bc6876feeaa9d1951d0"
SERVER_URL="https://github.com/Genymobile/scrcpy/releases/download/v${VERSION}/scrcpy-server-v${VERSION}"
LICENSE_URL="https://raw.githubusercontent.com/Genymobile/scrcpy/v${VERSION}/LICENSE"

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
DEST="$ROOT/tools/scrcpy-server"
mkdir -p "$DEST"

sha256_of() { shasum -a 256 "$1" | awk '{print $1}'; }

# fetch <url> <dest-file> <expected-sha256>
fetch() {
    local url="$1" out="$2" want="$3" tmp got
    if [[ -f "$out" && "$(sha256_of "$out")" == "$want" ]]; then
        echo "ok (cached): $out"
        return 0
    fi
    tmp="$(mktemp "$DEST/.download.XXXXXX")"
    trap 'rm -f "$tmp"' RETURN
    curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 -o "$tmp" "$url"
    got="$(sha256_of "$tmp")"
    if [[ "$got" != "$want" ]]; then
        echo "checksum mismatch for $url" >&2
        echo "  expected $want" >&2
        echo "  got      $got" >&2
        return 1
    fi
    mv "$tmp" "$out"
    echo "ok: $out"
}

fetch "$SERVER_URL" "$DEST/scrcpy-server-v${VERSION}" "$SERVER_SHA256"
fetch "$LICENSE_URL" "$DEST/LICENSE" "$LICENSE_SHA256"
