#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
DEST="${DESTDIR:-}/usr/local/bin/pibrick-wifi"

[[ -f "$SCRIPT_DIR/pibrick-wifi" ]] || {
    echo "ERROR: pibrick-wifi executable not found beside installer." >&2
    exit 1
}

install -D -m 0755 "$SCRIPT_DIR/pibrick-wifi" "$DEST"
printf 'Installed piBrick Wi-Fi TUI: %s\n' "$DEST"
printf 'Run it with: sudo pibrick-wifi\n'
