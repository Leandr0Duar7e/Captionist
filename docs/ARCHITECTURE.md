# Captionist: architecture

> Captionist was called LocalSoundSubtitles until v0.5; folders, modules (`LSS*`) and the bundle ID keep that name. Paths under `research/` point to lab notes that are not in this repository.

**Version:** v0.5.0 (quality mode), 2026-11-18.
**Related:** [`DECISIONS.md`](DECISIONS.md) (every decision, D-xx) · [`ENGINES.md`](ENGINES.md) (engine choices; wins if this file disagrees) · [`TEST-PLAN.md`](TEST-PLAN.md) · [`SECURITY.md`](SECURITY.md) · [`BENCHMARKS.md`](../BENCHMARKS.md)

## 1. The pipeline

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="images/architecture-dark.svg">
  <img src="images/architecture-light.svg" alt="Any app plays sound into the Captionist Delay virtual device; a process tap copies it. Sound path: a 5 s delay line, then the speakers. Subtitle path: Recognise (LSSSpeech), Cut (LSSCore), Translate (LSSTranslation), Time (LSSCore), Show (LSSUI). Speakers and subtitles meet in sync." width="100%">
</picture>

All Mac sound takes two paths. The **sound path** plays it 5 s late. The **subtitle path** uses those 5 s to make each subtitle, so both reach you together: each subtitle appears a median 15 ms after its first word (pipeline clock). Without the driver, captions can't start (D-37).

| Step | Module | What it does | Runs on |
|---|---|---|---|
| **Capture** | LSSAudio | Players output to **Captionist Delay**, a virtual device that reports 5 s of latency, so they hold the picture back 5 s. A process tap copies the mix. One copy goes through the 5 s `DelayLine` to your real output; the other is downmixed to 16 kHz for recognition. | Core Audio real-time thread |
| **Recognise** | LSSSpeech | Silero VAD gates speech. `WindowedSpeechEngine` decodes a sliding window every 1 s (15 s for EN/PT, 10 s for SV) and keeps a word once 1 s of audio follows it. Models: Nemotron Unified (EN/PT, Core ML), KB-Whisper medium (SV, whisper.cpp). | Neural Engine (EN/PT), GPU (SV) |
| **Cut** | LSSCore | Cleans the words, then `UnitCutter` sends a unit only if `unit_end + recognition_lag + translation_time ≤ unit_start + 5 s`: a whole sentence if it fits, else a clause. | CPU |
| **Translate** | LSSTranslation | `TranslationScheduler` translates each unit once, in order; after 1.5 s it falls back to the second engine. MiLMMT-1B (MLX) or Apple Translation, chosen per pair. Skipped when source = target (transcribe only). | GPU (MLX); Apple's system service |
| **Time** | LSSCore | `SubtitleTimer` shows a subtitle at its first word heard and hides it 0.5 s after its last word, never before reading time; at most 2 × 42 characters. | CPU |
| **Show** | LSSUI | Overlay above all Spaces and fullscreen video, a 5 s countdown on start and on pause, the menu-bar panel, and the offer to turn captions on when a video starts. | Main thread |

On pause (0.4 s of digital silence after sound), the delayed sound is cut at once and its subtitles dropped (D-48). Apple runs one Translation mode at a time, so the app never pairs `.lowLatency` with `.highFidelity` (D-17).

## 2. Repository layout

```
Captionist/
├── App/                      Xcode app (XcodeGen project.yml): a thin shell that wires the packages
│   ├── LocalSoundSubtitles/  AppDelegate (single instance), AppController (menu ↔ pipeline), entitlements, models.json
│   └── Legal/                NOTICE, TERMS (Gemma use restrictions), licence texts, Credits.html
├── Packages/LSSKit/          all logic, as SwiftPM targets testable without the app
│   ├── Sources/
│   │   ├── LSSCore/          pure Swift, no audio, ML or UI imports
│   │   │   ├── Pipeline/     PipelineCoordinator, engine protocols, CaptureGate, SpeechGate, PlaybackDetector
│   │   │   ├── Streaming/    WindowedSpeechEngine: the one window loop, clock and commit rule (D-49)
│   │   │   ├── Segmenter/    UnitCutter (strict sync rule, D-41), BoundaryWords
│   │   │   ├── Scheduling/   TranslationScheduler, deadlines
│   │   │   ├── Presenter/    SubtitleTimer (D-42), CaptionState
│   │   │   ├── Text/         TextSanitizer, DisplaySanitizer
│   │   │   └── Model/        Language, Transcript, EngineMatrix (per-engine numbers as data)
│   │   ├── LSSAudio/         Tap (capture, PlaybackMonitor), Playthrough (DelayLine), Output (OutputRouter),
│   │   │                     Ring (lock-free SPSC), DSP (resampler), Watchdog, File (WAV as live input)
│   │   ├── LSSSpeech/        Engines/Nemotron (Core ML), Engines/Whisper (whisper.cpp), VAD (Silero)
│   │   ├── LSSTranslation/   Engines/MLX (MiLMMT), Engines/Apple (TranslationSession per pair and mode)
│   │   ├── LSSModels/        ModelRegistry + ModelIntegrity: hash-check every model file before use
│   │   ├── LSSRuntime/       EngineFactory: EngineMatrix → concrete engines (app and lss-diagnose)
│   │   ├── LSSUI/            Overlay, MenuBar (StatusPanel), Offer, System (lock / sleep events), Settings
│   │   └── lss-diagnose/     CLI: runs a WAV through ASR, MT or the whole pipeline; source of BENCHMARKS.md
│   └── Tests/                unit tests for Core, Audio, Models and Speech
├── Driver/LSSDelay/          the "Captionist Delay" virtual output (Apple's NullAudio sample, adapted)
├── scripts/                  build-*, install/uninstall-driver, setup-models + convert-* (sandboxed), test-unit,
│                             check-security, lint
├── bench/                    model manifest and conversion sandbox (data and results are not in the repo)
├── vendor/whisper.cpp/       submodule, built by scripts/build-whisper.sh
└── docs/                     this file, DECISIONS, ENGINES, SECURITY, TEST-PLAN
```

Why this split:
- **LSSCore has no audio, ML or UI imports.** Everything that decides what appears on screen (cutting, scheduling, timing, sanitizing) is unit-tested in milliseconds on recorded event streams. Engine protocols live here too (D-29).
- **One shell, many models.** The window loop, clock, commit rule, cutter and timer exist once. An engine supplies only `decode(window) → timed words`; its numbers (window, commit lag, seam tolerance) are data in `EngineMatrix`. Tests check that every language runs the same loop.
- **Each engine is a folder behind a protocol.** Adding a model means one decoder plus one `EngineMatrix` entry. The translation fallback per pair is data too.
- **MLX needs Xcode's Metal toolchain** for its shaders, so `LSSTranslation` builds with `xcodebuild`; every other target also builds with plain `swift build`.
- **Never link whisper.cpp and llama.cpp together** (duplicate ggml symbols, whisper.cpp #1887). Whisper models use whisper.cpp, LLMs use MLX (D-18).

## 3. Threads and real-time rules

| Where | Runs on | Rule |
|---|---|---|
| Capture callback (IOProc) | Core Audio real-time thread | Copies into the SPSC ring, the delay line and the output buffer only: no allocation, locks, logging or Swift `Task`s. Never traps; bad timestamps play silence. |
| Audio pump | a drain task (stamps arrival) + one processing task | Reads the ring, resamples, feeds VAD + ASR. Keeps at most 3 s of backlog: drops the oldest and counts the drops. |
| Speech engine | actor | One resident instance per language, in-process; Core ML with `.cpuAndNeuralEngine`. |
| Translation scheduler | actor | Units in order, each translated once; 1.5 s deadline, then the fallback engine; never empty text. |
| SubtitleTimer → UI | pipeline actor → main actor | Publishes at most 30 Hz, only on change, plain text only. |
| Watchdogs | timers | Capture stall after 3 s; delayed playback broken for 1.5 s (`PlaybackHealth`, D-51); pause = 0.4 s of digital silence. |

## 4. Cold starts and warm-up

| Component | Cold | Warm |
|---|---|---|
| Nemotron Unified (Core ML) | load + warm-up 0.2–0.7 s | ~75 ms per 15 s window |
| KB-Whisper medium (whisper.cpp, Metal) | load + warm-up ~2.3 s | ~0.7 s per 10 s window |
| MiLMMT-1B (MLX) | load 0.7–2.2 s + first call 0.2–1.6 s | ~140 ms per line |
| Apple Translation `.highFidelity` | 0.6–1.5 s first call per pair | ~0.3 s per clause |

What the app does (D-19):
1. **Before capture starts**, it loads the engines for the chosen pair and runs one silent inference and one dummy translation. The overlay shows "Preparing …" until they are ready.
2. **On a language change**, it prepares the new pair in the background and keeps the old one running until the new one is warm. Loaded engines are reused across switches and stay warm while captions are off.
3. **Models are set up once**, before the first run, by `scripts/setup-models.sh` (download, sandboxed conversion, Core ML compile), never on first use.

Planned: keep-alive inference so the Neural Engine doesn't evict idle models, and unloading the LLM after long idle (`MLXTranslationEngine.unload()` exists but isn't wired yet).

## 5. Process and packaging

- One app bundle, an accessory app (no Dock icon), single instance. Launched through LaunchServices (Finder, `open`, login item) so the menu-bar item and permission attribution work.
- Signed with a **stable identity** from the first build (Team ID in `App/Local.xcconfig`). Ad-hoc signing loses the System Audio Recording permission on every rebuild (D-20).
- Sandboxed, with no network entitlement. No helper processes; an XPC helper is the planned way to add in-app model downloads.
- Models stay outside the app, in the folder set at build time (`bench/models` in a source build). Every file is checked against the SHA-256 in the bundled `models.json` on each launch before any engine opens it. Only official-org files or our own conversions of official checkpoints are allowed (D-03).
