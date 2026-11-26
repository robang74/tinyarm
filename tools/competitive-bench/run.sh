#!/usr/bin/env bash
# Interleave the same guest workloads on SwiptermKit and one or more TinyARM
# harness apps. Run prepare-device.sh once per TinyARM app data container first.
#   DEVICE=UDID tools/competitive-bench/run.sh OUT \
#     tiny=.perf-lab/apps/base.app swip tiny=.perf-lab/apps/new.app swip
# Give the variants A B A B (repeating as needed). `swip` always means the
# local SwiptermKit BenchmarkHarness, with runtime JIT explicitly disabled.
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
H=${TINYARM_IOS:-$ROOT/../tinyarm-ios}
SWIP=${SWIPTERM_BENCH:-$ROOT/../SwiptermKit/BenchmarkHarness}
DEVICE=${DEVICE:?set DEVICE to the physical iPhone UDID}
PACK=${PACK:-vd}
SMP=${SMP:-1}
# Thermal state is always recorded. Waiting for nominal is optional because
# interpreter comparisons here are several-fold apart and need quick A/B loops.
COOL=${COOL:-0}
tiny_cool=()
swip_cool=()
[ "$COOL" = 1 ] && tiny_cool=(COOL=1) swip_cool=(-cool)
WORKLOADS=${WORKLOADS:-node-basic claude-offline codex-offline image}
out=$(mkdir -p "$1" && cd "$1" && pwd); shift
[ "$#" -gt 0 ] || { echo "run.sh OUT NAME=APP|swip ..." >&2; exit 2; }
rm -f "$out"/*.log "$out/report.txt" "$out/metadata.json"
cmd="mountpoint -q /tmp || mount -t tmpfs -o size=512m tmpfs /tmp; [ ! -f /workspace/aot-workloads.tar ] || tar -xf /workspace/aot-workloads.tar -C /workspace; ${GUEST_COMMAND:-sh /workspace/aot-workloads/run.sh $WORKLOADS}"
required=()
if [ -n "${REQUIRED_WL:-}" ]; then
  read -ra required <<<"$REQUIRED_WL"
else
  for workload in $WORKLOADS; do
    case "$workload" in
      node-basic) required+=(node-startup node-version node-v8 node-json) ;;
      claude-offline) required+=(claude-version claude-help) ;;
      claude) required+=(claude-version claude-print) ;;
      codex-offline) required+=(codex-version codex-help) ;;
      codex) required+=(codex-version codex-help codex-exec) ;;
      image) required+=(image-generate image-gm-1 image-gm-par) ;;
      out-of-sample) required+=(out-shell out-node out-image out-crypto out-sqlite out-git) ;;
      dispatch-micro) required+=(dispatch-micro) ;;
      *) echo "warning: no expected labels for $workload; set REQUIRED_WL for strict validation" >&2 ;;
    esac
  done
fi
HERE=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
valid=1
i=0
for variant in "$@"; do
  i=$((i + 1))
  if [ "$variant" = swip ]; then
    name=swip
    log="$out/$i-$name.log"
    echo "competitive-bench: $i $name" >&2
    (cd "$SWIP" && DEVICE="$DEVICE" scripts/device.sh run "$cmd" -smp "$SMP" ${swip_cool[@]+"${swip_cool[@]}"} -exit) >"$log" 2>&1
    grep -a -E '^(WL |SWIPTERM_BOOT|SWIPTERM_RESULT|ERROR:)' "$log" >&2 || true
  else
    name=${variant%%=*} app=${variant#*=}
    [ "$name" != "$variant" ] && [ -d "$app" ] || { echo "expected NAME=APP: $variant" >&2; exit 2; }
    log="$out/$i-$name.log"
    echo "competitive-bench: $i $name" >&2
    xcrun devicectl device install app --device "$DEVICE" "$app" >/dev/null
    (cd "$H" && DEVICE="$DEVICE" DIRECT=1 PACK="$PACK" SMP="$SMP" QOS="${QOS:-}" \
      ${tiny_cool[@]+"${tiny_cool[@]}"} scripts/device.sh run "$cmd") >"$log" 2>&1
    grep -a TINYARM_RESULT "$log" >/dev/null || { echo "$name: missing TINYARM_RESULT" >&2; exit 1; }
    # Guest WL output is MTMUX-framed on devicectl. Pull the app's decoded log
    # for this run; its timestamp is the newest custom preset in the shared
    # results directory, including results preserved across app reinstalls.
    result_dir="$out/results-$i-$name"
    (cd "$H" && DEVICE="$DEVICE" scripts/device.sh results "$result_dir") >/dev/null
    python3 - "$result_dir" "$log" <<'PY'
import glob, os, sys
files = glob.glob(os.path.join(sys.argv[1], "custom-*.log"))
if not files:
    raise SystemExit("no decoded TinyARM workload log found")
latest = max(files, key=os.path.getmtime)
with open(latest, "rb") as guest, open(sys.argv[2], "ab") as out:
    guest_bytes = guest.read()
    out.write(b"\n" + guest_bytes)
    if guest_bytes and not guest_bytes.endswith(b"\n"):
        out.write(b"\n")
PY
    grep -a -E '^(WL |TINYARM_RESULT|ERROR:)' "$log" >&2 || true
  fi
  if ! python3 "$HERE/report.py" --check "$log" "${required[@]}"; then
    valid=0
    echo "$name: invalid workload records; continuing comparison to expose the failure" >&2
  fi
done
if ! python3 "$HERE/report.py" "$out" | tee "$out/report.txt"; then
  valid=0
fi
exit "$((1 - valid))"
