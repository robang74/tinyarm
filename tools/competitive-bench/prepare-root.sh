#!/usr/bin/env bash
# Recreate the SwiptermKit comparison inputs from VibeDuo's current guest pack.
# Outputs compressed inner-root tar.zst and the matching Alpine linux-virt APK.
#   tools/competitive-bench/prepare-root.sh [PACK_DIR [OUT_DIR]]
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
VIBEDUO=${VIBEDUO:-$ROOT/../vibeduo}
LAB=${TINYARM_PERF_LAB:-$ROOT/.perf-lab}
PACK_DIR=${1:-$LAB/vd-pack}
OUT=${2:-$LAB/swip-root}
mkdir -p "$PACK_DIR" "$OUT"
if [ ! -f "$PACK_DIR/rootfs.bin" ]; then
  [ -f "$VIBEDUO/vm/out/pack/rootfs.bin.zst" ] || {
    echo "missing VibeDuo pack; run vm/build.sh first" >&2
    exit 1
  }
  cp "$VIBEDUO/vm/out/pack/config" "$VIBEDUO/vm/out/pack/bzImage" "$PACK_DIR/"
  zstd -q -f -d "$VIBEDUO/vm/out/pack/rootfs.bin.zst" -o "$PACK_DIR/rootfs.bin"
fi
release=$(bsdtar -xOf "$PACK_DIR/rootfs.bin" oci/rootfs/etc/alpine-release)
branch=v${release%.*}
repository=https://dl-cdn.alpinelinux.org/alpine/$branch/main
# Direct archive-to-archive conversion preserves the original uid/gid, modes,
# links and device entries while stripping the outer OCI init/runc wrapper.
bsdtar -cf - --format pax --strip-components=2 --include='oci/rootfs/*' \
  @"$PACK_DIR/rootfs.bin" | zstd -q -T0 -3 -f -o "$OUT/root.tar.zst"
curl -fsSL --retry 2 "$repository/aarch64/APKINDEX.tar.gz" -o "$OUT/APKINDEX.tar.gz"
bsdtar -xOf "$OUT/APKINDEX.tar.gz" APKINDEX > "$OUT/APKINDEX"
python3 - "$OUT/APKINDEX" "$repository" "$OUT/kernel.apk" <<'PY'
import pathlib
import subprocess
import sys
index, repository, output = sys.argv[1], sys.argv[2], pathlib.Path(sys.argv[3])
records = pathlib.Path(index).read_text().split("\n\n")
record = next(r for r in records if r.startswith("P:linux-virt\n") or "\nP:linux-virt\n" in r)
fields = dict(line.split(":", 1) for line in record.splitlines() if len(line) > 2 and line[1] == ":")
name = "linux-virt-{}.apk".format(fields["V"])
url = "{}/aarch64/{}".format(repository, name)
subprocess.run(["curl", "-fsSL", "--retry", "2", url, "-o", str(output)], check=True)
print("kernel: {}".format(name))
PY
root_size=$(du -h "$OUT/root.tar.zst" | awk '{print $1}')
echo "root: $OUT/root.tar.zst ($root_size, Alpine $release)"
echo "kernel: $OUT/kernel.apk"
