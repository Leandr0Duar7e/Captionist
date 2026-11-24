#!/usr/bin/env python3
"""Build or verify bench/models/MANIFEST.json: provenance + SHA-256 for every model we keep.

  python3 -I scripts/model_manifest.py build    # hash files, check them against Hugging Face's LFS hashes
  python3 -I scripts/model_manifest.py add id ...   # hash only these entries into MANIFEST.json
  python3 -I scripts/model_manifest.py verify [id ...]   # re-hash and compare with MANIFEST.json (exit 1 on mismatch)
  python3 -I scripts/model_manifest.py pin id ...   # pin validated local Core ML builds (models/local-pins.json)

Standard library only, so it runs without the bench venvs (docs/SECURITY.md S1).
"""

import hashlib
import json
import os
import sys
import urllib.request

BENCH = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MANIFEST = os.path.join(BENCH, "models", "MANIFEST.json")
FLUID = "~/Library/Application Support/FluidAudio/Models"  # kept as ~ so MANIFEST has no user name

# provenance: official = file published by the model's own org; maintainer = published by the
# runtime's author; self-converted = built by us from an official checkpoint; dev-only = an
# individual's upload, never shipped (docs/DECISIONS.md D-23)
ENTRIES = [
    {
        "id": "kb-whisper-small-ggml",
        "path": "models/whispercpp/kb-whisper-small",
        "files": ["ggml-model-q5_0.bin"],
        "provenance": "official",
        "repo": "KBLab/kb-whisper-small",
        "revision": "3564d61a42fc210ceaa55a22a96dd64478959c78",
    },
    {
        "id": "kb-whisper-medium-coreml-encoder",
        "license": "Apache-2.0",
        "chain": "KBLab/kb-whisper-medium@0abe10b9 model.safetensors (sha256 f5d9eaec…) "
        "→ our encoder module → Core ML fp16 (modified)",
        "path": "models/whispercpp/kb-whisper-medium/ggml-model-encoder.mlmodelc",
        "provenance": "self-converted",
        "repo": "KBLab/kb-whisper-medium",
        "revision": "0abe10b9d7f75d0902656e5c06c5c4d549604dc5",
        "converter": "scripts/convert-kbwhisper-encoder.sh + scripts/whisper/convert_encoder.py "
        "(safetensors only, no pickle; env bench/.venv-nemo from scripts/nemotron/requirements.lock); "
        "parity cosine 0.9998 vs PyTorch (D-50)",
    },
    {
        "id": "kb-whisper-medium-safetensors-source",
        "path": "models/hf/kb-whisper-medium-src",
        "files": ["model.safetensors", "config.json", "generation_config.json"],
        "provenance": "official",
        "repo": "KBLab/kb-whisper-medium",
        "revision": "0abe10b9d7f75d0902656e5c06c5c4d549604dc5",
        "note": "conversion source only (deleted after conversion; hashes kept here)",
    },
    {
        "id": "kb-whisper-large-ggml",
        "path": "models/whispercpp/kb-whisper-large",
        "files": ["ggml-model-q5_0.bin"],
        "provenance": "official",
        "repo": "KBLab/kb-whisper-large",
        "revision": "d5d5984b4d8f7c4847a8ea203f1976285fb28300",
    },
    {
        "id": "kb-whisper-small-coreml-encoder",
        "path": "models/whispercpp/kb-whisper-small/ggml-model-encoder.mlmodelc",
        "provenance": "self-converted",
        "repo": "KBLab/kb-whisper-small",
        "revision": "3564d61a42fc210ceaa55a22a96dd64478959c78",
        "converter": "whisper.cpp models/convert-h5-to-coreml.py --encoder-only (research/16)",
    },
    {
        "id": "kb-whisper-medium-ggml",
        "license": "Apache-2.0",
        "chain": "KBLab/kb-whisper-medium@0abe10b9 (official GGML, unmodified)",
        "path": "models/whispercpp/kb-whisper-medium",
        "files": ["ggml-model-q5_0.bin"],
        "provenance": "official",
        "repo": "KBLab/kb-whisper-medium",
        "revision": "0abe10b9d7f75d0902656e5c06c5c4d549604dc5",
    },
    {
        "id": "whisper-turbo-ggml",
        "path": "models/whispercpp/whisper-turbo",
        "files": ["ggml-large-v3-turbo-q8_0.bin"],
        "provenance": "maintainer",
        "repo": "ggerganov/whisper.cpp",
        "revision": "5359861c739e955e79d9a303bcbc70fb988958b1",
    },
    {
        "id": "milmmt-46-1b-8bit-mlx",
        "license": "Gemma Terms of Use (Gemma 3 derivative)",
        "chain": "google Gemma 3 → xiaomi-research/MiLMMT-46-1B-v1.0@4fc480b6 → mlx_lm 8-bit (modified)",
        "path": "models/mlx/MiLMMT-46-1B-8bit",
        "provenance": "self-converted",
        "repo": "xiaomi-research/MiLMMT-46-1B-v1.0",
        "revision": "4fc480b6c58dec29c159dcdf9fde0f6d5c354995",
        "converter": "mlx_lm convert -q --q-bits 8",
    },
    {
        "id": "translategemma-4b-4bit-mlx",
        "path": "models/mlx/translategemma-4b-4bit",
        "provenance": "self-converted",
        "repo": "google/translategemma-4b-it",
        "revision": "10042cb0e6e7fdce748996a71dc3dc432a4e0c89",
        "converter": "mlx_lm convert -q; config.json rope_scaling patched (D-25)",
    },
    {
        "id": "nemotron320-aufklarer",
        "path": "models/coreml/nemotron320-aufklarer",
        "provenance": "dev-only",
        "repo": "aufklarer/Nemotron-3.5-ASR-Streaming-0.6B-CoreML-INT8",
        "revision": "447095fe87b480b5e6a15367f135303d479de8ac",
    },
    {
        "id": "nemotron320-lss",
        "path": "models/coreml/nemotron320-lss",
        "provenance": "self-converted",
        "repo": "nvidia/nemotron-3.5-asr-streaming-0.6b",
        "revision": "ea30d66debe3740a08b573244286791d423d6b3e",
        "converter": "scripts/nemotron/convert.py (coremltools); mil_diff vs aufklarer: same op families, decoder adds "
        "coremltools' negative-index wrap for the embedding (token<0 ? token+13088), no control flow",
    },
    {
        "id": "nemotron-nemo-checkpoint",
        "path": "models/hf/nemotron-3.5-asr-streaming-0.6b",
        "provenance": "official",
        "repo": "nvidia/nemotron-3.5-asr-streaming-0.6b",
        "revision": "ea30d66debe3740a08b573244286791d423d6b3e",
        "note": "conversion source only: .nemo holds a pickle; never loaded by the app (S2); open only sandboxed (S3)",
    },
    {
        "id": "nemotron-unified-lss",
        "license": "OpenMDW-1.1",
        "chain": "nvidia/nemotron-labs-unified-asr-0.6b@023ce907 (.nemo sha256 1718cc1b…) "
        "→ Docker safetensors export → Core ML",
        "path": "models/coreml/nemounified-lss",
        "provenance": "self-converted",
        "repo": "nvidia/nemotron-labs-unified-asr-0.6b",
        "revision": "023ce907267a09a308a5cb69239447cb3d0c1597",
        "converter": "scripts/nemotron/docker/export_safetensors.py (.nemo unpickled only in Docker --network none, "
        "safetensors out), config/tokenizer from the pinned tar on the host, then "
        "scripts/nemotron/convert_unified.py (coremltools): offline 15 s encoder + per-feature norm + prompt kernel, "
        "decoder, joint; validated token-identical to PyTorch (research/20 WP3)",
    },
    {
        "id": "nemotron-unified-nemo-checkpoint",
        "path": "models/hf/nemotron-labs-unified-asr-0.6b",
        "files": ["nemotron-labs-unified-asr-0.6b.nemo", "LICENSE.md"],
        "provenance": "official",
        "repo": "nvidia/nemotron-labs-unified-asr-0.6b",
        "revision": "023ce907267a09a308a5cb69239447cb3d0c1597",
        "note": "conversion source only (OpenMDW-1.1): .nemo holds a pickle; never loaded by the app (S2); "
        "opened only in Docker --network none (rule of 11-17)",
    },
    {
        "id": "silero-vad-v6.2.3-lss",
        "license": "MIT",
        "chain": "snakers4/silero-vad v6.2.3 → Core ML (modified)",
        "path": "models/coreml/silero-vad-v6.2.3-lss",
        "provenance": "self-converted",
        "repo": "pypi:silero-vad==6.2.3 (github snakers4/silero-vad v6.2.3)",
        "revision": "5cd7945676eb32225748052e2e6a0580e4686a08",
        "converter": "scripts/silero/convert.py; source silero_vad.jit sha256 "
        "e1122837f4154c511485fe0b9c64455f7b929c96fbb8d79fbdb336383ebd3720",
    },
    {
        "id": "silero-vad-v6.2.3-lss-src",
        "path": "models/coreml/silero-vad-v6.2.3-lss-src",
        "provenance": "self-converted",
        "repo": "pypi:silero-vad==6.2.3",
        "revision": "5cd7945676eb32225748052e2e6a0580e4686a08",
        "note": "intermediate .mlpackage",
    },
    {
        "id": "fluidaudio-mel-swift",
        "path": "../Packages/LSSKit/Sources/LSSSpeech/Engines/Nemotron/AudioMelSpectrogram.swift",
        "provenance": "vendored-code",
        "repo": "github FluidInference/FluidAudio",
        "revision": "2d6c42ca",
        "note": "copy of Sources/FluidAudio/Shared/AudioMelSpectrogram.swift; differs only in header/imports (D-26)",
    },
    {
        "id": "parakeet-v3-coreml",
        "path": os.path.join(FLUID, "parakeet-tdt-0.6b-v3"),
        "provenance": "official",
        "repo": "FluidInference/parakeet-tdt-0.6b-v3-coreml",
        "revision": None,
    },
    {
        "id": "parakeet-ultra-coreml",
        "path": os.path.join(FLUID, "parakeet-ultra"),
        "provenance": "official",
        "repo": "FluidInference/parakeet-ultra-coreml",
        "revision": None,
    },
]


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def list_files(entry):
    root = os.path.join(BENCH, os.path.expanduser(entry["path"]))
    if os.path.isfile(root):
        return root, [os.path.basename(root)]
    if "files" in entry:
        return root, entry["files"]
    out = []
    for d, dirs, files in os.walk(root):
        dirs[:] = [x for x in dirs if x != ".cache"]
        # README.md is regenerated by mlx_lm convert, so it is not part of a model's identity
        out += [os.path.relpath(os.path.join(d, f), root) for f in files if f not in (".DS_Store", "README.md")]
    return root, sorted(out)


def hf_tree(repo, revision):
    """{path: sha256} for LFS files and {path: size} for all, at a revision (None = main)."""
    rev = revision or "main"
    url = f"https://huggingface.co/api/models/{repo}/tree/{rev}?recursive=true"
    with urllib.request.urlopen(url, timeout=30) as r:
        items = json.load(r)
    commit = revision
    if commit is None:
        with urllib.request.urlopen(f"https://huggingface.co/api/models/{repo}/revision/main", timeout=30) as r:
            commit = json.load(r)["sha"]
    return commit, {i["path"]: (i.get("lfs") or {}).get("oid") for i in items if i["type"] == "file"}


def upstream_check(entry, files, hashes):
    """Match local files to the HF repo; FluidAudio stores repo subpaths flat, so match by suffix."""
    if (
        entry["provenance"] in ("self-converted", "vendored-code")
        or not entry["repo"].count("/")
        or ":" in entry["repo"]
    ):
        return None, f"{entry['provenance']}: source pinned, outputs hashed locally"
    try:
        commit, tree = hf_tree(entry["repo"], entry["revision"])
    except Exception as e:  # offline: keep local hashes, flag unverified
        return entry["revision"], f"unverified ({e.__class__.__name__})"
    matched = mismatched = 0
    for rel in files:
        cands = [p for p in tree if p == rel or p.endswith("/" + rel)]
        oids = [tree[p] for p in cands if tree[p]]
        if not oids:
            continue  # small non-LFS file: no published sha256
        if hashes[rel] in oids:
            matched += 1
        else:
            mismatched += 1
    status = f"{matched} LFS files match HF @ {commit[:12]}" + (f", {mismatched} DIFFER" if mismatched else "")
    return commit, status


def build():
    out = {"generated_by": "bench/scripts/model_manifest.py", "models": []}
    for e in ENTRIES:
        root, files = list_files(e)
        if not os.path.exists(root):
            print(f"skip {e['id']}: {root} missing")
            continue
        hashes = {f: sha256(os.path.join(root, f) if os.path.isdir(root) else root) for f in files}
        commit, status = upstream_check(e, files, hashes)
        rec = {k: v for k, v in e.items() if k not in ("files",)}
        rec["revision"] = commit or e["revision"]
        rec["upstream_check"] = status
        rec["files"] = {
            f: {"sha256": hashes[f], "size": os.path.getsize(os.path.join(root, f) if os.path.isdir(root) else root)}
            for f in files
        }
        out["models"].append(rec)
        print(f"{e['id']:34} {e['provenance']:15} {len(files):3} files  {status}")
    with open(MANIFEST, "w") as f:
        json.dump(out, f, indent=1)
        f.write("\n")


def add():
    """Hash only the named entries and merge them into MANIFEST.json (no re-hash of everything)."""
    with open(MANIFEST) as f:
        man = json.load(f)
    by_id = {e["id"]: e for e in ENTRIES}
    for mid in sys.argv[2:]:
        e = by_id[mid]
        root, files = list_files(e)
        hashes = {f: sha256(os.path.join(root, f) if os.path.isdir(root) else root) for f in files}
        commit, status = upstream_check(e, files, hashes)
        rec = {k: v for k, v in e.items() if k != "files"}
        rec["revision"] = commit or e["revision"]
        rec["upstream_check"] = status
        rec["files"] = {
            f: {"sha256": hashes[f], "size": os.path.getsize(os.path.join(root, f) if os.path.isdir(root) else root)}
            for f in files
        }
        man["models"] = [m for m in man["models"] if m["id"] != mid] + [rec]
        print(f"{mid:34} {e['provenance']:15} {len(files):3} files  {status}")
    with open(MANIFEST, "w") as f:
        json.dump(man, f, indent=1)
        f.write("\n")


def verify():
    with open(MANIFEST) as f:
        man = json.load(f)
    bad = 0
    only = set(sys.argv[2:])  # optional: verify only these ids
    for m in man["models"]:
        if only and m["id"] not in only:
            continue
        root = os.path.join(BENCH, os.path.expanduser(m["path"]))
        for rel, info in m["files"].items():
            # Apple's coremlc stamps each compile into coremldata.bin; weights, graph and metadata are deterministic
            if os.path.basename(rel) == "coremldata.bin" and m["provenance"] == "self-converted":
                continue
            p = root if os.path.isfile(root) else os.path.join(root, rel)
            if not os.path.exists(p):
                print(f"MISSING  {m['id']}: {rel}")
                bad += 1
            elif sha256(p) != info["sha256"]:
                print(f"CHANGED  {m['id']}: {rel}")
                bad += 1
        print(f"{'FAIL' if bad else 'ok  '}  {m['id']}")
    sys.exit(1 if bad else 0)


def pin():
    """Local pins for our own Core ML conversions, which differ byte-wise across toolchains (untracked).

    Pins whatever is on disk: run it only after the conversion's validation passed (setup-models.sh does).
    """
    path = os.path.join(BENCH, "models", "local-pins.json")
    pins = {"models": {}}
    if os.path.exists(path):
        with open(path) as f:
            pins = json.load(f)
    by_id = {e["id"]: e for e in ENTRIES}
    for mid in sys.argv[2:]:
        e = by_id[mid]
        if mid not in (
            "nemotron-unified-lss",
            "silero-vad-v6.2.3-lss",
            "kb-whisper-medium-coreml-encoder",
        ):
            raise SystemExit(f"{mid}: only our own Core ML conversions can be pinned locally")
        root, files = list_files(e)
        if not os.path.isdir(root):
            print(f"skip {mid}: {root} missing")
            continue
        recs = {
            f: {"sha256": sha256(os.path.join(root, f)), "size": os.path.getsize(os.path.join(root, f))} for f in files
        }
        pins["models"][mid] = {"files": recs}
        print(f"pinned {mid}: {len(recs)} files")
    with open(path, "w") as f:
        json.dump(pins, f, indent=1, sort_keys=True)
        f.write("\n")


if __name__ == "__main__":
    {"build": build, "add": add, "verify": verify, "pin": pin}[sys.argv[1] if len(sys.argv) > 1 else "verify"]()
