# Captionist: security rules

> Captionist was called LocalSoundSubtitles until v0.5; folders, modules (`LSS*`) and the bundle ID keep that name. `research/` and most of `bench/` (all but the model manifest, `model_manifest.py` and `sandboxed.sh`) are local lab material, not in this repository. Each rule has an ID (S1…) so code comments and tests can cite it.

**Version:** v0.5.0 (quality mode). Rules S1–S10 adopted for v0.1 (D-28), from `research/17-security-review.md` and experiments E1–E4; S11 added for the delay driver.
**Related:** [`DECISIONS.md`](DECISIONS.md) · [`ARCHITECTURE.md`](ARCHITECTURE.md) · [`TEST-PLAN.md`](TEST-PLAN.md) (SEC-xx) · [`ENGINES.md`](ENGINES.md)

**Threat summary.** No model file we use can run code when loaded (Core ML, GGML `.bin`, safetensors only). The real risks are: Python tooling running with your user rights (it can read SSH keys and any cloud or developer credentials in the home folder), model provenance, memory-unsafe parsers in-process, privacy of what the app hears, and misleading text on screen. The "backward-pass malware" article does not apply: it needs training code, and we only run inference.

## Rules

| ID | Rule | Where | Check |
|---|---|---|---|
| **S1** | **Every model file is pinned.** `bench/models/MANIFEST.json` holds source repo, HF commit, provenance and SHA-256 per file for every kept model (built by `bench/scripts/model_manifest.py build`; official files were matched against Hugging Face's own LFS hashes). The app refuses to load a model whose files don't match. Hashing is cheap: ~7 GB verified in 3.2 s warm (E4), so hash the active models **at every launch**, in the background during warm-up, and block captions (not the UI) until done. | `LSSModels/ModelRegistry.swift`, `LSSModels/ModelIntegrity.swift`, `scripts/gen-models-json.py` | `python3 -I bench/scripts/model_manifest.py verify`; SEC-01 |
| **S2** | **Format allowlist.** Load only `.mlmodelc`, whisper.cpp GGML `.bin`, `.safetensors`, `tokenizer.json`, `vocab.json`, SentencePiece `.model`, `*.json` config and `chat_template.jinja`. Never pickle (`.pt`, `.pth`, `.pkl`, `.nemo`, `pytorch_model.bin`), `.py`, `.gguf`, or anything with `auto_map` / `trust_remote_code`. | `LSSModels/ModelIntegrity.swift` | SEC-02 (= TEST-PLAN MODEL-02) |
| **S3** | **Bench Python runs sandboxed.** Run bench and conversion commands through `bench/scripts/sandboxed.sh` (no network unless `NET=1`, no reads of `~/.ssh`, cloud credentials, keychains, mail, browsers; writes only to the project, temp and HF cache; verified). Install packages only from `bench/locks/*.lock` (`uv pip sync --require-hashes bench/locks/bench.lock`). NeMo and other Linux tools run in Docker with `--network none` after the download step. No HF token on disk except while downloading a gated model (`hf auth login` → download → `hf auth logout`). | `bench/` | manual |
| **S4** | **Third-party conversions are dev-only and get diffed.** *(Done 2026-11-01: our conversion passed ASR-13, so aufklarer was removed from the app; the text below is history.)* `nemotron320-aufklarer` loads only in DEBUG builds after `shasum -a 256 -c` against its manifest (D-23). When our own conversion exists, run `python3 -I bench/scripts/mil_diff.py <ours> <aufklarer>` (op histogram; flags control flow or op families present in only one) plus the ASR-13 transcript comparison. Read `vocab.json`, never `tokenizer.model`, for that model. | `LSSSpeech/Engines/Nemotron` | SEC-03, ASR-13 |
| **S5** | **Sandbox + Hardened Runtime from the first build.** Entitlements for v0.1: `com.apple.security.app-sandbox` and `com.apple.security.temporary-exception.files.absolute-path.read-only` = the absolute path of `bench/models/` (with trailing slash; dev-only, goes away when models move into the container). **Nothing else:** no `device.audio-input` (E1: the system-audio tap works without it), no `network.client` (v0.1 has no downloader), no `cs.allow-jit` / `allow-unsigned-executable-memory` (E1: Metal runtime shader compile, whisper.cpp Metal, Core ML and MLX-style kernels work without), never `cs.disable-library-validation` or `cs.allow-dyld-environment-variables`. Keep `NSAudioCaptureUsageDescription`. Link whisper.cpp statically (already `libwhisper-all.a`). Never load code (dylibs, bundles, plugins) from Application Support or the models folder. | `App/LocalSoundSubtitles.entitlements`, `project.yml` | SEC-04 |
| **S6** | **Overlay shows plain text only.** Render with `Text(verbatim:)` or `NSTextField.stringValue`; never `AttributedString(markdown:)`, `Text("…")` with a literal containing user text, `NSDataDetector`, HTML or link attributes. The overlay stays click-through and non-activating. Before display: strip C0/C1 controls, bidi overrides (U+202A–202E, U+2066–2069), zero-width characters; NFC-normalize; cap a caption at 240 characters; if a translation is over 3× its input length, drop it and let the fallback engine translate (nothing shows if that fails too). Remove URLs, e-mail addresses and phone numbers that are not present in the source transcript. Model output never goes to a shell, `NSWorkspace.open`, AppleScript, the pasteboard or any tool. | `LSSCore/Text` (TextSanitizer), `LSSUI/Overlay` | SEC-05 |
| **S7** | **Privacy: nothing the app hears is stored or logged.** No transcript, translation or audio on disk (debug WAV dumps only behind a DEBUG flag and to the sandbox container's tmp). Log only timings, counts and lengths; any content-derived interpolation uses `privacy: .private`. No third-party crash reporters; no content in `fatalError`/`assert` messages. Caption history is a bounded in-memory buffer, cleared on pause, sleep and screen lock. Exclude our own process from the tap. | all targets, `LSSAudio/Tap`, `LSSUI` | SEC-06 |
| **S8** | **Pause on lock / sleep; visible capture state.** Stop capture on screen lock (`com.apple.screenIsLocked`) and fast user switch; resume when all clear. Sleep turns captions off (v0.5). The menu-bar icon shows when capture is on. | `LSSCore/Pipeline`, `LSSUI/MenuBar` | SEC-07 |
| **S9** | **Apple engines are used only in on-device modes.** The app's only Apple engine is Translation (`.lowLatency` / `.highFidelity`, installed languages); it uses no Apple speech recognition. E3 measured zero network traffic from `translationd`, `localspeechrecognition`, `corespeechd`, `modelmanagerd` and no Private Cloud Compute log entries over 42 translations (5 pairs, both modes) and EN/PT/SV recognition. Never use `SFSpeechRecognizer` without `requiresOnDeviceRecognition = true`; never call Apple Intelligence / Foundation Models server features. **Foundation Models (on-device `SystemLanguageModel`) approved by the owner 2026-11-17** as a translation engine, **not built**: SEC-08 currently fails on `FoundationModels`/`LanguageModelSession` anywhere in app code; if built, one engine file only with a SEC-08 exception for that path, after: offline functional test, network watch of the inference daemon(s), Apple Intelligence Report showing zero Private Cloud Compute requests, and a prompt canary absent from system logs; re-run after every macOS update. Re-run `bench/scripts/e3_nocloud.sh` after macOS updates. | `LSSTranslation/Engines/Apple` | SEC-08 |
| **S10** | **Dependencies are pinned.** SwiftPM: `exact:` or `revision:` for every package, commit `Package.resolved`, build with `-onlyUsePackageVersionsFromResolvedFile`. The app does not depend on FluidAudio (its mel code is vendored, pinned in MANIFEST); if FluidAudio is ever added, set `ModelRegistry.revisionOverrides` to the commits in MANIFEST (Parakeet v3 `7dd20fe6…`, Ultra `95eaa59a…`) instead of HF `main`. Before bumping any dependency, read its changelog/diff; prefer releases older than 7 days. | `Packages/LSSKit/Package.swift` | SEC-09 |
| **S11** | **Head-start driver (D-34) is built from pinned source and installed only by you.** `Driver/LSSDelay/LSSDelay.c` is Apple's NullAudio sample (MIT; zip and file hashes in its README) with `LSS:`-marked changes; its hash is pinned. The device is **output-only** (no input stream, so nothing can record system sound through it), reports a fixed latency and discards the sound. Built by one `clang` call (no fetches), signed with our team, hardened runtime, no entitlements; no network/file/exec imports. `install-driver.sh` (read it first, run with sudo) accepts only the hash you pass (printed by `build-driver.sh`) and our team's signature, rejects links, re-checks a root-only copy, then moves it into place. The app never installs, removes or escalates; capture keeps using the process tap (S5 unchanged). The delayed sound lives only in a fixed in-memory buffer (`DelayLine`: delay + 2 s = 7 s), freed and zeroed on stop and pause. The previous output is restored on every exit path. Re-review against Apple's file with `scripts/verify-driver-source.sh`. The realtime IOProc must never trap (check host-time validity, finite read position): a crash leaves the Mac silent until the next launch restores the output. Device UIDs (Bluetooth UIDs hold the MAC address) are logged `.private`. Residual, accepted: while captions are on (the 5 s delay is always on, D-37), **all** default-output sound is delayed, calls included; the saved previous-output UID sits in UserDefaults, writable by any process running as you, so it is validated (an output device, not the delay device) before use. | `Driver/`, `scripts/*driver*`, `LSSAudio/Output`, `LSSAudio/Playthrough` | SEC-10, SEC-11 |

## Implemented (2026-11-01, D-28 / D-30)

All of S1–S10 are in the app; tests and checks are SEC-01..09 in `docs/TEST-PLAN.md` (`scripts/test-unit.sh`, `scripts/check-security.sh`, run by `build-app.sh`).

- **S1/S2:** the expected hashes ship inside the signed app as `models.json`, generated from MANIFEST by `scripts/gen-models-json.py` (tracked copy: `App/LocalSoundSubtitles/models.json`). `LSSModels/ModelIntegrity` checks size + SHA-256 of every file **before** any engine opens it, at every launch (in memory, once per process), off the main actor; unlisted files, folders and symlinks fail; `coremldata.bin` (stamped per compile) must exist and be ≤ 64 KB. 
- **Local pins:** our own Core ML conversions differ byte-wise across Xcode / coremltools builds, so `setup-models.sh` pins this machine's **validated** builds in the untracked `bench/models/local-pins.json` (`model_manifest.py pin`), and `build-app.sh` bundles them over the tracked hashes. The app stays strict. `local-pins.json` is writable by any process running as you, so it is trusted only at build time (like the source tree); after the build, the code signature seals `models.json`.
- **KB-Whisper Core ML encoder:** required and hash-pinned since D-50 (see below); an unlisted encoder folder fails.
- **S4:** the aufklarer fallback and `LSS_DEV_NEMOTRON_REFERENCE` are removed; its files stay in `bench/` for benchmarks only.
- **S5:** entitlements are exactly `app-sandbox` + `temporary-exception.files.absolute-path.read-only` = `$(LSS_MODELS_DIR)` (set in the untracked `App/Local.xcconfig`; also Info.plist `LSSModelsDir`, the models root). `LSS_MODELS_ROOT` works in DEBUG only; the `modelsRoot` user default is gone. Release builds refuse to capture if not sandboxed. The tap fails closed if our own process can't be excluded. After enabling the sandbox, macOS needed the old "System Audio Recording" entry removed and permission granted again.
- **S6:** `DisplaySanitizer` on every translation and ASR word; ratio guard in `TranslationScheduler`.
- **S8:** `CaptureGate` + `SystemEventsMonitor` (sleep, session, `com.apple.screenIsLocked` with `.deliverImmediately`); pausing stops the pipeline, which drops caption history; the menu-bar icon shows capturing / paused / preparing / off / error.
- **S10:** `build-app.sh` copies `Packages/LSSKit/Package.resolved` into the generated project and builds with `-disableAutomaticPackageResolution -onlyUsePackageVersionsFromResolvedFile`; an Xcode mismatch with `.xcode-version` is an error.
- **Residual risk (accepted):** time-of-check/time-of-use between hashing and loading. The models folder is read-only to the app but writable by any process running as you, and such a process has already won.

## Quality mode: new models and test data (2026-11-17)

Rules for the quality-mode phase (films/series, 5 s head start). Decided 2026-11-17: no fine-tuning (published weights only); non-commercial test data allowed for local testing; Foundation Models allowed per S9.

- **Provenance tiers.** A: official weights in an app format from the publisher's own org, pinned commit, LFS hash. B: official safetensors converted by us (tracked script, hash-locked env, reference-parity validation, MIL op review, local pins). C: third-party conversions: bench only, never shipped. Check the whole base-model chain (Qwen Research, Mistral MRL, Tower = NC; Llama licence = the owner's call; Gemma Terms flow down, including to models distilled from Gemma output).
- **Licences shippable:** Apache-2.0, MIT, CC-BY, NVIDIA OML, Gemma Terms, OpenMDW (after reading its text), Apple frameworks. Shipped models carry `license` and `chain` in MANIFEST; the app ships third-party notices.
- **Pickle only in Docker.** `sandboxed.sh` lets a process write the project (not `.git`), so a malicious pickle could edit tracked source. `.nemo`/`.ckpt`/`.pt`/`pytorch_model.bin` load only in Docker `--network none` with read-only inputs and one output dir; safetensors-only Python may use `sandboxed.sh`. After every conversion `git status --porcelain` must show no tracked change.
  - **Everything a container writes is untrusted, except `.safetensors`** (WP3 review, 11-18).
    - Configs (hydra `_target_` gets instantiated) and tokenizer files come from the hash-pinned archive on the host, read with `tarfile` `filter="data"` for named members only. Never from container output.
    - Configs are also checked against an allowlist of the classes they may build. That covers `_target_` and NeMo's older `cls` / `target` + `params` form.
    - Also rejected: `_args_`, `_partial_`, `_call_` and `${…}` interpolation.
    - WP3 Nemotron Unified was re-reviewed and approved on 11-18.
- **Download only what is used** (`--include` patterns): no `pytorch_model*.bin`, ONNX, GGUF, CTranslate2 `model.bin`, msgpack/h5 when safetensors exist. Never run Hugging Face dataset/model loading scripts (`*.py`); parquet or raw files only.
- **Runtime unchanged:** Core ML (compiled at build time), MLX Swift (architecture already in pinned mlx-swift-lm), whisper.cpp GGML. No `MLModelCollection`, no hub downloads. LLM output goes only through DisplaySanitizer to the screen: no tools, `max_tokens` = min(400, 3 × words + 24), first line only, plus the 3× ratio.
- **Shipping:** models inside the signed bundle (or container via the downloader XPC), then drop the `temporary-exception` entitlement. The HAL driver cannot ship through the Mac App Store (admin `.pkg`), so head start means a Developer ID notarized download.
- **Memory only (S7):** the delay buffer is bounded and in memory; translation uses no context (D-40) and there is no translation cache.
- **Test data:** `bench/eval-data/<name>/` with `DATA.json` (URL, revision, sha256, licence, date); never committed, bundled, trained on or used as shipped prompt examples; non-commercial sets for local testing only; untrusted archives listed before extraction (no absolute paths, `..`, symlinks); deleted after the phase.
  - The v0.5 NC sets and the transcript text made from them were deleted on 11-24, including in `bench/results`. Only DATA.json records and numbers remain.
  - Other local test audio is not in the repo. Each file has a DATA.json record, is never committed or shipped, and is deleted at a cleanup once no test uses it.
- **Driver:** a fixed delay constant (new pin + diff review). No per-client custom properties: the app uses Core Audio's process objects instead (a driver property would tell every process which apps play audio).
  - E5 test builds 3/5/8 s, reviewed 2026-11-17 (test only, never shipped):
    - Source diff: only `kDevice_DelaySeconds` changes.
    - Machine code: same as the 1.5 s build shipped then, except the one latency multiply (diff with addresses masked).
    - Identity: same Info.plist and identity, so `install-driver.sh` requires the same team signature.
    - v0.5 ships the 5 s constant; `HeadStart.delaySeconds` = 5.0 and SEC-11 checks they match. A new constant means changing both in one diff and pinning the new hash.
- **v0.5 plan (research/20), reviewed 2026-11-18.**
  - **Nemotron Unified 0.6B:** licence text read independently.
    - Source: `nvidia/nemotron-labs-unified-asr-0.6b` at revision `023ce907…`; LICENSE.md sha256 `222d7f77…`.
    - OpenMDW-1.1 is permissive, with no limits on use or revenue.
    - We must ship a copy of the licence and NVIDIA's copyright notice. Our rights end if we sue claiming the model infringes a patent or copyright.
    - The repo has only the `.nemo` file, so every conversion runs in Docker `--network none`.
    - The output is our own conversion (tier B, MANIFEST `self-converted`) with a local pin.
  - **KB-Whisper-large:** `KBLab/kb-whisper-large` revision `d5d5984b…`, Apache-2.0, tier A; bench only after WP4.
  - **KB-Whisper-medium (shipped for Swedish, user 11-18):** `KBLab/kb-whisper-medium` revision `0abe10b9…`, Apache-2.0, tier A; `ggml-model-q5_0.bin` LFS sha256 `7f8762e0…` checked independently.
  - **MiLMMT-46-1B is under the Gemma Terms.** Its card says `license: gemma`, base `MiLMMT-46-1B-v0.1`. Before we distribute it:
    - users get the Gemma use restrictions in the app's terms;
    - a copy of the Terms ships with the app;
    - our 8-bit conversion is marked as modified;
    - a NOTICE file says "Gemma is provided under and subject to the Gemma Terms of Use found at ai.google.dev/gemma/terms".
  - **NOTICE** lists only the models we ship. Bench-only models (Gemma 4, AMALIA, MiLMMT-4B) are not included.
  - **5 s delay:** the driver constant and `HeadStart.delaySeconds` change in one diff with a new pin; DelayLine sizes itself (delay + 2 s: 7 s × 48 kHz × 2 ch × 4 B ≈ 2.7 MB).
  - **WP1 reviewed 2026-11-18:**
    - `LSSDelay.c` sha256 `bf76087f…` (pinned by SEC-10).
    - The built binary had the same team requirement and Info.plist; its code matched the E5 5 s build, and against the 1.5 s build only `fmov #5.0` differed. (Binary hashes change with every signing, so the source hash is the pin.)
    - The 3 s backlog cap is on the capture-to-recognition ring only. Playback goes through DelayLine inside the audio callback, so the cap never drops sound you hear.
    - 11-24 fixes reviewed. The playback check (`PlaybackHealth`) rebuilds at most once per 10 s and logs numbers only. A change of default output in head-start mode re-routes once, after 1 s, and goes through the lock gate (S8).
    - D-50 (11-23): KB-Whisper-medium's Core ML encoder (`ggml-model-encoder.mlmodelc`) is converted by us from the official safetensors at rev `0abe10b9…` (sha256 `f5d9eaec…`), without pickle, offline in the sandbox. whisper.cpp loads it automatically when it sits next to the GGML, so all its files are required, hash-pinned members of the kb-whisper-medium entry. An unlisted encoder folder fails verification (test: `unlistedWhisperEncoder`).
    - D-49 (11-22): the pipeline's own block queue is capped too (`maxBacklog`, 3 s). The oldest blocks are dropped, `.backlogDropped` is sent (no content), and the engine is restarted at the newest audio. Every queue of captured audio must have a cap (test: BacklogTests). Only lss-diagnose `--fast` lifts the cap, never the app.
  - **No instant mode:** the driver is in the audio path whenever captions are on.
    - The output-restore paths (S11) and the rule that the audio callback never traps are now the main fail-safe.
    - The install guide never runs `sudo` itself or downloads a driver. A future `.pkg` gets its own review.
  - **Auto pop-up:**
    - Reads only process objects (`IsRunningOutput`, PID, bundle ID), polled once a second. No new permission.
    - Which apps play sound stays in memory: never written to disk, and logged only as `.private`.
    - The pop-up only offers. Starting captions (tap + output switch) needs a click every time, because a browser tab can be a web call, not a video. The panel is non-activating, and Return/Space don't start captions, so typing can't trigger it.
    - Only an allow-list of browsers and video players triggers a pop-up (so never call or music apps), and nothing pops up while the screen is locked (S8).
    - One pop-up per playing process; a dismissed one stays dismissed until that process stops playing.
    - Decided 11-18: one click starts captions; there is no auto-start setting.
    - "Never for app" persists only the bundle IDs chosen.
    - Not built yet (design: research/21): a full-screen HUD toast (must be non-activating), a full-screen check (`CGWindowListCopyWindowInfo`: bounds and owner PID only, never window titles, memory only) and per-app positions (bundle IDs only).
  - **WP6–9/11 reviewed 11-18 and approved.**
    - The offer panel ignores clicks for about 0.6 s after it appears, so a click already in flight can't start captions.
    - Any app can claim a browser's bundle ID. That only produces an offer, which still needs a click: accepted.
    - `DelayLine.cut()` is lock-free (atomics only on the audio thread).
    - D-48 (decided 2026-11-22): 0.4 s of exact digital silence after sound triggers `cut()`. This is a product trade-off, not a security rule. The cut only discards audio held in memory (S7), and the event carries no text or levels.
    - MiLMMT-1B now translates PT→EN and any→SV, so the Gemma Terms items block the release.
  - **Settings → Driver Reinstall/Remove** (planned, not built) may only open the signed `.pkg` or an uninstall step that macOS Installer runs. The app never contains a privileged helper (SMAppService daemon or AuthorizationExecute); one would need its own review.

## Implemented for v0.5 (2026-11-18)

- **Gemma Terms items (a)–(d):** `App/Legal` ships in the bundle as `Contents/Resources/Legal`.
  - `TERMS.txt` passes on the use restrictions of Gemma Terms section 3.2 and the Prohibited Use Policy.
  - Copies of both documents are included, from ai.google.dev, retrieved 11-18.
  - `NOTICE.txt` marks our 8-bit conversion as modified and carries the required notice sentence.
  - `Credits.html` shows all this in the About panel.
  - `NOTICE.txt` also lists only the shipped models (Nemotron Unified with NVIDIA's copyright line and OpenMDW text, KB-Whisper-medium, MiLMMT, Silero) and points to `THIRD_PARTY_CODE.txt`, generated from `Package.resolved`.
- **MANIFEST:** every shipped model has `license` and `chain` fields (`bench/scripts/model_manifest.py`).
- **check-security.sh additions:**
  - SEC-11: the driver delay = `HeadStart.delaySeconds`.
  - SEC-12: pickle loading only in `scripts/nemotron/docker`; Docker flags; config allowlist.
  - SEC-13: the offer panel is never key, has no shortcuts and has the click guard; no window titles are read.
  - SEC-14: notices, terms and licence/chain fields are present and bundled.
- **Retired:** `scripts/convert-nemotron.sh` and the 320 ms model, together with its converter, `common.py` (which loaded `.nemo` natively) and `validate.py`. The conversion venv is now built by `convert-nemotron-unified.sh` from `scripts/nemotron/requirements.lock`, inside the sandbox.

## Later (not built; when the app downloads models or ships to others)

- **Before anyone else gets the app (Gemma Terms §3.1(a)):** users must accept TERMS.txt: first-run Agree, a DMG licence, or a MAS custom EULA. Showing it only in About is not enough.

- **Downloader in its own XPC helper**, the only target with `network.client`: HTTPS to an allowlist of Hugging Face hosts, URLs pinned to commits (`/resolve/<sha>/…`), ephemeral session without cookies or tokens, SHA-256 verify before an atomic move into a read-only models folder inside the sandbox container (then drop the bench read exception).
- **Inference in a sandboxed XPC service** (no network, read-only models) to contain parser memory bugs in whisper.cpp / Core ML / SentencePiece. E2 measured it as free: 20 ms audio chunk round trip p50 0.03 ms / p99 0.04 ms, and the same Core ML placement and speed inside the service (Nemotron encoder 11 ms on the ANE in both).
- **Call-app exclusion for the tap** (FaceTime, Zoom, Teams, …) built from process objects, rebuilt when the process list changes. Today the tap excludes only our own process, so calls are captured and delayed while captions are on.
- Notarize if it is ever given to anyone else. Before that, move models into the container: today the absolute models path (with the user name) is in the built app's entitlements and Info.plist, which is fine only for local builds.

## If something turns out malicious

1. Stop using it; delete it from disk and the HF cache; remove it from MANIFEST.
2. If it was code (pickle, `.py`, a package): assume it ran with your rights. Rotate SSH keys, cloud and developer credentials and the HF token; check `~/Library/LaunchAgents`, login items and shell profiles.
3. Fall back along `docs/ENGINES.md`.
4. Add a test with its own ID.

## Measured on this Mac (2026-10-26)

| Experiment | Result |
|---|---|
| E1 sandbox (`bench/swift/SandboxProbe`) | Sandboxed + hardened app: system-audio tap ✓ (also **without** `device.audio-input`), Core ML ✓, whisper.cpp Metal + Core ML encoder ✓, runtime Metal shader compile ✓, Apple Translation both modes ✓, outbound network blocked ✓ (DNS fails), models outside the container need the read-only exception |
| E1 side findings (not security) | The tap delivered **zero callbacks for 3 s in ~3 of 7 runs** right after start, independent of entitlements: the CAP-03 watchdog must handle a tap that never starts. The KB-Whisper-small Core ML encoder (fp32) does **not** run on the ANE: CPU-only 376 ms, CPU+ANE 373 ms, CPU+GPU / all 111 ms per 30 s window, so Swedish ASR shares the GPU with MLX |
| E2 XPC | See "Later" above |
| E3 no cloud | See S9 |
| S4 diff, our Nemotron 320 vs aufklarer | Encoder and joint: same op families, no control flow. Decoder: ours adds `token >= 0 ? token : token + 13088` before the embedding gather (coremltools' negative-index wrap): benign. The `.nemo` source matched NVIDIA's published hash at `ea30d66d`. Silero conversion: standard ops only |
| E4 hashing | ~7 GB of models verified in 3.2 s (warm), 5 s including HF lookups |

## Hygiene done on 2026-10-26

- `bench/locks/{bench,coreml}.lock` (local): hash-pinned lockfiles identical to the installed venvs (`mlx-audio` pinned to commit f976eab8). The tracked conversion locks are `scripts/**/*.lock`.
- HF cache: 16 GB of this project's leftovers removed (Hy-MT2 with its `.py` files, MiLMMT-4B, MiLMMT-1B source, mlx-community Nemotron, KB-Whisper source, empty aufklarer/mickekringai/translategemma entries). Other projects' entries untouched.
- HF OAuth token removed from disk (`hf auth logout`); it can also be revoked at huggingface.co → Settings.
