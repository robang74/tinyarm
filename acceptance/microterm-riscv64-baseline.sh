#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
BASELINE_TINYEMU_DIR=${BASELINE_TINYEMU_DIR:-/home/xlab/dev/layers/tinyemu-zig}
IMAGE_DIR=${IMAGE_DIR:-"$TINYARM_DIR/zig-out/layers/riscv64"}
if [ ! -f "$IMAGE_DIR/pack/config" ]; then
  IMAGE_DIR=${RISCV64_IMAGE_DIR:-/home/xlab/dev/vibecodex/TinyEMU-iOS/Build/layers/microterm}
fi
PACK_DIR=${PACK_DIR:-"$IMAGE_DIR/pack"}
TEMU_ZIG=${TEMU_ZIG:-"$BASELINE_TINYEMU_DIR/zig-out/bin/temu-zig"}
TIMEOUT=${TIMEOUT:-90s}

if [ "$#" -gt 0 ]; then
  GUEST_CMD=$*
  CHECK_MARKERS=${CHECK_MARKERS:-0}
else
  GUEST_CMD='echo TINYEMU_RISCV64_BASELINE_BOOT_OK; uname -m; cat /etc/alpine-release'
  CHECK_MARKERS=${CHECK_MARKERS:-1}
fi

if [ ! -x "$TEMU_ZIG" ]; then
  echo "error: baseline temu-zig is missing or not executable: $TEMU_ZIG" >&2
  echo "hint: build it with: cd $BASELINE_TINYEMU_DIR && zig build" >&2
  exit 1
fi

for tool in timeout bwrap perl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required" >&2
    exit 1
  fi
done

if [ ! -f "$PACK_DIR/config" ]; then
  echo "error: RISC-V TinyEMU image pack is missing: $PACK_DIR/config" >&2
  echo "hint: run: make microterm-pack-riscv64" >&2
  exit 1
fi

status_file=${TMPDIR:-/tmp}/tinyarm-riscv64-baseline.$$.status
output_file=${TMPDIR:-/tmp}/tinyarm-riscv64-baseline.$$.output
rm -f "$status_file" "$output_file"
trap 'rm -f "$status_file" "$output_file"' EXIT HUP INT TERM

set +e
{
  timeout "$TIMEOUT" bwrap \
    --tmpfs / \
    --proc /proc \
    --dev-bind /dev /dev \
    --ro-bind /usr /usr \
    --ro-bind /lib /lib \
    --ro-bind /lib64 /lib64 \
    --ro-bind /bin /bin \
    --ro-bind /etc /etc \
    --ro-bind /home /home \
    --dir /pack \
    --bind "$PACK_DIR" /pack \
    --chdir "$IMAGE_DIR" \
    "$TEMU_ZIG" \
    -no-stdin \
    -entrypoint /bin/sh -- \
    -c "$GUEST_CMD" \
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
  grep -q 'TINYEMU_RISCV64_BASELINE_BOOT_OK' "$output_file"
  grep -q '^riscv64$' "$output_file"
  grep -Eq '^3\.[0-9]+\.[0-9]+$' "$output_file"
fi
