#!/bin/bash
# Builds the app (Release, signed with the stable Apple Development identity, D-20/D-27)
# into build/LocalSoundSubtitles.app: the single copy that is run (PERM-02).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/App"
[ -f Local.xcconfig ] || { echo "App/Local.xcconfig missing: cp App/Local.xcconfig.example App/Local.xcconfig and set your Team ID"; exit 1; }
want="$(cat "$ROOT/.xcode-version")"; have="$(xcodebuild -version | awk 'NR==1{print $2}')"
[ "$have" = "$want" ] || echo "warning: Xcode $have, but .xcode-version pins $want (xcodes install $want)"
xcodegen generate --quiet
xcodebuild -project LocalSoundSubtitles.xcodeproj -scheme LocalSoundSubtitles -configuration "${CONFIG:-Release}" \
  -destination 'platform=macOS' -derivedDataPath "$ROOT/App/.build" -skipPackagePluginValidation \
  -allowProvisioningUpdates build 2>&1 | grep -E "error:|warning: .*LocalSoundSubtitles|\*\* BUILD" || true
APP="$ROOT/App/.build/Build/Products/${CONFIG:-Release}/LocalSoundSubtitles.app"
mkdir -p "$ROOT/build"
rm -rf "$ROOT/build/LocalSoundSubtitles.app"
ditto "$APP" "$ROOT/build/LocalSoundSubtitles.app"
# PERM-01: the usage string must be in the built bundle.
plutil -extract NSAudioCaptureUsageDescription raw "$ROOT/build/LocalSoundSubtitles.app/Contents/Info.plist" >/dev/null \
  || { echo "PERM-01 failed: NSAudioCaptureUsageDescription missing"; exit 1; }
codesign -dv "$ROOT/build/LocalSoundSubtitles.app" 2>&1 | grep -E "Authority=Apple Development|TeamIdentifier|flags" || true
echo "built $ROOT/build/LocalSoundSubtitles.app"
