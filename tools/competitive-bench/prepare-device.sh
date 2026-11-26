#!/usr/bin/env bash
# Install a TinyARM harness app, push the VibeDuo pack and shared workload tar.
#   DEVICE=UDID PACK_DIR=.perf-lab/vd-pack \
#     tools/competitive-bench/prepare-device.sh .perf-lab/apps/current-96k.app
set -euo pipefail
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
H=${TINYARM_IOS:-$ROOT/../tinyarm-ios}
VIBEDUO=${VIBEDUO:-$ROOT/../vibeduo}
LAB=${TINYARM_PERF_LAB:-$ROOT/.perf-lab}
PACK_DIR=${PACK_DIR:-$LAB/vd-pack}
PACK=${PACK:-vd}
DEVICE=${DEVICE:?set DEVICE to the physical iPhone UDID}
app=${1:?TinyARM .app to install before preparing its data}
[ -f "$PACK_DIR/rootfs.bin" ] || { echo "missing $PACK_DIR/rootfs.bin" >&2; exit 1; }
xcrun devicectl device install app --device "$DEVICE" "$app" >/dev/null
(cd "$H" && DEVICE="$DEVICE" PACK_DIR="$PACK_DIR" scripts/device.sh push-pack "$PACK_DIR" "$PACK")
mkdir -p "$LAB"
tar_tmp=$LAB/aot-workloads.tar.tmp
bsdtar -cf "$tar_tmp" -C "$VIBEDUO/scripts" aot-workloads
mv "$tar_tmp" "$LAB/aot-workloads.tar"
(cd "$H" && DEVICE="$DEVICE" scripts/device.sh push-file "$LAB/aot-workloads.tar" workspace/aot-workloads.tar)
echo "prepared $PACK on the TinyARM harness; SwiptermKit uses its imported root"
