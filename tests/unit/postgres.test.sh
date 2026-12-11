#!/usr/bin/env bash
# Tests for the environment file in root/usr/local/lib/uos/postgres.sh and
# for root/etc/uos-init.d/60-postgresql on a scratch directory.

# The POSTGRES_* variables are read by the functions and the script under test.
# shellcheck disable=SC2030,SC2031,SC2034

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh
# shellcheck source=root/usr/local/lib/uos/properties.sh
. root/usr/local/lib/uos/properties.sh
# shellcheck source=root/usr/local/lib/uos/postgres.sh
. root/usr/local/lib/uos/postgres.sh

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

reset() {
    unset POSTGRES_HOST POSTGRES_PORT POSTGRES_USER POSTGRES_PASS FILE__POSTGRES_PASS POSTGRES_DBNAME
}

# value_of <file> <name>: what follows "name=" in the file.
value_of() {
    sed -n "s/^$2=//p" "$1"
}

# --- quoting ----------------------------------------------------------------

assert_eq '"plain"' "$(postgres_env_quote 'plain')" 'a plain value is put in double quotes'
# shellcheck disable=SC1003 # a literal backslash is the point
assert_eq '"a\\b\"c"' "$(postgres_env_quote 'a\b"c')" 'backslash and double quote are escaped'
# shellcheck disable=SC1003
assert_eq '"end\\"' "$(postgres_env_quote 'end\')" 'a trailing backslash is doubled'
# shellcheck disable=SC2016 # the dollar sign must stay literal
assert_eq '"it'\''s $x %h #; {} `id`"' "$(postgres_env_quote 'it'\''s $x %h #; {} `id`')" 'quote, dollar, percent, hash, semicolon and backtick are kept as they are'
assert_eq '""' "$(postgres_env_quote '')" 'an empty value gives empty quotes'

# --- the environment file ---------------------------------------------------

env_file="$work/env"

reset
export POSTGRES_HOST=db.example POSTGRES_USER=unifi
# shellcheck disable=SC2016
export POSTGRES_PASS='p@ss "w'\''\ $x%{}#;'
assert_exit 0 'the file is written from host, user and password' -- postgres_write_env "$env_file"
assert_eq '' "$LAST_OUTPUT" 'writing prints nothing'
assert_eq '600' "$(stat -c '%a' "$env_file")" 'the file has mode 600'
assert_eq '5' "$(wc -l <"$env_file" | tr -d ' ')" 'the file holds five lines'
assert_eq '"db.example"' "$(value_of "$env_file" UNIFI_POSTGRESQL_HOST)" 'the host is written'
assert_eq '"5432"' "$(value_of "$env_file" UNIFI_POSTGRESQL_PORT)" 'the port defaults to 5432'
assert_eq '"unifi-network"' "$(value_of "$env_file" UNIFI_POSTGRESQL_DB_NAME)" 'the database name defaults to unifi-network'
assert_eq '"unifi"' "$(value_of "$env_file" UNIFI_POSTGRESQL_ADMIN_USER)" 'the user is written'
# shellcheck disable=SC2016
assert_eq '"p@ss \"w'\''\\ $x%{}#;"' "$(value_of "$env_file" UNIFI_POSTGRESQL_ADMIN_PASSWORD)" \
    'a password with quote, backslash, dollar, percent and hash is written escaped'

reset
export POSTGRES_HOST=fd00::5 POSTGRES_PORT=6432 POSTGRES_DBNAME=network_2 POSTGRES_USER='uni fi' POSTGRES_PASS=$'caf\xc3\xa9'
assert_exit 0 'the file is written with every variable set' -- postgres_write_env "$env_file"
assert_eq '"fd00::5"' "$(value_of "$env_file" UNIFI_POSTGRESQL_HOST)" 'an IPv6 host is written unchanged'
assert_eq '"6432"' "$(value_of "$env_file" UNIFI_POSTGRESQL_PORT)" 'the given port is written'
assert_eq '"network_2"' "$(value_of "$env_file" UNIFI_POSTGRESQL_DB_NAME)" 'the given database name is written'
assert_eq '"uni fi"' "$(value_of "$env_file" UNIFI_POSTGRESQL_ADMIN_USER)" 'a user with a space is written'
assert_eq $'"caf\xc3\xa9"' "$(value_of "$env_file" UNIFI_POSTGRESQL_ADMIN_PASSWORD)" 'a password outside ASCII is written as it is'

reset
printf 'from-a-file\r\n' >"$work/secret"
export POSTGRES_HOST=db.example POSTGRES_USER=unifi FILE__POSTGRES_PASS="$work/secret"
assert_exit 0 'the file is written with the password from a file' -- postgres_write_env "$env_file"
assert_eq '"from-a-file"' "$(value_of "$env_file" UNIFI_POSTGRESQL_ADMIN_PASSWORD)" 'a secret file with CRLF loses the line ending'

export FILE__POSTGRES_PASS="$work/missing"
assert_fail 'an unreadable secret file fails' -- postgres_write_env "$env_file"
assert_eq '' "$LAST_OUTPUT" 'the failure prints nothing'
assert_eq 'absent' "$([ -e "$env_file" ] && echo present || echo absent)" 'an unreadable secret file leaves no file'

reset
export POSTGRES_HOST=db.example POSTGRES_USER=unifi
assert_fail 'a missing password fails' -- postgres_write_env "$env_file"
export POSTGRES_PASS=$'two\nlines'
assert_fail 'a password with a line break fails' -- postgres_write_env "$env_file"
assert_eq 'absent' "$([ -e "$env_file" ] && echo present || echo absent)" 'a refused password leaves no file'
unset POSTGRES_USER
export POSTGRES_PASS=secret
assert_fail 'a missing user fails' -- postgres_write_env "$env_file"

# --- the start-up script ----------------------------------------------------

script="$PWD/root/etc/uos-init.d/60-postgresql"

if ! command -v dpkg >/dev/null 2>&1; then
    printf 'SKIP the tests of 60-postgresql need dpkg to compare versions\n'
    finish
    exit $?
fi

run_dir="$work/run/uos"
systemd_dir="$work/run/systemd/system"
drop_in="$systemd_dir/unifi.service.d/10-uos-external-postgresql.conf"

# run_script <version of the Network application>
run_script() {
    UOS_INIT_NAME=60-postgresql UOS_LIB_DIR="$PWD/root/usr/local/lib/uos" UOS_RUN_DIR="$run_dir" \
        UOS_SYSTEMD_RUN_DIR="$systemd_dir" UOS_NETWORK_VERSION="$1" bash "$script"
}
written() {
    find "$work/run" -type f 2>/dev/null | LC_ALL=C sort | sed "s|^$work/run/||" | tr '\n' ' '
}

reset
assert_exit 0 'a start without POSTGRES_HOST succeeds' -- run_script 11.1.61-38169-1
assert_eq '[uos-init] 60-postgresql: the Network application keeps its data in the bundled PostgreSQL' "$LAST_OUTPUT" \
    'without POSTGRES_HOST the bundled PostgreSQL is named'
assert_eq '' "$(written)" 'without POSTGRES_HOST nothing is written'

assert_exit 0 'a start of an older Network application succeeds' -- run_script 10.6.109-36013-1
assert_eq '[uos-init] 60-postgresql: using the bundled MongoDB' "$LAST_OUTPUT" 'with Network 10 the bundled MongoDB is named'

# shellcheck disable=SC2016
secret='p@ss "w'\''\ $x%{}#;'
printf '%s\n' "$secret" >"$work/secret"
export POSTGRES_HOST=db.example POSTGRES_USER=network FILE__POSTGRES_PASS="$work/secret"
assert_exit 0 'a start with POSTGRES_HOST succeeds' -- run_script 11.1.61-38169-1
assert_contains "$LAST_OUTPUT" '[uos-init] 60-postgresql: using the external PostgreSQL at db.example:5432, database unifi-network, as network' \
    'the log names host, port, database and user'
assert_contains "$LAST_OUTPUT" '[uos-init] 60-postgresql: data in the bundled PostgreSQL is not copied to it' 'the log says that no data is copied'
assert_not_contains "$LAST_OUTPUT" "$secret" 'the log never holds the password'
assert_eq 'systemd/system/unifi.service.d/10-uos-external-postgresql.conf uos/external-postgresql uos/external-postgresql.env ' "$(written)" \
    'the three files are written'
assert_eq "$(printf '[Service]\nEnvironmentFile=%s' "$run_dir/external-postgresql.env")" "$(cat "$drop_in")" 'the drop-in names the environment file'
assert_eq 'db.example 5432' "$(cat "$run_dir/external-postgresql")" 'the flag holds host and port'
assert_eq '600' "$(stat -c '%a' "$run_dir/external-postgresql.env")" 'the environment file has mode 600'
# shellcheck disable=SC2016
assert_eq '"p@ss \"w'\''\\ $x%{}#;"' "$(value_of "$run_dir/external-postgresql.env" UNIFI_POSTGRESQL_ADMIN_PASSWORD)" 'the environment file holds the password of the secret file'

export POSTGRES_HOST=fd00::5 POSTGRES_PORT=6432 POSTGRES_DBNAME=network_2
assert_exit 0 'a start with an IPv6 host succeeds' -- run_script 11.1.61-38169-1
assert_contains "$LAST_OUTPUT" 'using the external PostgreSQL at fd00::5:6432, database network_2, as network' 'the log names the given port and database'
assert_eq 'fd00::5 6432' "$(cat "$run_dir/external-postgresql")" 'the flag holds an IPv6 host unchanged'

assert_exit 0 'a start of an older Network application with POSTGRES_HOST succeeds' -- run_script 10.6.109-36013-1
assert_contains "$LAST_OUTPUT" 'warning: POSTGRES_HOST is ignored' 'with Network 10 and POSTGRES_HOST a warning is printed'
assert_eq '' "$(written)" 'with Network 10 and POSTGRES_HOST nothing is written, and what an earlier start wrote is removed'

export FILE__POSTGRES_PASS="$work/missing"
assert_fail 'a start with an unreadable secret file fails' -- run_script 11.1.61-38169-1
assert_contains "$LAST_OUTPUT" 'error: the settings of the external PostgreSQL cannot be written' 'the message says what failed'
assert_eq '' "$(written)" 'a failed start leaves no file'

export FILE__POSTGRES_PASS="$work/secret"
run_script 11.1.61-38169-1 >/dev/null
reset
assert_exit 0 'a start after POSTGRES_HOST was removed succeeds' -- run_script 11.1.61-38169-1
assert_eq '' "$(written)" 'the files of an earlier start are removed'

finish
