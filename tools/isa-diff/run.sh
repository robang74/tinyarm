#!/bin/sh
# isa-diff end to end: generate cases from the Arm A64 XML, run them on an
# AArch64 Linux host and on tinyarm (all engines), compare. See README.md.
#
#   tools/isa-diff/run.sh <ISA_A64_xml dir> <host> [gen.py options...]
#   tools/isa-diff/run.sh <ISA_A64_xml dir> <host> --streams [streams.py options...]
#
# The second form runs instruction streams instead of single instructions and
# then shrinks the inconsistent ones (minimize.py).
#
# <host> is an ssh destination with an AArch64 Linux CPU, gcc and python3,
# or "local" when this machine is one. Results stay on the host under
# ~/isa-diff (ISA_DIFF_DIR); the report is copied back to
# zig-out/isa-diff/report.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
spec=$1
host=$2
shift 2
out="$root/zig-out/isa-diff"
remote_dir=${ISA_DIFF_DIR:-isa-diff}
mkdir -p "$out"

python3 -I "$here/spec.py" "$spec" "$out/encodings.json"
mode=single
if [ "${1:-}" = --streams ]; then
    mode=streams
    shift
    python3 -I "$here/streams.py" "$out/encodings.json" "$out/cases.bin" "$@"
else
    python3 -I "$here/gen.py" "$out/encodings.json" "$out/cases.bin" --words "$here/privileged.txt" "$@"
fi
(cd "$root" && zig build isa-diff -Dtarget=aarch64-linux -p "$out/linux")

run() {
    if [ "$host" = local ]; then (cd "$remote_dir" && sh -c "$1"); else ssh "$host" "cd $remote_dir && $1"; fi
}
copy() {
    if [ "$host" = local ]; then cp "$@" "$remote_dir/"; else scp -q "$@" "$host:$remote_dir/"; fi
}
if [ "$host" = local ]; then mkdir -p "$remote_dir"; else ssh "$host" "mkdir -p $remote_dir"; fi
copy "$here/isadiff.h" "$here/hwrun.c" "$here/compare.py" "$here/asl.py" "$here/minimize.py" "$out/encodings.json" \
    "$out/cases.bin" "$out/cases.bin.meta.json" "$out/linux/bin/isa-diff-runner"
run 'gcc -O2 -fno-stack-protector -Wall -o hwrun hwrun.c &&
    ./hwrun cases.bin hw.results "$(nproc)" --twice &&
    for e in reference interpreter threaded; do ./isa-diff-runner cases.bin $e.results --engine $e; done &&
    python3 -I compare.py encodings.json cases.bin hw.results reference.results interpreter.results threaded.results report'
if [ "$mode" = streams ]; then
    run 'for e in reference threaded; do python3 -I minimize.py encodings.json cases.bin hw.results $e.results report/minimized-$e --engine $e; done'
fi
rm -rf "$out/report"
if [ "$host" = local ]; then cp -r "$remote_dir/report" "$out/report"; else scp -rq "$host:$remote_dir/report" "$out/report"; fi
echo "report: $out/report/report.md"
