#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
IMAGE_DIR=${IMAGE_DIR:-"$TINYARM_DIR/zig-out/layers/aarch64"}
PACK_DIR=${PACK_DIR:-"$IMAGE_DIR/pack"}
TINYARM_WASM=${TINYARM_WASM:-"$TINYARM_DIR/zig-out/wasmtime/tinyarm.wasm"}
WASMTIME=${WASMTIME:-wasmtime}
TIMEOUT=${TIMEOUT:-120s}
TINYARM_NET=${TINYARM_NET:-}

network_enabled() {
  [ -n "$TINYARM_NET" ] && [ "$TINYARM_NET" != "none" ] && [ "$TINYARM_NET" != "off" ] && [ "$TINYARM_NET" != "disabled" ]
}

if [ "$#" -gt 0 ]; then
  GUEST_CMD=$*
  CHECK_MARKERS=${CHECK_MARKERS:-0}
else
  GUEST_CMD='echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release'
  CHECK_MARKERS=${CHECK_MARKERS:-1}
fi

if [ ! -f "$TINYARM_WASM" ]; then
  echo "error: tinyarm WASI artifact is missing: $TINYARM_WASM" >&2
  echo "hint: run: make wasmtime-wasi" >&2
  exit 1
fi

for tool in timeout perl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required" >&2
    exit 1
  fi
done
if ! command -v "$WASMTIME" >/dev/null 2>&1 && [ ! -x "$WASMTIME" ]; then
  echo "error: wasmtime is required: $WASMTIME" >&2
  exit 1
fi

if [ ! -f "$PACK_DIR/config" ]; then
  echo "error: AArch64 TinyARM image pack is missing: $PACK_DIR/config" >&2
  echo "hint: run: make microterm-pack-aarch64" >&2
  exit 1
fi

if network_enabled; then
  echo "error: TinyARM networking is not supported by the WASI/Wasmtime artifact" >&2
  exit 1
fi

WASMTIME_ARGS=(--dir "$IMAGE_DIR::.")
TINYARM_ARGS=(-no-stdin)
workspace_stage=
workspace_stage_created=
status_file=
output_file=
cleanup() {
  rm -f "$status_file" "$output_file"
  if [ -n "$workspace_stage_created" ]; then
    rm -rf "$workspace_stage"
  fi
}
trap cleanup EXIT HUP INT TERM
if [ -n "${WASMTIME_PROFILE:-}" ]; then
  WASMTIME_ARGS+=(--profile "$WASMTIME_PROFILE")
fi
if [ -n "${WASMTIME_OPTIMIZE:-}" ]; then
  WASMTIME_ARGS+=(--optimize "$WASMTIME_OPTIMIZE")
fi
if [ -n "${WASMTIME_CODEGEN:-}" ]; then
  WASMTIME_ARGS+=(--codegen "$WASMTIME_CODEGEN")
fi
if [ -n "${WASMTIME_DEBUG:-}" ]; then
  WASMTIME_ARGS+=(--debug "$WASMTIME_DEBUG")
fi
for env_name in TINYARM_PROFILE TINYARM_INSN_PROFILE TINYARM_MAX_STEPS TINYARM_TRACE_EXECVE TINYARM_TRACE_SYSCALLS TINYARM_TRACE_USER TINYARM_DUMP_EXIT TINYARM_SYMBOL_MAP; do
  if [ -n "${!env_name:-}" ]; then
    WASMTIME_ARGS+=(--env "$env_name=${!env_name}")
  fi
done
workspace_stage="$IMAGE_DIR/workspace"
if [ -n "${WORKSPACE_DIR:-}" ] && [ -e "$workspace_stage" ]; then
  echo "error: staged Wasmtime workspace already exists: $workspace_stage" >&2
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

status_file=${TMPDIR:-/tmp}/tinyarm-aarch64-wasmtime.$$.status
output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-wasmtime.$$.output
rm -f "$status_file" "$output_file"

set +e
{
  timeout "$TIMEOUT" "$WASMTIME" run \
    "${WASMTIME_ARGS[@]}" \
    "$TINYARM_WASM" \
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

if [ ! -f "$status_file" ]; then
  exit 1
fi
run_status=$(cat "$status_file")
if [ "$run_status" -ne 0 ]; then
  exit "$run_status"
fi

if [ "$CHECK_MARKERS" = 1 ]; then
  grep -q 'TINYARM_AARCH64_BOOT_OK' "$output_file"
  grep -q '^aarch64$' "$output_file"
  grep -Eq '^3[.][0-9]+[.][0-9]+' "$output_file"
fi
