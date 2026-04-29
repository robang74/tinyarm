#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TIMEOUT=${TIMEOUT:-240s}
WSPROXY_ENDPOINT=${WSPROXY_ENDPOINT:-localhost:8888}
TINYARM_NET=${TINYARM_NET:-${TEMU_NET:-"wsproxy=$WSPROXY_ENDPOINT"}}
VM_MAC=${VM_MAC:-02:00:00:00:00:02}

GUEST_CMD='set -eu
echo TINYARM_USERLAND_NPM_START
npm_status=0
npm > /tmp/tinyarm-npm-help.txt || npm_status=$?
[ "$npm_status" -ne 132 ] || exit "$npm_status"
grep -qi "npm" /tmp/tinyarm-npm-help.txt
npm --version
echo TINYARM_USERLAND_NPM_OK
echo TINYARM_USERLAND_CURL_START
rm -f /tmp/bun-install.sh
curl -fsSL https://bun.com/install > /tmp/bun-install.sh
test -s /tmp/bun-install.sh
grep -Eqi "bun|oven-sh" /tmp/bun-install.sh
echo TINYARM_USERLAND_CURL_OK
echo TINYARM_AARCH64_USERLAND_TOOLS_OK'

output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-userland-tools.$$.output
rm -f "$output_file"
trap 'rm -f "$output_file"' EXIT HUP INT TERM

TIMEOUT="$TIMEOUT" \
  TINYARM_NET="$TINYARM_NET" \
  VM_MAC="$VM_MAC" \
  CHECK_MARKERS=0 \
  "$TINYARM_DIR/acceptance/microterm-aarch64-tinyarm.sh" "$GUEST_CMD" | tee "$output_file"

if grep -q 'Illegal instruction' "$output_file"; then
  echo "error: guest reported Illegal instruction" >&2
  exit 1
fi
if grep -Eq '(^|[^A-Z0-9_])(Trace/breakpoint trap|Segmentation fault|Bus error)([^A-Z0-9_]|$)' "$output_file"; then
  echo "error: guest reported a fatal signal" >&2
  exit 1
fi

grep -q '^TINYARM_USERLAND_NPM_OK$' "$output_file"
grep -q '^TINYARM_USERLAND_CURL_OK$' "$output_file"
grep -q '^TINYARM_AARCH64_USERLAND_TOOLS_OK$' "$output_file"
