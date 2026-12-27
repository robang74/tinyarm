#!/usr/bin/env bash
# The Linux guest that build-pack.sh made, unpacked and kept. Prints the folder it is in.
#
#   get-pack.sh FILE|https://... SHA256
#
#   TINYARM_RESUME_CACHE   where it is kept (~/.cache/tinyarm-resume)
set -euo pipefail

from=$1
sum=$(printf %s "${2:-}" | tr A-F a-f)
cache=${TINYARM_RESUME_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/tinyarm-resume}
if ! [[ $sum =~ ^[0-9a-f]{64}$ ]]; then
  echo "TINYARM_RESUME_PACK_SHA256 is not a checksum: build-pack.sh prints the pack's" >&2
  exit 1
fi
pack=$cache/linux-$sum
if [ -d "$pack" ]; then
  echo "the Linux guest: kept in $pack" >&2
  echo "$pack"
  exit
fi

mkdir -p "$cache"
work=$(mktemp -d "$cache/unpacking.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
case $from in
  https://* | http://*)
    curl -fsSL --retry 3 -o "$work/pack.tar.xz" "$from" || { echo "$from cannot be fetched" >&2; exit 1; }
    from=$work/pack.tar.xz
    ;;
esac
[ -f "$from" ] || { echo "$from is not there" >&2; exit 1; }
if command -v sha256sum >/dev/null; then is=$(sha256sum "$from"); else is=$(shasum -a 256 "$from"); fi
if [ "${is%% *}" != "$sum" ]; then
  echo "$1 has the checksum ${is%% *}, not $sum" >&2
  exit 1
fi
mkdir "$work/pack"
tar -xJf "$from" -C "$work/pack"
[ -f "$work/pack/Image" ] && [ -f "$work/pack/rootfs.img" ] || { echo "$1 is not a pack of build-pack.sh" >&2; exit 1; }
[ -d "$pack" ] || mv "$work/pack" "$pack"
echo "$pack"
