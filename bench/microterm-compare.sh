#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

run_case() {
  local name=$1
  shift
  local start end ms
  start=$(date +%s%N)
  "$@"
  end=$(date +%s%N)
  ms=$(( (end - start) / 1000000 ))
  printf 'microterm_compare\t%s\twall_ms\t%s\n' "$name" "$ms"
}

run_case riscv64-baseline "$SCRIPT_DIR/microterm-bench-riscv64-baseline.sh"
run_case aarch64-tinyarm "$SCRIPT_DIR/microterm-bench-aarch64-tinyarm.sh"
