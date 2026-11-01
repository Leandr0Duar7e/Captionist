#!/bin/bash
# Quits any running copy and launches the single built copy through LaunchServices.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pkill -x LocalSoundSubtitles 2>/dev/null && sleep 1 || true
open "$ROOT/build/LocalSoundSubtitles.app"
echo "launched; logs: log stream --predicate 'subsystem == \"lss\"' --level info"
