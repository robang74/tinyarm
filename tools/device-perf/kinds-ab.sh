#!/usr/bin/env bash
# kinds-ab.sh ROUNDS NAME...: per round, installs each $LAB/apps/NAME.app and
# runs the per-form microbenchmark (/workspace/kinds, see micro/gen-kinds.py)
# on one core, cooled. Appends to $LAB/res/kinds-NAME.tsv. One repeated form
# predicts every dispatch, so it overstates handler-body wins: confirm with
# cc-ab.sh on the suite.
set -euo pipefail
. "$(dirname -- "$0")/env.sh"; need_device
rounds=$1; shift
for r in $(seq "$rounds"); do
  for name in "$@"; do
    xcrun devicectl device install app --device "$DEVICE" "$LAB/apps/$name.app" >/dev/null
    (cd "$H" && COOL=1 PACK=$PACK SMP=1 scripts/device.sh run '/workspace/kinds 200000') > /dev/null 2>&1
    rm -rf "$LAB/res/tmpk" && (cd "$H" && scripts/device.sh results "$LAB/res/tmpk") >/dev/null
    f=$(ls -t "$LAB"/res/tmpk/custom-*.log | head -1)
    grep -a BENCH_RESULT "$f" | tr -d '\r' | awk -v r="$r" '{print r"\t"$2"\t"$3}' >> "$LAB/res/kinds-$name.tsv"
    echo "$name r$r $(grep -c BENCH_RESULT "$f") results"
  done
done
rm -rf "$LAB/res/tmpk"
