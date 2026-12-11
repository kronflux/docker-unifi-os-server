# shellcheck shell=bash
# Validators for values that come from the environment. Each returns 0 when
# the value is acceptable and 1 otherwise, prints nothing and never evaluates
# the value.

valid_ipv4() {
    local octet
    [[ "$1" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]] || return 1
    for octet in "${BASH_REMATCH[@]:1}"; do
        [ "$((10#$octet))" -le 255 ] || return 1
    done
}

valid_ipv6() {
    local address="$1" head tail groups=0 group part item
    [[ "$address" =~ ^[0-9A-Fa-f:.]+$ ]] || return 1
    [[ "$address" == *:* ]] || return 1
    [[ "$address" != *:::* ]] || return 1

    # An embedded IPv4 tail counts as two groups.
    if [[ "$address" == *.* ]]; then
        tail="${address##*:}"
        valid_ipv4 "$tail" || return 1
        address="${address%:*}:0:0"
    fi

    if [[ "$address" == *::* ]]; then
        head="${address%%::*}"
        tail="${address#*::}"
        [[ "$tail" != *::* ]] || return 1
        for part in "$head" "$tail"; do
            [ -n "$part" ] || continue
            [[ "$part" != :* && "$part" != *: ]] || return 1
            IFS=':' read -ra group <<<"$part"
            for item in "${group[@]}"; do
                [[ "$item" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
                groups=$((groups + 1))
            done
        done
        [ "$groups" -le 7 ]
    else
        [[ "$address" != :* && "$address" != *: ]] || return 1
        IFS=':' read -ra group <<<"$address"
        [ "${#group[@]}" -eq 8 ] || return 1
        for part in "${group[@]}"; do
            [[ "$part" =~ ^[0-9A-Fa-f]{1,4}$ ]] || return 1
        done
    fi
}

valid_hostname() {
    local name="$1" label labels
    [ "${#name}" -ge 1 ] && [ "${#name}" -le 253 ] || return 1
    [[ "$name" =~ ^[A-Za-z0-9.-]+$ ]] || return 1
    [[ "$name" != .* && "$name" != *. && "$name" != *..* ]] || return 1
    IFS='.' read -ra labels <<<"$name"
    for label in "${labels[@]}"; do
        [ "${#label}" -le 63 ] || return 1
        [[ "$label" != -* && "$label" != *- ]] || return 1
    done
    # A name whose last label is a number is a malformed address, not a host.
    [[ ! "${labels[${#labels[@]} - 1]}" =~ ^[0-9]+$ ]]
}

valid_host() {
    valid_ipv4 "$1" || valid_ipv6 "$1" || valid_hostname "$1"
}

valid_port() {
    [[ "$1" =~ ^[0-9]{1,5}$ ]] || return 1
    [ "$((10#$1))" -ge 1 ] && [ "$((10#$1))" -le 65535 ]
}

# A UUID whose version digit is 5, which is what UniFi OS expects.
valid_uuid_v5() {
    [[ "$1" =~ ^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-5[0-9A-Fa-f]{3}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$ ]]
}

valid_bool() {
    [ "$1" = 'true' ] || [ "$1" = 'false' ]
}

# A database name: letters, digits, _ and -, up to the 63 characters
# PostgreSQL allows.
valid_dbname() {
    [[ "$1" =~ ^[A-Za-z0-9_-]{1,63}$ ]]
}

# valid_plain <value>: the value holds no control character.
valid_plain() {
    [[ "$1" != *[[:cntrl:]]* ]]
}

# valid_tz <name> <zoneinfo-dir>: the name is a time zone file in that
# directory.
valid_tz() {
    local name="$1" dir="$2" magic
    [[ "$name" =~ ^[A-Za-z0-9_+-]+(/[A-Za-z0-9_+-]+){0,2}$ ]] || return 1
    [ -f "$dir/$name" ] || return 1
    magic="$(head -c 4 "$dir/$name" 2>/dev/null | tr -d '\0')"
    [ "$magic" = 'TZif' ]
}
