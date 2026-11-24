# Nemotron Unified ASR → Core ML (v0.5)

`scripts/convert-nemotron-unified.sh` rebuilds `bench/models/coreml/nemounified-lss/` from the official
`nvidia/nemotron-labs-unified-asr-0.6b` checkpoint (OpenMDW-1.1; DECISIONS D-03, D-38).

```
scripts/convert-nemotron-unified.sh                   # venv + download + Docker export + convert + validate + compile
scripts/convert-nemotron-unified.sh --skip-download   # reuse the pinned .nemo
```

## Steps and trust boundaries

1. **Download** the `.nemo` at revision `023ce907…` and check its sha256 `1718cc1b…` (= NVIDIA's LFS hash).
2. **Export, in Docker only.** The `.nemo` holds a pickle. `docker/export_safetensors.py` unpickles it inside `lss-nemo-export` (pinned base image, hash-locked deps, NeMo at a git commit, non-root), run with `--network none --read-only --cap-drop ALL --security-opt no-new-privileges --pids-limit 512 --memory 12g`, the `.nemo` mounted read-only. It writes `model.safetensors` only.
3. **Convert, on the host** (`convert_unified.py`, inside `bench/scripts/sandboxed.sh`):
   - `model_config.yaml` and the tokenizer files are read straight from the pinned `.nemo` tar (named members, `filter="data"`; never `model_weights.ckpt`), never from container output;
   - every `_target_` / `cls` / `target` in the config must be in a 6-class allowlist; `_args_`, `_partial_`, `_call_` and `${…}` are refused;
   - the model is built from that config and the safetensors are loaded with a strict key check;
   - encoder (15 s window, 1501 mel frames → 188 encoder frames; per-feature normalization over the valid frames in-graph; prompt kernel), decoder and joint are traced and converted to fp16 ML programs.
4. **Validate:** greedy RNN-T on a 15 s window in PyTorch and Core ML. The script exits 1 unless the transcripts are identical (measured: 133/133 tokens).
5. **Compile** with `xcrun coremlc`. The folder gets `config.json`, `languages.json` (prompt slots) and `vocab.json`. `tokenizer.model` is not shipped (the app reads `vocab.json` only).

The conversion venv (`bench/.venv-nemo`) is created from `requirements.lock` (hash-pinned) plus NeMo at `d6b28a9d` (`--no-deps`). On the host NeMo only builds the model from the trusted config.

## I/O contract

| Model | Inputs | Outputs |
|---|---|---|
| encoder | `mel` [1,128,1501] f32 (raw log-mel, NeMo featurizer, not normalized), `mel_length` [1] i32, `language_mask` [1,128] f32 (one-hot prompt slot) | `encoded_output` [1,188,1024] f16, `encoded_length` [1] i32 |
| decoder | `token` [1,1] i32, `h`, `c` [2,1,640] f16 | `decoder_output`, `h_out`, `c_out` |
| joint | `encoder_output` [1,1,1024] f16, `decoder_output` [1,1,640] f16 | `logits` (log-softmax, blank = 4095) |

The Swift side is `Packages/LSSKit/Sources/LSSSpeech/Engines/Nemotron/NemotronUnifiedEngine.swift`.
