# Captionist: architecture and repository layout

> Captionist was called LocalSoundSubtitles until v0.5. Folders, modules (`LSS*`) and the bundle ID keep the old name. Paths under `research/` and `bench/` point to lab notes and raw data that are not in this repository.

Status: **v0.5.0 (quality mode), 2026-11-18** (v0.1 built 10-26; final-only blocks in v0.3; Sync Captions in v0.4; v0.5: 5 s delay always on, windowed ASR, unit cutter, professional timing, video offer, D-35–D-46. Layout below; deviations recorded in `DECISIONS.md` D-29: engine protocols + `PipelineCoordinator` in LSSCore, an `LSSRuntime` factory target, macOS 26.4 minimum). Decisions are logged in [`DECISIONS.md`](DECISIONS.md). Engine choices and fallbacks are in [`ENGINES.md`](ENGINES.md), which wins if this file disagrees about an engine. Tests are in [`TEST-PLAN.md`](TEST-PLAN.md). The evidence is in `research/` (v0.5: `19-quality-mode.md`, `20-v0.5-build-plan.md`, `21-menubar-design.md`).

## 1. What the app does, in one pipeline

```
 any app playing audio ──► default output = "Captionist Delay" (virtual, reports 5 s: players hold the picture)
        │  (coreaudiod mixes it)
        ▼
 ┌─ LSSAudio ───────────────────────────────────────────────────┐
 │ process tap + real device in one aggregate → IOProc           │ real-time thread: copies only
 │   ├─► DelayLine (5 s, host-time aligned; cut() on pause) ──► real speakers / headphones
 │   └─► SPSC ring → downmix + resample to 16 kHz                │
 │ OutputRouter (switch / restore output) · PlaybackMonitor      │
 └───────────────┬──────────────────────────────────────────────┘
                 │ 16 kHz blocks, stamped on arrival (drain task) → wall-clock ↔ audio-time map
                 ▼
 ┌─ LSSSpeech + LSSCore/Streaming ──────────────────────────────┐
 │ Silero VAD gate (parallel)                                    │
 │ WindowedSpeechEngine (one shell for every language): buffer,  │
 │   15 s windows every 1 s, engine clock, commit at +1 s        │
 │   around a WindowDecoder (only the model):                    │
 │   EN/PT NemotronUnifiedDecoder · SV WhisperDecoder (DTW times)│
 │ → committed words with audio times + the engine clock         │
 └───────────────────────────────────────────────────────────────┘
                 ▼
 ┌─ LSSCore ────────────────────────────────────────────────────┐
 │ TextSanitizer + DisplaySanitizer (word by word, times kept)   │
 │ UnitCutter: end + asr_lag + mt ≤ start + 5 s; whole sentence  │
 │   if it fits, else clause / phrase-end prefix                 │
 │ TranslationScheduler: each unit once, in order, 1.5 s deadline│
 │ SubtitleTimer: on at first word heard, off at last + 0.5 s    │
 │   (≥ reading time), ≤ 2×42 chars, chain < 0.5 s, blank pauses │
 └──────┬──────────────────────────────────────────▲────────────┘
        │ units                                    │ translations
        ▼                                          │
 ┌─ LSSTranslation ─────────────────────────────────┴───────────┐
 │ MiLMMT-1B (MLX, GPU) · Apple .highFidelity / .lowLatency      │
 └──────────────────────────────────────────────────────────────┘
        │ CaptionState (≤ 2 lines), published ≤ 30 Hz
        ▼
 ┌─ LSSUI ──────────────────────────────────────────────────────┐
 │ Overlay NSPanel (all Spaces + fullscreen): captions,          │
 │   5-4-3-2-1 countdown; "Stopped" 5…1, then "Paused"           │
 │ Menu bar: NSStatusItem + StatusPanel · OfferPanel (offer)     │
 └──────────────────────────────────────────────────────────────┘
```

Two caption modes share this pipeline. **Translate** goes through UnitCutter → TranslationScheduler → SubtitleTimer. **Transcribe only** (chosen automatically when source = target) sends units straight to the SubtitleTimer. Captions are always delayed-sound captions (D-37): with captions on, all Mac sound is heard 5 s after capture and each subtitle appears when its first word is heard (median 15 ms after, pipeline clock). Without the driver, captions can't start.

Where each part runs: capture and text logic on the **CPU**; speech recognition on the **Neural Engine** for EN/PT (Core ML) and on the **GPU** for Swedish (whisper.cpp, Metal); the LLM translators on the **GPU** (MLX); Apple Translation in a **system service** outside the app. Never two Apple Translation modes at once (Apple serializes them, `research/16` B4).

## 2. Repository layout

```
Captionist/
├── App/                                 Xcode app target: thin shell that wires the packages together
│   ├── project.yml                      XcodeGen spec (generates the .xcodeproj; keeps diffs readable)
│   └── LocalSoundSubtitles/
│       ├── AppDelegate.swift            launch → warm-up → menu bar; single-instance guard
│       ├── Info.plist                   LSUIElement, NSAudioCaptureUsageDescription
│       ├── LocalSoundSubtitles.entitlements
│       └── Assets.xcassets              menu-bar template icon
│   └── Legal/                           NOTICE, TERMS (Gemma use restrictions), licence texts, Credits.html (About)
│
├── Packages/LSSKit/                     all logic lives here, as SwiftPM targets testable without the app
│   ├── Package.swift
│   ├── Sources/
│   │   ├── LSSCore/                     pure Swift; no audio, ML or UI frameworks
│   │   │   ├── Model/                   LanguageCode (incl. pt-PT / pt-BR), TranscriptEvent, Caption, Settings
│   │   │   ├── Pipeline/                PipelineCoordinator, CaptureGate, SpeechGate, PlaybackDetector (video offer rules)
│   │   │   ├── Segmenter/               UnitCutter (strict sync rule D-41), BoundaryWords (clause/no-end words)
│   │   │   ├── Presenter/               SubtitleTimer (D-42), CaptionState, line breaking
│   │   │   ├── Streaming/               WindowedSpeechEngine + WindowedStream + WindowCommitter: the one
│   │   │   │                            window loop, clock and commit rule for every language (D-47)
│   │   │   ├── Text/                    TextSanitizer: phrase blocklist, repetition loops, special tokens, empty text
│   │   │   ├── Scheduling/              latest-wins single-flight queue, deadlines, bounded drop-oldest buffers
│   │   │   └── Metrics/                 per-stage timings, RTF, first-appearance / committed lag, flicker counters
│   │   ├── LSSAudio/                    everything between coreaudiod and 16 kHz samples
│   │   │   ├── Tap/                     CATapDescription, aggregate (real device + tap), IOProc; PlaybackMonitor
│   │   │   ├── Output/                  OutputRouter: default output → delay device and back, volume mirroring (D-34)
│   │   │   ├── Playthrough/             DelayLine: realtime-safe 5 s delay timed by host time; lock-free cut()
│   │   │   ├── Devices/                 property listeners: default output, sample rate, DeviceIsAlive, process list
│   │   │   ├── Ring/                    lock-free SPSC ring buffer (IOProc writes, pump reads)
│   │   │   ├── DSP/                     downmix, resample 48/44.1 kHz → 16 kHz, gain normalization, RMS meter
│   │   │   ├── Watchdog/                stall (no callbacks) and digital-silence detection, rebuild with backoff
│   │   │   └── Permission/              first-run prompt trigger, "capture is silent" diagnosis, user messaging
│   │   ├── LSSSpeech/                   speech recognition behind one protocol
│   │   │   ├── (protocols in LSSCore)   SpeechEngine, WindowDecoder (decode a window → timed words), EngineError
│   │   │   ├── Engines/Nemotron/        NemotronUnifiedDecoder: one window on our Core ML conversion, models shared
│   │   │   │                            by EN/pt-PT/pt-BR (one copy in memory);
│   │   │   │                            mel front-end copied from FluidAudio (Apache-2.0)
│   │   │   ├── Engines/Whisper/         WhisperDecoder: one window through whisper.cpp (Metal), DTW word times
│   │   │   ├── VAD/                     Silero (FluidAudio VadManager), hysteresis, speech/music hint
│   │   │   └── Router/                  pinned language → engine + fallback chain from ENGINES.md
│   │   ├── LSSTranslation/              text translation behind one protocol
│   │   │   ├── TranslationEngine.swift  protocol: prepare(pair), warmUp(), translate(text, context), cancel()
│   │   │   ├── Engines/Apple/           TranslationSession per pair and mode (.lowLatency / .highFidelity), watchdog,
│   │   │   │                            availability/download checks
│   │   │   ├── Engines/MLX/             MLX Swift LLM runner (MiLMMT-46-1B 8-bit)
│   │   │   ├── Prompts/                 per-model prompt templates and stop rules
│   │   │   └── Variant/                 pt-PT guard (Brazilian marker check), same-language pass-through
│   │   ├── LSSModels/                   model files on disk
│   │   │   ├── Registry/                models.json: id, source repo + commit, files, SHA-256, size, license,
│   │   │   │                            who converted it (official org or us; never an individual's upload)
│   │   │   ├── Download/                resumable download (.partial + Range), verify, atomic move, stall watchdog
│   │   │   └── Storage/                 ~/Library/Application Support/LocalSoundSubtitles/Models, cleanup
│   │   ├── LSSUI/                       AppKit + SwiftUI
│   │   │   ├── Overlay/                 SubtitlePanel (NSPanel recipe), CaptionView, styles, edit mode
│   │   │   ├── MenuBar/                 NSStatusItem + StatusPanel below the menu bar (hero On/Off, languages, settings); right-click menu
│   │   │   ├── Offer/                   OfferPanel: non-activating video offer (D-43)
│   │   │   ├── Hotkeys/                 KeyboardShortcuts (no Accessibility permission)
│   │   │   ├── Settings/                settings window (titled; also hosts Apple Translation downloads)
│   │   │   └── Onboarding/              permission, test capture with level meter, model download, test translation
│   │   └── lss-diagnose/                CLI: runs recorded fixtures through every engine on ANE/CPU/GPU, prints health
│   └── Tests/
│       ├── LSSCoreTests/                fast unit tests (segmenter, stabilizer, sanitizer, scheduler)
│       ├── LSSAudioTests/               ring buffer, resampler, watchdog state machine (fake clock), level meter
│       ├── LSSSpeechTests/              golden-audio tests per engine (tagged slow)
│       ├── LSSTranslationTests/         golden-text tests per engine (tagged slow)
│       ├── LSSModelsTests/              registry/download/verify with a local file server
│       └── Fixtures/                    short audio clips + references (licensed for this use; see Fixtures/README)
│
├── bench/                               model bake-off harness (kept; reused for regressions)
│   ├── scripts/                         run_asr.py, score_asr.py, latency.py, mt_mlx.py, mt_eval.py, …
│   ├── swift/                           AsrBench (streaming harness), TapProbe (capture probe)
│   ├── results/                         summaries are kept; raw outputs are gitignored
│   └── media/, models/, vendor/         gitignored downloads
│
├── Driver/LSSDelay/                     "Captionist Delay" output-only virtual audio driver (Apple NullAudio
│                                        sample, adapted; built by scripts/build-driver.sh, installed by the user)
├── docs/                                ARCHITECTURE.md (this file), ENGINES.md, TEST-PLAN.md, DECISIONS.md
├── research/                            research reports 00–16 (history; docs/ is current)
├── scripts/                             developer scripts
│   ├── setup-signing.sh                 create/select a stable signing identity (permission survives rebuilds)
│   ├── build-app.sh / run-app.sh        xcodebuild; pkill old instance; `open -W` the single installed copy
│   ├── probe-capture.sh                 play a known tone with afplay; assert the app captured it (> −40 dBFS)
│   ├── test-unit.sh / test-golden.sh    swift test (fast) / slow golden-audio + golden-text suites
│   ├── fetch-models.sh / clean-models.sh / fetch-fixtures.sh
│   ├── convert-nemotron-unified.sh      Nemotron Unified → Core ML: .nemo unpickled only in Docker --network none
│   │                                    (scripts/nemotron/docker), config/tokenizer from the pinned tar, allowlisted
│   ├── setup-models.sh                  pinned downloads + sandboxed conversions of every shipped model
│   └── gen-models-json.py / gen-third-party.py / check-security.sh
└── .gitignore                           bench/media, bench/models, bench/vendor, build products, model caches
```

Why this split:
- **LSSCore has no Apple ML, audio or UI imports**, so the logic that decides what appears on screen (segmenting, stabilizing, scheduling, sanitizing) is unit-tested in milliseconds with recorded event streams.
- **One shell, many models.** Everything that is the same for every language (window loop, engine clock, commit rule, unit cutter, timing) exists once in LSSCore; an engine supplies only `decode(window) → timed words`. Per-engine numbers (commit lag, seam tolerance) are data in `EngineMatrix.speech(for:)`. Tests assert every language gets the same loop (ASR-18/19). One error type, `EngineError`, for every engine.
- **Each engine is a folder behind a protocol.** Swapping Nemotron for Parakeet, or Apple Translation for MiLMMT, is a registry/config change, not a rewrite. The fallback chain in `ENGINES.md` is data, not code.
- **MLX Swift needs Xcode's Metal toolchain** to build its shaders: `swift build` alone can't. So `LSSTranslation/Engines/MLX` and its tests build through `xcodebuild`; everything else also builds with plain `swift build`.
- **whisper.cpp and llama.cpp must never be linked into the same target** (533 duplicate ggml symbols, whisper.cpp #1887). We use whisper.cpp for Whisper models and MLX for LLMs, so llama.cpp must never be added. (WhisperKit was measured slower than whisper.cpp here, `research/16`.)
- **whisper.cpp needs its Core ML encoder built per model** (`WHISPER_COREML=1`, `ggml-model-encoder.mlmodelc` beside the GGML file). Recipe in `research/16`, addendum on the Core ML encoder.

## 3. Threads, queues and data rules

| Where | Runs on | Rule |
|---|---|---|
| IOProc (capture callback) | Core Audio real-time thread | copies into the SPSC ring (and, in sync mode, the delay line and the output buffer): no allocation, locks, logging or Swift `Task`s; never traps (bad timestamps play silence) |
| Audio pump | drain task (stamps arrival) + one long-lived processing task | reads the ring, resamples, feeds VAD + ASR; keeps ≤3 s backlog (drop oldest, count drops) |
| Speech engine | actor; Core ML on the ANE (Whisper decoder on Metal) | `.cpuAndNeuralEngine` for Core ML; one instance kept resident; in-process, no HTTP/IPC per window |
| Translation scheduler | actor | units in order, each translated once; deadline 1.5 s then fall back; never send empty text; never two Apple modes in flight; one MLX process |
| SubtitleTimer → UI | ticker in the pipeline actor → main actor | publish ≤30 Hz, only on change; plain text only |
| Watchdogs | timer on a utility queue | capture stall 3 s, delayed playback broken 1.5 s (`PlaybackHealth`, D-51), digital silence while a process is playing, translator hang 10 s, ASR no-output while VAD says speech |

## 4. Cold starts and warm-up

Measured cold costs on this Mac (see `research/15-benchmark-results.md` and `research/16`); rows marked *measure* are still to measure in the app:

| Component | Cold | Warm |
|---|---|---|
| FluidAudio Parakeet / Nemotron 560 (first ever: download + ANE compile) | ~75–110 s | load ~0.3 s |
| Nemotron Unified (our Core ML conversion) | load + warm-up 0.2–0.7 s | ~75 ms per 15 s window |
| whisper.cpp KB-Whisper-medium (Metal) | load + warm-up ~2.3 s | ~0.7 s per ≤ 15 s window |
| Apple SpeechTranscriber | ~4.7 s first load | ~0.14 s |
| Apple DictationTranscriber (Swedish fallback) | ~20 s load | — |
| Apple Translation `.highFidelity` | 0.6–1.5 s first call per pair | ~0.3 s per clause |
| Apple Translation `.lowLatency` | *measure* | 17–65 ms per line |
| MLX translation LLM | load 0.7–2.2 s + first call 0.2–1.6 s | MiLMMT ~140 ms per line (median 136 ms, BENCHMARKS.md) |
| Neural Engine after long idle | 45–55 s stall reported (VoiceInk #1003) | — |

Strategy, following your note that cold starts can be scheduled:
1. **At app launch** (background QoS): load the engines for the pinned source language and the selected target, then run one silent inference (ASR) and one dummy translation per active pair (Apple Translation: "Hello." → target). The menu-bar icon shows "warming up" until both report ready. Capture starts only after the engines are ready.
2. **On a source/target change from the menu**: prepare the new pair in the background *before* switching. Keep showing the old pair until the new one has answered its dummy translation.
3. **Before speech arrives**: the tap's process list says when an app starts playing (`kAudioProcessPropertyIsRunningOutput`). Use that edge to (re)warm anything that was unloaded, so it's ready by the time the VAD detects speech.
4. **While enabled**: keep models resident, plus a tiny keep-alive inference every ~60 s of silence, so the ANE doesn't evict them.
5. **When idle for a long time** (configurable, e.g. 10 min with no playback): unload the LLM translator first (largest memory), then ASR. Re-warm on the next playback edge.
6. **First install**: model downloads plus ANE compilation happen in onboarding with a progress bar, never on first use.

## 5. Process and packaging

- One app bundle, accessory app (no Dock icon). Single instance. Launched via LaunchServices (Finder, `open`, login item) so the menu-bar item and permission attribution work.
- Signed with a **stable identity** from the first build. Ad-hoc signing loses the System Audio Recording grant on every rebuild; reproduced during benchmarking.
- No helper processes in v1. An XPC helper is the escape hatch if an engine must be isolated (crash containment or a library clash).
- Models live in `~/Library/Application Support/LocalSoundSubtitles/Models`, with hashes pinned in `models.json`. Only official-org files or our own conversions of official checkpoints are allowed (`DECISIONS.md`, D-03).
