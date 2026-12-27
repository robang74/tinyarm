#!/usr/bin/env bash
# An earlier release's engine, built from its tag in this repository's history and kept,
# so that it is built once. Prints the folder it is in.
#
#   engine.sh TAG BUILD
#
# BUILD: jit or nojit, the library (lib/libtinyarm.a and include/tinyarm.h), or web, what
# `zig build web` installs (web/).
#
#   ZIG                    the Zig to build with (zig)
#   ZIG_BUILD_FLAGS        more flags for it, as -j3
#   TINYARM_RESUME_CACHE   where the engines are kept (~/.cache/tinyarm-resume)
#   TINYARM_RESUME_TARGET  what to build for (this machine)
set -euo pipefail

tag=$1
build=$2
root=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
zig=${ZIG:-zig}
cache=${TINYARM_RESUME_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/tinyarm-resume}
target=${TINYARM_RESUME_TARGET:-$("$root/acceptance/resume/target.sh")}

if ! commit=$(git -C "$root" rev-parse --verify --quiet "refs/tags/$tag^{commit}"); then
  echo "$tag is not in this repository's history: fetch the tags (actions/checkout: fetch-depth: 0)" >&2
  exit 1
fi
case $build in
  jit) steps=(lib "-Dtarget=$target" -Djit=true) name=$target-jit ;;
  nojit) steps=(lib "-Dtarget=$target" -Djit=false) name=$target-nojit ;;
  web) steps=(web) name=web ;;
  *) echo "engine.sh: $build is not jit, nojit or web" >&2; exit 2 ;;
esac
engine=$cache/$tag-${commit:0:12}-zig$("$zig" version)-$name
if [ -d "$engine" ]; then
  echo "$tag $build: kept in $engine" >&2
  echo "$engine"
  exit
fi

started=$SECONDS
mkdir -p "$cache"
work=$(mktemp -d "$cache/building.XXXXXX")
trap 'rm -rf "$work"' EXIT
trap 'exit 1' HUP INT TERM
mkdir "$work/source"
git -C "$root" archive "$commit" | tar -x -C "$work/source"
if ! (cd "$work/source" && "$zig" build ${ZIG_BUILD_FLAGS:-} "${steps[@]}" --cache-dir "$work/zig-cache" --prefix "$work/engine") > "$work/log" 2>&1; then
  tail -40 "$work/log" >&2
  echo "$tag $build could not be built" >&2
  exit 1
fi
# Another run may have been faster. A folder that is there is whole.
[ -d "$engine" ] || mv "$work/engine" "$engine"
echo "$tag $build: built in $((SECONDS - started)) s" >&2
echo "$engine"
