#!/usr/bin/env bash
# Builds guest-probes/smp-torture and timer-latency for the guest (static,
# musl): smp-torture
# uses LSE atomics (ARMv8.1, as tinyarm advertises), smp-torture-llsc
# exclusive load/store loops (ARMv8.0).
#   guest-probes/build-smp-torture.sh [OUT_DIR]
set -euo pipefail
DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
OUT=${1:-"$DIR/../zig-out/guest-probes"}
mkdir -p "$OUT"
zig cc -target aarch64-linux-musl -mcpu=generic+lse -O2 -static -pthread -o "$OUT/smp-torture" "$DIR/smp-torture.c"
zig cc -target aarch64-linux-musl -mcpu=generic -mno-outline-atomics -O2 -static -pthread -o "$OUT/smp-torture-llsc" "$DIR/smp-torture.c"
# How late guest sleeps wake up (high-resolution timers).
zig cc -target aarch64-linux-musl -O2 -static -pthread -o "$OUT/timer-latency" "$DIR/timer-latency.c"
echo "$OUT/smp-torture $OUT/smp-torture-llsc $OUT/timer-latency"
