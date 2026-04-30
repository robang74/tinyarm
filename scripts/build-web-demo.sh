#!/usr/bin/env bash

set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

ZIG="${ZIG:-zig}"
LAYERS_OUTPUT_DIR="${LAYERS_OUTPUT_DIR:-${ROOT_DIR}/zig-out/layers}"
WEB_OUT_DIR="${WEB_OUT_DIR:-${ROOT_DIR}/zig-out/web}"
DEFAULT_WEB_OUT_DIR="${ROOT_DIR}/zig-out/web"
MICROTERM_AARCH64_IMAGE="${MICROTERM_AARCH64_IMAGE:-docker.direct/aarch64/alpine/microterm}"
DOCKER_BUILDX_NETWORK="${DOCKER_BUILDX_NETWORK:-host}"
export DOCKER_BUILDX_NETWORK

if command -v "${ZIG}" >/dev/null 2>&1; then
  ZIG="$(command -v "${ZIG}")"
elif [ ! -x "${ZIG}" ]; then
  echo "error: ZIG does not point to an executable: ${ZIG}" >&2
  exit 1
fi

copy_pack() {
  local source_dir="${LAYERS_OUTPUT_DIR}/aarch64/pack"
  local dest_dir="${WEB_OUT_DIR}/pack"

  if [ ! -f "${source_dir}/config" ]; then
    echo "error: generated AArch64 pack is missing ${source_dir}/config" >&2
    exit 1
  fi

  rm -rf "${dest_dir}"
  mkdir -p "${dest_dir}"
  cp -a "${source_dir}/." "${dest_dir}/"
  write_manifest "${dest_dir}"
}

write_manifest() {
  local pack_dir="$1"
  PACK_DIR="${pack_dir}" python3 - <<'PY'
import json
import os
from pathlib import Path

root = Path(os.environ["PACK_DIR"])
files = sorted(
    path.relative_to(root).as_posix()
    for path in root.rglob("*")
    if path.is_file() and path.name != "manifest.json"
)
(root / "manifest.json").write_text(
    json.dumps({"files": files}, separators=(",", ":")),
    encoding="utf-8",
)
PY
}

echo "==> building AArch64 microterm pack"
"${ROOT_DIR}/layers-converter/create-images.sh" \
  "${MICROTERM_AARCH64_IMAGE}" \
  "${LAYERS_OUTPUT_DIR}/aarch64" \
  aarch64

echo "==> building TinyARM wasm"
(
  cd "${ROOT_DIR}"
  "${ZIG}" build wasm ${ZIG_BUILD_FLAGS:-}
)
if [ "${WEB_OUT_DIR}" != "${DEFAULT_WEB_OUT_DIR}" ]; then
  rm -rf "${WEB_OUT_DIR}"
  mkdir -p "${WEB_OUT_DIR}"
  cp -a "${DEFAULT_WEB_OUT_DIR}/." "${WEB_OUT_DIR}/"
fi
mkdir -p "${WEB_OUT_DIR}"
find "${WEB_OUT_DIR}" -maxdepth 1 -type f -name '*.wasm' ! -name 'tinyarm.wasm' -delete
rm -rf "${WEB_OUT_DIR}/packs"

echo "==> copying web pack"
copy_pack

echo "web demo ready: ${WEB_OUT_DIR}"
