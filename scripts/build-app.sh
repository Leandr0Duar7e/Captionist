#!/bin/bash
# Builds the app (Release, signed with the stable Apple Development identity, D-20/D-27)
# into build/LocalSoundSubtitles.app: the single copy that is run (PERM-02).
# Packages come only from the committed Package.resolved (S10); security checks run after the build (SEC-04..09).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT/App"
[ -f Local.xcconfig ] || { echo "App/Local.xcconfig missing: cp App/Local.xcconfig.example App/Local.xcconfig and set your Team ID"; exit 1; }
MODELS_DIR="$(awk -F' *= *' '$1=="LSS_MODELS_DIR"{sub(/[[:space:]]*\/\/.*$/, "", $2); sub(/[[:space:]]+$/, "", $2); print $2}' Local.xcconfig)"
case "$MODELS_DIR" in
  /*/) [ -d "$MODELS_DIR" ] || { echo "LSS_MODELS_DIR=$MODELS_DIR does not exist"; exit 1; } ;;
  *) echo "Set LSS_MODELS_DIR in App/Local.xcconfig to the absolute path of bench/models, ending in /:"
     echo "  LSS_MODELS_DIR = $ROOT/bench/models/"; exit 1 ;;
esac
want="$(cat "$ROOT/.xcode-version")"; have="$(xcodebuild -version | awk 'NR==1{print $2}')"
[ "$have" = "$want" ] || { echo "Xcode $have, but .xcode-version pins $want (xcodes install $want)"; exit 1; }

# S1: expected model hashes for the bundle = tracked models.json + this machine's validated Core ML pins.
python3 -I "$ROOT/scripts/gen-models-json.py" --check
python3 -I "$ROOT/scripts/gen-models-json.py" --bundle "$ROOT/App/Generated/models.json"

xcodegen generate --quiet
# S10: resolve exactly the versions in the committed Package.resolved.
SPM="LocalSoundSubtitles.xcodeproj/project.xcworkspace/xcshareddata/swiftpm"
mkdir -p "$SPM"
cp "$ROOT/Packages/LSSKit/Package.resolved" "$SPM/Package.resolved"
xcodebuild -project LocalSoundSubtitles.xcodeproj -scheme LocalSoundSubtitles -configuration "${CONFIG:-Release}" \
  -destination 'platform=macOS' -derivedDataPath "$ROOT/App/.build" -skipPackagePluginValidation \
  -disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile \
  -allowProvisioningUpdates build 2>&1 | grep -E "error:|warning: .*LocalSoundSubtitles|\*\* BUILD" || true
APP="$ROOT/App/.build/Build/Products/${CONFIG:-Release}/LocalSoundSubtitles.app"
mkdir -p "$ROOT/build"
rm -rf "$ROOT/build/LocalSoundSubtitles.app"
ditto "$APP" "$ROOT/build/LocalSoundSubtitles.app"
codesign -dv "$ROOT/build/LocalSoundSubtitles.app" 2>&1 | grep -E "Authority=Apple Development|TeamIdentifier|flags" || true
"$ROOT/scripts/check-security.sh" "$ROOT/build/LocalSoundSubtitles.app"
echo "built $ROOT/build/LocalSoundSubtitles.app"
