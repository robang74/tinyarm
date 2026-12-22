#!/bin/sh
# isa-diff end to end: generate cases from the Arm A64 XML, run them on an
# AArch64 Linux host and on tinyarm (all engines), compare. See
# docs/isa-diff/README.md.
#
#   tools/isa-diff/run.sh <spec> <host> [gen.py options...]
#   tools/isa-diff/run.sh <spec> <host> --streams [streams.py options...]
#   tools/isa-diff/run.sh <spec> <host> --aot [streams.py options...]
#
# <spec> is the A64 XML: the tarball in docs/isa-diff/spec (Git LFS) or an
# unpacked ISA_A64_xml_A_profile-<version> directory.
#
# The second form runs instruction streams instead of single instructions and
# then shrinks the inconsistent ones (minimize.py). The third compiles
# AOT_STREAMS (default 4000) of the streams into the runner as AOT regions
# (aot.py, -Daot-blocks) and runs each from AOT_STATES (default 12) states on
# the hardware, the reference engine and the AOT engine.
#
# <host> is an ssh destination with an AArch64 Linux CPU, gcc and python3,
# or "local" when this machine is one. Results stay on the host under
# ~/isa-diff (ISA_DIFF_DIR); the report is copied back to
# zig-out/isa-diff/report. The host side runs under nohup and is polled, so
# a dropped ssh connection does not stop it.
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
spec=$1
host=$2
shift 2
out="$root/zig-out/isa-diff"
remote_dir=${ISA_DIFF_DIR:-isa-diff}
mkdir -p "$out"

if [ -f "$spec" ]; then
    rm -rf "$out/spec"
    mkdir -p "$out/spec"
    tar -xzf "$spec" -C "$out/spec"
    spec=$(find "$out/spec" -maxdepth 2 -type d -name 'ISA_A64_xml_A_profile-*' ! -name '*_OPT' | sort | tail -1)
fi
python3 -I "$here/spec.py" "$spec" "$out/encodings.json"
mode=single
case "${1:-}" in
--streams | --aot)
    mode=${1#--}
    shift
    python3 -I "$here/streams.py" "$out/encodings.json" "$out/cases.bin" "$@"
    ;;
*)
    python3 -I "$here/gen.py" "$out/encodings.json" "$out/cases.bin" --words "$here/privileged.txt" "$@"
    ;;
esac
engines=${ISA_DIFF_ENGINES:-"reference interpreter threaded fast"}
if [ "$mode" = aot ]; then
    mv "$out/cases.bin" "$out/streams.bin"
    mv "$out/cases.bin.meta.json" "$out/streams.bin.meta.json"
    python3 -I "$here/aot.py" "$out/streams.bin" "$out/aot_regions.zig" "$out/cases.bin" \
        --streams "${AOT_STREAMS:-4000}" --states "${AOT_STATES:-12}"
    (cd "$root" && zig build isa-diff -Dtarget=aarch64-linux -Daot-blocks="$out/aot_regions.zig" -p "$out/linux")
    engines=${ISA_DIFF_ENGINES:-"reference aot aot_fast"}
else
    (cd "$root" && zig build isa-diff -Dtarget=aarch64-linux -p "$out/linux")
fi

on_host() {
    if [ "$host" = local ]; then (cd "$remote_dir" && sh -c "$1"); else ssh -o ServerAliveInterval=30 "$host" "cd $remote_dir && $1"; fi
}
copy() {
    if [ "$host" = local ]; then cp "$@" "$remote_dir/"; else scp -q "$@" "$host:$remote_dir/"; fi
}
if [ "$host" = local ]; then mkdir -p "$remote_dir"; else ssh "$host" "mkdir -p $remote_dir"; fi
copy "$here/isadiff.h" "$here/hwrun.c" "$here/compare.py" "$here/asl.py" "$here/minimize.py" "$out/encodings.json" \
    "$out/cases.bin" "$out/cases.bin.meta.json" "$out/linux/bin/isa-diff-runner"
results=""
for e in $engines; do results="$results $e.results"; done
job="gcc -O2 -fno-stack-protector -Wall -o hwrun hwrun.c &&
    ./hwrun cases.bin hw.results \"\$(nproc)\" --twice &&
    for e in $engines; do ./isa-diff-runner cases.bin \$e.results --engine \$e || exit 1; done &&
    python3 -I compare.py encodings.json cases.bin hw.results$results report"
if [ "$mode" = streams ]; then
    job="$job && for e in reference threaded fast jit; do [ -f \$e.results ] && python3 -I minimize.py encodings.json cases.bin hw.results \$e.results report/minimized-\$e --engine \$e || true; done"
fi
printf '%s\n' "$job" | on_host 'cat > job.sh && rm -f job.status && (nohup sh -c "sh job.sh; echo \$? > job.status" > job.log 2>&1 < /dev/null &)'
seen=0
while :; do
    sleep 20
    log=$(on_host 'cat job.log') || continue
    if [ -n "$log" ]; then
        printf '%s\n' "$log" | tail -n +$((seen + 1))
        seen=$(printf '%s\n' "$log" | wc -l)
    fi
    status=$(on_host 'cat job.status 2>/dev/null') || continue
    if [ -n "$status" ]; then break; fi
done
if [ "$status" != 0 ]; then
    echo "isa-diff: host job failed ($status)" >&2
    exit 1
fi
rm -rf "$out/report"
if [ "$host" = local ]; then cp -r "$remote_dir/report" "$out/report"; else scp -rq "$host:$remote_dir/report" "$out/report"; fi
echo "report: $out/report/report.md"
