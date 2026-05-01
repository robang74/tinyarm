#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TIMEOUT=${TIMEOUT:-600s}
BUN_TARGET=${BUN_TARGET:-linux-aarch64-musl}
BUN_VERSION=${BUN_VERSION:-latest}
BUN_INSTALL_URL=${BUN_INSTALL_URL:-https://bun.com/install}
BUN_ARTIFACT_URL=${BUN_ARTIFACT_URL:-}

for tool in curl unzip; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required" >&2
    exit 1
  fi
done

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-wasmtime-bun-bench.XXXXXX")
output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-bun-bench-wasmtime.$$.output
rm -f "$output_file"
trap 'rm -rf "$work_dir"; rm -f "$output_file"' EXIT HUP INT TERM

install_script="$work_dir/bun-install.sh"
zip_file="$work_dir/bun.zip"
extract_dir="$work_dir/extract"
workspace_dir="$work_dir/workspace"

mkdir -p "$extract_dir" "$workspace_dir"

curl -fsSL "$BUN_INSTALL_URL" -o "$install_script"

if [ -z "$BUN_ARTIFACT_URL" ]; then
  if [ "$BUN_VERSION" = latest ]; then
    BUN_ARTIFACT_URL="https://github.com/oven-sh/bun/releases/latest/download/bun-$BUN_TARGET.zip"
  else
    BUN_ARTIFACT_URL="https://github.com/oven-sh/bun/releases/download/$BUN_VERSION/bun-$BUN_TARGET.zip"
  fi
fi

curl --fail --location --output "$zip_file" "$BUN_ARTIFACT_URL"
unzip -oqd "$extract_dir" "$zip_file"

bun_path="$extract_dir/bun-$BUN_TARGET/bun"
if [ ! -f "$bun_path" ]; then
  echo "error: expected Bun binary is missing from archive: bun-$BUN_TARGET/bun" >&2
  exit 1
fi
cp "$bun_path" "$workspace_dir/bun"
chmod 0755 "$workspace_dir/bun"

GUEST_CMD='set -eu; cp /workspace/bun /tmp/bun; chmod 0755 /tmp/bun; /tmp/bun --version; cd /home/user; for phase in COLD HOT; do echo MICROTERM_BUN_BENCH_$phase; /tmp/bun test/benchmark.js; done'

TIMEOUT="$TIMEOUT" \
  WORKSPACE_DIR="$workspace_dir" \
  CHECK_MARKERS=0 \
  "$TINYARM_DIR/acceptance/microterm-aarch64-tinyarm-wasmtime.sh" "$GUEST_CMD" | tee "$output_file"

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
