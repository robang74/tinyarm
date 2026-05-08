#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
IMAGE_DIR=${IMAGE_DIR:-"$TINYARM_DIR/zig-out/layers/aarch64"}
PACK_DIR=${PACK_DIR:-"$IMAGE_DIR/pack"}
TINYARM=${TINYARM:-"$TINYARM_DIR/zig-out/bin/tinyarm"}
TIMEOUT=${TIMEOUT:-120s}
WSPROXY_ENDPOINT=${WSPROXY_ENDPOINT:-localhost:8888}
TINYARM_NET=${TINYARM_NET:-}
VM_MAC=${VM_MAC:-02:00:00:00:00:02}

network_enabled() {
  [ -n "$TINYARM_NET" ] && [ "$TINYARM_NET" != "none" ] && [ "$TINYARM_NET" != "off" ] && [ "$TINYARM_NET" != "disabled" ]
}

if [ "$#" -gt 0 ]; then
  GUEST_CMD=$*
  CHECK_MARKERS=${CHECK_MARKERS:-0}
else
  GUEST_CMD='echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/os-release'
  CHECK_MARKERS=${CHECK_MARKERS:-1}
fi

if [ ! -x "$TINYARM" ]; then
  echo "error: tinyarm is missing or not executable: $TINYARM" >&2
  exit 1
fi

for tool in timeout bwrap perl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required" >&2
    exit 1
  fi
done

if [ ! -f "$PACK_DIR/config" ]; then
  echo "error: AArch64 TinyARM image pack is missing: $PACK_DIR/config" >&2
  echo "hint: run: make microterm-pack-aarch64" >&2
  exit 1
fi

BWRAP_ARGS=(
  --tmpfs /
  --proc /proc
  --dev-bind /dev /dev
  --ro-bind /usr /usr
  --ro-bind /lib /lib
  --ro-bind /lib64 /lib64
  --ro-bind /bin /bin
  --ro-bind /etc /etc
  --ro-bind /home /home
  --dir /pack
  --bind "$PACK_DIR" /pack
  --dir /tinyarm
  --dir /tinyarm/pack
  --bind "$PACK_DIR" /tinyarm/pack
)

TINYARM_ARGS=(-no-stdin)
if [ -n "${WORKSPACE_DIR:-}" ]; then
  BWRAP_ARGS+=(--dir /tinyarm/workspace --bind "$WORKSPACE_DIR" /tinyarm/workspace)
  TINYARM_ARGS+=(-mount workspace)
fi
if [ -n "${CONSOLE_INPUT:-}" ]; then
  TINYARM_ARGS+=(-console-input "$CONSOLE_INPUT")
fi
if network_enabled; then
  TINYARM_ARGS+=(-net "$TINYARM_NET" -mac "$VM_MAC")
fi
TINYARM_ARGS+=(-entrypoint /bin/sh -- -c "$GUEST_CMD")

status_file=${TMPDIR:-/tmp}/tinyarm-aarch64.$$.status
output_file=${TMPDIR:-/tmp}/tinyarm-aarch64.$$.output
rm -f "$status_file" "$output_file"
trap 'rm -f "$status_file" "$output_file"' EXIT HUP INT TERM

set +e
{
  timeout "$TIMEOUT" bwrap \
    "${BWRAP_ARGS[@]}" \
    --chdir /tinyarm \
    "$TINYARM" \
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
  grep -q '^ID=debian$' "$output_file"
  grep -q 'Debian GNU/Linux' "$output_file"
fi
