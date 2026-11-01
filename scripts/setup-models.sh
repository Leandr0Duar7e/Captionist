#!/bin/bash
# Downloads the official model files at pinned commits and builds our conversions, so a fresh clone
# can run the app. Every download and conversion runs inside bench/scripts/sandboxed.sh (no access to
# SSH keys, cloud credentials, keychains or .git). Output goes to bench/models (gitignored) and is
# checked against bench/models/MANIFEST.json.
#
#   scripts/setup-models.sh                 # everything the app uses
#   scripts/setup-models.sh --skip-gemma    # without TranslateGemma (gated: needs a Hugging Face login)
#
# Needs: macOS 26 on Apple silicon, Xcode (xcrun coremlc), uv, ~15 GB free during setup (~5 GB after).
# Time: 30–60 min, mostly the Nemotron conversion.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MODELS="$ROOT/bench/models"
VENV="$ROOT/bench/.venv-setup"
PY="$VENV/bin/python"
SBX="$ROOT/bench/scripts/sandboxed.sh"
SKIP_GEMMA=0
for a in "$@"; do case "$a" in --skip-gemma) SKIP_GEMMA=1 ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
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

step "KB-Whisper-small GGML (KBLab, official)"
hf_get KBLab/kb-whisper-small 3564d61a42fc210ceaa55a22a96dd64478959c78 "$MODELS/whispercpp/kb-whisper-small" ggml-model-q5_0.bin

step "MiLMMT-46-1B → MLX 8-bit (xiaomi-research, converted here)"
SRC="$ROOT/bench/.setup-src/MiLMMT-46-1B"
hf_get xiaomi-research/MiLMMT-46-1B-v1.0 4fc480b6c58dec29c159dcdf9fde0f6d5c354995 "$SRC" \
  --include "*.json" --include "*.safetensors" --include "tokenizer.model" --include "*.jinja"
rm -rf "$MODELS/mlx/MiLMMT-46-1B-8bit"
"$SBX" "$PY" -I -m mlx_lm convert --hf-path "$SRC" --mlx-path "$MODELS/mlx/MiLMMT-46-1B-8bit" -q --q-bits 8

if [ $SKIP_GEMMA = 0 ]; then
  step "TranslateGemma-4B → MLX 4-bit (google, gated, converted here)"
  # Gated model: accept the terms at https://huggingface.co/google/translategemma-4b-it first.
  # The token is read from HF_TOKEN (the sandbox blocks the on-disk token file on purpose).
  [ -n "${HF_TOKEN:-}" ] || { echo "set HF_TOKEN (read-only token) or pass --skip-gemma"; exit 1; }
  SRC="$ROOT/bench/.setup-src/translategemma-4b-it"
  hf_get google/translategemma-4b-it 10042cb0e6e7fdce748996a71dc3dc432a4e0c89 "$SRC" \
    --include "*.json" --include "*.safetensors" --include "tokenizer.model" --include "*.jinja"
  rm -rf "$MODELS/mlx/translategemma-4b-4bit"
  "$SBX" "$PY" -I -m mlx_lm convert --hf-path "$SRC" --mlx-path "$MODELS/mlx/translategemma-4b-4bit" -q
  # D-25: long-context fix, rope_scaling linear ×8 on the text model (original kept for reference)
  "$SBX" "$PY" -I - "$MODELS/mlx/translategemma-4b-4bit" <<'PY'
import json, shutil, sys
d = sys.argv[1]
shutil.copy(f"{d}/config.json", f"{d}/config.orig.json")
c = json.load(open(f"{d}/config.json"))
c["text_config"]["rope_scaling"] = {"rope_type": "linear", "factor": 8.0}
json.dump(c, open(f"{d}/config.json", "w"), indent=4)
PY
fi

step "Nemotron 3.5 streaming 320 ms → Core ML (nvidia, converted here; takes the longest)"
NET=1 "$SBX" "$ROOT/scripts/convert-nemotron.sh" --validate

step "Silero VAD v6.2.3 → Core ML (snakers4, converted here)"
# validation compares against bench/media test audio, which is not in git; run it locally if you have the media
NET=1 "$SBX" "$ROOT/scripts/convert-silero.sh"   # validates vs the official JIT/ONNX (synthetic audio if no bench/media)

rm -rf "$ROOT/bench/.setup-src"
step "Verify against bench/models/MANIFEST.json"
# 1. Downloads and the MLX conversions (deterministic quantization) must match MANIFEST exactly -> fatal.
STRICT="kb-whisper-small-ggml milmmt-46-1b-8bit-mlx"
[ $SKIP_GEMMA = 0 ] && STRICT="$STRICT translategemma-4b-4bit-mlx"
python3 -I "$ROOT/bench/scripts/model_manifest.py" verify $STRICT
# 2. Core ML conversions were already gated by their validation above (Nemotron: transcript identical
#    to PyTorch; Silero: outputs match the official JIT/ONNX). Their bytes can differ on another
#    toolchain build, so this machine's validated builds are pinned in the untracked
#    bench/models/local-pins.json; build-app.sh bundles those hashes and the app enforces them (S1).
python3 -I "$ROOT/bench/scripts/model_manifest.py" verify nemotron320-lss silero-vad-v6.2.3-lss \
  || echo "note: a Core ML model differs byte-wise from our reference build; it passed validation, so it is pinned locally"
python3 -I "$ROOT/bench/scripts/model_manifest.py" pin nemotron320-lss silero-vad-v6.2.3-lss
echo; echo "models ready in $MODELS"
cat <<'NOTE'

Optional, Swedish speed-up: KB-Whisper runs on the GPU (Metal) as installed. To also use its Core ML
encoder, convert it with whisper.cpp (research/16: models/convert-h5-to-coreml.py --encoder-only) into
bench/models/whispercpp/kb-whisper-small/ggml-model-encoder.mlmodelc, then pin it so the app accepts it:
  python3 -I bench/scripts/model_manifest.py pin kb-whisper-small-coreml-encoder
NOTE
