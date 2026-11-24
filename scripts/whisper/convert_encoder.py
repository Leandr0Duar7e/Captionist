"""KB-Whisper encoder → Core ML fp16 for whisper.cpp (D-50, research/20; user test 11-22).

whisper.cpp (built with WHISPER_COREML) loads `ggml-model-encoder.mlmodelc` next to the GGML model and
runs the encoder through Core ML (MLComputeUnitsAll). An fp16 ML program is eligible for the Neural
Engine; the October fp32 conversion of KB-small ran on the GPU. This moves the Swedish encoder (~0.54 s
per window on Metal) off the GPU.

No pickle at any step: whisper.cpp's convert-h5-to-coreml.py writes and reloads a torch .pt. Here the
official safetensors are read directly into a minimal Whisper encoder (openai/whisper AudioEncoder
layout), with a strict key check. I/O is exactly whisper.cpp's: input `logmel_data` [1, n_mels, 3000],
output `output` [1, 1500, d_model] (vendor/whisper.cpp/models/convert-whisper-to-coreml.py).

Usage (sandboxed, no network):
  bench/scripts/sandboxed.sh bench/.venv-nemo/bin/python -I scripts/whisper/convert_encoder.py \
      <hf dir with model.safetensors + config.json> <out .mlpackage> [--check]
"""

from __future__ import annotations

import json
import os
import sys

import numpy as np
import torch
import torch.nn.functional as F
from safetensors.torch import load_file
from torch import nn


def log(msg):
    print(f"[convert-encoder] {msg}", flush=True)


class Attention(nn.Module):
    def __init__(self, d: int, heads: int):
        super().__init__()
        self.heads = heads
        self.query = nn.Linear(d, d)
        self.key = nn.Linear(d, d, bias=False)
        self.value = nn.Linear(d, d)
        self.out = nn.Linear(d, d)

    def forward(self, x):
        b, t, d = x.shape
        h = self.heads
        scale = (d // h) ** -0.25
        q = self.query(x).view(b, t, h, -1).permute(0, 2, 1, 3) * scale
        k = self.key(x).view(b, t, h, -1).permute(0, 2, 3, 1) * scale
        v = self.value(x).view(b, t, h, -1).permute(0, 2, 1, 3)
        w = (q @ k).float().softmax(dim=-1).to(q.dtype)
        return self.out((w @ v).permute(0, 2, 1, 3).flatten(start_dim=2))


class Block(nn.Module):
    def __init__(self, d: int, heads: int):
        super().__init__()
        self.attn = Attention(d, heads)
        self.attn_ln = nn.LayerNorm(d)
        self.mlp = nn.Sequential(nn.Linear(d, 4 * d), nn.GELU(), nn.Linear(4 * d, d))
        self.mlp_ln = nn.LayerNorm(d)

    def forward(self, x):
        x = x + self.attn(self.attn_ln(x))
        return x + self.mlp(self.mlp_ln(x))


class Encoder(nn.Module):
    """openai/whisper AudioEncoder: conv1, conv2 (stride 2), GELU, positions, blocks, ln_post."""

    def __init__(self, n_mels: int, n_ctx: int, d: int, heads: int, layers: int):
        super().__init__()
        self.conv1 = nn.Conv1d(n_mels, d, kernel_size=3, padding=1)
        self.conv2 = nn.Conv1d(d, d, kernel_size=3, stride=2, padding=1)
        self.register_buffer("positional_embedding", torch.zeros(n_ctx, d))
        self.blocks = nn.ModuleList([Block(d, heads) for _ in range(layers)])
        self.ln_post = nn.LayerNorm(d)

    def forward(self, x):
        x = F.gelu(self.conv1(x))
        x = F.gelu(self.conv2(x))
        x = x.permute(0, 2, 1)
        x = x + self.positional_embedding
        for b in self.blocks:
            x = b(x)
        return self.ln_post(x)


def hf_to_ours(name: str) -> str:
    """Hugging Face Whisper encoder weight names → this module's names."""
    n = name.removeprefix("model.").removeprefix("encoder.")
    n = n.replace("embed_positions.weight", "positional_embedding").replace("layer_norm.", "ln_post.")
    n = n.replace("layers.", "blocks.")
    for a, b in (
        ("self_attn.q_proj", "attn.query"),
        ("self_attn.k_proj", "attn.key"),
        ("self_attn.v_proj", "attn.value"),
        ("self_attn.out_proj", "attn.out"),
        ("self_attn_ln_post.", "attn_ln."),
        ("final_ln_post.", "mlp_ln."),
        ("fc1", "mlp.0"),
        ("fc2", "mlp.2"),
    ):
        n = n.replace(a, b)
    return n


def load_encoder(src: str) -> tuple[Encoder, dict]:
    cfg = json.load(open(os.path.join(src, "config.json")))
    dims = dict(
        n_mels=int(cfg["num_mel_bins"]),
        n_ctx=int(cfg["max_source_positions"]),
        d=int(cfg["d_model"]),
        heads=int(cfg["encoder_attention_heads"]),
        layers=int(cfg["encoder_layers"]),
    )
    assert 1 <= dims["layers"] <= 64 and dims["n_ctx"] == 1500, dims
    model = Encoder(**dims).eval()
    tensors = load_file(os.path.join(src, "model.safetensors"))  # safetensors: no code, no pickle
    enc = {hf_to_ours(k): v.float() for k, v in tensors.items() if k.startswith(("model.encoder.", "encoder."))}
    missing, unexpected = model.load_state_dict(enc, strict=False)
    assert not missing and not unexpected, (missing[:5], unexpected[:5])  # strict: every weight accounted for
    log(f"encoder {dims}, {len(enc)} tensors")
    return model, dims


def main():
    src, out = sys.argv[1], sys.argv[2]
    model, dims = load_encoder(src)
    x = torch.randn(1, dims["n_mels"], 3000)
    with torch.no_grad():
        ref = model(x).numpy()
        traced = torch.jit.trace(model, x)
    import coremltools as ct

    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        # whisper.cpp passes and copies float32 (src/coreml/whisper-encoder.mm); with an fp16 program and a
        # macOS 15 target coremltools would otherwise make the I/O fp16 and whisper.cpp would read past it.
        inputs=[ct.TensorType(name="logmel_data", shape=(1, dims["n_mels"], 3000), dtype=np.float32)],
        outputs=[ct.TensorType(name="output", dtype=np.float32)],
        compute_units=ct.ComputeUnit.ALL,
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=ct.target.macOS15,
    )
    ml.user_defined_metadata["source"] = "https://huggingface.co/KBLab/kb-whisper-medium"
    ml.user_defined_metadata["source_revision"] = "0abe10b9d7f75d0902656e5c06c5c4d549604dc5"
    ml.user_defined_metadata["precision"] = "fp16 (LocalSoundSubtitles conversion, modified)"
    ml.save(out)
    spec = ml.get_spec().description
    io = [(f.name, f.type.multiArrayType.dataType) for f in list(spec.input) + list(spec.output)]
    assert all(t == ct.proto.FeatureTypes_pb2.ArrayFeatureType.FLOAT32 for _, t in io), io
    log(f"saved {out} (I/O float32, compute fp16)")
    if "--check" in sys.argv:
        # Numeric parity, fp16 Core ML (CPU+ANE) vs fp32 PyTorch on the same random log-mel.
        got = ct.models.MLModel(out, compute_units=ct.ComputeUnit.CPU_AND_NE).predict({"logmel_data": x.numpy()})[
            "output"
        ]
        cos = float(np.sum(ref * got) / (np.linalg.norm(ref) * np.linalg.norm(got)))
        log(f"parity: cosine {cos:.5f}, max abs diff {float(np.max(np.abs(ref - got))):.3f}")
        if cos < 0.999:
            log("FAIL: Core ML encoder output differs from PyTorch")
            sys.exit(1)


if __name__ == "__main__":
    main()
