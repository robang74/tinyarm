#!/usr/bin/env bash
# Boots the microterm pack with the command run directly (no runc: tinyarm
# -direct, or a pack built with NO_RUNC=true) and checks what the direct path
# promises inside the guest:
#   - the root is entered with pivot_root, so user namespaces work
#     (`unshare -U`, bubblewrap with a fresh /proc as an unprivileged user);
#   - /proc is a fresh, unmasked procfs; /dev has a private devpts instance,
#     /dev/ptmx, /dev/shm; sysfs is read-only; cgroup2 is mounted;
#   - sudo can allocate a pty (Alpine sudo's use_pty) under a terminal;
#   - the command runs in its own session and cgroup.
# The pack's image needs bubblewrap, sudo (user "user", NOPASSWD) and
# util-linux's script and unshare, as the microterm image has.
#
#   TINYARM_DIRECT=1 by default; TINYARM_DIRECT=0 relies on the pack (NO_RUNC).
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TIMEOUT=${TIMEOUT:-240s}

GUEST_CMD='set -u
fail() { echo "TINYARM_DIRECT_FAIL: $*"; exit 1; }
m=/proc/self/mounts
grep -q "^proc /proc proc " $m || fail "no procfs on /proc"
grep -q " /proc/[a-z]" $m && fail "submounts mask /proc: $(grep " /proc/" $m)"
grep -q " /dev/pts devpts .*ptmxmode=666" $m || fail "no private devpts on /dev/pts"
grep -q " /dev/ptmx " $m || fail "/dev/ptmx is not the devpts instance ptmx"
grep -q " /dev/shm tmpfs " $m || fail "no /dev/shm"
grep -q "^sysfs /sys sysfs ro," $m || fail "sysfs is not read-only"
grep -q " /sys/fs/cgroup cgroup2 " $m || fail "no cgroup2"
test -c /dev/hvc0 || fail "no /dev/hvc0"
case "$(cat /proc/self/cgroup)" in 0::/*/[0-9]*) ;; *) fail "not in a run cgroup: $(cat /proc/self/cgroup)" ;; esac
echo TINYARM_DIRECT_MOUNTS_OK
unshare -U true || fail "unshare -U"
su user -s /bin/sh -c "bwrap --unshare-user --unshare-pid --ro-bind / / --proc /proc true" || fail "bwrap as user"
n=$(su user -s /bin/sh -c "bwrap --unshare-user --unshare-pid --ro-bind / / --proc /proc ls /proc" | grep -c "^[0-9]")
[ "$n" -le 3 ] || fail "bwrap /proc shows $n processes, not a procfs of its own PID namespace"
echo TINYARM_DIRECT_USERNS_OK
su user -s /bin/sh -c "script -qec \"sudo -n true\" /dev/null" || fail "sudo -n true under a pty"
out=$(su user -s /bin/sh -c "script -qec \"sudo -n id -u\" /dev/null" | tr -d "\r")
[ "$out" = 0 ] || fail "sudo -n id -u under a pty: $out"
echo TINYARM_DIRECT_SUDO_OK
echo TINYARM_AARCH64_DIRECT_OK'

output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-direct.$$.output
rm -f "$output_file"
trap 'rm -f "$output_file"' EXIT HUP INT TERM

TIMEOUT="$TIMEOUT" \
  TINYARM_DIRECT="${TINYARM_DIRECT:-1}" \
  CHECK_MARKERS=0 \
  "$TINYARM_DIR/acceptance/microterm-aarch64-tinyarm.sh" "$GUEST_CMD" | tee "$output_file"

if grep -q '^TINYARM_DIRECT_FAIL' "$output_file"; then
  exit 1
fi
for marker in MOUNTS USERNS SUDO; do
  grep -q "^TINYARM_DIRECT_${marker}_OK" "$output_file"
done
grep -q '^TINYARM_AARCH64_DIRECT_OK' "$output_file"
