#!/usr/bin/env bash
# Prints the facts about an image's root filesystem that the entrypoint and
# the documentation rely on, as sorted "key: value" lines.
#
# Usage: inspect-rootfs.sh <image>
#
# The output is compared with tests/expected/rootfs-facts.txt, so a new
# UniFi OS Server release that changes one of these facts is noticed before it
# is published. Version numbers are left out on purpose.

set -euo pipefail

if [ "$#" -ne 1 ]; then
    sed -n '2,9p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
fi

docker run --rm -i --network none --entrypoint /bin/sh "$1" -s <<'INSIDE' | LC_ALL=C sort
set -u

fact() {
    printf '%s: %s\n' "$1" "$2"
}

# joined: stdin lines as one space-separated line.
joined() {
    tr '\n' ' ' | sed 's/ $//'
}

unit_dirs='/etc/systemd/system /lib/systemd/system /usr/lib/systemd/system'

# The vendor entrypoint is run by this image's entrypoint, so a change to it
# must be looked at.
if [ -f /root/uos-entrypoint.sh ]; then
    fact vendor-entrypoint.sha256 "$(sha256sum </root/uos-entrypoint.sh | cut -d' ' -f1)"
    fact vendor-entrypoint.variables "$(grep -o '\$[A-Z_][A-Z0-9_]*' /root/uos-entrypoint.sh | sort -u | joined)"
else
    fact vendor-entrypoint.sha256 absent
fi

fact systemd.default-target "$(readlink /etc/systemd/system/default.target 2>/dev/null || echo absent)"
for wants in basic.target.wants multi-user.target.wants sockets.target.wants sysinit.target.wants sysready.target.wants timers.target.wants; do
    # shellcheck disable=SC2012 # unit names hold no unusual characters
    fact "systemd.enabled.$wants" "$(ls "/etc/systemd/system/$wants" 2>/dev/null | sort | joined)"
done
# shellcheck disable=SC2086
fact systemd.units.database-or-update "$(find $unit_dirs -maxdepth 1 \( -name '*.service' -o -name '*.timer' -o -name '*.path' \) 2>/dev/null \
    | sed 's,.*/,,' | grep -Ei 'mongo|postgres|update|upgrade|firmware|dpkg' | sort -u | joined)"
# shellcheck disable=SC2086
fact systemd.masked "$(find $unit_dirs -maxdepth 1 -lname /dev/null 2>/dev/null | sed 's,.*/,,' | sort -u | joined)"

# Settings of the enabled services that decide where they may write.
for link in /etc/systemd/system/multi-user.target.wants/*.service; do
    unit="$(basename "$link")"
    files=''
    main=''
    for dir in $unit_dirs; do
        if [ -f "$dir/$unit" ] && [ -z "$main" ]; then
            main="$dir/$unit"
        fi
        for dropin in "$dir/$unit.d"/*.conf; do
            if [ -f "$dropin" ]; then
                files="$files $dropin"
            fi
        done
    done
    files="$main$files"
    if [ -z "$files" ]; then
        fact "unit.$unit" 'no unit file'
        continue
    fi
    # shellcheck disable=SC2086
    fact "unit.$unit" "$(grep -hE '^(User|Group|ProtectSystem|ProtectHome|ReadWritePaths|ReadOnlyPaths|PrivateTmp|PrivateUsers|PrivateDevices|StateDirectory|RuntimeDirectory|LogsDirectory|EnvironmentFile|Type)=' $files 2>/dev/null | sed 's/[[:space:]]*$//' | sort -u | tr '\n' ';' | sed 's/;$//')"
done

# Directories that hold state at run time, as the image ships them.
for path in /data /persistent /srv /var/lib/unifi /var/lib/mongodb /var/lib/postgresql /etc/rabbitmq/ssl /var/log /var/lib/uosserver /var/opt/unifi /config; do
    if [ -L "$path" ]; then
        fact "path.$path" "symlink to $(readlink "$path")"
    elif [ -d "$path" ]; then
        fact "path.$path" "directory $(stat -c '%u:%g %a' "$path") entries=$(find "$path" -mindepth 1 | wc -l) listing=$(find "$path" -mindepth 1 -printf '%P %y %U:%G %m\n' | sort | sha256sum | cut -c1-16)"
    elif [ -e "$path" ]; then
        fact "path.$path" 'not a directory'
    else
        fact "path.$path" absent
    fi
done
# Where the Network application keeps its data.
fact link./usr/lib/unifi/data "$(readlink /usr/lib/unifi/data 2>/dev/null || echo 'not a link')"
fact path./data.children "$(find /data -mindepth 1 -maxdepth 1 -printf '%f(%U:%G)\n' 2>/dev/null | sort | joined)"
fact path./var/log.children "$(find /var/log -mindepth 1 -maxdepth 1 -type d -printf '%f(%U:%G,%m)\n' 2>/dev/null | sort | joined)"

for file in /var/lib/unifi/system.properties /etc/default/unifi /etc/mongodb.conf /etc/default/mongodb /var/lib/unifi/env-overrides; do
    if [ -f "$file" ]; then
        fact "file.$file" "present $(stat -c '%u:%g %a' "$file")"
    else
        fact "file.$file" absent
    fi
done
fact file./etc/default/unifi.settings "$(grep -E '^[A-Z_]+=' /etc/default/unifi 2>/dev/null | grep -Ev 'JVM_OPTS' | sort | joined)"
fact file./etc/mongodb.conf.settings "$(grep -E '^[a-z_]+ *=' /etc/mongodb.conf 2>/dev/null | tr -d ' ' | sort | joined)"

# Identity that must not be shared between installations.
if [ -s /etc/machine-id ]; then
    fact identity.machine-id "present, $(wc -c </etc/machine-id | tr -d ' ') bytes"
elif [ -e /etc/machine-id ]; then
    fact identity.machine-id empty
else
    fact identity.machine-id absent
fi
fact identity.private-keys "$(find /etc/ssh /data /etc/rabbitmq /etc/ssl/private /persistent /srv -type f \( -name '*key*' -o -name '*.pem' \) ! -name '*.pub' 2>/dev/null | sort | joined)"
for file in /usr/lib/platform /usr/lib/version /usr/lib/product_name /usr/lib/app_model /data/uos_uuid; do
    if [ -e "$file" ]; then
        fact "identity.$file" present
    else
        fact "identity.$file" absent
    fi
done

for user in unifi unifi-core mongodb postgres rabbitmq nginx; do
    fact "user.$user" "$(getent passwd "$user" | cut -d: -f3,4 || true)"
done

fact time./etc/timezone "$(cat /etc/timezone 2>/dev/null || echo absent)"
fact time./etc/localtime "$(readlink /etc/localtime 2>/dev/null || { [ -e /etc/localtime ] && echo 'regular file' || echo absent; })"
fact time.zoneinfo-utc "$([ -e /usr/share/zoneinfo/UTC ] && echo present || echo absent)"

for tool in awk curl flock getcap ip jq openssl python3 sed ss wget; do
    fact "tool.$tool" "$(command -v "$tool" >/dev/null 2>&1 && echo present || echo absent)"
done
# What the vendor's own launcher mounts and publishes. A new entry here means a
# new directory to persist or a new port to document.
for list in mounts portmap; do
    if [ -f "/usr/local/share/uos/vendor/$list.json" ]; then
        fact "vendor.$list" "$(jq -c -S . "/usr/local/share/uos/vendor/$list.json")"
    else
        fact "vendor.$list" absent
    fi
done
# Whether apt may do anything on its own beyond downloading.
fact apt.periodic "$(grep -h '^APT::Periodic' /etc/apt/apt.conf.d/* 2>/dev/null | sort | joined)"
fact os.release "$(. /etc/os-release && echo "$ID $VERSION_ID")"
fact os.merged-usr "$([ -L /bin ] && echo yes || echo no)"
INSIDE
