#!/bin/bash
# Downloads the official model files at pinned commits and builds our conversions, so a fresh clone
# can run the app. Every download and conversion runs inside bench/scripts/sandboxed.sh (no access to
# SSH keys, cloud credentials, keychains or .git). Output goes to bench/models (gitignored) and is
# checked against bench/models/MANIFEST.json.
#
#   scripts/setup-models.sh                 # everything the app uses (v0.5)
#
# Needs: macOS 26 on Apple silicon, Xcode (xcrun coremlc), uv, Docker, ~15 GB free during setup
# (~4 GB after). Time: 30–60 min, mostly the Nemotron Unified export and conversion.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODELS="$ROOT/bench/models"
VENV="$ROOT/bench/.venv-setup"
PY="$VENV/bin/python"
SBX="$ROOT/bench/scripts/sandboxed.sh"
for a in "$@"; do echo "unknown option $a" >&2; exit 2; done
step() { printf '\n==> %s\n' "$*"; }
command -v uv >/dev/null || { echo "uv is required: brew install uv"; exit 1; }
xcrun --find coremlc >/dev/null || { echo "Xcode (with coremlc) is required"; exit 1; }

step "Python env for downloads + MLX conversion (hash-pinned: scripts/setup-requirements.lock)"
[ -x "$PY" ] || NET=1 "$SBX" uv venv -q -p 3.12 "$VENV"
NET=1 "$SBX" uv pip sync -q -p "$PY" --require-hashes "$ROOT/scripts/setup-requirements.lock"

# hf_get <repo> <revision> <dest dir> [files...]: pinned download, no symlinks into the HF cache
hf_get() {
  local repo=$1 rev=$2 dest=$3; shift 3
  NET=1 "$SBX" "$VENV/bin/hf" download "$repo" "$@" --revision "$rev" --local-dir "$dest" >/dev/null
}

step "KB-Whisper-medium GGML (KBLab, official; Swedish)"
hf_get KBLab/kb-whisper-medium 0abe10b9d7f75d0902656e5c06c5c4d549604dc5 "$MODELS/whispercpp/kb-whisper-medium" ggml-model-q5_0.bin

step "MiLMMT-46-1B → MLX 8-bit (xiaomi-research, converted here)"
SRC="$ROOT/bench/.setup-src/MiLMMT-46-1B"
hf_get xiaomi-research/MiLMMT-46-1B-v1.0 4fc480b6c58dec29c159dcdf9fde0f6d5c354995 "$SRC" \
  --include "*.json" --include "*.safetensors" --include "tokenizer.model" --include "*.jinja"
rm -rf "$MODELS/mlx/MiLMMT-46-1B-8bit"
"$SBX" "$PY" -I -m mlx_lm convert --hf-path "$SRC" --mlx-path "$MODELS/mlx/MiLMMT-46-1B-8bit" -q --q-bits 8

step "Nemotron Unified 0.6B → Core ML (nvidia, .nemo opened only in Docker --network none; v0.5 EN/PT engine)"
"$ROOT/scripts/convert-nemotron-unified.sh"

step "KB-Whisper-medium encoder → Core ML fp16 (KBLab safetensors, converted here; D-50)"
"$ROOT/scripts/convert-kbwhisper-encoder.sh"

step "Silero VAD v6.2.3 → Core ML (snakers4, converted here)"
# validation compares against bench/media test audio, which is not in git; run it locally if you have the media
NET=1 "$SBX" "$ROOT/scripts/convert-silero.sh"   # validates vs the official JIT/ONNX (synthetic audio if no bench/media)

rm -rf "$ROOT/bench/.setup-src"
step "Verify against bench/models/MANIFEST.json"
# 1. Downloads and the MLX conversions (deterministic quantization) must match MANIFEST exactly -> fatal.
STRICT="kb-whisper-medium-ggml milmmt-46-1b-8bit-mlx"
python3 -I "$ROOT/bench/scripts/model_manifest.py" verify $STRICT
# 2. Core ML conversions were already gated by their validation above (Nemotron Unified: transcript identical
#    to PyTorch; Silero: outputs match the official JIT/ONNX). Their bytes can differ on another
#    toolchain build, so this machine's validated builds are pinned in the untracked
#    bench/models/local-pins.json; build-app.sh bundles those hashes and the app enforces them (S1).
python3 -I "$ROOT/bench/scripts/model_manifest.py" verify nemotron-unified-lss kb-whisper-medium-coreml-encoder silero-vad-v6.2.3-lss \
  || echo "note: a Core ML model differs byte-wise from our reference build; it passed validation, so it is pinned locally"
python3 -I "$ROOT/bench/scripts/model_manifest.py" pin nemotron-unified-lss kb-whisper-medium-coreml-encoder silero-vad-v6.2.3-lss
echo; echo "models ready in $MODELS"
