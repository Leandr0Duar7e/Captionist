#!/usr/bin/env bash
# Reproducible Core ML conversion of nvidia/nemotron-3.5-asr-streaming-0.6b at the 320 ms streaming
# config (att_context_size [56,3]). Weights come only from the official NVIDIA HF repo (DECISIONS D-03).
#
# Output: bench/models/coreml/nemotron320-lss/{encoder,decoder,joint}.mlmodelc + config.json,
#         languages.json, vocab.json, tokenizer.model
#         bench/models/coreml/nemotron320-lss.sha256 (shasum -a 256, paths relative to the model folder)
#
# Usage: scripts/convert-nemotron.sh [--skip-venv] [--skip-download] [--validate] [--keep-mlpackage]
# Needs: macOS with Xcode (xcrun coremlc), uv, ~8 GB free disk (venv ~3 GB, .nemo 2.4 GB, work ~2 GB).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BENCH="$ROOT/bench"
VENV="$BENCH/.venv-nemo"
PY="$VENV/bin/python"

HF_REPO="nvidia/nemotron-3.5-asr-streaming-0.6b"
HF_REVISION="ea30d66debe3740a08b573244286791d423d6b3e"   # 2026-10-26 main
NEMO_FILE="nemotron-3.5-asr-streaming-0.6b.nemo"
NEMO_SHA256="210214ed94039bf6bfbb9a047c7fa289628db75b103e2bf6381fa78285436a74"
NEMO_GIT_SHA="d6b28a9d1e05fba0ae4e8bd3f1a0bbc6df2051a8"   # NeMo main; 3.0.0 can't load this prompt model
PYTHON_VERSION="3.11"
TORCH_VERSION="2.7.0"           # newest torch coremltools 9.0 is tested with
COREMLTOOLS_VERSION="9.0"

HF_DIR="$BENCH/models/hf/nemotron-3.5-asr-streaming-0.6b"
OUT="$BENCH/models/coreml/nemotron320-lss"
WORK="$BENCH/models/coreml/.nemotron320-lss-work"
REF="$BENCH/models/coreml/nemotron320-aufklarer"   # third-party export, comparison only

SKIP_VENV=0; SKIP_DOWNLOAD=0; VALIDATE=0; KEEP_PKG=0
for arg in "$@"; do
  case "$arg" in
    --skip-venv) SKIP_VENV=1 ;;
    --skip-download) SKIP_DOWNLOAD=1 ;;
    --validate) VALIDATE=1 ;;
    --keep-mlpackage) KEEP_PKG=1 ;;
    *) echo "unknown option $arg" >&2; exit 2 ;;
  esac
done

step() { printf '\n==> %s\n' "$*"; }

# 1. Python env -------------------------------------------------------------------------------
if [[ $SKIP_VENV == 0 ]]; then
  step "creating $VENV (Python $PYTHON_VERSION, torch $TORCH_VERSION, coremltools $COREMLTOOLS_VERSION, NeMo @$NEMO_GIT_SHA)"
  command -v uv >/dev/null || { echo "uv not found (brew install uv)" >&2; exit 1; }
  # uv-managed CPython: a pyenv/Homebrew 3.11 can have a broken _ssl (libcrypto mismatch) that breaks downloads
  [[ -x "$PY" ]] || uv venv --managed-python --python "$PYTHON_VERSION" "$VENV"
  export VIRTUAL_ENV="$VENV"
  uv pip install --python "$PY" \
    "torch==$TORCH_VERSION" "torchaudio==$TORCH_VERSION" "coremltools==$COREMLTOOLS_VERSION" "numpy<2.3" \
    "huggingface_hub>=0.34" \
    "nemo_toolkit[asr] @ git+https://github.com/NVIDIA/NeMo.git@$NEMO_GIT_SHA"
  # NeMo's deps must not move torch off the version coremltools was tested with
  uv pip install --python "$PY" "torch==$TORCH_VERSION" "torchaudio==$TORCH_VERSION"
  uv cache prune >/dev/null 2>&1 || true
fi
"$PY" -c "import ssl, torch, coremltools; assert torch.__version__.startswith('$TORCH_VERSION'), torch.__version__; assert coremltools.__version__ == '$COREMLTOOLS_VERSION'"

# 2. Official checkpoint, pinned by commit -----------------------------------------------------
if [[ $SKIP_DOWNLOAD == 0 ]]; then
  step "downloading $HF_REPO@$HF_REVISION"
  mkdir -p "$HF_DIR"
  "$PY" - "$HF_REPO" "$HF_REVISION" "$HF_DIR" "$NEMO_FILE" <<'EOF'
import sys
from huggingface_hub import hf_hub_download
repo, rev, d, nemo = sys.argv[1:]
for f in [nemo, "config.json", "README.md", "tokenizer.json", "tokenizer_config.json"]:
    hf_hub_download(repo, f, revision=rev, local_dir=d)
EOF
fi
step "verifying $NEMO_FILE checksum"
echo "$NEMO_SHA256  $HF_DIR/$NEMO_FILE" | shasum -a 256 -c -

# 3. Convert (.mlpackage) + sidecar json ---------------------------------------------------------
step "converting (takes ~10-20 min; encoder palettization dominates)"
rm -rf "$WORK" "$OUT"
mkdir -p "$WORK" "$OUT"
"$PY" -I "$ROOT/scripts/nemotron/convert.py" --nemo "$HF_DIR/$NEMO_FILE" --out "$OUT" --work "$WORK" \
  --hf-revision "$HF_REVISION"

# 4. Compile to .mlmodelc ------------------------------------------------------------------------
step "compiling with $(xcrun coremlc version 2>/dev/null | head -1 || echo coremlc)"
for m in encoder decoder joint; do
  xcrun coremlc compile "$WORK/$m.mlpackage" "$OUT" >/dev/null
done
if [[ $KEEP_PKG == 0 ]]; then rm -rf "$WORK"; fi

# 5. Manifest ------------------------------------------------------------------------------------
step "writing $(basename "$OUT").sha256"
( cd "$OUT" && find . -type f ! -name '.DS_Store' | LC_ALL=C sort | xargs shasum -a 256 ) > "$OUT.sha256"
du -sh "$OUT"/*

# 6. Optional validation vs PyTorch (+ the reference export when present) -----------------------
if [[ $VALIDATE == 1 ]]; then
  step "validating"
  args=(--nemo "$HF_DIR/$NEMO_FILE" --ours "$OUT" --wav "$BENCH/media/fleurs/en_us_concat10.wav"
        --refjson "$BENCH/media/fleurs/en_us_concat10.json")
  [[ -d "$REF" ]] && args+=(--ref "$REF")
  "$PY" -I "$ROOT/scripts/nemotron/validate.py" "${args[@]}"
fi
step "done: $OUT"
