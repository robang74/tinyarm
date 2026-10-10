#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
TINYARM_DIR=${TINYARM_DIR:-"$SCRIPT_DIR"}
PROBE_DIR=${PROBE_DIR:-"$TINYARM_DIR/zig-out/guest-probes"}
TIMEOUT=${TIMEOUT:-300s}

GUEST_CMD='set -eu
cd /workspace
ran=0
for probe in tinyarm-probe-*; do
  if [ ! -x "$probe" ]; then
    continue
  fi
  "./$probe"
  ran=$((ran + 1))
done
if [ "$ran" -eq 0 ]; then
  echo "error: no executable probes found in /workspace" >&2
  exit 1
fi
printf "%s\n" "TINYARM_GUEST_PROBES_OK"'

if [ ! -d "$PROBE_DIR" ]; then
  echo "error: guest probe directory is missing: $PROBE_DIR" >&2
  echo "hint: run 'make guest-probes'" >&2
  exit 1
fi

workspace_dir=${TMPDIR:-/tmp}/tinyarm-guest-probes.$$/workspace
rm -rf "$workspace_dir"
mkdir -p "$workspace_dir"
cp -a "$PROBE_DIR"/. "$workspace_dir"/
trap 'rm -rf "$(dirname -- "$workspace_dir")"' EXIT HUP INT TERM

TIMEOUT="$TIMEOUT" WORKSPACE_DIR="$workspace_dir" CHECK_MARKERS=0 "$TINYARM_DIR/acceptance/microterm-aarch64-tinyarm.sh" "$GUEST_CMD"
