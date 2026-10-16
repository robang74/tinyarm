#!/usr/bin/env bash
# cc-ab.sh MODE NAME...: installs each $LAB/apps/NAME.app in turn and records
# CPU Counters in MODE (bottlenecks, delivery, discarded_sampling, ...) on the
# iPhone during the JIT suite ($PARTS, fixed work), cooled to the nominal
# thermal state first. Prints the counter totals; give the variants
# interleaved (A B A B). Traces are deleted unless KEEP_TRACES=1 (hundreds
# of MB each).
set -euo pipefail
. "$(dirname -- "$0")/env.sh"; need_device
mode=$1; shift
opts=$LAB/cc-$mode.json
python3 - "$PERF_TOOLS/cc-base.json" "$opts" "$mode" <<'EOF'
import json, sys
d = json.load(open(sys.argv[1]))
d['CPU Counters']['selectedCountingMode'] = {'analysisMode': 'bottleneck', 'countingMode': sys.argv[3]}
d['CPU Counters'].pop('selectedCountingModeDisplayName', None)
json.dump(d, open(sys.argv[2], 'w'))
EOF
mkdir -p "$LAB/traces"
for name in "$@"; do
  trace=$LAB/traces/cc-$mode-$name.trace
  xcrun devicectl device install app --device "$DEVICE" "$LAB/apps/$name.app" >/dev/null
  rm -rf "$trace"
  xcrun xctrace record --template 'CPU Counters' --recording-options "$opts" --device "$DEVICE" --time-limit 300s \
    --output "$trace" --launch -- dev.trylle.tinyarm-harness -autorun "sh /workspace/jit/run.sh $PARTS" \
    -pack "$PACK" -smp "$SMP" -exit -cool >/dev/null 2>&1
  echo "== $mode $name"
  python3 "$PERF_TOOLS/ccprof.py" "$trace" | sed -n '/metric totals/,/remarks/p' | grep -v remarks
  [ -n "${KEEP_TRACES:-}" ] || rm -rf "$trace"
done
