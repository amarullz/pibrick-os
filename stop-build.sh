
#!/usr/bin/env bash
set -euo pipefail

IMAGE="pibrick-os-builder:ubuntu24.04"
FOUND=0

echo "Looking for piBrick OS builder containers..."

while IFS= read -r CID; do
    [[ -n "$CID" ]] || continue

    COMMAND="$(docker inspect --format '{{.Config.Cmd}}' "$CID")"

    if [[ "$COMMAND" == *"container/build-image.sh"* ]]; then
        NAME="$(docker inspect --format '{{.Name}}' "$CID")"
        NAME="${NAME#/}"

        echo "Stopping $NAME ($CID)..."
        docker stop --timeout 5 "$CID"
        FOUND=1
    fi
done < <(docker ps -q --filter "ancestor=$IMAGE")

if [[ "$FOUND" -eq 0 ]]; then
    echo "No running piBrick builder container found."
else
    echo "piBrick builder stopped."
fi
