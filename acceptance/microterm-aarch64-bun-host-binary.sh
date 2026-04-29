#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
TINYARM_DIR=${TINYARM_DIR:-$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)}
TIMEOUT=${TIMEOUT:-600s}
BUN_TARGET=${BUN_TARGET:-linux-aarch64-musl}
BUN_VERSION=${BUN_VERSION:-latest}
BUN_INSTALL_URL=${BUN_INSTALL_URL:-https://bun.com/install}
BUN_ARTIFACT_URL=${BUN_ARTIFACT_URL:-}

for tool in curl unzip; do
  if ! command -v "$tool" >/dev/null 2>&1; then
    echo "error: $tool is required" >&2
    exit 1
  fi
done

work_dir=$(mktemp -d "${TMPDIR:-/tmp}/tinyarm-bun-host-binary.XXXXXX")
output_file=${TMPDIR:-/tmp}/tinyarm-aarch64-bun-host-binary.$$.output
rm -f "$output_file"
trap 'rm -rf "$work_dir"; rm -f "$output_file"' EXIT HUP INT TERM

install_script="$work_dir/bun-install.sh"
zip_file="$work_dir/bun.zip"
extract_dir="$work_dir/extract"
workspace_dir="$work_dir/workspace"

mkdir -p "$extract_dir" "$workspace_dir"

curl -fsSL "$BUN_INSTALL_URL" -o "$install_script"

if [ -z "$BUN_ARTIFACT_URL" ]; then
  if [ "$BUN_VERSION" = latest ]; then
    BUN_ARTIFACT_URL="https://github.com/oven-sh/bun/releases/latest/download/bun-$BUN_TARGET.zip"
  else
    BUN_ARTIFACT_URL="https://github.com/oven-sh/bun/releases/download/$BUN_VERSION/bun-$BUN_TARGET.zip"
  fi
fi

curl --fail --location --output "$zip_file" "$BUN_ARTIFACT_URL"
unzip -oqd "$extract_dir" "$zip_file"

bun_path="$extract_dir/bun-$BUN_TARGET/bun"
if [ ! -f "$bun_path" ]; then
  echo "error: expected Bun binary is missing from archive: bun-$BUN_TARGET/bun" >&2
  exit 1
fi
cp "$bun_path" "$workspace_dir/bun"
chmod 0755 "$workspace_dir/bun"

GUEST_CMD='set -eu
echo TINYARM_BUN_HOST_BINARY_START
test -x /workspace/bun
echo TINYARM_BUN_WORKSPACE_OK
echo TINYARM_BUN_COPY_START
sudo cp /workspace/bun /usr/bin/bun
sudo chmod 0755 /usr/bin/bun
echo TINYARM_BUN_COPY_OK
echo TINYARM_BUN_RUN_START
/usr/bin/bun --version
/usr/bin/bun
echo TINYARM_AARCH64_BUN_HOST_BINARY_OK'

TIMEOUT="$TIMEOUT" \
  WORKSPACE_DIR="$workspace_dir" \
  CHECK_MARKERS=0 \
  "$TINYARM_DIR/acceptance/microterm-aarch64-tinyarm.sh" "$GUEST_CMD" | tee "$output_file"

if grep -q 'Illegal instruction' "$output_file"; then
  echo "error: guest reported Illegal instruction" >&2
  exit 1
fi
if grep -Eiq '(^|[^A-Z0-9_])(panic|Trace/breakpoint trap|Segmentation fault|Bus error|Aborted)([^A-Z0-9_]|$)' "$output_file"; then
  echo "error: guest reported a panic or fatal signal" >&2
  exit 1
fi

grep -q '^TINYARM_BUN_HOST_BINARY_START$' "$output_file"
grep -q '^TINYARM_BUN_WORKSPACE_OK$' "$output_file"
grep -q '^TINYARM_BUN_COPY_OK$' "$output_file"
grep -q '^TINYARM_BUN_RUN_START$' "$output_file"
grep -q '^TINYARM_AARCH64_BUN_HOST_BINARY_OK$' "$output_file"
