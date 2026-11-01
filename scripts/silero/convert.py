"""Convert the official Silero VAD v6.2.3 (16 kHz branch) to a Core ML mlprogram.

Weights come only from the official `silero_vad.jit` shipped in the PyPI package
`silero-vad==6.2.3` (identical to github.com/snakers4/silero-vad tag v6.2.3).
The 16 kHz submodule (`_model`, a VADRNNJIT) is re-implemented here op-for-op in
plain torch, its state_dict is loaded from the JIT, the re-implementation is checked
against the JIT submodule, then traced and converted with coremltools.

Streaming I/O (one call per 512-sample chunk):
  audio     [1, 576] fp32   64 context samples (tail of the previous 576-sample input,
                            zeros at stream start) + 512 new samples
  state_in  [2, 1, 128] fp32  LSTM (h, c); zeros at stream start. (Named `state_in`, not
                            `state`: "state" is a reserved MIL keyword and coremltools
                            refuses it as an mlprogram feature name.)
  -> prob      [1, 1] fp32   speech probability of the 512-sample chunk
  -> state_out [2, 1, 128] fp32
"""

import argparse
import hashlib
import json
import os
import struct
import sys

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

SILERO_VERSION = "6.2.3"
UPSTREAM_COMMIT = "5cd7945676eb32225748052e2e6a0580e4686a08"  # tag v6.2.3
JIT_SHA256 = "e1122837f4154c511485fe0b9c64455f7b929c96fbb8d79fbdb336383ebd3720"
SAFETENSORS_SHA256 = "c59271c284ae9c8335d795d60e0bfdb71aaaceec578d9bd9ffc1b8153c319ea1"

SR = 16000
CHUNK = 512
CONTEXT = 64
N_FFT = 256
HOP = 128
CUTOFF = N_FFT // 2 + 1  # 129
HIDDEN = 128


class SileroVAD16k(nn.Module):
    """Op-for-op mirror of silero_vad.jit `_model` (VADRNNJIT) forward, 16 kHz only."""

    def __init__(self):
        super().__init__()
        self.register_buffer("stft_basis", torch.zeros(2 * CUTOFF, 1, N_FFT))
        self.conv0 = nn.Conv1d(129, 128, 3, stride=1, padding=1)
        self.conv1 = nn.Conv1d(128, 64, 3, stride=2, padding=1)
        self.conv2 = nn.Conv1d(64, 64, 3, stride=2, padding=1)
        self.conv3 = nn.Conv1d(64, 128, 3, stride=1, padding=1)
        self.w_ih = nn.Parameter(torch.zeros(4 * HIDDEN, HIDDEN))
        self.w_hh = nn.Parameter(torch.zeros(4 * HIDDEN, HIDDEN))
        self.b_ih = nn.Parameter(torch.zeros(4 * HIDDEN))
        self.b_hh = nn.Parameter(torch.zeros(4 * HIDDEN))
        self.out_conv = nn.Conv1d(128, 1, 1)

    def load_from_jit(self, jit_model):
        sd = jit_model.state_dict()
        m = {
            "stft_basis": "stft.forward_basis_buffer",
            "conv0.weight": "encoder.0.reparam_conv.weight",
            "conv0.bias": "encoder.0.reparam_conv.bias",
            "conv1.weight": "encoder.1.reparam_conv.weight",
            "conv1.bias": "encoder.1.reparam_conv.bias",
            "conv2.weight": "encoder.2.reparam_conv.weight",
            "conv2.bias": "encoder.2.reparam_conv.bias",
            "conv3.weight": "encoder.3.reparam_conv.weight",
            "conv3.bias": "encoder.3.reparam_conv.bias",
            "w_ih": "decoder.rnn.weight_ih",
            "w_hh": "decoder.rnn.weight_hh",
            "b_ih": "decoder.rnn.bias_ih",
            "b_hh": "decoder.rnn.bias_hh",
            "out_conv.weight": "decoder.decoder.2.weight",
            "out_conv.bias": "decoder.decoder.2.bias",
        }
        assert set(sd.keys()) == set(m.values()), sorted(sd.keys())
        self.load_state_dict({k: sd[v].detach().clone().float() for k, v in m.items()}, strict=True)
        return m

    def forward(self, audio, state):
        # STFT magnitude: reflect-pad 64 on the right, conv with the fixed Fourier basis.
        x = F.pad(audio, (0, CONTEXT), mode="reflect").unsqueeze(1)  # [1,1,640]
        x = F.conv1d(x, self.stft_basis, None, stride=HOP)  # [1,258,4]
        re, im = x[:, :CUTOFF, :], x[:, CUTOFF:, :]
        x = torch.sqrt(re * re + im * im)  # [1,129,4]
        # Encoder (reparam convs + ReLU; SE is Identity in the JIT)
        x = F.relu(self.conv0(x))
        x = F.relu(self.conv1(x))
        x = F.relu(self.conv2(x))
        x = F.relu(self.conv3(x))  # [1,128,1]
        x = x.squeeze(-1)  # [1,128]
        # LSTMCell (torch gate order i, f, g, o)
        h0, c0 = state[0], state[1]
        gates = x @ self.w_ih.t() + self.b_ih + h0 @ self.w_hh.t() + self.b_hh
        i, f, g, o = torch.split(gates, HIDDEN, dim=1)
        c = torch.sigmoid(f) * c0 + torch.sigmoid(i) * torch.tanh(g)
        h = torch.sigmoid(o) * torch.tanh(c)
        state_out = torch.stack([h, c])  # [2,1,128]
        # Decoder: (Dropout) ReLU -> 1x1 conv -> sigmoid -> mean over time (T=1)
        y = torch.sigmoid(self.out_conv(F.relu(h.unsqueeze(-1))))  # [1,1,1]
        prob = y.squeeze(1).mean(dim=1, keepdim=True)  # [1,1]
        return prob, state_out


def sha256(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for b in iter(lambda: f.read(1 << 20), b""):
            h.update(b)
    return h.hexdigest()


def read_safetensors(path):
    """Minimal safetensors reader (avoids an extra dependency)."""
    with open(path, "rb") as f:
        n = struct.unpack("<Q", f.read(8))[0]
        header = json.loads(f.read(n))
        data = f.read()
    out = {}
    for k, v in header.items():
        if k == "__metadata__":
            continue
        assert v["dtype"] in ("F32",), v["dtype"]
        s, e = v["data_offsets"]
        out[k] = np.frombuffer(data[s:e], dtype="<f4").reshape(v["shape"])
    return out


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--out-dir", required=True, help="folder for silero_vad.mlpackage + config.json")
    args = ap.parse_args()

    import coremltools as ct
    import silero_vad
    from silero_vad import load_silero_vad

    assert silero_vad.__version__ == SILERO_VERSION, silero_vad.__version__
    data_dir = os.path.join(os.path.dirname(silero_vad.__file__), "data")
    jit_path = os.path.join(data_dir, "silero_vad.jit")
    st_path = os.path.join(data_dir, "silero_vad_16k.safetensors")
    assert sha256(jit_path) == JIT_SHA256, "silero_vad.jit does not match the official v6.2.3 file"
    print(f"official silero_vad.jit sha256 OK ({JIT_SHA256[:12]}...)")

    torch.manual_seed(0)
    jit = load_silero_vad()  # official wrapper (8k + 16k)
    jit16 = jit._model  # 16 kHz VADRNNJIT
    model = SileroVAD16k().eval()
    model.load_from_jit(jit16)

    # Informational: compare with the 16k safetensors (tinygrad names) shipped in the same release.
    # In v6.2.3 these weights DIFFER from the JIT/ONNX ones (the safetensors file is not the
    # checkpoint the JIT/ONNX were exported from), so we do not use it; the JIT is the reference
    # the official get_speech_timestamps()/VADIterator use, and validate.py confirms JIT == ONNX.
    assert sha256(st_path) == SAFETENSORS_SHA256, "silero_vad_16k.safetensors mismatch"
    st = read_safetensors(st_path)
    st_names = {
        "stft_basis": "stft_conv.weight",
        "w_ih": "lstm_cell.weight_ih",
        "w_hh": "lstm_cell.weight_hh",
        "b_ih": "lstm_cell.bias_ih",
        "b_hh": "lstm_cell.bias_hh",
        "out_conv.weight": "final_conv.weight",
        "out_conv.bias": "final_conv.bias",
    }
    for i in range(4):
        for t in ("weight", "bias"):
            st_names[f"conv{i}.{t}"] = f"conv{i + 1}.{t}"
    assert set(st_names.values()) == set(st.keys())
    ours = model.state_dict()
    worst = max(float(np.abs(st[v] - ours[k].numpy()).max()) for k, v in st_names.items())
    print(
        f"(info) JIT weights vs silero_vad_16k.safetensors: {len(st_names)} tensors, max abs diff {worst:g}"
        " -> safetensors is a different checkpoint; using the JIT weights"
    )

    # Re-implementation vs JIT submodule on random streaming input.
    with torch.no_grad():
        st_ref = torch.zeros(2, 1, HIDDEN)
        dp = ds = 0.0
        for _ in range(200):
            a = torch.randn(1, CHUNK + CONTEXT) * 0.1
            p_ref, s_ref = jit16(a, st_ref)
            p_our, s_our = model(a, st_ref)  # same input state, so errors don't compound
            dp = max(dp, float((p_ref - p_our).abs().max()))
            ds = max(ds, float(((s_ref - s_our).abs() / (1 + s_ref.abs())).max()))
            st_ref = s_ref
    print(f"torch re-impl vs JIT _model (200 random chunks): prob max abs diff {dp:.3g}, state max rel diff {ds:.3g}")
    assert dp < 1e-6 and ds < 1e-5

    ex_audio = torch.zeros(1, CHUNK + CONTEXT)
    ex_state = torch.zeros(2, 1, HIDDEN)
    traced = torch.jit.trace(model, (ex_audio, ex_state))

    mlmodel = ct.convert(
        traced,
        inputs=[
            ct.TensorType(name="audio", shape=(1, CHUNK + CONTEXT), dtype=np.float32),
            ct.TensorType(name="state_in", shape=(2, 1, HIDDEN), dtype=np.float32),
        ],
        outputs=[ct.TensorType(name="prob", dtype=np.float32), ct.TensorType(name="state_out", dtype=np.float32)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT32,
        compute_units=ct.ComputeUnit.CPU_ONLY,
        minimum_deployment_target=ct.target.macOS15,
    )
    mlmodel.short_description = (
        f"Silero VAD v{SILERO_VERSION} (16 kHz), converted by LocalSoundSubtitles from the official "
        f"snakers4 silero_vad.jit (commit {UPSTREAM_COMMIT[:7]}). One call per 512-sample chunk."
    )
    mlmodel.author = "snakers4/silero-vad (MIT); Core ML conversion: LocalSoundSubtitles"
    mlmodel.license = "MIT"
    mlmodel.version = SILERO_VERSION
    mlmodel.input_description["audio"] = (
        "[1,576] fp32 @16 kHz: 64 context samples (last 64 of the previous input; zeros at start) + 512 new samples"
    )
    mlmodel.input_description["state_in"] = "[2,1,128] fp32 LSTM (h,c); zeros at stream start, else previous state_out"
    mlmodel.output_description["prob"] = "[1,1] speech probability for the 512 new samples"
    mlmodel.output_description["state_out"] = "[2,1,128] new LSTM state, feed back as `state_in`"
    mlmodel.user_defined_metadata.update(
        {
            "silero_vad_version": SILERO_VERSION,
            "upstream_commit": UPSTREAM_COMMIT,
            "source_jit_sha256": JIT_SHA256,
            "sample_rate": str(SR),
            "chunk_samples": str(CHUNK),
            "context_samples": str(CONTEXT),
        }
    )
    # Reproducible output: drop the conversion date (the run script also sets PYTHONHASHSEED=0
    # so protobuf map ordering is stable).
    ud = mlmodel.user_defined_metadata
    if "com.github.apple.coremltools.conversion_date" in ud:
        del ud["com.github.apple.coremltools.conversion_date"]

    os.makedirs(args.out_dir, exist_ok=True)
    pkg = os.path.join(args.out_dir, "silero_vad.mlpackage")
    if os.path.exists(pkg):
        import shutil

        shutil.rmtree(pkg)
    mlmodel.save(pkg)

    # Quick self-check of the saved package.
    m2 = ct.models.MLModel(pkg, compute_units=ct.ComputeUnit.CPU_ONLY)
    with torch.no_grad():
        a = torch.randn(1, CHUNK + CONTEXT) * 0.1
        s = torch.randn(2, 1, HIDDEN) * 0.1
        p_ref, s_ref = jit16(a, s)
    o = m2.predict({"audio": a.numpy(), "state_in": s.numpy()})
    d = max(np.abs(o["prob"] - p_ref.numpy()).max(), np.abs(o["state_out"] - s_ref.numpy()).max())
    print(f"saved {pkg}; Core ML vs JIT on a random chunk: max abs diff {d:.3g}")
    print("outputs:", {k: (v.shape, v.dtype) for k, v in o.items()})

    config = {
        "model": "silero_vad.mlmodelc",
        "silero_vad_version": SILERO_VERSION,
        "pypi": f"silero-vad=={SILERO_VERSION}",
        "upstream_repo": "https://github.com/snakers4/silero-vad",
        "upstream_tag": f"v{SILERO_VERSION}",
        "upstream_commit": UPSTREAM_COMMIT,
        "source_file": "src/silero_vad/data/silero_vad.jit (16 kHz submodule `_model`)",
        "source_sha256": JIT_SHA256,
        "license": "MIT",
        "converted_with": {"torch": torch.__version__, "coremltools": ct.__version__, "python": sys.version.split()[0]},
        "sample_rate": SR,
        "chunk_samples": CHUNK,
        "context_samples": CONTEXT,
        "input_samples": CHUNK + CONTEXT,
        "inputs": {
            "audio": {"shape": [1, CHUNK + CONTEXT], "dtype": "float32"},
            "state_in": {"shape": [2, 1, HIDDEN], "dtype": "float32"},
        },
        "outputs": {
            "prob": {"shape": [1, 1], "dtype": "float32"},
            "state_out": {"shape": [2, 1, HIDDEN], "dtype": "float32"},
        },
        "compute_units": "cpuOnly",
        "thresholds": {
            "threshold": 0.5,
            "neg_threshold": 0.35,
            "min_speech_ms": 250,
            "min_silence_ms": 100,
            "speech_pad_ms": 30,
        },
    }
    with open(os.path.join(args.out_dir, "config.json"), "w") as f:
        json.dump(config, f, indent=2)
        f.write("\n")


if __name__ == "__main__":
    main()
