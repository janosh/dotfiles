#!/usr/bin/env bash
# Pre-commit hook: fail if any given Typst file does not compile. Reports every failing file.
# Usage: typst-compile.sh [--root DIR] FILE...
# The project root defaults to the git toplevel, so relative imports may reach anywhere in the repo.
set -euo pipefail

root=$(git rev-parse --show-toplevel)
if [[ ${1-} == --root ]]; then
  root=$2
  shift 2
fi

status=0
for file in "$@"; do
  typst compile --root "$root" "$file" - >/dev/null || status=1
done
exit "$status"
