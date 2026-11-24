"""Convert nvidia/nemotron-labs-unified-asr-0.6b (offline mode) to Core ML (research/20 WP3).

The official checkpoint is a .nemo (pickle). Its weights are unpickled ONLY inside the network-less Docker
image (scripts/nemotron/docker/export_safetensors.py), which writes model.safetensors. Nothing else the
container writes is trusted (a malicious pickle controls it): the config and tokenizer files are read here
straight from the sha256-pinned .nemo tar (NVIDIA's own files; model_weights.ckpt is never touched), the
config's `_target_` classes are checked against an allowlist, and only then is the model built and the
safetensors loaded (strict key check).

I/O contract (offline, one fixed 15 s window):
  encoder: mel [1,128,1501] f32 (raw log-mel, NOT normalized), mel_length [1] i32, language_mask [1,128] f32
        -> encoded_output [1,188,1024] f16, encoded_length [1] i32
     (per-feature normalization over the valid frames happens in-graph, as NeMo's preprocessor does)
  decoder / joint: same as scripts/nemotron/common.py (prediction network, log-softmax joint)

Usage (sandboxed, no network):
  bench/scripts/sandboxed.sh bench/.venv-nemo/bin/python -I scripts/nemotron/convert_unified.py \
      <export dir> <out dir> --nemo <pinned .nemo> [--validate wav] [--compile]
"""

from __future__ import annotations

import json
import os
import subprocess
import sys

import numpy as np
import torch

HF_REPO = "nvidia/nemotron-labs-unified-asr-0.6b"
REVISION = "023ce907267a09a308a5cb69239447cb3d0c1597"
WINDOW_S = 15.0
MEL_FRAMES = 1501  # 1 + 15 s * 100 frames/s
ENC_FRAMES = 188


class DecoderStep(torch.nn.Module):
    """One RNN-T prediction-network step (embedding + 2-layer LSTM)."""

    def __init__(self, model):
        super().__init__()
        self.decoder = model.decoder

    def forward(self, token, h, c):
        g, (h_out, c_out) = self.decoder.predict(y=token.to(torch.int64), state=[h, c], add_sos=False, batch_size=1)
        return g, h_out, c_out


class JointStep(torch.nn.Module):
    """Single (t, u) joint evaluation, log-softmax output like NeMo's CPU inference path."""

    def __init__(self, model):
        super().__init__()
        self.joint = model.joint

    def forward(self, encoder_output, decoder_output):
        f = self.joint.enc(encoder_output).unsqueeze(2)  # [1,1,1,640]
        g = self.joint.pred(decoder_output).unsqueeze(1)  # [1,1,1,640]
        logits = self.joint.joint_net(f + g)  # ReLU, Dropout(eval), Linear -> [1,1,1,13088]
        return torch.log_softmax(logits, dim=-1).squeeze(2)


def language_mask(slot: int, num_prompts: int = 128):
    m = torch.zeros(1, num_prompts)
    m[0, slot] = 1.0
    return m


def log(msg):
    print(f"[convert-unified] {msg}", flush=True)


# Every class the official config instantiates (rev 023ce907). Anything else is refused.
ALLOWED_TARGETS = {
    "nemo.collections.asr.modules.AudioToMelSpectrogramPreprocessor",
    "nemo.collections.asr.modules.ConformerEncoder",
    "nemo.collections.asr.modules.RNNTDecoder",
    "nemo.collections.asr.modules.RNNTJoint",
    "nemo.collections.asr.modules.SpectrogramAugmentation",
    # top-level `target`: the model class itself (the class this script builds)
    "nemo.collections.asr.models.rnnt_bpe_models_prompt.EncDecRNNTBPEModelWithPrompt",
}
TRUSTED_SUFFIXES = ("model_config.yaml", "_tokenizer.model", "_tokenizer.vocab", "_vocab.txt")


def extract_trusted(nemo_path: str, dest: str):
    """Config + tokenizer files straight from the pinned .nemo tar (never model_weights.ckpt)."""
    import tarfile

    with tarfile.open(nemo_path) as t:
        for m in t.getmembers():
            name = os.path.basename(m.name)
            if m.isfile() and name.endswith(TRUSTED_SUFFIXES) and ".." not in m.name and "/" not in m.name.lstrip("./"):
                t.extract(m, dest, filter="data")
    names = os.listdir(dest)
    for suffix in TRUSTED_SUFFIXES:
        assert sum(n.endswith(suffix) for n in names) == 1, (suffix, names)


def check_config(node, path="cfg"):
    """Refuse anything in the config that could run code when NeMo/hydra instantiates it."""
    if isinstance(node, dict):
        for k, v in node.items():
            # NeMo's from_config_dict also instantiates the legacy {cls|target: "a.b.C", params: {...}} form.
            if k in ("_target_", "cls", "target"):
                assert v in ALLOWED_TARGETS, f"{path}.{k} = {v!r} not allowed"
            assert k not in ("_args_", "_partial_", "_call_", "_recursive_", "_convert_"), f"{path}.{k} not allowed"
            check_config(v, f"{path}.{k}")
    elif isinstance(node, list):
        for i, v in enumerate(node):
            check_config(v, f"{path}[{i}]")
    elif isinstance(node, str):
        assert "${" not in node, f"{path}: interpolation not allowed"


def load_model(export_dir: str, trusted_dir: str):
    from nemo.collections.asr.models.rnnt_bpe_models_prompt import EncDecRNNTBPEModelWithPrompt
    from omegaconf import OmegaConf, open_dict
    from safetensors.torch import load_file

    cfg = OmegaConf.load(os.path.join(trusted_dir, "model_config.yaml"))
    check_config(OmegaConf.to_container(cfg, resolve=False))
    files = os.listdir(trusted_dir)

    def local(suffix):
        return os.path.join(trusted_dir, next(f for f in files if f.endswith(suffix)))

    with open_dict(cfg):
        cfg.tokenizer.model_path = local("_tokenizer.model")
        cfg.tokenizer.vocab_path = local("_vocab.txt")
        cfg.tokenizer.spe_tokenizer_vocab = local("_tokenizer.vocab")
        cfg.train_ds = None
        cfg.validation_ds = None
        cfg.test_ds = None
    model = EncDecRNNTBPEModelWithPrompt(cfg=cfg)
    missing, unexpected = model.load_state_dict(load_file(os.path.join(export_dir, "model.safetensors")), strict=False)
    assert not unexpected and all("loss" in k or "wer" in k for k in missing), (missing, unexpected)
    model.eval()
    model.preprocessor.featurizer.dither = 0.0
    model.preprocessor.featurizer.pad_to = 0
    assert all(v == -1 for v in model.encoder.att_context_size), model.encoder.att_context_size  # offline: full context
    return model


class EncoderOffline(torch.nn.Module):
    """Per-feature normalization + full-context Conformer encoder + language prompt kernel."""

    def __init__(self, model):
        super().__init__()
        self.encoder = model.encoder
        self.prompt_kernel = model.prompt_kernel

    def forward(self, mel, mel_length, language_mask):
        n = mel_length.to(torch.float32)  # [1]
        valid = (torch.arange(mel.shape[2]).unsqueeze(0) < mel_length.unsqueeze(1)).to(mel.dtype)  # [1,T]
        m = valid.unsqueeze(1)  # [1,1,T]
        mean = (mel * m).sum(dim=2, keepdim=True) / n.view(1, 1, 1)
        var = (((mel - mean) * m) ** 2).sum(dim=2, keepdim=True) / (n.view(1, 1, 1) - 1.0)
        x = (mel - mean) / (torch.sqrt(var) + 1e-5) * m  # NeMo normalize_batch(per_feature); pad stays 0
        enc, enc_len = self.encoder(audio_signal=x, length=mel_length.to(torch.int64))
        enc = enc.transpose(1, 2)  # [1,T,1024]
        prompt = language_mask.unsqueeze(1).expand(-1, enc.shape[1], -1)
        return self.prompt_kernel(torch.cat([enc, prompt], dim=-1)), enc_len.to(torch.int32)


def raw_mel(model, audio: np.ndarray):
    """NeMo's featurizer without normalization: [1,128,T] log-mel (what the Swift side computes)."""
    fz = model.preprocessor.featurizer
    saved = fz.normalize
    fz.normalize = None
    try:
        sig = torch.tensor(audio, dtype=torch.float32).unsqueeze(0)
        mel, mel_len = fz(sig, torch.tensor([len(audio)]))
    finally:
        fz.normalize = saved
    return mel, mel_len


def convert(model, out_dir):
    import coremltools as ct

    target = ct.target.macOS15
    f32, f16, i32 = np.float32, np.float16, np.int32
    enc = EncoderOffline(model).eval()
    ex = (torch.randn(1, 128, MEL_FRAMES), torch.tensor([MEL_FRAMES], dtype=torch.int32), language_mask(13))
    with torch.no_grad():
        traced = torch.jit.trace(enc, ex, strict=False, check_trace=False)
    log("converting encoder")
    ml = ct.convert(
        traced,
        convert_to="mlprogram",
        inputs=[
            ct.TensorType(name="mel", shape=(1, 128, MEL_FRAMES), dtype=f32),
            ct.TensorType(name="mel_length", shape=(1,), dtype=i32),
            ct.TensorType(name="language_mask", shape=(1, 128), dtype=f32),
        ],
        outputs=[ct.TensorType(name="encoded_output", dtype=f16), ct.TensorType(name="encoded_length", dtype=i32)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=target,
        compute_units=ct.ComputeUnit.ALL,
    )
    ml.user_defined_metadata["source"] = f"https://huggingface.co/{HF_REPO}"
    ml.user_defined_metadata["source_revision"] = REVISION
    ml.user_defined_metadata["mode"] = "offline, 15 s window, per-feature normalization in-graph"
    ml.save(os.path.join(out_dir, "encoder.mlpackage"))

    blank = int(model.decoder.blank_idx)
    L, H = int(model.decoder.pred_rnn_layers), int(model.decoder.pred_hidden)
    with torch.no_grad():
        td = torch.jit.trace(
            DecoderStep(model).eval(),
            (torch.tensor([[blank]], dtype=torch.int32), torch.zeros(L, 1, H), torch.zeros(L, 1, H)),
            strict=False,
        )
        tj = torch.jit.trace(JointStep(model).eval(), (torch.randn(1, 1, 1024), torch.randn(1, 1, H)), strict=False)
    log("converting decoder + joint")
    md = ct.convert(
        td,
        convert_to="mlprogram",
        inputs=[
            ct.TensorType(name="token", shape=(1, 1), dtype=i32),
            ct.TensorType(name="h", shape=(L, 1, H), dtype=f16),
            ct.TensorType(name="c", shape=(L, 1, H), dtype=f16),
        ],
        outputs=[ct.TensorType(name=n, dtype=f16) for n in ("decoder_output", "h_out", "c_out")],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=target,
    )
    md.save(os.path.join(out_dir, "decoder.mlpackage"))
    mj = ct.convert(
        tj,
        convert_to="mlprogram",
        inputs=[
            ct.TensorType(name="encoder_output", shape=(1, 1, 1024), dtype=f16),
            ct.TensorType(name="decoder_output", shape=(1, 1, H), dtype=f16),
        ],
        outputs=[ct.TensorType(name="logits", dtype=f16)],
        compute_precision=ct.precision.FLOAT16,
        minimum_deployment_target=target,
    )
    mj.save(os.path.join(out_dir, "joint.mlpackage"))


def write_sidecars(model, out_dir):
    cfg, pp = model.cfg, model.cfg.preprocessor
    sr = int(pp.sample_rate)
    vocab_size = int(model.tokenizer.vocab_size)
    blank = int(model.decoder.blank_idx)
    assert blank == vocab_size
    config = {
        "modelName": HF_REPO.split("/")[1],
        "mode": "offline-window",
        "windowSeconds": WINDOW_S,
        "melFrames": MEL_FRAMES,
        "encoderFrames": ENC_FRAMES,
        "frameSeconds": 0.08,
        "numMelBins": int(pp.features),
        "sampleRate": sr,
        "nFFT": int(pp.n_fft),
        "hopLength": int(round(pp.window_stride * sr)),
        "winLength": int(round(pp.window_size * sr)),
        "preEmphasis": float(model.preprocessor.featurizer.preemph),
        "normalize": "per_feature (in the encoder graph)",
        "decoderHidden": int(model.decoder.pred_hidden),
        "decoderLayers": int(model.decoder.pred_rnn_layers),
        "vocabSize": vocab_size,
        "blankTokenId": blank,
        "numPrompts": int(cfg.model_defaults.num_prompts),
        "source": {"repo": HF_REPO, "revision": REVISION},
    }
    json.dump(config, open(os.path.join(out_dir, "config.json"), "w"), indent=2)
    prompts = {str(k): int(v) for k, v in cfg.model_defaults.prompt_dictionary.items()}
    json.dump(
        {"numPrompts": config["numPrompts"], "promptDictionary": prompts, "autoSlot": prompts.get("auto")},
        open(os.path.join(out_dir, "languages.json"), "w"),
        indent=2,
        ensure_ascii=False,
    )
    sp = model.tokenizer.tokenizer
    json.dump(
        {str(i): sp.id_to_piece(i) for i in range(vocab_size)},
        open(os.path.join(out_dir, "vocab.json"), "w"),
        indent=2,
        ensure_ascii=False,
    )


def greedy(enc_out, enc_len, dec, joint, blank, max_symbols=10):
    """RNN-T greedy decode; dec/joint are callables (torch or Core ML)."""
    tokens, frames = [], []
    tok = blank
    g, h, c = dec(tok, None, None)
    for t in range(int(enc_len)):
        f = enc_out[:, t : t + 1, :]
        for _ in range(max_symbols):
            k = int(np.argmax(joint(f, g)))
            if k == blank:
                break
            tokens.append(k)
            frames.append(t)
            g, h, c = dec(k, h, c)
    return tokens, frames


def validate(model, out_dir, wav):
    import coremltools as ct
    import soundfile as sf

    audio, sr = sf.read(wav, dtype="float32")
    assert sr == 16000
    audio = audio[: int(WINDOW_S * sr)]
    mel, mel_len = raw_mel(model, audio)
    pad = torch.zeros(1, 128, MEL_FRAMES)
    pad[:, :, : mel.shape[2]] = mel[:, :, :MEL_FRAMES]
    mask = language_mask(13)  # pt-PT
    blank = int(model.decoder.blank_idx)
    with torch.no_grad():
        e_t, l_t = EncoderOffline(model)(pad, mel_len.to(torch.int32), mask)
        dstep, jstep = DecoderStep(model), JointStep(model)

        def tdec(tok, h, c):
            if h is None:
                h = c = torch.zeros(int(model.decoder.pred_rnn_layers), 1, int(model.decoder.pred_hidden))
            return dstep(torch.tensor([[tok]], dtype=torch.int32), h, c)

        tok_t, _ = greedy(e_t, l_t[0], tdec, lambda f, g: jstep(f, g).numpy(), blank)
    cu = ct.ComputeUnit.CPU_AND_NE
    me = ct.models.MLModel(os.path.join(out_dir, "encoder.mlpackage"), compute_units=cu)
    md = ct.models.MLModel(os.path.join(out_dir, "decoder.mlpackage"), compute_units=cu)
    mj = ct.models.MLModel(os.path.join(out_dir, "joint.mlpackage"), compute_units=cu)
    r = me.predict({"mel": pad.numpy(), "mel_length": mel_len.numpy().astype(np.int32), "language_mask": mask.numpy()})
    L, H = int(model.decoder.pred_rnn_layers), int(model.decoder.pred_hidden)

    def cdec(tok, h, c):
        if h is None:
            h = c = np.zeros((L, 1, H), np.float16)
        o = md.predict({"token": np.array([[tok]], np.int32), "h": h, "c": c})
        return o["decoder_output"], o["h_out"], o["c_out"]

    tok_c, _ = greedy(
        r["encoded_output"],
        r["encoded_length"][0],
        cdec,
        lambda f, g: mj.predict({"encoder_output": np.asarray(f, np.float16), "decoder_output": g})["logits"],
        blank,
    )
    text_t = model.tokenizer.ids_to_text(tok_t)
    text_c = model.tokenizer.ids_to_text(tok_c)
    log(f"torch : {text_t}")
    log(f"coreml: {text_c}")
    same = sum(a == b for a, b in zip(tok_t, tok_c, strict=False)) / max(len(tok_t), 1)
    log(f"token agreement {100 * same:.1f}% ({len(tok_t)} vs {len(tok_c)} tokens)")
    return text_t, text_c


def main():
    import tempfile

    export_dir, out_dir = sys.argv[1], sys.argv[2]
    nemo = sys.argv[sys.argv.index("--nemo") + 1]
    os.makedirs(out_dir, exist_ok=True)
    trusted = tempfile.mkdtemp(prefix="nemounified-trusted-")
    extract_trusted(nemo, trusted)
    model = load_model(export_dir, trusted)
    log(f"loaded {type(model).__name__} from safetensors")
    if "--skip-convert" not in sys.argv:
        convert(model, out_dir)
        write_sidecars(model, out_dir)
    if "--validate" in sys.argv:
        text_t, text_c = validate(model, out_dir, sys.argv[sys.argv.index("--validate") + 1])
        if text_t != text_c or not text_t.strip():
            log("FAIL: Core ML transcript differs from PyTorch")
            sys.exit(1)
    if "--compile" in sys.argv:
        for name in ("encoder", "decoder", "joint"):
            subprocess.run(
                ["xcrun", "coremlc", "compile", os.path.join(out_dir, f"{name}.mlpackage"), out_dir], check=True
            )
        log("compiled .mlmodelc")


if __name__ == "__main__":
    main()
