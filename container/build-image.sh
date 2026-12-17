#!/usr/bin/env bash
# All host-side build orchestration, image helpers and stage logic live here.
set -Eeuo pipefail

BUILDER_VERSION=7
FULL_IMAGE_GIB=8
CONFIG_FILE="/workspace/pibrick-os.ini"
BUILD_SUCCESS=0
WORK=""
PROJECT_DIR="/workspace"
WORK_BASE="${PROJECT_DIR}/work"
OUT_DIR="${PROJECT_DIR}/output"
IMAGE_DIR="${PROJECT_DIR}/images"
ROOTFS=""
LOOPDEV=""
IMG_FD=""

log() { printf '\n\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\nERROR: %s\n' "$*" >&2; exit 1; }
OS_VERSION="$(awk -F= '$1=="VERSION" {print $2; exit}' "$CONFIG_FILE" | tr -d '\r')"
RPIOS_LITE_ARM64_IMAGE_URL="$(awk -F= '$1=="RPIOS_LITE_ARM64_IMAGE_URL" {sub(/^[^=]*=/, ""); print; exit}' "$CONFIG_FILE" | tr -d '\r')"
[[ -n "$OS_VERSION" ]] || die "VERSION is missing from pibrick-os.ini"
[[ "$OS_VERSION" =~ ^[0-9]+\.[0-9]+\.[0-9]+(-[A-Za-z0-9.]+)?$ ]] ||
    die "Invalid VERSION in pibrick-os.ini: $OS_VERSION (expected e.g. 0.1.0, 0.1.0-BETA or 0.1.0-RC1)"

trust_git_checkout() {
    local path="$1"
    if ! git config --global --get-all safe.directory 2>/dev/null | grep -Fqx -- "$path"; then
        git config --global --add safe.directory "$path"
    fi
}

ensure_partition_node() {
    local node="$1"
    local name="${node##*/}"
    local sysfs="/sys/class/block/${name}"
    local mm major minor

    [[ -b "$node" ]] && return 0
    [[ -r "${sysfs}/dev" ]] || {
        echo "Missing partition sysfs entry: ${sysfs}/dev" >&2
        return 1
    }
    mm="$(<"${sysfs}/dev")"
    IFS=: read -r major minor <<< "$mm"
    [[ "$major" =~ ^[0-9]+$ && "$minor" =~ ^[0-9]+$ ]] || return 1

    if [[ -e "$node" || -L "$node" ]]; then
        echo "Partition path exists but is not a block device: $node" >&2
        ls -l "$node" >&2 || true
        return 1
    fi
    mknod "$node" b "$major" "$minor"
    chmod 660 "$node"
    [[ -b "$node" ]]
}

expand_image_partition() {
    local img="$1"
    local target_gib="$2"
    local target_bytes table sector root_start root_size target_sectors new_root_size current_bytes

    target_bytes=$((target_gib * 1024 * 1024 * 1024))
    table="$(sfdisk -d "$img")"
    sector="$(sed -nE 's/^sector-size:[[:space:]]*([0-9]+)$/\1/p' <<< "$table")"
    : "${sector:=512}"
    read -r root_start root_size < <(
        sed -nE '/\.img2[[:space:]]*:/s/.*start=[[:space:]]*([0-9]+),[[:space:]]*size=[[:space:]]*([0-9]+).*/\1 \2/p' <<< "$table"
    )
    [[ "$root_start" =~ ^[0-9]+$ && "$root_size" =~ ^[0-9]+$ ]] ||
        die "Could not determine root partition 2 geometry in $img"

    target_sectors=$((target_bytes / sector))
    new_root_size=$((target_sectors - root_start))
    (( new_root_size > 0 )) || die "Calculated root partition size is invalid"

    # Check the partition table, not only the image file length. This makes a
    # retry safe if a previous run was interrupted after truncate but before
    # sfdisk updated partition 2.
    if (( root_size >= new_root_size )); then
        log "Root partition already fills the ${target_gib} GiB image target"
        return 0
    fi

    current_bytes="$(stat -c '%s' "$img")"
    if (( current_bytes < target_bytes )); then
        log "Growing image container to ${target_gib} GiB"
        truncate -s "$target_bytes" "$img"
    fi

    log "Extending root partition to ${target_gib} GiB"
    printf 'start=%s, size=%s\n' "$root_start" "$new_root_size" |
        sfdisk --force --no-reread -N 2 "$img" || die "Could not extend root partition in $img"
}

# Grow partition 2 to a requested size in MiB while preserving the boot
# partition. This is used by the minimal stage; the final image therefore has
# a ~3.8 GiB root filesystem without applying the full-build 8 GiB expansion.
expand_image_root_partition_mib() {
    local img="$1"
    local target_root_mib="$2"
    local table sector root_start root_size target_root_bytes target_root_sectors
    local target_image_sectors target_image_bytes current_bytes

    [[ "$target_root_mib" =~ ^[0-9]+$ ]] || die "Invalid root partition target: $target_root_mib MiB"
    target_root_bytes=$((target_root_mib * 1024 * 1024))
    table="$(sfdisk -d "$img")"
    sector="$(sed -nE 's/^sector-size:[[:space:]]*([0-9]+)$/\1/p' <<< "$table")"
    : "${sector:=512}"
    read -r root_start root_size < <(
        sed -nE '/\.img2[[:space:]]*:/s/.*start=[[:space:]]*([0-9]+),[[:space:]]*size=[[:space:]]*([0-9]+).*/\1 \2/p' <<< "$table"
    )
    [[ "$root_start" =~ ^[0-9]+$ && "$root_size" =~ ^[0-9]+$ ]] ||
        die "Could not determine root partition 2 geometry in $img"

    target_root_sectors=$((target_root_bytes / sector))
    if (( root_size >= target_root_sectors )); then
        log "Root partition is already at least ${target_root_mib} MiB; leaving it unchanged"
        return 0
    fi

    target_image_sectors=$((root_start + target_root_sectors))
    target_image_bytes=$((target_image_sectors * sector))
    current_bytes="$(stat -c '%s' "$img")"
    if (( current_bytes < target_image_bytes )); then
        log "Growing minimal image to $(numfmt --to=iec-i --suffix=B "$target_image_bytes") for a ${target_root_mib} MiB root partition"
        truncate -s "$target_image_bytes" "$img"
    fi

    log "Extending minimal root partition to ${target_root_mib} MiB"
    printf 'start=%s, size=%s\n' "$root_start" "$target_root_sectors" |
        sfdisk --force --no-reread -N 2 "$img" || die "Could not extend minimal root partition in $img"
}

register_arm64_binfmt() {
    local binfmt_dir="/proc/sys/fs/binfmt_misc"
    local entry="${binfmt_dir}/qemu-aarch64"
    local register="${binfmt_dir}/register"
    local qemu rule ready=0

    log "Configuring ARM64 QEMU binfmt support"
    mkdir -p "$binfmt_dir"
    if ! mountpoint -q "$binfmt_dir"; then
        mount -t binfmt_misc binfmt_misc "$binfmt_dir" ||
            die "Could not mount binfmt_misc. Docker must run privileged."
    fi

    qemu="$(command -v qemu-aarch64-static || true)"
    if [[ -z "$qemu" ]]; then
        apt-get update
        apt-get install -y qemu-user-static
        qemu="$(command -v qemu-aarch64-static || true)"
    fi
    [[ -n "$qemu" && -x "$qemu" ]] || die "qemu-aarch64-static is unavailable"

    if [[ -r "$entry" ]] && grep -q '^enabled' "$entry" && grep -Eq '^flags:.*F' "$entry"; then
        ready=1
    elif [[ -e "$entry" ]]; then
        printf '%s\n' '-1' > "$entry" || die "Could not remove the old qemu-aarch64 binfmt entry"
    fi

    if (( ready == 0 )); then
        [[ -w "$register" ]] || die "binfmt_misc register interface is not writable"
        rule=":qemu-aarch64:M::\\x7fELF\\x02\\x01\\x01\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x00\\x02\\x00\\xb7\\x00:\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\x00\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xff\\xfe\\xff\\xff\\xff:${qemu}:PF"
        printf '%s\n' "$rule" > "$register" || die "Could not register qemu-aarch64 binfmt handler"
    fi

    [[ -r "$entry" ]] || die "qemu-aarch64 binfmt entry was not created"
    grep -q '^enabled' "$entry" || { cat "$entry" >&2; die "qemu-aarch64 binfmt entry is disabled"; }
    grep -Eq '^flags:.*F' "$entry" || { cat "$entry" >&2; die "qemu-aarch64 binfmt handler lacks the F flag"; }
    echo "  ARM64 emulator: $qemu (F flag enabled)"
}

cleanup_stale_work_loops() {
    local device backing node mounted

    log "Checking for stale loop devices from previous piBrick builds"
    while read -r device backing; do
        [[ -n "${device:-}" && -n "${backing:-}" ]] || continue

        # Only consider deleted backing files inside the builder's /work tree.
        # Snap, Docker, and other host loop devices are deliberately untouched.
        [[ "$backing" == /work/*" (deleted)" ]] || continue

        mounted=0
        while IFS= read -r node; do
            [[ -n "$node" ]] || continue
            if findmnt -rn -S "$node" >/dev/null 2>&1; then
                mounted=1
                echo "  Keeping $device: $node is still mounted" >&2
            fi
        done < <(lsblk -nrpo NAME "$device" 2>/dev/null || printf '%s\n' "$device")

        if (( mounted )); then
            continue
        fi

        echo "  Detaching stale builder loop: $device -> $backing"
        if ! losetup -d "$device"; then
            echo "  WARNING: could not detach stale loop device $device" >&2
        fi
    done < <(losetup --list --noheadings --output NAME,BACK-FILE 2>/dev/null || true)

    udevadm settle 2>/dev/null || true
}

mount_image_rootfs() {
    local img="$1"
    local work="$2"
    local grow_gib="${3:-0}"
    local grow_root_mib="${4:-0}"
    local table boot_start boot_size root_start root_size sector
    local boot_part root_part

    [[ -s "$img" ]] || die "Image is missing or empty: $img"
    ROOTFS="${work}/rootfs"
    mkdir -p "$ROOTFS"

    if (( grow_gib > 0 )); then
        expand_image_partition "$img" "$grow_gib"
    elif (( grow_root_mib > 0 )); then
        expand_image_root_partition_mib "$img" "$grow_root_mib"
    fi

    table="$(sfdisk -d "$img")"
    read -r boot_start boot_size < <(
        sed -nE '/\.img1[[:space:]]*:/s/.*start=[[:space:]]*([0-9]+),[[:space:]]*size=[[:space:]]*([0-9]+).*/\1 \2/p' <<< "$table"
    )
    read -r root_start root_size < <(
        sed -nE '/\.img2[[:space:]]*:/s/.*start=[[:space:]]*([0-9]+),[[:space:]]*size=[[:space:]]*([0-9]+).*/\1 \2/p' <<< "$table"
    )
    sector="$(sed -nE 's/^sector-size:[[:space:]]*([0-9]+)$/\1/p' <<< "$table")"
    : "${sector:=512}"
    [[ "$boot_start" =~ ^[0-9]+$ && "$boot_size" =~ ^[0-9]+$ &&
       "$root_start" =~ ^[0-9]+$ && "$root_size" =~ ^[0-9]+$ ]] ||
        die "Could not parse boot/root partitions from image partition table"

    log "Attaching image loop device"
    local realpath loop_output
    realpath="$(readlink -e -- "$img")" || die "Cannot resolve image path: $img"

    # Previous interrupted builds can leave loop devices pointing at deleted
    # files. Reclaim only those stale /work-backed devices, never unrelated
    # host loop devices (for example Snap images).
    cleanup_stale_work_loops

    # Pass the real path directly. /proc/self/fd/N would refer to losetup's
    # own file descriptors, not this Bash process's descriptors.
    if ! loop_output="$(losetup --find --show --partscan "$realpath" 2>&1)"; then
        echo "$loop_output" >&2
        echo "Image details:" >&2
        stat "$realpath" >&2 2>/dev/null || true
        echo "Builder-related loop devices:" >&2
        losetup --list --noheadings --output NAME,BACK-FILE 2>/dev/null \
            | grep -E '/work/|^$' >&2 || true
        echo "Available loop nodes:" >&2
        ls -l /dev/loop-control /dev/loop[0-9]* 2>/dev/null | tail -30 >&2 || true
        die "Could not attach image to a loop device: $realpath"
    fi
    LOOPDEV="$loop_output"

    partprobe "$LOOPDEV" 2>/dev/null || true
    partx -a "$LOOPDEV" 2>/dev/null || true
    udevadm settle 2>/dev/null || true

    boot_part="${LOOPDEV}p1"
    root_part="${LOOPDEV}p2"
    ensure_partition_node "$boot_part" || die "Cannot create boot partition device: $boot_part"
    ensure_partition_node "$root_part" || die "Cannot create root partition device: $root_part"

    if (( grow_gib > 0 || grow_root_mib > 0 )); then
        log "Checking and expanding root filesystem"
        local fsck_rc=0
        e2fsck -f -p "$root_part" || fsck_rc=$?
        (( fsck_rc <= 1 )) || die "e2fsck failed with exit code $fsck_rc"
        resize2fs "$root_part"
    fi

    log "Mounting image filesystems"
    mount "$root_part" "$ROOTFS"
    mkdir -p "$ROOTFS/boot/firmware"
    mount "$boot_part" "$ROOTFS/boot/firmware"

    mount --rbind /dev "$ROOTFS/dev"
    mount --make-rslave "$ROOTFS/dev"
    mount --rbind /sys "$ROOTFS/sys"
    mount --make-rslave "$ROOTFS/sys"
    mount -t proc proc "$ROOTFS/proc"
    mount --rbind /run "$ROOTFS/run"
    mount --make-rslave "$ROOTFS/run"
    cp -L /etc/resolv.conf "$ROOTFS/etc/resolv.conf"

    register_arm64_binfmt
    chroot "$ROOTFS" /bin/bash -c '/bin/true && /usr/bin/apt-get --version >/dev/null' ||
        die "ARM64 chroot execution test failed (including child executable test)"
}

unmount_image_rootfs() {
    local rc=0
    if [[ -n "${ROOTFS:-}" && -d "$ROOTFS" ]] && mountpoint -q "$ROOTFS"; then
        sync
        if ! umount -R "$ROOTFS"; then
            echo "ERROR: failed to unmount image filesystems under $ROOTFS" >&2
            return 1
        fi
    fi
    if [[ -n "${LOOPDEV:-}" ]]; then
        if ! losetup -d "$LOOPDEV"; then
            echo "ERROR: failed to detach image loop device $LOOPDEV" >&2
            rc=1
        else
            LOOPDEV=""
        fi
    fi
    return "$rc"
}


write_build_manifest() {
    local path="$1"
    shift
    {
        printf 'piBrick OS build metadata\\n'
        printf 'Generated: %s\\n' "$(TZ=Asia/Jakarta date --iso-8601=seconds)"
        for item in "$@"; do printf '%s\\n' "$item"; done
    } > "$path"
}



write_pibrick_release_identity() {
    local rootfs="$1"
    log "Writing piBrick OS ${OS_VERSION} identity while preserving Raspberry Pi OS base metadata"
    python3 - "$rootfs" "$OS_VERSION" <<'PY_RELEASE'
from pathlib import Path
import re
import shlex
import sys

root = Path(sys.argv[1])
version = sys.argv[2]


def parse_release(path):
    values = {}
    if not path.exists():
        return values
    for line in path.read_text(errors="replace").splitlines():
        match = re.match(r"^([A-Z][A-Z0-9_]*)=(.*)$", line)
        if not match:
            continue
        key, raw = match.groups()
        try:
            parsed = shlex.split(raw, comments=False, posix=True)
            values[key] = parsed[0] if parsed else ""
        except ValueError:
            values[key] = raw.strip().strip('"').strip("'")
    return values


def update_keys(path, updates, create_order=()):
    lines = path.read_text(errors="replace").splitlines() if path.exists() else []
    remaining = dict(updates)
    output = []
    for line in lines:
        match = re.match(r"^([A-Z][A-Z0-9_]*)=", line)
        if match and match.group(1) in remaining:
            key = match.group(1)
            output.append(f"{key}={shlex.quote(str(remaining.pop(key)))}")
        else:
            output.append(line)
    for key in create_order:
        if key in remaining:
            output.append(f"{key}={shlex.quote(str(remaining.pop(key)))}")
    for key, value in remaining.items():
        output.append(f"{key}={shlex.quote(str(value))}")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("\n".join(output).rstrip() + "\n")


os_release = root / "etc/os-release"
os_values = parse_release(os_release)
base_version = os_values.get("VERSION_ID", "")
base_codename = os_values.get("VERSION_CODENAME", "")
if base_version and base_codename:
    base_version = f"{base_version} ({base_codename})"
elif not base_version:
    base_version = os_values.get("VERSION", "unknown")

# Keep upstream distribution identity, release, codename and URLs intact.
# Only customize the display name and add piBrick vendor-specific fields.
os_updates = {
    "PRETTY_NAME": f"piBrick OS {version} (based on Raspberry Pi OS)",
    "PIBRICK_VERSION": version,
    "PIBRICK_BASE": "Raspberry Pi OS",
    "PIBRICK_BASE_VERSION": base_version or "unknown",
}
update_keys(os_release, os_updates, ("PRETTY_NAME",))

# Keep LSB distributor/release/codename values. Customize only description
# and add the piBrick version. If absent, derive compatibility fields from
# the original os-release before it was modified.
lsb_release = root / "etc/lsb-release"
lsb_values = parse_release(lsb_release)
lsb_updates = {
    "DISTRIB_DESCRIPTION": f"piBrick OS {version} (based on Raspberry Pi OS)",
    "PIBRICK_VERSION": version,
}
if not lsb_values:
    lsb_updates.update({
        "DISTRIB_ID": os_values.get("ID", "Debian"),
        "DISTRIB_RELEASE": os_values.get("VERSION_ID", ""),
        "DISTRIB_CODENAME": os_values.get("VERSION_CODENAME", ""),
    })
update_keys(lsb_release, lsb_updates,
            ("DISTRIB_ID", "DISTRIB_RELEASE", "DISTRIB_CODENAME", "DISTRIB_DESCRIPTION"))

# Raspberry Pi OS's /etc/rpi-issue, APT sources and package identity remain
# untouched. Keep a simple authoritative piBrick version file as well.
version_file = root / "etc/pibrick-os/version"
version_file.parent.mkdir(parents=True, exist_ok=True)
version_file.write_text(version + "\n")
PY_RELEASE
}

install_firstboot() {
    local flavour="$1"
    local target="$ROOTFS/root/firstboot"
    install -d -m 0755 "$target"
    install -m 0755 /workspace/firstboot/minimal-firstboot.sh "$target/"
    if [[ "$flavour" != "minimal" ]]; then
        install -m 0755 "/workspace/firstboot/${flavour}-firstboot.sh" "$target/"
    fi
    sed "s/__FLAVOUR__/${flavour}/g" /workspace/firstboot/firstboot-runner.template > "$target/firstboot-runner.sh"
    chmod 0755 "$target/firstboot-runner.sh"
    cat > "$ROOTFS/etc/systemd/system/pibrick-firstboot.service" <<'UNIT'
[Unit]
Description=piBrick one-time first boot configuration
After=multi-user.target cloud-final.service
Wants=multi-user.target
ConditionPathExists=/root/firstboot/firstboot-runner.sh

[Service]
Type=oneshot
ExecStart=/bin/bash /root/firstboot/firstboot-runner.sh
TimeoutStartSec=infinity

[Install]
WantedBy=multi-user.target
UNIT
    install -d "$ROOTFS/etc/systemd/system/multi-user.target.wants"
    ln -sfn ../pibrick-firstboot.service "$ROOTFS/etc/systemd/system/multi-user.target.wants/pibrick-firstboot.service"
}

run_minimal_stage() {
    local WORK="$1"
    local IMG="$WORK/source.img"
    local DRIVER_SOURCE="$WORK/pibrick-drivers"
    local DRIVER_REPO="https://github.com/amarullz/pibrick-drivers.git"
    local DRIVER_REF="${DRIVER_REF:-main}"
    local ENABLE_BETA="${ENABLE_BETA:-1}"
    [[ -s "$IMG" ]] || die "Minimal source image is missing: $IMG"
    [[ -f /workspace/config/pibrick-config.txt ]] || die "Missing piBrick config template"

log "Preparing piBrick driver source"
if [[ -d "$DRIVER_SOURCE/.git" ]]; then
    trust_git_checkout "$DRIVER_SOURCE"
    git -C "$DRIVER_SOURCE" fetch --tags origin
else
    rm -rf "$DRIVER_SOURCE"
    git clone --filter=blob:none "$DRIVER_REPO" "$DRIVER_SOURCE"
    trust_git_checkout "$DRIVER_SOURCE"
    git -C "$DRIVER_SOURCE" fetch --tags origin
fi
git -C "$DRIVER_SOURCE" checkout "$DRIVER_REF"
DRIVER_COMMIT="$(git -C "$DRIVER_SOURCE" rev-parse --short HEAD)"
echo "Driver commit: $DRIVER_COMMIT"
printf 'DRIVER_COMMIT=%q\n' "$DRIVER_COMMIT" >> "$WORK/build.conf"

# Keep the boot partition unchanged and provide approximately 3.8 GiB for
# the minimal root filesystem before apt upgrades and package installation.
# The operation is idempotent, so interrupted builds can safely resume.
MINIMAL_ROOT_MIB=3900
mount_image_rootfs "$IMG" "$WORK" 0 "$MINIMAL_ROOT_MIB"

log "Applying piBrick boot configuration"
CONFIG_TXT="$ROOTFS/boot/firmware/config.txt"
[[ -f "$CONFIG_TXT" ]] || die "Boot config not found: $CONFIG_TXT"
if ! grep -q '^## piBrick OS Configurations$' "$CONFIG_TXT"; then
    {
        printf '\n'
        cat /workspace/config/pibrick-config.txt
        printf '\n'
    } >> "$CONFIG_TXT"
fi

# Enable the Plymouth boot splash. Raspberry Pi OS reads cmdline.txt as one
# line, so append each required kernel argument only when it is not present.
CMDLINE_TXT="$ROOTFS/boot/firmware/cmdline.txt"
[[ -f "$CMDLINE_TXT" ]] || die "Boot command line not found: $CMDLINE_TXT"
cmdline="$(<"$CMDLINE_TXT")"
for argument in quiet splash plymouth.ignore-serial-consoles logo.nologo; do
    case " $cmdline " in
        *" $argument "*) ;;
        *) cmdline="${cmdline:+$cmdline }$argument" ;;
    esac
done
printf '%s\n' "$cmdline" > "$CMDLINE_TXT"
log "Enabled Plymouth splash kernel arguments in cmdline.txt"

log "Staging minimal package manifest and piBrick driver source"
install -D -m 0644 /workspace/config/minimal-packages.txt "$ROOTFS/root/pibrick-minimal-packages.txt"
: > "$ROOTFS/root/pibrick-app-packages.txt"
for app_dir in /workspace/apps/*; do
    [[ -d "$app_dir" ]] || continue
    if [[ -f "$app_dir/packages.txt" ]]; then
        grep -Ev '^[[:space:]]*(#|$)' "$app_dir/packages.txt" >> "$ROOTFS/root/pibrick-app-packages.txt" || true
    fi
done
sort -u -o "$ROOTFS/root/pibrick-app-packages.txt" "$ROOTFS/root/pibrick-app-packages.txt"
rm -rf "$ROOTFS/root/pibrick-drivers"
cp -a "$DRIVER_SOURCE" "$ROOTFS/root/pibrick-drivers"

log "Applying Raspberry Pi APT channel, upgrading OS, and installing CM5 kernel"
log "Running standalone minimal guest installer"
install -D -m 0755 /workspace/guest/minimal-install.sh "$ROOTFS/root/minimal-install.sh"

PIBRICK_ENABLE_BETA="$ENABLE_BETA" chroot "$ROOTFS" /bin/bash /root/minimal-install.sh
rm -f "$ROOTFS/root/minimal-install.sh" "$ROOTFS/root/pibrick-minimal-packages.txt" "$ROOTFS/root/pibrick-app-packages.txt"

write_pibrick_release_identity "$ROOTFS"

log "Installing piBrick custom applications"
for app_dir in /workspace/apps/*; do
    [[ -d "$app_dir" ]] || continue
    if [[ -f "$app_dir/install.sh" ]]; then
        echo "  Installing ${app_dir##*/}"
        DESTDIR="$ROOTFS" bash "$app_dir/install.sh"
    fi
done

TARGET_KERNEL="$(find "$ROOTFS/lib/modules" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' 2>/dev/null | grep 'rpi-2712' | sort -V | tail -n 1 || true)"
[[ -n "$TARGET_KERNEL" ]] || TARGET_KERNEL="unknown"
printf 'KERNEL_VERSION=%q\n' "$TARGET_KERNEL" >> "$WORK/build.conf"

install_firstboot minimal

write_build_manifest "$WORK/minimal-manifest.txt" \
    "OS version: ${OS_VERSION}" \
    "Driver commit: ${DRIVER_COMMIT}" \
    "Kernel: ${TARGET_KERNEL}" \
    "Kernel channel: $([[ "$ENABLE_BETA" == "1" ]] && echo Beta || echo Stable)" \
    "Desktop base: CLI minimal"
unmount_image_rootfs

    touch "$WORK/.minimal-configured"
    log "Minimal image configuration completed"
}

run_full_stage() {
    local WORK="$1"
    local FLAVOUR="${DESKTOP_FLAVOUR:?DESKTOP_FLAVOUR must be gnome or kde}"
    local IMG="$WORK/full.img"
    local TARGET_GIB="${FULL_IMAGE_GIB:-8}"
    case "$FLAVOUR" in
        gnome) local GUEST_SCRIPT="/workspace/guest/gnome-install.sh"; local PACKAGE_FILE="/workspace/config/gnome-packages.txt" ;;
        kde) local GUEST_SCRIPT="/workspace/guest/kde-install.sh"; local PACKAGE_FILE="/workspace/config/kde-packages.txt" ;;
        *) die "Unsupported desktop flavour: $FLAVOUR" ;;
    esac
    [[ -s "$IMG" ]] || die "Full-build working image is missing: $IMG"
    [[ -f "$GUEST_SCRIPT" && -f "$PACKAGE_FILE" ]] || die "Desktop installer or package manifest is missing"
    mount_image_rootfs "$IMG" "$WORK" "$TARGET_GIB"
write_pibrick_release_identity "$ROOTFS"

install_firstboot "$FLAVOUR"
log "Staging ${FLAVOUR} guest installer and package manifest"
install -D -m 0755 "$GUEST_SCRIPT" "$ROOTFS/root/${FLAVOUR}-install.sh"
install -D -m 0644 "$PACKAGE_FILE" "$ROOTFS/root/pibrick-desktop-packages.txt"

log "Running ${FLAVOUR} guest installer inside target root filesystem"

chroot "$ROOTFS" /bin/bash "/root/${FLAVOUR}-install.sh"
rm -f "$ROOTFS/root/${FLAVOUR}-install.sh" "$ROOTFS/root/pibrick-desktop-packages.txt"
unmount_image_rootfs

    touch "$WORK/.full-configured"
    log "${FLAVOUR} full-build configuration completed"
}

export_image() {
    local source="$1" output="$2" label="$3"
    local partial="${output}.partial"
    mkdir -p "$(dirname "$output")"
    rm -f "$partial"
    log "Exporting ${label} raw image"
    cp --reflink=auto --sparse=always -- "$source" "$partial"
    [[ "$(stat -c '%s' "$source")" == "$(stat -c '%s' "$partial")" ]] || die "${label} image size mismatch"
    cmp -s -- "$source" "$partial" || die "${label} image verification failed"
    mv -f "$partial" "$output"
    sha256sum "$output" > "${output}.sha256"
    if [[ -n "${PIBRICK_HOST_UID:-}" && -n "${PIBRICK_HOST_GID:-}" ]]; then
        chown "${PIBRICK_HOST_UID}:${PIBRICK_HOST_GID}" "$output" "${output}.sha256"
    fi
}

#!/usr/bin/env bash
set -Eeuo pipefail

[[ $EUID -eq 0 ]] || die "The build container must run as root"
for command_name in losetup mount umount chroot xz apt-get sha256sum sfdisk partprobe udevadm git rsync; do
    command -v "$command_name" >/dev/null 2>&1 || die "Missing build tool: $command_name"
done

mkdir -p "$WORK_BASE" "$OUT_DIR/minimal" "$OUT_DIR/minimal/xz" "$OUT_DIR/full/gnome" "$OUT_DIR/full/kde" "$IMAGE_DIR"

clear || true
cat <<'BANNER'
====================================================
                 piBrick OS Builder
====================================================

Two-stage image builder:
  1. Minimal: Raspberry Pi OS + CM5 kernel + piBrick drivers
  2. Full:    GNOME Full or KDE Desktop

A successful minimal image is saved and can be reused
for building another desktop flavour later.
BANNER

stage_description() {
    local dir="$1"
    if [[ -f "$dir/.full-exported" ]]; then
        printf 'full image exported'
    elif [[ -f "$dir/.full-configured" ]]; then
        printf 'full build configured; export pending'
    elif [[ -f "$dir/.minimal-exported" ]]; then
        printf 'minimal ready; full build pending'
    elif [[ -f "$dir/.minimal-configured" ]]; then
        printf 'minimal configured; export pending'
    elif [[ -s "$dir/source.img" ]]; then
        printf 'source prepared; minimal build pending'
    else
        printf 'work initialized; source preparation pending'
    fi
}

# Only new-format workspaces with saved configuration are resumable here.
mapfile -t EXISTING_WORKS < <(
    while IFS= read -r -d '' config_file; do
        if grep -qx "BUILDER_VERSION=$BUILDER_VERSION" "$config_file"; then
            printf '%s\n' "${config_file%/build.conf}"
        fi
    done < <(find "$WORK_BASE" -mindepth 2 -maxdepth 2 -type f -name build.conf -print0 2>/dev/null) |
        sort -r
)

RESUME_WORK=""
if ((${#EXISTING_WORKS[@]})); then
    echo "Existing workspaces:"
    for index in "${!EXISTING_WORKS[@]}"; do
        item="${EXISTING_WORKS[$index]}"
        size="-"
        if [[ -s "$item/source.img" ]]; then
            size="$(numfmt --to=iec-i --suffix=B "$(stat -c '%s' "$item/source.img")")"
        elif [[ -s "$item/full.img" ]]; then
            size="$(numfmt --to=iec-i --suffix=B "$(stat -c '%s' "$item/full.img")")"
        fi
        printf '  %d. %-42s %-9s %s\n' "$((index + 1))" "${item##*/}" "$size" "$(stage_description "$item")"
    done
    echo "  N. Start a new build"
    read -r -p "Resume which workspace? [N]: " resume_choice
    if [[ "$resume_choice" =~ ^[0-9]+$ ]] &&
       (( resume_choice >= 1 && resume_choice <= ${#EXISTING_WORKS[@]} )); then
        RESUME_WORK="${EXISTING_WORKS[$((resume_choice - 1))]}"
    elif [[ -n "$resume_choice" && ! "$resume_choice" =~ ^[Nn]$ ]]; then
        die "Invalid workspace selection"
    fi
else
    echo "No resumable workspaces found. Starting a new build."
fi

download_configured_rpios_image() {
    local url="$RPIOS_LITE_ARM64_IMAGE_URL"
    local filename partial destination

    [[ -n "$url" ]] || {
        echo "No Raspberry Pi OS image was found in images/ or output/."
        echo "Set RPIOS_LITE_ARM64_IMAGE_URL in pibrick-os.ini, or download"
        echo "Raspberry Pi OS Lite 64-bit manually from:"
        echo "  https://www.raspberrypi.com/software/operating-systems/"
        echo "Then place the .img or .img.xz file in images/."
        return 1
    }

    filename="${url%%\?*}"
    filename="${filename##*/}"
    [[ -n "$filename" && "$filename" != "$url" ]] || {
        echo "RPIOS_LITE_ARM64_IMAGE_URL must point to a downloadable filename." >&2
        return 1
    }

    destination="$IMAGE_DIR/$filename"
    partial="${destination}.part"

    if [[ -s "$destination" ]]; then
        echo "Configured Raspberry Pi OS image already exists: images/$filename"
        if [[ "$destination" == *.xz ]]; then
            xz -t "$destination" || {
                echo "Existing download is not a valid XZ archive; removing it."
                rm -f "$destination"
            }
        fi
    fi

    if [[ ! -s "$destination" ]]; then
        echo
        echo "No source image was found in images/ or output/."
        echo "Configured Raspberry Pi OS Lite 64-bit download:"
        echo "  $url"
        echo
        read -r -p "Download it into images/ now? [Y/n]: " download_choice
        download_choice="${download_choice:-Y}"
        [[ "$download_choice" =~ ^[Yy]$ ]] || {
            echo "Download cancelled. Download the image manually and place it in:"
            echo "  $IMAGE_DIR"
            return 1
        }

        mkdir -p "$IMAGE_DIR"
        rm -f "$partial"
        log "Downloading Raspberry Pi OS Lite 64-bit base image"
        curl --fail --location --retry 3 --retry-delay 2 \
            --progress-bar --output "$partial" "$url" ||
            { rm -f "$partial"; die "Raspberry Pi OS image download failed"; }

        [[ -s "$partial" ]] || { rm -f "$partial"; die "Downloaded image is empty"; }
        if [[ "$partial" == *.part && "$filename" == *.xz ]]; then
            xz -t "$partial" || { rm -f "$partial"; die "Downloaded file is not a valid XZ archive"; }
        fi
        mv -f "$partial" "$destination"
        log "Downloaded base image: images/$filename"
    fi
}

if [[ -n "$RESUME_WORK" ]]; then
    WORK="$RESUME_WORK"
    [[ -f "$WORK/build.conf" ]] || die "Workspace configuration is missing"
    # This file is generated by the builder using printf %q values.
    # shellcheck disable=SC1090
    source "$WORK/build.conf"
    [[ "${BUILDER_VERSION:-}" == "$BUILDER_VERSION" ]] ||
        die "This workspace was created by an incompatible builder version. Keep it for reference and start a new build."
    [[ "$OUTPUT_NAME" =~ ^[a-zA-Z0-9._-]+$ ]] || die "Saved output name is invalid"
    [[ "$DESKTOP_FLAVOUR" == "minimal" || "$DESKTOP_FLAVOUR" == "gnome" || "$DESKTOP_FLAVOUR" == "kde" ]] || die "Saved build flavour is invalid"
    [[ "$INPUT_KIND" == "clean" || "$INPUT_KIND" == "minimal" ]] || die "Saved input type is invalid"
    echo
    echo "Resuming workspace: ${WORK##*/}"
    echo "Stage: $(stage_description "$WORK")"
else
    CLEAN_IMAGE_COUNT="$(find "$IMAGE_DIR" -maxdepth 1 -type f \( -name '*.img' -o -name '*.img.xz' \) -print 2>/dev/null | wc -l)"
    MINIMAL_IMAGE_COUNT="$(
        {
            if [[ -d "$OUT_DIR/minimal" ]]; then
                find "$OUT_DIR/minimal" -maxdepth 2 -type f \( -name '*.img' -o -name '*.img.xz' \) ! -path "$OUT_DIR/minimal/xz/*" -print
            fi
            if [[ -d "$OUT_DIR/minimal/xz" ]]; then
                find "$OUT_DIR/minimal/xz" -maxdepth 1 -type f -name '*.img.xz' -print
            fi
        } | wc -l
    )"
    if (( CLEAN_IMAGE_COUNT == 0 && MINIMAL_IMAGE_COUNT == 0 )); then
        download_configured_rpios_image ||
            die "No base image is available. Add a Raspberry Pi OS image to images/ and run the builder again."
    fi

    echo
    echo "Select source image type:"
    echo "  1. Clean Raspberry Pi OS image from /images"
    echo "  2. Successful minimal image from /output/minimal"
    read -r -p "Source type [1]: " source_type
    source_type="${source_type:-1}"

    IMAGE_FILES=()
    INPUT_KIND=""
    case "$source_type" in
        1)
            INPUT_KIND="clean"
            mapfile -t IMAGE_FILES < <(
                find "$IMAGE_DIR" -maxdepth 1 -type f \( -name '*.img' -o -name '*.img.xz' \) -print | sort
            )
            ;;
        2)
            INPUT_KIND="minimal"
            mapfile -t IMAGE_FILES < <(
                find "$OUT_DIR/minimal" -maxdepth 2 -type f \( -name '*.img' -o -name '*.img.xz' \) \
                    ! -path "$OUT_DIR/minimal/xz/*" -print
                find "$OUT_DIR/minimal/xz" -maxdepth 1 -type f -name '*.img.xz' -print 2>/dev/null
            )
            mapfile -t IMAGE_FILES < <(printf '%s\n' "${IMAGE_FILES[@]}" | sed '/^$/d' | sort -u)
            ;;
        *) die "Invalid source type" ;;
    esac

    ((${#IMAGE_FILES[@]})) || {
        if [[ "$INPUT_KIND" == "clean" ]]; then
            die "No .img or .img.xz files found in /images"
        else
            die "No successful minimal images found in /output/minimal"
        fi
    }

    echo
    if [[ "$INPUT_KIND" == "clean" ]]; then
        echo "Available clean Raspberry Pi OS images:"
    else
        echo "Available minimal piBrick OS images:"
    fi
    for index in "${!IMAGE_FILES[@]}"; do
        file="${IMAGE_FILES[$index]}"
        printf '  %d. %s (%s)\n' "$((index + 1))" "${file#"$PROJECT_DIR"/}" "$(numfmt --to=iec-i --suffix=B "$(stat -c '%s' "$file")")"
    done
    read -r -p "Choose source image [1]: " image_choice
    image_choice="${image_choice:-1}"
    [[ "$image_choice" =~ ^[0-9]+$ ]] || die "Invalid image selection"
    (( image_choice >= 1 && image_choice <= ${#IMAGE_FILES[@]} )) || die "Image selection is out of range"
    IMAGE_SOURCE="${IMAGE_FILES[$((image_choice - 1))]}"

    if [[ "$INPUT_KIND" == "minimal" ]]; then
        echo
        echo "NOTE: Reusing a minimal image skips minimal-stage firmware and Wi-Fi provisioning."
        echo "For the new Wi-Fi firmware/NetworkManager fixes, start from a clean Raspberry Pi OS image."
    fi

    echo
    echo "Choose build flavour:"
    echo "  1. Minimal only"
    echo "  2. GNOME Full (gnomeforpi-based)"
    echo "  3. KDE Plasma Desktop (Standard)"
    read -r -p "Build flavour [1]: " desktop_choice
    desktop_choice="${desktop_choice:-1}"
    case "$desktop_choice" in
        1) DESKTOP_FLAVOUR="minimal"; DESKTOP_LABEL="Minimal only" ;;
        2) DESKTOP_FLAVOUR="gnome"; DESKTOP_LABEL="GNOME Full" ;;
        3) DESKTOP_FLAVOUR="kde"; DESKTOP_LABEL="KDE Plasma Desktop" ;;
        *) die "Invalid build flavour" ;;
    esac

    echo
    read -r -p "Output image name [pibrick-os]: " OUTPUT_NAME
    OUTPUT_NAME="${OUTPUT_NAME:-pibrick-os}"
    [[ "$OUTPUT_NAME" =~ ^[a-zA-Z0-9._-]+$ ]] || die "Output name may contain only letters, numbers, dot, underscore and hyphen"

    ENABLE_BETA=1
    KERNEL_LABEL="Beta"
    DRIVER_REF="main"
    if [[ "$INPUT_KIND" == "clean" ]]; then
        echo
        echo "Raspberry Pi software channel:"
        echo "  1. Beta (recommended; enables CM5 Suspend-to-RAM preview)"
        echo "  2. Stable"
        read -r -p "Kernel/software channel [1]: " channel_choice
        channel_choice="${channel_choice:-1}"
        case "$channel_choice" in
            1) ENABLE_BETA=1; KERNEL_LABEL="Beta" ;;
            2) ENABLE_BETA=0; KERNEL_LABEL="Stable" ;;
            *) die "Invalid software channel" ;;
        esac

        echo
        echo "piBrick driver source:"
        echo "  1. Latest main branch"
        echo "  2. Specify branch, tag or commit"
        read -r -p "Driver version [1]: " driver_choice
        case "${driver_choice:-1}" in
            1) DRIVER_REF="main" ;;
            2)
                read -r -p "Branch, tag or commit: " DRIVER_REF
                [[ -n "$DRIVER_REF" ]] || die "Driver ref cannot be empty"
                ;;
            *) die "Invalid driver selection" ;;
        esac
    else
        ENABLE_BETA=0
        KERNEL_LABEL="Inherited from minimal image"
        DRIVER_REF="inherited"
    fi

    BUILD_DATE="$(TZ=Asia/Jakarta date +%Y%m%d)"
    BUILD_COUNTER=1
    while [[ -e "$WORK_BASE/${OUTPUT_NAME}-${DESKTOP_FLAVOUR}-${BUILD_DATE}-${BUILD_COUNTER}" ||
             -e "$OUT_DIR/minimal/${OUTPUT_NAME}-${OS_VERSION}-minimal-${BUILD_DATE}-${BUILD_COUNTER}.img" ||
             -e "$OUT_DIR/full/${DESKTOP_FLAVOUR}/${OUTPUT_NAME}-${OS_VERSION}-${DESKTOP_FLAVOUR}-${BUILD_DATE}-${BUILD_COUNTER}.img" ]]; do
        ((BUILD_COUNTER += 1))
    done

    WORK="$WORK_BASE/${OUTPUT_NAME}-${DESKTOP_FLAVOUR}-${BUILD_DATE}-${BUILD_COUNTER}"
    MINIMAL_IMG_NAME="${OUTPUT_NAME}-${OS_VERSION}-minimal-${BUILD_DATE}-${BUILD_COUNTER}.img"
    FULL_IMG_NAME="${OUTPUT_NAME}-${OS_VERSION}-${DESKTOP_FLAVOUR}-${BUILD_DATE}-${BUILD_COUNTER}.img"
    mkdir -p "$WORK"

    {
        printf 'BUILDER_VERSION=%q\n' "$BUILDER_VERSION"
        printf 'OUTPUT_NAME=%q\n' "$OUTPUT_NAME"
        printf 'DESKTOP_FLAVOUR=%q\n' "$DESKTOP_FLAVOUR"
        printf 'INPUT_KIND=%q\n' "$INPUT_KIND"
        printf 'IMAGE_SOURCE=%q\n' "$IMAGE_SOURCE"
        printf 'ENABLE_BETA=%q\n' "$ENABLE_BETA"
        printf 'KERNEL_LABEL=%q\n' "$KERNEL_LABEL"
        printf 'DRIVER_REF=%q\n' "$DRIVER_REF"
        printf 'OS_VERSION=%q\n' "$OS_VERSION"
        printf 'BUILD_DATE=%q\n' "$BUILD_DATE"
        printf 'BUILD_COUNTER=%q\n' "$BUILD_COUNTER"
        printf 'MINIMAL_IMG_NAME=%q\n' "$MINIMAL_IMG_NAME"
        printf 'FULL_IMG_NAME=%q\n' "$FULL_IMG_NAME"
        printf 'FULL_IMAGE_GIB=%q\n' "$FULL_IMAGE_GIB"
    } > "$WORK/build.conf"

    echo
    echo "===================================================="
    echo "                 Build Configuration"
    echo "===================================================="
    printf 'Workspace:       %s\n' "${WORK##*/}"
    printf 'Source image:    %s\n' "${IMAGE_SOURCE#"$PROJECT_DIR"/}"
    printf 'Source type:     %s\n' "$INPUT_KIND"
    printf 'Desktop:         %s\n' "$DESKTOP_LABEL"
    printf 'Software channel:%s\n' " $KERNEL_LABEL"
    if [[ "$INPUT_KIND" == "clean" ]]; then
        printf 'Minimal output:  output/minimal/%s\n' "$MINIMAL_IMG_NAME"
    else
        printf 'Minimal source:  reused; no minimal rebuild\n'
    fi
    printf 'Full output:     output/full/%s/%s\n' "$DESKTOP_FLAVOUR" "$FULL_IMG_NAME"
    echo "===================================================="
    read -r -p "Start this build? [Y/n]: " confirm
    confirm="${confirm:-Y}"
    if [[ ! "$confirm" =~ ^[Yy]$ ]]; then
        rm -rf "$WORK"
        echo "Build cancelled."
        exit 0
    fi
fi

# Preserve the workspace on failure. The stage scripts each release their
# mounts/loop devices on exit; this trap also catches an interrupted stage.
cleanup_builder() {
    set +e
    if ! unmount_image_rootfs; then
        BUILD_SUCCESS=0
    fi
    if [[ "$BUILD_SUCCESS" -eq 1 ]]; then
        rm -rf "$WORK"
    elif [[ -n "$WORK" && -d "$WORK" ]]; then
        echo "Workspace retained for resume/debugging: $WORK" >&2
    fi
}
trap cleanup_builder EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'rc=$?; printf "\nERROR: command failed (exit %s) at line %s: %s\n" "$rc" "${BASH_LINENO[0]:-?}" "$BASH_COMMAND" >&2' ERR

IMG="$WORK/source.img"
if [[ ! -s "$IMG" ]]; then
    [[ -n "${IMAGE_SOURCE:-}" && -f "$IMAGE_SOURCE" ]] || die "Source image is unavailable and no prepared source.img exists"
    log "Preparing source image"
    SOURCE_PARTIAL="${IMG}.partial"
    rm -f "$SOURCE_PARTIAL"
    case "$IMAGE_SOURCE" in
        *.xz) xz -dc -- "$IMAGE_SOURCE" > "$SOURCE_PARTIAL" ;;
        *) cp --reflink=auto --sparse=always -- "$IMAGE_SOURCE" "$SOURCE_PARTIAL" ;;
    esac
    [[ -s "$SOURCE_PARTIAL" ]] || die "Prepared source image copy is empty"
    mv -f "$SOURCE_PARTIAL" "$IMG"
fi
[[ -s "$IMG" ]] || die "Prepared source image is empty"

if [[ "$INPUT_KIND" == "clean" ]]; then
    if [[ ! -f "$WORK/.minimal-configured" ]]; then
        log "Running minimal build stage"
        DRIVER_REF="$DRIVER_REF" ENABLE_BETA="$ENABLE_BETA" run_minimal_stage "$WORK"
    else
        log "Minimal configuration checkpoint found; skipping minimal package/driver stage"
    fi

    if [[ ! -f "$WORK/.minimal-exported" ]]; then
        MINIMAL_OUTPUT="$OUT_DIR/minimal/$MINIMAL_IMG_NAME"
        export_image "$IMG" "$MINIMAL_OUTPUT" "minimal"
        if [[ -f "$WORK/minimal-manifest.txt" ]]; then
            cp -f "$WORK/minimal-manifest.txt" "$OUT_DIR/minimal/${MINIMAL_IMG_NAME%.img}.manifest.txt"
        fi
        touch "$WORK/.minimal-exported"
    else
        MINIMAL_OUTPUT="$OUT_DIR/minimal/$MINIMAL_IMG_NAME"
        [[ -s "$MINIMAL_OUTPUT" ]] || die "Minimal export checkpoint exists but output is missing; remove .minimal-exported to retry"
        log "Verified minimal export; reusing it"
    fi
else
    if [[ ! -f "$WORK/.minimal-configured" ]]; then
        log "Using existing minimal image; skipping kernel and driver installation"
        touch "$WORK/.minimal-configured" "$WORK/.minimal-exported"
        printf '%s\n' "$IMAGE_SOURCE" > "$WORK/minimal-source-reference.txt"
        manifest_name="${IMAGE_SOURCE##*/}"
        manifest_name="${manifest_name%.xz}"
        manifest_name="${manifest_name%.img}"
        manifest_path="$OUT_DIR/minimal/${manifest_name}.manifest.txt"
        if [[ -f "$manifest_path" ]]; then
            cp -f "$manifest_path" "$WORK/minimal-manifest.txt"
        fi
    fi
fi

if [[ "$DESKTOP_FLAVOUR" == "minimal" ]]; then
    if [[ "$INPUT_KIND" == "minimal" ]]; then
        MINIMAL_OUTPUT="$OUT_DIR/minimal/$MINIMAL_IMG_NAME"
        export_image "$IMG" "$MINIMAL_OUTPUT" "minimal"
    fi
    log "Minimal-only build completed"
    echo "Minimal image: output/minimal/$MINIMAL_IMG_NAME"
    echo "OS version:    $OS_VERSION"
    echo "Workspace:     ${WORK##*/} (will be cleaned)"
    BUILD_SUCCESS=1
    exit 0
fi

FULL_IMG="$WORK/full.img"
if [[ ! -s "$FULL_IMG" ]]; then
    log "Creating independent full-build working copy"
    FULL_PARTIAL="${FULL_IMG}.partial"
    rm -f "$FULL_PARTIAL"
    cp --reflink=auto --sparse=always "$IMG" "$FULL_PARTIAL"
    mv -f "$FULL_PARTIAL" "$FULL_IMG"
fi

if [[ ! -f "$WORK/.full-configured" ]]; then
    log "Running ${DESKTOP_FLAVOUR} full-build stage"
    DESKTOP_FLAVOUR="$DESKTOP_FLAVOUR" FULL_IMAGE_GIB="$FULL_IMAGE_GIB" run_full_stage "$WORK"
else
    log "Full-build configuration checkpoint found; skipping desktop installation"
fi

if [[ ! -f "$WORK/.full-exported" ]]; then
    FULL_OUTPUT_DIR="$OUT_DIR/full/$DESKTOP_FLAVOUR"
    FULL_OUTPUT="$FULL_OUTPUT_DIR/$FULL_IMG_NAME"
    export_image "$FULL_IMG" "$FULL_OUTPUT" "${DESKTOP_FLAVOUR} full"
    touch "$WORK/.full-exported"
else
    FULL_OUTPUT_DIR="$OUT_DIR/full/$DESKTOP_FLAVOUR"
    FULL_OUTPUT="$FULL_OUTPUT_DIR/$FULL_IMG_NAME"
    [[ -s "$FULL_OUTPUT" ]] || die "Full export checkpoint exists but output is missing; remove .full-exported to retry"
    log "Verified full export; reusing it"
fi

# Save a copy of build metadata next to each exported image.
cp -f "$WORK/build.conf" "$OUT_DIR/full/$DESKTOP_FLAVOUR/${FULL_IMG_NAME}.build.conf"
if [[ "$INPUT_KIND" == "clean" ]]; then
    cp -f "$WORK/minimal-manifest.txt" "$OUT_DIR/minimal/${MINIMAL_IMG_NAME%.img}.manifest.txt"
fi
if [[ -n "${PIBRICK_HOST_UID:-}" && -n "${PIBRICK_HOST_GID:-}" ]]; then
    chown "${PIBRICK_HOST_UID}:${PIBRICK_HOST_GID}" "$OUT_DIR/full/$DESKTOP_FLAVOUR/${FULL_IMG_NAME}.build.conf"
    [[ "$INPUT_KIND" != "clean" ]] || chown "${PIBRICK_HOST_UID}:${PIBRICK_HOST_GID}" "$OUT_DIR/minimal/${MINIMAL_IMG_NAME%.img}.manifest.txt"
fi

log "Build completed successfully"
echo
echo "===================================================="
echo "                 piBrick OS Build"
echo "===================================================="
if [[ "$INPUT_KIND" == "clean" ]]; then
    echo "Minimal image: output/minimal/$MINIMAL_IMG_NAME"
    fi
echo "Full image:    output/full/$DESKTOP_FLAVOUR/$FULL_IMG_NAME"
echo "Desktop:       $DESKTOP_FLAVOUR"
echo "Workspace:     ${WORK##*/} (will be cleaned)"
echo "===================================================="
BUILD_SUCCESS=1
