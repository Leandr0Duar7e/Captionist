# Captionist

**Live subtitles for anything playing on your Mac. Translated, on-device, and in sync, because the sound waits for the subtitles.**

A macOS menu-bar app: films, series, YouTube, lectures, in any player or browser, with subtitles above every window, fullscreen video included. No cloud, no account.

<p align="center"><img src="docs/images/panel.png" alt="Captionist menu-bar panel: captions on, Swedish to European Portuguese, 5 s head start" width="380"></p>

> [!NOTE]
> **Work in progress (v0.5).** It works every day on my Mac, but there is no download yet. To hear when the first signed build ships, click **Watch → Custom → Releases** at the top of this page. Until then you can [build it from source](#build-from-source).

**What's technically interesting**

- **A 5 s head start for the subtitles.** A small virtual audio device makes every player hold its picture back 5 s. The app hears the sound at once, and the speakers hear it 5 s later, so each subtitle is ready before its first word is spoken. Every live-caption app I found works *after* the audio.
- **Windowed speech recognition on the Neural Engine.** NVIDIA's Nemotron Unified, converted to Core ML here, decodes the last 15 s every second with full context. A word is kept once 1 s of audio follows it. European Portuguese word error rate (WER) drops from 12.1 % to 7.1 %.
- **Professional subtitle timing from a strict sync rule.** Speech is cut into units that are always translated before their first word is heard. Each subtitle appears within 15 ms (median, pipeline clock) of that word: at most 2 × 42 characters, with reading-speed timing.

Swift 6.2 · SwiftUI/AppKit · Core Audio process taps + an AudioServerPlugIn driver · Core ML (ANE) · whisper.cpp (Metal) · MLX Swift · Apple Translation · Python/Docker for model conversion

Sources: English, Portuguese, Swedish. Captions in: English, European Portuguese, Brazilian Portuguese, Swedish, or the original language.

## How the head start works

```mermaid
flowchart LR
    A["<b>Any app plays sound</b><br/>Default output: the<br/>'Captionist Delay' device.<br/>It reports 5 s of latency,<br/>so players hold the<br/>picture back 5 s."]
    B["<b>Captionist hears it now</b><br/>Speech recognition,<br/>translation and timing<br/>have 5 s to finish<br/>each subtitle."]
    C["<b>You hear it 5 s later</b><br/>Sound goes to your<br/>speakers in step with the<br/>delayed picture, and the<br/>subtitle lands on the<br/>first word."]
    A --> B --> C
```

A unit of speech is sent out only if `unit_end + recognition_lag + translation_time ≤ unit_start + 5 s`. Whole sentences go out when they fit; otherwise the cut is at a clause boundary. When you pause, the delayed sound is cut at once, so you hear nothing past the pause. A 5-4-3-2-1 countdown covers the head start. Plugging in headphones mid-film moves the sound to them.

Architecture: [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md). Every decision, with its evidence: [`docs/DECISIONS.md`](docs/DECISIONS.md).

## Results

v0.5 (quality mode) against v0.4:

| | v0.4 | v0.5 |
|---|---|---|
| European Portuguese speech, word error rate (Europarl-ST) | 12.1 % | **7.1 %** |
| Swedish speech, word error rate (FLEURS, 40 joined sentences) | 18.1 % | **6.6 %** |
| Portuguese → English translation, chrF++ (13 parliament speeches, full pipeline) | 57.4 | **62.3** |
| Subtitle appears vs. first word heard (median, pipeline clock) | block-dependent | **15 ms** |
| Picture vs. sound (QuickTime, Chrome, Safari) | ±40 ms | **±10 ms** |

Hardware: MacBook Pro, M3 Pro (18 GB), macOS 26. Recognition takes ~75 ms per 15 s window on the Neural Engine. Translation takes ~140 ms per line with MiLMMT-1B on the GPU.

Reproduce one row (after [setup](#build-from-source)), on any 16 kHz WAV:

```sh
cd Packages/LSSKit
swift run -c release lss-diagnose asr --lang pt-PT --file speech.wav --realtime --out report.json   # words, times, commit lag
swift run -c release lss-diagnose pipeline --src pt-PT --tgt en --file speech.wav --out events.json # every subtitle with its on/off time
```

Full numbers, rejected engines and test sets: [`BENCHMARKS.md`](BENCHMARKS.md).

## Privacy

- **Audio and text never leave your Mac.** Speech recognition and translation run on-device. The app is sandboxed with no network entitlement: it *cannot* connect to the internet.
- **Nothing is stored.** No transcripts, translations or audio go to disk; logs never contain what was said.
- **Honest caveats:**
  - Models download once, during setup, from their official publishers (Hugging Face, pinned commits). The sandboxed app checks every file's hash on each launch.
  - Some language pairs use Apple Translation. Its language packs come from Apple the first time you use them. After that, Apple's on-device modes translate locally; I measured zero network traffic.

Security rules and their tests: [`docs/SECURITY.md`](docs/SECURITY.md).

## How it compares

All three are good open-source apps, and worth a look if you need a microphone, meetings or many languages.

| | **Captionist** | [v2s](https://github.com/franklioxygen/v2s) | [Mimi](https://github.com/yuxino/Mimi) | [AirTranslate](https://github.com/himomohi/AirTranslate) |
|---|---|---|---|---|
| Subtitles in sync with the speech | **Yes: sound and picture wait 5 s** | No, after the audio | No, after the audio | No, after the audio |
| Platforms | macOS (Apple silicon) | macOS (Apple silicon and Intel) | macOS, Windows, Linux, Android | macOS |
| Speech recognition | Own Core ML Nemotron / Whisper, windowed | Apple Speech (server fallback for some languages) | Cloud APIs (own key); Apple local services on macOS 26 | Apple Speech; optional cloud engines |
| Translation | MiLMMT-1B (MLX) + Apple, per pair | Apple Translation | Cloud APIs (own key) | Apple; optional local Hy-MT2 or cloud |
| Fully on-device | Yes, always | Mostly | Optional | Optional (Apple mode) |
| Microphone / meetings | No (films and series) | Yes | Yes | Yes |
| Download | Not yet (WIP) | Notarized, Homebrew | DMG / EXE / AppImage / DEB | DMG (not notarized) |
| Licence | GPL-3.0 | MIT | MIT | Apache-2.0 |

Features are taken from each project's README (December 2026). The shared gap: they caption what you have *already heard*, so every subtitle runs late. Captionist delays the sound instead, which also gives the models time to listen to whole phrases.

## Roadmap

- [x] Live capture of all Mac sound, overlay above fullscreen video (v0.1)
- [x] Final-only subtitle blocks, no flickering drafts (v0.3)
- [x] 5 s head start with the virtual audio device (v0.4)
- [x] Quality mode: windowed recognition, strict sync rule, professional timing (v0.5)
- [ ] Guided driver install from the app
- [ ] In-app model download and updates (separate network-only helper)
- [ ] More source languages
- [ ] Signed, notarized DMG + Homebrew tap

The Mac App Store isn't an option: its rules (guideline 2.4.5) don't allow the audio driver that makes the head start possible.

## Build from source

Requirements:
- Mac with Apple silicon, macOS 26.4 or newer
- Xcode 27.2 and the tools in `Brewfile`
- Docker, for model conversion
- An Apple Development signing identity (a free Apple ID works)
- ~15 GB free disk during setup (~4 GB afterwards)

```sh
git clone --recursive https://github.com/Leandr0Duar7e/Captionist.git && cd Captionist
cp App/Local.xcconfig.example App/Local.xcconfig       # set your Team ID and bundle prefix
scripts/build-whisper.sh                               # whisper.cpp → Packages/LSSKit/Frameworks
scripts/setup-models.sh                                # download + convert models (30–60 min)
scripts/build-driver.sh                                # the 5 s delay device; read scripts/install-driver.sh, then:
sudo scripts/install-driver.sh <sha256 printed by the build>
scripts/build-app.sh && scripts/run-app.sh
```

On first start macOS asks for **System Audio Recording** permission; allow it. Captions need the driver. Remove the driver with `sudo scripts/uninstall-driver.sh`. If sound ever stops after a crash, pick your speakers in Control Center › Sound, or relaunch the app.

Tests:

```sh
scripts/test-unit.sh && scripts/check-security.sh build/Captionist.app
```

## Models and licences

| Use | Model | Licence |
|---|---|---|
| English / Portuguese speech | Nemotron Unified 0.6B (NVIDIA), converted to Core ML here | OpenMDW 1.1 |
| Swedish speech | KB-Whisper medium (KBLab), whisper.cpp | Apache 2.0 |
| Voice activity | Silero VAD v6.2.3, converted to Core ML here | MIT |
| Translation | MiLMMT-46-1B (Xiaomi), 8-bit MLX | Gemma Terms of Use |
| Translation | Apple Translation (on-device) | macOS |

This repo contains none of the weights. Notices, licences and the app's terms, including the Gemma use restrictions, are in `App/Legal` and in the app's About panel. Bundled code: whisper.cpp (MIT), Apple's NullAudio driver sample (MIT), one file from FluidAudio (Apache 2.0), and Swift packages under MIT/Apache 2.0 (`App/Legal/THIRD_PARTY_CODE.txt`).

Copyright (C) 2026 Leandro Duarte. Captionist's code is licensed under the [GNU GPL v3](LICENSE).

## How I built it

I wanted subtitles, translated or not, for anything playing on my Mac: Swedish series, Portuguese debates, YouTube. Fully local, at no cost. Every live-caption tool I found shows a line after it has been spoken, so I started from that latency problem rather than from a model.

- **Research first.** I read what other developers hit (silent capture, hallucinated "Thank you." on silence, App Store limits) and turned each failure into a test in [`docs/TEST-PLAN.md`](docs/TEST-PLAN.md).
- **Benchmark before building.** Nine speech and six translation setups ran on real test sets on this Mac before any app code existed. Only official checkpoints were used, converted to Core ML myself where needed.
- **Then the trick.** At ~1 s latency the subtitles were still late and the accuracy capped. Delaying the sound by 5 s, the way players already sync Bluetooth audio, solved both: it buys time for windowed recognition and whole-phrase translation.
- **Security as a feature.** The app is sandboxed, pickled checkpoints open only in a network-less container, and every model is hash-pinned.

I built it with Claude Code as a pair programmer. The decisions, measurements and trade-offs are logged in [`docs/DECISIONS.md`](docs/DECISIONS.md).
