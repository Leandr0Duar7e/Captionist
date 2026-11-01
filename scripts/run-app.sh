#!/bin/bash
# Quits any running copy and launches the single built copy through LaunchServices.
# LSS_DEV_NEMOTRON_REFERENCE=1 allows the hash-checked Nemotron stand-in until our conversion lands (D-23).
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
pkill -x LocalSoundSubtitles 2>/dev/null && sleep 1 || true
open --env LSS_DEV_NEMOTRON_REFERENCE=1 "$ROOT/build/LocalSoundSubtitles.app"
echo "launched; logs: log stream --predicate 'subsystem == \"lss\"' --level info"
