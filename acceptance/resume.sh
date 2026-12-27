#!/usr/bin/env bash
# Machines that were saved go on after an update of the engine. Earlier releases, which are
# built from their tags once and kept, save a machine in the middle of its work, and the
# engine of this tree resumes it. Two guests: one without an OS that is hard on what a
# resume can break (resume/guest.zig), and a small Linux (resume/linux). The builds: the
# library with and without the JIT, and in node the web build, each release with the scripts
# of its own tag, as a page has them. What has to load and what has to be refused is in
# resume/resume-from.txt. Needs zig, python3, node and the repository's tags. Each case is a
# line that says what was wrong; the last line starts with TINYARM_RESUME_OK or
# TINYARM_RESUME_FAIL.
#
#   resume.sh [--release | --chain] [--only TEXT] [--seed N] [--jobs N] [--list]
#
#   (nothing)   for a pull request: the newest release, the oldest that loads, and the newest
#               that is refused
#   --release   for a tag: every release in the list, 1, 2 and 4 cores, five moments
#   --chain     on a Mac, before a tag: without the JIT, as on an iPhone, sessions of the
#               earlier releases are resumed, saved, resumed, saved and resumed. There a
#               save clones the file that the machine came from and writes only what
#               changed. On Linux it runs too, but writes whole files
#   --only      the cases with TEXT in their name (--list prints the names)
#   --seed      a number; it decides the moments of the saves, and is printed
#   --jobs      so many machines at a time (2)
#
#   ZIG, ZIG_BUILD_FLAGS         as in the Makefile
#   TINYARM_DIR                  the engine to try, another tree than this one
#   TINYARM_RESUME_CACHE         where the engines of the releases are kept, for CI's cache
#                                (~/.cache/tinyarm-resume)
#   TINYARM_RESUME_BUILDS        "jit nojit web", the last only where node is; --chain: "nojit"
#   TINYARM_RESUME_PACK          the Linux guest that resume/linux/build-pack.sh makes, a
#   TINYARM_RESUME_PACK_SHA256   file or an address, and its checksum. Without it the Linux
#                                guest is left out
#   TINYARM_RESUME_WORK          a folder for the logs, which then stay
set -euo pipefail

root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
here=$root/acceptance/resume
tree=${TINYARM_DIR:-$root}
export ZIG=${ZIG:-zig} TINYARM_RESUME_CACHE=${TINYARM_RESUME_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/tinyarm-resume}
target=$("$here/target.sh")
mode=pull only= seed=$RANDOM$RANDOM jobs=2 list=
again=acceptance/resume.sh
while [ $# -gt 0 ]; do
  case $1 in
    --release | --chain) mode=${1#--} again="$again $1" ;;
    --only) only=$2; shift ;;
    --seed) seed=$2; shift ;;
    --jobs) jobs=$2; shift ;;
    --list) list=--list ;;
    *) sed -n '/^#   resume.sh/,/^$/p' "$0" | sed 's/^# \{0,1\}//; /^set /,$d' >&2; exit 2 ;;
  esac
  shift
done
releases=$here/resume-from.txt

fail() {
  echo "TINYARM_RESUME_FAIL $*"
  exit 1
}

builds=${TINYARM_RESUME_BUILDS:-}
if [ -n "$builds" ]; then
  case " $builds " in *" web "*) command -v node >/dev/null || fail "the web build runs in node, and there is none" ;; esac
elif [ $mode = chain ]; then
  builds=nojit
elif command -v node >/dev/null; then
  builds="jit nojit web"
else
  builds="jit nojit"
  echo "NOT TRIED: the web build. There is no node"
fi

# A release that nobody has decided about must not go unnoticed.
newest=$(git -C "$root" tag --list 'v[0-9]*' --sort=-v:refname --no-contains HEAD | grep -v -- - | head -1 || true)
[ -n "$newest" ] || fail "no release tags here: fetch them (actions/checkout: fetch-depth: 0)"
grep -q "^$newest " "$releases" || fail "$newest, the newest release, is not in acceptance/resume/resume-from.txt: say there whether its machines load"
# The version that is released next may be there before its tag is, and is this tree.
coming=$(sed -n 's/^\(v[^ ]*\) .*/\1/p' "$releases" | head -1)
if [ -n "$(git -C "$root" tag --list "$coming" --no-contains HEAD)" ]; then coming=; else echo "$coming has no tag yet, or is this commit: it saves no machine"; fi

work=${TINYARM_RESUME_WORK:-}
if [ -n "$work" ]; then
  mkdir -p "$work"
  work=$(cd "$work" && pwd)
else
  work=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-resume.XXXXXX")
  trap 'rm -rf "$work"' EXIT
  trap 'exit 1' HUP INT TERM
fi
cases() {
  python3 "$here/cases.py" --releases "$releases" --coming "$coming" --mode $mode --only "$only" --builds "$builds" --jobs "$jobs" \
    --seed "$seed" --again "$again --seed $seed" --work "$work/cases" --hosts "$work/hosts" --guest "$work/guest.bin" --pack "$pack" "$@"
}

pack=
if [ -n "${TINYARM_RESUME_PACK:-}" ]; then
  pack=$("$here/linux/get-pack.sh" "$TINYARM_RESUME_PACK" "${TINYARM_RESUME_PACK_SHA256:-}") || fail "the Linux guest's pack is not there"
else
  echo "NOT TRIED: the Linux guest. TINYARM_RESUME_PACK names no pack (acceptance/resume/linux/build-pack.sh makes one)"
fi
if [ -n "$list" ]; then
  cases --list
  exit
fi

# The guest without an OS.
"$ZIG" build-exe "$here/guest.zig" "$here/entry.S" "$here/work.S" -target aarch64-freestanding-none \
  -mcpu generic+strict_align-neon-fp_armv8 -O ReleaseSmall -T "$here/guest.ld" -femit-bin="$work/guest.elf" --cache-dir "$work/zig-cache"
"$ZIG" objcopy -O binary "$work/guest.elf" "$work/guest.bin"

# host NAME-BUILD FOLDER: the host program with the engine in the folder; for the web build
# that is resume/web.mjs, and only the page's files are needed
mkdir -p "$work/hosts" "$work/cases"
host() {
  case $1 in *-web) ln -sfn "$2/web" "$work/hosts/$1"; return ;; esac
  "$ZIG" cc -target "$target" -O2 -I"$2/include" -o "$work/hosts/$1" "$here/host.c" "$2/lib/libtinyarm.a" -lpthread
}
# All engines, four builds at a time: each takes a core and up to 2.7 GB of memory. Those of
# the releases that are kept take no time.
at_once=4
if [ -r /proc/meminfo ] && [ "$(awk '/^MemTotal/ {print int($2 / 1000000)}' /proc/meminfo)" -lt 10 ]; then at_once=2; fi
this() {
  local started=$SECONDS steps
  case $1 in
    jit) steps=(lib "-Dtarget=$target" -Djit=true) ;;
    nojit) steps=(lib "-Dtarget=$target" -Djit=false) ;;
    web) steps=(web) ;;
    *) echo "$1 is not jit, nojit or web"; return 1 ;;
  esac
  cd "$tree"
  "$ZIG" build ${ZIG_BUILD_FLAGS:-} "${steps[@]}" --prefix "$work/this-$1" || return
  echo "this $1: built in $((SECONDS - started)) s"
}
release() { "$here/engine.sh" "$@" > /dev/null; }
builders=()
start() { # start LOG COMMAND...
  while [ "$(jobs -rp | wc -l)" -ge $at_once ]; do sleep 1; done
  "${@:2}" > "$work/$1.log" 2>&1 &
  builders+=($!)
}
tags=$(cases --list | grep -o 'v[0-9][0-9.]*' | sort -u || true)
for build in $builds; do start "this-$build" this "$build"; done
for tag in $tags; do
  for build in $builds; do start "$tag-$build" release "$tag" "$build"; done
done
broken=
for builder in "${builders[@]}"; do wait "$builder" || broken=1; done
cat "$work"/*.log
[ -z "$broken" ] || fail "an engine could not be built: see above"
for build in $builds; do
  host "this-$build" "$work/this-$build"
  for tag in $tags; do host "$tag-$build" "$("$here/engine.sh" "$tag" "$build" 2>/dev/null)"; done
done

cases
