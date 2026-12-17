#!/usr/bin/env bash
set -Eeuo pipefail

log() { echo "[piBrick firstboot] $*"; }

log "Configuring NetworkManager as the boot network manager"
systemctl disable dhcpcd.service 2>/dev/null || true

log "Installing persistent console font setup service"
cat > /etc/systemd/system/pibrick-console-setup.service <<'CONSOLE_SETUP'
[Unit]
Description=Apply piBrick Linux console font
After=multi-user.target
Wants=multi-user.target

[Service]
Type=oneshot
ExecStart=/bin/sleep 2
ExecStart=/usr/bin/setupcon --force --font-only --verbose
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
CONSOLE_SETUP

systemctl daemon-reload
systemctl enable pibrick-console-setup.service

log "Cleaning cloud-init state after initial provisioning"
if command -v cloud-init >/dev/null 2>&1; then
    cloud-init clean --logs || true
fi
# Prevent cloud-init from repeating first-boot provisioning after it has completed.
touch /etc/cloud/cloud-init.disabled
rm -rf /var/lib/cloud/instances/* /var/log/cloud-init*.log /var/log/cloud-init*.out 2>/dev/null || true
