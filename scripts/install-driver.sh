#!/bin/bash
# Installs build/LSSDelay.driver (head-start mode, D-34; Apple NullAudio sample, adapted). Read this script first, then run it yourself:
#   sudo scripts/install-driver.sh <sha256 printed by scripts/build-driver.sh>
# The app never installs or removes the driver. Uninstall: sudo scripts/uninstall-driver.sh
#
# It runs as root on files your user account can write, so it trusts nothing in build/:
# the hash must match the one you pass in, the signature must be our team's, the bundle may hold
# only plain files and directories, and all checks run again on a root-only copy before it goes live.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC="$ROOT/build/LSSDelay.driver"
HAL="/Library/Audio/Plug-Ins/HAL"
DST="$HAL/LSSDelay.driver"
BIN="Contents/MacOS/LSSDelay"

[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
[ $# = 1 ] || { echo "usage: sudo $0 <sha256 from build-driver.sh>"; exit 1; }
WANT="$1"
[[ "$WANT" =~ ^[0-9a-f]{64}$ ]] || { echo "not a sha256: $WANT"; exit 1; }
TEAM="$(sed -n 's/^DEVELOPMENT_TEAM *= *\([A-Z0-9]*\).*/\1/p' "$ROOT/App/Local.xcconfig")"
[[ "$TEAM" =~ ^[A-Z0-9]{10}$ ]] || { echo "DEVELOPMENT_TEAM missing in App/Local.xcconfig"; exit 1; }
REQ="anchor apple generic and certificate leaf[subject.OU] = \"$TEAM\" and identifier \"local.lss.delay\""

check() {  # $1 = bundle
    local odd
    odd="$(find "$1" -type l -o ! -type f ! -type d)"
    [ -z "$odd" ] || { echo "refusing: links or special files in $1"; exit 1; }
    [ "$(shasum -a 256 "$1/$BIN" | cut -d' ' -f1)" = "$WANT" ] || { echo "refusing: hash of $1 differs from $WANT"; exit 1; }
    codesign --verify --strict -R="$REQ" "$1" || { echo "refusing: $1 is not signed by team $TEAM"; exit 1; }
}

[ -d "$SRC" ] || { echo "missing $SRC: run scripts/build-driver.sh first"; exit 1; }
echo "trusting team $TEAM (from App/Local.xcconfig), sha256 $WANT"
check "$SRC"

# Copy into a root-only temp dir on the same volume, check again there, then move into place.
TMP="$(mktemp -d /Library/Audio/Plug-Ins/.lssdelay.XXXXXX)"
trap 'rm -rf "$TMP"' EXIT
chmod 700 "$TMP"
ditto "$SRC" "$TMP/LSSDelay.driver"
chown -R root:wheel "$TMP/LSSDelay.driver"
chmod -R go-w "$TMP/LSSDelay.driver"
check "$TMP/LSSDelay.driver"

rm -rf "$DST"                       # never copy over an old bundle (it can be killed at load)
mv "$TMP/LSSDelay.driver" "$DST"
echo "installed $DST (sha256 $WANT, team $TEAM)"
killall coreaudiod                  # restarts the audio system: sound cuts out for a moment
