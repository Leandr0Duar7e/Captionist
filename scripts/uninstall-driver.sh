#!/bin/bash
# Removes the head-start driver. Run it yourself: sudo scripts/uninstall-driver.sh
# Switch the sound output back to your speakers or headphones first.
set -euo pipefail
DST="/Library/Audio/Plug-Ins/HAL/LSSDelay.driver"
[ "$(id -u)" = 0 ] || { echo "run with sudo"; exit 1; }
if [ -d "$DST" ]; then
  echo "switch the sound output back to your speakers or headphones first (sound may go silent)"
  rm -rf "$DST"; killall coreaudiod; echo "removed $DST"
else echo "not installed"; fi
