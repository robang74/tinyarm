#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TIMEOUT=${TIMEOUT:-180s}

GUEST_CMD='set -eu; cd /home/user; for phase in COLD HOT; do echo MICROTERM_BENCH_$phase; node test/benchmark.js; done'

output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-bench-wasmer.$$.output
rm -f "$output_file"
trap 'rm -f "$output_file"' EXIT HUP INT TERM

TIMEOUT="$TIMEOUT" CHECK_MARKERS=0 TINYARM_DIRECT="${TINYARM_DIRECT:-1}" \
  "$TINYARM_DIR/acceptance/microterm-aarch64-tinyarm-wasmer.sh" "$GUEST_CMD" | tee "$output_file"

grep -q '^MICROTERM_BENCH_COLD$' "$output_file"
grep -q '^MICROTERM_BENCH_HOT$' "$output_file"
completed_count=$(grep -c '^Benchmark complete\.$' "$output_file" || true)
if [ "$completed_count" -ne 2 ]; then
  echo "error: expected 2 completed benchmark runs, got $completed_count" >&2
  exit 1
fi
