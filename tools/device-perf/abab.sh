#!/usr/bin/env bash
# abab.sh ROUNDS NAME...: per round, installs each $LAB/apps/NAME.app in turn
# and runs the JIT suite ($PARTS) once, cooled first, so thermal drift hits
# every variant alike. Wall-time results append to $LAB/res/NAME.tsv (compare
# with ab-compare.py), thermal states to $LAB/res/thermal.log. Copy this
# script before running it if you may edit it: bash reads it as it runs.
set -euo pipefail
. "$(dirname -- "$0")/env.sh"; need_device
rounds=$1; shift
for r in $(seq "$rounds"); do
  for name in "$@"; do
    xcrun devicectl device install app --device "$DEVICE" "$LAB/apps/$name.app" >/dev/null
    (cd "$H" && COOL=1 PACK=$PACK SMP=$SMP scripts/device.sh run "sh /workspace/jit/run.sh $PARTS") > "$LAB/res/$name.r$r.txt" 2>&1
    rm -rf "$LAB/res/tmp" && (cd "$H" && scripts/device.sh results "$LAB/res/tmp") >/dev/null
    f=$(ls -t "$LAB"/res/tmp/custom-*.log | head -1); j=${f%.log}.json
    grep -a BENCH_RESULT "$f" | tr -d '\r' | awk -v r="$r" '{print r"\t"$2"\t"$3}' >> "$LAB/res/$name.tsv"
    echo "$(date +%H:%M:%S) $name r$r $(grep -E '"(thermal|coolWait)' "$j" | tr -d ' ,"' | tr '\n' ' ')" | tee -a "$LAB/res/thermal.log"
    grep -q BENCH_DONE "$f" || echo "$name r$r incomplete" >&2
  done
done
rm -rf "$LAB/res/tmp"
