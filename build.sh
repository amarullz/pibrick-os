#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="pibrick-os-builder:ubuntu24.04"

if [[ ! -f "$PROJECT_DIR/.prepared" ]] || ! docker image inspect "$IMAGE_NAME" >/dev/null 2>&1; then
    echo "Build environment is not prepared. Run: bash prepare.sh"
    exit 1
fi
docker info >/dev/null 2>&1 || {
    echo "Docker daemon is unavailable or permission was denied." >&2
    exit 1
}

docker run --rm -it \
    --privileged \
    --network host \
    -e "PIBRICK_HOST_UID=$(id -u)" \
    -e "PIBRICK_HOST_GID=$(id -g)" \
    -v "$PROJECT_DIR:/workspace" \
    -w /workspace \
    "$IMAGE_NAME" \
    bash /workspace/container/build-image.sh
