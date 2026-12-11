#!/usr/bin/env bash
# Tests for the validators in root/usr/local/lib/uos/validate.sh.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh
# shellcheck source=root/usr/local/lib/uos/validate.sh
. root/usr/local/lib/uos/validate.sh

# accepts <validator> <value>... and rejects <validator> <value>...
accepts() {
    local validator="$1" value
    shift
    for value in "$@"; do
        if "$validator" "$value"; then
            _pass "$validator accepts '$value'"
        else
            _fail "$validator accepts '$value'" 'it was rejected'
        fi
    done
}

rejects() {
    local validator="$1" value
    shift
    for value in "$@"; do
        if "$validator" "$value"; then
            _fail "$validator rejects '$value'" 'it was accepted'
        else
            _pass "$validator rejects '$value'"
        fi
    done
}

long_label="$(printf 'a%.0s' {1..64})"
long_name="$(printf 'a.%.0s' {1..127})a"

accepts valid_ipv4 '192.168.1.10' '0.0.0.0' '255.255.255.255' '10.0.0.1'
rejects valid_ipv4 '' '256.1.1.1' '1.2.3' '1.2.3.4.5' '1.2.3.4; rm -rf /' ' 1.2.3.4' '1.2.3.4 ' 'a.b.c.d' '1..2.3' '1.2.3.-4' '1.2.3.4/24'

accepts valid_ipv6 '::1' '::' 'fe80::1' '2001:db8::8a2e:370:7334' '2001:0db8:85a3:0000:0000:8a2e:0370:7334' '::ffff:192.168.1.1' 'FD00::1'
rejects valid_ipv6 '' '1.2.3.4' ':::1' '2001:db8::1::2' '2001:db8:85a3:0:0:8a2e:370:7334:1' '12345::1' 'gggg::1' 'fe80::1%eth0' '[::1]' '::1; id' '1:2:3:4:5:6:7' '::ffff:999.1.1.1'

accepts valid_hostname 'unifi' 'unifi.example.com' 'a-b.example.org' 'xn--bcher-kva.example' 'host1' 'A.B'
# shellcheck disable=SC2016 # the command substitution must stay literal
rejects valid_hostname '' 'a b' '-host.example' 'host-.example' 'host..example' '.host' 'host.' 'under_score.example' 'host.example;id' '$(id)' "$long_label.example" "$long_name" '256.1.1.1' 'host.123' 'a/b'

accepts valid_host '192.168.1.10' 'fe80::1' 'unifi.example.com'
rejects valid_host '' '1.2.3.4; rm -rf /' 'a b' 'http://host' 'host:8080'

accepts valid_port '1' '80' '27017' '65535' '08080'
rejects valid_port '' '0' '65536' 'abc' '-1' '80 ' '8 0' '1e3' '999999' '80;id'

accepts valid_uuid_v5 '13119d8d-8c19-5425-b291-c73eafa8d2a6' 'AAAAAAAA-BBBB-5CCC-DDDD-EEEEEEEEEEEE'
rejects valid_uuid_v5 '' 'not-a-uuid' '13119d8d-8c19-4425-b291-c73eafa8d2a6' '13119d8d8c195425b291c73eafa8d2a6' '13119d8d-8c19-5425-b291-c73eafa8d2a' '13119d8d-8c19-5425-b291-c73eafa8d2a6 ' 'g3119d8d-8c19-5425-b291-c73eafa8d2a6'

accepts valid_bool 'true' 'false'
rejects valid_bool '' 'TRUE' 'yes' '1' 'true ' 'truefalse'

accepts valid_dbname 'unifi-network' 'unifi_1' 'Network2' "$(printf 'a%.0s' {1..63})"
rejects valid_dbname '' 'a b' 'unifi.network' 'unifi/x' 'unifi$' "$(printf 'a%.0s' {1..64})" 'unifi;drop' 'unifi"x'

# shellcheck disable=SC1003,SC2016 # a literal backslash and a literal dollar sign are among the values
accepts valid_plain '' 'unifi' 'p@ss "w'\''\ $x%{}#;' $'caf\xc3\xa9' '\'
rejects valid_plain $'a\nb' $'a\rb' $'tab\there' $'bell\a' $'del\x7f'

# A small zone database: valid files start with the TZif magic.
zones="$(mktemp -d)"
trap 'rm -rf "$zones"' EXIT
mkdir -p "$zones/America/Argentina" "$zones/Etc"
printf 'TZif2' >"$zones/UTC"
printf 'TZif2' >"$zones/Etc/GMT+1"
printf 'TZif2' >"$zones/America/Toronto"
printf 'TZif2' >"$zones/America/Argentina/Buenos_Aires"
printf '# not a zone\n' >"$zones/zone.tab"
printf 'plain text' >"$zones/leapseconds"

valid_tz_here() {
    valid_tz "$1" "$zones"
}
accepts valid_tz_here 'UTC' 'Etc/GMT+1' 'America/Toronto' 'America/Argentina/Buenos_Aires'
rejects valid_tz_here '' 'Not/AZone' 'America' '../UTC' 'America/../UTC' '/UTC' 'zone.tab' 'leapseconds' 'UTC;id' 'America/Toronto/' 'a/b/c/d'

finish
