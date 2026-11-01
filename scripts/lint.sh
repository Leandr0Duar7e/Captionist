#!/bin/bash
# Lint + format check for Swift (swift-format, ships with Xcode), Python (ruff) and shell (shellcheck).
#
#   scripts/lint.sh            # check everything tracked by git (exit 1 on any finding)
#   scripts/lint.sh --fix      # reformat / autofix, then check
#   scripts/lint.sh --staged   # check only staged files (used by .githooks/pre-commit)
#
# Config: .swift-format, ruff.toml. Tools (all local; the hook never downloads anything):
#   swift-format from Xcode (.xcode-version), shellcheck from `brew bundle`,
#   ruff pinned by ruff.toml `required-version`: uv tool install ruff==0.12.2
set -uo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT" || exit 1
FIX=0; STAGED=0
for a in "$@"; do
  case "$a" in
    --fix) FIX=1 ;;
    --staged) STAGED=1 ;;
    *) echo "unknown option $a" >&2; exit 2 ;;
  esac
done

# files <pathspec...>: tracked (or staged, added/copied/modified) files, NUL-free newline list
files() {
  if [ $STAGED = 1 ]; then
    git diff --cached --name-only --diff-filter=ACM -- "$@"
  else
    git ls-files -- "$@"
  fi
}

fail=0
SWIFT=(); while IFS= read -r f; do SWIFT+=("$f"); done < <(files '*.swift' ':!vendor/**')
PY=(); while IFS= read -r f; do PY+=("$f"); done < <(files '*.py' ':!vendor/**')
SH=(); ZSH=()
while IFS= read -r f; do
  if head -1 "$f" | grep -q zsh; then ZSH+=("$f"); else SH+=("$f"); fi
done < <(files '*.sh' '.githooks/*' ':!vendor/**')

if [ ${#SWIFT[@]} -gt 0 ]; then
  echo "==> swift-format (${#SWIFT[@]} files)"
  [ $FIX = 1 ] && xcrun swift-format format -i --configuration .swift-format "${SWIFT[@]}"
  xcrun swift-format lint --strict --configuration .swift-format "${SWIFT[@]}" || fail=1
fi

if [ ${#PY[@]} -gt 0 ]; then
  echo "==> ruff (${#PY[@]} files)"
  command -v ruff >/dev/null || { echo "ruff missing: uv tool install ruff==0.12.2"; exit 1; }
  if [ $FIX = 1 ]; then ruff check --fix -q "${PY[@]}"; ruff format -q "${PY[@]}"; fi
  ruff check -q "${PY[@]}" || fail=1
  ruff format --check -q "${PY[@]}" || { echo "ruff: files need formatting (scripts/lint.sh --fix)"; fail=1; }
fi

if [ ${#SH[@]} -gt 0 ]; then
  echo "==> shellcheck (${#SH[@]} files)"
  command -v shellcheck >/dev/null || { echo "shellcheck missing: brew bundle"; exit 1; }
  shellcheck -S warning "${SH[@]}" || fail=1
fi
# zsh scripts: ShellCheck does not support zsh, so syntax check only
for f in ${ZSH[@]+"${ZSH[@]}"}; do   # bash 3.2 + set -u: empty-array safe
  zsh -n "$f" || fail=1
done

if [ $fail = 1 ]; then echo "lint: FAILED"; exit 1; fi
echo "lint: ok"
