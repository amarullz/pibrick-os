#!/usr/bin/env bash
set -Eeuo pipefail
log() { echo "[piBrick firstboot] $*"; }

log "Running minimal first-boot configuration"
"$(dirname "$0")/minimal-firstboot.sh"

log "Enabling NetworkManager and GDM3"
systemctl enable NetworkManager.service

# GDM3 is used for both desktop variants, including KDE.
install -d -m 0755 /etc/systemd/system/graphical.target.wants /etc/X11
systemctl enable gdm3.service

GDM_UNIT="$(find /usr/lib/systemd/system /lib/systemd/system -maxdepth 1 -name 'gdm3.service' -o -name 'gdm.service' 2>/dev/null | head -n 1)"
[[ -n "$GDM_UNIT" ]] || { echo "GDM3 systemd unit not found" >&2; exit 1; }
GDM_UNIT="${GDM_UNIT#/}"
ln -sfn "/$GDM_UNIT" /etc/systemd/system/display-manager.service
ln -sfn "/$GDM_UNIT" /etc/systemd/system/graphical.target.wants/gdm3.service

log "Setting GNOME graphical boot"
systemctl set-default graphical.target

log "Compiling GNOME extension defaults"
if command -v dconf >/dev/null 2>&1; then
    dconf update
fi
