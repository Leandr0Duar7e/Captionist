#!/usr/bin/env python3
"""Numerical validation: PyTorch streaming step vs our Core ML export vs a reference Core ML export.

All paths are fed the same 320 ms mel chunks (full-utterance NeMo mel, sliced; zero pre_cache and
zero caches at the start, exactly the Swift Nemo320 loop contract) and keep their own streaming state.
Reports per-chunk encoder cosine / max-abs vs PyTorch, greedy RNN-T transcripts and a simple WER.

Usage: validate.py --nemo X.nemo --ours DIR [--ref DIR] --wav file.wav [--refjson utts.json]
                   [--lang en-US] [--chunks N] [--compute ane|cpu|all]
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time

import coremltools as ct
import numpy as np
import soundfile as sf
import torch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from common import (  # noqa: E402
    MEL_FRAMES,
    DecoderStep,
    EncoderStep,
    JointStep,
    initial_encoder_state,
    language_mask,
    load_model,
)

MAX_SYMBOLS = 10


class TorchPath:
    def __init__(self, model, slot):
        self.enc, self.dec, self.joint = EncoderStep(model).eval(), DecoderStep(model).eval(), JointStep(model).eval()
        self.blank = int(model.decoder.blank_idx)
        self.mask = language_mask(slot)
        self.state = initial_encoder_state(model)
        self.h = torch.zeros(2, 1, 640)
        self.c = torch.zeros(2, 1, 640)
        self.d, self.h, self.c = self.dec(torch.tensor([[self.blank]], dtype=torch.int32), self.h, self.c)

    def encode(self, mel):
        pre, cc, ctt, cl = self.state
        e, _, pre, cc, ctt, cl = self.enc(
            torch.from_numpy(mel), torch.tensor([MEL_FRAMES], dtype=torch.int32), pre, cc, ctt, cl, self.mask
        )
        self.state = (pre, cc, ctt, cl)
        return e.numpy()

    def joint_argmax(self, frame):
        return int(self.joint(torch.from_numpy(frame.astype(np.float32)), self.d).argmax())

    def step(self, tok):
        self.d, self.h, self.c = self.dec(torch.tensor([[tok]], dtype=torch.int32), self.h, self.c)


class CoreMLPath:
    def __init__(self, folder, slot, cu):
        self.enc = ct.models.CompiledMLModel(os.path.join(folder, "encoder.mlmodelc"), cu)
        self.dec = ct.models.CompiledMLModel(os.path.join(folder, "decoder.mlmodelc"), cu)
        self.joint = ct.models.CompiledMLModel(os.path.join(folder, "joint.mlmodelc"), cu)
        self.blank = json.load(open(os.path.join(folder, "config.json")))["blankTokenId"]
        self.mask = np.zeros((1, 128), np.float32)
        self.mask[0, slot] = 1
        self.pre = np.zeros((1, 128, 9), np.float32)
        self.cc = np.zeros((24, 1, 56, 1024), np.float32)
        self.ct = np.zeros((24, 1, 1024, 8), np.float32)
        self.cl = np.zeros((1,), np.int32)
        self.h = np.zeros((2, 1, 640), np.float16)
        self.c = np.zeros((2, 1, 640), np.float16)
        self.step(self.blank)
        self.enc_ms = []

    def encode(self, mel):
        t0 = time.perf_counter()
        o = self.enc.predict(
            {
                "audio_signal": mel,
                "audio_length": np.array([MEL_FRAMES], np.int32),
                "pre_cache": self.pre,
                "cache_last_channel": self.cc,
                "cache_last_time": self.ct,
                "cache_last_channel_len": self.cl,
                "language_mask": self.mask,
            }
        )
        self.enc_ms.append((time.perf_counter() - t0) * 1e3)
        self.pre = o["new_pre_cache"].astype(np.float32)
        self.cc = o["new_cache_last_channel"].astype(np.float32)
        self.ct = o["new_cache_last_time"].astype(np.float32)
        self.cl = o["new_cache_last_channel_len"].astype(np.int32)
        return o["encoded_output"].astype(np.float32)

    def joint_argmax(self, frame):
        o = self.joint.predict({"encoder_output": frame.astype(np.float16), "decoder_output": self.d})
        return int(o["logits"].argmax())

    def step(self, tok):
        o = self.dec.predict({"token": np.array([[tok]], np.int32), "h": self.h, "c": self.c})
        self.d = o["decoder_output"].astype(np.float16)
        self.h = o["h_out"].astype(np.float16)
        self.c = o["c_out"].astype(np.float16)


def greedy(path, enc, tokens):
    for t in range(enc.shape[1]):
        frame = enc[:, t : t + 1, :]
        for _ in range(MAX_SYMBOLS):
            k = path.joint_argmax(frame)
            if k == path.blank:
                break
            tokens.append(k)
            path.step(k)


def detok(tokens, vocab):
    s = "".join(p for p in (vocab[str(t)] for t in tokens) if not (p.startswith("<") and p.endswith(">")))
    return s.replace("▁", " ").strip()


def norm_words(s):
    return re.sub(r"[^\w\s']", " ", s.lower()).split()


def wer(ref, hyp):
    r, h = norm_words(ref), norm_words(hyp)
    d = list(range(len(h) + 1))
    for i in range(1, len(r) + 1):
        prev, d[0] = d[0], i
        for j in range(1, len(h) + 1):
            cur = min(d[j] + 1, d[j - 1] + 1, prev + (r[i - 1] != h[j - 1]))
            prev, d[j] = d[j], cur
    return d[len(h)] / max(1, len(r))


def cos(a, b):
    a, b = a.ravel().astype(np.float64), b.ravel().astype(np.float64)
    return float(a @ b / (np.linalg.norm(a) * np.linalg.norm(b) + 1e-12))


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--nemo", required=True)
    ap.add_argument("--ours", required=True)
    ap.add_argument("--ref")
    ap.add_argument("--wav", required=True)
    ap.add_argument("--refjson")
    ap.add_argument("--lang", default="en-US")
    ap.add_argument("--chunks", type=int, default=0, help="0 = whole file")
    ap.add_argument("--compute", default="ane", choices=["ane", "cpu", "all"])
    ap.add_argument("--offline", action="store_true", help="also run NeMo model.transcribe() (offline)")
    ap.add_argument("--json-out")
    ap.add_argument("--max-wer", type=float, default=0.02, help="max WER of our transcript vs PyTorch's")
    ap.add_argument("--min-cos", type=float, default=0.95, help="min mean encoder cosine vs PyTorch")
    a = ap.parse_args()
    torch.set_grad_enabled(False)
    cu = {"ane": ct.ComputeUnit.CPU_AND_NE, "cpu": ct.ComputeUnit.CPU_ONLY, "all": ct.ComputeUnit.ALL}[a.compute]

    model = load_model(a.nemo)
    slot = int(model.cfg.model_defaults.prompt_dictionary[a.lang])
    vocab = json.load(open(os.path.join(a.ours, "vocab.json")))

    audio, sr = sf.read(a.wav, dtype="float32")
    assert sr == 16000 and audio.ndim == 1
    n = -(-len(audio) // 5120) + 1  # + one chunk of trailing silence (flush)
    audio = np.concatenate([audio, np.zeros(n * 5120 - len(audio), np.float32)])
    mel, _ = model.preprocessor(input_signal=torch.from_numpy(audio)[None], length=torch.tensor([len(audio)]))
    mel = mel.numpy().astype(np.float32)
    n = min(n, mel.shape[2] // MEL_FRAMES)
    if a.chunks:
        n = min(n, a.chunks)
    print(f"audio {len(audio) / 16000:.1f}s mel {mel.shape} chunks {n} lang {a.lang} slot {slot} compute {a.compute}")

    paths = {"torch": TorchPath(model, slot), "ours": CoreMLPath(a.ours, slot, cu)}
    if a.ref:
        paths["ref"] = CoreMLPath(a.ref, slot, cu)
    tokens = {k: [] for k in paths}
    stats = {k: {"cos": [], "maxabs": []} for k in paths if k != "torch"}
    stats_pair = {"cos": [], "maxabs": []}
    for i in range(n):
        chunk = np.ascontiguousarray(mel[:, :, i * MEL_FRAMES : (i + 1) * MEL_FRAMES])
        encs = {k: p.encode(chunk) for k, p in paths.items()}
        for k in stats:
            stats[k]["cos"].append(cos(encs[k], encs["torch"]))
            stats[k]["maxabs"].append(float(np.abs(encs[k] - encs["torch"]).max()))
        if "ref" in encs:
            stats_pair["cos"].append(cos(encs["ours"], encs["ref"]))
            stats_pair["maxabs"].append(float(np.abs(encs["ours"] - encs["ref"]).max()))
        for k, p in paths.items():
            greedy(p, encs[k], tokens[k])

    def summary(s):
        c, m = np.array(s["cos"]), np.array(s["maxabs"])
        return {
            "cos_mean": float(c.mean()),
            "cos_min": float(c.min()),
            "cos_first": float(c[0]),
            "maxabs_median": float(np.median(m)),
            "maxabs_max": float(m.max()),
            "maxabs_first": float(m[0]),
        }

    result = {
        "chunks": n,
        "compute": a.compute,
        "encoder_vs_torch": {k: summary(s) for k, s in stats.items()},
        "transcripts": {},
        "wer": {},
    }
    if a.ref:
        result["encoder_ours_vs_ref"] = summary(stats_pair)
    refs = None
    if a.refjson and not a.chunks:
        refs = " ".join(u["ref"] for u in json.load(open(a.refjson)))
    for k in paths:
        text = detok(tokens[k], vocab)
        result["transcripts"][k] = text
        if refs:
            result["wer"][k] = wer(refs, text)
    result["wer_vs_torch_transcript"] = {
        k: wer(result["transcripts"]["torch"], result["transcripts"][k]) for k in paths if k != "torch"
    }
    result["token_identical_to_torch"] = {k: tokens[k] == tokens["torch"] for k in paths if k != "torch"}
    for k, p in paths.items():
        if k != "torch":
            ms = sorted(p.enc_ms)
            result.setdefault("encoder_ms_p50", {})[k] = ms[len(ms) // 2]
    if a.offline:
        hyp = model.transcribe([a.wav], target_lang=a.lang, batch_size=1, verbose=False)[0]
        text = hyp.text if hasattr(hyp, "text") else str(hyp)
        result["transcripts"]["nemo_offline"] = text
        if refs:
            result["wer"]["nemo_offline"] = wer(refs, text)
    # Gate (exit 1 on failure): our export must transcribe like PyTorch. The INT8-palettized encoder is
    # not bit-exact (cos_min can dip on single chunks), so gate on the transcript and the mean similarity.
    o = result["encoder_vs_torch"]["ours"]
    ok = result["wer_vs_torch_transcript"]["ours"] <= a.max_wer and o["cos_mean"] >= a.min_cos
    result["pass"] = ok
    print(json.dumps(result, indent=2, ensure_ascii=False))
    if a.json_out:
        json.dump(result, open(a.json_out, "w"), indent=2, ensure_ascii=False)
    print(
        f"{'PASS' if ok else 'FAIL'}: WER vs PyTorch {result['wer_vs_torch_transcript']['ours']:.3f} "
        f"(max {a.max_wer}), encoder cos_mean {o['cos_mean']:.4f} (min {a.min_cos})"
    )
    sys.exit(0 if ok else 1)
    if a.json_out:
        with open(a.json_out, "w") as f:
            json.dump(result, f, indent=2, ensure_ascii=False)


if __name__ == "__main__":
    main()
