#!/usr/bin/env bash
# Boots a pack with a workspace share owned by user 1000 (config
# `fs2: { uid: 1000, gid: 1000, security_model: "mapped" }`) and checks, in
# the guest, that the unprivileged user owns /workspace whatever root did
# before: mkdir, create, chmod, rename, rm, and `git init` + commit when the
# image has git. Root's files stay root's. On the host afterwards: what the
# guest made is readable and writable by the host user, and the guest's
# read-only mode lives in an extended attribute, not in the host permissions.
# Meanwhile the host moves and deletes folders and files that guest processes
# use: what was moved is found under its new name, and rm there leaves the new
# folder of the old name alone; what was deleted can be made again; a file that
# was replaced is the new one by its name and the old one for who has it open
# (all need the kernel patches of layers-converter/assets/patches/linux).
#
# The pack's image needs a user with uid 1000 (`user`, say) and su.
#
#   PACK_DIR   the pack (default: zig-out/layers/aarch64/pack)
#   SHARE      the fs2 entry (default: the mapped one above)
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
PACK_DIR=${PACK_DIR:-"$TINYARM_DIR/zig-out/layers/aarch64/pack"}
TINYARM=${TINYARM:-"$TINYARM_DIR/zig-out/bin/tinyarm"}
TIMEOUT=${TIMEOUT:-300s}
SHARE=${SHARE:-'fs2: { uid: 1000, gid: 1000, security_model: "mapped" }'}

if [ ! -f "$PACK_DIR/config" ]; then
  echo "error: pack is missing: $PACK_DIR/config" >&2
  exit 1
fi

run_dir=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-workspace.XXXXXX")
host_pid=
trap 'kill $host_pid 2>/dev/null || :; rm -rf "$run_dir"' EXIT HUP INT TERM
mkdir "$run_dir/workspace"
ln -s "$PACK_DIR" "$run_dir/pack"
echo "from the host" > "$run_dir/workspace/host.txt"
# The config, its paths through ./pack, with the share entry.
SHARE="$SHARE" perl -pe 's#"/pack/#"#g;
  s#(kernel|file):\s*"([^"]*)"#$1: "pack/$2"#g;
  s#^\}#    $ENV{SHARE},\n}#' \
  "$PACK_DIR/config" > "$run_dir/config"

GUEST_CMD='set -u
fail() { echo "TINYARM_WORKSPACE_FAIL: $*"; exit 1; }
cd /workspace || fail "no /workspace"
# Root looks first: under the attach model this left root the owner of
# everything for the user too.
ls -ln /workspace >/dev/null
stat -c "%u:%g" /workspace | grep -qx 1000:1000 || fail "root sees /workspace as $(stat -c %u:%g /workspace)"
echo root > by-root
stat -c "%u:%g" by-root | grep -qx 0:0 || fail "a file root made is $(stat -c %u:%g by-root)"
as_user() { su "$(getent passwd 1000 | cut -d: -f1)" -s /bin/sh -c "$1"; }
as_user "set -e
cd /workspace
test \"\$(stat -c %u:%g /workspace)\" = 1000:1000
test \"\$(stat -c %u:%g host.txt)\" = 1000:1000
mkdir -p d/e && touch d/e/f && echo hi > d/g
chmod 0755 d/g && test \"\$(stat -c %a d/g)\" = 755
chmod 0444 d/e/f && test \"\$(stat -c %a d/e/f)\" = 444
mv d/g d/h && rm d/h
! (echo x > by-root) 2>/dev/null
ln -s e d/link && test -L d/link
cat host.txt >/dev/null && echo more >> host.txt
if command -v git >/dev/null; then
  git init -q repo && cd repo && echo r > r && git add r
  git -c user.email=t@t -c user.name=t commit -qm init
  git log --oneline | grep -q init
  echo TINYARM_WORKSPACE_GIT_OK
  cd ..
fi
mkdir rmme && touch rmme/a && rm -r rmme
" || fail "as the user"
stat -c "%u:%g" d/e/f | grep -qx 1000:1000 || fail "the user file is $(stat -c %u:%g d/e/f) for root"
# In use, and one of them watched, while the host changes them (see below).
as_user "mkdir proj gone && echo old > proj/f && echo held > held && echo first > log" || fail "mkdir proj gone"
as_user "cd proj && exec sleep 600" &
as_user "cd gone && exec sleep 600" &
exec 8<log 9<held
if command -v inotifyd >/dev/null; then
  inotifyd - proj >/dev/null &
elif command -v node >/dev/null; then
  node -e "require(\"fs\").watch(\"proj\"); setInterval(() => {}, 1000)" &
else
  echo "TINYARM_WORKSPACE_NOTE: no program to watch a folder with"
fi
sleep 3
touch host-turn
n=0
until [ -e host-done ]; do n=$((n + 1)); [ $n -lt 60 ] || fail "the host did not answer"; sleep 1; done
# Root looks first, then the user, who has 9p fids of his own.
stat moved proj >/dev/null || fail "the folders that the host moved and made"
as_user "grep -q old moved/f" || fail "a folder that the host moved while it was in use"
as_user "grep -q new proj/f" || fail "the new folder of the old name"
as_user "rm -rf moved && [ ! -e moved ] && grep -q new proj/f" || fail "rm of the moved folder: $(ls -d moved proj proj/f 2>&1)"
as_user "mkdir gone" || fail "mkdir of a folder that the host deleted while it was in use"
as_user "echo again > held" || fail "a file that the host deleted while it was open"
cat <&9 | grep -q held || fail "the open file itself"
sizes="$(stat -c %s log) $(stat -Lc %s /proc/self/fd/8)"
[ "$sizes" = "11 6" ] && [ "$(stat -c %i log)" != "$(stat -Lc %i /proc/self/fd/8)" ] ||
  fail "a file that the host replaced while it was open: $sizes"
echo TINYARM_WORKSPACE_OK'

(
  cd "$run_dir/workspace"
  until [ -e host-turn ]; do sleep 0.2; done
  mv proj moved && mkdir proj && echo new > proj/f
  rm -r gone held
  echo "second one" > log.new && mv log.new log
  touch host-done
) &
host_pid=$!

output_file=$run_dir/output
(cd "$run_dir" && timeout "$TIMEOUT" "$TINYARM" -config config -no-stdin -direct \
  -entrypoint /bin/sh -- -c "$GUEST_CMD") </dev/null 2>&1 |
  perl -Mbytes -ne 'BEGIN { $| = 1 } if (/\x1eMTMUX1\|D\|\d+\|([0-9a-fA-F]*)/) { $s = pack("H*", $1); } else { $s = $_; } $s =~ s/\r//g; print $s' |
  tee "$output_file" || true

grep -q '^TINYARM_WORKSPACE_FAIL' "$output_file" && exit 1
grep -q '^TINYARM_WORKSPACE_OK' "$output_file" || { echo "error: the guest did not finish" >&2; exit 1; }

# The host side: what the guest made is the host user's to read and write.
ws=$run_dir/workspace
for f in d/e/f host.txt by-root; do
  [ -r "$ws/$f" ] && [ -w "$ws/$f" ] || { echo "error: the host cannot read and write $f" >&2; exit 1; }
done
grep -q more "$ws/host.txt"
if [ "$(uname)" = Darwin ]; then mode=$(stat -f %Lp "$ws/d/e/f"); else mode=$(stat -c %a "$ws/d/e/f"); fi
[ "$mode" = 644 ] || { echo "error: host mode of the guest's 0444 file: $mode (want 644)" >&2; exit 1; }
[ "$(cat "$ws/proj/f")" = new ] && [ ! -e "$ws/moved" ] && [ "$(cat "$ws/held")" = again ] || {
  echo "error: proj, moved and held on the host" >&2
  exit 1
}
echo TINYARM_WORKSPACE_HOST_OK
