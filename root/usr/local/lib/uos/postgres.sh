# shellcheck shell=bash
# Writes the settings of an external PostgreSQL as the environment file that
# the unit of the Network application reads. Needs properties.sh for
# read_secret.

# postgres_env_quote <value>: prints the value as systemd reads it from an
# environment file: in double quotes, with every backslash and every double
# quote preceded by a backslash.
postgres_env_quote() {
    local value="$1"
    value="${value//\\/\\\\}"
    value="${value//\"/\\\"}"
    printf '"%s"' "$value"
}

# postgres_write_env <file>: writes the five variables the Network application
# reads, from POSTGRES_HOST, POSTGRES_PORT, POSTGRES_DBNAME, POSTGRES_USER and
# the password in POSTGRES_PASS or FILE__POSTGRES_PASS. The file gets mode
# 0600. Fails and leaves no file when the password cannot be read or is
# empty, or when a value holds a control character. Prints nothing.
postgres_write_env() {
    local file="$1" password value
    rm -f -- "$file"
    password="$(read_secret POSTGRES_PASS && printf 'x')" || return 1
    password="${password%x}"
    [ -n "$password" ] || return 1
    for value in "${POSTGRES_HOST:-}" "${POSTGRES_USER:-}" "$password"; do
        case "$value" in
            '' | *[[:cntrl:]]*) return 1 ;;
        esac
    done
    (
        umask 077
        {
            printf 'UNIFI_POSTGRESQL_HOST=%s\n' "$(postgres_env_quote "$POSTGRES_HOST")"
            printf 'UNIFI_POSTGRESQL_PORT=%s\n' "$(postgres_env_quote "${POSTGRES_PORT:-5432}")"
            printf 'UNIFI_POSTGRESQL_DB_NAME=%s\n' "$(postgres_env_quote "${POSTGRES_DBNAME:-unifi-network}")"
            printf 'UNIFI_POSTGRESQL_ADMIN_USER=%s\n' "$(postgres_env_quote "$POSTGRES_USER")"
            printf 'UNIFI_POSTGRESQL_ADMIN_PASSWORD=%s\n' "$(postgres_env_quote "$password")"
        } >"$file"
    ) || {
        rm -f -- "$file"
        return 1
    }
}
