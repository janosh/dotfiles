#!/bin/zsh
# Write every file and directory path on this Mac (minus system and build noise) to $1, one per line.
# Further arguments are extra excludes from Seek's Settings, in fd's --exclude syntax.
# Seek.app runs this in the background; it takes ~2 s for ~1.3M paths on an M-series Mac.
set -euo pipefail

out_path=${1:?usage: index.sh <output-file> [exclude ...]}
shift
export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
command -v fd >/dev/null || { echo "index.sh: fd not found, run 'brew install fd'" >&2; exit 1; }

mkdir -p "${out_path:h}"
tmp_path="$out_path".tmp.$$
trap 'rm -f "$tmp_path"' EXIT  # a killed run leaves no 100+ MB temp file

# absolute excludes are anchored at /, the rest match at any depth
excludes=(
  /System /Volumes /private /dev /cores /Library/Developer /opt/homebrew
  '**/*.app/Contents' '**/*.bundle/*' '**/*.framework' '**/Library/pnpm'
  node_modules .git Caches .cache .Trash __pycache__ .venv target DerivedData
  .npm .pnpm-store .rustup .cargo .vite-plus .svelte-kit
  '**/Library/Containers' '**/Library/Group Containers'
)
excludes+=("$@")

# unreadable folders (no Full Disk Access) are skipped, so drop fd's permission warnings
fd --hidden --no-ignore --absolute-path "${excludes[@]/#/--exclude=}" . / > "$tmp_path" 2>/dev/null || true
# built-in apps (Mail, Terminal, ...) live under the excluded /System
fd --hidden --no-ignore --absolute-path --exclude='**/*.app/Contents' . /System/Applications >> "$tmp_path" 2>/dev/null || true
[[ -s "$tmp_path" ]] || { echo "index.sh: fd produced no paths" >&2; rm -f "$tmp_path"; exit 1; }
mv "$tmp_path" "$out_path"
