#!/usr/bin/env bash
# Checks that the image, as it would be published, holds nothing that
# identifies an installation, in any layer.
#
# Usage: scan-layers.sh <image>

set -euo pipefail

if [ "$#" -ne 1 ]; then
    sed -n '2,5p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
fi
image="$1"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
failures=0

problem() {
    printf 'FAIL %s\n' "$1"
    failures=$((failures + 1))
}

docker save "$image" | tar -x -C "$work"
mapfile -t layers < <(jq -r '.[0].Layers[]' "$work/manifest.json")
echo "scan-layers: ${#layers[@]} filesystem layer(s)"
if [ "${#layers[@]}" -ne 1 ]; then
    problem "the image has ${#layers[@]} filesystem layers, expected exactly one"
fi

for layer in "${layers[@]}"; do
    tar -tvf "$work/$layer" >"$work/listing.txt"

    # The machine id must be absent or empty, in both places it is kept.
    for id_file in etc/machine-id var/lib/dbus/machine-id; do
        size="$(awk -v path="$id_file" '$1 ~ /^-/ && ($NF == path || $NF == "./" path) {print $3; exit}' "$work/listing.txt")"
        if [ -n "$size" ] && [ "$size" != '0' ]; then
            problem "$id_file holds $size bytes in $layer"
        fi
    done

    # No private key, certificate with key or instance UUID.
    found="$(awk '{print $NF}' "$work/listing.txt" | sed 's,^\./,,' | grep -E \
        '^(etc/ssh/ssh_host_.*_key|etc/ssl/private/.+|data/uos_uuid|usr/local/share/uos/pristine/data/uos_uuid|etc/rabbitmq/ssl/.+|usr/local/share/uos/pristine/rabbitmq-ssl/.+|config/.+)$' || true)"
    if [ -n "$found" ]; then
        problem "the layer $layer holds: $(printf '%s' "$found" | tr '\n' ' ')"
    fi

    # Any other file that looks like a private key is read and checked.
    while read -r path; do
        [ -n "$path" ] || continue
        if tar -xOf "$work/$layer" "$path" 2>/dev/null | head -c 4096 | grep -q 'PRIVATE KEY'; then
            problem "$path in $layer holds a private key"
        fi
    done < <(awk '$1 ~ /^-/ {print $NF}' "$work/listing.txt" | grep -E '\.(key|pem)$' | grep -Ev '^(\./)?(usr/share/|usr/lib/python|etc/ssl/certs/)' || true)
done

if [ "$failures" -gt 0 ]; then
    exit 1
fi
echo 'scan-layers: no machine id, private key or instance UUID in the image'
