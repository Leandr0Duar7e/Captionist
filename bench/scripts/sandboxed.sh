#!/bin/zsh
# Run a bench command (Python, model conversion, pip build) inside a macOS sandbox
# (docs/SECURITY.md S3): no network unless NET=1, no reads of credentials or personal data,
# writes only inside the project, temp dirs and the HF cache.
#   scripts/sandboxed.sh .venv/bin/python -I scripts/mt_eval.py ...
#   NET=1 scripts/sandboxed.sh .venv/bin/hf download KBLab/kb-whisper-small --revision <sha>
# Uses sandbox-exec (deprecated by Apple but still enforced on macOS 26). Linux-only tools such as
# NeMo run in Docker instead: docker run --rm --network none -v "$PWD/in:/in:ro" -v "$PWD/out:/out" ...
set -e
PROJECT=$(cd "$(dirname "$0")/../.." && pwd)
H=$HOME
NETRULE='(deny network*)'
[[ $NET == 1 ]] && NETRULE='(allow network*)'
PROFILE=$(cat <<SB
(version 1)
(allow default)
$NETRULE
(allow network* (local unix-socket))
(deny file-read* file-write*
  (subpath "$H/.ssh") (subpath "$H/.aws") (subpath "$H/.gnupg") (subpath "$H/.docker")
  (subpath "$H/.config/gcloud") (subpath "$H/.config/gh") (subpath "$H/.config/git")
  (subpath "$H/.config/AWS VPN Client") (subpath "$H/.config/AWSVPNClient")
  (literal "$H/.netrc") (literal "$H/.gitconfig") (literal "$H/.zsh_history") (literal "$H/.bash_history")
  (literal "$H/.cache/huggingface/token") (subpath "$H/.cache/huggingface/stored_tokens")
  (subpath "$H/Library/Keychains") (subpath "$H/Library/Cookies") (subpath "$H/Library/Mail")
  (subpath "$H/Library/Messages") (subpath "$H/Library/Safari") (subpath "$H/Library/Mobile Documents")
  (subpath "$H/Library/Application Support/Google") (subpath "$H/Library/Application Support/1Password")
  (subpath "$H/Library/Group Containers") (subpath "$PROJECT/.git")
  (subpath "$H/Desktop") (subpath "$H/Downloads") (subpath "$H/Pictures"))
(deny file-write* (subpath "$H"))
(allow file-write* (subpath "$PROJECT") (subpath "$H/.cache/huggingface/hub") (subpath "$H/.cache/huggingface/xet") (subpath "$H/.cache/uv") (subpath "$H/.local/share/uv")
  (subpath "$H/Library/Caches") (subpath "/private/tmp") (subpath "/private/var/folders"))
SB
)
exec sandbox-exec -p "$PROFILE" "$@"
