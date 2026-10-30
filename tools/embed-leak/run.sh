#!/usr/bin/env bash
# Runs RUNS VMs one after another in one process through the C API, as the
# iOS app does, and prints the process's footprint after each; then the same
# under `leaks`. A footprint that keeps growing, or any leak, is a bug.
#
#   tools/embed-leak/run.sh CONFIG [RUNS]     (macOS; CONFIG: a pack's config)
#
# 2026-10-30: 2.9 MB after the first VM, 3.5 MB after 50, no leaks.
set -euo pipefail
ROOT=$(cd "$(dirname "$0")/../.." && pwd)
OUT=${OUT:-$ROOT/.zig-cache/embed-leak}
config=$(cd "$(dirname "$1")" && pwd)/$(basename "$1")
runs=${2:-50}
(cd "$ROOT" && zig build lib -Doptimize=ReleaseFast --prefix "$OUT")
clang -O2 -I "$OUT/include" "$ROOT/tools/embed-leak/harness.c" "$OUT/lib/libtinyarm.a" -o "$OUT/harness" 2>/dev/null
cd "$(dirname "$config")"
"$OUT/harness" "$config" "$runs" 2>/dev/null | grep -a -E '^(start|run)'
MallocStackLogging=1 leaks --atExit -- "$OUT/harness" "$config" 3 2>/dev/null | grep -a -E 'leaks for|^Leak'
