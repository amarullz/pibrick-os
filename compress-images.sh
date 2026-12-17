#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="$PROJECT_DIR/output"
IMAGE_NAME="pibrick-os-builder:ubuntu24.04"

# Compression settings
XZ_THREADS="${XZ_THREADS:-2}"
XZ_PRESET="${XZ_PRESET:-9e}"

# Image shrinking settings
SHRINK_IMAGE="${SHRINK_IMAGE:-1}"
MIN_FREE_GB="${MIN_FREE_GB:-}"
MINIMAL_FREE_GB="${MINIMAL_FREE_GB:-1}"
GNOME_FREE_GB="${GNOME_FREE_GB:-2}"
SHRINK_MARGIN_PERCENT="${SHRINK_MARGIN_PERCENT:-10}"

# GitHub release asset limit: 2 GiB
GITHUB_LIMIT=$((2 * 1024 * 1024 * 1024))

die() {
    echo "ERROR: $*" >&2
    exit 1
}

# ------------------------------------------------------------
# Run inside the existing piBrick OS builder Docker container
# ------------------------------------------------------------

if [[ "${PIBRICK_COMPRESS_IN_DOCKER:-0}" != "1" ]]; then
    command -v docker >/dev/null 2>&1 || die "Docker is required."

    docker info >/dev/null 2>&1 ||
        die "Docker daemon is unavailable."

    docker image inspect "$IMAGE_NAME" >/dev/null 2>&1 || {
        echo "Builder image not found: $IMAGE_NAME" >&2
        echo "Run bash prepare.sh first." >&2
        exit 1
    }

    echo "Starting compression inside $IMAGE_NAME..."

    exec docker run --rm -it \
        --privileged \
        -e PIBRICK_COMPRESS_IN_DOCKER=1 \
        -e "XZ_THREADS=$XZ_THREADS" \
        -e "XZ_PRESET=$XZ_PRESET" \
        -e "SHRINK_IMAGE=$SHRINK_IMAGE" \
        -e "MIN_FREE_GB=$MIN_FREE_GB" \
        -e "MINIMAL_FREE_GB=$MINIMAL_FREE_GB" \
        -e "GNOME_FREE_GB=$GNOME_FREE_GB" \
        -e "SHRINK_MARGIN_PERCENT=$SHRINK_MARGIN_PERCENT" \
        -v "$PROJECT_DIR:/workspace" \
        -w /workspace \
        "$IMAGE_NAME" \
        bash /workspace/compress-images.sh
fi

# ------------------------------------------------------------
# Container requirements
# ------------------------------------------------------------

[[ "$EUID" -eq 0 ]] || die "Container must run as root."

for cmd in xz sha256sum numfmt stat find awk sed sort \
    losetup lsblk blkid blockdev e2fsck resize2fs parted truncate \
    tune2fs dumpe2fs udevadm mount umount mountpoint findmnt df mktemp; do
    command -v "$cmd" >/dev/null 2>&1 ||
        die "Required command missing in builder container: $cmd"
done

[[ "$XZ_THREADS" =~ ^[1-9][0-9]*$ ]] || die "Invalid XZ_THREADS."
[[ "$SHRINK_MARGIN_PERCENT" =~ ^[0-9]+$ ]] ||
    die "Invalid SHRINK_MARGIN_PERCENT."
(( SHRINK_MARGIN_PERCENT <= 50 )) ||
    die "SHRINK_MARGIN_PERCENT must be between 0 and 50."

LOOP_DEVICE=""
MOUNT_DIR=""

cleanup() {
    if [[ -n "$MOUNT_DIR" ]]; then
        if mountpoint -q "$MOUNT_DIR" 2>/dev/null; then
            umount "$MOUNT_DIR" 2>/dev/null || true
        fi
        rmdir "$MOUNT_DIR" 2>/dev/null || true
        MOUNT_DIR=""
    fi

    if [[ -n "$LOOP_DEVICE" ]]; then
        losetup -d "$LOOP_DEVICE" 2>/dev/null || true
        LOOP_DEVICE=""
    fi
}
trap cleanup EXIT

get_free_space_gb() {
    local image="$1"

    if [[ -n "$MIN_FREE_GB" ]]; then
        echo "$MIN_FREE_GB"
    elif [[ "$image" == *"/minimal/"* ]]; then
        echo "$MINIMAL_FREE_GB"
    elif [[ "$image" == *"/gnome/"* ]]; then
        echo "$GNOME_FREE_GB"
    else
        echo 2
    fi
}

shrink_image() {
    local image="$1"
    local reserve_gb="$2"

    local table
    local sector_size
    local root_partition
    local partition_number
    local partition_start
    local partition_end
    local block_size
    local used_bytes
    local reserve_bytes
    local margin_bytes
    local target_bytes
    local target_blocks
    local actual_blocks
    local target_sectors
    local new_end
    local image_size
    local fsck_status=0
    local partition_line
    local verified_end
    local last_partition_number
    local last_partition_end
    local offset_bytes
    local partition_bytes
    local fstype

    echo
    echo "============================================================"
    echo "FILESYSTEM SHRINKING (df-based sizing)"
    echo "============================================================"
    echo "Image: $image"
    echo "Free-space reserve: ${reserve_gb} GiB"
    echo "Safety margin: ${SHRINK_MARGIN_PERCENT}% of used space"

    [[ "$reserve_gb" =~ ^[0-9]+$ ]] ||
        die "Invalid free-space reserve: $reserve_gb"

    [[ -f "$image" && -s "$image" ]] || die "Image is missing or empty."

    [[ -z "$(losetup -j "$image")" ]] ||
        die "Image is already attached to a loop device."

    table="$(parted -m -s "$image" unit s print)"
    grep -q ':msdos:' <<< "$table" ||
        die "Unsupported partition table. Only MBR/msdos images are supported."

    # Raspberry Pi OS disk images use 512-byte logical sectors.
    sector_size=512

    # Parse the partition table itself instead of relying on kernel-created
    # /dev/loopXpN nodes. In some Docker/WSL setups --partscan exposes the
    # partitions to lsblk but does not create usable partition device nodes.
    local -a ext4_partitions=()
    # Parse the explicit filesystem field from parted's machine-readable output.
    # Use awk rather than Bash read/IFS: trailing empty fields and field splitting
    # differ between parted versions.
    while IFS=: read -r number start end; do
        [[ "$number" =~ ^[0-9]+$ ]] || continue
        ext4_partitions+=("$number:$start:$end")
    done < <(
        awk -F: '
            # parted -m fields are:
            # number:start:end:size:filesystem:name:flags
            /^[0-9]+:/ && $5 == "ext4" {
                print $1 ":" $2 ":" $3
            }
        ' <<< "$table"
    )

    if ((${#ext4_partitions[@]} != 1)); then
        echo "parted machine-readable partition table:" >&2
        printf '%s\\n' "$table" >&2
        die "Expected exactly one ext4 partition in the partition table; found ${#ext4_partitions[@]}."
    fi

    IFS=: read -r partition_number partition_start partition_end <<< "${ext4_partitions[0]}"
    partition_start="${partition_start%s}"
    partition_end="${partition_end%s}"

    [[ "$partition_start" =~ ^[0-9]+$ && "$partition_end" =~ ^[0-9]+$ ]] ||
        die "Could not parse ext4 partition boundaries."

    # Root must be the final partition so truncation cannot remove later data.
    read -r last_partition_number last_partition_end < <(
        awk -F: '
            /^[0-9]+:/ {
                n=$1
                e=$3
                sub(/s$/, "", e)
                if (n > max_n) {
                    max_n=n
                    max_e=e
                }
            }
            END {print max_n, max_e}
        ' <<< "$table"
    )
    [[ "$partition_number" == "$last_partition_number" ]] ||
        die "Root partition is not the final partition."

    offset_bytes=$((partition_start * sector_size))
    partition_bytes=$(((partition_end - partition_start + 1) * sector_size))

    # Attach only the root partition's byte range as a standalone loop device.
    LOOP_DEVICE="$(
        losetup --find --show \
            --offset "$offset_bytes" \
            --sizelimit "$partition_bytes" \
            "$image"
    )"
    [[ -b "$LOOP_DEVICE" ]] || die "Could not attach root filesystem loop device."

    fstype="$(blkid -p -s TYPE -o value "$LOOP_DEVICE" 2>/dev/null || true)"
    [[ "$fstype" == "ext4" ]] ||
        die "Root partition signature is not ext4 (detected: ${fstype:-none})."

    # Refuse to operate on a loop device that is mounted elsewhere.
    while read -r mountpoint; do
        [[ -z "$mountpoint" ]] || die "Root filesystem is mounted at $mountpoint."
    done < <(findmnt -rn -S "$LOOP_DEVICE" -o TARGET 2>/dev/null || true)

    echo "Loop device: $LOOP_DEVICE"
    echo "Root partition: partition $partition_number (standalone loop $LOOP_DEVICE)"
    echo "Sector size: $sector_size bytes"

    # Check and repair filesystem before mounting to measure it.
    echo
    echo "Checking ext4 filesystem..."
    fsck_status=0
    e2fsck -f -y "$LOOP_DEVICE" || fsck_status=$?
    (( fsck_status <= 1 )) || die "Initial e2fsck failed (status $fsck_status)."

    # Mount read-only so df can report actual allocated filesystem usage.
    MOUNT_DIR="$(mktemp -d /tmp/pibrick-rootfs.XXXXXX)"
    mount -o ro "$LOOP_DEVICE" "$MOUNT_DIR"

    used_bytes="$(df -B1 --output=used "$MOUNT_DIR" | tail -n 1 | tr -d ' ')"
    [[ "$used_bytes" =~ ^[0-9]+$ ]] || die "Could not read used bytes from df."

    umount "$MOUNT_DIR"
    rmdir "$MOUNT_DIR"
    MOUNT_DIR=""

    block_size="$(
        tune2fs -l "$LOOP_DEVICE" |
        awk -F: '/Block size:/ {gsub(/[[:space:]]/, "", $2); print $2}'
    )"
    [[ "$block_size" =~ ^[0-9]+$ ]] || die "Cannot determine ext4 block size."

    reserve_bytes=$((reserve_gb * 1024 * 1024 * 1024))
    margin_bytes=$(( (used_bytes * SHRINK_MARGIN_PERCENT + 99) / 100 ))
    target_bytes=$((used_bytes + margin_bytes + reserve_bytes))
    target_blocks=$(( (target_bytes + block_size - 1) / block_size ))

    echo
    echo "df used: $(numfmt --to=iec-i --suffix=B "$used_bytes")"
    echo "Safety margin: $(numfmt --to=iec-i --suffix=B "$margin_bytes")"
    echo "Free-space reserve: $(numfmt --to=iec-i --suffix=B "$reserve_bytes")"
    echo "Target filesystem: $(numfmt --to=iec-i --suffix=B "$((target_blocks * block_size))")"

    # Resize ext4 to the df-derived target. resize2fs will reject unsafe sizes.
    echo
    echo "Shrinking ext4 filesystem..."
    resize2fs "$LOOP_DEVICE" "$target_blocks"

    echo "Verifying resized filesystem..."
    fsck_status=0
    e2fsck -f -y "$LOOP_DEVICE" || fsck_status=$?
    (( fsck_status <= 1 )) || die "Post-resize e2fsck failed (status $fsck_status)."

    actual_blocks="$(
        dumpe2fs -h "$LOOP_DEVICE" 2>/dev/null |
        awk -F: '/Block count:/ {gsub(/[[:space:]]/, "", $2); print $2}'
    )"
    [[ "$actual_blocks" =~ ^[0-9]+$ ]] || die "Cannot read final ext4 block count."

    target_sectors=$(( (actual_blocks * block_size + sector_size - 1) / sector_size ))
    # Align partition size to 1 MiB.
    target_sectors=$(( ((target_sectors + 2047) / 2048) * 2048 ))
    new_end=$((partition_start + target_sectors - 1))

    if (( new_end >= partition_end )); then
        echo "No partition reduction needed; filesystem target does not fit smaller."
        losetup -d "$LOOP_DEVICE"
        LOOP_DEVICE=""
        return
    fi

    # Detach loop before editing the image partition table.
    losetup -d "$LOOP_DEVICE"
    LOOP_DEVICE=""

    echo
    echo "Shrinking root partition..."
    # GNU Parted still asks for confirmation when reducing a partition, even
    # in script mode. Pretend stdin is a terminal and explicitly answer Yes.
    printf 'Yes\n' | parted ---pretend-input-tty "$image" unit s \
        resizepart "$partition_number" "${new_end}s"

    table="$(parted -m -s "$image" unit s print)"
    partition_line="$(
        awk -F: -v n="$partition_number" '$1 == n {print; exit}' <<< "$table"
    )"
    [[ -n "$partition_line" ]] || die "Root partition missing after resize."

    verified_end="$(cut -d: -f3 <<< "$partition_line")"
    verified_end="${verified_end%s}"
    (( verified_end <= new_end + 1 )) || die "Partition resize verification failed."

    last_partition_end="$(
        awk -F: '
            /^[0-9]+:/ {
                e=$3
                sub(/s$/, "", e)
                if (e > max) max=e
            }
            END {print max}
        ' <<< "$table"
    )"
    [[ "$last_partition_end" =~ ^[0-9]+$ ]] ||
        die "Cannot determine final partition boundary."

    image_size=$(((last_partition_end + 1) * sector_size))

    echo
    echo "Truncating image to $(numfmt --to=iec-i --suffix=B "$image_size")..."
    truncate -s "$image_size" "$image"

    echo "Filesystem shrinking complete: $(du -h "$image" | awk '{print $1}')"
}

# ------------------------------------------------------------
# Find images without an existing compressed counterpart
# ------------------------------------------------------------

mapfile -t IMAGES < <(
    find "$OUTPUT_DIR" -type f -name '*.img' -print0 |
    while IFS= read -r -d '' image; do
        [[ -s "${image}.xz" ]] || printf '%s\n' "$image"
    done | sort
)

if ((${#IMAGES[@]} == 0)); then
    echo "All output images already have matching .xz files."
    exit 0
fi

echo "Images available for compression:"
for i in "${!IMAGES[@]}"; do
    size="$(du -h "${IMAGES[$i]}" | awk '{print $1}')"
    printf '  %2d. %-70s %8s\n' \
        "$((i+1))" "${IMAGES[$i]#"$PROJECT_DIR"/}" "$size"
done

echo
echo "Settings:"
echo "  Shrink filesystem: $SHRINK_IMAGE"
echo "  XZ threads:        $XZ_THREADS"
echo "  XZ preset:         $XZ_PRESET"
echo "  Minimal reserve:   ${MINIMAL_FREE_GB} GiB"
echo "  GNOME reserve:     ${GNOME_FREE_GB} GiB"
echo "  Used-space margin: ${SHRINK_MARGIN_PERCENT}%"
echo

read -r -p "Select image numbers (space-separated), or 'a' for all: " selection
[[ -n "$selection" ]] || { echo "Nothing selected."; exit 0; }

SELECTED=()
if [[ "$selection" == "a" || "$selection" == "A" ]]; then
    SELECTED=("${IMAGES[@]}")
else
    for number in $selection; do
        [[ "$number" =~ ^[0-9]+$ ]] || die "Invalid selection: $number"
        (( number >= 1 && number <= ${#IMAGES[@]} )) ||
            die "Selection out of range: $number"
        SELECTED+=("${IMAGES[$((number-1))]}")
    done
fi

# ------------------------------------------------------------
# Process selected images
# ------------------------------------------------------------

for image in "${SELECTED[@]}"; do
    output="${image}.xz"
    partial="${output}.partial"
    checksum="${output}.sha256"

    echo
    echo "============================================================"
    echo "Processing: ${image#"$PROJECT_DIR"/}"
    echo "============================================================"

    rm -f "$partial"

    if [[ "$SHRINK_IMAGE" == "1" ]]; then
        reserve_gb="$(get_free_space_gb "$image")"
        shrink_image "$image" "$reserve_gb"
    else
        echo "Filesystem shrinking disabled."
    fi

    original_size="$(stat -c '%s' "$image")"

    echo
    echo "============================================================"
    echo "XZ COMPRESSION"
    echo "============================================================"
    echo "Threads: $XZ_THREADS"
    echo "Preset:  $XZ_PRESET"

    xz \
        --threads="$XZ_THREADS" \
        -"$XZ_PRESET" \
        --verbose \
        --compress \
        --stdout \
        -- "$image" > "$partial"

    echo
    echo "Testing compressed archive..."
    xz -t -- "$partial"

    echo "Verifying compressed data against image..."
    xz -dc -- "$partial" | cmp -s - "$image" || {
        rm -f "$partial"
        die "Compression verification failed: $image"
    }

    mv -f "$partial" "$output"

    echo "Generating SHA-256..."
    (
        cd -- "$(dirname -- "$output")"
        sha256sum "$(basename -- "$output")" > "$(basename -- "$checksum")"
    )

    compressed_size="$(stat -c '%s' "$output")"
    saved=$((original_size - compressed_size))
    percentage=$((saved * 100 / original_size))

    echo
    echo "============================================================"
    echo "COMPRESSION COMPLETE"
    echo "============================================================"
    echo "Original:   $(numfmt --to=iec-i --suffix=B "$original_size")"
    echo "Compressed: $(numfmt --to=iec-i --suffix=B "$compressed_size")"
    echo "Saved:      $(numfmt --to=iec-i --suffix=B "$saved") ($percentage%)"

    if (( compressed_size < GITHUB_LIMIT )); then
        echo "GitHub:     PASS (below 2 GiB)"
    else
        excess=$((compressed_size - GITHUB_LIMIT))
        echo "GitHub:     TOO LARGE"
        echo "Excess:     $(numfmt --to=iec-i --suffix=B "$excess")"
    fi

    echo "Checksum:   ${checksum#"$PROJECT_DIR"/}"
done

echo
echo "All compression jobs completed."
