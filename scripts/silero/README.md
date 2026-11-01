# Silero VAD v6.2.3 → Core ML (our own conversion)

Run: `scripts/convert-silero.sh` (end to end, idempotent, ~30 s once the venv exists).

## Provenance (D-03, D-24)

- Source: `silero_vad.jit` from PyPI `silero-vad==6.2.3`, sha256
  `e1122837f4154c511485fe0b9c64455f7b929c96fbb8d79fbdb336383ebd3720`. This is byte-identical to
  `src/silero_vad/data/silero_vad.jit` at github.com/snakers4/silero-vad tag `v6.2.3`
  (commit `5cd7945676eb32225748052e2e6a0580e4686a08`). License: MIT.
- No third-party conversion was used.
- `convert.py` rewrites the JIT's 16 kHz submodule (`_model`, `VADRNNJIT`) step for step in plain
  torch and loads its `state_dict` straight from the JIT. Then it traces that torch copy and
  converts it with coremltools. The forward pass is: reflect-pad 64 on the right, a 258×256 STFT
  conv with stride 128, magnitude, 4 conv+ReLU blocks (the SE layers are Identity), an LSTMCell
  of size 128 written as matmuls in i,f,g,o gate order, then ReLU, a 1×1 conv, sigmoid and a mean.
  The JIT's own 8k/16k `if` branch and its stateful wrapper are not traced.
- `silero_vad_16k.safetensors` in the same release holds **different weights**
  (max abs diff 18 against the JIT tensors), so it is not the checkpoint the JIT and ONNX files
  were exported from. We use the JIT. `validate.py` shows that the JIT and `silero_vad.onnx`
  agree to within 3e-6.

## Output

| path | what |
|---|---|
| `bench/models/coreml/silero-vad-v6.2.3-lss/silero_vad.mlmodelc` | compiled model (`xcrun coremlc compile`) |
| `bench/models/coreml/silero-vad-v6.2.3-lss/config.json` | sample rate, chunk/context sizes, I/O, provenance, thresholds |
| `bench/models/coreml/silero-vad-v6.2.3-lss.sha256` | `shasum -a 256` manifest, paths relative to the folder |
| `bench/models/coreml/silero-vad-v6.2.3-lss-src/silero_vad.mlpackage` | uncompiled package (intermediate) |
| `bench/results/silero-vad-v6.2.3-lss-validation.json` | validation numbers |

Format: mlprogram, fp32 compute and storage, minimum deployment target macOS 15, CPU only.

The model is reproducible, but the compiled files are not identical from run to run:
`model.mil`, `weights/weight.bin` and `metadata.json` come out byte-identical on every run,
while `coremldata.bin` and `analytics/coremldata.bin` change on every
`coremlc compile` (Xcode behavior), so the manifest changes in those two lines only.

## I/O

| name | shape | dtype | meaning |
|---|---|---|---|
| in `audio` | [1, 576] | Float32 | 64 context samples + 512 new samples, 16 kHz mono, range [-1, 1] |
| in `state_in` | [2, 1, 128] | Float32 | LSTM (h, c) |
| out `prob` | [1, 1] | Float32 | speech probability for the 512 new samples |
| out `state_out` | [2, 1, 128] | Float32 | feed back as `state_in` on the next call |

The input is called `state_in`, not `state`, because "state" is a reserved MIL keyword.
coremltools renames it to `state_workaround` and refuses `state` as an mlprogram feature name.

## Streaming loop (mirror this in Swift; it is `run_coreml` in `validate.py`)

```
reset:   context = zeros(64); state = zeros(2,1,128)
per 512 new samples c (32 ms):
         audio   = context ++ c                  // 576 samples
         prob, state = model(audio, state)
         context = audio[512..<576]              // = last 64 samples of c
```

- The context is the **last 64 samples of the previous input**, which are also the last 64 of the
  previous chunk. It starts as zeros. This matches `OnnxWrapper` and the JIT wrapper in v6.2.3.
- **Reset** both context and state to zeros when a new stream starts (source change, seek,
  audio gap or discontinuity, sample-rate change). The official wrappers do the same in
  `reset_states()`. Do not reset between consecutive chunks.
- **Chunk alignment:** feed exactly 512 new samples per call, back to back, with no overlap or hop.
  Keep any remainder in a FIFO and wait for the next buffer. At end of stream the official
  `get_speech_timestamps` zero-pads the last partial chunk. Audio must be 16 kHz mono float.
  Resample before the VAD, because the model has no 8 kHz path.
- Each probability describes 32 ms. Chunk `i` covers samples `[512*i, 512*(i+1))`.
- Post-processing uses the upstream `get_speech_timestamps` / `VADIterator` defaults (also in
  `config.json`): threshold 0.5, neg_threshold 0.35 (= threshold − 0.15), min_speech 250 ms,
  min_silence 100 ms, speech_pad 30 ms. Speech starts at prob ≥ 0.5 and ends after 100 ms below 0.35.
- Speed: about 0.06 ms per chunk on M3 Pro CPU (coremltools predict, Python overhead included).

## Validation (`validate.py`)

Each file is streamed chunk by chunk through (a) the official JIT `load_silero_vad()`, (b) the official
ONNX via onnxruntime (`load_silero_vad(onnx=True)`), and (c) our compiled `.mlmodelc`.

| file | chunks | max \|Δp\| CM–JIT | ONNX–JIT | CM–ONNX | segments J/O/CM | identical |
|---|---|---|---|---|---|---|
| fleurs en_us_concat10 | 2935 | 8.5e-6 | 3.0e-6 | 1.2e-5 | 19/19/19 | yes |
| fleurs sv_se_concat10 | 3099 | 3.8e-6 | 1.6e-6 | 5.2e-6 | 15/15/15 | yes |
| yt sv_news_svt | 3273 | 2.4e-6 | 1.3e-6 | 2.3e-6 | 15/15/15 | yes |
| yt synth_silence | 1875 | 1.5e-7 | 1.1e-7 | 2.4e-7 | 0/0/0 | yes |
| yt synth_pinknoise | 1875 | 1.4e-7 | 9.3e-8 | 1.3e-7 | 0/0/0 | yes |
| yt music_piano_instrumental | 4062 | 1.5e-6 | 1.7e-7 | 1.6e-6 | 0/0/0 | yes |

The worst difference is 8.5e-6, against a target below 1e-3. No chunk flips its 0.5 label, and
segment boundaries match to the sample.

## Environment

`bench/.venv-silero` (uv, Python 3.11) has torch 2.7.0, torchaudio 2.7.0, coremltools 9.0,
silero-vad 6.2.3, onnxruntime 1.31.1, numpy 2.4.6 and soundfile 0.14.0. The uv cache goes in a
temp dir that is deleted on exit.
