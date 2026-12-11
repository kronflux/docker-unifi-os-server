#!/usr/bin/env bash
# Tests for root/etc/uos-init.d/26-matter-data on a scratch directory tree.
# They need root on Linux inside the image; elsewhere they are skipped.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

script="$PWD/root/etc/uos-init.d/26-matter-data"

if [ "$(id -u)" -ne 0 ] || [ "$(uname -s)" != 'Linux' ] || [ ! -f /usr/local/lib/uos/log.sh ]; then
    printf 'SKIP the Matter data tests need root inside the image\n'
    finish
    exit $?
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

run_script() {
    UOS_INIT_NAME=26-matter-data UOS_MATTER_BUNDLE="$work/bundle" UOS_MATTER_DATA="$work/data" bash "$script"
}
present() {
    if [ -e "$1" ] || [ -L "$1" ]; then echo present; else echo absent; fi
}
store="$work/data/attestation/paa-trust-store"
revoked="$work/data/attestation/dac-revocation/revocation_set.json"

# An image without a Matter controller.
assert_exit 0 'a start without a Matter controller succeeds' -- run_script
assert_eq '' "$LAST_OUTPUT" 'it logs nothing'
assert_eq 'absent' "$(present "$work/data")" 'it creates nothing'

# First start with a Matter controller.
mkdir -p "$work/bundle/paa-certs" "$work/bundle/dac-revocation"
printf 'one\n' >"$work/bundle/paa-certs/maker-one.der"
printf 'one pem\n' >"$work/bundle/paa-certs/maker-one.pem"
printf 'two\n' >"$work/bundle/paa-certs/maker-two.der"
printf 'not a certificate\n' >"$work/bundle/paa-certs/README"
printf 'bundled list\n' >"$work/bundle/dac-revocation/revocation_set.json"
assert_exit 0 'the first start succeeds' -- run_script
assert_eq 'one' "$(cat "$store/maker-one.der")" 'a bundled certificate is copied'
assert_eq 'one pem' "$(cat "$store/maker-one.pem")" 'a certificate in the other format is copied'
assert_eq 'absent' "$(present "$store/README")" 'other bundled files are not copied'
assert_contains "$LAST_OUTPUT" "26-matter-data: copied 3 certificates of device makers to $store" 'the log counts the certificates'
assert_eq 'bundled list' "$(cat "$revoked")" 'the list of revoked certificates is copied'
assert_eq '700' "$(stat -c '%a' "$work/data/cred")" 'the directory for credentials is private'

# Restart with nothing new.
assert_exit 0 'a restart succeeds' -- run_script
assert_eq '' "$LAST_OUTPUT" 'a restart with nothing to copy logs nothing'

# A newer image, and state the controller wrote.
printf 'one, renewed\n' >"$work/bundle/paa-certs/maker-one.der"
printf 'test root\n' >"$store/Chip-Test-PAA-FFF1-Cert.der"
printf 'added by the controller\n' >"$store/fetched.der"
printf 'refreshed list\n' >"$revoked"
touch -d '2 days ago' "$work/bundle/dac-revocation/revocation_set.json"
assert_exit 0 'a start with a newer bundle succeeds' -- run_script
assert_eq 'one, renewed' "$(cat "$store/maker-one.der")" 'a changed certificate replaces the stored one'
assert_contains "$LAST_OUTPUT" 'copied 1 certificates' 'only the changed certificate is counted'
assert_eq 'absent' "$(present "$store/Chip-Test-PAA-FFF1-Cert.der")" 'a test certificate is removed'
assert_eq 'added by the controller' "$(cat "$store/fetched.der")" 'other stored certificates are kept'
assert_eq 'refreshed list' "$(cat "$revoked")" 'a list newer than the bundled one is kept'

touch -d '2 days ago' "$revoked"
touch "$work/bundle/dac-revocation/revocation_set.json"
assert_exit 0 'a start with a newer bundled list succeeds' -- run_script
assert_eq 'bundled list' "$(cat "$revoked")" 'an older list is replaced by the bundled one'

# Links are not followed.
printf 'victim\n' >"$work/victim"
rm -f "$store/maker-two.der"
ln -s "$work/victim" "$store/maker-two.der"
assert_exit 0 'a start with a link in the place of a certificate succeeds' -- run_script
assert_eq 'victim' "$(cat "$work/victim")" 'what the link points to is kept'
assert_contains "$LAST_OUTPUT" "$store/maker-two.der is not a regular file" 'the warning names the link'

rm -rf "$work/data"
mkdir -p "$work/elsewhere"
ln -s "$work/elsewhere" "$work/data"
assert_exit 1 'a data directory that is a link is refused' -- run_script
assert_contains "$LAST_OUTPUT" "$work/data is a symbolic link" 'the message names it'
assert_eq '' "$(ls -A "$work/elsewhere")" 'nothing is written behind the link'

finish
