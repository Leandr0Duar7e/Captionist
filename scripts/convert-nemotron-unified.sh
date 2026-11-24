#!/usr/bin/env bash
# Reproducible Core ML conversion of nvidia/nemotron-labs-unified-asr-0.6b (OpenMDW-1.1) for the
# v0.5 windowed engine (research/20 WP3). Weights only from the official NVIDIA repo (D-03).
#
# The .nemo holds a pickle, so it is opened ONLY inside Docker with --network none, read-only
# (security rule 11-17). The container writes only model.safetensors; the config and tokenizer files are
# read on the Mac straight from the pinned .nemo tar (never model_weights.ckpt), the config's classes are
# allowlisted, and the Core ML conversion runs sandboxed (bench/scripts/sandboxed.sh).
#
# Output: bench/models/coreml/nemounified-lss/{encoder,decoder,joint}.mlmodelc + config.json,
#         languages.json, vocab.json
# Usage:  scripts/convert-nemotron-unified.sh [--skip-download] [--skip-export]
# Needs:  Docker, Xcode (xcrun coremlc), uv, ~10 GB (venv ~3 GB, .nemo 2.5 GB, image, outputs).
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BENCH="$ROOT/bench"
PY="$BENCH/.venv-nemo/bin/python"
SBX="$BENCH/scripts/sandboxed.sh"

HF_REPO="nvidia/nemotron-labs-unified-asr-0.6b"
HF_REVISION="023ce907267a09a308a5cb69239447cb3d0c1597"
NEMO_FILE="nemotron-labs-unified-asr-0.6b.nemo"
NEMO_SHA256="1718cc1b44fb8597b2356328d706a8d89f31c389ca6f2256c2e3f743c0246936"
IMAGE="lss-nemo-export:cd61689"

HF_DIR="$BENCH/models/hf/nemotron-labs-unified-asr-0.6b"
EXPORT="$BENCH/models/hf/nemounified-export"
OUT="$BENCH/models/coreml/nemounified-lss"
WORK="$BENCH/models/coreml/.nemounified-work"

NEMO_GIT_SHA="d6b28a9d1e05fba0ae4e8bd3f1a0bbc6df2051a8"   # NeMo, host side: builds the model from the trusted config
PYTHON_VERSION="3.11.14"
SKIP_DOWNLOAD=0; SKIP_EXPORT=0
for arg in "$@"; do
  case "$arg" in
    --skip-download) SKIP_DOWNLOAD=1 ;;
    --skip-export) SKIP_EXPORT=1 ;;
    *) echo "unknown option $arg" >&2; exit 2 ;;
  esac
done
step() { printf '\n==> %s\n' "$*"; }

# 0. Conversion venv: every dependency hash-pinned (scripts/nemotron/requirements.lock); NeMo alone at
#    its pinned commit with --no-deps. On the host NeMo only builds the model from the trusted config;
#    it never opens a .nemo (that happens in Docker only).
if [[ ! -x "$PY" ]]; then
  step "creating $(basename "$(dirname "$(dirname "$PY")")") (Python $PYTHON_VERSION, NeMo @$NEMO_GIT_SHA)"
  command -v uv >/dev/null || { echo "uv not found (brew install uv)" >&2; exit 1; }
  NET=1 "$SBX" uv venv --managed-python --python "$PYTHON_VERSION" "$BENCH/.venv-nemo"
  NET=1 "$SBX" uv pip sync --python "$PY" --require-hashes "$ROOT/scripts/nemotron/requirements.lock"
  NET=1 "$SBX" uv pip install --python "$PY" --no-deps \
    "nemo_toolkit[asr] @ git+https://github.com/NVIDIA/NeMo.git@$NEMO_GIT_SHA"
fi

# 1. Official checkpoint, pinned by commit and sha256 -------------------------------------------
if [[ $SKIP_DOWNLOAD == 0 ]]; then
  step "downloading $HF_REPO@$HF_REVISION"
  mkdir -p "$HF_DIR"
  NET=1 "$SBX" "$PY" -I - "$HF_REPO" "$HF_REVISION" "$HF_DIR" "$NEMO_FILE" <<'PY'
import sys
from huggingface_hub import hf_hub_download
repo, rev, d, nemo = sys.argv[1:]
for f in [nemo, "LICENSE.md", "README.md"]:
    hf_hub_download(repo, f, revision=rev, local_dir=d)
PY
fi
step "verifying $NEMO_FILE checksum"
echo "$NEMO_SHA256  $HF_DIR/$NEMO_FILE" | shasum -a 256 -c -

# 2. Pickle → safetensors, inside Docker without network ------------------------------------------
if [[ $SKIP_EXPORT == 0 ]]; then
  step "building $IMAGE (network only for the build; dependencies hash-locked)"
  docker build -q -t "$IMAGE" "$ROOT/scripts/nemotron/docker" >/dev/null
  step "exporting safetensors in Docker (--network none, read-only input)"
  rm -rf "$EXPORT"; mkdir -p "$EXPORT"
  docker run --rm --network none --read-only --tmpfs /tmp --memory 12g \
    --cap-drop ALL --security-opt no-new-privileges --pids-limit 512 \
    -v "$HF_DIR/$NEMO_FILE:/in/model.nemo:ro" -v "$EXPORT:/out" "$IMAGE" /in/model.nemo /out
fi

# 3. Core ML conversion, validation (transcript identical to PyTorch) and compile -----------------
WAV="$BENCH/media/epst/epst_part0.wav"
if [[ ! -f "$WAV" ]]; then
  # Fresh clone without bench/media: European Portuguese speech from macOS TTS. The check is Core ML vs
  # PyTorch on the same audio, so any clear speech works.
  WAV="$(mktemp -t nemounified-val).wav"
  say -v Joana -o "$WAV" --data-format=LEF32@16000 "Senhor Presidente, caros colegas, este ano celebra-se \
o Ano Europeu do Diálogo Intercultural. A educação e o conhecimento das diferentes culturas são cruciais."
fi
step "converting + validating (Core ML vs PyTorch)"
rm -rf "$WORK" "$OUT"; mkdir -p "$WORK"
HF_HUB_OFFLINE=1 "$SBX" "$PY" -I "$ROOT/scripts/nemotron/convert_unified.py" "$EXPORT" "$WORK" --nemo "$HF_DIR/$NEMO_FILE" \
  --validate "$WAV" --compile
mkdir -p "$OUT"
mv "$WORK"/*.mlmodelc "$WORK"/config.json "$WORK"/languages.json "$WORK"/vocab.json "$OUT"/
for f in "$OUT"/*.mlmodelc/metadata.json; do  # stable key order, so hashes are reproducible
  "$PY" -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); json.dump(d, open(p,"w"), indent=2, sort_keys=True)' "$f"
done
rm -rf "$WORK"
du -sh "$OUT"/*
step "done: $OUT"
