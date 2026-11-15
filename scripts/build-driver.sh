#!/bin/bash
# Builds the "LocalSoundSubtitles Delay" output-only virtual audio driver (head-start mode, D-34)
# from Driver/LSSDelay (Apple's NullAudio sample, adapted). One C file, no dependencies, no network.
# Output: build/LSSDelay.driver. Installing is done by the user: read, then sudo scripts/install-driver.sh <sha256>.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/Driver/LSSDelay"
OUT="$ROOT/build/LSSDelay.driver"

rm -rf "$OUT"; mkdir -p "$OUT/Contents/MacOS"
cp "$SRC/Info.plist" "$OUT/Contents/Info.plist"
xcrun clang -bundle -O2 -arch arm64 -mmacosx-version-min=26.0 \
  -Wall -Werror -Wno-deprecated-declarations \
  -framework CoreAudio -framework CoreFoundation \
  -o "$OUT/Contents/MacOS/LSSDelay" "$SRC/LSSDelay.c"
codesign --force --options runtime -s "Apple Development" "$OUT"
codesign --verify --strict "$OUT"
echo "built $OUT"
echo "sha256 $(shasum -a 256 "$OUT/Contents/MacOS/LSSDelay" | cut -d' ' -f1)"
