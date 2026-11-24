#!/usr/bin/env bash
# KB-Whisper-medium encoder → Core ML fp16 for whisper.cpp (D-50): Swedish decodes off the GPU.
# Official safetensors only (no pickle anywhere), pinned revision + sha256, converted sandboxed with the
# hash-locked conversion venv. Output: bench/models/whispercpp/kb-whisper-medium/ggml-model-encoder.mlmodelc
# (whisper.cpp loads it by name next to the GGML model). The 1.6 GB source is deleted afterwards.
#
# Usage: scripts/convert-kbwhisper-encoder.sh [--keep-source]
# Needs: Xcode (xcrun coremlc), bench/.venv-nemo (scripts/convert-nemotron-unified.sh builds it), its hf CLI.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
BENCH="$ROOT/bench"
SBX="$BENCH/scripts/sandboxed.sh"
PY="$BENCH/.venv-nemo/bin/python"
HF="$BENCH/.venv-nemo/bin/hf"
REPO="KBLab/kb-whisper-medium"
REV="0abe10b9d7f75d0902656e5c06c5c4d549604dc5"
SHA256="f5d9eaecc00a1ca51b8f5e5f3da6270b4d234b5d3c94e1015316059a644d0320"   # model.safetensors (HF LFS)
SRC="$BENCH/models/hf/kb-whisper-medium-src"
OUT="$BENCH/models/whispercpp/kb-whisper-medium"
WORK="$BENCH/models/coreml/.kbw-encoder-work"
KEEP=0
for a in "$@"; do case "$a" in --keep-source) KEEP=1 ;; *) echo "unknown option $a" >&2; exit 2 ;; esac; done
step() { printf '\n==> %s\n' "$*"; }
[[ -x "$PY" && -x "$HF" ]] || { echo "missing $PY or $HF (run scripts/setup-models.sh)" >&2; exit 1; }

step "downloading $REPO@$REV (model.safetensors + config only)"
mkdir -p "$SRC"
NET=1 "$SBX" "$HF" download "$REPO" model.safetensors config.json generation_config.json \
  --revision "$REV" --local-dir "$SRC" >/dev/null
echo "$SHA256  $SRC/model.safetensors" | shasum -a 256 -c -
python3 -I "$BENCH/scripts/model_manifest.py" verify kb-whisper-medium-safetensors-source   # all 3 files vs MANIFEST

step "converting the encoder to Core ML fp16 (sandboxed, no network)"
rm -rf "$WORK"; mkdir -p "$WORK"
"$SBX" "$PY" -I "$ROOT/scripts/whisper/convert_encoder.py" "$SRC" "$WORK/encoder.mlpackage" --check

step "compiling"
xcrun coremlc compile "$WORK/encoder.mlpackage" "$WORK" >/dev/null
rm -rf "$OUT/ggml-model-encoder.mlmodelc"
mv "$WORK/encoder.mlmodelc" "$OUT/ggml-model-encoder.mlmodelc"
"$PY" -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); json.dump(d, open(p,"w"), indent=2, sort_keys=True)' \
  "$OUT/ggml-model-encoder.mlmodelc/metadata.json"
rm -rf "$WORK"
[[ $KEEP == 1 ]] || rm -rf "$SRC"
du -sh "$OUT/ggml-model-encoder.mlmodelc"
step "done: $OUT/ggml-model-encoder.mlmodelc"
