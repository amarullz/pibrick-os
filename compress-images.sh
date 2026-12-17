
#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="$PROJECT_DIR/output"

# Compression settings
XZ_THREADS="${XZ_THREADS:-2}"
XZ_PRESET="${XZ_PRESET:-9e}"

# GitHub release asset limit: 2 GiB
GITHUB_LIMIT=$((2 * 1024 * 1024 * 1024))

command -v xz >/dev/null 2>&1 || {
    echo "xz is required" >&2
    exit 1
}

command -v sha256sum >/dev/null 2>&1 || {
    echo "sha256sum is required" >&2
    exit 1
}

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
        "$((i+1))" \
        "${IMAGES[$i]#"$PROJECT_DIR"/}" \
        "$size"
done

echo
echo "Compression settings:"
echo "  Threads:  $XZ_THREADS"
echo "  Preset:   $XZ_PRESET"
echo

read -r -p "Select image numbers (space-separated), or 'a' for all: " selection
[[ -n "$selection" ]] || {
    echo "Nothing selected."
    exit 0
}

SELECTED=()

if [[ "$selection" == "a" || "$selection" == "A" ]]; then
    SELECTED=("${IMAGES[@]}")
else
    for number in $selection; do
        [[ "$number" =~ ^[0-9]+$ ]] || {
            echo "Invalid selection: $number" >&2
            exit 1
        }

        (( number >= 1 && number <= ${#IMAGES[@]} )) || {
            echo "Selection out of range: $number" >&2
            exit 1
        }

        SELECTED+=("${IMAGES[$((number-1))]}")
    done
fi

for image in "${SELECTED[@]}"; do
    output="${image}.xz"
    partial="${output}.partial"
    checksum="${output}.sha256"

    echo
    echo "============================================================"
    echo "Compressing: ${image#"$PROJECT_DIR"/}"
    echo "============================================================"

    rm -f "$partial"

    echo "Running XZ compression..."
    echo "This may take a while with extreme compression enabled."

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

    echo "Verifying image integrity..."

    xz -dc -- "$partial" | cmp -s - "$image" || {
        rm -f "$partial"
        echo "Verification failed: $image" >&2
        exit 1
    }

    mv -f "$partial" "$output"

    echo "Generating SHA-256 checksum..."
    (
        cd -- "$(dirname -- "$output")"
        sha256sum "$(basename -- "$output")" > "$(basename -- "$checksum")"
    )

    original_size="$(stat -c '%s' "$image")"
    compressed_size="$(stat -c '%s' "$output")"

    saved=$((original_size - compressed_size))
    percentage=$((saved * 100 / original_size))

    echo
    echo "Compression complete:"
    echo "  Original:   $(numfmt --to=iec-i --suffix=B "$original_size")"
    echo "  Compressed: $(numfmt --to=iec-i --suffix=B "$compressed_size")"
    echo "  Saved:      $(numfmt --to=iec-i --suffix=B "$saved") ($percentage%)"

    if (( compressed_size < GITHUB_LIMIT )); then
        echo "  GitHub:     PASS (below 2 GiB)"
    else
        excess=$((compressed_size - GITHUB_LIMIT))
        echo "  GitHub:     TOO LARGE"
        echo "  Excess:     $(numfmt --to=iec-i --suffix=B "$excess")"
    fi

    echo "  Checksum:   ${checksum#"$PROJECT_DIR"/}"
done

echo
echo "All compression jobs completed."
