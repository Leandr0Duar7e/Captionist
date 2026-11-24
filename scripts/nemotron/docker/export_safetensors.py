"""Inside lss-nemo-export (--network none, read-only): .nemo (pickle) -> model.safetensors only.
Nothing else written here is trusted by the host: config and tokenizer files are read on the host straight
from the pinned .nemo tar (scripts/nemotron/convert_unified.py). export_info.json is for logs only.
Usage: export_safetensors.py <model.nemo> <out dir>"""

import json
import os
import sys

import nemo.collections.asr as nemo_asr
from safetensors.torch import save_file

src, out = sys.argv[1], sys.argv[2]
m = nemo_asr.models.ASRModel.restore_from(src, map_location="cpu")
m.eval()
sd = {k: v.contiguous() for k, v in m.state_dict().items()}
save_file(sd, os.path.join(out, "model.safetensors"))
info = {"class": type(m).__module__ + "." + type(m).__name__, "params": sum(v.numel() for v in sd.values())}
json.dump(info, open(os.path.join(out, "export_info.json"), "w"), indent=1)
print(json.dumps(info))
