# Captionist: engines

> Which model runs for each language and pair, why, and what was rejected. Measured on a MacBook Pro M3 Pro (18 GB).

**Version:** v0.5.0 (quality mode).
**Related:** [`ARCHITECTURE.md`](ARCHITECTURE.md) · [`DECISIONS.md`](DECISIONS.md) (D-35 to D-50) · [`BENCHMARKS.md`](../BENCHMARKS.md) (all numbers and test sets)

## The budget

All Mac sound is heard 5 s after capture (D-37). A unit of speech must be recognised **and** translated before its first word is heard (D-41):

`unit_end + recognition_lag + translation_time ≤ unit_start + 5 s`

So recognition is judged on accuracy **and** commit lag (word end → word kept), and translation on quality within a budget of 0.8 s per unit (hard deadline 1.5 s).

Every speech engine runs in the same `WindowedSpeechEngine` shell around a model-specific `WindowDecoder` (D-49). `EngineMatrix` maps each language to its decoder and settings, and each pair to its translators, as data.

## Speech recognition

| Source | Model | Word error rate | Commit lag | Cost per decode | Size |
|---|---|---|---|---|---|
| **English, Portuguese** (pt-PT, pt-BR) | Nemotron Unified 0.6B (NVIDIA), our Core ML conversion | **7.05 %** Europarl-ST · **9.9 %** falar | p50 1.5 s, max 2.05 s | ~75 ms, Neural Engine | 1.1 GB |
| **Swedish** | KB-Whisper medium q5_0 (KBLab), whisper.cpp | **6.6 %** FLEURS | p50 2.2 s, p90 2.6 s | ~0.71 s, GPU | 1.1 GB |

How each one runs:
- **Nemotron Unified:** a full-context encoder over the last ≤ 15 s, re-decoded every 1 s (greedy RNN-T with a language prompt). A word is kept once 1 s of audio follows it (`WindowCommitter`, seam tolerance 0.16 s). Word times come from its 80 ms frames. NeMo's own offline decoding of whole files scores 6.66 % / 9.68 %, so the live engine is within 0.4 points of it.
- **KB-Whisper medium:** in-process whisper.cpp with our Core ML fp16 encoder (D-50) and the decoder on Metal. The same windowed loop, with 10 s windows every 1 s, 1 s of right context, and DTW word times (D-47).
- **Silero VAD v6.2.3** (our Core ML conversion) hides words during non-speech, which guards against hallucinations, and resets the engine after 4 s of silence.

Against v0.4, word errors fell from 12.1 % (Nemotron 3.5 streaming) to 7.05 % for Portuguese, and from 18.1 % (KB-Whisper small, sliding windows) to 6.6 % for Swedish.

Rejected in v0.5:

| Model or method | Result | Why not |
|---|---|---|
| KB-Whisper large | 4.9 % WER | ~4.7 s commit lag (tails 10 s): too late for 5 s |
| Whisper, time-based commit | 17–27 % WER | whisper.cpp token times clamp or reverse; mid-sentence windows invent words |
| Whisper DTW times + one-decode commit | — | repeated sentences |
| Canary-1B-v2 | 9.0 % on falar | 5× slower |
| Whisper large-v3 | 28.5 % | accuracy |
| Parakeet v3 | 8.3 % Europarl-ST | max 15 s windows; Nemotron Unified is better |
| Apple SpeechTranscriber | — | no Swedish |
| Nemotron 3.5 streaming, 320 ms (v0.1–v0.4) | 12.1 % Europarl-ST | accuracy |

## Translation

Each unit is translated once, with no surrounding context (D-40). On the 1.5 s deadline, an error, or output more than 3× the input, the fallback engine translates it instead. Apple's two modes never pair, because Apple serializes them across processes (D-17).

| Pair | Engine | Fallback | Why |
|---|---|---|---|
| **PT → English** | MiLMMT-46-1B, 8-bit MLX | Apple `.lowLatency` | +5.5 chrF over Apple on cut units; full pipeline chrF++ 57.4 → **62.3** |
| **EN / SV → pt-PT** | Apple `.highFidelity` | — | the only engine that writes European Portuguese (MiLMMT writes Brazilian) |
| **SV → English** | Apple `.highFidelity` | — | 71.6 vs 69.6 chrF for MiLMMT on sentences |
| **EN → pt-BR** | Apple `.highFidelity` | — | quality over speed |
| **any → Swedish** | MiLMMT-46-1B | — | no Apple engine at this quality |
| **source = target** | none: transcribe only | — | — |

Translation context (the sentences before and after) was tested with Gemma 4 E4B and AMALIA-9B. It added at most +0.9 chrF beyond a shuffled-context control and cost seconds, so v0.5 uses none.

## Capture and playback

- The default output is **Captionist Delay**, an output-only virtual device. It reports 5 s of presentation latency, so players hold their picture back 5 s and drop nothing.
- The app's process tap and the real device share one aggregate device. One audio callback copies the tap into the recognition ring and the `DelayLine`, and plays each frame on the real device 5 s after capture, timed by host time.
- On pause, `DelayLine.cut()` silences the sound still waiting (D-48).
- Measured picture holdback: QuickTime 4.96 s, Chrome 4.96 s, Safari 4.98 s. The delayed sound renders 25–45 ms before the picture flash, so sound and picture match within ±10 ms.

## Models shipped

Listed in the app's catalogue `models.json`. Paths are relative to the models folder (`bench/models` in a source build).

| App id | Files | Size | Licence |
|---|---|---|---|
| `nemotron-unified` | `coreml/nemounified-lss`: encoder, decoder, joint `.mlmodelc`, config, vocab | 1.1 GB | OpenMDW-1.1 (NVIDIA) |
| `kb-whisper-medium` | `whispercpp/kb-whisper-medium`: GGML q5_0 + Core ML encoder | 1.1 GB | Apache-2.0 |
| `milmmt-46-1b` | `mlx/MiLMMT-46-1B-8bit` | 1.0 GB | Gemma Terms of Use |
| `silero-vad` | `coreml/silero-vad-v6.2.3-lss` | small | MIT |

A pair needs at most about 2.6 GB (PT → EN: Nemotron Unified + MiLMMT + VAD), within the ~3 GB budget (D-36). Notices and terms are in `App/Legal`.
