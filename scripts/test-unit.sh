#!/bin/bash
# L1 unit tests (fast, no models).
set -euo pipefail
cd "$(dirname "$0")/../Packages/LSSKit"
swift test --filter "LSSCoreTests|LSSAudioTests|LSSModelsTests|LSSSpeechTests" 2>&1 | grep -E "✘|error:|Test run"
