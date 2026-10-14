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
  GUEST_CMD='echo TINYARM_AARCH64_BOOT_OK; uname -m; cat /etc/alpine-release'
  CHECK_MARKERS=${CHECK_MARKERS:-1}
fi

if [ ! -x "$TINYARM" ]; then
  echo "error: tinyarm is missing or not executable: $TINYARM" >&2
  exit 1
fi

# Linux sandboxes the run with bwrap so the pack appears at /pack. Hosts
# without bwrap (macOS) run tinyarm directly from a scratch run directory.
if [ -z "${TINYARM_SANDBOX:-}" ]; then
  if command -v bwrap >/dev/null 2>&1; then TINYARM_SANDBOX=bwrap; else TINYARM_SANDBOX=none; fi
fi

for tool in timeout perl; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required (macOS: brew install coreutils)" >&2
    exit 1
  fi
done
if [ "$TINYARM_SANDBOX" = bwrap ] && ! command -v bwrap >/dev/null 2>&1; then
  echo "error: bwrap is required" >&2
  exit 1
fi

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
# TINYARM_DIRECT=1: run the command in a chroot instead of a runc container.
[ "${TINYARM_DIRECT:-0}" != 1 ] || TINYARM_ARGS+=(-direct)
# TINYARM_SMP=N: emulate N cores (tinyarm -smp N).
[ -z "${TINYARM_SMP:-}" ] || TINYARM_ARGS+=(-smp "$TINYARM_SMP")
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
status_file=${TMPDIR:-/tmp}/tinyarm-aarch64.$$.status
output_file=${TMPDIR:-/tmp}/tinyarm-aarch64.$$.output
run_dir=
rm -f "$status_file" "$output_file"
trap 'rm -f "$status_file" "$output_file"; [ -z "$run_dir" ] || rm -rf "$run_dir"' EXIT HUP INT TERM

if [ "$TINYARM_SANDBOX" = none ]; then
  # tinyarm serves ./pack and ./workspace over 9p from its cwd, so run from a
  # scratch dir that provides them.
  run_dir=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-run.XXXXXX")
  ln -s "$PACK_DIR" "$run_dir/pack"
  run_config=$PACK_DIR/config
  if grep -q '"/pack/' "$PACK_DIR/config"; then
    # Packs built before relative config paths name /pack/... absolutely.
    run_config=$run_dir/tinyarm.config
    sed "s#\"/pack/#\"$PACK_DIR/#g" "$PACK_DIR/config" > "$run_config"
  fi
  run_cwd=$run_dir
  if [ -n "${WORKSPACE_DIR:-}" ]; then
    if [ "$(basename -- "$WORKSPACE_DIR")" != workspace ]; then
      echo "error: without bwrap, WORKSPACE_DIR must be a directory named 'workspace': $WORKSPACE_DIR" >&2
      exit 1
    fi
    run_cwd=$(dirname -- "$WORKSPACE_DIR")
    [ -e "$run_cwd/pack" ] || ln -s "$PACK_DIR" "$run_cwd/pack"
  fi
  TINYARM_ARGS=(-config "$run_config" "${TINYARM_ARGS[@]}")
fi

run_tinyarm() {
  if [ "$TINYARM_SANDBOX" = none ]; then
    (cd "$run_cwd" && exec timeout "$TIMEOUT" "$TINYARM" "$@")
  else
    timeout "$TIMEOUT" bwrap \
      "${BWRAP_ARGS[@]}" \
      --bind "$(dirname -- "$SNAPSHOT_FILE")" "$(dirname -- "$SNAPSHOT_FILE")" \
      --chdir /tinyarm \
      "$TINYARM" \
      "$@"
  fi
}

# SNAPSHOT=<file>: resume from a machine snapshot instead of booting. The
# snapshot is taken first (boot to init's handshake) when the file is missing,
# after running SNAPSHOT_WARMUP in the guest when that is set.
SNAPSHOT_FILE=${SNAPSHOT:-/tmp/tinyarm-no-snapshot}
if [ -n "${SNAPSHOT:-}" ]; then
  case "$SNAPSHOT" in /*) ;; *) echo "error: SNAPSHOT must be an absolute path" >&2; exit 1 ;; esac
  if [ ! -s "$SNAPSHOT" ]; then
    warmup=()
    [ -z "${SNAPSHOT_WARMUP:-}" ] || warmup=(-snapshot-warmup "$SNAPSHOT_WARMUP")
    run_tinyarm "${TINYARM_ARGS[@]}" -snapshot-save "$SNAPSHOT" ${warmup[@]+"${warmup[@]}"} </dev/null
  fi
  TINYARM_ARGS+=(-snapshot "$SNAPSHOT")
fi
TINYARM_ARGS+=(-entrypoint /bin/sh -- -c "$GUEST_CMD")

set +e
{
  run_tinyarm "${TINYARM_ARGS[@]}" </dev/null 2>&1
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
