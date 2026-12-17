#!/usr/bin/env bash
set -Eeuo pipefail

PROJECT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
OUTPUT_DIR="$PROJECT_DIR/output"

command -v xz >/dev/null 2>&1 || { echo "xz is required" >&2; exit 1; }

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
    printf '  %2d. %-70s %8s\n' "$((i+1))" "${IMAGES[$i]#"$PROJECT_DIR"/}" "$size"
done

echo
read -r -p "Select image numbers (space-separated), or 'a' for all: " selection
[[ -n "$selection" ]] || { echo "Nothing selected."; exit 0; }

SELECTED=()
if [[ "$selection" == "a" || "$selection" == "A" ]]; then
    SELECTED=("${IMAGES[@]}")
else
    for number in $selection; do
        [[ "$number" =~ ^[0-9]+$ ]] || { echo "Invalid selection: $number" >&2; exit 1; }
        (( number >= 1 && number <= ${#IMAGES[@]} )) || { echo "Selection out of range: $number" >&2; exit 1; }
        SELECTED+=("${IMAGES[$((number-1))]}")
    done
fi

for image in "${SELECTED[@]}"; do
    output="${image}.xz"
    partial="${output}.partial"
    echo
    echo "==> Compressing ${image#"$PROJECT_DIR"/}"
    rm -f "$partial"
    xz -T2 -6 -c -- "$image" > "$partial"
    xz -t -- "$partial"
    xz -dc -- "$partial" | cmp -s - "$image" || {
        rm -f "$partial"
        echo "Verification failed: $image" >&2
        exit 1
    }
    mv -f "$partial" "$output"
    sha256sum "$output" > "${output}.sha256"
    echo "Created: ${output#"$PROJECT_DIR"/}"
done

echo
echo "Compression complete."
