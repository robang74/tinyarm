#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TIMEOUT=${TIMEOUT:-300s}

GUEST_CMD='set -eu
cd /home/user
printf "%s\n" "MICROTERM_BENCH_COLD"
node ./test/benchmark.js
printf "%s\n" "MICROTERM_BENCH_HOT"
node ./test/benchmark.js'

output_file=${TMPDIR:-/tmp}/tinyarm-riscv64-baseline-bench.$$.output
rm -f "$output_file"
trap 'rm -f "$output_file"' EXIT HUP INT TERM

TIMEOUT="$TIMEOUT" CHECK_MARKERS=0 "$TINYARM_DIR/acceptance/microterm-riscv64-baseline.sh" "$GUEST_CMD" | tee "$output_file"

grep -q '^MICROTERM_BENCH_COLD$' "$output_file"
grep -q '^MICROTERM_BENCH_HOT$' "$output_file"
completed_count=$(grep -c '^Benchmark complete\.$' "$output_file" || true)
if [ "$completed_count" -ne 2 ]; then
  echo "error: expected 2 completed benchmark runs, got $completed_count" >&2
  exit 1
fi
