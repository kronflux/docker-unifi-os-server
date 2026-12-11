#!/usr/bin/env bash
# Tests for build/adapt-systemd on a scratch root filesystem. They need Linux,
# because the script makes symbolic links; elsewhere they are skipped.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/build/adapt-systemd"

if [ "$(uname -s)" != 'Linux' ]; then
    printf 'SKIP the adapt-systemd tests need Linux\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

new_rootfs() {
    rm -rf "$work/rootfs"
    mkdir -p "$work/rootfs/usr/lib/tmpfiles.d" "$work/rootfs/usr/lib/systemd/system-generators" "$work/rootfs/etc" "$work/rootfs/usr/local/lib/uos"
    cat >"$work/rootfs/usr/local/lib/uos/state-paths" <<'LIST'
# store path
data /data
log /var/log
LIST
    cat >"$work/rootfs/usr/lib/tmpfiles.d/audit.conf" <<'CONF'
d /data/audit 3770 shipper audit -
d /data/plain
d /data/once :0750 app app -
q /data 0755 - - -
d /database 0755 - - -
CONF
    cat >"$work/rootfs/usr/lib/tmpfiles.d/var.conf" <<'CONF'
# a comment that names /var/log
d /var 0755 - - -
d /var/log 0755 - - -
f /var/log/wtmp 0664 root utmp -
d /var/logs 0755 - - -
d /var/lib 0755 - - -
CONF
    cat >"$work/rootfs/usr/lib/tmpfiles.d/systemd.conf" <<'CONF'
d /run/user 0755 root root -
a+ /var/log/journal    - - - - d:group::r-x
z /var/log/journal/%m 2755 root systemd-journal - -
CONF
    printf 'd /tmp 1777 root root 10d\n' >"$work/rootfs/usr/lib/tmpfiles.d/tmp.conf"
    : >"$work/rootfs/usr/lib/systemd/system-generators/systemd-cryptsetup-generator"
    : >"$work/rootfs/usr/lib/systemd/system-generators/systemd-fstab-generator"
}

new_rootfs
assert_exit 0 'a root filesystem is adapted' -- bash "$script" "$work/rootfs"
log_output="$LAST_OUTPUT"
var="$(grep -v '^#' "$work/rootfs/etc/tmpfiles.d/var.conf")"
assert_eq 'd /var 0755 - - -
d /var/logs 0755 - - -
d /var/lib 0755 - - -' "$var" 'the copy of var.conf keeps every line that is not for /var/log'
assert_eq 'd /run/user 0755 root root -' "$(grep -v '^#' "$work/rootfs/etc/tmpfiles.d/systemd.conf")" 'lines of every type for /var/log are left out'
assert_eq 'absent' "$([ -e "$work/rootfs/etc/tmpfiles.d/tmp.conf" ] && echo present || echo absent)" 'a file without such lines gets no copy'
assert_contains "$(head -n 1 "$work/rootfs/etc/tmpfiles.d/var.conf")" 'usr/lib/tmpfiles.d/var.conf' 'the copy says where it comes from'
assert_eq '644' "$(stat -c '%a' "$work/rootfs/etc/tmpfiles.d/var.conf")" 'the copy has mode 0644'
assert_contains "$log_output" 'etc/tmpfiles.d/var.conf leaves out 2 line(s)' 'the output counts the lines left out'
assert_eq '/dev/null' "$(readlink "$work/rootfs/etc/systemd/system-generators/systemd-cryptsetup-generator")" 'a generator the image ships is masked'
assert_eq 'absent' "$([ -L "$work/rootfs/etc/systemd/system-generators/systemd-veritysetup-generator" ] && echo present || echo absent)" 'a generator the image does not ship gets no mask'
assert_eq 'absent' "$([ -L "$work/rootfs/etc/systemd/system-generators/systemd-fstab-generator" ] && echo present || echo absent)" 'other generators are left alone'
assert_eq '6' "$(wc -l <"$work/rootfs/usr/lib/tmpfiles.d/var.conf" | tr -d ' ')" 'the vendor file is not changed'
assert_eq 'd /database 0755 - - -' "$(grep -v '^#' "$work/rootfs/etc/tmpfiles.d/audit.conf")" 'lines for every state directory are left out'
assert_eq '/data/audit 3770 shipper audit always
/data/plain 0755 - - always
/data/once 0750 app app create' "$(grep -v '^#' "$work/rootfs/usr/local/share/uos/state-dirs")" 'the directories below a state directory are listed, without those of /var/log'
assert_eq '644' "$(stat -c '%a' "$work/rootfs/usr/local/share/uos/state-dirs")" 'the list has mode 0644'

# A file of the same name in etc/tmpfiles.d is not overwritten.
new_rootfs
mkdir -p "$work/rootfs/etc/tmpfiles.d"
printf 'd /var 0700 - - -\n' >"$work/rootfs/etc/tmpfiles.d/var.conf"
assert_fail 'an existing file of the same name stops the build' -- bash "$script" "$work/rootfs"
assert_contains "$LAST_OUTPUT" 'etc/tmpfiles.d/var.conf exists already' 'the message names the file'
assert_eq 'd /var 0700 - - -' "$(cat "$work/rootfs/etc/tmpfiles.d/var.conf")" 'the existing file is kept'

# A release whose tmpfiles configuration names no state directory.
new_rootfs
rm -f "$work/rootfs/usr/lib/tmpfiles.d/"*.conf
printf 'd /tmp 1777 root root 10d\n' >"$work/rootfs/usr/lib/tmpfiles.d/tmp.conf"
assert_exit 0 'a release without such lines is adapted' -- bash "$script" "$work/rootfs"
assert_eq '' "$(grep -v '^#' "$work/rootfs/usr/local/share/uos/state-dirs")" 'the list is then empty'

# A line below a state directory that is more than a directory stops the build.
for line in 'f /data/audit/marker 0644 root root -' 'L /data/link - - - - /etc' 'd /data/by-id/%m 0755 root root -' \
    'd /data/deep/er 0755 root root -' 'D /data/emptied 0755 root root -' 'Z /data - app app -'; do
    new_rootfs
    printf '%s\n' "$line" >"$work/rootfs/usr/lib/tmpfiles.d/more.conf"
    assert_fail "the line '$line' stops the build" -- bash "$script" "$work/rootfs"
    assert_contains "$LAST_OUTPUT" "$line" 'the message shows the line'
done

# Not a root filesystem.
mkdir -p "$work/empty"
assert_fail 'a directory without usr/lib/tmpfiles.d stops the build' -- bash "$script" "$work/empty"
new_rootfs
rm -f "$work/rootfs/usr/local/lib/uos/state-paths"
assert_fail 'a root filesystem without the list of state paths stops the build' -- bash "$script" "$work/rootfs"
assert_fail 'no argument is an error' -- bash "$script"

finish
