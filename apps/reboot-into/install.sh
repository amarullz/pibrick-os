#!/usr/bin/env bash
set -Eeuo pipefail

APP_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"

# DESTDIR set: stage into an offline image. Otherwise install into the live OS.
if [[ -n "${DESTDIR:-}" ]]; then
    MODE=build
    TARGET_ROOT="${DESTDIR%/}"
    [[ -n "$TARGET_ROOT" ]] || TARGET_ROOT=/
    [[ -d "$TARGET_ROOT/etc" ]] || {
        echo "Invalid target root filesystem: $TARGET_ROOT" >&2
        exit 1
    }
    SUDO_USER_NAME=pi
else
    MODE=live
    TARGET_ROOT=/
    [[ "$EUID" -eq 0 ]] || {
        echo "Run live installation with: sudo bash install.sh" >&2
        exit 1
    }
    SUDO_USER_NAME="${SUDO_USER:-}"
    if [[ -z "$SUDO_USER_NAME" || "$SUDO_USER_NAME" == root ]] ||
       ! getent passwd "$SUDO_USER_NAME" >/dev/null; then
        echo "Cannot identify the desktop user. Run with sudo from that user's session." >&2
        exit 1
    fi
    echo "Installing required packages on the running OS..."
    export DEBIAN_FRONTEND=noninteractive
    apt-get update
    apt-get install -y zenity sudo
fi

[[ "$SUDO_USER_NAME" =~ ^[a-z_][a-z0-9_-]*[$]?$ ]] || {
    echo "Unsupported username for sudoers rule: $SUDO_USER_NAME" >&2
    exit 1
}

install -D -m 0755 "$APP_DIR/bin/reboot-into" "$TARGET_ROOT/usr/bin/reboot-into"
install -D -m 0755 "$APP_DIR/bin/reboot-into-gui" "$TARGET_ROOT/usr/bin/reboot-into-gui"
install -D -m 0644 "$APP_DIR/systemd/reboot-into.service" "$TARGET_ROOT/etc/systemd/system/reboot-into.service"
install -D -m 0644 "$APP_DIR/applications/reboot-into.desktop" "$TARGET_ROOT/usr/share/applications/reboot-into.desktop"

# Allow only the two fixed reboot actions without a password.
install -d -m 0755 "$TARGET_ROOT/etc/sudoers.d"
SUDOERS="$TARGET_ROOT/etc/sudoers.d/reboot-into"
cat > "$SUDOERS" <<EOF_SUDOERS
# piBrick reboot-into: narrowly scoped passwordless reboot actions.
$SUDO_USER_NAME ALL=(root) NOPASSWD: /usr/bin/reboot-into -r nvme, /usr/bin/reboot-into -r mmc
EOF_SUDOERS
chmod 0440 "$SUDOERS"

if [[ "$MODE" == live ]]; then
    visudo -cf "$SUDOERS" >/dev/null
    systemctl daemon-reload
    systemctl enable --now reboot-into.service
    if command -v update-desktop-database >/dev/null 2>&1; then
        update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
    fi
    echo "reboot-into installed on the running OS for user: $SUDO_USER_NAME"
else
    install -d -m 0755 "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants"
    ln -sfn ../reboot-into.service "$TARGET_ROOT/etc/systemd/system/multi-user.target.wants/reboot-into.service"
    echo "reboot-into staged in image: $TARGET_ROOT (sudoers user: $SUDO_USER_NAME)"
fi
