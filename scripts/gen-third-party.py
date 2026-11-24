#!/usr/bin/env python3
"""Write App/Legal/THIRD_PARTY_CODE.txt: the licence of every code dependency bundled in the app
(Swift packages pinned in Package.resolved, vendored whisper.cpp, code copied from FluidAudio).
  python3 -I scripts/gen-third-party.py          # write
  python3 -I scripts/gen-third-party.py --check  # exit 1 if a Package.resolved entry is missing
Standard library only."""

import glob
import json
import os
import sys

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
OUT = os.path.join(ROOT, "App", "Legal", "THIRD_PARTY_CODE.txt")
resolved = json.load(open(os.path.join(ROOT, "Packages", "LSSKit", "Package.resolved")))
pins = {
    p["identity"]: (p["location"], p["state"].get("version") or p["state"].get("revision", "")[:12])
    for p in resolved["pins"]
}
if "--check" in sys.argv:
    text = open(OUT).read() if os.path.exists(OUT) else ""
    missing = [i for i in pins if f"== {i} " not in text]
    print("missing: " + ", ".join(missing) if missing else "ok")
    sys.exit(1 if missing else 0)
checkouts = os.path.join(ROOT, "Packages", "LSSKit", ".build", "checkouts")
parts = ["Third-party code in LocalSoundSubtitles. Each component's licence follows, verbatim.\n"]
for ident, (url, ver) in sorted(pins.items()):
    files = [
        f
        for f in glob.glob(os.path.join(checkouts, "*", "LICENSE*"))
        if os.path.basename(os.path.dirname(f)).lower() == ident.lower()
    ]
    if not files:
        sys.exit(f"{ident}: no licence file in {checkouts} (run swift package resolve)")
    parts.append(f"\n== {ident} {ver} ({url})\n\n" + open(files[0], errors="replace").read().strip() + "\n")
parts.append(
    "\n== whisper.cpp (vendor/whisper.cpp, https://github.com/ggml-org/whisper.cpp)\n\n"
    + open(os.path.join(ROOT, "vendor", "whisper.cpp", "LICENSE")).read().strip()
    + "\n"
)
parts.append(
    "\n== FluidAudio (AudioMelSpectrogram.swift, copied; https://github.com/FluidInference/FluidAudio)\n\n"
    + open(
        os.path.join(
            ROOT, "Packages", "LSSKit", "Sources", "LSSSpeech", "Engines", "Nemotron", "LICENSE-FluidAudio.txt"
        )
    )
    .read()
    .strip()
    + "\n"
)
open(OUT, "w").write("".join(parts))
print(f"wrote {OUT}: {len(pins)} packages + whisper.cpp + FluidAudio")
