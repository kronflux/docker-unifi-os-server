#!/usr/bin/env bash
# Tests for root/etc/uos-init.d/21-network-data on a scratch directory tree.
# They need root on Linux, because the script sets owners; elsewhere they are
# skipped.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/root/etc/uos-init.d/21-network-data"

if [ "$(id -u)" -ne 0 ] || [ "$(uname -s)" != 'Linux' ] || [ ! -f /usr/local/lib/uos/network.sh ] || ! getent passwd unifi >/dev/null; then
    printf 'SKIP the Network data tests need root inside the image\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# new_tree: the data of an earlier release in the old place, reached through
# a link as /var/lib/unifi is, the empty directory a later release ships, and
# the record that the earlier release ran last.
new_tree() {
    rm -rf "$work/tree"
    mkdir -p "$work/tree/store/unifi/db" "$work/tree/store/data/unifi/data" "$work/tree/packages/bullseye/packages" "$work/tree/packages/trixie"
    ln -s "$work/tree/store/unifi" "$work/tree/old"
    ln -s "$work/tree/store/data" "$work/tree/data"
    printf 'uuid=1\n' >"$work/tree/store/unifi/system.properties"
    printf 'wt\n' >"$work/tree/store/unifi/db/collection.wt"
    printf 'MEM=1\n' >"$work/tree/store/unifi/env-overrides"
    printf 'deb\n' >"$work/tree/packages/bullseye/packages/unifi.deb"
    chown -R 1234:4321 "$work/tree/store/unifi" "$work/tree/store/data/unifi/data"
    chmod 0750 "$work/tree/store/unifi" "$work/tree/store/data/unifi/data"
    printf 'VERSION_CODENAME=trixie\n' >"$work/tree/os-release"
    printf 'UOS_VERSION=7.8.9\n' >"$work/tree/build_version"
    printf 'UOSSERVER.0000000.7.8.8.0000000.000000.0000\n' >"$work/tree/version"
}

run_script() {
    UOS_INIT_NAME=21-network-data UOS_NETWORK_OLD_DIR="$work/tree/old" UOS_NETWORK_DATA_DIR="${new_dir:-$work/tree/data/unifi/data}" \
        UOS_PACKAGE_CACHE="$work/tree/packages" UOS_OS_RELEASE="$work/tree/os-release" \
        UOS_BUILD_VERSION="$work/tree/build_version" UOS_RECORDED_VERSION="$work/tree/version" bash "$script"
}

old="$work/tree/store/unifi"
new="$work/tree/store/data/unifi/data"
names() { find "$1" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort | tr '\n' ' '; }
snapshot() { find "$1" -mindepth 1 -printf '%P %y %U:%G %m %T@\n' | LC_ALL=C sort; }

# The first start of a later release on the data of an earlier one.
new_tree
before="$(snapshot "$old")"
assert_exit 0 'the first start of a later release succeeds' -- run_script
first_log="$LAST_OUTPUT"
assert_eq "$work/tree/old" "$(readlink "$new")" 'the new place becomes a link to the old one'
assert_eq '1234:4321' "$(stat -c '%u:%g' "$new")" 'the link has the owner of the data'
assert_eq "$before" "$(snapshot "$old")" 'nothing in the old place is changed'
assert_eq 'wt' "$(cat "$work/tree/data/unifi/data/db/collection.wt")" 'the data is read through the new place'
assert_contains "$first_log" "$work/tree/data/unifi/data is now a link to $work/tree/old" 'the log says what was done'
assert_eq 'bullseye trixie ' "$(names "$work/tree/packages")" 'the packages for Debian 11 are kept while this release has not run before'

# The next start, after UniFi OS has recorded this release.
printf 'UOSSERVER.0000000.v7.8.9.0000000.000000.0000\n' >"$work/tree/version"
assert_exit 0 'the next start succeeds' -- run_script
assert_eq "$work/tree/old" "$(readlink "$new")" 'the link is left in place'
assert_not_contains "$LAST_OUTPUT" 'is now a link' 'the link is not made again'
assert_eq 'trixie ' "$(names "$work/tree/packages")" 'the packages for Debian 11 are removed now'
assert_contains "$LAST_OUTPUT" 'removed the application packages for Debian 11' 'the log says so'
assert_exit 0 'a third start succeeds' -- run_script
assert_eq '' "$LAST_OUTPUT" 'a third start logs nothing'

# A recorded release that only starts with the same digits does not count.
new_tree
printf 'UOSSERVER.0000000.v7.8.90.0000000.000000.0000\n' >"$work/tree/version"
assert_exit 0 'a start with another release recorded succeeds' -- run_script
assert_eq 'bullseye trixie ' "$(names "$work/tree/packages")" 'the packages are kept'

# A release that keeps the data in the old place.
new_tree
printf 'VERSION_CODENAME=bullseye\n' >"$work/tree/os-release"
printf 'UOSSERVER.0000000.7.8.9.0000000.000000.0000\n' >"$work/tree/version"
new_dir="$work/tree/old"
assert_exit 0 'a release with the old layout starts' -- run_script
assert_eq '' "$LAST_OUTPUT" 'nothing is logged'
assert_eq 'directory' "$([ -d "$new" ] && [ ! -L "$new" ] && echo directory || echo other)" 'nothing is linked'
assert_eq 'bullseye trixie ' "$(names "$work/tree/packages")" 'its packages are kept'
unset new_dir

# A new installation of a later release.
new_tree
rm -rf "${old:?}"/db "$old/system.properties" "$work/tree/packages/bullseye"
assert_exit 0 'a new installation starts' -- run_script
assert_eq '' "$LAST_OUTPUT" 'nothing is logged'
assert_eq 'directory' "$([ -d "$new" ] && [ ! -L "$new" ] && echo directory || echo other)" 'the new place stays a directory'
assert_eq 'env-overrides ' "$(names "$old")" 'env-overrides alone does not count as data'

# The new place is missing, as on a mounted volume of an earlier release.
new_tree
rm -rf "${old:?}"/db "$old/system.properties"
rmdir "$new"
assert_exit 0 'a start without the new place succeeds' -- run_script
assert_eq "$(id -u unifi):$(id -g unifi) 750" "$(stat -c '%u:%g %a' "$new")" 'the new place is created for the Network application'
new_tree
rmdir "$new"
assert_exit 0 'a start without the new place and with earlier data succeeds' -- run_script
assert_eq "$work/tree/old" "$(readlink "$new")" 'the new place becomes a link then too'

# Both places hold data: nothing is touched.
new_tree
mkdir "$new/db"
printf 'newer\n' >"$new/db/collection.wt"
before="$(snapshot "$work/tree/store")"
assert_exit 0 'a start with data in both places succeeds' -- run_script
assert_contains "$LAST_OUTPUT" 'both hold data of the Network application' 'the warning says so'
assert_eq "$before" "$(snapshot "$work/tree/store")" 'nothing is changed in either place'

# A link that leads elsewhere is left alone; one that leads nowhere stops the start.
new_tree
rmdir "$new"
mkdir "$work/tree/elsewhere"
ln -s "$work/tree/elsewhere" "$new"
assert_exit 0 'a start with a link to another directory succeeds' -- run_script
assert_eq "$work/tree/elsewhere" "$(readlink "$new")" 'the link is left as it is'
assert_contains "$LAST_OUTPUT" 'left as it is' 'the warning says so'
rm -f "$new"
ln -s "$work/tree/nowhere" "$new"
assert_fail 'a link that leads nowhere stops the start' -- run_script
assert_contains "$LAST_OUTPUT" 'which is not a directory' 'the message says why'

# A file in the new place stops the start.
new_tree
rmdir "$new"
printf 'x\n' >"$new"
assert_fail 'a file in the new place stops the start' -- run_script
assert_contains "$LAST_OUTPUT" 'is not a directory' 'the message says why'

# The new place cannot be removed, as when a volume is mounted on it.
new_tree
if mount -t tmpfs -o size=1m tmpfs "$new" 2>/dev/null; then
    assert_fail 'a mount on the new place stops the start' -- run_script
    assert_contains "$LAST_OUTPUT" 'cannot be replaced by a link' 'the message says what to do'
    assert_eq 'wt' "$(cat "$old/db/collection.wt")" 'the earlier data is untouched'
    umount "$new"
else
    printf 'note: no tmpfs can be mounted here; the test with a mount is left out\n'
fi

# The package folder is reached through a link above it: nothing is removed.
new_tree
printf 'UOSSERVER.0000000.v7.8.9.0000000.000000.0000\n' >"$work/tree/version"
mv "$work/tree/packages" "$work/tree/elsewhere-packages"
ln -s "$work/tree/elsewhere-packages" "$work/tree/packages"
assert_exit 0 'a start with a linked package store succeeds' -- run_script
assert_eq 'deb' "$(cat "$work/tree/elsewhere-packages/bullseye/packages/unifi.deb")" 'what the link leads to is kept'
assert_contains "$LAST_OUTPUT" 'is reached through a link' 'the warning says so'

# The package folder of the earlier release is a link: it is not followed.
new_tree
printf 'UOSSERVER.0000000.v7.8.9.0000000.000000.0000\n' >"$work/tree/version"
mv "$work/tree/packages/bullseye" "$work/tree/kept"
ln -s "$work/tree/kept" "$work/tree/packages/bullseye"
assert_exit 0 'a start with a linked package folder succeeds' -- run_script
assert_eq 'deb' "$(cat "$work/tree/kept/packages/unifi.deb")" 'what the link leads to is kept'

finish
