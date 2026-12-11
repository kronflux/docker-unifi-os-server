#!/usr/bin/env bash
# Tests for build/resolve-release against saved firmware API responses.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

resolve=build/resolve-release
fixtures=tests/fixtures
good="$fixtures/firmware-latest-5.1.42.json"
good_url='https://fw-download.ubnt.com/data/unifi-os-server/5172-linux-x64-5.1.42-12e9e3cf-8f8b-4e54-928c-76b80a10c8a4.42-x64'
good_sha='f6111e9396a42c74016f5dde9b01fbef486a6fe69efe137935e6e38b7c22f94d'
good_changelog='https://fw-update.ui.com/api/firmware/b34f21ed-0e59-486a-a7a3-5b357829b75a/changelog'

assert_eq '5.1.42' "$(bash $resolve --json "$good" --get UOS_VERSION)" 'valid response gives the version without the leading v'
assert_eq "$good_url" "$(bash $resolve --json "$good" --get UOS_URL)" 'valid response gives the download URL'
assert_eq "$good_sha" "$(bash $resolve --json "$good" --get UOS_SHA256)" 'valid response gives the checksum'
assert_eq "$good_changelog" "$(bash $resolve --json "$good" --get UOS_CHANGELOG)" 'valid response gives the changelog link'

expected_env="UOS_VERSION=5.1.42
UOS_URL=$good_url
UOS_SHA256=$good_sha
UOS_CHANGELOG=$good_changelog"
assert_eq "$expected_env" "$(bash $resolve --json "$good")" 'default output is four KEY=value lines'

build_args="$(bash $resolve --json "$good" --build-args)"
assert_eq "--build-arg UOS_VERSION=5.1.42 --build-arg UOS_URL=$good_url --build-arg UOS_SHA256=$good_sha" \
    "$build_args" 'build arguments are printed on one line'
assert_eq '' "$(printf '%s' "$build_args" | tr -d 'A-Za-z0-9_=.:/ -')" 'build arguments hold only safe characters'

out_file="$(mktemp)"
GITHUB_OUTPUT="$out_file" bash $resolve --json "$good" --github-output
assert_eq "version=5.1.42
url=$good_url
sha256=$good_sha
changelog=$good_changelog" "$(cat "$out_file")" 'workflow outputs are appended to GITHUB_OUTPUT'
rm -f "$out_file"

# reject_case <fixture name> <expected reason fragment>
reject_case() {
    assert_exit 2 "$1 is rejected" -- bash $resolve --json "$fixtures/firmware-$1.json"
    assert_contains "$LAST_OUTPUT" "resolve-release: " "$1 uses the error prefix"
    assert_contains "$LAST_OUTPUT" "$2" "$1 names the reason"
    assert_not_contains "$LAST_OUTPUT" 'UOS_' "$1 prints no values"
}

reject_case empty 'expected exactly one firmware entry, found 0'
reject_case two-entries 'expected exactly one firmware entry, found 2'
reject_case arm64 'not for platform linux-x64'
reject_case beta 'not in channel release'
reject_case other-product 'not for product unifi-os-server'
reject_case short-checksum 'SHA-256 checksum is not 64 lowercase hex digits'
reject_case foreign-host 'download URL is not on fw-download.ubnt.com'
reject_case url-metacharacters 'download URL is not on fw-download.ubnt.com'
reject_case bad-version 'version is not X.Y.Z'
reject_case no-list 'no firmware list'
reject_case not-json 'not valid JSON'

assert_eq 'UOS_VERSION=5.1.42' "$(bash $resolve --check v5.1.42 "$good_url" "$good_sha" | head -n 1)" \
    'given values are accepted when valid'
assert_exit 2 'given checksum in upper case is rejected' -- \
    bash $resolve --check 5.1.42 "$good_url" "$(printf '%s' "$good_sha" | tr 'a-f' 'A-F')"
assert_exit 2 'given URL with a query string is rejected' -- \
    bash $resolve --check 5.1.42 "$good_url?x=1" "$good_sha"
assert_exit 2 'given URL over http is rejected' -- \
    bash $resolve --check 5.1.42 'http://fw-download.ubnt.com/data/unifi-os-server/file' "$good_sha"
assert_exit 2 'version with shell metacharacters is rejected before any request' -- \
    bash $resolve --version '5.1.42;id'
assert_not_contains "$LAST_OUTPUT" ';' 'the rejected version is not echoed verbatim'
assert_exit 1 'no source option prints usage' -- bash $resolve
assert_exit 1 'unknown key is an error' -- bash $resolve --json "$good" --get UOS_NOPE
assert_exit 1 'missing response file is an error' -- bash $resolve --json "$fixtures/does-not-exist.json"

finish
