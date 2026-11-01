"""Shared pieces for converting nvidia/nemotron-3.5-asr-streaming-0.6b to Core ML.

The three torch modules below define the I/O contract consumed by
bench/swift/AsrBench/Sources/asrbench/Nemo320.swift (and matched against the
aufklarer reference export):

  encoder: audio_signal [1,128,32] f32, audio_length [1] i32, pre_cache [1,128,9] f32,
           cache_last_channel [24,1,56,1024] f32, cache_last_time [24,1,1024,8] f32,
           cache_last_channel_len [1] i32, language_mask [1,128] f32 (one-hot)
        -> encoded_output [1,4,1024], encoded_length [1] i32, new_pre_cache [1,128,9],
           new_cache_last_channel, new_cache_last_time, new_cache_last_channel_len [1] i32
  decoder: token [1,1] i32, h [2,1,640], c [2,1,640] -> decoder_output [1,1,640], h_out, c_out
  joint:   encoder_output [1,1,1024], decoder_output [1,1,640] -> logits [1,1,13088] (log-softmax)
"""

from __future__ import annotations

import torch

ATT_CONTEXT = [56, 3]  # 320 ms chunks: 4 encoder frames (1 + 3 look-ahead) of 80 ms
MEL_FRAMES = 32  # 10 ms mel frames per 320 ms chunk
PRE_CACHE = 9  # mel frames carried over from the previous chunk (streaming_cfg.pre_encode_cache_size[1])


def load_model(nemo_path: str):
    """Restore the official .nemo and switch the encoder to the [56,3] streaming config."""
    import nemo.collections.asr as nemo_asr

    model = nemo_asr.models.ASRModel.restore_from(restore_path=nemo_path, map_location="cpu")
    model.eval()
    model.preprocessor.featurizer.dither = 0.0
    model.preprocessor.featurizer.pad_to = 0
    enc = model.encoder
    # Gotcha: setup_streaming_params alone doesn't change the attention mask;
    # the mask is built from encoder.att_context_size, so set the default first.
    enc.set_default_att_context_size(ATT_CONTEXT)
    enc.setup_streaming_params()
    cfg = enc.streaming_cfg
    assert enc.att_context_size == ATT_CONTEXT, enc.att_context_size
    assert cfg.chunk_size[1] == MEL_FRAMES and cfg.pre_encode_cache_size[1] == PRE_CACHE, cfg
    assert cfg.valid_out_len == 4 and cfg.last_channel_cache_size == 56, cfg
    return model


class EncoderStep(torch.nn.Module):
    """One 320 ms cache-aware encoder step + language prompt kernel."""

    def __init__(self, model):
        super().__init__()
        self.encoder = model.encoder
        self.prompt_kernel = model.prompt_kernel

    def forward(
        self,
        audio_signal,
        audio_length,
        pre_cache,
        cache_last_channel,
        cache_last_time,
        cache_last_channel_len,
        language_mask,
    ):
        full = torch.cat([pre_cache, audio_signal], dim=2)  # [1,128,41]
        new_pre_cache = full[:, :, -PRE_CACHE:]
        length = audio_length.to(torch.int64) + PRE_CACHE
        rets = self.encoder.forward_internal(
            full,
            length,
            cache_last_channel=cache_last_channel,  # NeMo-internal layout [L,B,T,D]
            cache_last_time=cache_last_time,
            cache_last_channel_len=cache_last_channel_len.to(torch.int64),
        )
        enc, enc_len, ccn, ctn, cln = self.encoder.streaming_post_process(rets, keep_all_outputs=False)
        enc = enc.transpose(1, 2)  # [B,T,1024]
        prompt = language_mask.unsqueeze(1).expand(-1, enc.shape[1], -1)  # [B,T,128]
        enc = self.prompt_kernel(torch.cat([enc, prompt], dim=-1))
        return enc, enc_len.to(torch.int32), new_pre_cache, ccn, ctn, cln.to(torch.int32)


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


def initial_encoder_state(model):
    cc, ct_, cl = model.encoder.get_initial_cache_state(batch_size=1)
    return (torch.zeros(1, 128, PRE_CACHE), cc.float(), ct_.float(), cl.to(torch.int32))


def language_mask(slot: int, num_prompts: int = 128):
    m = torch.zeros(1, num_prompts)
    m[0, slot] = 1.0
    return m
