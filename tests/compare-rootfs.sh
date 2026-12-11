#!/usr/bin/env bash
# Compares the root filesystem of a built image with the vendor image that
# Docker loads from the installer, entry by entry.
#
# Usage: compare-rootfs.sh <image> <installer-file>
#
# For every path the type, owner, group, mode, link target, file capability
# and, for regular files, the SHA-256 of the content must be equal. Paths
# listed in tests/expected/added-or-reset-paths.txt are left out. Exit 1 on a
# difference, exit 2 when the comparison itself could not be made.

set -euo pipefail

if [ "$#" -ne 2 ]; then
    sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
fi
image="$1"
installer="$2"
here="$(cd "$(dirname "$0")" && pwd)"
allowlist="$here/expected/added-or-reset-paths.txt"

as_root=()
if [ "$(id -u)" -ne 0 ]; then
    as_root=(sudo)
fi

work="$(mktemp -d)"
containers=()
# shellcheck disable=SC2317,SC2329 # called by the EXIT trap
cleanup() {
    local id
    for id in "${containers[@]}"; do
        docker rm -f "$id" >/dev/null 2>&1 || true
    done
    "${as_root[@]}" rm -rf "$work"
}
trap cleanup EXIT

# Load the vendor image exactly as the installer ships it.
status=0
unzip -p "$installer" image.tar >"$work/image.tar" 2>/dev/null || status=$?
if [ "$status" -gt 1 ] || [ ! -s "$work/image.tar" ]; then
    echo "compare-rootfs: the installer holds no readable image.tar" >&2
    exit 2
fi
vendor="$(tar -xOf "$work/image.tar" manifest.json | jq -r '.[0].RepoTags[0] // ""')"
if ! [[ "$vendor" =~ ^[a-z0-9._/-]+:[A-Za-z0-9._-]+$ ]]; then
    echo "compare-rootfs: the vendor image has no usable tag" >&2
    exit 2
fi
image_id="$(docker image inspect -f '{{.Id}}' "$image")"
docker load -q -i "$work/image.tar" >/dev/null
rm -f "$work/image.tar"
echo "compare-rootfs: vendor image $vendor"
# Loading an archive can move tags; the image under test must still be the one
# that was named.
if [ "$(docker image inspect -f '{{.Id}}' "$image")" != "$image_id" ]; then
    echo "compare-rootfs: loading the vendor archive changed what $image points to" >&2
    exit 2
fi

# export_tree <image> <dir>: the image's filesystem with owners and xattrs.
export_tree() {
    local id
    id="$(docker create --entrypoint /bin/true "$1")"
    containers+=("$id")
    mkdir -p "$2"
    docker export "$id" | "${as_root[@]}" tar --xattrs --xattrs-include='*' --numeric-owner -xpf - -C "$2"
}

# describe <dir>: one line per fact, each starting with the path and a tab.
describe() {
    (
        cd "$1"
        "${as_root[@]}" find . -mindepth 1 -printf '%P\tentry type=%y uid=%U gid=%G mode=%m link=%l\n'
        "${as_root[@]}" find . -type f -print0 | "${as_root[@]}" xargs -0 -r sha256sum \
            | sed -E 's,^([0-9a-f]{64})  \./(.*)$,\2\tsha256=\1,'
        "${as_root[@]}" getcap -r . 2>/dev/null | sed -E 's,^\./([^ ]+) (.*)$,\1\tcapability=\2,'
    ) | LC_ALL=C sort
}

# without_allowed: drops lines whose path is listed, or lies under a listed
# directory, in the allowlist.
without_allowed() {
    awk -F '\t' '
        NR == FNR { if ($0 !~ /^[[:space:]]*(#|$)/) allowed[$0] = 1; next }
        {
            path = $1
            skip = (path in allowed)
            while (!skip && match(path, /\/[^\/]*$/)) {
                path = substr(path, 1, RSTART - 1)
                if (path in allowed) skip = 1
            }
            if (!skip) print
        }
    ' "$allowlist" -
}

export_tree "$vendor" "$work/vendor"
export_tree "$image" "$work/ours"
describe "$work/vendor" | without_allowed >"$work/vendor.txt"
describe "$work/ours" | without_allowed >"$work/ours.txt"

vendor_caps="$(grep -c $'\tcapability=' "$work/vendor.txt" || true)"
echo "compare-rootfs: vendor facts $(wc -l <"$work/vendor.txt"), image facts $(wc -l <"$work/ours.txt"), vendor capabilities $vendor_caps"
grep $'\tcapability=' "$work/vendor.txt" || true
if [ "$vendor_caps" -eq 0 ]; then
    # Nothing to preserve in this release. That holds only when getcap sees a
    # capability where there is one, so that is checked on a file made here.
    probe="$work/capability-probe"
    : >"$probe"
    if ! "${as_root[@]}" setcap cap_net_raw+ep "$probe" || ! "${as_root[@]}" getcap "$probe" | grep -q cap_net_raw; then
        echo "compare-rootfs: no file capability is visible in the vendor image, and getcap does not see one set here, so their preservation cannot be proven" >&2
        exit 2
    fi
    echo "compare-rootfs: the vendor image has no file capability; getcap sees one that is set here"
fi

if diff "$work/vendor.txt" "$work/ours.txt" >"$work/diff.txt"; then
    echo "compare-rootfs: the image matches the vendor image"
    exit 0
fi
echo "compare-rootfs: $(grep -c '^[<>]' "$work/diff.txt") differing facts (< vendor, > image); the first 100:" >&2
grep '^[<>]' "$work/diff.txt" | head -n 100 >&2
exit 1
