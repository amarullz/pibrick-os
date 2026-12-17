#!/usr/bin/env bash
# Standalone installer executed inside the target ARM64 root filesystem.
set -Eeuo pipefail
trap 'rc=$?; printf "\nMINIMAL INSTALL ERROR: exit %s at line %s: %s\n" "$rc" "$LINENO" "$BASH_COMMAND" >&2; exit "$rc"' ERR

export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

mapfile -t MINIMAL_PACKAGES < <(grep -Ev '^[[:space:]]*(#|$)' /root/pibrick-minimal-packages.txt)
mapfile -t APP_PACKAGES < <(grep -Ev '^[[:space:]]*(#|$)' /root/pibrick-app-packages.txt || true)
if ((${#APP_PACKAGES[@]})); then
    MINIMAL_PACKAGES+=("${APP_PACKAGES[@]}")
fi
((${#MINIMAL_PACKAGES[@]})) || { echo "Minimal package manifest is empty" >&2; exit 1; }



echo "[1/8] Configuring Raspberry Pi software channel"
# 1. Activate the Raspberry Pi Beta channel before refreshing package metadata.
if [[ "${PIBRICK_ENABLE_BETA:-1}" == "1" ]]; then
    echo "Enabling Raspberry Pi Beta software channel (B1)..."
    command -v raspi-config >/dev/null 2>&1 || {
        echo "raspi-config is unavailable; cannot enable the Raspberry Pi Beta channel" >&2
        exit 1
    }
    raspi-config nonint do_beta_mode B1
fi


echo "[2/8] Enabling required firmware repository components"
# Raspberry Pi OS images do not always enable Debian's non-free-firmware
# component. CM5's Broadcom/Cypress Wi-Fi needs firmware-brcm80211.
python3 <<'PY_SOURCES'
from pathlib import Path
import re

apt = Path('/etc/apt')
legacy = [apt / 'sources.list', *sorted((apt / 'sources.list.d').glob('*.list'))]
for path in legacy:
    if not path.exists():
        continue
    lines = []
    for line in path.read_text().splitlines():
        if re.match(r'^\s*deb(?:-src)?\s', line) and 'debian.org' in line and 'non-free-firmware' not in line.split('#', 1)[0].split():
            line = line.rstrip() + ' non-free-firmware'
        lines.append(line)
    path.write_text('\n'.join(lines) + '\n')

for path in sorted((apt / 'sources.list.d').glob('*.sources')):
    text = path.read_text()
    blocks = re.split(r'(\n\s*\n)', text)
    for index in range(0, len(blocks), 2):
        block = blocks[index]
        if re.search(r'(?m)^Types:\s*.*\bdeb\b', block) and re.search(r'(?m)^URIs:\s*.*debian\.org', block) and re.search(r'(?m)^Components:', block):
            def add_component(match):
                value = match.group(1).split()
                if 'non-free-firmware' not in value:
                    value.append('non-free-firmware')
                return 'Components: ' + ' '.join(value)
            block = re.sub(r'(?m)^Components:\s*(.*)$', add_component, block, count=1)
            blocks[index] = block
    path.write_text(''.join(blocks))
PY_SOURCES

# 2-3. Refresh package metadata and upgrade the selected Raspberry Pi OS channel.
echo "[3/8] Refreshing package indexes"
apt-get update
echo "[4/8] Upgrading Raspberry Pi OS"
apt-get -y full-upgrade

# 4. Install minimal userspace, app dependencies, and the CM5 kernel/header metapackages.
echo "[5/8] Installing minimal packages and CM5 kernel"
apt-get install -y --no-install-recommends \
    "${MINIMAL_PACKAGES[@]}" \
    linux-image-rpi-2712 \
    linux-headers-rpi-2712

# Configure NetworkManager as the sole network manager. The old gnomeforpi
# setup also transfers interface management away from dhcpcd; Trixie images
# may not ship dhcpcd, so disable it only when present.
install -d -m 0755 /etc/NetworkManager
cat > /etc/NetworkManager/NetworkManager.conf <<'NMCONF'
[main]
plugins=ifupdown,keyfile

[ifupdown]
managed=true
NMCONF

# Confirm the CM5 Broadcom/Cypress firmware is actually present in the image.
if [[ ! -s /usr/lib/firmware/brcm/brcmfmac43455-sdio.bin || ! -s /usr/lib/firmware/brcm/brcmfmac43455-sdio.raspberrypi,5-compute-module.txt ]]; then
    echo "Broadcom/Cypress CM5 Wi-Fi firmware or Compute Module 5 NVRAM file is missing after package installation" >&2
    dpkg -L firmware-brcm80211 2>/dev/null | grep -E 'brcmfmac.*43455.*\.(bin|txt|clm_blob)$' >&2 || true
    exit 1
fi

# Keep the CM5 kernel metapackages out of autoremove even if their dependencies
# were originally marked as automatically installed in the source image.
apt-mark manual linux-image-rpi-2712 linux-headers-rpi-2712


# Keep the Raspberry Pi OS Plymouth splash screen enabled. Do not change the
# raspi-config boot-splash setting in the minimal build.

# 5. Remove automatically installed packages that are no longer required.
apt-get -y autoremove --purge

# Find the target CM5 kernel release from the image, never from uname -r:
# QEMU user-mode reports the x86-64 builder host kernel.
find_target_kernel() {
    find /lib/modules -mindepth 1 -maxdepth 1 -type d -printf '%f\n' \
        | grep -E 'rpi-2712$' | sort -V | tail -n 1 || true
}

package_is_installed() {
    local package="$1" status
    status="$(dpkg-query -W -f='${Status}' "$package" 2>/dev/null || true)"
    [[ "$status" == "install ok installed" ]]
}

verify_cm5_kernel() {
    local phase="$1" release
    echo "Verifying required CM5 kernel and headers (${phase})..."
    package_is_installed linux-image-rpi-2712 || {
        echo "Required package linux-image-rpi-2712 is not installed (${phase})" >&2
        return 1
    }
    package_is_installed linux-headers-rpi-2712 || {
        echo "Required package linux-headers-rpi-2712 is not installed (${phase})" >&2
        return 1
    }

    release="$(find_target_kernel)"
    [[ -n "$release" ]] || {
        echo "No installed CM5 rpi-2712 kernel module directory was found (${phase})" >&2
        return 1
    }
    [[ -d "/lib/modules/${release}/kernel" ]] || {
        echo "Kernel modules are missing for ${release} (${phase})" >&2
        return 1
    }
    [[ -e "/lib/modules/${release}/build" ]] || {
        echo "Kernel headers/build link is missing for ${release} (${phase})" >&2
        return 1
    }

    # Raspberry Pi OS versioned image/header packages correspond to this release.
    package_is_installed "linux-image-${release}" || {
        echo "Versioned kernel image package linux-image-${release} is not installed" >&2
        return 1
    }
    package_is_installed "linux-headers-${release}" || {
        echo "Versioned kernel headers package linux-headers-${release} is not installed" >&2
        return 1
    }

    TARGET_KERNEL="$release"
    echo "  Kernel: ${TARGET_KERNEL}"
    echo "  Image package: linux-image-${TARGET_KERNEL}"
    echo "  Headers package: linux-headers-${TARGET_KERNEL}"
}

# 6. Verify the required kernel and matching headers survived autoremove.
verify_cm5_kernel "after autoremove"

# 7. Explicitly purge obsolete versioned CM5 kernels. Keep the exact image and
# headers matching TARGET_KERNEL, plus the two Raspberry Pi metapackages.
mapfile -t INSTALLED_KERNEL_PACKAGES < <(
    dpkg-query -W -f='${db:Status-Abbrev}\t${binary:Package}\n' \
        'linux-image-*' 'linux-headers-*' 2>/dev/null \
        | awk -F '\t' '$1 ~ /^ii/ {print $2}' || true
)
OLD_KERNEL_PACKAGES=()
for package in "${INSTALLED_KERNEL_PACKAGES[@]}"; do
    package_base="${package%%:*}"
    case "$package_base" in
        linux-image-rpi-2712|linux-headers-rpi-2712|"linux-image-${TARGET_KERNEL}"|"linux-headers-${TARGET_KERNEL}")
            continue
            ;;
    esac
    if [[ "$package_base" =~ ^linux-(image|headers)-[0-9].*rpi-2712$ ]]; then
        OLD_KERNEL_PACKAGES+=("$package")
    fi
done

if ((${#OLD_KERNEL_PACKAGES[@]})); then
    echo "Purging obsolete CM5 kernel packages:"
    printf '  %s\n' "${OLD_KERNEL_PACKAGES[@]}"
    apt-get -y purge "${OLD_KERNEL_PACKAGES[@]}"
    apt-get -y autoremove --purge
else
    echo "No obsolete versioned CM5 kernel packages found."
fi

# Re-check after explicit old-kernel removal. Do not proceed to DKMS if the
# selected CM5 kernel or matching headers were affected.
verify_cm5_kernel "after old-kernel cleanup"

echo "[6/8] Installing piBrick kernel drivers"
# 8. Install piBrick drivers against the verified target kernel.
DRIVER_INSTALLER="/root/pibrick-drivers/scripts/install.sh"
[[ -f "$DRIVER_INSTALLER" ]] || { echo "piBrick driver installer is missing" >&2; exit 1; }

python3 - "$DRIVER_INSTALLER" <<'PY'
import pathlib
import re
import sys

path = pathlib.Path(sys.argv[1])
text = path.read_text()
old_kernel = 'KERNEL_VERSION="$(uname -r)"'
new_kernel = 'KERNEL_VERSION="${PIBRICK_KERNEL_VERSION:-$(uname -r)}"'
if old_kernel not in text:
    if new_kernel not in text:
        raise SystemExit("Unsupported piBrick installer: KERNEL_VERSION assignment changed")
else:
    text = text.replace(old_kernel, new_kernel, 1)

if 'PIBRICK_HEADER_PACKAGE' not in text:
    pattern = re.compile(
        r'(?m)^(?P<indent>[ \t]*)local header_package[ \t]*\n'
        r'(?:[ \t]*\n)*'
        r'(?P<caseindent>[ \t]*)case "\$\{KERNEL_VERSION\}" in\n'
        r'(?P<body>.*?)'
        r'^[ \t]*esac[ \t]*$',
        re.DOTALL,
    )
    match = pattern.search(text)
    if not match:
        raise SystemExit("Unsupported piBrick installer: header package selection block not found")
    indent = match.group("indent")
    lines = match.group(0).splitlines()
    wrapped = (
        f'{indent}local header_package\n'
        f'{indent}if [[ -n "${{PIBRICK_HEADER_PACKAGE:-}}" ]]; then\n'
        f'{indent}    header_package="${{PIBRICK_HEADER_PACKAGE}}"\n'
        f'{indent}else\n'
        + "\n".join(lines[1:]) + "\n"
        + f'{indent}fi'
    )
    text = text[:match.start()] + wrapped + text[match.end():]

old_modinfo = 'if modinfo "${module}" >/dev/null 2>&1; then'
new_modinfo = 'if modinfo -k "${KERNEL_VERSION}" "${module}" >/dev/null 2>&1; then'
if old_modinfo in text:
    text = text.replace(old_modinfo, new_modinfo, 1)
elif new_modinfo not in text:
    raise SystemExit("Unsupported piBrick installer: module status modinfo call changed")

path.write_text(text)
PY

cd /root/pibrick-drivers
PIBRICK_KERNEL_VERSION="$TARGET_KERNEL" \
PIBRICK_HEADER_PACKAGE="linux-headers-${TARGET_KERNEL}" \
    bash install.sh


echo "[7/8] Configuring cloud-init, boot settings and Plymouth"
# Preserve the Raspberry Pi OS cloud-init first-boot user setup.
cat > /boot/firmware/user-data <<'CLOUD'
#cloud-config
hostname: pibrick
manage_etc_hosts: true
users:
  - name: pi
    gecos: piBricker
    groups: users,adm,dialout,audio,netdev,video,plugdev,cdrom,games,input,gpio,spi,i2c,render,sudo
    shell: /bin/bash
    lock_passwd: false
    passwd: "$6$pibrick$.VL27f8x3T1pt4kr11i4LN1PhsAmGG3pxw3b4k0IJ.s8oXmFjdpbqD1tpH58aMK3avS/KYRzFFx1FhFQBKJ06."
    sudo: ALL=(ALL) NOPASSWD:ALL
CLOUD
if [[ ! -f /boot/firmware/meta-data ]]; then
    printf 'instance-id: pibrick-firstboot\n' > /boot/firmware/meta-data
fi

##
## Set Console Font Setup
##
echo "Console Setup..."
cat > /etc/default/console-setup <<'EOF'
ACTIVE_CONSOLES="/dev/tty[1-6]"
CHARMAP="UTF-8"
CODESET="guess"
FONTFACE="Terminus"
FONTSIZE="16x32"
VIDEOMODE=

EOF


##
## Install the standalone piBrick Plymouth theme.
##
echo "Installing piBrick Plymouth theme..."
PIBRICK_THEME_DIR="/usr/share/plymouth/themes/pibrick"
PIBRICK_SPLASH_SOURCE="/root/pibrick-drivers/app/splash/pibrick-splash.png"
[[ -f "$PIBRICK_SPLASH_SOURCE" ]] || {
    echo "ERROR: piBrick splash image not found: $PIBRICK_SPLASH_SOURCE" >&2
    exit 1
}

install -d -m 0755 "$PIBRICK_THEME_DIR"

# Copy the piBrick splash image.
install -m 0644 \
    "$PIBRICK_SPLASH_SOURCE" \
    "$PIBRICK_THEME_DIR/pibrick-splash.png"

# Plymouth theme descriptor.
cat > "$PIBRICK_THEME_DIR/pibrick.plymouth" <<'EOF'
[Plymouth Theme]
Name=piBrick
Description=piBrick OS Boot Splash
ModuleName=script

[script]
ImageDir=/usr/share/plymouth/themes/pibrick
ScriptFile=/usr/share/plymouth/themes/pibrick/pibrick.script
EOF

# Plymouth script renderer.
cat > "$PIBRICK_THEME_DIR/pibrick.script" <<'EOF'
Window.SetBackgroundTopColor(0, 0, 0);
Window.SetBackgroundBottomColor(0, 0, 0);

image = Image("pibrick-splash.png");
image = image.Scale(image.GetWidth() / 2, image.GetHeight() / 2);

sprite = Sprite(image);

sprite.SetX((Window.GetWidth() - image.GetWidth()) / 2);
sprite.SetY((Window.GetHeight() - image.GetHeight()) / 2);
sprite.SetZ(100);
EOF

# Select piBrick as the default Plymouth theme.
# plymouth-set-default-theme pibrick
echo "plymouth-set-default-theme pibrick"
plymouth-set-default-theme --rebuild-initrd pibrick


echo "[8/8] Cleaning package cache and temporary files"
# 9. Clean package cache and temporary build inputs only after all operations.
apt-get clean
rm -rf /var/lib/apt/lists/* /root/pibrick-drivers /root/pibrick-minimal-packages.txt /root/pibrick-app-packages.txt /root/minimal-install.sh
