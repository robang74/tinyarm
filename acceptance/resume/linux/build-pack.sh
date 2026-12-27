#!/usr/bin/env bash
# Builds the Linux guest of acceptance/resume.sh from sources with fixed versions, in a
# container (docker, arm64; about ten minutes with 4 cores), and prints its size and
# checksum: the kernel that apps get (layers-converter's config and patches), busybox,
# e2fsprogs, SQLite and guest.c.
#
#   build-pack.sh OUT.tar.xz
#
#   CPUS                  so many of docker's (4)
#   TINYARM_RESUME_CACHE  the sources are kept there (~/.cache/tinyarm-resume)
#
# Nothing here publishes it. resume.sh takes it by TINYARM_RESUME_PACK, a path or an
# address, and TINYARM_RESUME_PACK_SHA256.
set -euo pipefail

[ $# = 1 ] || { sed -n '/^#   build-pack.sh/p' "$0" >&2; exit 2; }
root=$(CDPATH= cd -- "$(dirname -- "$0")/../../.." && pwd)
cache=${TINYARM_RESUME_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/tinyarm-resume}
mkdir -p "$cache/sources" "$(dirname -- "$1")"
out=$(cd "$(dirname -- "$1")" && pwd)/$(basename -- "$1")

docker run --rm --platform linux/arm64 --cpus "${CPUS:-4}" \
  -v "$root/acceptance/resume:/resume:ro" -v "$root/layers-converter/assets:/assets:ro" \
  -v "$cache/sources:/sources" -v "$(dirname -- "$out"):/out" \
  -e JOBS="${CPUS:-4}" -e OWNER="$(id -u):$(id -g)" -e PACK="$(basename -- "$out")" \
  ubuntu:26.04@sha256:a8417def3fc37c2d8cf513fe69ef871d415a45a27847779fae461c5047710edd bash /resume/linux/in-container.sh
if command -v sha256sum >/dev/null; then sum=$(sha256sum "$out"); else sum=$(shasum -a 256 "$out"); fi
echo "$out: $(wc -c < "$out" | tr -d ' ') bytes, sha256 ${sum%% *}"
