#!/usr/bin/env bash
# Tests for root/etc/uos-init.d/24-installer-download on a scratch directory
# tree. They need root on Linux inside the image; elsewhere they are skipped.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/root/etc/uos-init.d/24-installer-download"

if [ "$(id -u)" -ne 0 ] || [ "$(uname -s)" != 'Linux' ] || [ ! -f /usr/local/lib/uos/log.sh ]; then
    printf 'SKIP the installer download tests need root inside the image\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

mkdir -p "$work/firmware" "$work/persistent" "$work/empty" "$work/elsewhere" "$work/linked-target" "$work/nested/fwupdate.bin"
head -c 3145728 /dev/zero >"$work/firmware/fwupdate.bin"
printf 'id\n' >"$work/firmware/setup.id"
printf 'partial\n' >"$work/persistent/fwupdate.bin"
printf 'other\n' >"$work/persistent/fwupdate.bin.keep"
printf 'victim\n' >"$work/elsewhere/victim"
ln -s "$work/elsewhere/victim" "$work/empty/fwupdate.bin"
printf 'behind a link\n' >"$work/linked-target/fwupdate.bin"
ln -s "$work/linked-target" "$work/linked"
printf 'x\n' >"$work/nested/fwupdate.bin/inside"

run_script() {
    UOS_INIT_NAME=24-installer-download \
        UOS_INSTALLER_DIRS="$work/firmware:$work/persistent:$work/empty:$work/linked:$work/nested:$work/missing" \
        bash "$script"
}
present() {
    if [ -e "$1" ] || [ -L "$1" ]; then echo present; else echo absent; fi
}

assert_exit 0 'the start succeeds' -- run_script
first_log="$LAST_OUTPUT"
assert_eq 'absent' "$(present "$work/firmware/fwupdate.bin")" 'a downloaded installer is removed'
assert_eq 'absent' "$(present "$work/persistent/fwupdate.bin")" 'it is removed from every listed directory'
assert_contains "$first_log" "24-installer-download: removed $work/firmware/fwupdate.bin (3 MB)" 'the log names the file and its size'
assert_contains "$first_log" "removed $work/persistent/fwupdate.bin (0 MB)" 'the log names the second file'
assert_eq 'id' "$(cat "$work/firmware/setup.id")" 'other files in the directory are kept'
assert_eq 'other' "$(cat "$work/persistent/fwupdate.bin.keep")" 'a file with a longer name is kept'
assert_eq 'present' "$(present "$work/empty/fwupdate.bin")" 'a link in the place of the file is left alone'
assert_eq 'victim' "$(cat "$work/elsewhere/victim")" 'what the link points to is kept'
assert_contains "$first_log" "$work/empty/fwupdate.bin is not a regular file" 'the warning names the link'
assert_eq 'behind a link' "$(cat "$work/linked-target/fwupdate.bin")" 'a directory that is a link is not searched'
assert_contains "$first_log" "$work/linked is a link" 'the warning names the linked directory'
assert_eq 'x' "$(cat "$work/nested/fwupdate.bin/inside")" 'a directory in the place of the file is left alone'
assert_contains "$first_log" "$work/nested/fwupdate.bin is not a regular file" 'the warning names the directory'

rm -f "$work/empty/fwupdate.bin"
rm -rf "$work/nested" "$work/linked"
assert_exit 0 'the next start succeeds' -- run_script
assert_eq '' "$LAST_OUTPUT" 'a start with nothing to remove logs nothing'

finish
