#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
IMAGE_DIR=${IMAGE_DIR:-"$TINYARM_DIR/zig-out/layers/aarch64"}
PACK_DIR=${PACK_DIR:-"$IMAGE_DIR/pack"}
TINYARM_WASM=${TINYARM_WASM:-"$TINYARM_DIR/zig-out/wasmtime/tinyarm.wasm"}
WASMER=${WASMER:-wasmer}
TIMEOUT=${TIMEOUT:-120s}

if [ "$#" -gt 0 ]; then
  GUEST_CMD=$*
  CHECK_MARKERS=${CHECK_MARKERS:-0}
else
  GUEST_CMD='echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release'
  CHECK_MARKERS=${CHECK_MARKERS:-1}
fi

if [ ! -f "$TINYARM_WASM" ]; then
  echo "error: tinyarm WASI artifact is missing: $TINYARM_WASM" >&2
  echo "hint: run: zig build wasmtime-wasi" >&2
  exit 1
fi

for tool in timeout perl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required" >&2
    exit 1
  fi
done
if ! command -v "$WASMER" >/dev/null 2>&1 && [ ! -x "$WASMER" ]; then
  echo "error: wasmer is required: $WASMER" >&2
  exit 1
fi

if [ ! -f "$PACK_DIR/config" ]; then
  echo "error: AArch64 TinyARM image pack is missing: $PACK_DIR/config" >&2
  exit 1
fi

WASMER_ARGS=(--volume "$IMAGE_DIR:/" --cwd /)
TINYARM_ARGS=(-no-stdin)
[ "${TINYARM_DIRECT:-0}" != 1 ] || TINYARM_ARGS+=(-direct)
for env_name in TINYARM_PROFILE TINYARM_INSN_PROFILE TINYARM_MAX_STEPS TINYARM_DUMP_EXIT TINYARM_JIT_STATS; do
  if [ -n "${!env_name:-}" ]; then
    WASMER_ARGS+=(--env "$env_name=${!env_name}")
  fi
done

workspace_stage="$IMAGE_DIR/workspace"
workspace_stage_created=
status_file=${TMPDIR:-/tmp}/tinyarm-aarch64-wasmer.$$.status
output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-wasmer.$$.output
rm -f "$status_file" "$output_file"
cleanup() {
  rm -f "$status_file" "$output_file"
  if [ -n "$workspace_stage_created" ]; then
    rm -rf "$workspace_stage"
  fi
}
trap cleanup EXIT HUP INT TERM

if [ -n "${WORKSPACE_DIR:-}" ] && [ -e "$workspace_stage" ]; then
  echo "error: staged workspace already exists: $workspace_stage" >&2
  exit 1
fi
if [ ! -e "$workspace_stage" ]; then
  mkdir -p "$workspace_stage"
  workspace_stage_created=1
fi
if [ -n "${WORKSPACE_DIR:-}" ]; then
  cp -a "$WORKSPACE_DIR/." "$workspace_stage/"
  TINYARM_ARGS+=(-mount workspace)
fi
if [ -n "${CONSOLE_INPUT:-}" ]; then
  TINYARM_ARGS+=(-console-input "$CONSOLE_INPUT")
fi
TINYARM_ARGS+=(-entrypoint /bin/sh -- -c "$GUEST_CMD")

set +e
{
  timeout "$TIMEOUT" "$WASMER" run \
    "${WASMER_ARGS[@]}" \
    "$TINYARM_WASM" \
    -- \
    "${TINYARM_ARGS[@]}" \
    </dev/null \
    2>&1
  printf '%s\n' "$?" > "$status_file"
} | perl -Mbytes -ne 'BEGIN { $| = 1 } if (/\x1eMTMUX1\|D\|\d+\|([0-9a-fA-F]*)/) { $s = pack("H*", $1); } else { $s = $_; } $s =~ s/\r//g; print $s' | tee "$output_file"
decode_status=$?
set -e

if [ "$decode_status" -ne 0 ]; then
  exit "$decode_status"
fi

run_status=1
if [ -s "$status_file" ]; then
  run_status=$(cat "$status_file")
fi
if [ "$run_status" -ne 0 ]; then
  echo "error: wasmer exited with status $run_status" >&2
  exit "$run_status"
fi

if [ "$CHECK_MARKERS" = 1 ]; then
  grep -q '^TINYARM_AARCH64_BOOT_OK$' "$output_file"
  grep -q '^aarch64$' "$output_file"
fi
