# NeMo export sandbox for the pickled .nemo checkpoint (security rule 11-17, research/20 WP3).
# The build needs network; the export runs ONLY with --network none, the .nemo mounted read-only and
# one writable output dir. Output: safetensors + config + tokenizer files (no pickle).
FROM python@sha256:c8271b1f627d0068857dce5b53e14a9558603b527e46f1f901722f935b786a39
# apt packages are not version-pinned: Debian-signed and build-time only (accepted by security-check, 11-18).
RUN apt-get update && apt-get install -y --no-install-recommends libsndfile1 libgomp1 git && rm -rf /var/lib/apt/lists/*
COPY requirements.lock /tmp/requirements.lock
RUN pip install --no-cache-dir --require-hashes -r /tmp/requirements.lock
# NeMo Speech @ cd61689 (2026-11-06); a git commit is a content hash; --no-deps keeps the lock authoritative
RUN pip install --no-cache-dir --no-deps "nemo_toolkit[asr] @ git+https://github.com/NVIDIA-NeMo/Speech.git@cd61689d41b1962d3e1957ae8faf28bf8bee0e3b"
RUN useradd -m runner
USER runner
ENV HF_HUB_OFFLINE=1 TRANSFORMERS_OFFLINE=1 TORCH_HOME=/tmp/torch NUMBA_CACHE_DIR=/tmp/numba
COPY export_safetensors.py /opt/export_safetensors.py
ENTRYPOINT ["python", "-I", "/opt/export_safetensors.py"]
