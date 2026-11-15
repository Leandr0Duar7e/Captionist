# LocalSoundSubtitles

A macOS menu-bar app that listens to the sound your Mac plays (videos, music, calls in the browser) and shows live subtitles, translated or not, in an overlay above every window, including fullscreen video. Everything runs on your Mac: no cloud, no accounts.

Sources: English, Portuguese, Swedish. Targets: English, European Portuguese, Swedish, or transcribe-only.

## Results so far (v0.4)

Measured on an M3 Pro (18 GB), on public test sets (FLEURS) and real broadcast clips (TED, RTP, SVT).

| | English → pt-PT | Portuguese → English | Swedish → pt-PT | Portuguese captions |
|---|---|---|---|---|
| Spoken word → its caption on screen, median | 1.9 s | 1.8 s | 2.1 s | 1.8 s |

| | English | Portuguese | Swedish |
|---|---|---|---|
| Word error rate (FLEURS) | 10.3 % | 5.2 % (pt-BR) | 13.8 % (streaming) |

- Captions are shown as whole, finished blocks. Most of the time above is each word waiting for the rest of its block to be spoken; speech recognition alone takes ~0.5 s.
- With **Sync Captions to Video** on, picture and sound are held back 1.5 s, so captions land about when the words are heard. Lip sync stays as without it (measured in Chrome, Safari and QuickTime), with no drift over 30 minutes.
- Speech recognition runs about 25× faster than real time on the Neural Engine (13 ms per 320 ms chunk).

## What's interesting inside

- **Our own streaming speech model.** We convert NVIDIA's Nemotron 3.5 streaming ASR to Core ML ourselves, at a 320 ms chunk size, so it runs on the Neural Engine. It emits words as they are spoken, never rewrites them, and matches the PyTorch original token for token.
- **Swedish streaming with Whisper.** Whisper isn't a streaming model. A 4 s window slides every 0.2 s, and words are shown only once two passes agree. A voice-activity gate and a text sanitizer suppress Whisper's hallucinations in silence ("Textning…").
- **Final-only caption blocks.** Speech is cut into blocks at sentence ends, short pauses, commas and clause words. Each block is translated once and shown whole; a new block replaces the old one. Nothing provisional is shown and nothing is corrected. A block still being spoken is translated in the background during pauses, so it is ready when the block closes.
- **Real European Portuguese.** Every small local LLM writes Brazilian Portuguese, even when told not to. Apple's on-device high-fidelity mode produces genuine pt-PT, so it translates every block into pt-PT, with MiLMMT as the fallback.
- **Engine scheduling around Apple's limits.** Apple Translation serves one request at a time system-wide, so a pair never uses two Apple modes at once.
- **Capture that keeps up.** Audio comes from a Core Audio process tap. The real-time callback only copies samples into a lock-free ring buffer, and a watchdog rebuilds the tap if it stalls or goes silent.
- **Readable captions.** Two balanced lines of up to 42 characters, shown for at least 1 s and faded after reading time.
- **Sync Captions to Video (optional).** For films and series: a small virtual audio device (Apple's sample driver, adapted) tells video players that sound comes out 1.5 s late, so they hold the picture back. The app hears the sound at once, plays it to your speakers 1.5 s later, and captions land when the words are spoken. All Mac sound is delayed while it is on, so it is off at every launch.
- **Supply-chain care.** Models come from their official publishers at pinned commits. The sandboxed app hash-checks every model against hashes sealed into its own signature before loading it, on every launch. Conversions run in a macOS sandbox with no access to credentials or `.git`. Python dependencies are hash-locked.

## Requirements

- Mac with Apple silicon, macOS 26.4 or newer
- Xcode 27.2 (`.xcode-version`) and the tools in `Brewfile` (`brew bundle`)
- An Apple Development signing identity (a free Apple ID works)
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

The app no longer uses **TranslateGemma** (Apple's high-fidelity mode replaced it in v0.3), so `scripts/setup-models.sh --skip-gemma` is enough. It is a gated model: to keep it for comparisons, accept its terms at <https://huggingface.co/google/translategemma-4b-it> and run `HF_TOKEN=hf_… scripts/setup-models.sh`.

Already cloned without `--recursive`? Run `git submodule update --init`.

Optional, for **Sync Captions to Video**: `scripts/build-driver.sh`, read `scripts/install-driver.sh`, then `sudo scripts/install-driver.sh <sha256 printed by the build>`. Remove it with `sudo scripts/uninstall-driver.sh`. If sound ever stops after the app crashed while synced, pick your speakers in Control Center › Sound, or relaunch the app.

## Models

All models run locally and come from their official publishers, pinned to exact commits and checked against SHA-256 hashes at setup (`bench/models/MANIFEST.json`).

| Use | Model | Source |
|---|---|---|
| English / Portuguese speech | Nemotron 3.5 streaming 0.6B, converted to Core ML here | nvidia |
| Swedish speech | KB-Whisper small (whisper.cpp) | KBLab |
| Voice activity | Silero VAD v6.2.3, converted to Core ML here | snakers4 |
| Translation | MiLMMT-46-1B (MLX 8-bit); TranslateGemma-4B (MLX 4-bit, optional, not used by the app) | xiaomi-research, google |
| Translation | Apple Translation (on-device) | macOS |

Model licences are their publishers' (NVIDIA Open Model License, Gemma Terms of Use, etc.); this repo contains none of the weights.

## Tests

```sh
scripts/test-unit.sh
```
