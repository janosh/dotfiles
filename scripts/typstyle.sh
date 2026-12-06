#!/usr/bin/env bash
# Pre-commit hook: run a pinned typstyle release binary, downloaded once per machine and
# SHA-256 verified, so every machine and CI formats identically without a Rust toolchain.
# Usage: typstyle.sh [typstyle args...] FILE...
# To bump: set version and copy the sha256 digests from
# gh api repos/typstyle-rs/typstyle/releases/tags/v<version> --jq '.assets[] | "\(.name) \(.digest)"'
set -euo pipefail

version=0.15.4
case "$(uname -s)-$(uname -m)" in
  Darwin-arm64) asset=aarch64-apple-darwin sha=e9f38e51a2572e0c967038d5fe656278730e8233f6dce06b6c45792decbcb381 ;;
  Darwin-x86_64) asset=x86_64-apple-darwin sha=9876ae9ad6ddbcf2fdd531024c53a15c74cd97dcac9a6daa6b87a565350ec42d ;;
  Linux-aarch64) asset=aarch64-unknown-linux-gnu sha=c46356b416adacba3d5860f2bd17858204bf62e26ba52fbdb81e811079871f4e ;;
  Linux-x86_64) asset=x86_64-unknown-linux-gnu sha=ac2069671cb114aa23fa922f7aca3344b5e982cdf97b78d8b577afc47ebe23c1 ;;
  *)
    echo "typstyle.sh: no pinned typstyle binary for $(uname -s)-$(uname -m)" >&2
    exit 1
    ;;
esac

bin="${XDG_CACHE_HOME:-$HOME/.cache}/typstyle/$version/typstyle-$asset"
if [[ ! -x $bin ]]; then
  mkdir -p "$(dirname "$bin")"
  tmp=$(mktemp "$bin.XXXXXX")
  trap 'rm -f "$tmp"' EXIT
  curl -fsSL "https://github.com/typstyle-rs/typstyle/releases/download/v$version/typstyle-$asset" -o "$tmp"
  if ! echo "$sha  $tmp" | shasum -a 256 -c --status; then
    echo "typstyle.sh: SHA-256 mismatch for typstyle-$asset v$version" >&2
    exit 1
  fi
  chmod +x "$tmp"
  mv "$tmp" "$bin"
fi
exec "$bin" "$@"
