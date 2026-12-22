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
# NO_RUNC=true: no runc in the init ISO; init always runs the command
# directly (tinyarm -direct behaviour).
NO_RUNC="${NO_RUNC:-false}"
DOCKER_BUILDX_NETWORK="${DOCKER_BUILDX_NETWORK:-}"
CONVERTER_EXTRA_FLAGS=()
# VM_MEMORY_SIZE_MB, VM_CONFIG_EXTRA (extra pack config entries) and
# LINUX_LOCALVERSION (the kernel release's suffix) override the Dockerfile
# defaults when set.
for arg in VM_MEMORY_SIZE_MB VM_CONFIG_EXTRA LINUX_VERSION LINUX_SHA256 LINUX_LOCALVERSION; do
    if [ -n "${!arg:-}" ]; then
        CONVERTER_EXTRA_FLAGS+=(--build-arg "${arg}=${!arg}")
    fi
done
if [ -n "${DOCKER_BUILDX_NETWORK}" ]; then
    CONVERTER_EXTRA_FLAGS+=(--extra-flag "--network=${DOCKER_BUILDX_NETWORK}")
fi
mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"

if [ -z "${DOCKER_CONFIG:-}" ]; then
    # The isolated config drops the active context, so pin its endpoint first.
    if [ -z "${DOCKER_HOST:-}" ]; then
        DOCKER_HOST="$(docker context inspect --format '{{.Endpoints.docker.Host}}' 2>/dev/null || true)"
        [ -n "${DOCKER_HOST}" ] && export DOCKER_HOST || unset DOCKER_HOST
    fi
    DOCKER_CONFIG="$(mktemp -d)"
    export DOCKER_CONFIG
    trap 'rm -rf "${DOCKER_CONFIG}"' EXIT
    printf '%s\n' '{ "auths": {} }' > "${DOCKER_CONFIG}/config.json"
    # Keep user-installed CLI plugins (buildx) visible to the isolated config;
    # Docker Desktop and OrbStack install buildx only under ~/.docker.
    if [ -d "${HOME}/.docker/cli-plugins" ]; then
        ln -s "${HOME}/.docker/cli-plugins" "${DOCKER_CONFIG}/cli-plugins"
    fi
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
        --build-arg "NO_RUNC=${NO_RUNC}" \
        ${CONVERTER_EXTRA_FLAGS[@]+"${CONVERTER_EXTRA_FLAGS[@]}"} \
        "${IMAGE}" "${OUTPUT_DIR}"
)
