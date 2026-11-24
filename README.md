# LocalSoundSubtitles

A macOS menu-bar app that shows subtitles, translated or not, for the films and series playing on your Mac, in an overlay above every window, including fullscreen video. Everything runs on your Mac: no cloud, no accounts.

Sources: English, Portuguese, Swedish. Targets: English, European Portuguese, Brazilian Portuguese, Swedish, or transcribe-only.

## Results (v0.5, quality mode)

While captions are on, all Mac sound plays 5 s later and video players hold their picture back to match. The app uses that head start for quality: it hears whole phrases before their subtitle is due.

Measured on an M3 Pro (18 GB):

| | v0.4 | v0.5 |
|---|---|---|
| European Portuguese speech, word error rate (Europarl-ST) | 12.1 % | **7.1 %** |
| Swedish speech, word error rate (FLEURS) | 18.1 % | **6.6 %** |
| Portuguese → English translation, chrF++ (13 parliament speeches, full pipeline) | 57.4 | **62.3** |
| Subtitle appears vs. first word heard (median) | block-dependent | **15 ms** |
| Picture vs. sound (QuickTime, Chrome, Safari) | ±40 ms | **±10 ms** |

## What's interesting inside

- **A head start for subtitles.** A small virtual audio device (Apple's sample driver, adapted) tells players that sound comes out 5 s late, so they hold the picture back. The app hears the sound at once, plays it to your speakers 5 s later, and has 5 s to recognise, translate and time each subtitle.
- **Strict sync rule.** Speech is cut into translation units so each one is translated before its first word is heard. Whole sentences go out when they fit; otherwise the cut is at a clause boundary.
- **Professional subtitle timing.**
  - A subtitle appears when its first word is heard and stays a short time after the last word, longer if needed for reading.
  - At most 2 lines of 42 characters. Close subtitles run on; pauses clear the screen.
- **Windowed speech recognition on the Neural Engine.** NVIDIA's Nemotron Unified, converted to Core ML here, decodes the last 15 s of audio every second with full context. A word is kept once it has 1 s of audio after it.
- **Swedish with Whisper, same loop.** KB-Whisper-medium runs through the same windowed loop as Nemotron (10 s windows every second), with its encoder converted here to Core ML half precision: 0.7 s per decode.
- **The right translator per pair.**
  - MiLMMT-1B for Portuguese → English and anything → Swedish.
  - Apple's on-device high-fidelity mode for genuine European Portuguese, which every small local LLM gets wrong.
- **Polite automation.** When a video starts in a browser or player, a pop-up offers captions. It never takes focus and never starts anything without a click.
  - A 5-4-3-2-1 countdown covers the 5 s head start.
  - When you pause, the delayed sound is cut at once, so nothing past the pause is heard.
  - Plugging in or connecting headphones mid-film moves the sound to them.
  - Sleep turns captions off.
- **Supply-chain care.**
  - Models come from their official publishers at pinned commits and are hash-checked by the sandboxed app on every launch.
  - Pickled checkpoints are opened only inside a network-less Docker container; only plain weights come out.
  - Licences and notices ship with the app.

## Requirements

- Mac with Apple silicon, macOS 26.4 or newer; Xcode 27.2 and the tools in `Brewfile`; Docker (model conversion)
- An Apple Development signing identity (a free Apple ID works)
- ~15 GB free disk during setup (~4 GB afterwards)

## Setup

```sh
git clone --recursive <repo-url> LocalSoundSubtitles && cd LocalSoundSubtitles
cp App/Local.xcconfig.example App/Local.xcconfig       # set your Team ID and bundle prefix
scripts/build-whisper.sh                               # whisper.cpp → Packages/LSSKit/Frameworks
scripts/setup-models.sh                                # download + convert models (30–60 min)
scripts/build-driver.sh                                # the 5 s delay device; read scripts/install-driver.sh, then:
sudo scripts/install-driver.sh <sha256 printed by the build>
scripts/build-app.sh && scripts/run-app.sh
```

On first start macOS asks for **System Audio Recording** permission; allow it. Captions need the driver. Remove the driver with `sudo scripts/uninstall-driver.sh`. If sound ever stops after a crash, pick your speakers in Control Center › Sound, or relaunch the app.

## Models

| Use | Model | Licence |
|---|---|---|
| English / Portuguese speech | Nemotron Unified 0.6B (NVIDIA), converted to Core ML here | OpenMDW 1.1 |
| Swedish speech | KB-Whisper medium (KBLab), whisper.cpp | Apache 2.0 |
| Voice activity | Silero VAD v6.2.3, converted to Core ML here | MIT |
| Translation | MiLMMT-46-1B (Xiaomi), 8-bit MLX | Gemma Terms of Use |
| Translation | Apple Translation (on-device) | macOS |

This repo contains none of the weights. Notices, licences and the app's terms (including the Gemma use restrictions) are in `App/Legal` and in the app's About panel.

## Tests

```sh
scripts/test-unit.sh && scripts/check-security.sh build/LocalSoundSubtitles.app
```
