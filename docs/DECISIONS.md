# Captionist: decision log

> Captionist was called LocalSoundSubtitles until v0.5; folders, modules (`LSS*`) and the bundle ID keep that name. Paths under `research/` point to lab notes that are not in this repository.

**Version:** v0.5.0 (quality mode), decisions D-01 to D-51; checked against the code 2026-12-08.
**Related:** [`ARCHITECTURE.md`](ARCHITECTURE.md) · [`ENGINES.md`](ENGINES.md) · [`SECURITY.md`](SECURITY.md) · [`TEST-PLAN.md`](TEST-PLAN.md) · [`BENCHMARKS.md`](../BENCHMARKS.md)

One row per decision. Code, tests and docs cite the IDs, so rows are never deleted or renumbered. When a decision changes, its row is edited and the change dated. **Status** says what holds today: *current*, *partly superseded*, *superseded* (see the row named) or *obsolete* (what it governed was removed). Dates are 2026, as MM-DD.

**Who decided:** *user* = the project owner, never the app's users (here called *viewers*) · *bench* = measured on the development Mac and accepted · *research* = research-phase default, not challenged · *build* = settled while building · *security review* = `research/17`.

## Current state in brief

- **Films and series, 100 % local:** a menu-bar app that subtitles any system audio, with no cloud (D-01, D-02, D-35).
- **5 s head start:** while captions are on, all sound plays 5 s late through the Captionist Delay driver, which is required (D-34, D-37). A pause cuts the delayed sound (D-48, D-51).
- **Speech:** the viewer pins the language (D-04). Nemotron Unified for EN/PT (D-38), KB-Whisper-medium for SV (D-50), one shared windowed engine (D-49).
- **Translation:** each unit is cut so it is ready before its first word is heard (D-41), then translated once, without context, by MiLMMT-1B or Apple Translation (D-40). Same language in and out = transcribe only (D-08).
- **On screen:** finished subtitles only, never corrected (D-31), with professional timing (D-42); a menu-bar panel (D-44) and an offer when a video starts (D-43).
- **Models:** official or self-converted only (D-03), hash-checked at every launch in a sandboxed app (D-28, D-30), commercial-safe licences (D-36).
- **Planned, not built:** model keep-alive, idle unload and in-app model setup (D-19); peek-original hotkey (D-06); guided driver installer (D-37).

## Product

| ID | Status | Decision | Why | Who · date | Source |
|---|---|---|---|---|---|
| D-01 | current | **100 % local, zero cost, no cloud APIs.** | Hard constraint. | user · 10-18 | — |
| D-02 | current; use narrowed by D-35 | A **macOS menu-bar app** that captures **any system audio** (Spotify, browsers, players, local video). No microphone in v1. | Goal of the app. | user · 10-18 | `research/00` §11 |
| D-03 | current | **Models only from official orgs, or our own conversion of an official checkpoint.** A third-party conversion is at most a bench reference (D-23). | Hard constraint; `research/03` §6 rates individuals' conversions as low-trust. | user · 10-18, 10-26 | TEST-PLAN ASR-13, MODEL-02 |
| D-04 | current | Sources **EN, PT (pt-BR, pt-PT), SV**; **Swedish essential in v1**. The viewer pins the source language (no auto-detect). | Auto-detect gave wrong-language output in other apps. | user · 10-18 (SV); research (pinning) | `research/13`, TEST-PLAN ASR-06 |
| D-05 | current | **Target chosen at runtime.** Portuguese target = **European Portuguese (pt-PT)**. | Owner's choice. Only Apple `.highFidelity` and TranslateGemma wrote genuine pt-PT. | user · 10-18 | ENGINES |
| D-06 | current; hotkey planned | Overlay shows the **translation only**, on 2 lines, above everything including fullscreen video. A peek-original hotkey is planned, not built (12-08). | Owner's choice. | user · 10-18; research (2 lines, hotkey) | `research/06`, TEST-PLAN OVL-* |
| D-07 | superseded by D-35; display by D-31 | **Latency first:** ~1 s from speech to translated text, accuracy second; dimmed drafts at once. | Owner's priority; viewers dislike both lag and rewrites. | user · 10-18, 10-22 | `research/14`, TEST-PLAN DISP-* |
| D-08 | current | **Transcribe-only mode** (source-language subtitles), chosen automatically when source = target. | Owner's request. Before the delay it was also faster: 0.28–0.45 s median. | user · 10-22 | TEST-PLAN MODE-* |
| D-09 | current | **Song lyrics are translated too**; no music suppression. The hallucination guard stays on for instrumentals. | Owner's choice. | user · 10-18 | TEST-PLAN VAD-03, ASR-11 |
| D-10 | superseded by D-36 | **Personal use only**, so non-commercial licences are fine; revisit before publishing. | Licences of TranslateGemma, MiLMMT, TED fixtures. | research · 10-18 | `research/00` §11 |
| D-11 | current | **Accuracy goals stay strict** (WER ≤ 10 % EN/SV, ≤ 7 % pt-BR) but don't block the prototype; accuracy work follows a working app. The latency-first engines missed them (EN 10.3 %, SV 13.3 %). v0.5 (D-35) was that accuracy phase: see BENCHMARKS. | Owner: "keep strict as goals; get back to accuracy after the app is working". | user · 10-26 | TEST-PLAN ASR-01, ASR-03 |
| D-35 | current | **Quality mode (v0.5): films and series only; live calls out of scope.** The playback delay is spent on quality: windowed recognition, units cut by a strict sync rule, professional timing. | Owner: "forget the live calls use case"; `research/19` showed what a delay buys. | user · 11-17 | `research/19`, `research/20` |

## Engineering

### Audio and head start

| ID | Status | Decision | Why | Who · date | Source |
|---|---|---|---|---|---|
| D-13 | current | **Capture:** Core Audio global process tap + private aggregate device; the real-time callback only copies; stall and silence watchdogs rebuild everything. | Silent capture is the top failure in other apps, and it happened here after a sample-rate change. | research + bench · 10-18/10-20 | `research/01`, `research/13`, TEST-PLAN CAP-* |
| D-34 | partly superseded by D-37 | **Head start (v0.4):** all sound goes to the virtual output **Captionist Delay**, which reports a fixed latency (then 1.5 s), so players hold back the picture. The app plays the captured sound to the real device that much later and shows each block when its first word is heard. Driver: Apple's NullAudio sample (MIT), ~110 lines changed; only the viewer installs it. *Changed since:* it was an optional mode, off at launch (always on since D-37), and it switched off when the viewer picked another output (followed since D-51). | Pipeline latency (~1.8 s) was near the state of the art; delaying the sound lands captions on time at no quality cost. Measured: picture held back 1.46–1.48 s in Chrome, Safari and QuickTime, lip sync kept, no drift in 30 min. Rejected: libASPL (single maintainer), BlackHole (GPL), a driverless aggregate (players ignore its safety offset). | user · 11-09, 11-15 | `research/18`, SECURITY S11, TEST-PLAN HS-* |
| D-37 | current | **Delay 5 s, always on with captions; instant mode removed.** The driver is required: without it the menu shows install steps (a guided installer is planned). Driver source pin `bf76087f…` (`Driver/LSSDelay/README.md`; 12-08: replaces the stale `f8580a72…`). | Players honour 5 s (QuickTime 4.96 s, Chrome 4.96 s, Safari 4.98 s). PT→EN chrF 61.1 at 5 s vs 66.6 for whole sentences. Heard sound ≈ picture ±10 ms. | user · 11-18 | `research/19` E2/E5, `research/20` WP1–2, SEC-11 |
| D-45 | partly superseded by D-48 | **Countdown** 5…1 while the delay fills, at start and resume. *Replaced:* a pause only showed "Paused · sound ends in N s"; sound was cut only once the player stopped its output. | Owner's idea. QuickTime keeps its output running ≥ 4 s after pause, so silence is the first signal. | user · 11-18 | `research/20` WP11 |
| D-48 | current | **A pause cuts the sound at once:** 0.4 s of digital silence after sound = pause; the delayed sound and its subtitles are dropped; the overlay counts "Stopped" 5…1, then shows "Paused", and counts down the refill on resume. | Owner: hearing the next 5 s after pausing is a spoiler. Risk: true digital silence ≥ 0.4 s mid-film also cuts up to 5 s. | user · 11-22 | `research/20` test round 2 |
| D-51 | current | **Output changes and pause, hardened:** (a) a new default output (e.g. Bluetooth headphones) is re-routed once, 1 s after the changes settle; (b) if the delayed playback misses ≥ 90 % of its frames for 1.5 s, the capture rebuilds (at most once per 10 s); (c) a pause needs ≥ 2 s of sound before the silence. | Owner's test: connecting headphones mid-film left the sound silent (two rebuilds raced; not reproduced exactly, hence the self-repair). A notification chime followed by silence was cut and never heard. | user · 11-24 | `research/20` test round 3, CAP-13 |

### Speech recognition

| ID | Status | Decision | Why | Who · date | Source |
|---|---|---|---|---|---|
| D-14 | superseded by D-38 | **ASR EN/PT:** Nemotron 3.5 streaming at its trained 320 ms chunk, Core ML on the ANE. | 0.45 s EN / 0.37 s PT median, never revises; FluidAudio at 560 ms: 0.61 s. | bench · 10-25 | ENGINES, `research/16` I1 |
| D-15 | superseded by D-39 | **ASR SV:** KB-Whisper-small through whisper.cpp in-process; 4 s window, 0.2 s hop, LocalAgreement-2. | 0.28 s median; WhisperKit, KB-base, wav2vec2 and Nemotron were slower or worse. | bench · 10-25 | ENGINES, `research/16` |
| D-26 | current | **Mel front-end:** FluidAudio's `AudioMelSpectrogram.swift` (Apache-2.0, attributed) copied into LSSSpeech; no FluidAudio dependency. | Bit-identical to the bench; avoids its binary xcframework. | user · 10-26 | — |
| D-38 | current | **ASR EN/PT: Nemotron Unified 0.6B**, our Core ML conversion: a 15 s window every 1 s; a word commits once 1 s of audio follows it. The `.nemo` is opened only in Docker without network. | WER Europarl-ST pt 12.1 → 7.05 %, falar 14.0 → 9.9 %; ~75 ms per window; commit lag p50 1.5 s, max 2.05 s. | user · 11-18 | `research/20` WP3, SEC-12 |
| D-39 | partly superseded by D-47, D-50 | **ASR SV: KB-Whisper-medium** (q5_0, 0.5 GB); large rejected for its lag. *Replaced:* LocalAgreement-2 over windows up to 15 s. | FLEURS sv WER 18.1 → 6.0 %; large 4.9 % but ~4.7 s commit lag. A commit on timestamps fails: whisper.cpp times clamp or reverse. | user · 11-18 | `research/20` WP4 |
| D-47 | current; SV window 10 s since D-50 | **Swedish uses the EN/PT loop:** the windowed commit on whisper.cpp DTW word times; LocalAgreement removed. Every engine restarts its clock at `reset()`. | Owner's test: Swedish subtitles stopped (a clock bug) and were messy. SV→EN chrF++ 60.9 → 63.8; late subtitles 6/36 → 1/22; WER 6.0 → 7.7 %. | user · 11-22 | `research/20` test round 2 |
| D-49 | current | **One shared speech-engine shell, no per-language code:** `WindowedSpeechEngine` owns the loop, clock, commit rule and warm-up; a `WindowDecoder` supplies only the model; per-engine numbers are data in `EngineMatrix` (ARCHITECTURE §2). | A per-engine clock caused the Swedish bug (D-47); duplicated code drifts. No loss: PT WER 7.05 → 7.03 %, PT→EN chrF 62.3 = 62.3; SV WER 7.7 → 7.1 %, SV→EN 63.8 → 63.6. | user (code review) · 11-22 | `research/20` test round 2 |
| D-50 | current | **Swedish encoder on Core ML fp16** (our conversion, hash-checked, required), **10 s windows, cutter budget 2.3 s.** Decode 1.0 → 0.71 s per window; WER 7.1 → 6.6 %; commit lag p50 2.6 → 2.2 s. | Owner: Swedish subtitles were "more broken, fewer words, moving faster". Per 15 s window: encoder 536 ms + decoder 421 ms. Rejected: a shorter audio context, WhisperKit, an fp32 encoder (ran on the GPU). Budget 2.3 s: 3.7 words per unit, 1.5 s on screen, ≤ 0.2 s late; 2.1 s: 4.1 words, but 1 in 3 up to 0.8 s late. | user · 11-23 | `research/20` |

### Translation

| ID | Status | Decision | Why | Who · date | Source |
|---|---|---|---|---|---|
| D-16 | superseded by D-31, D-32, then D-41 | **Clause policy:** close a clause at punctuation or 8 words and translate it once; a fast engine drafts the rest. | Re-translating sentences: 0.9–4.8 s; clauses: 0.40–0.62 s. | bench · 10-25 | `research/16`, TEST-PLAN SEG-01, LAT-01, LAT-05 |
| D-17 | current (reworded 12-08) | **Two translators never share hardware:** never two Apple Translation modes at once; one MLX model, in one process. Written for draft and commit engines; it now covers a translator and its fallback. | Mixing Apple modes: 0.87 s; a second MLX process: +30–80 % per call. | bench · 10-25 | ENGINES, TEST-PLAN LAT-02, LAT-06 |
| D-25 | obsolete (D-46) | **TranslateGemma on MLX Swift:** our model config gets `rope_scaling {linear, 8}`, because mlx-swift-lm 3.32.3 ignores `rope_parameters` (issue #722). | Fluent but wrong output otherwise. | user · 10-26 | ENGINES |
| D-33 | superseded by D-40, D-46 | **Latency pass:** Apple `.highFidelity` for EN→pt-PT; speculative translation of the open block; VAD silence counted from the last confident speech frame (still used). Rejected: previous-block context (MiLMMT copies it: −10 to −16 chrF), Nemotron 160 ms (4.9 % WER vs PyTorch), early punctuation probability (max ~0.4, no signal), CTranslate2/Marian (a new native library for ~0.1 s). | Word→screen median: EN→pt-PT 2.37 → 1.88 s, SV→pt-PT 2.45 → 2.05 s, PT→EN 2.01 → 1.82 s, PT transcribe 1.98 → 1.78 s; p90 0.7–1.3 s lower. | user · 11-02 | `research/17` addendum |
| D-40 | current | **Translators, no context:** PT→EN MiLMMT-1B (Apple `.lowLatency` fallback); any→SV MiLMMT-1B; all other pairs Apple `.highFidelity`. The fallback takes over after 1.5 s. | MiLMMT +5.5 chrF on PT→EN units but writes Brazilian, so pt-PT stays on Apple; context added ≤ +0.9 chrF. | user · 11-18 | `research/19` E3, `research/20` WP6 |
| D-41 | current; SV lag 2.3 s since D-50 | **Unit cutter (strict sync):** a unit must be translated before its first word is heard: `end + asr_lag + mt ≤ start + 5 s`. A whole sentence if it fits, else the longest prefix ending at a clause boundary. ASR lag: Nemotron 2.1 s, Whisper 2.6 s; MT 0.8 s. | Matches the reference simulation (842 vs 826 units). PT→EN document chrF 57.4 → 62.3. SV: a 1.6 s lag gave longer units but only +0.3 chrF, and late subtitles. | user (rule) · bench · 11-18 | `research/20` WP5–6 |

### Subtitles and UI

| ID | Status | Decision | Why | Who · date | Source |
|---|---|---|---|---|---|
| D-31 | partly superseded by D-42 (timing) | **Final-only subtitles:** only finished blocks; no word-by-word text, no grey drafts, never corrected; transcribe-only too. The second translator is only a fallback. Its timing (2–6 s per block) gave way to D-42. | Owner's test of v0.2: word-by-word text and drafts distract and feel late. | user · 11-01 | `research/17`, TEST-PLAN DISP-* |
| D-32 | superseded by D-41 | **Block rule:** close a block at a sentence end, a 0.3 s pause, a comma after 4 words, or at 12 words / ~3.5 s. | Simulated on recorded runs. Smaller blocks (4–5 words) changed latency by −7 to −13 pp but gave 15–41 % blocks of 2–3 words and agreement errors. | user · 11-01, 11-02 | `research/17` |
| D-42 | current | **Professional timing:** on at the first word heard; off 0.5 s after the last word, stretched to 17 characters/s (0.83–7 s); ≤ 2 × 42 characters; chained across gaps < 0.5 s; late translations show when ready. | Netflix and BBC practice. Median on-time error: 15 ms. | user · 11-18 | `research/20` WP7 |
| D-43 | current | **Video offer:** when a browser or player plays sound for 3 s with captions off, a panel offers Turn On / Not Now / Never for this app. It never takes focus, ignores clicks for 0.6 s, skips call and music apps and the lock screen; only "Never" app IDs are stored. Sleep turns captions off. | Owner's request; rules from the security check. | user · 11-18 | `research/21`, SEC-13 |
| D-44 | current; a panel since 11-22 | **Menu-bar panel** (SwiftUI, Liquid Glass): On/Off, language pickers with swap, the 5 s delay always visible, caption size, "Ask when a video starts"; right click for About and Quit. Planned as a popover; a panel below the icon since the 11-22 test (noted 12-08). | Design research (HIG, WWDC25). | user · 11-18 | `research/21` |

### Models, warm-up and security

| ID | Status | Decision | Why | Who · date | Source |
|---|---|---|---|---|---|
| D-19 | partly built (corrected 12-08) | **Warm up before captions start and before a pair switch.** *Built:* engines load and run one silent inference or dummy translation ("Preparing …"); the old pair runs until the new one is ready; loaded engines are reused and stay loaded while captions are off; models are set up once by `scripts/setup-models.sh`. *Planned:* a keep-alive, unloading the LLM when idle (`MLXTranslationEngine.unload()` exists but is unused), onboarding that downloads and compiles models. | Cold starts of 1.5–110 s must never reach the viewer. | research · 10-20 | ARCHITECTURE §4, TEST-PLAN WARM-* |
| D-23 | partly obsolete: stand-in removed (D-30) | **Nemotron stand-in (dev only):** DEBUG builds could load the aufklarer conversion after a hash check; never in `models.json`. *Still in force:* read `vocab.json`, never `tokenizer.model`; the overlay renders plain text only. | Security review: Core ML graphs can't run code; the residual risk is wrong text. | user + security review · 10-26 | `research/17` (T4), TEST-PLAN MODEL-02, ASR-13 |
| D-24 | current | **VAD: official Silero v6.2.3, converted by us** to Core ML. | D-03. | user · 10-26 | `scripts/convert-silero.sh` |
| D-28 | current (done 11-01) | **Security rules S1–S10** (SECURITY) adopted once v0.1 worked: sandbox, model hash checks, SEC-01…09 tests. | Owner: "after v0.1 works". | user · 10-26 | SECURITY, `research/17` |
| D-30 | partly superseded by D-50 | **How D-28 was built:** expected hashes ship in the signed app (`models.json`), plus untracked local pins for our Core ML conversions; aufklarer removed; no global pause hotkey (⌃⌥⌘C tried; the menu toggle is enough). *Replaced:* the SV Core ML encoder was optional. | Keeps hashes away from anything that can write `bench/models`; toolchains produce different Core ML bytes. | user · 11-01 | SECURITY "Implemented" |
| D-36 | current | **Commercial-safe licences only** (Apache, MIT, OpenMDW, Gemma Terms, Apple); no non-commercial models, no fine-tuning; ≤ ~3 GB per pair. Notices in `App/Legal`, shown in About. | Owner's rule; Gemma Terms items (a)–(d) per the security check. | user · 11-17/18 | SECURITY, TEST-PLAN SEC-14 |

### Build and tooling

| ID | Status | Decision | Why | Who · date | Source |
|---|---|---|---|---|---|
| D-12 | current | **Native Swift:** thin Xcode app (XcodeGen) + `Packages/LSSKit`; pure logic in `LSSCore`, with no ML, audio or UI imports. | "Best tool for the job"; fast unit tests. | user (stack) · research (layout) · 10-18/10-20 | ARCHITECTURE §2 |
| D-18 | current | **Runtimes:** whisper.cpp for Whisper, MLX Swift for LLMs; never llama.cpp (duplicate ggml symbols) or WhisperKit (slower here). | Library clash; measured speed. | research + bench · 10-18/10-25 | ARCHITECTURE §2 |
| D-20 | current | **Stable signing identity** from the first build; one installed copy. | Ad-hoc rebuilds lost the audio-capture permission. | bench · 10-20 | ARCHITECTURE §5, TEST-PLAN CAP-06 |
| D-21 | current | Develop on **macOS 26.6.x**; test macOS 27 later. | Reports of blank ANE output and fullscreen changes on 27. | research · 10-18 | `research/00` §10 |
| D-22 | current | **Disk:** bench downloads ≤ ~30 GB, under `bench/`; delete what isn't needed. | Owner's rule. | user · 10-18 | `bench/STATUS.md` |
| D-27 | current; repo scope 12-06 | **Signing:** Apple Development certificate; Team ID in the untracked `App/Local.xcconfig`. **Repo:** a whitelist `.gitignore` keeps what builds and runs, plus the reviewed docs (public since 12-06); research, models and media stay local; commits use a noreply address. **v0.1 scope:** EN/PT/SV × EN/pt-PT/SV, overlay + menu bar; onboarding, downloads and fallbacks deferred. | Owner's choices. | user · 10-26, 11-01, 12-06 | plan |
| D-29 | current | **Build deviations, now in ARCHITECTURE:** engine protocols in LSSCore; `LSSRuntime` maps `EngineMatrix` to engines for the app and lss-diagnose; minimum macOS 26.4; whisper.cpp v1.9.5 (submodule) as a static xcframework. | Keeps LSSCore testable; one source of truth for engine choice. | build · 10-26 | ARCHITECTURE §2 |
| D-46 | current | **Removed in v0.5:** Nemotron 320 ms and its converter, KB-Whisper-small, TranslateGemma, the block segmenter and presenter, speculative translation. | Replaced by D-38…D-42. | build · 11-18 | — |
