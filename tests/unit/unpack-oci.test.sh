#!/usr/bin/env bash
# Tests for build/unpack-oci against small OCI layouts built here, with a stub
# in place of umoci.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

unpack="$PWD/build/unpack-oci"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# A stub umoci that records how it was called.
mkdir -p "$work/bin"
cat >"$work/bin/umoci" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$UMOCI_CALLS"
STUB
chmod +x "$work/bin/umoci"
export UMOCI_CALLS="$work/umoci-calls"
PATH="$work/bin:$PATH"

sha() {
    sha256sum <"$1" | cut -d' ' -f1
}

# add_blob <layout> <file>: stores the file as a blob and prints its digest.
add_blob() {
    local digest
    digest="$(sha "$2")"
    cp "$2" "$1/blobs/sha256/$digest"
    printf '%s' "$digest"
}

# make_layout <dir> <layer tar> <layer media type>: a layout with one
# linux/amd64 image that uses Docker media types, as the vendor image does.
make_layout() {
    local dir="$1" layer="$2" layer_type="$3" layer_digest config_digest manifest_digest
    mkdir -p "$dir/blobs/sha256"
    printf '{"imageLayoutVersion":"1.0.0"}' >"$dir/oci-layout"
    layer_digest="$(add_blob "$dir" "$layer")"
    printf '{"architecture":"amd64","os":"linux","config":{"Cmd":["/root/uos-entrypoint.sh"]},"rootfs":{"type":"layers","diff_ids":[]}}' >"$work/config.json"
    config_digest="$(add_blob "$dir" "$work/config.json")"
    printf '{"schemaVersion":2,"mediaType":"application/vnd.docker.distribution.manifest.v2+json","config":{"mediaType":"application/vnd.docker.container.image.v1+json","digest":"sha256:%s","size":%s},"layers":[{"mediaType":"%s","digest":"sha256:%s","size":%s}]}' \
        "$config_digest" "$(wc -c <"$work/config.json" | tr -d ' ')" \
        "$layer_type" "$layer_digest" "$(wc -c <"$layer" | tr -d ' ')" >"$work/manifest.json"
    manifest_digest="$(add_blob "$dir" "$work/manifest.json")"
    printf '{"schemaVersion":2,"manifests":[{"mediaType":"application/vnd.docker.distribution.manifest.v2+json","digest":"sha256:%s","size":%s,"platform":{"architecture":"amd64","os":"linux"}}]}' \
        "$manifest_digest" "$(wc -c <"$work/manifest.json" | tr -d ' ')" >"$dir/index.json"
}

# refused <name> <layout> <reason fragment>
refused() {
    : >"$UMOCI_CALLS"
    assert_exit 3 "$1 is refused" -- bash "$unpack" "$2" "$work/rootfs"
    assert_contains "$LAST_OUTPUT" "unpack-oci: " "$1 uses the error prefix"
    assert_contains "$LAST_OUTPUT" "$3" "$1 names the reason"
    assert_eq '' "$(cat "$UMOCI_CALLS")" "$1 never reaches umoci"
}

gzip_type='application/vnd.docker.image.rootfs.diff.tar.gzip'

mkdir -p "$work/src/etc"
printf 'hello\n' >"$work/src/etc/motd"
printf 'x\n' >"$work/src/payload"
tar -C "$work/src" -czf "$work/good.tar.gz" etc
# MSYS2_ARG_CONV_EXCL keeps Git for Windows from rewriting the expressions.
MSYS2_ARG_CONV_EXCL='*' tar -C "$work/src" -czPf "$work/traversal.tar.gz" --transform='s,^payload$,../evil,' payload
MSYS2_ARG_CONV_EXCL='*' tar -C "$work/src" -czPf "$work/absolute.tar.gz" --transform='s,^payload$,/abs/evil,' payload

# A valid layout is normalised and handed to umoci once.
make_layout "$work/valid" "$work/good.tar.gz" "$gzip_type"
: >"$UMOCI_CALLS"
assert_exit 0 'valid layout is accepted' -- bash "$unpack" "$work/valid" "$work/rootfs" "$work/out/config.json"
assert_eq "raw unpack --image $work/valid:uos $work/rootfs" "$(cat "$UMOCI_CALLS")" 'umoci is called once with raw unpack'
assert_eq 'application/vnd.oci.image.index.v1+json' "$(jq -r .mediaType "$work/valid/index.json" | tr -d '\r')" 'index.json is rewritten as an OCI index'
assert_eq 'uos' "$(jq -r '.manifests[0].annotations["org.opencontainers.image.ref.name"]' "$work/valid/index.json" | tr -d '\r')" 'the manifest gets the reference name'
new_manifest="$work/valid/blobs/sha256/$(jq -r '.manifests[0].digest' "$work/valid/index.json" | tr -d '\r' | cut -d: -f2)"
assert_eq "$(basename "$new_manifest")" "$(sha "$new_manifest")" 'the rewritten manifest matches its digest'
assert_eq "$(wc -c <"$new_manifest" | tr -d ' ')" "$(jq -r '.manifests[0].size' "$work/valid/index.json" | tr -d '\r')" 'the rewritten manifest size is recorded'
assert_eq 'application/vnd.oci.image.manifest.v1+json application/vnd.oci.image.config.v1+json application/vnd.oci.image.layer.v1.tar+gzip' \
    "$(jq -r '[.mediaType, .config.mediaType, .layers[0].mediaType] | join(" ")' "$new_manifest" | tr -d '\r')" 'Docker media types become OCI media types'
assert_eq "$(sha "$work/config.json")" "$(sha "$work/out/config.json")" 'the image configuration is copied out'

# Layouts that must be refused before umoci runs.
make_layout "$work/two" "$work/good.tar.gz" "$gzip_type"
jq -c '.manifests += [.manifests[0]]' "$work/two/index.json" >"$work/two/index.new" && mv "$work/two/index.new" "$work/two/index.json"
refused 'two amd64 manifests' "$work/two" 'expected exactly one linux/amd64 manifest, found 2'

make_layout "$work/arm" "$work/good.tar.gz" "$gzip_type"
jq -c '.manifests[0].platform.architecture = "arm64"' "$work/arm/index.json" >"$work/arm/index.new" && mv "$work/arm/index.new" "$work/arm/index.json"
refused 'no amd64 manifest' "$work/arm" 'expected exactly one linux/amd64 manifest, found 0'

make_layout "$work/traversal" "$work/traversal.tar.gz" "$gzip_type"
refused 'layer with ../evil' "$work/traversal" 'holds a path that leaves the root: ../evil'

make_layout "$work/absolute" "$work/absolute.tar.gz" "$gzip_type"
refused 'layer with an absolute path' "$work/absolute" 'holds an absolute path: /abs/evil'

make_layout "$work/media" "$work/good.tar.gz" 'application/x-unknown'
refused 'unknown layer media type' "$work/media" "layer media type 'application/x-unknown' is not supported"

make_layout "$work/noindex" "$work/good.tar.gz" "$gzip_type"
rm "$work/noindex/index.json"
refused 'missing index.json' "$work/noindex" 'index.json is missing'

make_layout "$work/corrupt" "$work/good.tar.gz" "$gzip_type"
corrupt_manifest="$work/corrupt/blobs/sha256/$(jq -r '.manifests[0].digest' "$work/corrupt/index.json" | tr -d '\r' | cut -d: -f2)"
printf ' ' >>"$corrupt_manifest"
refused 'manifest that does not match its digest' "$work/corrupt" 'does not match its digest'

make_layout "$work/nested" "$work/good.tar.gz" "$gzip_type"
jq -c '.manifests[0].mediaType = "application/vnd.oci.image.index.v1+json"' "$work/nested/index.json" >"$work/nested/index.new" && mv "$work/nested/index.new" "$work/nested/index.json"
refused 'nested index' "$work/nested" 'manifest media type'

make_layout "$work/truncated" "$work/good.tar.gz" "$gzip_type"
truncated_layer="$work/truncated/blobs/sha256/$(sha "$work/good.tar.gz")"
head -c 20 "$work/good.tar.gz" >"$truncated_layer"
refused 'layer that is not a readable archive' "$work/truncated" 'cannot be read'

finish
