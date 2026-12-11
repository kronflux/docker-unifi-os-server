#!/usr/bin/env bash
# Tests for the .properties helpers and for secret reading in
# root/usr/local/lib/uos/properties.sh.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh
# shellcheck source=root/usr/local/lib/uos/properties.sh
. root/usr/local/lib/uos/properties.sh
UOS_INIT_NAME=50-example
# shellcheck source=root/usr/local/lib/uos/log.sh
. root/usr/local/lib/uos/log.sh

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

python=''
for candidate in python3 python; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -I -c 'import sys' >/dev/null 2>&1; then
        python="$candidate"
        break
    fi
done

# java_reads <file> <key>: the value as an independent reader of the format
# sees it.
java_reads() {
    "$python" -I tests/unit/read-property.py "$1" "$2"
}

skip() {
    printf 'SKIP %s\n' "$1"
}

is_root=false
if [ "$(id -u)" -eq 0 ] && [ "$(uname -s)" = 'Linux' ]; then
    is_root=true
fi

# --- logging ----------------------------------------------------------------

assert_eq '[uos-init] 50-example: set system_ip' "$(log 'set system_ip')" 'log lines carry the prefix and the script name'
assert_exit 1 'die exits with status 1' -- die 'bad value'
assert_eq '[uos-init] 50-example: error: bad value' "$LAST_OUTPUT" 'die names the script and the problem'

# --- escaping ---------------------------------------------------------------

# shellcheck disable=SC1003 # a literal backslash is the point
assert_eq 'a\\b\:c\=d\#e\!f' "$(prop_escape 'a\b:c=d#e!f')" 'backslash, colon, equals, hash and bang are escaped'
assert_eq '\ lead trail ' "$(prop_escape ' lead trail ')" 'only a leading space is escaped'
assert_fail 'a value with a newline is refused' -- prop_escape $'a\nb'
assert_fail 'a value outside ASCII is refused' -- prop_escape $'caf\xc3\xa9'

# --- editing an existing file -----------------------------------------------

file="$work/system.properties"
cat >"$file" <<'PROPS'
## system.properties
#
# unifi.http.port=8080
#Thu Nov 26 04:51:27 EST 2026
debug.device=warn
example.uri=scheme://old-host:5432/name
reporter-uuid=cb836d62-bc28-4fae-83b7-4a5f458fa825
example.other = scheme://old-host:5432/\
    second_part
system_ip=10.0.0.1
  spaced.key : spaced value
system_ip=10.0.0.2
uuid=b69b75b9-e52d-4508-81b2-92b48c3cfb7b
PROPS
if $is_root; then
    chown 1234:1234 "$file"
fi
chmod 0640 "$file"
before_stat="$(stat -c '%u %g %a %i' "$file")"
untouched() {
    grep -Ev '^(system_ip|example\.uri|example\.other|    second_part)' "$file"
}
before_untouched="$(untouched)"

uri='scheme://u:p%40x@db.example:5432/name?first=false&second=a b'
prop_set "$file" system_ip '192.168.1.10'
prop_set "$file" example.uri "$uri"
prop_remove "$file" example.other

assert_eq "$before_untouched" "$(untouched)" 'unrelated lines and comments are byte-identical'
assert_eq "$before_stat" "$(stat -c '%u %g %a %i' "$file")" 'owner, group, mode and inode are unchanged'
assert_eq '1' "$(grep -c '^system_ip=' "$file")" 'a duplicated key is left once'
assert_eq '192.168.1.10' "$(prop_get "$file" system_ip)" 'the new value is read back'
assert_eq '0' "$(grep -c 'second_part' "$file")" 'a removed key takes its continuation line with it'
assert_eq 'spaced value' "$(prop_get "$file" spaced.key)" 'a key written with spaces and a colon is still found'
assert_eq "$(sed -n '5p' "$file")" 'debug.device=warn' 'line order is kept'
if [ -n "$python" ]; then
    assert_eq '192.168.1.10' "$(java_reads "$file" system_ip)" 'an independent reader sees the address'
    assert_eq "$uri" "$(java_reads "$file" example.uri)" 'an independent reader sees the URI with colon, equals and space'
    assert_eq '' "$(java_reads "$file" example.other)" 'an independent reader does not see the removed key'
    assert_eq 'cb836d62-bc28-4fae-83b7-4a5f458fa825' "$(java_reads "$file" reporter-uuid)" 'an independent reader still sees unrelated keys'
else
    skip 'no Python interpreter for the independent reader'
fi

inode_before="$(stat -c '%i' "$file")"
content_before="$(cat "$file")"
prop_remove "$file" not.a.key
assert_eq "$content_before" "$(cat "$file")" 'removing an absent key changes nothing'
prop_set "$file" new.key 'value'
assert_eq 'new.key=value' "$(tail -n 1 "$file")" 'an absent key is appended'
assert_eq "$inode_before" "$(stat -c '%i' "$file")" 'appending keeps the inode'

printf 'last=line-without-newline' >"$work/no-newline.properties"
prop_set "$work/no-newline.properties" added 'x'
assert_eq $'last=line-without-newline\nadded=x' "$(cat "$work/no-newline.properties")" 'a file without a final newline is handled'

assert_eq '' "$(find "$work" -maxdepth 1 -name 'system.properties.*' ! -name '*.bk')" 'no temporary copy is left beside the file'
assert_fail 'a key with unusual characters is refused' -- prop_set "$file" 'bad key' 'x'
assert_fail 'setting a key in a missing file is refused' -- prop_set "$work/missing.properties" key 'x'
ln -s "$file" "$work/link.properties" 2>/dev/null || true
if [ -L "$work/link.properties" ]; then
    assert_fail 'a symlink is not written through' -- prop_set "$work/link.properties" key 'x'
else
    skip 'symbolic links are not available here'
fi

# --- creating the file ------------------------------------------------------

created="$work/created.properties"
if $is_root; then
    prop_create "$created" 1234 4321
    assert_eq '1234 4321 640' "$(stat -c '%u %g %a' "$created")" 'the file is created with the given owner and mode 0640'
    prop_set "$created" system_ip '192.168.1.10'
    assert_eq 'system_ip=192.168.1.10' "$(cat "$created")" 'a created file holds only the keys that were set'
    assert_eq '1234 4321 640' "$(stat -c '%u %g %a' "$created")" 'setting a key keeps the owner and mode of a created file'
    prop_create "$created" 0 0
    assert_eq '1234 4321 640' "$(stat -c '%u %g %a' "$created")" 'an existing file is not touched by create'
else
    skip 'creating a file with a numeric owner needs root on Linux'
fi
assert_fail 'a non-numeric owner is refused' -- prop_create "$work/other.properties" root 0

# --- secrets ----------------------------------------------------------------

unset POSTGRES_PASS FILE__POSTGRES_PASS
assert_eq '' "$(read_secret POSTGRES_PASS)" 'an unset secret is empty'
assert_eq 'p@ss:w/rd?1' "$(POSTGRES_PASS='p@ss:w/rd?1' read_secret POSTGRES_PASS)" 'a secret from the variable is returned as it is'
printf 'p@ss:w/rd?1\n' >"$work/secret"
assert_eq 'p@ss:w/rd?1' "$(FILE__POSTGRES_PASS="$work/secret" read_secret POSTGRES_PASS)" 'a secret file loses one trailing newline'
printf 'two\n\n' >"$work/secret2"
assert_eq ' t w o \n' "$(FILE__POSTGRES_PASS="$work/secret2" read_secret POSTGRES_PASS | od -An -c | tr -s ' ')" 'only one trailing newline is removed'
printf 'windows\r\n' >"$work/secret-crlf"
assert_eq 'windows' "$(FILE__POSTGRES_PASS="$work/secret-crlf" read_secret POSTGRES_PASS)" 'a secret file written on Windows loses its CRLF line ending'
POSTGRES_PASS='in-variable' FILE__POSTGRES_PASS="$work/secret" assert_exit 2 'a secret given both ways is refused' -- read_secret POSTGRES_PASS
assert_eq '' "$LAST_OUTPUT" 'nothing is printed when a secret is given both ways'
FILE__POSTGRES_PASS="$work/does-not-exist" assert_exit 3 'an unreadable secret file is refused' -- read_secret POSTGRES_PASS
assert_eq '' "$LAST_OUTPUT" 'nothing is printed for an unreadable secret file'

finish
