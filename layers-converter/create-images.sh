#!/bin/bash

set -euo pipefail

if [ $# -lt 1 ]; then
    echo "usage: $0 <image> [output-dir] [target-arch]" >&2
    exit 1
fi

IMAGE="$1"
OUTPUT_DIR="${2:-./out}"
TARGET_ARCH="${3:-${TARGET_ARCH:-aarch64}}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ASSETS_DIR="${ASSETS_DIR:-${SCRIPT_DIR}/assets}"
INIT_CACHEBUST="${INIT_CACHEBUST:-$(date +%s)}"
NO_VMTOUCH="${NO_VMTOUCH:-true}"
NO_BINFMT="${NO_BINFMT:-true}"
DOCKER_BUILDX_NETWORK="${DOCKER_BUILDX_NETWORK:-}"
CONVERTER_EXTRA_FLAGS=()
if [ -n "${DOCKER_BUILDX_NETWORK}" ]; then
    CONVERTER_EXTRA_FLAGS+=(--extra-flag "--network=${DOCKER_BUILDX_NETWORK}")
fi
mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"

if [ -z "${DOCKER_CONFIG:-}" ]; then
    DOCKER_CONFIG="$(mktemp -d)"
    export DOCKER_CONFIG
    printf '%s\n' '{ "auths": {} }' > "${DOCKER_CONFIG}/config.json"
fi
export DOCKER_AUTH_CONFIG='{}'

(
    cd "${SCRIPT_DIR}"
    go run ./cmd/layers-converter \
        --assets "${ASSETS_DIR}" \
        --target-arch "${TARGET_ARCH}" \
        --build-arg "INIT_CACHEBUST=${INIT_CACHEBUST}" \
        --build-arg "ROOTFS_CACHEBUST=${INIT_CACHEBUST}" \
        --build-arg "NO_VMTOUCH=${NO_VMTOUCH}" \
        --build-arg "NO_BINFMT=${NO_BINFMT}" \
        "${CONVERTER_EXTRA_FLAGS[@]}" \
        "${IMAGE}" "${OUTPUT_DIR}"
)
