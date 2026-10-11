#!/usr/bin/env bash
# Snapshot gate: boot to init's handshake and save the machine, then pass the
# boot gate twice by resuming that snapshot. Resuming maps the snapshot
# copy-on-write, so it must leave the file unchanged.
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-snapshot.XXXXXX")
trap 'rm -rf "$work"' EXIT HUP INT TERM
export SNAPSHOT="$work/vm.snap"

checksum() { cksum < "$SNAPSHOT"; }

bash "$SCRIPT_DIR/microterm-aarch64-tinyarm.sh" >/dev/null
[ -s "$SNAPSHOT" ] || { echo "error: no snapshot written" >&2; exit 1; }
before=$(checksum)
bash "$SCRIPT_DIR/microterm-aarch64-tinyarm.sh" >/dev/null
output=$(bash "$SCRIPT_DIR/microterm-aarch64-tinyarm.sh" 'echo resumed > /tmp/probe; cat /tmp/probe')
grep -qx resumed <<<"$output" || { echo "error: resumed guest did not run the command" >&2; exit 1; }
[ "$(checksum)" = "$before" ] || { echo "error: resuming modified the snapshot" >&2; exit 1; }
cold_size=$(du -h "$SNAPSHOT" | cut -f1 | tr -d " ")

# A warm snapshot: init runs a command first, then waits for the next one.
export SNAPSHOT="$work/warm.snap" SNAPSHOT_WARMUP='echo warming > /dev/null; ls /usr/bin > /dev/null'
bash "$SCRIPT_DIR/microterm-aarch64-tinyarm.sh" >/dev/null
output=$(bash "$SCRIPT_DIR/microterm-aarch64-tinyarm.sh" 'echo resumed-warm')
grep -qx resumed-warm <<<"$output" || { echo "error: warm snapshot did not run the command" >&2; exit 1; }
# Direct mode (no runc) from the warm snapshot.
output=$(TINYARM_DIRECT=1 bash "$SCRIPT_DIR/microterm-aarch64-tinyarm.sh" 'echo resumed-direct; cat /etc/alpine-release')
grep -qx resumed-direct <<<"$output" || { echo "error: direct run did not run the command" >&2; exit 1; }
echo "snapshot gate: ok ($cold_size on disk, warm $(du -h "$SNAPSHOT" | cut -f1 | tr -d " "))"
