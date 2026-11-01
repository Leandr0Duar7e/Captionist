"""Validate our Core ML Silero VAD against the official JIT and ONNX models.

Each file is streamed chunk-by-chunk (512 samples @16 kHz, last chunk zero-padded like the
official get_speech_timestamps) through:
  (a) official JIT wrapper  load_silero_vad()            model(chunk, 16000)
  (b) official ONNX wrapper load_silero_vad(onnx=True)   model(chunk, 16000)  (onnxruntime CPU)
  (c) our compiled Core ML  silero_vad.mlmodelc, with the context/state handling done here
      exactly as the Swift app must do it (see README).
Reports max abs diff of per-chunk probabilities and speech-segment agreement
(get_speech_timestamps_from_probs with upstream defaults). Exit code 1 if any
Core ML vs JIT diff >= --tol.
"""

import argparse
import json
import os
import sys

import numpy as np
import soundfile as sf
import torch

SR, CHUNK, CONTEXT = 16000, 512, 64
DEFAULT_FILES = [
    "bench/media/fleurs/en_us_concat10.wav",
    "bench/media/fleurs/sv_se_concat10.wav",
    "bench/media/yt/sv_news_svt.wav",
    "bench/media/yt/synth_silence.wav",
    "bench/media/yt/synth_pinknoise.wav",
    "bench/media/yt/music_piano_instrumental.wav",
]
VAD_KW = dict(
    threshold=0.5, neg_threshold=0.35, min_speech_duration_ms=250, min_silence_duration_ms=100, speech_pad_ms=30
)


def load_wav(path):
    x, sr = sf.read(path, dtype="float32", always_2d=True)
    assert sr == SR, f"{path}: {sr} Hz (need 16 kHz)"
    return x.mean(axis=1).astype(np.float32)


def chunks(wav):
    n = len(wav)
    pad = (-n) % CHUNK
    w = np.concatenate([wav, np.zeros(pad, np.float32)]) if pad else wav
    return w.reshape(-1, CHUNK)


def run_official(model, wav):
    model.reset_states()
    out = []
    with torch.no_grad():
        for c in chunks(wav):
            out.append(float(model(torch.from_numpy(c.copy()), SR).reshape(-1)[0]))
    return np.array(out, np.float32)


def run_coreml(cm, wav):
    """Reference streaming loop for the app (mirror this in Swift)."""
    context = np.zeros(CONTEXT, np.float32)  # reset: zeros
    state = np.zeros((2, 1, 128), np.float32)  # reset: zeros
    out = []
    for c in chunks(wav):
        audio = np.concatenate([context, c])[None, :]  # [1,576]
        r = cm.predict({"audio": audio, "state_in": state})
        out.append(float(r["prob"].reshape(-1)[0]))
        state = r["state_out"].astype(np.float32)
        context = audio[0, -CONTEXT:].copy()  # last 64 samples of this input
    return np.array(out, np.float32)


def segments(probs, n_samples):
    from silero_vad import get_speech_timestamps_from_probs

    return get_speech_timestamps_from_probs(
        list(map(float, probs)), sampling_rate=SR, audio_length_samples=n_samples, **VAD_KW
    )


def seg_agreement(ref, test, n):
    def mask(segs):
        m = np.zeros(n, bool)
        for s in segs:
            m[s["start"] : s["end"]] = True
        return m

    a, b = mask(ref), mask(test)
    union = (a | b).sum()
    iou = 1.0 if union == 0 else float((a & b).sum() / union)
    same = len(ref) == len(test) and all(
        r["start"] == t["start"] and r["end"] == t["end"] for r, t in zip(ref, test, strict=False)
    )
    max_edge = 0
    if len(ref) == len(test):
        for r, t in zip(ref, test, strict=False):
            max_edge = max(max_edge, abs(r["start"] - t["start"]), abs(r["end"] - t["end"]))
    return {
        "n_ref": len(ref),
        "n_test": len(test),
        "identical": same,
        "speech_iou": round(iou, 6),
        "max_edge_ms": None if len(ref) != len(test) else max_edge * 1000 / SR,
        "speech_s_ref": round(float(a.sum()) / SR, 2),
    }


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--mlmodelc", required=True)
    ap.add_argument("--root", default=".", help="project root for default media paths")
    ap.add_argument("--files", nargs="*")
    ap.add_argument("--tol", type=float, default=1e-3)
    ap.add_argument("--json-out")
    args = ap.parse_args()

    import coremltools as ct
    from silero_vad import load_silero_vad

    jit = load_silero_vad()
    onnx = load_silero_vad(onnx=True)
    cm = ct.models.CompiledMLModel(args.mlmodelc, compute_units=ct.ComputeUnit.CPU_ONLY)

    files = args.files or [os.path.join(args.root, f) for f in DEFAULT_FILES]
    results, ok = [], True
    hdr = (
        f"{'file':34s} {'chunks':>6s} {'maxd CM-JIT':>11s} {'maxd ONNX-JIT':>13s} {'maxd CM-ONNX':>12s} "
        f"{'mean p':>7s} {'segs J/O/C':>10s} {'segs ==':>7s} {'IoU C':>8s}"
    )
    print(hdr)
    inputs = []
    for f in files:
        if os.path.exists(f):
            inputs.append((f, load_wav(f)))
        else:
            print(f"skip (missing): {f}")
    if not inputs:
        # Fresh clone without bench/media: still compare Core ML vs the official JIT/ONNX numerically,
        # on fixed-seed synthetic audio (silence, noise, voiced-like harmonic bursts).
        print("no media files found: validating on synthetic audio")
        rng = np.random.default_rng(0)
        t = np.arange(SR * 20) / SR
        bursts = (np.sin(2 * np.pi * 0.25 * t) > 0.2).astype(np.float32)
        voiced = sum(np.sin(2 * np.pi * f0 * k * t) / k for f0 in (140.0,) for k in range(1, 12))
        syn = (
            0.3 * bursts * voiced * (1 + 0.5 * np.sin(2 * np.pi * 4 * t)) + 0.01 * rng.standard_normal(len(t))
        ).astype(np.float32)
        inputs = [
            ("synthetic/silence", np.zeros(SR * 5, np.float32)),
            ("synthetic/noise", (0.05 * rng.standard_normal(SR * 10)).astype(np.float32)),
            ("synthetic/voiced_bursts", syn),
        ]
    for f, wav in inputs:
        pj, po, pc = run_official(jit, wav), run_official(onnx, wav), run_coreml(cm, wav)
        sj, so, sc = segments(pj, len(wav)), segments(po, len(wav)), segments(pc, len(wav))
        agr_c, agr_o = seg_agreement(sj, sc, len(wav)), seg_agreement(sj, so, len(wav))
        r = {
            "file": f if f.startswith("synthetic/") else os.path.relpath(f, args.root),
            "chunks": len(pj),
            "duration_s": round(len(wav) / SR, 2),
            "max_abs_diff_coreml_vs_jit": float(np.abs(pc - pj).max()),
            "mean_abs_diff_coreml_vs_jit": float(np.abs(pc - pj).mean()),
            "max_abs_diff_onnx_vs_jit": float(np.abs(po - pj).max()),
            "max_abs_diff_coreml_vs_onnx": float(np.abs(pc - po).max()),
            "mean_prob_jit": float(pj.mean()),
            "max_prob_jit": float(pj.max()),
            "frames_over_0.5_jit": int((pj > 0.5).sum()),
            "frame_label_flips_coreml_vs_jit": int(((pj > 0.5) != (pc > 0.5)).sum()),
            "segments_coreml_vs_jit": agr_c,
            "segments_onnx_vs_jit": agr_o,
        }
        ok &= r["max_abs_diff_coreml_vs_jit"] < args.tol
        results.append(r)
        print(
            f"{os.path.basename(f):34s} {len(pj):6d} {r['max_abs_diff_coreml_vs_jit']:11.2e} "
            f"{r['max_abs_diff_onnx_vs_jit']:13.2e} {r['max_abs_diff_coreml_vs_onnx']:12.2e} "
            f"{r['mean_prob_jit']:7.3f} {len(sj):>3d}/{len(so)}/{len(sc):<3d} "
            f"{str(agr_c['identical']):>7s} {agr_c['speech_iou']:8.5f}"
        )
    worst = max(r["max_abs_diff_coreml_vs_jit"] for r in results)
    print(f"\nworst Core ML vs JIT per-chunk |dprob| = {worst:.3e}  (tol {args.tol:g}) -> {'PASS' if ok else 'FAIL'}")
    if args.json_out:
        with open(args.json_out, "w") as fh:
            json.dump(
                {
                    "tol": args.tol,
                    "pass": bool(ok),
                    "worst_max_abs_diff": worst,
                    "vad_params": VAD_KW,
                    "files": results,
                },
                fh,
                indent=2,
            )
            fh.write("\n")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
