# LocalSoundSubtitles

A macOS menu-bar app that listens to the sound your Mac plays (videos, music, calls in the browser) and shows live subtitles, translated or not, in an overlay above every window, including fullscreen video. Everything runs on your Mac: no cloud, no accounts.

Sources: English, Portuguese, Swedish. Targets: English, European Portuguese, Swedish, or transcribe-only.

## Requirements

- Mac with Apple silicon, macOS 26.4 or newer
- Xcode 26+ (with the Metal toolchain), [XcodeGen](https://github.com/yonaskolb/XcodeGen), [uv](https://github.com/astral-sh/uv), CMake: `brew install xcodegen uv cmake`
- An Apple Development signing identity (a free Apple ID works): the system-audio permission is tied to a stable signature
- ~15 GB free disk during setup (~5 GB afterwards)

## Setup

```sh
git clone --recursive <repo-url> LocalSoundSubtitles   # --recursive fetches vendor/whisper.cpp (v1.9.5)
cd LocalSoundSubtitles

cp App/Local.xcconfig.example App/Local.xcconfig       # set your Team ID and bundle prefix
scripts/build-whisper.sh                               # whisper.cpp → Packages/LSSKit/Frameworks
scripts/setup-models.sh                                # download + convert models (30–60 min)
scripts/build-app.sh                                   # → build/LocalSoundSubtitles.app
scripts/run-app.sh
```

On first start macOS asks for **System Audio Recording** permission; allow it. Play any video and pick the source and target languages from the menu-bar icon.

**TranslateGemma** (used for European-Portuguese output) is a gated model: accept its terms at <https://huggingface.co/google/translategemma-4b-it>, create a read-only token, and run `HF_TOKEN=hf_… scripts/setup-models.sh`. Without it, use `scripts/setup-models.sh --skip-gemma`.

Already cloned without `--recursive`? Run `git submodule update --init`.

## Models

All models run locally and come from their official publishers, pinned to exact commits; the app checks their SHA-256 before loading (`bench/models/MANIFEST.json`).

| Use | Model | Source |
|---|---|---|
| English / Portuguese speech | Nemotron 3.5 streaming 0.6B, converted to Core ML here | nvidia |
| Swedish speech | KB-Whisper small (whisper.cpp) | KBLab |
| Voice activity | Silero VAD v6.2.3, converted to Core ML here | snakers4 |
| Translation | MiLMMT-46-1B (MLX 8-bit), TranslateGemma-4B (MLX 4-bit) | xiaomi-research, google |
| Translation | Apple Translation (on-device) | macOS |

Model licences are their publishers' (NVIDIA Open Model License, Gemma Terms of Use, etc.); this repo contains none of the weights.

## Tests

```sh
scripts/test-unit.sh
```
