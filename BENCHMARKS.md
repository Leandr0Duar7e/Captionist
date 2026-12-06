# Benchmarks

All numbers were measured on one MacBook Pro (M3 Pro, 18 GB, macOS 26) with the app's own code paths (`lss-diagnose`). Engine choices and fallbacks are in [`docs/ENGINES.md`](docs/ENGINES.md). The reason behind each choice is in [`docs/DECISIONS.md`](docs/DECISIONS.md) (D-35 to D-51).

## Test sets

| Set | What | Used for |
|---|---|---|
| Europarl-ST (pt) | European Parliament speeches, Portuguese, with English translations | PT speech WER; PT → EN translation (13 speeches, full pipeline) |
| falar (pt-PT) | Spontaneous European Portuguese | PT speech WER |
| FLEURS (sv_se) | Read Swedish sentences: 40 joined with 1 s gaps, ~700 words | SV speech WER |

The audio and reference texts are not in this repository. Get them from their publishers.

## Speech recognition (v0.5, windowed)

| Source | Engine | WER | Commit lag (word end → kept) | Cost per decode |
|---|---|---|---|---|
| Portuguese | Nemotron Unified 0.6B, Core ML (ANE), 15 s window every 1 s | Europarl-ST **7.05 %** (v0.4: 12.1 %) · falar **9.9 %** (v0.4: 14.0 %) | p50 1.5 s, max 2.05 s | ~75 ms (encoder ~29 ms) |
| English | same model and loop | not re-scored for v0.5 | same | same |
| Swedish | KB-Whisper-medium, whisper.cpp, Core ML fp16 encoder, 10 s window every 1 s | FLEURS **6.6 %** (v0.4: 18.1 %, KB-Whisper-small, 4 s sliding windows + LocalAgreement-2, same audio) | p50 2.2 s, p90 2.6 s | ~0.71 s |

Earlier docs quote 13.3–13.8 % for Swedish in v0.1–v0.4: that was a smaller set of 10 isolated FLEURS sentences. The joined 40-sentence set is harder: it adds silences between sentences, where a sliding window inserts words.

Reference: NeMo's own offline decoding of whole files scores 6.66 % (Europarl-ST) and 9.68 % (falar). The windowed app engine is within 0.4 points of it.

### Rejected

| Engine | Result | Why not |
|---|---|---|
| KB-Whisper-large | 4.9 % WER (sv) | ~4.7 s commit lag, tails to 10 s: too late for a 5 s delay |
| Whisper with a time-based commit | 17–27 % WER | whisper.cpp token times clamp or reverse; mid-sentence windows invent words |
| Canary-1B-v2 | 9.0 % (falar) | 5× slower |
| Whisper-large-v3 | 28.5 % (falar) | accuracy; drops whole stretches without VAD |
| Parakeet v3 | 8.3 % (Europarl-ST) | 15 s max window; Nemotron Unified is better |
| Apple SpeechTranscriber | — | no Swedish |
| Nemotron 3.5 streaming 320 ms (v0.1–v0.4) | 12.1 % (Europarl-ST) | accuracy |

## Translation

| Pair | Engine | Result |
|---|---|---|
| PT → EN | MiLMMT-46-1B 8-bit (MLX) | Full-pipeline document chrF++ 57.4 (v0.4) → **62.3** (v0.5), 13 Europarl-ST speeches; +5.5 chrF over Apple on cut units |
| SV → EN | Apple high-fidelity | Sentences 71.6 vs MiLMMT 69.6; pipeline document chrF++ 60.9 |
| EN / SV → pt-PT | Apple high-fidelity | The only engine tested that writes genuine European Portuguese |

Warm latency per subtitle line (median / p90): MiLMMT-1B 8-bit 136 / 212 ms, Apple high-fidelity 359 / 514 ms.

Translation context (neighbouring sentences) was tested with Gemma 4 E4B and AMALIA-9B. It added at most +0.9 chrF beyond a shuffled-context control and cost seconds, so v0.5 translates each unit on its own.

## Timing and sync

| Measure | Result |
|---|---|
| Subtitle on-screen vs. its first word heard (median, pipeline clock) | **15 ms** |
| Player picture holdback with the 5 s device | QuickTime 4.96 s · Chrome 4.96 s · Safari 4.98 s |
| Heard sound vs. picture | ±10 ms (v0.4: ±40 ms) |
| Unit cutter vs. reference simulation | 842 vs 826 units; 16 % whole sentences in both |

## Reproduce

After the [setup](README.md#build-from-source):

```sh
cd Packages/LSSKit
swift run -c release lss-diagnose asr --lang pt-PT|pt-BR|en|sv --file speech.wav [--realtime] --out report.json
swift run -c release lss-diagnose mt --src pt-PT --tgt en --engine miLMMT --text "Bom dia a todos."
swift run -c release lss-diagnose pipeline --src pt-PT --tgt en --file speech.wav --out events.json
```

`asr` prints the words with times and, with `--realtime`, the commit lag. `pipeline` writes every subtitle with its on/off time. Score the output against the test set's references with your WER / chrF++ tool of choice; the numbers above use jiwer and sacrebleu with each set's normalisation.
