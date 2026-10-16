#!/usr/bin/env bash
# build-variant.sh NAME TINYARM_DIR: builds the tinyarm-ios harness from a
# frozen copy of TINYARM_DIR and keeps the app as $LAB/apps/NAME.app.
# Builds only (no install), so it can run while the device is busy.
#   AOT=1          compile AOT regions into the app (default 0)
#   REGIONS=FILE   regions to compile with AOT=1 (default: the harness's
#                  aot/regions.zig); copied in for the build, then restored
# The copy matters: the AOT shards compile separately, and a source edit
# during the build gives shards with another Cpu layout, which disables AOT
# without an error (aotShardsMatch).
set -euo pipefail
. "$(dirname -- "$0")/env.sh"; need_device
name=$1 dir=$(cd "$2" && pwd)
src=$LAB/src-$name dd=$LAB/dd-$name log=$LAB/res/$name.build.log
rm -rf "$src" && rsync -a --exclude .zig-cache --exclude zig-out "$dir/" "$src/"
if [ -n "${REGIONS:-}" ]; then
  cp "$REGIONS" "$H/aot/regions.zig"
  trap 'git -C "$H" checkout -q aot/regions.zig' EXIT
fi
(cd "$H" && xcodegen generate --quiet && TINYARM_DIR=$src TINYARM_AOT=${AOT:-0} xcodebuild -project TinyArmHarness.xcodeproj \
  -scheme TinyArmHarness -configuration Release -sdk iphoneos -destination "id=$DEVICE" -derivedDataPath "$dd" \
  -allowProvisioningUpdates build) > "$log" 2>&1 || { grep -E "error" "$log" | head -20; exit 1; }
rm -rf "$LAB/apps/$name.app" && cp -R "$dd/Build/Products/Release-iphoneos/TinyArmHarness.app" "$LAB/apps/$name.app"
rm -rf "$dd" "$src"
rev="$(git -C "$dir" rev-parse --short HEAD)$(git -C "$dir" diff --quiet || echo +dirty)"
echo "$rev aot=${AOT:-0} regions=${REGIONS:-harness}" > "$LAB/apps/$name.txt"
echo "built $name from $dir ($rev), $(size -m "$LAB/apps/$name.app/TinyArmHarness" | grep -m1 'Section __text' | tr -d '\t')"
