#!/usr/bin/env bash
# Tests for root/usr/local/lib/uos/app-updates list, with stand-ins for
# UniFi OS's tool and for dpkg-query.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/root/usr/local/lib/uos/app-updates"

if ! command -v jq >/dev/null 2>&1; then
    printf 'SKIP the application update tests need jq\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/release"

# Installed: network 10.6.1 and agent 1.0.0. not-installed is tracked only.
cat >"$work/bin/dpkg-query" <<'STUB'
#!/usr/bin/env bash
name="${!#}"
case "$*" in
    *db:Status-Status*)
        case "$name" in network | agent) printf 'installed' ;; *) exit 1 ;; esac
        ;;
    *)
        case "$name" in network) printf '10.6.1' ;; agent) printf '1.0.0' ;; *) exit 1 ;; esac
        ;;
esac
STUB
# The tool answers from files named after the package, and records its calls
# and the release it was told it belongs to.
cat >"$work/bin/uos" <<'STUB'
#!/usr/bin/env bash
printf '%s | %s\n' "$*" "$(cat "$UOS_RELEASE_FILES_DIR/version" 2>/dev/null)" >>"$STUB_DIR/calls"
name="${!#}"
[ -f "$STUB_DIR/answer-$name" ] || exit 3
cat "$STUB_DIR/answer-$name"
STUB
chmod +x "$work/bin/dpkg-query" "$work/bin/uos"
printf 'DPKG_CACHE=yes\nDPKG_CACHE_UBNT_PKGS="network not-installed agent"\n' >"$work/tracked"
printf 'UOS_VERSION=9.8.7\nIMAGE_REVISION=r1\n' >"$work/build_version"

run_list() {
    PATH="$work/bin:$PATH" STUB_DIR="$work" UOS_INIT_NAME=app-updates UOS_LIB_DIR="$PWD/root/usr/local/lib/uos" \
        UOS_TRACKED_PACKAGES_FILE="$work/tracked" UOS_BUILD_VERSION_FILE="$work/build_version" \
        UOS_RELEASE_FILES_DIR="$work/release" bash "$script" list
}

# One package has a newer release.
printf '{"release":{"id":"x","version":"11.1.61-38169-1","url":"https://example.invalid/a.deb"}}' >"$work/answer-network"
printf '{}' >"$work/answer-agent"
assert_exit 0 'a list with one update succeeds' -- run_list
assert_eq 'network 10.6.1 11.1.61-38169-1' "$LAST_OUTPUT" 'the line names package, installed and available version'
assert_contains "$(cat "$work/calls")" 'runnable latest-versions --current-version 10.6.1 network' 'the tool is asked with the installed version'
assert_contains "$(cat "$work/calls")" '| UOSSERVER.0000000.v9.8.7.0000000.000000.0000' 'the tool is told the release from /build_version'
assert_not_contains "$(cat "$work/calls")" 'not-installed' 'a package that is not installed is not asked about'
assert_eq '' "$(ls -A "$work/release")" 'the release files are removed again'

# A release on another channel only.
printf '{"beta":{"version":"12.0.0"}}' >"$work/answer-network"
assert_exit 0 'a list with a beta release only succeeds' -- run_list
assert_eq '' "$LAST_OUTPUT" 'a release on another channel is not an update'

# Release files that exist already are used and kept.
printf 'UOSSERVER.0000000.v1.2.3.0000000.000000.0000\n' >"$work/release/version"
: >"$work/calls"
assert_exit 0 'a list in a started container succeeds' -- run_list
assert_contains "$(cat "$work/calls")" '| UOSSERVER.0000000.v1.2.3.0000000.000000.0000' 'the existing release files are used'
assert_eq 'version' "$(ls -A "$work/release")" 'and they are kept'
rm -f "$work/release/version"

# Failures stop the list.
printf '{"release":{"version":"1.0; rm -rf /"}}' >"$work/answer-agent"
assert_exit 1 'a version that is not a version number is refused' -- run_list
assert_contains "$LAST_OUTPUT" 'the available version of agent is not a version number' 'the message names the package'
printf 'not json' >"$work/answer-agent"
assert_exit 1 'an answer that is not JSON is refused' -- run_list
rm -f "$work/answer-agent"
assert_exit 1 'a failing lookup stops the list' -- run_list
assert_contains "$LAST_OUTPUT" 'could not look up the releases of agent' 'the message names the package'
printf '{}' >"$work/answer-agent"

printf 'IMAGE_REVISION=r1\n' >"$work/build_version"
assert_exit 1 'an unknown release is refused' -- run_list
assert_contains "$LAST_OUTPUT" 'the UniFi OS Server release is not known' 'the message says what is missing'
printf 'UOS_VERSION=9.8.7\n' >"$work/build_version"

printf 'DPKG_CACHE_UBNT_PKGS=""\n' >"$work/tracked"
assert_exit 1 'an empty list of tracked packages is refused' -- run_list
rm -f "$work/tracked"
assert_exit 1 'a missing list of tracked packages is refused' -- run_list

assert_exit 2 'an unknown command prints the usage' -- env UOS_LIB_DIR="$PWD/root/usr/local/lib/uos" bash "$script" frobnicate

finish
