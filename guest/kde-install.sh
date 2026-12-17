#!/usr/bin/env bash
# Standalone desktop installer executed inside the target ARM64 root filesystem.
set -Eeuo pipefail
trap 'rc=$?; printf "\nDESKTOP INSTALL ERROR: exit %s at line %s: %s\n" "$rc" "$LINENO" "$BASH_COMMAND" >&2; exit "$rc"' ERR
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a
PIBRICK_DESKTOP_FLAVOUR=kde
export PIBRICK_DESKTOP_FLAVOUR

echo "[1/5] Refreshing package indexes for KDE Plasma"
apt-get update

# Select GDM3 before KDE's recommended display-manager packages are configured.
printf '%s\n' 'gdm3 shared/default-x-display-manager select gdm3' | debconf-set-selections
apt-get install -y --no-install-recommends gdm3

mapfile -t DESKTOP_PACKAGES < <(grep -Ev '^[[:space:]]*(#|$)' /root/pibrick-desktop-packages.txt)
((${#DESKTOP_PACKAGES[@]})) || { echo "KDE package manifest is empty" >&2; exit 1; }
echo "[2/5] Installing KDE Plasma desktop and applications"
apt-get install -y --install-recommends "${DESKTOP_PACKAGES[@]}"

echo "[3/5] Removing conflicting desktop packages"
# Remove leftovers from any old mobile/Phosh experiment.
REMOVE_PACKAGES=()
for package in phosh phosh-common phoc squeekboard phosh-mobile-settings phosh-plugins phosh-osk-stub phosh-tour plasma-mobile-core plasma-mobile plasma-mobile-full; do
    if dpkg-query -W -f='${Status}' "$package" 2>/dev/null | grep -q 'install ok installed'; then
        REMOVE_PACKAGES+=("$package")
    fi
done
if ((${#REMOVE_PACKAGES[@]})); then
    apt-get purge -y "${REMOVE_PACKAGES[@]}"
    apt-get autoremove -y
fi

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

# GDM3 is used for both desktop variants, including KDE.
install -d -m 0755 /etc/X11
printf '%s\n' /usr/sbin/gdm3 > /etc/X11/default-display-manager

# Remove SDDM if it was pulled in as a recommendation; GDM3 remains selected.
if dpkg-query -W -f='${Status}' sddm 2>/dev/null | grep -q 'install ok installed'; then
    apt-get purge -y sddm
fi

echo "[5/5] Finalizing desktop installation"
apt-get clean
rm -rf /var/lib/apt/lists/* /root/pibrick-desktop-packages.txt /root/${PIBRICK_DESKTOP_FLAVOUR}-install.sh

if ! compgen -G '/usr/share/wayland-sessions/plasma*.desktop' >/dev/null && ! compgen -G '/usr/share/xsessions/plasma*.desktop' >/dev/null; then
    echo "KDE Plasma desktop session file was not installed" >&2
    exit 1
fi


# Select piBrick as the default Plymouth theme.
# plymouth-set-default-theme pibrick
echo "plymouth-set-default-theme pibrick"
plymouth-set-default-theme --rebuild-initrd pibrick
