#!/usr/bin/env bash
# Tests for root/etc/uos-init.d/23-state-dirs on a scratch directory tree.
# They need root on Linux, because the script sets owners; elsewhere they are
# skipped.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/root/etc/uos-init.d/23-state-dirs"

if [ "$(id -u)" -ne 0 ] || [ "$(uname -s)" != 'Linux' ] || [ ! -f /usr/local/lib/uos/log.sh ]; then
    printf 'SKIP the state directory tests need root inside the image\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# The group of the user nobody has another name on some systems.
group="$(id -gn nobody)"
nobody="$(id -u nobody):$(id -g nobody)"
mkdir -p "$work/store/exists" "$work/store/keeps" "$work/store/theirs" "$work/store/foreign" "$work/victim"
chmod 0711 "$work/store/keeps"
chown nobody "$work/store/theirs"
chown 4242 "$work/store/foreign"
ln -s "$work/store" "$work/data"
ln -s "$work/victim" "$work/store/link"
printf 'x\n' >"$work/store/file"
cat >"$work/list" <<LIST
# path mode user group when
$work/data/audit 3770 nobody $group always
$work/data/exists 0700 nobody - always
$work/data/keeps 0750 nobody - create
$work/data/once 0750 nobody - create
$work/data/theirs/sub 0755 nobody - always
$work/data/foreign/sub 0755 nobody - always
$work/data/missing/sub 0755 - - always
$work/data/nouser 0755 no-such-user - always
$work/data/file 0755 - - always
$work/data/link 0777 nobody - always
LIST

run_script() {
    UOS_INIT_NAME=23-state-dirs UOS_STATE_DIRS="$work/list" bash "$script"
}

assert_exit 0 'the first start succeeds' -- run_script
first_log="$LAST_OUTPUT"
assert_eq "$nobody 3770" "$(stat -c '%u:%g %a' "$work/store/audit")" 'a directory is created with the listed owner and mode'
assert_eq "$(id -u nobody):0 700" "$(stat -c '%u:%g %a' "$work/store/exists")" 'an existing directory gets the listed owner and mode'
assert_eq '0:0 711' "$(stat -c '%u:%g %a' "$work/store/keeps")" 'an existing directory keeps its owner and mode when the line asks for that'
assert_eq "$(id -u nobody):0 750" "$(stat -c '%u:%g %a' "$work/store/once")" 'such a line still sets them on a new directory'
assert_eq 'present' "$([ -d "$work/store/theirs/sub" ] && echo present || echo absent)" 'a directory is created where its own user owns the parent'
assert_eq 'absent' "$([ -e "$work/store/foreign/sub" ] && echo present || echo absent)" 'nothing is created where another user owns the parent'
assert_contains "$first_log" "$work/data/foreign belongs to another user" 'the warning names the parent'
assert_eq 'absent' "$([ -e "$work/store/missing" ] && echo present || echo absent)" 'missing parents are not created'
assert_eq 'absent' "$([ -e "$work/store/nouser" ] && echo present || echo absent)" 'a line with an unknown user creates nothing'
assert_contains "$first_log" 'the image has no user no-such-user' 'the warning names the user'
assert_eq 'x' "$(cat "$work/store/file")" 'a file in the place of a directory is left alone'
assert_contains "$first_log" "$work/data/file is not a directory" 'the warning names the file'
assert_eq '0:0 755' "$(stat -c '%u:%g %a' "$work/victim")" 'a link in the place of a directory is not followed'
assert_contains "$first_log" "$work/data/link is a link" 'the warning names the link'
assert_contains "$first_log" "23-state-dirs: created $work/data/audit" 'the log names what was created'

assert_exit 0 'the next start succeeds' -- run_script
assert_not_contains "$LAST_OUTPUT" '23-state-dirs: created' 'the next start creates nothing'

rm -f "$work/list"
assert_exit 0 'a start without a list succeeds' -- run_script

finish
