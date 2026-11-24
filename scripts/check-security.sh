#!/bin/bash
# Static security checks (docs/SECURITY.md). Usage: scripts/check-security.sh [path/to/LocalSoundSubtitles.app]
# Without an app path, the built-app checks (SEC-04) are skipped. Exits 1 on any failure.
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
APP="${1:-}"
fail=0
ok() { echo "ok    $1"; }
bad() { echo "FAIL  $1"; fail=1; }

APP_SOURCES=(Packages/LSSKit/Sources/LSSCore Packages/LSSKit/Sources/LSSAudio Packages/LSSKit/Sources/LSSSpeech
  Packages/LSSKit/Sources/LSSTranslation Packages/LSSKit/Sources/LSSModels Packages/LSSKit/Sources/LSSUI
  Packages/LSSKit/Sources/LSSRuntime App/LocalSoundSubtitles)

# SEC-04 (S5): exactly the allowed entitlements, hardened runtime, usage string, models dir expanded.
if [ -n "$APP" ]; then
  ent="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null | plutil -convert json -o - - 2>/dev/null)"
  keys="$(printf '%s' "$ent" | python3 -I -c 'import json,sys; print(" ".join(sorted(json.load(sys.stdin))))' 2>/dev/null)"
  allowed="com.apple.security.app-sandbox com.apple.security.temporary-exception.files.absolute-path.read-only"
  # Apple Development signing adds these identity keys; they grant nothing.
  keys="$(printf '%s' "$keys" | tr ' ' '\n' | grep -vE '^(com.apple.application-identifier|com.apple.developer.team-identifier|com.apple.security.get-task-allow)$' | tr '\n' ' ' | sed 's/ $//')"
  [ "$keys" = "$allowed" ] && ok "SEC-04 entitlements: $keys" || bad "SEC-04 entitlements are [$keys], want [$allowed]"
  sandbox="$(printf '%s' "$ent" | python3 -I -c 'import json,sys; print(json.load(sys.stdin).get("com.apple.security.app-sandbox"))')"
  [ "$sandbox" = "True" ] && ok "SEC-04 app-sandbox true" || bad "SEC-04 app-sandbox is $sandbox"
  path="$(printf '%s' "$ent" | python3 -I -c 'import json,sys; print(" ".join(json.load(sys.stdin).get("com.apple.security.temporary-exception.files.absolute-path.read-only", [])))')"
  case "$path" in /*/) ok "SEC-04 read-only exception: $path" ;; *) bad "SEC-04 read-only exception must be one absolute folder ending in /: [$path]" ;; esac
  sig="$(codesign -dv "$APP" 2>&1)"
  [[ "$sig" == *"flags="*"(runtime)"* ]] && ok "SEC-04 hardened runtime" || bad "SEC-04 hardened runtime off"
  plist="$APP/Contents/Info.plist"
  plutil -extract NSAudioCaptureUsageDescription raw "$plist" >/dev/null 2>&1 && ok "PERM-01 usage string" \
    || bad "PERM-01 NSAudioCaptureUsageDescription missing"
  dir="$(plutil -extract LSSModelsDir raw "$plist" 2>/dev/null)"
  [ "$dir" = "$path" ] && ok "SEC-04 LSSModelsDir matches the exception" || bad "SEC-04 LSSModelsDir [$dir] != exception [$path]"
  [ -f "$APP/Contents/Resources/models.json" ] && ok "SEC-01 models.json bundled" || bad "SEC-01 models.json not in bundle"
  # Never load code from outside the bundle: no extra dylibs or plugins shipped next to it.
  extra="$(find "$APP/Contents" \( -name '*.dylib' -o -name '*.so' -o -name '*.plugin' \) | head -3)"
  [ -z "$extra" ] && ok "SEC-04 no loose dylibs/plugins" || bad "SEC-04 unexpected code in bundle: $extra"
fi

# SEC-01/02: tracked models.json in sync with MANIFEST, generator rejects dev-only.
python3 -I scripts/gen-models-json.py --check >/dev/null && ok "SEC-01 models.json matches MANIFEST" \
  || bad "SEC-01 models.json stale (python3 -I scripts/gen-models-json.py)"

# SEC-06 (S7): every interpolation in a Logger call has an explicit privacy level; no file writes in app code.
leaks="$(grep -rnE '\b(log|logger|Self\.log)\.(debug|info|notice|error|fault|warning|trace|critical)\(' "${APP_SOURCES[@]}" \
  | perl -ne '($c=$_)=~s/^[^:]*:[^:]*://; $n=()=$c=~/\\\(/g; $p=()=$c=~/privacy:/g; print if $n>$p')"
[ -z "$leaks" ] && ok "SEC-06 Logger interpolations have privacy levels" || bad "SEC-06 Logger without privacy:
$leaks"
writes="$(grep -rnE 'write\(to:|createFile\(|FileManager\.default\.(createDirectory|copyItem|moveItem)|fopen\(' "${APP_SOURCES[@]}")"
[ -z "$writes" ] && ok "SEC-06 no file writes in app code" || bad "SEC-06 file writes:
$writes"
content="$(grep -rnE '(log|logger)\.[a-z]+\(.*(\.block|\.shown|\.words|\.translation)' "${APP_SOURCES[@]}")"
[ -z "$content" ] && ok "SEC-06 caption content events never logged" || bad "SEC-06 content event logged:
$content"
dumps="$(grep -rnE '\b(print|NSLog|os_log)\(' "${APP_SOURCES[@]}")"
[ -z "$dumps" ] && ok "SEC-06 no print/NSLog/os_log" || bad "SEC-06 print/NSLog:
$dumps"

# SEC-08 (S9): no server-capable speech/LLM APIs, no networking in app code.
net="$(grep -rnE 'SFSpeechRecognizer|FoundationModels|LanguageModelSession|URLSession|HubApi\(|NWConnection' "${APP_SOURCES[@]}")"
[ -z "$net" ] && ok "SEC-08 no network or cloud APIs" || bad "SEC-08 found:
$net"

# SEC-09 (S10): exact pins, tracked Package.resolved, pinned whisper.cpp, resolved-file-only builds.
grep -E '\.package\(url:' Packages/LSSKit/Package.swift | grep -vq 'exact:' && bad "SEC-09 a package is not pinned exact:" \
  || ok "SEC-09 packages pinned exact:"
git ls-files --error-unmatch Packages/LSSKit/Package.resolved >/dev/null 2>&1 && ok "SEC-09 Package.resolved tracked" \
  || bad "SEC-09 Package.resolved not tracked"
want="$(git ls-tree HEAD vendor/whisper.cpp | awk '{print $3}')"
have="$(git -C vendor/whisper.cpp rev-parse HEAD 2>/dev/null)"
[ -n "$want" ] && [ "$want" = "$have" ] && ok "SEC-09 whisper.cpp at ${want:0:8}" || bad "SEC-09 whisper.cpp at ${have:0:8}, pinned ${want:0:8}"
grep -q -- '-onlyUsePackageVersionsFromResolvedFile' scripts/build-app.sh && ok "SEC-09 build uses Package.resolved only" \
  || bad "SEC-09 build-app.sh may resolve packages"

# SEC-10 (S11): head-start driver (D-34). Pinned source, output only, no network/file/exec, built and
# installed only from that source, signed by our team; the app never installs it.
pin="$(sed -n 's/^- `LSSDelay.c` sha256 `\([0-9a-f]*\)`.*/\1/p' Driver/LSSDelay/README.md)"
have="$(shasum -a 256 Driver/LSSDelay/LSSDelay.c | cut -d' ' -f1)"
[ -n "$pin" ] && [ "$pin" = "$have" ] && ok "SEC-10 LSSDelay.c matches its pinned hash" \
  || bad "SEC-10 Driver/LSSDelay/LSSDelay.c changed (sha256 $have, pinned ${pin:-none}): review, then update the pin"
fetch="$(grep -rnE 'FetchContent|ExternalProject|GIT_REPOSITORY|curl |git clone' Driver scripts/build-driver.sh)"
[ -z "$fetch" ] && ok "SEC-10 driver build fetches nothing" || bad "SEC-10 driver build fetches:
$fetch"
plist="Driver/LSSDelay/Info.plist"
grep -qE 'AudioServerPlugIn_(MachServices|Network)' "$plist" && bad "SEC-10 Info.plist asks for mach services or network" \
  || ok "SEC-10 Info.plist: no mach services, no network"
team="$(sed -n 's/^DEVELOPMENT_TEAM *= *\([A-Z0-9]*\).*/\1/p' App/Local.xcconfig 2>/dev/null)"
req="anchor apple generic and certificate leaf[subject.OU] = \"$team\" and identifier \"local.lss.delay\""
drv_checks() {  # $1 = driver bundle, $2 = label
  local d="$1" l="$2" sig imports odd
  sig="$(codesign -dv "$d" 2>&1)"
  [[ "$sig" == *"flags="*"(runtime)"* ]] && ok "SEC-10 $l: hardened runtime" || bad "SEC-10 $l: hardened runtime off"
  [ -z "$(codesign -d --entitlements - --xml "$d" 2>/dev/null)" ] && ok "SEC-10 $l: no entitlements" \
    || bad "SEC-10 $l: has entitlements"
  [ -n "$team" ] && codesign --verify --strict -R="$req" "$d" 2>/dev/null && ok "SEC-10 $l: signed by our team" \
    || bad "SEC-10 $l: not signed by team ${team:-?} as local.lss.delay"
  imports="$(nm -u "$d/Contents/MacOS/LSSDelay" | grep -E 'socket|connect|_open|fopen|exec|posix_spawn|fork|dlopen|NSURL|CFURLCreate|CFReadStream|CFWriteStream')"
  [ -z "$imports" ] && ok "SEC-10 $l: no network/file/exec imports" || bad "SEC-10 $l: imports $imports"
  odd="$(find "$d" -type l -o ! -type f ! -type d)"
  [ -z "$odd" ] && ok "SEC-10 $l: no links or special files" || bad "SEC-10 $l: $odd"
}
[ -d build/LSSDelay.driver ] && drv_checks build/LSSDelay.driver "built driver"
inst="/Library/Audio/Plug-Ins/HAL/LSSDelay.driver"
if [ -d "$inst" ]; then
  drv_checks "$inst" "installed driver"
  [ -d build/LSSDelay.driver ] && { [ "$(shasum -a 256 "$inst/Contents/MacOS/LSSDelay" | cut -d' ' -f1)" = \
    "$(shasum -a 256 build/LSSDelay.driver/Contents/MacOS/LSSDelay | cut -d' ' -f1)" ] \
    && ok "SEC-10 installed driver = built driver" || bad "SEC-10 installed driver differs from build/ (reinstall)"; }
  perms="$(find "$inst" \( ! -user root -o ! -group wheel -o -perm -g+w -o -perm -o+w \) | head -3)"
  [ -z "$perms" ] && ok "SEC-10 installed driver root:wheel, not group/world-writable" || bad "SEC-10 installed driver perms: $perms"
  inputs="$(system_profiler SPAudioDataType 2>/dev/null | sed -n '/LocalSoundSubtitles Delay:/,/^$/p' | grep -c 'Input Channels')"
  [ "$inputs" = 0 ] && ok "SEC-10 installed device has no input (nothing can record through it)" \
    || bad "SEC-10 LocalSoundSubtitles Delay exposes an input"
fi
app_inst="$(grep -rnE 'Plug-Ins/HAL|AuthorizationExecuteWithPrivileges|SMJobBless|SMAppService|AuthorizationCreate' "${APP_SOURCES[@]}")"
[ -z "$app_inst" ] && ok "SEC-10 app code never installs the driver or escalates" || bad "SEC-10 app installs/escalates:
$app_inst"
if [ -n "$APP" ]; then
  [ -z "$(find "$APP" -name '*.driver' | head -1)" ] && ok "SEC-10 no driver inside the app bundle" \
    || bad "SEC-10 a .driver is inside the app bundle"
fi

# SEC-11 (v0.5): the driver delay and the app's delay agree (5 s quality mode, research/20 WP1).
drv="$(sed -n 's/.*kDevice_DelaySeconds[[:space:]]*=[[:space:]]*\([0-9.]*\).*/\1/p' Driver/LSSDelay/LSSDelay.c | head -1)"
app="$(sed -n 's/.*static let delaySeconds = \([0-9.]*\).*/\1/p' Packages/LSSKit/Sources/LSSAudio/Output/OutputRouter.swift | head -1)"
[ -n "$drv" ] && [ "$drv" = "$app" ] && ok "SEC-11 driver delay $drv s = HeadStart.delaySeconds" \
  || bad "SEC-11 driver delay [$drv] != app delay [$app]"

# SEC-12 (v0.5): pickled checkpoints (.nemo) are unpickled only in the network-less Docker export.
unpickle="$(grep -rnE 'restore_from|torch\.load|pickle\.load|ASRModel\.from_pretrained' scripts \
  | grep -vE '^scripts/nemotron/docker/|^scripts/check-security.sh:')"
[ -z "$unpickle" ] && ok "SEC-12 .nemo/pickle loading only in scripts/nemotron/docker" || bad "SEC-12 pickle loading outside Docker:
$unpickle"
grep -q -- '--network none' scripts/convert-nemotron-unified.sh && grep -q -- '--cap-drop ALL' scripts/convert-nemotron-unified.sh \
  && ok "SEC-12 export runs with --network none --cap-drop ALL" || bad "SEC-12 Docker export flags missing"
grep -q 'check_config(' scripts/nemotron/convert_unified.py && grep -q 'extract_trusted(' scripts/nemotron/convert_unified.py \
  && ok "SEC-12 host builds the model only from the pinned tar's config, allowlisted" || bad "SEC-12 config allowlist missing"

# SEC-13 (v0.5): the video offer only offers: never key, no keyboard shortcut, accidental-click guard.
offer="Packages/LSSKit/Sources/LSSUI/Offer/OfferPanel.swift"
grep -q 'canBecomeKey: Bool { false }' "$offer" && ! grep -qE 'keyboardShortcut|keyEquivalent' "$offer" \
  && grep -q 'OfferClickGuard.accepts' "$offer" && ok "SEC-13 offer panel: never key, no shortcuts, click guard" \
  || bad "SEC-13 offer panel can be accepted by keyboard or without the click guard"
grep -rqE 'kCGWindowName|kCGWindowOwnerName' "${APP_SOURCES[@]}" && bad "SEC-13 window titles/owner names read" \
  || ok "SEC-13 no window titles read"

# SEC-14 (v0.5): licences and notices for shipped models and code (Gemma Terms items a-d).
for f in NOTICE.txt TERMS.txt GEMMA_TERMS_OF_USE.txt GEMMA_PROHIBITED_USE_POLICY.txt OpenMDW-1.1.txt Apache-2.0.txt MIT.txt THIRD_PARTY_CODE.txt Credits.html; do
  [ -s "App/Legal/$f" ] || bad "SEC-14 App/Legal/$f missing"
done
grep -q 'Gemma is provided under and subject to the Gemma Terms of Use found at ai.google.dev/gemma/terms' App/Legal/NOTICE.txt \
  && grep -q 'section 3.2' App/Legal/TERMS.txt && ok "SEC-14 Gemma notice sentence and use restrictions present" \
  || bad "SEC-14 Gemma notice or restrictions missing"
python3 -I scripts/gen-third-party.py --check >/dev/null && ok "SEC-14 THIRD_PARTY_CODE.txt covers Package.resolved" \
  || bad "SEC-14 THIRD_PARTY_CODE.txt stale (python3 -I scripts/gen-third-party.py)"
python3 -I - <<'PY' && ok "SEC-14 every shipped model has licence + chain in MANIFEST" || bad "SEC-14 MANIFEST licence/chain missing"
import json, re, sys
src = open("scripts/gen-models-json.py").read()
block = src[src.index("APP_MODELS = {"):]
ids = re.findall(r'"([a-z0-9.-]+-(?:lss|ggml|mlx))\??"', block[: block.index("\n}")])
man = {m["id"]: m for m in json.load(open("bench/models/MANIFEST.json"))["models"]}
sys.exit(0 if ids and all(man.get(i, {}).get("license") and man.get(i, {}).get("chain") for i in ids) else 1)
PY
if [ -n "$APP" ]; then
  [ -s "$APP/Contents/Resources/Legal/TERMS.txt" ] && [ -s "$APP/Contents/Resources/Legal/NOTICE.txt" ] \
    && ok "SEC-14 notices bundled in the app" || bad "SEC-14 Legal folder not in the app bundle"
fi

exit $fail
