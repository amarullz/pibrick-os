#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
IMAGE_NAME="pibrick-os-builder:ubuntu24.04"

command -v docker >/dev/null 2>&1 || {
    echo "Docker Engine is required. See https://docs.docker.com/engine/install/ubuntu/" >&2
    exit 1
}
docker info >/dev/null 2>&1 || {
    echo "Docker daemon is not running or this user cannot access it." >&2
    echo "Try: sudo systemctl enable --now docker" >&2
    exit 1
}

mkdir -p "$PROJECT_DIR/work" "$PROJECT_DIR/images" \
    "$PROJECT_DIR/output/minimal" \
    "$PROJECT_DIR/output/full/gnome" \
    "$PROJECT_DIR/output/full/kde"

echo "Building piBrick OS builder container..."
docker build --pull -t "$IMAGE_NAME" -f "$PROJECT_DIR/container/Dockerfile" "$PROJECT_DIR"
touch "$PROJECT_DIR/.prepared"

echo
echo "Preparation complete. Run: bash build.sh"
