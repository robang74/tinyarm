#!/bin/sh
# Regenerates src/tinyarm/aarch64_golden_cases.zig (see gen.py). On an
# AArch64 Linux host run gen.py directly; elsewhere this runs it in an arm64
# container (Docker on Apple silicon runs it natively).
set -eu
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
image=${INSN_GOLDEN_IMAGE:-python:3.13-bookworm}
if [ "$(uname -s)" = Linux ] && [ "$(uname -m)" = aarch64 ]; then
    exec python3 "$here/gen.py" "$@"
fi
exec docker run --rm --platform linux/arm64 -v "$root:/src" -w /src "$image" python3 tools/insn-golden/gen.py "$@"
