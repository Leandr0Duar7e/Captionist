# Engines: choices and fallbacks (v0.5 quality mode)

Measured on this Mac (M3 Pro). Evidence: `research/19-quality-mode.md` (research and experiments) and `research/20-v0.5-build-plan.md` (build log). Reasons are logged in `DECISIONS.md` (D-35 to D-46). Every speech engine is the same `WindowedSpeechEngine` shell around a model-specific `WindowDecoder` (D-49); `EngineMatrix` (LSSCore) maps a language to its decoder and settings, and a pair to translators, as data.

## The budget

All Mac sound is heard 5 s after capture (D-37). A translation unit must be translated before its first word is heard: `unit_end + asr_lag + mt ≤ unit_start + 5 s` (D-41). So speech recognition is judged on accuracy **and** on commit lag (word end → word committed), and translation on quality per unit within ~0.8 s.

## Speech recognition, by pinned source language

| Source | Engine | Accuracy (WER) | Commit lag | Cost |
|---|---|---|---|---|
| **English, Portuguese (pt-PT / pt-BR)** | **Nemotron Unified 0.6B**, our Core ML conversion of `nvidia/nemotron-labs-unified-asr-0.6b` (OpenMDW-1.1). Offline full-context encoder over the last ≤ 15 s, re-decoded every 1 s (greedy RNN-T, language prompt pt-PT 13 / pt-BR 12 / en 0); a word commits once 1 s of audio follows it (`WindowCommitter`, seam tolerance 0.16 s); word times from the letters' 80 ms frames | Europarl-ST pt **7.05 %** (was 12.1 % with Nemotron 3.5 streaming); falar pt-PT **9.9 %** (14.0 %); NeMo offline on whole files: 6.66 / 9.68 | p50 1.5 s, max 2.05 s (realtime) | ~75 ms per window on the ANE (encoder ~29 ms); 1.1 GB |
| **Swedish** | **KB-Whisper-medium** q5_0 (KBLab, Apache-2.0) through whisper.cpp in-process: encoder in our Core ML fp16 conversion (D-50), decoder on Metal; the shared windowed loop (D-47/49) with 10 s windows every 1 s, 1 s right context, DTW word times | FLEURS sv **6.6 %** (18.1 % in v0.4) | p50 2.2 s, p90 2.6 s; cutter budget 2.3 s | ~0.71 s per decode; 0.54 GB GGML + 0.59 GB encoder |

Silero VAD v6.2.3 (our Core ML conversion) gates words during non-speech (hallucination guard) and resets the engine after 4 s of silence.

Rejected in v0.5 (`research/20` WP3–4):
- **KB-Whisper-large:** 4.9 % WER, but ~4.7 s commit lag (tails 10 s): too late for the 5 s delay.
- **Whisper with a time-based commit:** 17–27 % WER. whisper.cpp token times are clamped or reversed, and windows starting mid-sentence invent words.
- **Whisper DTW times plus one-decode commit:** repeated sentences.
- **Canary-1B-v2:** 9.0 % on falar, but 5× slower.
- **Whisper-large-v3:** 28.5 %.
- **Apple SpeechTranscriber:** no Swedish.
- **Parakeet v3:** 8.3 % on Europarl-ST but 15 s max windows; Nemotron Unified is better.
- **Nemotron 3.5 streaming 320 ms (v0.1–v0.4):** 12.1 % WER on European Portuguese.

## Translation, by pair (no context; D-40)

Each unit is translated once. On a 1.5 s deadline, an error, or output more than 3× the input, the fallback engine translates it instead. Apple's two modes never pair (Apple serializes them across processes).

| Pair | Engine | Fallback | Why |
|---|---|---|---|
| **PT → English** | **MiLMMT-46-1B** 8-bit MLX (Gemma Terms) | Apple `.lowLatency` | +5.5 chrF over Apple on cut units, +2 COMET on sentences. Real pipeline: doc chrF++ 57.4 → **62.3** (Europarl-ST, 13 speeches) |
| EN / SV → **pt-PT** | Apple `.highFidelity` | — | The only engine writing European Portuguese (MiLMMT writes Brazilian) |
| SV → English | Apple `.highFidelity` | — | 71.6 vs MiLMMT 69.6 on sentences; pipeline doc chrF++ 60.9 |
| EN → pt-BR | Apple `.highFidelity` | — | Quality over speed |
| any → **Swedish** | MiLMMT-46-1B | — | No Apple engine for these pairs at quality |
| Source = target | transcribe only | | |

Translation context (previous and next sentences) was tested with Gemma 4 E4B and AMALIA-9B. It gave at most +0.9 chrF beyond a shuffle control and cost seconds, so v0.5 has none.

## Capture and playback

- The default output is the output-only virtual device "Captionist Delay". It reports a 5 s presentation latency, so players hold their picture back 5 s and discard nothing.
- The app's process tap and the real device share one aggregate. One IOProc copies the tap into the ASR ring and the `DelayLine`, and plays each frame to the real device 5 s after capture, timed by host time.
- `DelayLine.cut()` silences what is still waiting when the player stops (D-45).
- Measured:
  - picture holdback: QuickTime 4.96 s, Chrome 4.96 s, Safari 4.98 s;
  - the app's replay renders 25–45 ms before the picture flash, so heard ≈ picture ±10 ms.

## Models shipped (app catalogue `models.json`)

| App id | Files | Licence |
|---|---|---|
| `nemotron-unified` | `bench/models/coreml/nemounified-lss` (encoder/decoder/joint `.mlmodelc`, config, languages, vocab), 1.1 GB | OpenMDW-1.1 (NVIDIA) |
| `kb-whisper-medium` | `whispercpp/kb-whisper-medium/ggml-model-q5_0.bin`, 0.54 GB | Apache-2.0 |
| `milmmt-46-1b` | `mlx/MiLMMT-46-1B-8bit`, 1.0 GB | Gemma Terms of Use |
| `silero-vad` | `coreml/silero-vad-v6.2.3-lss` | MIT |

Per pair, at most about 2.6 GB (PT→EN: Nemotron Unified + MiLMMT + VAD), within the ≤ ~3 GB budget (D-36). Notices and terms: `App/Legal`.
