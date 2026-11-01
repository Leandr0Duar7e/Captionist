# Nemotron 3.5 ASR streaming → Core ML (320 ms)

`scripts/convert-nemotron.sh` rebuilds `bench/models/coreml/nemotron320-lss/` from the official
`nvidia/nemotron-3.5-asr-streaming-0.6b` checkpoint (DECISIONS D-03: no third-party weights).
The I/O contract matches the aufklarer export that `bench/swift/AsrBench/.../Nemo320.swift` consumes,
so either folder can be loaded.

```
scripts/convert-nemotron.sh              # venv + download + convert + compile + sha256 manifest
scripts/convert-nemotron.sh --validate   # + PyTorch / reference comparison (validate.py)
```

Files: `common.py` (load + the three torch wrappers = the I/O contract), `convert.py` (trace,
`ct.convert`, palettize, sidecar json), `validate.py` (numerical + transcript checks).

## Pinned versions

| what | version |
|---|---|
| HF repo | `nvidia/nemotron-3.5-asr-streaming-0.6b` @ `ea30d66debe3740a08b573244286791d423d6b3e` |
| `.nemo` sha256 | `210214ed94039bf6bfbb9a047c7fa289628db75b103e2bf6381fa78285436a74` |
| Python | 3.11.14 (uv-managed), venv `bench/.venv-nemo` |
| NeMo | git `d6b28a9d1e05fba0ae4e8bd3f1a0bbc6df2051a8` (reports `3.1.0+d6b28a9d1e`) |
| torch / torchaudio | 2.7.0 (newest version coremltools 9.0 is tested with) |
| coremltools | 9.0 |
| compiler | `xcrun coremlc` (Xcode 27.1) |

## What the export does

- Encoder = one cache-aware step of `encoder.forward_internal` + `streaming_post_process(keep_all_outputs=False)`
  + the language `prompt_kernel` (Linear 1152→2048, ReLU, Linear→1024) applied to
  `cat([encoded, language_mask])`, exactly as `PromptStreamingMixin._apply_prompt_to_encoded`.
  The 9-frame mel `pre_cache` is concatenated in-graph (`[1,128,9] + [1,128,32]` → 41 frames;
  `new_pre_cache` = last 9). Caches keep NeMo's internal layer-first layout `[24,1,56,1024]`, `[24,1,1024,8]`.
- Decoder = `RNNTDecoder.predict(token, [h, c], add_sos=False)` (embedding + 2-layer LSTM 640).
- Joint = `enc` + `pred` projections, ReLU, Linear→13088, **log-softmax** (NeMo's CPU inference path;
  argmax is unchanged).
- `ct.convert` → mlprogram, `minimum_deployment_target=macOS15` (MIL `main<ios18>`), FP16 compute.
  Encoder inputs fp32 / outputs fp16; decoder + joint I/O fp16; lengths int32 (same as the reference).
- Encoder weights palettized: 8-bit k-means LUT, per-tensor, `weight_threshold=2048`
  (→ `constexpr_lut_to_dense`, 296 tensors, same count as the reference).
- Sidecars from the checkpoint: `languages.json` (`model_defaults.prompt_dictionary`, `auto`=101),
  `vocab.json` (SentencePiece `id_to_piece`, 13087 pieces; blank = 13087), `tokenizer.model` (from the
  `.nemo` tar), `config.json` (preprocessor/encoder/streaming geometry + a `source` block with repo/revision).

## Gotchas

- NeMo 3.0.0 can't restore this `EncDecRNNTBPEModelWithPrompt` checkpoint; NeMo main pinned by sha can.
- Set the attention context with `encoder.set_default_att_context_size([56,3])` **and then**
  `setup_streaming_params()`. `setup_streaming_params` alone does not change the mask the layers use
  (the mobius recipe documents the same trap). `convert.py` asserts `chunk_size[1]=32`,
  `pre_encode_cache_size[1]=9`, `valid_out_len=4`, `drop_extra_pre_encoded=2`.
- Call `forward_internal` directly (not `forward`, which has NeMo's `@typecheck`) for tracing.
- The checkpoint's default first att context is already `[56,3]`, but the model was trained multi-context
  (`[56,0] [56,3] [56,6] [56,13]`); other chunk sizes can be exported by changing `ATT_CONTEXT`/`MEL_FRAMES`.
- `uv venv --python 3.11` picked a pyenv 3.11 whose `_ssl` was linked against a mismatching
  `/usr/local/lib/libcrypto.3.dylib` (`Symbol not found: _X509_STORE_get1_objects`): huggingface_hub
  failed inside NeMo. The script uses `--managed-python`.
- Encoder palettization (~600 tensors scanned, k-means 256 clusters) takes most of the ~10 min run.
- coremltools 9 lowers the conformer's pointwise (k=1) `Conv1d`s to `linear` (48 fewer `conv`/`transpose`,
  48 more `linear` than the coremltools-8.3 reference). The decoder's embedding gets a negative-index guard
  (`greater_equal`/`add`/`select`). Both are harmless.

## Validation (en_us_concat10.wav, 94 s, 295 chunks, en-US, Core ML on CPU+ANE)

All three paths get the same full-utterance NeMo mel sliced into 32-frame chunks, zero initial state, and
keep their own streaming state (the Swift contract). Greedy RNN-T, max 10 symbols/frame.

| | encoder cos vs torch (mean / min / chunk 0) | max-abs (median / max) | WER vs FLEURS refs | WER vs torch transcript |
|---|---|---|---|---|
| PyTorch fp32 (our wrapper) | — | — | 13.5 % | — |
| **ours** (`nemotron320-lss`) | 0.9784 / 0.689 / 0.99976 | 0.080 / ~6 | **12.5 %** | 2.5 % |
| reference (aufklarer) | 0.9782 / 0.688 / 0.99976 | 0.081 / ~6 | 12.5 % | 2.5 % |
| NeMo `transcribe()` offline | | | 17.0 %* | |

- ours vs reference encoder: cos mean 0.99994 (min 0.994), max-abs median 0.0023; greedy transcripts
  identical (Python and Swift `asrbench nemo320 --mel stream`). Encoder p50 ≈ 12.5 ms both (M3 Pro).
- `decoder.mlmodelc/weights/weight.bin` and `joint.mlmodelc/weights/weight.bin` are byte-identical to the
  reference's (same official fp16 weights).
- Not bit-reproducible: the k-means palettization (parallel workers) gives a slightly different encoder
  `weight.bin` on every run, so `nemotron320-lss.sha256` pins *this* build; reruns should match the
  numbers above, not the hashes. Everything else (model.mil, decoder, joint, json) is deterministic.
- Full `scripts/convert-nemotron.sh --validate` from an empty venv: ~11 min.
- The drift vs fp32 is the fp16/INT8 cache recurrence; the reference export shows the same numbers.
- *The offline transcript keeps `<en-US>` tags, which the simple normaliser counts as words.
