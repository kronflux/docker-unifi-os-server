# shellcheck shell=bash
# Where the Network application keeps its data in this release, and in which
# database.

# network_data_dir: prints the directory, or fails when the image does not
# say. The application reads its data through the link /usr/lib/unifi/data,
# which every release ships; releases before 6 point it to /var/lib/unifi,
# later ones to /data/unifi/data.
network_data_dir() {
    local link="${UOS_NETWORK_DATA_LINK:-/usr/lib/unifi/data}" target
    target="$(readlink "$link" 2>/dev/null)" || return 1
    case "$target" in
        /*) printf '%s\n' "${target%/}" ;;
        *) return 1 ;;
    esac
}

# network_uses_mongodb_unit: true when the Network application keeps its data
# in the bundled MongoDB. From version 11 on it keeps it in PostgreSQL and
# stops the unit of the bundled MongoDB by itself. An unknown version counts
# as one that uses the unit.
network_uses_mongodb_unit() {
    local version
    version="${UOS_NETWORK_VERSION-$(dpkg-query -W -f='${Version}' unifi 2>/dev/null || true)}"
    [ -n "$version" ] || return 0
    ! dpkg --compare-versions "$version" ge 11
}
