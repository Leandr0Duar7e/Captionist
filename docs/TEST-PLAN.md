# Captionist: test plan

> Every test below exists because another project hit the failure, or because our own measurements on this Mac showed it; the column **Origin** says which. Captionist was called LocalSoundSubtitles until v0.5; modules (`LSS*`) keep that name. Test audio, most of `bench/` and `research/` are local and not in this repository.

**Version:** v0.5.0 (quality mode), 2026-11-18. Rows marked *retired* describe removed features; they stay because code or other docs cite their IDs.
**Related:** [`SECURITY.md`](SECURITY.md) · [`DECISIONS.md`](DECISIONS.md) · [`ENGINES.md`](ENGINES.md) · [`ARCHITECTURE.md`](ARCHITECTURE.md) · [`BENCHMARKS.md`](../BENCHMARKS.md) (current numbers)

## How to run

```sh
scripts/test-unit.sh                             # L1 unit tests (swift test, no models)
scripts/check-security.sh build/Captionist.app   # SEC checks; build-app.sh runs this on every build
scripts/lint.sh                                  # swift-format, ruff, shellcheck (pre-commit hook: git config core.hooksPath .githooks)
cd Packages/LSSKit
swift run -c release lss-diagnose asr --lang pt-PT --file X.wav [--realtime] --out report.json   # words, times, commit lag
swift run -c release lss-diagnose mt --src pt-PT --tgt en --engine miLMMT --text "Bom dia."
swift run -c release lss-diagnose units --lang pt-PT --words X.words.json                       # unit cutter stats
swift run -c release lss-diagnose pipeline --src pt-PT --tgt en --file X.wav [--fast] --out events.json
swift run -c release lss-diagnose vad --file X.wav
swift run -c release lss-diagnose playing                                                      # apps playing sound, video offer
```

There is no CI. `LSSTranslationTests` is an empty placeholder (MLX needs `xcodebuild`), so `test-unit.sh` skips it. WER and chrF++ are scored by local scripts (jiwer, sacrebleu).

## 1. How the tests are organized

| Level | What | Where | Runs | Speed |
|---|---|---|---|---|
| **L1 unit** | pure logic with recorded inputs and a fake clock | `Packages/LSSKit/Tests` (`scripts/test-unit.sh`) | every change | seconds |
| **Static** | security rules, pins, licences; lint | `scripts/check-security.sh`, `scripts/lint.sh` | every app build; every commit | seconds |
| **L2 engine** | real models on recorded audio: WER, chrF++, commit lag, speed | `lss-diagnose asr`, `mt`, `units`, `vad` (manual runs, no assertions) | after any model/library bump | minutes |
| **L3 pipeline** | capture → ASR → unit cutter → MT → subtitle timer on a WAV, real time or `--fast` | `lss-diagnose pipeline` | before a release | minutes |
| **L4 system** | the real app on this Mac: permissions, devices, overlay, menu bar | manual checklists below | before a release; after a macOS update | ~30 min |
| **L5 soak / perf** | 2-hour sessions, load (4K video + call), battery | manual: Activity Monitor, `powermetrics` | before a release | hours |

Conventions:
- Only L1 tests and the static checks pass or fail by themselves. L2–L5 produce a report compared with the previous one.
- **Automated today:** test IDs named in `Packages/LSSKit/Tests` suite titles and in `scripts/check-security.sh` output. Everything else is manual.
- Thresholds are set **10–20% looser than the measured baseline**, so they catch regressions without flaking.
- Every bug found in the field becomes a test here, with its own ID.
- Tests marked **(goal)** are accuracy goals the latency-first engines don't meet yet. They are tracked but don't block a release (`DECISIONS.md`, D-11).

## 2. Fixtures

All fixtures are local test audio, not in the repo. Licensing: FLEURS is CC-BY-4.0; TED transcripts are CC BY-NC-ND (local testing only); other clips are kept locally for testing only.

| Fixture | Content | Used by |
|---|---|---|
| `fleurs-{en,ptbr,sv}-10` | 10 read sentences per language (~100 s) + references; same sentences across languages | ASR WER, MT quality, latency |
| `ted-en-60s` | 60 s of a TED talk (applause, laughter) + EN reference + human pt-PT / sv / pt-BR translations | ASR on spontaneous speech, subtitle-style MT |
| `ptpt-*-60s` | European Portuguese speech (local test audio) | PT-PT accent check (Nemotron weakness) |
| `sv-*-60s` | Swedish speech with names (local test audio) | Swedish path |
| `song-{sv,ptpt,ptbr,en}-30s` | sung lyrics with music (local test audio) | lyrics behavior (lyrics are translated, D-09) |
| `mixed-sv-en` | speech mixing English and Swedish (local test audio) | KB-Whisper "translates English into Swedish" behavior |
| `nonspeech-{silence,pinknoise,piano}` | no speech | hallucination guard |
| `interjections` | "Yes." / "Nej." / "Sim." separated by pauses | short-word loss (FluidAudio #838) |
| `tone-1k-48k`, `chirp-speech-48k` | known test signals | capture level and latency probes |

## 3. Test catalog

### CAP: audio capture

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| CAP-01 | Captured level matches what was played | bench TapProbe: level matched at −0.4 dB, captured before the volume slider | L4 (no probe script yet): afplay a −20 dBFS tone at system volume 10% | peak within ±3 dB of source, regardless of volume | < −40 dBFS or zeros |
| CAP-02 | Capture survives an output **sample-rate change** (48 → 44.1 kHz) | **bench TapProbe: callbacks stopped completely after the speakers switched to 44.1 kHz**; GitHub pain #2 (7 repos) | L4: start capture, play a 44.1 kHz file (Music), then a 48 kHz video | audio keeps flowing, or the watchdog rebuilds within 3 s | no callbacks or zeros > 3 s without a rebuild |
| CAP-03 | Stall watchdog: no IOProc callbacks for 3 s → full rebuild (tap + aggregate + IOProc) | bench TapProbe (0 callbacks, no error); v2s #33/#34 | L1 watchdog state machine with fake clock; L4 by unplugging/switching outputs | rebuild fires once, then backs off 8 → 15 → 30 → 60 s, ≤ 8 rebuilds/min | rebuild loop, or no rebuild |
| CAP-04 | Digital-silence detection: all-zero buffers while some process is playing | top user complaint (12 sources); Apple forum 825780 (16-min gap) | L1 with recorded zero buffers + "process running output" flag; L4 by revoking permission | user sees "No sound captured yet… check System Settings" within 5 s; zeros after real sound (paused video) are never reported | silent failure; false warning on pause |
| CAP-05 | First-run permission prompt appears **in front** and capture never starts on the main thread | Qiita: `LSUIElement` apps can bury the prompt; start blocks while it shows (bench: 12 s block) | L4 fresh user account / `tccutil reset AudioCapture <bundle id>` | prompt visible; UI stays responsive; capture starts after Allow | app hangs or waits behind other windows |
| CAP-06 | Permission survives a rebuild | **bench: ad-hoc rebuilds lost the grant** (TN3127) | L4: build twice with the stable identity, run each | no new prompt on the 2nd build | prompt again / zeros |
| CAP-07 | AirPods connect/disconnect mid-video; a call app grabs the AirPods mic (HFP) | v2s #33 on macOS 26.6.2; GitHub pain #2 | L4 manual | captions resume within 3 s of each change | stop until restart |
| CAP-08 | Sleep/wake × 10 | VoiceInk #1018: coreaudiod wedged on an M3 Pro, 26.6.2 | L4 manual (`pmset sleepnow`) | captions resume after each wake; on `'stop'` the app shows "restart Core Audio" help | silent failure |
| CAP-09 | DRM video (Netflix in Safari/Chrome, Apple TV app): audio captured, video **not** blacked out | ScreenCaptureKit blacks out DRM video; taps unverified | L4 manual | captions appear; picture stays visible | black video or no audio |
| CAP-10 | Our own process is excluded from the tap | AudioCap pattern | L3: app plays its test tone while capturing | own tone absent from capture | present |
| CAP-11 | Browser helper processes are captured (global tap) | Chrome Helper / WebKit.GPU own the audio | L4: YouTube in Chrome and Safari | captions appear | silence |
| CAP-12 | Two capture tools at once (e.g. a meeting recorder also tapping) | report on macOS 27 of taps blocking each other | L4 with another tap-based app | both work, or we show a clear message | silent failure |
| CAP-13 | Bluetooth headphones connected while captions are on (11-24) | found in a user test on 2026-11-24: sound stayed silent until the app restarted | L1 `PlaybackHealth`, `DelayLine` missed frames; L4 manual connect/disconnect | sound moves to the headphones within ~6 s; broken playback rebuilds itself within ~1.5 s | silence |

### RT: real-time discipline

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| RT-01 | IOProc does no allocation/locking/logging | GitHub pain #6; Core Audio rule | L1 code review checklist + Instruments "System Trace" once | zero allocations in the IOProc | any |
| RT-02 | Backlog stays bounded: drop-oldest at 3 s, skip forward at 1.5 s, drops counted | Subtitles §15: one task per callback collapsed the pipeline | L1 with a slow fake engine | memory flat; drops counted; captions jump to newest | growing lag or memory |
| RT-03 | Resampler correctness (48 k and 44.1 k → 16 k) | Wakaru: naive resampling delayed the first caption by seconds | L1: sine sweep in, compare spectrum and timing | < 1 ms added delay; no aliasing above 8 kHz | otherwise |

### VAD and hallucinations

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| VAD-01 | No text on silence / pink noise / instrumental piano | **bench: Whisper-turbo invented "Thank you." and a Swedish subtitler credit ("Textning … www.btistudios.com"); KB-Whisper emitted `<\|nospeech\|>` tokens; transducers and Apple produced 0 words** | L2 every engine through the full sanitizer + VAD | 0 displayed words | any word |
| VAD-02 | Sanitizer removes special tokens, known credit/thank-you phrases, repetition loops (≥3 repeats) | bench (above); HN "like and subscribe"; Wakaru repetition guard | L1 with a corpus of real hallucination strings | all removed; normal speech untouched | otherwise |
| VAD-03 | Singing is **not** gated out (lyrics are translated, D-09) | product decision; Subtitles gates music | L2 `song-*` fixtures | lyrics reach the ASR; some words shown | nothing shown for a whole song |
| VAD-04 | Encoder context resets when text is idle 4 s while audio flows | daformat §15–17 (music poisons context) | L1 with recorded events | reset fires once | never / repeatedly |

### ASR: speech recognition (thresholds from `bench/results/asr_summary.md`)

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| ASR-01 **(goal)** | English WER on `fleurs-en-10` | bench: Parakeet 4.8%, Apple 7.0%, Nemotron 560 7.9% (40 sentences); **shipped Nemotron 320: 10.3% (10 sentences)** | L2 | ≤ 10% for the shipped EN engine | > 10% |
| ASR-02 | Brazilian Portuguese WER on `fleurs-ptbr-10` | bench: Parakeet 2.9%, Nemotron 560 3.3%, Apple 5.8%; **shipped Nemotron 320: 5.6%** | L2 | ≤ 7% | > 7% |
| ASR-03 **(goal)** | Swedish WER on `fleurs-sv-10` | bench: KB-Whisper-large 5.3%, medium 8.7%, turbo 9.0%, Parakeet-Ultra 14.7%, Nemotron 28%; **shipped KB-Whisper-small streaming: 13.3% (4 s window), 11.6% (8 s), 10.4% batch** | L2 | ≤ 10% for the Swedish engine | > 10% |
| ASR-04 | European Portuguese sanity on `ptpt-*-60s` | bench: Nemotron wrote "A engenhei fiscaliza" for "A GNR fiscaliza", "meio do mano" | L2: keyword list (GNR, RTP, estradas, cilindrada…) | ≥ 90% keywords | < 90% |
| ASR-05 | Swedish names on `sv-*-60s` | bench: only KB-Whisper got "Sorunda… Nynäshamns kommunparti" | L2 keyword list | ≥ 80% | < 80% |
| ASR-06 | No wrong script / wrong language with the language pinned | Parakeet v3 FR→EN 30%, ES→EN 98%, PL→Cyrillic (FluidAudio #842/#512) | L2: output script and stopword-language check on PT/SV fixtures | 0 non-Latin chars; ≥ 95% words in the pinned language | otherwise |
| ASR-07 | Short interjections between pauses are kept | FluidAudio #838 | L2 `interjections` | all 3 words appear | any lost |
| ASR-08 | *(retired v0.5: streaming partials removed; see ASR-17/20)* Partial revisions handled: consumer tolerates non-prefix rewrites | FluidAudio #995; SpeechAnalyzer re-finalization (v2s #38/#41) | L1 with recorded event streams | no duplicated or lost words in the committed text | otherwise |
| ASR-09 | *(retired v0.5: Apple's speech engine is not used, ENGINES.md; note: `WindowCommitterTests` is titled ASR-09 in code but implements ASR-17)* Apple path never falls back to Apple's servers | v2s: Russian silently went to the server | L2: `SpeechTranscriber.isAvailable` + `AssetInventory` status check; run with Wi-Fi off | works offline or refuses clearly | silent server use |
| ASR-10 | *(note: `NemotronUnifiedWordsTests` is titled ASR-10 in code but implements ASR-17)* KB-Whisper on mixed English/Swedish | **bench: KB-Whisper translated "A bridge between two worlds" into Swedish** | L2 `mixed-sv-en` | documented behavior; if the target is Swedish this is acceptable, otherwise the router uses Whisper-turbo for mixed content | unexpected output |
| ASR-11 | *(note: `WhisperWordsTests` is titled ASR-11 in code but implements ASR-17)* Lyrics produce some text | **bench: Nemotron returned 0 words on the Swedish song**; Whisper-turbo hallucinated credits | L2 `song-*` | ≥ 30% of lyric keywords for the shipped engine per language | 0 words |
| ASR-12 | *(retired 11-18: Nemotron 320 retired; see ASR-14/16)* Engines run on the intended hardware | FluidAudio: `.all` ~10× slower; research/16: Nemotron 320 12.3 ms encoder + 2.5 ms decode per 320 ms chunk; KB-Whisper-small ~180 ms per 4 s window (encoder on the ANE) | L2 assert compute units; time per step | Nemotron 320 ≤ 20 ms per chunk; Whisper ≤ 220 ms per 4 s window; Parakeet (fallback) RTF ≥ 200× batch | slower |
| ASR-13 | *(retired 11-18: Nemotron 320 retired; see ASR-14/16)* Our Nemotron 320 Core ML conversion matches the bench reference (aufklarer) | provenance rule (`DECISIONS.md`, D-03) | L2 on `fleurs-{en,ptbr}-10` | WER within 0.5 pt and time per chunk within 10% of the reference | worse |

### SEG / DISP: segmentation and what the viewer sees

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| SEG-01 | *(retired 11-18: block rule replaced by the unit cutter, SEG-10)* Block closes per D-32 (sentence end, 0.3 s pause, soft cut from 5 words, 15 words / time cap) | research/16 clause policy (`e2e_sim.py --policy clause --max-words 8`); Qiita: silence-only commits never fired for fast talkers; Meta: endpointing ≥ 50% of perceived latency | L1 recorded event streams (fast talker, slow talker, no punctuation) | every clause committed ≤ 2.0 s after its last word | > 2.5 s |
| SEG-02 | *(retired 11-18: block rule replaced by the unit cutter, SEG-10)* Merge-back: a pause-cut clause without punctuation is merged once if speech resumes within 1.5 s | report 02 | L1 | merged once | split mid-sentence / merged repeatedly |
| DISP-01 | Only finished blocks are shown; a block never changes; a new block replaces the previous one (D-31) | Wakaru 1.1 froze translations; users hated rewrites | L1: feed revisions after commit | committed text identical | any change |
| DISP-02 | *(retired 11-01, D-31: nothing provisional is shown)* Provisional tail dimmed | invented endings measured on this Mac (Apple Translation: "…before it's too late") | L1 | masked as specified | invented ending shown as solid text |
| DISP-03 | *(retired 11-18: replaced by professional timing, DISP-10)* Never hide on short pauses; a block stays ≥ 1 s and fades after reading time + 1.5 s (2–6 s); hold the old block until the new one is ready | AirTranslate #13; LiveCaptions-Translator #278 | L1 timing with fake clock | as specified | flash/blank between lines |
| DISP-04 | Line breaking: ≤ 2 lines × ~42 chars; reading time ≥ length/20 s | Netflix style; PLOS ONE 2018 (20 cps fine) | L1 | as specified | overflow / lines vanish too fast |
| DISP-05 | *(retired 11-18: replaced by professional timing, DISP-10)* Falling behind → jump to the newest sentence (no speed-up) | Ofcom | L1 with a slow fake translator | jumps; counts a "skip" metric | queue grows |

### MT: translation (thresholds from `bench/results/mt_summary.md`)

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| MT-01 | Quality per direction (EN↔PT-PT, EN↔SV, SV↔PT-PT) on fixture sentences | bench chrF++ baseline: Apple en→pt-PT 67.5, en→sv 69.7, sv→en 71.6, sv→pt-PT 56.7, pt→en 69.5, pt→sv 60.4, TED→pt-PT 67.7; MiLMMT-1B-8bit within 1–5 | L2 | ≥ baseline − 3 chrF for the shipped engine | lower |
| MT-02 | Output is only the translation: no commentary, no source echo, not empty | HN; LiveCaptions-Translator; Wakaru (echo at sentence 27) | L2: 100 cues; checks for source-language stopwords, "Translation:", quotes, empty | 0 violations | any |
| MT-03 | *(retired 11-18: no partial input is translated; units only)* Invented endings on partial input | bench: Apple 7%, MiLMMT-1B-8bit 9%, TranslateGemma 15%, MiLMMT-1B-4bit 28% | L2 `partial` set | ≤ 10% for the shipped engine; always dimmed by DISP-02 | above |
| MT-04 | European Portuguese, not Brazilian | **bench: every local LLM wrote Brazilian (21–24 markers/1k words) even when asked for European; Apple 4.9, TranslateGemma 7.4, human pt-PT reference 3.8** | L2: Brazilian markers per 1,000 words on TED → pt-PT | ≤ 6 per 1,000 for the pt-PT engine | higher (engine not allowed as pt-PT target) |
| MT-05 | Latency per subtitle line (warm) on this Mac | bench: Apple `.highFidelity` 359/514 ms (median/p90), MiLMMT-1B-8bit 136/212, TranslateGemma-4B 435/573; research/16: Apple `.lowLatency` 17–65 ms | L2 | p90 ≤ baseline × 1.2 (`.highFidelity` ≤ 620 ms, MiLMMT ≤ 255 ms, TranslateGemma ≤ 690 ms, `.lowLatency` ≤ 80 ms) | higher |
| MT-06 | Deadline + fallback: a stalled engine never blocks captions | Wakaru 2.5 s deadline; Apple session hangs (daformat) | L1 with a fake engine that hangs | fallback within the 1.5 s deadline (D-40); auto: `SchedulerTests` | captions stop |
| MT-07 | Never translate empty / punctuation-only text; same-language pairs pass through | LocalVocal #82 (invented word from empty input) | L1 | no engine call | engine called |
| MT-08 | Apple Translation availability: pair installed, download approval shown in a visible titled window | daformat: hidden host blocked forever | L4 first-run with a pair not installed | sheet appears; first translation succeeds | hang |
| MT-09 | *(retired v0.5, D-40: each unit is a fresh prompt, no session to rebuild)* Session rebuild every N sentences for LLM engines | Wakaru: echo started ~27 sentences in | L2: 200 consecutive cues | no echo after rebuild | echo |

### OVL / MENU: overlay and menu bar

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| OVL-01 | Overlay visible above native fullscreen in Safari, Chrome, QuickTime, IINA, VLC, a media player app | DTS May 2026 recipe; hobby apps hidden behind fullscreen (v2s #18) | L4 matrix (one row per player × windowed/fullscreen/Space switch) | visible in every cell | any hidden |
| OVL-02 | Click-through when locked; draggable in edit mode | Wakaru, users | L4 | clicks reach the video | blocked |
| OVL-03 | Never steals focus or keyboard (video hotkeys keep working) | NSPanel non-activating | L4: press space/F in the player | player responds | overlay takes focus |
| OVL-04 | External display + Space switching: overlay follows the chosen screen | GitHub pain #14 | L4 | correct screen | wrong / lost |
| OVL-05 | CPU while showing captions | AirTranslate: animating text cost ~90% CPU | L5 Activity Monitor | < 5% CPU for the UI | higher |
| MENU-01 | *(retired v0.3, D-30: global hotkey dropped)* Menu-bar item visible; global hotkey works even if the notch hides the icon | HN: ~3 icons fit on a 14″ MacBook; FB21015611 | L4 with many menu-bar items | hotkey toggles captions | no control |
| MENU-02 | Target language switch prepares the pair before switching | warm-up plan | L4 | no blank gap > 1 s | gap |

### MODE: transcribe-only vs translate

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| MODE-01 | Transcribe-only bypasses segmenter wait and translator entirely | user requirement (lower latency without translation) | L1: pipeline graph with a fake MT that fails if called | MT never called; words shown as ASR emits | MT called / clause wait applied |
| MODE-02 | *(retired v0.5, D-35: latency target replaced by subtitle timing, DISP-10)* Transcribe-only latency | research/16 (Nemotron 320 ms; in-process KB-small 4 s window) | L3 real-time fixture | EN/PT/SV < 0.5 s median | higher |
| MODE-03 | Switching modes live keeps captions flowing | warm-up plan | L4: toggle via menu/hotkey during speech | gap ≤ 1 s | longer gap / crash |
| MODE-04 | Source = target language → automatic transcribe-only | MT-07 | L1 | no MT call | MT called |

### LAT: latency-specific regressions (from research/16)

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| LAT-01 | Translator never falls behind: clause policy keeps the queue short | research/16: sentence-level re-translation reached 0.9–4.8 s | L1 with a fake 300 ms engine + recorded ASR timeline | pending queue ≤ 1 clause + 1 tail | growing queue |
| LAT-02 | Never two Apple translation modes in flight at once | research/16: Apple serializes across processes (0.87 s vs 0.58 s) | L1 scheduler config check | tail and committed engines differ in hardware when split | two Apple modes |
| LAT-03 | *(retired v0.5, D-40: no shipped pair runs whisper.cpp and MLX together)* Swedish ASR under GPU contention (whisper.cpp + MLX MT) | research/16: 0.28 → 0.42 s | L5 live run with continuous MT | ≤ 0.5 s median | higher |
| LAT-04 | Speech engine runs in-process (no HTTP/IPC hop per window) | research/16: whisper-server added ~140 ms | code review | in-process | IPC per window |
| LAT-05 | *(retired 11-01, D-31)* The draft engine covers all uncommitted text (closed clauses still waiting for the commit engine + the open tail, capped at 16 words), not just the open tail | research/16 addendum: EN→pt-PT p90 1.06 → 0.97 s, SV→pt-PT 1.23 → 1.11 s | L1 with a slow fake commit engine | a clause's last words appear as a draft before its committed translation | words wait for the commit engine |
| LAT-06 | One MLX process only | research/16 B5: a 2nd MLX process made calls 110 → 143–198 ms | code review + L3 | one process | two |

### PERM / MODEL / WARM / OS

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| PERM-01 | `NSAudioCaptureUsageDescription` present in the built bundle | Xcode silently drops `INFOPLIST_KEY_…` | L1 build-script check: `plutil -p` | key present | missing → build fails |
| PERM-02 | Single installed copy of the bundle id | TCC confusion with multiple copies (GitHub pain #3) | `run-app.sh` refuses if another copy is registered | one copy | many |
| MODEL-01 | Download resume, SHA-256 verify, atomic move, stall watchdog, truncated `.mlmodelc` refetch | FluidAudio #810/#819/#826; AirTranslate #1/#14 | L2 against a local file server that drops connections | resumes and verifies | corrupt model loaded |
| MODEL-02 | Every `models.json` entry comes from an official org or is our own conversion of an official checkpoint | user rule; research/03 §6 (community conversions are low-trust) | L1 registry check | all entries pass | any individual's upload |
| WARM-01 | Cold start hidden from the viewer: after launch + warm-up, first caption latency equals warm latency | user note; bench cold costs | L3: launch, play fixture immediately after "ready" | first-caption lag ≤ warm p90 | cold spike |
| WARM-02 | *(planned: keep-alive not built yet, D-19)* Idle ANE eviction: after 10 min of silence, the next caption is not delayed 45–55 s | VoiceInk #1003 | L5: idle 10 min with keep-alive on | ≤ warm p90 + 0.5 s | stall |
| OS-01 | `lss-diagnose` passes before and after a macOS update | macOS 27: ANE blank words (Subtitles #2, VoiceInk #987), fullscreen-Space changes | L3 | all engines produce expected fixture text | blank / errors |

### SEC: security rules (`docs/SECURITY.md`, D-28)

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| SEC-01 | Every model file matches the hash bundled in the signed app (`models.json`); unlisted files, folders and symlinks are refused; `coremldata.bin` ≤ 64 KB | S1 | L1 `LSSModelsTests` (fixture folders) + `check-security.sh` (models.json in sync, bundled) | changed byte / size / extra file → refused | a changed model loads |
| SEC-02 | Format allowlist: no pickle, `.py`, GGUF, native code; no `auto_map` / `trust_remote_code` (= MODEL-02) | S2 | L1 `LSSModelsTests`; `gen-models-json.py` self-test rejects dev-only entries | all refused | any loads |
| SEC-03 | No third-party conversion in the app (aufklarer removed) | S4 | L1: catalog has no dev-only / aufklarer entry | none | present |
| SEC-04 | Signed app has exactly `app-sandbox` + one read-only folder exception, hardened runtime, usage string; Release refuses to capture unsandboxed | S5 | `check-security.sh <app>` (run by `build-app.sh`) | exact key set | any extra entitlement |
| SEC-05 | Captions: no bidi / zero-width / control characters, NFC, length cap, no unsourced URL / e-mail / phone; output > 3× input (or a timeout/error) → the fallback engine translates; if that also fails, nothing is shown | S6 | L1 `SecurityTests` | stripped / fallback | hidden or runaway text shown |
| SEC-06 | No content in logs or on disk: every Logger interpolation has an explicit privacy level; no file writes, `print`, `NSLog` in app code | S7 | `check-security.sh` (grep) + `log stream` during a run | clean | content logged |
| SEC-07 | Capture pauses on lock, sleep, user switch, and resumes only when all clear and the user has it on | S8 | L1 `SecurityTests` + L4 lock/unlock | pauses / resumes | captures while locked |
| SEC-08 | No server speech/LLM or networking APIs; no `network.client` | S9 | `check-security.sh` (grep + entitlements) | none | found |
| SEC-09 | Packages `exact:`, `Package.resolved` tracked and the only source for builds, whisper.cpp at the pinned commit | S10 | `check-security.sh` | pinned | floating |
| SEC-10 | Head-start driver: `LSSDelay.c` at its pinned hash; build fetches nothing; Info.plist has no mach services/network; built and installed bundle: hardened runtime, no entitlements, our team's signature, no network/file/exec imports, no links; installed = built, root:wheel, not writable; installed device has no input; app code never installs or escalates; no `.driver` in the app | S11 | `check-security.sh` | all ok | any fail |

### HS: "Sync Captions to Video" (v0.4 head-start mode, D-34; since v0.5 always on at 5 s, D-37)

Measured with `bench/headstart` (SyncProbe: screen flash, captured sound and built-in mic on one clock; clicker; test video with a flash + beep every 3 s, played from /tmp because Chrome cannot read `file://` under ~/Documents).

| ID | What | How | Pass | Result 11-09 |
|---|---|---|---|---|
| HS-01 | *(retired v0.5, D-37: 1.5 s mode; see HS-10)* Players hold the picture back by the reported 1.5 s | SyncProbe, Chrome/Safari/QuickTime | +1.4…1.6 s | 1455–1477 ms |
| HS-02 | *(retired v0.5, D-37: 1.5 s mode; see HS-10)* Lip sync with the mode on matches the mode off | SyncProbe heard − picture | within ±40 ms of the baseline (+66 ms speakers) | 47–75 ms |
| HS-03 | *(retired v0.5, D-37: 1.5 s mode; see HS-10)* Delayed playback lands at render + 1.5 s | clicker + mic (speakers) | 1.48–1.54 s | 1505–1506 ms |
| HS-04 | No drift | 30 min run, clicks at start and end | change < 10 ms, 0 resyncs | 1522→1523 ms, 0 resyncs |
| HS-05 | Volume keys control the real device once (no double attenuation) | change volume, read both devices | equal | user: level good |
| HS-06 | *(retired v0.5, D-37: see HS-11)* Output restored on quit, pause, mode off, captions off; crash → restored/working at next launch | quit, kill -9, relaunch | real device default; sound plays | ok |
| HS-07 | Real device disappears (headphones off) → playback moves to built-in speakers | switch headphones off with the mode on | sound continues | fixed 11-09; confirmed in a user test on 2026-11-15 |
| HS-08 | *(retired v0.5, D-42: see DISP-10)* A block is not shown before its first word is heard | L1 `SubtitleTimerTests` | held until notBefore | ok |

### v0.5: quality mode (research/20; D-35 to D-46)

| ID | What | How | Pass | Measured 11-18 |
|---|---|---|---|---|
| ASR-14 | Nemotron Unified conversion matches PyTorch, and the windowed engine matches NeMo's windowed decoding | `convert-nemotron-unified.sh` validation (token-identical, else exit 1); `lss-diagnose asr --lang pt-PT` on `bench/media/epst` + `ptpt/falar` | identical tokens; WER within 0.2 of NeMo windowed | 133/133 tokens; Europarl-ST 7.05 % (NeMo h1r1 7.39), falar 9.93 % (NeMo offline 9.68) |
| ASR-15 | Swedish windowed WER | `lss-diagnose asr --lang sv` on `bench/media/svfl` | ≤ ~7 % | 6.6 % with the shipped Core ML encoder, 10 s windows (5.7–6.0 % in the earlier 15 s-window build; v0.4: 18.1 %) |
| ASR-16 | Commit lag fits the budget | `lss-diagnose asr --realtime` (or fast estimate) prints `commit lag` | Nemotron max ≤ 2.1 s; Whisper p50 ≤ 3.5 s | Nemotron p50 1.5 / max 2.05 s; Whisper p50 2.2 / p90 2.6 s (shipped; 3.0–3.2 s in the earlier 15 s-window build) |
| ASR-17 | Window commit rules | unit tests `WindowCommitterTests`, `NemotronUnifiedWordsTests`, `WhisperWordsTests` | pass | pass |
| SEG-10 | Unit cutter: strict sync, whole sentences when they fit, clause/phrase-end prefixes, deadline cut | `UnitCutterTests`; `lss-diagnose units` vs `bench/scripts/qsim.py` | pass; unit count within ~3 % of qsim | 842 vs 826 units, 16 % whole in both |
| DISP-10 | Professional timing: on at first word heard, off at last + 0.5 s (reading time 17 cps, 0.83–7 s), chain < 0.5 s, blank in pauses, late units when ready, ≤ 2 × 42 split | `SubtitleTimerTests`; realtime `lss-diagnose pipeline` with `unit#` events | on-time error median ≤ 100 ms | 15 ms median, 26 ms p90 (pipeline clock); E6 on screen: user test |
| MT-10 | Translation quality in the real pipeline | `lss-diagnose pipeline --fast` + `bench/scripts/score_q19_doc.py` / `score_sv_pipe.py` | PT→EN doc chrF++ ≥ 61 | 62.3 (was 57.4); SV→EN 60.9 |
| HS-10 | 5 s delay: players hold the picture back; heard ≈ picture | SyncProbe (QuickTime, Chrome, Safari) | 4.9–5.1 s; ±40 ms | 4.96–4.98 s; ±10 ms |
| HS-11 | Fail-safes without instant mode | quit / launch with captions on or off / force-kill + relaunch | output always restored (force-kill: at relaunch) | pass |
| HS-12 | Pause (D-48, D-51): 0.4 s of digital silence after ≥ 2 s of sound cuts the delayed sound and its subtitles; countdown on start/resume | `PauseDetectionTests`, `DelayLineTests`; user test with QuickTime / Chrome / Safari | held sound silenced at once; a 1 s chime is not cut | unit test pass; QuickTime keeps output ≥ 4 s after pause (measured) |
| OFFER-01 | Video offer rules: allow-list, 3 s, once per PID, Never list, click guard 0.6 s | `PlaybackDetectorTests`; `lss-diagnose playing` | pass | pass |
| OFFER-02 | Offer never while locked or captions on; sleep turns captions off | user test | as specified | user test |
| ASR-18 | Shared window loop: schedule, window ≤ 15 s ending at now, slow-decode backoff, reset restarts the clock | `WindowedStreamTests` | pass | pass |
| ASR-19 | One engine shell for every language: same loop settings for all languages, not-loaded is an error, updates carry the engine clock | `WindowedSpeechEngineTests` | pass | pass |
| ASR-20 | Seam check: batch-start repeats of the committed tail (and variants) dropped; real repeats kept | `WindowCommitterTests`; WER on epst + svfl | PT WER not worse | PT 7.03 % (was 7.05), SV 7.1 % (8.8 % without) |
| ASR-21 | Swedish Core ML encoder: parity, speed, and that an unlisted encoder folder fails S1 | converter parity check (cosine ≥ 0.999); `lss-diagnose asr --lang sv`; `ModelIntegrityTests.unlistedWhisperEncoder` | decode ≤ ~0.75 s/window; WER ≤ 7 % | cosine 0.9998; 0.71 s; WER 6.6 % |
| SEC-11…14 | Driver delay = app delay; pickle only in Docker; offer only offers; notices/terms/licences bundled | `scripts/check-security.sh build/LocalSoundSubtitles.app` | all ok | all ok |

### PERF / SOAK

| ID | Checks | Origin | How | Pass | Fail |
|---|---|---|---|---|---|
| PERF-01 | *(retired v0.5, D-35: latency target replaced by subtitle timing, DISP-10)* First-appearance latency per language and mode (matched words) | research/16: transcribe EN 0.45/0.69, PT 0.37/0.61, SV 0.28/0.63 s; translate 0.40–0.59 s median, p90 ≤ 1.23 s | L3 `bench/scripts/latency.py --matched`, `e2e_sim.py --policy clause` + `rescore_e2e.py` | transcribe < 0.5 s median (p90 ≤ 0.9 s EN/PT, ≤ 1.0 s SV); translate < 0.7 s median, p90 ≤ 1.3 s | higher |
| PERF-02 | Under load: 4K YouTube in Safari + a video call + a download | daformat: p95 ~4× worse under load | L5 | p95 ≤ 2.5 s first appearance | higher |
| PERF-03 | ASR + LLM concurrency: no translation stalls | Glossa: 4/40 calls stalled 120 s on a shared GPU; **bench: no ANE ASR ↔ GPU MT contention (Nemotron 560: 0.59–0.62 s with/without MT)**; Swedish shares the GPU (see LAT-03) | L5: 30 min with the LLM engine | 0 stalls > 2.5 s; ASR median within +0.1 s of solo | any |
| SOAK-01 | 2-hour movie: no drift, no memory growth, no silent stops | users restart apps every 2–15 min | L5 | RSS flat ±10%; 0 unrecovered stops | otherwise |
| SOAK-02 | Battery: 1 hour of captions on battery | App Store: 50% lost in 2 h (another app) | L5 `powermetrics` | ≤ 12% battery/hour extra | higher |
