#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'EOF'
USAGE: ./run-microterm-shell-tinyarm.sh [workspace-dir]

Boots the AArch64 microterm image normally and attaches to the first getty VT.
The image entrypoint starts init, which spawns gettys on hvc0..hvc7;
[workspace-dir] is mounted as /workspace in the guest. The default workspace is
./var.

Environment:
  IMAGE_DIR       AArch64 microterm image directory
  PACK_DIR        image pack directory (default: $IMAGE_DIR/pack)
  TINYARM         tinyarm binary path
  WORKSPACE_DIR   host workspace directory
  TINYARM_NET     network mode (default: wsproxy=$WSPROXY_ENDPOINT; set to none to disable)
  VM_MAC          guest MAC address (default: 02:00:00:00:00:02)
  WSPROXY_ENDPOINT
                  wsproxy host:port (default: localhost:8888)
  TIMEOUT         optional timeout(1) duration, e.g. 5m
  GUEST_CMD       optional command override; runs /bin/sh -c "$GUEST_CMD" instead of image init
EOF
}

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-"$SCRIPT_DIR"}
IMAGE_DIR=${IMAGE_DIR:-"$TINYARM_DIR/zig-out/layers/aarch64"}
PACK_DIR=${PACK_DIR:-"$IMAGE_DIR/pack"}
TINYARM=${TINYARM:-"$TINYARM_DIR/zig-out/bin/tinyarm"}
WSPROXY_ENDPOINT=${WSPROXY_ENDPOINT:-localhost:8888}
TINYARM_NET=${TINYARM_NET:-"wsproxy=$WSPROXY_ENDPOINT"}
VM_MAC=${VM_MAC:-02:00:00:00:00:02}
if [ -z "${INPUT_CHANNEL+x}" ]; then
  if [ -n "${GUEST_CMD:-}" ]; then
    INPUT_CHANNEL=0
  else
    INPUT_CHANNEL=1
  fi
fi

network_enabled() {
  [ "$TINYARM_NET" != "none" ] && [ "$TINYARM_NET" != "off" ] && [ "$TINYARM_NET" != "disabled" ]
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  usage
  exit 0
fi

if [ "$#" -gt 1 ]; then
  usage >&2
  exit 2
fi

workspace_input=${WORKSPACE_DIR:-${1:-"$TINYARM_DIR/var"}}
case "$workspace_input" in
  /*) ;;
  *) workspace_input="$(pwd)/$workspace_input" ;;
esac
mkdir -p "$workspace_input"
WORKSPACE_DIR=$(CDPATH= cd -- "$workspace_input" && pwd -P)

if [ ! -x "$TINYARM" ]; then
  echo "error: tinyarm is missing or not executable: $TINYARM" >&2
  echo "hint: run 'make' first" >&2
  exit 1
fi

if ! command -v bwrap >/dev/null 2>&1; then
  echo "error: bwrap is required" >&2
  exit 1
fi

if ! command -v perl >/dev/null 2>&1; then
  echo "error: perl is required to decode TinyARM mux output" >&2
  exit 1
fi

if [ ! -f "$PACK_DIR/config" ]; then
  echo "error: AArch64 TinyARM image pack is missing: $PACK_DIR/config" >&2
  echo "hint: run 'make microterm-pack-aarch64'" >&2
  exit 1
fi
PACK_DIR=$(CDPATH= cd -- "$PACK_DIR" && pwd -P)

if [ -n "${TIMEOUT:-}" ] && [ "$TIMEOUT" != "0" ] && ! command -v timeout >/dev/null 2>&1; then
  echo "error: timeout is required when TIMEOUT is set" >&2
  exit 1
fi

status_file=${TMPDIR:-/tmp}/microterm-shell-tinyarm.$$.status
rm -f "$status_file"

old_stty=
restore_tty() {
  if [ -n "$old_stty" ]; then
    stty "$old_stty" 2>/dev/null || true
  fi
}

cleanup() {
  restore_tty
  rm -f "$status_file"
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

if [ -t 0 ]; then
  if ! command -v stty >/dev/null 2>&1; then
    echo "error: stty is required for interactive terminal input" >&2
    exit 1
  fi
  old_stty=$(stty -g)
  stty -echo -icanon -icrnl min 1 time 0 intr undef quit undef susp undef start undef stop undef
fi

bwrap_args=(
  --tmpfs /
  --proc /proc
  --dev-bind /dev /dev
  --ro-bind /usr /usr
  --ro-bind /bin /bin
  --ro-bind /etc /etc
)

for dir in /lib /lib64 /home; do
  if [ -e "$dir" ]; then
    bwrap_args+=(--ro-bind "$dir" "$dir")
  fi
done

bwrap_args+=(
  --dir /workspace
  --bind "$WORKSPACE_DIR" /workspace
  --dir /pack
  --bind "$PACK_DIR" /pack
  --chdir /
  "$TINYARM"
)

if network_enabled; then
  bwrap_args+=(
    -net "$TINYARM_NET"
    -mac "$VM_MAC"
  )
fi

bwrap_args+=(
  -console-channel "$INPUT_CHANNEL"
  -mount workspace
)

if [ -n "${GUEST_CMD:-}" ]; then
  bwrap_args+=(
    -entrypoint /bin/sh --
    -c "$GUEST_CMD"
  )
fi

run_cmd=(bwrap "${bwrap_args[@]}")
if [ -n "${TIMEOUT:-}" ] && [ "$TIMEOUT" != "0" ]; then
  run_cmd=(timeout --foreground "$TIMEOUT" "${run_cmd[@]}")
fi

echo "microterm tinyarm shell: host workspace $WORKSPACE_DIR -> guest /workspace" >&2
if [ -n "${GUEST_CMD:-}" ]; then
  echo "microterm tinyarm shell: GUEST_CMD override active; image init is bypassed" >&2
else
  echo "microterm tinyarm shell: booting image entrypoint with init/gettys" >&2
fi
echo "microterm tinyarm shell: muxing boot logs and channel $INPUT_CHANNEL" >&2
echo "microterm tinyarm shell: keyboard input attached to channel $INPUT_CHANNEL" >&2
if network_enabled; then
  echo "microterm tinyarm shell: network $TINYARM_NET mac $VM_MAC" >&2
else
  echo "microterm tinyarm shell: network disabled" >&2
fi
echo "microterm tinyarm shell: run 'poweroff' in the guest to stop the VM" >&2

set +e
{
  "${run_cmd[@]}" 2>&1
  printf '%s\n' "$?" > "$status_file"
} | TINYARM_SHELL_CHANNEL="$INPUT_CHANNEL" TINYARM_GUEST_CMD_ACTIVE="${GUEST_CMD:+1}" perl -Mbytes -ne '
BEGIN {
  $| = 1;
  $shell = $ENV{"TINYARM_SHELL_CHANNEL"} // "1";
  $guest_cmd = ($ENV{"TINYARM_GUEST_CMD_ACTIVE"} // "") ne "";
  $boot_done = 0;
}

if (/\x1eMTMUX1\|D\|(\d+)\|([0-9a-fA-F]*)/) {
  $ch = $1;
  $s = pack("H*", $2);
} else {
  $s = $_;
  $s =~ s/\r//g;
  print $s;
  next;
}

if ($guest_cmd) {
  next if $ch ne $shell;
  $s =~ s/\r//g;
  print $s;
  next;
}

if ($ch eq $shell) {
  $s =~ s/\r//g;
  print $s;
  next;
}

if ($ch eq "0" && !$boot_done) {
  $handoff = index($s, "init: about to wait on exec fifo");
  $docker = index($s, "[DOCKER]");
  if ($handoff >= 0) {
    $s = substr($s, 0, $handoff + length("init: about to wait on exec fifo"));
    $boot_done = 1;
  } elsif ($docker >= 0) {
    $s = substr($s, 0, $docker + length("[DOCKER]"));
    $boot_done = 1;
  } else {
    $login = index($s, "login:");
    if ($login >= 0) {
      $s = substr($s, 0, $login);
      $boot_done = 1;
    }
  }
  $s =~ s/\r//g;
  print $s if length($s);
}
'
decode_status=${PIPESTATUS[1]}
set -e

if [ "$decode_status" -ne 0 ]; then
  exit "$decode_status"
fi

if [ ! -f "$status_file" ]; then
  exit 1
fi

exit "$(cat "$status_file")"
