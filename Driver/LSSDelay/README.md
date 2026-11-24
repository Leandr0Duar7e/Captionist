# LocalSoundSubtitles Delay driver (head-start mode, D-34)

An output-only virtual audio device. It reports a 5 s presentation latency so video players hold
their picture back, and it discards the sound. The app captures the sound immediately with a process
tap and plays it to the real speakers 5 s later. See research/18, 19, 20.

- `LSSDelay.c` is Apple's NullAudio sample with the changes marked `LSS:`.
- Source: "Creating an Audio Server Driver Plug-in", Apple developer documentation, downloaded
  2026-11-09 from
  https://docs-assets.developer.apple.com/published/430ad6501f6f/CreatingAnAudioServerDriverPlugIn.zip
  (sha256 860334dfa9e83f2afb749a890ca5a79fc7d3d572d4e116ff9242bec458be4cb0; pristine NullAudio.c
  sha256 8b61fb9f96c12356c7da6696a6c1bee5da73222dfb4e831aa9487244e7bf5dfc). Licence: MIT,
  `LICENSE-Apple.txt`.
- `LSSDelay.c` sha256 `f8580a729f1b96b5426f083aa114fd4b26555288b6eb8f07cb391c91122d3853` (pinned by `scripts/check-security.sh` SEC-10; update it here
  only for an intentional, reviewed change, and re-diff against Apple's file:
  `scripts/verify-driver-source.sh`).
- Build: `scripts/build-driver.sh`. Install: read `scripts/install-driver.sh`, then run it with sudo.
  Remove: `sudo scripts/uninstall-driver.sh`. The app never installs or removes it.
