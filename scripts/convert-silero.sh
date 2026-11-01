#!/bin/bash
# Converts the official Silero VAD v6.2.3 (snakers4, PyPI silero-vad==6.2.3) to Core ML,
# compiles it, writes config.json + a sha256 manifest, and validates it against the
# official JIT and ONNX models (D-03, D-24). End to end and idempotent: re-running
# rebuilds the same outputs. See scripts/silero/README.md.
#
#   scripts/convert-silero.sh            # full run
#   SKIP_VALIDATE=1 scripts/convert-silero.sh
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENV="$ROOT/bench/.venv-silero"
PY="$VENV/bin/python"
NAME="silero-vad-v6.2.3-lss"
OUT="$ROOT/bench/models/coreml/$NAME"            # shipped: silero_vad.mlmodelc + config.json
SRC="$ROOT/bench/models/coreml/$NAME-src"         # intermediate: silero_vad.mlpackage
MANIFEST="$ROOT/bench/models/coreml/$NAME.sha256"
REPORT="$ROOT/bench/results/$NAME-validation.json"

export PYTHONHASHSEED=0   # stable protobuf metadata ordering -> reproducible .mlmodelc hashes

# 1. venv (pinned). uv cache goes to a temp dir that is removed afterwards.
UV_CACHE_DIR="$(mktemp -d -t uv-silero)"; export UV_CACHE_DIR
trap 'rm -rf "$UV_CACHE_DIR"' EXIT
if [ ! -x "$PY" ]; then
  uv venv -p 3.11 "$VENV"
fi
uv pip install -q -p "$PY" \
  "torch==2.7.0" "torchaudio==2.7.0" "coremltools==9.0" "silero-vad==6.2.3" \
  "onnxruntime==1.31.1" "numpy==2.4.6" "soundfile==0.14.0"

# 2. convert (torch re-implementation of the 16 kHz JIT submodule, weights from the official JIT)
"$PY" -I "$ROOT/scripts/silero/convert.py" --out-dir "$SRC"

# 3. compile -> $OUT/silero_vad.mlmodelc, plus config.json
rm -rf "$OUT"; mkdir -p "$OUT"
xcrun coremlc compile "$SRC/silero_vad.mlpackage" "$OUT" >/dev/null
mv "$SRC/config.json" "$OUT/config.json"
test -f "$OUT/silero_vad.mlmodelc/model.mil"

# 4. sha256 manifest (paths relative to $OUT, same format as the other coreml models)
( cd "$OUT" && find . -type f ! -name .DS_Store | LC_ALL=C sort | xargs shasum -a 256 ) > "$MANIFEST"
echo "manifest: $MANIFEST"; cat "$MANIFEST"

# 5. validate vs official JIT + ONNX on the bench media
if [ "${SKIP_VALIDATE:-0}" != "1" ]; then
  mkdir -p "$(dirname "$REPORT")"
  "$PY" -I "$ROOT/scripts/silero/validate.py" --root "$ROOT" \
    --mlmodelc "$OUT/silero_vad.mlmodelc" --json-out "$REPORT"
  echo "report: $REPORT"
fi
