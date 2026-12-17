#!/usr/bin/env bash
# Standalone desktop installer executed inside the target ARM64 root filesystem.
set -Eeuo pipefail
trap 'rc=$?; printf "\nDESKTOP INSTALL ERROR: exit %s at line %s: %s\n" "$rc" "$LINENO" "$BASH_COMMAND" >&2; exit "$rc"' ERR
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
PIBRICK_DESKTOP_FLAVOUR=gnome
export PIBRICK_DESKTOP_FLAVOUR

echo "[1/5] Refreshing package indexes for GNOME"
apt-get update

# Select GDM3 before installing the desktop so it remains the default manager.
printf '%s\n' 'gdm3 shared/default-x-display-manager select gdm3' | debconf-set-selections
apt-get install -y --no-install-recommends gdm3

mapfile -t DESKTOP_PACKAGES < <(grep -Ev '^[[:space:]]*(#|$)' /root/pibrick-desktop-packages.txt)
((${#DESKTOP_PACKAGES[@]})) || { echo "GNOME package manifest is empty" >&2; exit 1; }
echo "[2/5] Installing GNOME desktop and selected essential applications"
apt-get install -y --no-install-recommends "${DESKTOP_PACKAGES[@]}"

echo "[3/5] Removing optional applications and conflicting desktop packages"
# Keep the GNOME shell/session/settings/file-management experience intact,
# but remove optional applications that are not part of the piBrick desktop.
REMOVE_PACKAGES=()
for package in libreoffice-common libreoffice-core libreoffice-writer libreoffice-calc libreoffice-impress libreoffice-draw libreoffice-math libreoffice-base evolution evolution-common evolution-data-server evolution-ews rhythmbox gnome-maps gnome-weather gnome-tour gnome-user-docs yelp gnome-music gnome-maps gnome-clocks gnome-sound-recorder gnome-logs gnome-characters gnome-font-viewer gnome-disk-utility gnome-games phosh phosh-common phoc squeekboard phosh-mobile-settings phosh-plugins phosh-osk-stub phosh-tour plasma-mobile-core plasma-mobile plasma-mobile-full; do
    if dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'install ok installed'; then
        REMOVE_PACKAGES+=("$package")
    fi
done
if ((${#REMOVE_PACKAGES[@]})); then
    apt-get purge -y "${REMOVE_PACKAGES[@]}"
    apt-get autoremove --purge -y
fi

# Remove stale package caches and generated apt lists before image export.
apt-get autoremove --purge -y
apt-get clean

# Firefox is intentionally excluded; Chromium is the supported browser.
if dpkg-query -W -f='${Status}' firefox-esr 2>/dev/null | grep -q 'install ok installed'; then
    apt-get purge -y firefox-esr
fi

echo "[4/5] Configuring desktop integration and networking"
# NetworkManager owns Wi-Fi and wired networking on piBrick OS.
install -d -m 0755 /etc/NetworkManager
cat > /etc/NetworkManager/NetworkManager.conf <<'NMCONF'
[main]
plugins=ifupdown,keyfile

[ifupdown]
managed=true
NMCONF

# Five-minute idle suspend policy.
install -d -m 0755 /etc/systemd/logind.conf.d
cat > /etc/systemd/logind.conf.d/90-pibrick-autosuspend.conf <<'SUSPEND'
[Login]
IdleAction=suspend
IdleActionSec=5min
SUSPEND

command -v chromium >/dev/null 2>&1 || { echo "Chromium is missing" >&2; exit 1; }
command -v piclone >/dev/null 2>&1 || { echo "piclone is missing" >&2; exit 1; }

install -d -m 0755 /etc/pibrick-os
printf '%s\n' "$PIBRICK_DESKTOP_FLAVOUR" > /etc/pibrick-os/desktop-flavour
printf '%s\n' "$PIBRICK_DESKTOP_FLAVOUR" > /etc/pibrick-os/build-flavour

# Use GDM3 as the GNOME display manager.
install -d -m 0755 /etc/X11
printf '%s\n' /usr/sbin/gdm3 > /etc/X11/default-display-manager

echo "[5/5] Finalizing desktop installation"
apt-get clean
rm -rf /var/lib/apt/lists/* /root/pibrick-desktop-packages.txt /root/${PIBRICK_DESKTOP_FLAVOUR}-install.sh

[[ -f /usr/share/wayland-sessions/gnome.desktop || -f /usr/share/wayland-sessions/gnome-wayland.desktop || -f /usr/share/xsessions/gnome.desktop ]] || {
    echo "GNOME session file was not installed" >&2
    exit 1
}

# Select piBrick as the default Plymouth theme.
# plymouth-set-default-theme pibrick
echo "plymouth-set-default-theme pibrick"
plymouth-set-default-theme --rebuild-initrd pibrick

##
## Gnome Extensions
##
# Enable Blur my Shell by default for all users.
install -d /etc/dconf/db/local.d

cat > /etc/dconf/db/local.d/00-pibrick-extensions <<'EOF'
[org/gnome/shell]
enabled-extensions=['blur-my-shell@aunetx']
EOF

# Compile system-wide dconf defaults.
dconf update