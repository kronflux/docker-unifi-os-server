#!/usr/bin/env bash
# Tests for root/etc/uos-init.d/20-persistence on a scratch directory tree.
# They need root on Linux, because the script sets owners; elsewhere they are
# skipped. Mounted volumes are covered by tests/boot-test.sh.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/root/etc/uos-init.d/20-persistence"

if [ "$(id -u)" -ne 0 ] || [ "$(uname -s)" != 'Linux' ] || [ ! -f /usr/local/lib/uos/log.sh ]; then
    printf 'SKIP the persistence tests need root inside the image\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# new_tree: a fresh fake root with two shipped state directories and one that
# the image does not ship.
new_tree() {
    rm -rf "$work/tree"
    mkdir -p "$work/tree/config" "$work/tree/pristine/alpha/sub" "$work/tree/pristine/beta" "$work/tree/root/alpha/sub" "$work/tree/root/beta" "$work/tree/root/etc"
    printf 'shipped\n' >"$work/tree/pristine/alpha/sub/file"
    printf 'shipped\n' >"$work/tree/root/alpha/sub/file"
    chown 1234:4321 "$work/tree/pristine/alpha" "$work/tree/root/alpha"
    chmod 0750 "$work/tree/pristine/alpha" "$work/tree/root/alpha"
    chown 2222:3333 "$work/tree/pristine/alpha/sub/file"
    cat >"$work/tree/list" <<LIST
# store path
alpha $work/tree/root/alpha
beta $work/tree/root/beta
gamma $work/tree/root/etc/gamma
LIST
}

run_script() {
    UOS_INIT_NAME=20-persistence UOS_CONFIG_DIR="$work/tree/config" UOS_STATE_PATHS="$work/tree/list" \
        UOS_PRISTINE="$work/tree/pristine" UOS_LINKED="$work/tree/linked" bash "$script"
}

config="$work/tree/config"
root="$work/tree/root"

# First start on an empty folder.
new_tree
assert_exit 0 'first start succeeds' -- run_script
first_log="$LAST_OUTPUT"
assert_eq "$config/alpha" "$(readlink "$root/alpha")" 'a shipped path becomes a link to its store'
assert_eq "$config/gamma" "$(readlink "$root/etc/gamma")" 'a path the image does not ship becomes a link too'
assert_eq '1234:4321 750' "$(stat -c '%u:%g %a' "$config/alpha")" 'the store has the shipped owner and mode'
assert_eq '2222:3333' "$(stat -c '%u:%g' "$config/alpha/sub/file")" 'shipped files keep their owner'
assert_eq '0:0 755' "$(stat -c '%u:%g %a' "$config/gamma")" 'a store for an unshipped path is root-owned 0755'
assert_eq 'absent' "$([ -e "$config/alpha/alpha" ] && echo present || echo absent)" 'no nested directory is created'
assert_eq '' "$(find "$config" -name '*.partial')" 'no unfinished copy is left'
assert_contains "$first_log" "created $config/alpha from the image's content" 'the log says the store was created'

# A folder only root may enter is opened for the service users.
new_tree
chmod 0700 "$config"
assert_exit 0 'a start on a private folder succeeds' -- run_script
assert_eq '701' "$(stat -c '%a' "$config")" 'the folder is made searchable, not listable, for others'
assert_contains "$LAST_OUTPUT" 'searchable for the service users' 'the log says the mode was changed'
assert_exit 0 'the next start succeeds' -- run_script
assert_not_contains "$LAST_OUTPUT" 'searchable for the service users' 'a folder that is already open is left alone'

# Plain restart: the links are already there.
new_tree
run_script >/dev/null
printf 'state\n' >"$config/alpha/written-at-run-time"
before="$(find "$config" -printf '%P %y %U:%G %m %T@\n' | sort)"
assert_exit 0 'a restart succeeds' -- run_script
assert_contains "$LAST_OUTPUT" "$root/alpha already points to $config/alpha" 'the log says the link exists'
assert_eq "$before" "$(find "$config" -printf '%P %y %U:%G %m %T@\n' | sort)" 'a restart changes nothing in the stores'

# New container on the same folder: the image content must not win. A new
# container has no record of linked paths.
rm -rf "$work/tree/linked"
rm -f "$root/alpha" "$root/beta" "$root/etc/gamma"
mkdir -p "$root/alpha/sub" "$root/beta"
printf 'from a newer image\n' >"$root/alpha/sub/file"
assert_exit 0 'a new container on existing state succeeds' -- run_script
assert_contains "$LAST_OUTPUT" "$root/alpha uses the existing $config/alpha" 'the log says the existing store is used'
assert_eq 'shipped' "$(cat "$config/alpha/sub/file")" 'existing state is not overwritten by image content'
assert_eq 'state' "$(cat "$root/alpha/written-at-run-time")" 'state written earlier is reachable through the path'
assert_eq '' "$(find "$config" -maxdepth 1 -name '*.replaced-*')" 'the image content of a new container is not kept as state'

# A newer image ships a directory the existing store does not have.
mkdir -p "$work/tree/pristine/alpha/new-service"
chown 3456:3456 "$work/tree/pristine/alpha/new-service"
chmod 0750 "$work/tree/pristine/alpha/new-service"
rm -rf "$work/tree/linked"
rm -f "$root/alpha" "$root/beta" "$root/etc/gamma"
mkdir -p "$root/alpha" "$root/beta"
assert_exit 0 'a newer image on existing state succeeds' -- run_script
assert_eq '3456:3456 750' "$(stat -c '%u:%g %a' "$config/alpha/new-service")" 'a directory the new image ships is added to the store with its owner and mode'
assert_eq 'shipped' "$(cat "$config/alpha/sub/file")" 'adding a directory changes no existing file'
assert_eq 'state' "$(cat "$config/alpha/written-at-run-time")" 'adding a directory keeps the state'

# Something replaced a link with a directory while the container ran. The
# content of that directory is state that never reached the store.
rm -f "$root/beta"
mkdir -p "$root/beta"
printf 'written after the link was replaced\n' >"$root/beta/late"
assert_exit 0 'a restart after a link was replaced succeeds' -- run_script
assert_contains "$LAST_OUTPUT" "$root/beta was replaced by a directory while the container ran" 'the log warns about the replaced link'
kept="$(find "$config" -maxdepth 1 -name 'beta.replaced-*')"
assert_eq 'written after the link was replaced' "$(cat "$kept/late" 2>/dev/null)" 'the content of the replaced directory is kept in /config'
assert_eq "$config/beta" "$(readlink "$root/beta")" 'the path is a link to its store again'

# Interrupted first start.
new_tree
mkdir -p "$config/alpha.partial/garbage"
assert_exit 0 'a start after an interrupted one succeeds' -- run_script
assert_eq '' "$(find "$config" -name '*.partial')" 'the unfinished copy is removed'
assert_eq 'absent' "$([ -e "$config/alpha/garbage" ] && echo present || echo absent)" 'its content is not used'
assert_eq 'shipped' "$(cat "$config/alpha/sub/file")" 'the copy is made again'

# A store that is a symbolic link out of the folder.
new_tree
mkdir -p "$work/outside"
printf 'keep\n' >"$work/outside/file"
ln -s "$work/outside" "$config/beta"
assert_exit 1 'a store that is a symbolic link is refused' -- run_script
assert_contains "$LAST_OUTPUT" "$config/beta is a symbolic link" 'the message names the store'
assert_eq 'beta' "$(find "$config" -mindepth 1 -printf '%P\n' | sort | tr '\n' ' ' | sed 's/ $//')" 'nothing was created before the refusal'
assert_eq 'keep' "$(cat "$work/outside/file")" 'the directory the link points to is untouched'
assert_eq '0:0' "$(stat -c '%u:%g' "$work/outside")" 'its owner is unchanged'
assert_eq 'directory' "$([ -d "$root/alpha" ] && [ ! -L "$root/alpha" ] && echo directory || echo other)" 'no path was replaced before the refusal'

# A store that is a file.
new_tree
printf 'x' >"$config/alpha"
assert_exit 1 'a store that is a file is refused' -- run_script
assert_contains "$LAST_OUTPUT" "$config/alpha is not a directory" 'the message names the file'

finish
