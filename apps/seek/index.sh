#!/bin/zsh
# Write the Mac and connected drives to $1, one path per line. Further arguments are excludes:
# folders (/...) and globs. Seek lists mount points in SEEK_DRIVES and unchanged roots in SEEK_REUSE, one per line,
# and sets SEEK_BIN to its binary, which then builds the index it searches, $1.bin.
# index.sh --folder <root> [exclude ...] streams one folder to stdout instead (an in: folder the
# index skips), with fd reporting unreadable folders on stderr.
set -euo pipefail

folder_mode=
if [[ ${1:-} == --folder ]]; then
  folder_mode=1
  folder_root=${2:?usage: index.sh --folder <root> [exclude ...]}
  shift 2
else
  out_path=${1:?usage: index.sh <output-file> [exclude ...]}
  shift
fi
export PATH=/opt/homebrew/bin:/usr/local/bin:$PATH
command -v fd >/dev/null || { echo "index.sh: fd not found, run 'brew install fd'" >&2; exit 1; }

excludes=() folders=()
for pattern in "$@"; do
  if [[ $pattern == /* ]]; then folders+=("$pattern"); else excludes+=("$pattern"); fi
done

# fd anchors / at its search root. Rebase literal folders, retaining globs only for names.
# Skip filenames containing a newline, which can't round-trip in the index. fd prints paths under
# the root as given (no --absolute-path, which would resolve symlinks in it). --folder execs fd, so
# terminating index.sh ends the scan. More than 4 threads contend in the kernel: 14 (fd's default
# here) took 4x the CPU time and were slower.
scan() {
  local root=$1 prefix=${1%/} folder relative char
  shift
  for folder in "${folders[@]}"; do
    [[ ${folder:l} == "${prefix:l}"/* ]] || continue  # a root typed in another case (APFS ignores it)
    relative=${folder:${#prefix}}
    for char in "\\" '[' ']' '?' '*' '{' '}'; do relative=${relative//"$char"/\\$char}; done
    set -- "$@" "$relative"
  done
  ${folder_mode:+exec} fd --threads=4 --hidden --no-ignore ${folder_mode:+--show-errors} --exclude=$'*\n*' "${@/#/--exclude=}" . "$root"
}

[[ -z $folder_mode ]] || scan "$folder_root" "${excludes[@]}"

# One local file per root. Only Seek knows which scans are still current, so a launch, a Settings
# change or a standalone invocation always rebuilds them all.
cache=$out_path.parts
mkdir -p "$cache"
tmp_path=$out_path.tmp.$$
for stale in "$out_path".tmp.[0-9]*(N); do  # a killed scan can't clean up, name ends in its PID
  kill -0 "${stale##*.}" 2>/dev/null || rm -f "$stale"
done
trap 'rm -f "$tmp_path"' EXIT
trap 'trap - TERM; rm -f "$tmp_path"; kill -TERM $$' TERM  # eject cancels the shell and fd
reuse=$'\n'${SEEK_REUSE:-}$'\n'
reusable() { [[ -f $2 && $reuse == *$'\n'"$1"$'\n'* ]]; }
parts=("$cache/mac")

if ! reusable / "$cache/mac"; then
  scan / /Volumes "${excludes[@]}" > "$tmp_path"
  # built-in apps (Mail, Terminal, ...) live under the excluded /System
  scan /System/Applications '**/*.app/Contents' >> "$tmp_path"
  [[ -s $tmp_path ]] || { echo 'index.sh: fd produced no paths' >&2; exit 1; }
  mv "$tmp_path" "$cache/mac"
fi

while IFS= read -r drive; do
  [[ -n $drive ]] || continue
  # Full paths can share a basename or exceed the filename length limit.
  part=$cache/drive-$(/sbin/md5 -qs "$drive")
  parts+=("$part")
  reusable "$drive" "$part" && continue
  print -r -- "$drive/" > "$tmp_path"
  scan "$drive" "${excludes[@]}" >> "$tmp_path"
  mv "$tmp_path" "$part"
done <<< "${SEEK_DRIVES:-}"

# Publish atomically. With no drives, link the Mac index instead of copying it.
if (( $#parts == 1 )); then
  ln "$cache/mac" "$tmp_path"
else
  cat "${parts[@]}" > "$tmp_path"
fi
mv "$tmp_path" "$out_path"
for part in "$cache"/drive-*(N.); do
  for keep in "${parts[@]}"; do [[ $part == "$keep" ]] && continue 2; done
  rm -f "$part"
done
[[ -z ${SEEK_BIN:-} ]] || exec "$SEEK_BIN" --build-index "$out_path" "$out_path.bin"
