#!/usr/bin/env bash
# Tests for build/fetch-installer with stubs in place of the firmware API and
# of curl, so nothing is downloaded.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

fetch="$PWD/build/fetch-installer"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

good_url='https://fw-download.ubnt.com/data/unifi-os-server/installer-5.1.42-x64'
printf 'installer payload\n' >"$work/payload"
good_sha="$(sha256sum <"$work/payload" | cut -d' ' -f1)"
bad_sha="$(printf '%s' "$good_sha" | tr '0-9a-f' '1-9a-f0')"

# A stub curl that records its arguments and writes the payload to --output.
mkdir -p "$work/bin"
cat >"$work/bin/curl" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$CURL_CALLS"
while [ "$#" -gt 0 ]; do
    if [ "$1" = '--output' ]; then
        cp "$CURL_PAYLOAD" "$2"
    fi
    shift
done
STUB
chmod +x "$work/bin/curl"
export CURL_CALLS="$work/curl-calls" CURL_PAYLOAD="$work/payload"
PATH="$work/bin:$PATH"

# A stub resolver that stands in for the firmware API and records its mode.
cat >"$work/resolve" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"$work/resolve-calls"
case "\$1" in
    --check) exec bash "$PWD/build/resolve-release" "\$@" ;;
esac
printf 'UOS_VERSION=5.1.42\nUOS_URL=%s\nUOS_SHA256=%s\nUOS_CHANGELOG=\n' '$good_url' "\${STUB_SHA:-$good_sha}"
STUB
chmod +x "$work/resolve"
export RESOLVE_RELEASE="$work/resolve"

run_fetch() {
    : >"$CURL_CALLS"
    : >"$work/resolve-calls"
    rm -rf "$work/out"
    bash "$fetch" "$work/out"
}

unset UOS_VERSION UOS_URL UOS_SHA256
assert_exit 0 'no values given resolves the latest release' -- run_fetch
assert_eq '--latest' "$(cat "$work/resolve-calls")" 'the latest release is asked for'
assert_contains "$(cat "$CURL_CALLS")" "$good_url" 'the resolved URL is downloaded'
assert_contains "$(cat "$CURL_CALLS")" '--proto =https' 'the download is restricted to https'
assert_eq "$good_sha" "$(sha256sum <"$work/out/installer.bin" | cut -d' ' -f1)" 'the installer is written'
assert_contains "$(cat "$work/out/release.env")" 'UOS_VERSION=5.1.42' 'the release values are recorded'

UOS_VERSION=5.1.40 assert_exit 0 'a version alone is looked up' -- run_fetch
assert_eq '--version 5.1.40' "$(cat "$work/resolve-calls")" 'that version is asked for'

UOS_VERSION=5.1.42 UOS_URL="$good_url" UOS_SHA256="$good_sha" \
    assert_exit 0 'all three values given are used as they are' -- run_fetch
assert_eq "--check 5.1.42 $good_url $good_sha" "$(cat "$work/resolve-calls")" 'the given values are validated, not looked up'

UOS_VERSION=5.1.42 UOS_URL="$good_url" UOS_SHA256="$bad_sha" \
    assert_exit 4 'a wrong checksum fails the fetch' -- run_fetch
assert_contains "$LAST_OUTPUT" "expected: $bad_sha" 'the expected checksum is printed'
assert_contains "$LAST_OUTPUT" "actual:   $good_sha" 'the actual checksum is printed'
assert_eq 'absent' "$([ -e "$work/out/installer.bin" ] && echo present || echo absent)" 'the unverified installer is removed'

STUB_SHA="$bad_sha" assert_exit 4 'a checksum from the API that does not match fails the fetch' -- run_fetch

UOS_URL="$good_url" assert_exit 2 'a URL without a checksum is refused' -- run_fetch
assert_eq '' "$(cat "$CURL_CALLS")" 'nothing is downloaded for incomplete values'
UOS_VERSION=5.1.42 UOS_URL='https://example.com/installer' UOS_SHA256="$good_sha" \
    assert_exit 2 'a URL on another host is refused' -- run_fetch
assert_eq '' "$(cat "$CURL_CALLS")" 'nothing is downloaded from another host'

finish
