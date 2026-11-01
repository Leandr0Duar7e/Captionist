#!/usr/bin/env python3
"""Convert the official nvidia/nemotron-3.5-asr-streaming-0.6b .nemo to Core ML (320 ms streaming).

Writes encoder/decoder/joint .mlpackage into --work and config.json, languages.json,
vocab.json, tokenizer.model into --out. Compiling to .mlmodelc is done by
scripts/convert-nemotron.sh with `xcrun coremlc compile`.

Usage: convert.py --nemo <file.nemo> --out <model dir> --work <mlpackage dir> [--hf-revision SHA]
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import tarfile
import time

import coremltools as ct
import coremltools.optimize.coreml as cto
import numpy as np
import torch

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from common import (  # noqa: E402
    ATT_CONTEXT,
    MEL_FRAMES,
    PRE_CACHE,
    DecoderStep,
    EncoderStep,
    JointStep,
    initial_encoder_state,
    language_mask,
    load_model,
)

HF_REPO = "nvidia/nemotron-3.5-asr-streaming-0.6b"
TARGET = ct.target.macOS15  # same MIL opset as iOS18 (`main<ios18>`), like the reference


def log(msg):
    print(f"[convert {time.strftime('%H:%M:%S')}] {msg}", flush=True)


def tt(name, shape, dtype):
    return ct.TensorType(name=name, shape=shape, dtype=dtype)


def out(name, dtype):
    return ct.TensorType(name=name, dtype=dtype)


def set_meta(mlmodel, what, revision):
    mlmodel.author = "LocalSoundSubtitles self-conversion (scripts/convert-nemotron.sh)"
    mlmodel.license = "OpenMDW-1.1 (upstream NVIDIA model license)"
    mlmodel.short_description = (
        f"{HF_REPO}@{revision} {what}, cache-aware streaming att_context_size={ATT_CONTEXT} (320 ms chunks)"
    )
    mlmodel.user_defined_metadata["source"] = f"https://huggingface.co/{HF_REPO}"
    mlmodel.user_defined_metadata["source_revision"] = revision
    mlmodel.user_defined_metadata["att_context_size"] = json.dumps(ATT_CONTEXT)


def convert_encoder(model, revision):
    wrapper = EncoderStep(model).eval()
    pre, cc, ct_, cl = initial_encoder_state(model)
    torch.manual_seed(0)
    ex = (
        torch.randn(1, 128, MEL_FRAMES),
        torch.tensor([MEL_FRAMES], dtype=torch.int32),
        pre,
        cc,
        ct_,
        cl,
        language_mask(0),
    )
    with torch.no_grad():
        traced = torch.jit.trace(wrapper, ex, strict=False, check_trace=False)
    f32, i32, f16 = np.float32, np.int32, np.float16
    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[
            tt("audio_signal", (1, 128, MEL_FRAMES), f32),
            tt("audio_length", (1,), i32),
            tt("pre_cache", (1, 128, PRE_CACHE), f32),
            tt("cache_last_channel", tuple(cc.shape), f32),
            tt("cache_last_time", tuple(ct_.shape), f32),
            tt("cache_last_channel_len", (1,), i32),
            tt("language_mask", (1, 128), f32),
        ],
        outputs=[
            out("encoded_output", f16),
            out("encoded_length", i32),
            out("new_pre_cache", f16),
            out("new_cache_last_channel", f16),
            out("new_cache_last_time", f16),
            out("new_cache_last_channel_len", i32),
        ],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=TARGET,
        compute_units=ct.ComputeUnit.ALL,
    )
    log("palettizing encoder weights to 8-bit per-tensor k-means LUT")
    cfg = cto.OptimizationConfig(
        global_config=cto.OpPalettizerConfig(
            mode="kmeans", nbits=8, granularity="per_tensor", weight_threshold=2048, num_kmeans_workers=8
        )
    )
    ml = cto.palettize_weights(ml, cfg)
    set_meta(ml, "encoder (INT8-palettized)", revision)
    return ml


def convert_decoder(model, revision):
    wrapper = DecoderStep(model).eval()
    blank = int(model.decoder.blank_idx)
    L, H = int(model.decoder.pred_rnn_layers), int(model.decoder.pred_hidden)
    ex = (torch.tensor([[blank]], dtype=torch.int32), torch.zeros(L, 1, H), torch.zeros(L, 1, H))
    with torch.no_grad():
        traced = torch.jit.trace(wrapper, ex, strict=False)
    f16 = np.float16
    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[tt("token", (1, 1), np.int32), tt("h", (L, 1, H), f16), tt("c", (L, 1, H), f16)],
        outputs=[out("decoder_output", f16), out("h_out", f16), out("c_out", f16)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=TARGET,
        compute_units=ct.ComputeUnit.ALL,
    )
    set_meta(ml, "RNN-T prediction network", revision)
    return ml


def convert_joint(model, revision):
    wrapper = JointStep(model).eval()
    ex = (torch.randn(1, 1, 1024), torch.randn(1, 1, int(model.decoder.pred_hidden)))
    with torch.no_grad():
        traced = torch.jit.trace(wrapper, ex, strict=False)
    f16 = np.float16
    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[tt("encoder_output", (1, 1, 1024), f16), tt("decoder_output", (1, 1, ex[1].shape[2]), f16)],
        outputs=[out("logits", f16)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=TARGET,
        compute_units=ct.ComputeUnit.ALL,
    )
    set_meta(ml, "RNN-T joint (log-softmax)", revision)
    return ml


def write_sidecars(model, nemo_path, out_dir, revision):
    """config.json / languages.json / vocab.json / tokenizer.model, all from the official checkpoint."""
    cfg = model.cfg
    pp = cfg.preprocessor
    sr = int(pp.sample_rate)
    enc = model.encoder
    sc = enc.streaming_cfg
    blank = int(model.decoder.blank_idx)
    vocab_size = int(model.tokenizer.vocab_size)
    assert blank == vocab_size
    config = {
        "modelName": HF_REPO.split("/")[1],
        "numMelBins": int(pp.features),
        "sampleRate": sr,
        "nFFT": int(pp.n_fft),
        "hopLength": int(round(pp.window_stride * sr)),
        "winLength": int(round(pp.window_size * sr)),
        "preEmphasis": float(model.preprocessor.featurizer.preemph),
        "encoderHidden": int(cfg.model_defaults.enc_hidden),
        "encoderLayers": int(cfg.encoder.n_layers),
        "subsamplingFactor": int(cfg.encoder.subsampling_factor),
        "attentionLeftContext": int(ATT_CONTEXT[0]),
        "convCacheSize": int(cfg.encoder.conv_kernel_size) - 1,
        "decoderHidden": int(model.decoder.pred_hidden),
        "decoderLayers": int(model.decoder.pred_rnn_layers),
        "vocabSize": vocab_size,
        "blankTokenId": blank,
        "numPrompts": int(cfg.model_defaults.num_prompts),
        "streaming": {
            "chunkMs": sc.chunk_size[1] * 10,
            "chunkSize": sc.valid_out_len,
            "rightContext": int(ATT_CONTEXT[1]),
            "lookaheadMs": int(ATT_CONTEXT[1]) * int(cfg.encoder.subsampling_factor) * 10,
            "melFrames": sc.chunk_size[1],
            "preCacheSize": sc.pre_encode_cache_size[1],
            "outputFrames": sc.valid_out_len,
        },
        "source": {"repo": HF_REPO, "revision": revision, "attContextSize": ATT_CONTEXT},
    }
    with open(os.path.join(out_dir, "config.json"), "w") as f:
        json.dump(config, f, indent=2)
        f.write("\n")

    prompts = {str(k): int(v) for k, v in cfg.model_defaults.prompt_dictionary.items()}
    languages = {
        "numPrompts": int(cfg.model_defaults.num_prompts),
        "promptDictionary": prompts,
        "autoSlot": prompts["auto"],
    }
    with open(os.path.join(out_dir, "languages.json"), "w") as f:
        json.dump(languages, f, indent=2, ensure_ascii=False)
        f.write("\n")

    sp = model.tokenizer.tokenizer  # sentencepiece.SentencePieceProcessor
    vocab = {str(i): sp.id_to_piece(i) for i in range(vocab_size)}
    with open(os.path.join(out_dir, "vocab.json"), "w") as f:
        json.dump(vocab, f, indent=2, ensure_ascii=False)
        f.write("\n")

    with tarfile.open(nemo_path) as tar:
        member = next(m for m in tar.getmembers() if m.name.endswith("_tokenizer.model"))
        with tar.extractfile(member) as src, open(os.path.join(out_dir, "tokenizer.model"), "wb") as dst:
            shutil.copyfileobj(src, dst)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--nemo", required=True)
    ap.add_argument("--out", required=True, help="final model folder (sidecar json files)")
    ap.add_argument("--work", required=True, help="where to save the .mlpackage files")
    ap.add_argument("--hf-revision", default="unknown")
    ap.add_argument("--only", default="encoder,decoder,joint,sidecars")
    a = ap.parse_args()
    only = set(a.only.split(","))
    os.makedirs(a.out, exist_ok=True)
    os.makedirs(a.work, exist_ok=True)
    torch.set_grad_enabled(False)

    log(f"loading {a.nemo}")
    model = load_model(a.nemo)
    log(f"loaded {type(model).__name__}; streaming_cfg={model.encoder.streaming_cfg}")

    if "sidecars" in only:
        write_sidecars(model, a.nemo, a.out, a.hf_revision)
        log("wrote config.json, languages.json, vocab.json, tokenizer.model")
    for name, fn in (("decoder", convert_decoder), ("joint", convert_joint), ("encoder", convert_encoder)):
        if name not in only:
            continue
        log(f"converting {name}")
        ml = fn(model, a.hf_revision)
        path = os.path.join(a.work, f"{name}.mlpackage")
        if os.path.exists(path):
            shutil.rmtree(path)
        ml.save(path)
        log(f"saved {path}")


if __name__ == "__main__":
    main()
