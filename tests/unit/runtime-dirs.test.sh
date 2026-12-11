#!/usr/bin/env bash
# Tests for root/etc/uos-init.d/22-runtime-dirs on a scratch directory tree.
# They need root on Linux, because the script sets owners; elsewhere they are
# skipped.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/root/etc/uos-init.d/22-runtime-dirs"

if [ "$(id -u)" -ne 0 ] || [ "$(uname -s)" != 'Linux' ] || [ ! -f /usr/local/lib/uos/log.sh ]; then
    printf 'SKIP the run-time directory tests need root inside the image\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# new_tree: a store that is reached through a link, as /data is, with one
# listed directory that exists and holds old files, and one whose parents do
# not exist yet.
new_tree() {
    rm -rf "$work/tree"
    mkdir -p "$work/tree/store/app/run/work" "$work/tree/run"
    ln -s "$work/tree/store" "$work/tree/data"
    printf 'old\n' >"$work/tree/store/app/run/app.pid"
    cat >"$work/tree/list" <<LIST
# path owner mode
$work/tree/data/app/run 1234:4321 0750
$work/tree/data/core/config/http 0:0 0755
LIST
}

run_script() {
    UOS_INIT_NAME=22-runtime-dirs UOS_RUNTIME_PATHS="$work/tree/list" UOS_RUNTIME_DIR="$work/tree/run" bash "$script"
}

store="$work/tree/store"
target_run="$work/tree/run/$(printf '%s' "${work#/}/tree/data/app/run" | tr / _)"
target_http="$work/tree/run/$(printf '%s' "${work#/}/tree/data/core/config/http" | tr / _)"

# First start.
new_tree
assert_exit 0 'first start succeeds' -- run_script
first_log="$LAST_OUTPUT"
assert_eq "$target_run" "$(readlink "$store/app/run")" 'an existing directory becomes a link in the store'
assert_eq '1234:4321 750' "$(stat -c '%u:%g %a' "$target_run")" 'the directory has the listed owner and mode'
assert_eq '1234:4321' "$(stat -c '%u:%g' "$store/app/run")" 'the link has the listed owner'
assert_eq '' "$(find "$target_run" -mindepth 1)" 'old run-time files are not carried over'
assert_eq "$target_http" "$(readlink "$store/core/config/http")" 'a directory with missing parents becomes a link too'
assert_eq '0:0 755' "$(stat -c '%u:%g %a' "$store/core/config")" 'missing parents are root-owned 0755'
assert_eq 'link' "$([ -L "$work/tree/data" ] && echo link || echo other)" 'the link to the store is left alone'
assert_contains "$first_log" "$work/tree/data/app/run is kept in $target_run" 'the log names the directory'
printf 'x\n' >"$work/tree/data/app/run/new.pid"
assert_eq 'x' "$(cat "$target_run/new.pid")" 'a file written through the path lands in the directory'

# A restart: /run is empty again, the links are still in the store.
rm -rf "$work/tree/run"
assert_exit 0 'a restart succeeds' -- run_script
assert_contains "$LAST_OUTPUT" "$work/tree/data/app/run already points to $target_run" 'the restart finds the link in place'
assert_eq '1234:4321 750' "$(stat -c '%u:%g %a' "$target_run")" 'the restart creates the directory again'

# A link that points elsewhere is replaced.
new_tree
rm -rf "$store/app/run"
ln -s /nonexistent "$store/app/run"
assert_exit 0 'a start with a stale link succeeds' -- run_script
assert_eq "$target_run" "$(readlink "$store/app/run")" 'a link that points elsewhere is replaced'

# A file in the place of the directory stops the start.
new_tree
rm -rf "$store/app/run"
printf 'x\n' >"$store/app/run"
assert_fail 'a file in the place of the directory stops the start' -- run_script
assert_contains "$LAST_OUTPUT" 'is not a directory' 'the message says why'

finish
