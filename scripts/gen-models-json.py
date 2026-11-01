#!/usr/bin/env python3
"""Generate App/LocalSoundSubtitles/models.json: the expected hashes the app checks at launch (S1, S2).

  python3 -I scripts/gen-models-json.py           # write models.json from bench/models/MANIFEST.json
  python3 -I scripts/gen-models-json.py --check   # exit 1 if models.json is stale (check-security.sh)
  python3 -I scripts/gen-models-json.py --bundle OUT  # models.json + bench/models/local-pins.json -> OUT (build-app.sh)

local-pins.json (untracked, written by setup after a conversion passes validation) replaces the expected
hashes of our own Core ML conversions, which differ byte-wise across Xcode/coremltools builds.

The file is bundled into the signed app, so changing files in bench/models can't change what the app
expects. Only official or self-converted entries are accepted (MODEL-02); dev-only uploads never are.
Standard library only.
"""

import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MANIFEST = os.path.join(ROOT, "bench", "models", "MANIFEST.json")
OUT = os.path.join(ROOT, "App", "LocalSoundSubtitles", "models.json")
LOCAL_PINS = os.path.join(ROOT, "bench", "models", "local-pins.json")
PINNABLE = ("nemotron320-lss", "silero-vad-v6.2.3-lss", "kb-whisper-small-coreml-encoder")
ALLOWED_PROVENANCE = ("official", "self-converted")

# App model id -> MANIFEST ids merged into it (entries that share one folder are merged).
APP_MODELS = {
    "nemotron320": ["nemotron320-lss"],
    "silero-vad": ["silero-vad-v6.2.3-lss"],
    # the Core ML encoder is optional: setup doesn't build it; whisper.cpp falls back to Metal without it
    "kb-whisper-small": ["kb-whisper-small-ggml", "kb-whisper-small-coreml-encoder?"],
    "milmmt-46-1b": ["milmmt-46-1b-8bit-mlx"],
    "translategemma-4b": ["translategemma-4b-4bit-mlx"],
}


def build(manifest, pins=None):
    by_id = {m["id"]: m for m in manifest["models"]}
    out = []
    for app_id, ids in APP_MODELS.items():
        base = None
        files, sources, optional = {}, [], []
        for spec in ids:
            mid = spec.rstrip("?")
            if mid not in by_id:
                raise SystemExit(f"{mid}: not in MANIFEST.json")
            m = by_id[mid]
            if m["provenance"] not in ALLOWED_PROVENANCE:
                raise SystemExit(f"{mid}: provenance {m['provenance']!r} is not allowed in the app (MODEL-02)")
            path = m["path"].removeprefix("models/")
            base = base or path
            if not (path == base or path.startswith(base + "/")):
                raise SystemExit(f"{mid}: {path} is not inside {base}")
            prefix = path[len(base) + 1 :] + "/" if path != base else ""
            if spec.endswith("?"):
                optional.append(prefix.rstrip("/"))
            entry_files = m["files"]
            if pins and mid in pins:
                if mid not in PINNABLE:
                    raise SystemExit(f"{mid}: local pins allowed only for {PINNABLE}")
                entry_files = pins[mid]["files"]
            for rel, info in entry_files.items():
                if rel.startswith("/") or ".." in rel.split("/"):
                    raise SystemExit(f"{mid}: bad path {rel}")
                # Apple's coremlc stamps each compile into coremldata.bin (same rule as model_manifest.py verify)
                stamp = os.path.basename(rel) == "coremldata.bin" and m["provenance"] == "self-converted"
                files[prefix + rel] = (
                    {"compileStamp": True} if stamp else {"sha256": info["sha256"], "size": info["size"]}
                )
            sources.append(
                {"manifestId": mid, "provenance": m["provenance"], "repo": m["repo"], "revision": m["revision"]}
            )
        rec = {"id": app_id, "path": base, "sources": sources, "files": dict(sorted(files.items()))}
        if optional:
            rec["optionalDirs"] = optional
        out.append(rec)
    return {"generatedBy": "scripts/gen-models-json.py from bench/models/MANIFEST.json", "models": out}


def render(doc):
    return json.dumps(doc, indent=1, sort_keys=True) + "\n"


def self_test():
    bad = {
        "models": [
            {
                "id": "nemotron320-lss",
                "path": "models/x",
                "provenance": "dev-only",
                "repo": "r",
                "revision": "v",
                "files": {},
            }
        ]
    }
    try:
        build(bad)
    except SystemExit:
        return
    raise SystemExit("self-test failed: dev-only entry accepted")


def main():
    self_test()
    with open(MANIFEST) as f:
        manifest = json.load(f)
    if "--bundle" in sys.argv:
        dest = sys.argv[sys.argv.index("--bundle") + 1]
        pins = None
        if os.path.exists(LOCAL_PINS):
            with open(LOCAL_PINS) as f:
                pins = json.load(f)["models"]
            print(f"local pins: {', '.join(sorted(pins))}")
        os.makedirs(os.path.dirname(os.path.abspath(dest)), exist_ok=True)
        with open(dest, "w") as f:
            f.write(render(build(manifest, pins)))
        return
    text = render(build(manifest))
    if "--check" in sys.argv:
        current = open(OUT).read() if os.path.exists(OUT) else ""
        if current != text:
            print("models.json is stale: run python3 -I scripts/gen-models-json.py")
            sys.exit(1)
        print("models.json up to date")
        return
    with open(OUT, "w") as f:
        f.write(text)
    print(f"wrote {os.path.relpath(OUT, ROOT)}")


if __name__ == "__main__":
    main()
