#!/bin/bash
# Manual re-review aid (needs network, so not part of check-security.sh): downloads Apple's
# "Creating an Audio Server Driver Plug-in" sample, checks it against the hashes pinned in
# Driver/LSSDelay/README.md, and prints the diff from Apple's NullAudio.c to our LSSDelay.c.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
URL="https://docs-assets.developer.apple.com/published/430ad6501f6f/CreatingAnAudioServerDriverPlugIn.zip"
ZIP_SHA="860334dfa9e83f2afb749a890ca5a79fc7d3d572d4e116ff9242bec458be4cb0"
SRC_SHA="8b61fb9f96c12356c7da6696a6c1bee5da73222dfb4e831aa9487244e7bf5dfc"
TMP="$(mktemp -d)"; trap 'rm -rf "$TMP"' EXIT
curl -sSfL -o "$TMP/sample.zip" "$URL"
[ "$(shasum -a 256 "$TMP/sample.zip" | cut -d' ' -f1)" = "$ZIP_SHA" ] || { echo "zip hash differs from the pin"; exit 1; }
unzip -q "$TMP/sample.zip" -d "$TMP/x"
[ "$(shasum -a 256 "$TMP/x/NullAudio.c" | cut -d' ' -f1)" = "$SRC_SHA" ] || { echo "NullAudio.c hash differs"; exit 1; }
cmp -s "$TMP/x/LICENSE.txt" "$ROOT/Driver/LSSDelay/LICENSE-Apple.txt" || { echo "LICENSE differs"; exit 1; }
echo "Apple sample verified. Diff NullAudio.c -> LSSDelay.c (every change should be marked LSS:):"
diff "$TMP/x/NullAudio.c" "$ROOT/Driver/LSSDelay/LSSDelay.c" || true
