#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TIMEOUT=${TIMEOUT:-600s}

GUEST_CMD='set -eu; cd /home/user; bun --version; for phase in COLD HOT; do echo MICROTERM_BUN_BENCH_$phase; bun test/benchmark.js; done'

output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-bun-bench.$$.output
rm -f "$output_file"
trap 'rm -f "$output_file"' EXIT HUP INT TERM

TIMEOUT="$TIMEOUT" CHECK_MARKERS=0 "$TINYARM_DIR/acceptance/microterm-aarch64-tinyarm.sh" "$GUEST_CMD" | tee "$output_file"

grep -q '^MICROTERM_BUN_BENCH_COLD$' "$output_file"
grep -q '^MICROTERM_BUN_BENCH_HOT$' "$output_file"
completed_count=$(grep -c '^Benchmark complete\.$' "$output_file" || true)
if [ "$completed_count" -ne 2 ]; then
  echo "error: expected 2 completed benchmark runs, got $completed_count" >&2
  exit 1
fi
if grep -q 'Illegal instruction' "$output_file"; then
  echo "error: guest reported Illegal instruction" >&2
  exit 1
fi
if grep -Eiq '(^|[^A-Z0-9_])(panic|Trace/breakpoint trap|Segmentation fault|Bus error|Aborted)([^A-Z0-9_]|$)' "$output_file"; then
  echo "error: guest reported a panic or fatal signal" >&2
  exit 1
fi
