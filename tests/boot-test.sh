#!/usr/bin/env bash
# Starts the image under Docker and checks its behaviour.
#
# Usage: boot-test.sh <image> <case>...
#
# Cases: boot, preflight, badenv, persist, partial, badstore, mounts, identity,
# postgres_external, stop, upgrade. The upgrade case needs OLD_IMAGE, an image of
# an earlier release.
# Every container a case starts is removed again, with its anonymous volumes,
# when the case ends, so that no more than one case's containers run at a time.

set -euo pipefail

if [ "$#" -lt 2 ]; then
    sed -n '2,8p' "$0" | sed 's/^# \{0,1\}//' >&2
    exit 2
fi
image="$1"
shift

# The run flags the documentation gives.
RUN_FLAGS=(
    --cgroupns=host
    -v /sys/fs/cgroup:/sys/fs/cgroup:rw
    --cap-add NET_RAW --cap-add NET_ADMIN
    --tmpfs /run:exec --tmpfs /run/lock --tmpfs /tmp:exec
    --tmpfs /var/opt/unifi/tmp:size=64m
    --stop-timeout 120
    --ulimit nofile=65536:65536
)
readonly READY_TIMEOUT="${READY_TIMEOUT:-600}"
# After this many seconds a unit that has failed ends the wait early.
readonly FAILED_UNIT_GRACE=150
readonly SYSTEM_IP=192.0.2.10
readonly START_MARKER='[uos-init] starting UniFi OS Server'

as_root=()
if [ "$(id -u)" -ne 0 ]; then
    as_root=(sudo)
fi

repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
prefix="uos-test-$$"
compose_projects=()
started=()
failures=0

# remove_started: removes the containers started so far.
remove_started() {
    local id
    for id in "${started[@]}"; do
        docker rm -fv "$id" >/dev/null 2>&1 || true
    done
    started=()
}

# shellcheck disable=SC2317,SC2329 # called by the EXIT trap
cleanup() {
    local id
    remove_started
    for id in "${compose_projects[@]}"; do
        docker network rm "${id}_default" >/dev/null 2>&1 || true
    done
    "${as_root[@]}" rm -rf "$work"
}
trap cleanup EXIT

pass() {
    printf 'ok   %s\n' "$1"
}

fail() {
    printf 'FAIL %s\n' "$1"
    shift
    if [ "$#" -gt 0 ]; then
        printf '     %s\n' "$@"
    fi
    failures=$((failures + 1))
}

# check <name> <command...>: passes when the command succeeds.
check() {
    local name="$1"
    shift
    if "$@" >/dev/null 2>&1; then
        pass "$name"
    else
        fail "$name" "command failed: $*"
    fi
}

group() {
    printf '::group::%s\n' "$1"
    shift
    "$@" 2>&1 || true
    printf '::endgroup::\n'
}

new_config() {
    mktemp -d "$work/config.XXXXXX"
}

# snapshot_config <dir>: a listing that changes when anything in it changes.
# The lock file is left out: taking the lock is allowed to create it.
snapshot_config() {
    "${as_root[@]}" find "$1" -mindepth 1 ! -name .uos.lock -printf '%P %y %s %U:%G %m %T@\n' | LC_ALL=C sort
}

# start_uos <name> <config-dir> [docker run arguments]: starts a container in
# the background with the documented flags.
start_uos() {
    local name="$1" config="$2" id
    shift 2
    id="$(docker run -d --name "$name" "${RUN_FLAGS[@]}" -v "$config:/config" -e "UOS_SYSTEM_IP=$SYSTEM_IP" "$@" "${START_IMAGE:-$image}")"
    started+=("$id")
}

in_uos() {
    local name="$1"
    shift
    docker exec "$name" "$@"
}

# is_ready <name>: Docker reports the container healthy, which is the image's
# own health check, and systemd has finished starting.
is_ready() {
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = healthy ] \
        && [ "$(docker exec "$1" systemctl is-system-running 2>/dev/null)" = running ]
}

dump() {
    group "docker logs of $1 (last 150 lines)" sh -c "docker logs '$1' 2>&1 | tail -n 150"
    group "failed units of $1" docker exec "$1" systemctl --failed --no-pager
    group "system state of $1" docker exec "$1" systemctl is-system-running
    group "health check of $1" docker exec "$1" /usr/local/bin/uos-healthcheck
    group "journal warnings of $1" docker exec "$1" journalctl -b --no-pager -p warning -n 150
}

# wait_ready <name> <seconds>: waits until the system is running and the API
# answers. Prints the time it took.
wait_ready() {
    local name="$1" limit="$2" begin now
    begin="$(date +%s)"
    while :; do
        now="$(date +%s)"
        if is_ready "$name"; then
            printf 'ready after %s seconds\n' "$((now - begin))"
            return 0
        fi
        if [ "$(docker inspect -f '{{.State.Running}}' "$name" 2>/dev/null)" != 'true' ]; then
            printf 'the container stopped before it was ready\n'
            break
        fi
        if [ "$((now - begin))" -ge "$limit" ]; then
            printf 'not ready after %s seconds\n' "$limit"
            break
        fi
        if [ "$((now - begin))" -ge "$FAILED_UNIT_GRACE" ] \
            && [ -n "$(docker exec "$name" systemctl --failed --no-legend --plain 2>/dev/null)" ]; then
            printf 'a unit has failed after %s seconds\n' "$((now - begin))"
            break
        fi
        sleep 5
    done
    dump "$name"
    return 1
}

# expect_exit1 <name> <message fragment> <config-dir> [docker run arguments]:
# runs a container in the foreground that must refuse to start: exit status 1
# within 30 seconds, the message on its output, systemd never started and the
# configuration folder unchanged. The caller gives every run flag.
expect_exit1() {
    local label="$1" fragment="$2" config="$3" name status=0 begin elapsed before output
    shift 3
    name="$prefix-refuse-$RANDOM"
    before="$(snapshot_config "$config")"
    begin="$(date +%s)"
    output="$(timeout 90 docker run --name "$name" "$@" "$image" 2>&1)" || status=$?
    elapsed="$(($(date +%s) - begin))"
    started+=("$name")

    if [ "$status" -eq 1 ]; then pass "$label: exits with status 1"; else fail "$label: exits with status 1" "status $status" "$output"; fi
    if [ "$elapsed" -le 30 ]; then pass "$label: exits within 30 seconds"; else fail "$label: exits within 30 seconds" "took $elapsed seconds"; fi
    case "$output" in
        *"$fragment"*) pass "$label: names the problem" ;;
        *) fail "$label: names the problem" "expected: $fragment" "output: $output" ;;
    esac
    case "$output" in
        *"$START_MARKER"*) fail "$label: does not start systemd" "$output" ;;
        *) pass "$label: does not start systemd" ;;
    esac
    if [ "${EXPECT_UNCHANGED:-true}" != 'true' ]; then
        :
    elif [ "$before" = "$(snapshot_config "$config")" ]; then
        pass "$label: leaves /config unchanged"
    else
        fail "$label: leaves /config unchanged" "$(snapshot_config "$config")"
    fi
    docker rm -fv "$name" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------

# uses_mongodb_unit <name>: true when the Network application in the
# container keeps its data in the bundled MongoDB. An image without that
# function, such as the earlier image of the upgrade case, counts as one that
# does.
uses_mongodb_unit() {
    docker exec "$1" bash -c '. /usr/local/lib/uos/network.sh; if declare -F network_uses_mongodb_unit >/dev/null; then network_uses_mongodb_unit; fi'
}

# network_database_connected <name>: the Network application says it reaches
# its database.
network_database_connected() {
    docker exec "$1" curl -sS -m 10 http://127.0.0.1:8081/status | grep -Fq '"db_connected":true'
}

# core_units_active <label> <name>: every unit of the image's list is active,
# except the bundled MongoDB when the Network application does not use it.
core_units_active() {
    local unit
    while read -r unit; do
        case "$unit" in '' | '#'*) continue ;; esac
        if [ "$unit" = unifi-mongodb.service ] && ! uses_mongodb_unit "$2"; then
            echo "note: $unit is not used by this version of the Network application"
            continue
        fi
        check "$1: $unit is active" docker exec "$2" systemctl is-active --quiet "$unit"
    done < <(docker exec "$2" cat /usr/local/lib/uos/core-units)
}

case_boot() {
    local name="$prefix-boot" config pid uuid sockets unit
    config="$(new_config)"
    start_uos "$name" "$config"
    if ! wait_ready "$name" "$READY_TIMEOUT"; then
        fail 'boot: the system becomes ready'
        return 0
    fi
    pass 'boot: the system becomes ready'

    group 'memory and processes' docker stats --no-stream "$name"
    pid="$(docker inspect -f '{{.State.Pid}}' "$name")"
    sockets="$("${as_root[@]}" nsenter -t "$pid" -n ss -H -lntup 2>&1 || true)"
    group 'listening sockets' printf '%s\n' "$sockets"
    group 'running services' docker exec "$name" systemctl list-units --type=service --state=running --no-pager --plain --no-legend
    group 'failed units' docker exec "$name" systemctl --failed --no-pager
    group 'init log' sh -c "docker logs '$name' 2>&1 | grep -F '[uos-init]'"
    group 'paths written at run time, by directory' sh -c "docker diff '$name' | awk '{print \$2}' | cut -d/ -f1-4 | sort | uniq -c | sort -rn | head -n 80"
    group '/config after first start' "${as_root[@]}" find "$config" -maxdepth 2 -printf '%P %y %U:%G %m\n'

    check 'boot: no unit has failed' sh -c "[ -z \"\$(docker exec '$name' systemctl --failed --no-legend --plain)\" ]"
    core_units_active boot "$name"

    if uses_mongodb_unit "$name"; then
        check 'boot: the bundled MongoDB runs without any setting' docker exec "$name" pgrep -x mongod
        check 'boot: the log says the bundled MongoDB is used' sh -c "docker logs '$name' 2>&1 | grep -Fq '[uos-init] 60-postgresql: using the bundled MongoDB'"
    else
        check 'boot: the log says the bundled PostgreSQL is used' sh -c "docker logs '$name' 2>&1 | grep -Fq '[uos-init] 60-postgresql: the Network application keeps its data in the bundled PostgreSQL'"
    fi
    check 'boot: the Network application reaches its database' network_database_connected "$name"
    check 'boot: no setting of an external PostgreSQL is written' sh -c "! docker exec '$name' sh -c 'ls /run/uos/external-postgresql* /run/systemd/system/unifi.service.d/10-uos-external-postgresql.conf' 2>/dev/null | grep -q ."
    check 'boot: host.docker.internal means this container' sh -c "docker exec '$name' getent hosts host.docker.internal | grep -Eq '^127\.0\.0\.1[[:space:]]'"
    check 'boot: UniFi OS reaches its discovery helper under that name' sh -c "docker exec '$name' curl -fsS -m 10 http://host.docker.internal:11002/interfaces | grep -Fq '\"lo\"'"
    check 'boot: UniFi OS reports no failed request to the discovery helper' sh -c "! docker exec '$name' grep -Fq 'Failed to fetch network interfaces from discovery agent' /data/unifi-core/logs/system.log"
    check 'boot: system_ip is set from UOS_SYSTEM_IP' sh -c "docker exec '$name' grep -Fqx 'system_ip=$SYSTEM_IP' /usr/lib/unifi/data/system.properties"

    local port
    for port in 'tcp 443' 'tcp 8080' 'udp 3478' 'udp 10001' 'udp 10003'; do
        if printf '%s\n' "$sockets" | awk -v proto="${port% *}" -v port="${port#* }" '$1 == proto && $5 ~ (":" port "$") { found = 1 } END { exit !found }'; then
            pass "boot: something listens on $port"
        else
            fail "boot: something listens on $port"
        fi
    done

    uuid="$(in_uos "$name" cat /data/uos_uuid | tr -d '[:space:]')"
    if [[ "$uuid" =~ ^[0-9a-f]{8}-[0-9a-f]{4}-5[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$ ]]; then
        pass 'boot: the instance UUID has version digit 5'
    else
        fail 'boot: the instance UUID has version digit 5'
    fi
    check 'boot: the API reports the same UUID' sh -c "docker exec '$name' curl -ksS https://localhost/api/system | grep -Fq '\"uuid\":\"$uuid\"'"
    check 'boot: the API reports the image version' sh -c "v=\$(docker exec '$name' sed -n 's/^UOS_VERSION=//p' /build_version); docker exec '$name' curl -ksS https://localhost/api/system | grep -Fq \"\\\"firmwareVersion\\\":\\\"\$v\\\"\""
    if docker logs "$name" 2>&1 | grep -Fq "$uuid"; then
        fail 'boot: the instance UUID is not printed in the log'
    else
        pass 'boot: the instance UUID is not printed in the log'
    fi
    check 'boot: Docker reports the container healthy' test "$(docker inspect -f '{{.State.Health.Status}}' "$name")" = healthy
    check 'boot: journal lines in the container log start with a timestamp' sh -c "docker logs '$name' 2>&1 | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:+-]+ '"
    check 'boot: the journal reaches the container log, with nginx' sh -c "docker logs '$name' 2>&1 | grep -E 'systemd\[1\]: Start(ed|ing) nginx' | grep -q ."
    ! uses_mongodb_unit "$name" || check 'boot: the journal in the container log has the MongoDB unit' sh -c "docker logs '$name' 2>&1 | grep -Eq 'object/document-oriented database|UniFi MongoDB'"
    check 'boot: the journal in the container log has the Network application' sh -c "docker logs '$name' 2>&1 | grep -Eq ' unifi\[[0-9]+\]: '"
    check 'boot: the journal is kept in memory, not in /config' sh -c "[ -z \"\$(${as_root[*]} find '$config/log/journal' -type f 2>/dev/null)\" ]"
    # /config belongs to the user who runs the tests, as it belongs to an
    # unprivileged user on most hosts. systemd-tmpfiles then refuses to follow
    # the link from /var/log into it.
    check 'boot: /config belongs to another user than root' sh -c "[ \"\$(stat -c %u '$config')\" != 0 ]"
    check 'boot: systemd-tmpfiles meets no link into /config' sh -c "! docker exec '$name' journalctl -b --no-pager | grep -Fq 'unsafe path transition'"
    check 'boot: no service was refused its limit of open files' sh -c "! docker exec '$name' journalctl -b --no-pager | grep -Fq 'Failed to set fd limit'"
    # Not every release ships these generators.
    local generator
    for generator in systemd-cryptsetup-generator systemd-veritysetup-generator; do
        if docker exec "$name" test -e "/usr/lib/systemd/system-generators/$generator" || docker exec "$name" test -e "/lib/systemd/system-generators/$generator"; then
            check "boot: $generator is masked" test "$(docker exec "$name" readlink "/etc/systemd/system-generators/$generator")" = /dev/null
        else
            echo "note: this release does not ship $generator"
        fi
    done
    # shellcheck disable=SC2016 # evaluated inside the container
    check 'boot: the directories systemd-tmpfiles would create in the state directories exist' docker exec "$name" sh -c 'while read -r path _; do case "$path" in ""|"#"*) continue ;; esac; [ -d "$path" ] || exit 1; done </usr/local/share/uos/state-dirs'
    check 'boot: the preflight line is in the log' sh -c "docker logs '$name' 2>&1 | grep -Fq '[uos-init] 10-preflight: environment and runtime checks passed'"
    check 'boot: the lock file exists' test -e "$config/.uos.lock"

    group 'timers' docker exec "$name" systemctl list-timers --all --no-pager
    # shellcheck disable=SC2016 # evaluated inside the container
    group 'apt configuration written at run time' docker exec "$name" sh -c 'ls -la /etc/apt/apt.conf.d; for f in /etc/apt/apt.conf.d/*; do echo "== $f"; cat "$f"; done; dpkg -l unattended-upgrades 2>&1 | tail -n 2; ls -la /persistent /persistent/.config /boot 2>&1'
    group 'update-related units' docker exec "$name" sh -c 'systemctl list-units --all --no-pager --plain --no-legend | grep -Ei "update|upgrade|dpkg|apt" || true'
    group 'connections to the MongoDB ports' sh -c "${as_root[*]} nsenter -t '$pid' -n ss -H -tnp | grep -E ':(27017|27117) ' | awk '{print \$4, \$5, \$6}' | sort | uniq -c"

    # Root on the host holds descriptors in transit between sockets, as a busy
    # host does. With the vendor's limit of open files nginx then cannot hand
    # its channels to its workers and logs an alert for each attempt.
    check 'boot: nginx has the raised limit of open files' sh -c "docker exec '$name' sh -c 'grep -i \"open files\" /proc/\$(cat /run/nginx.pid)/limits' | grep -Eq '[[:space:]]65536[[:space:]]+65536[[:space:]]'"
    cat >"$work/hold-descriptors.py" <<'EOF'
import resource
import socket
import time

resource.setrlimit(resource.RLIMIT_NOFILE, (200000, 200000))
left, right = socket.socketpair()
null = open('/dev/null')
for _ in range(30):
    socket.send_fds(left, [b'x'], [null.fileno()] * 100)
print('holding 3000 descriptors in transit', flush=True)
time.sleep(40)
EOF
    "${as_root[@]}" python3 "$work/hold-descriptors.py" >"$work/hold.out" 2>&1 &
    local holder=$!
    sleep 5
    check 'boot: root on the host holds descriptors in transit' grep -Fq 'holding 3000' "$work/hold.out"
    docker exec "$name" nginx -s reload
    sleep 5
    group 'nginx alerts' docker exec "$name" sh -c 'grep -c "sendmsg() failed" /var/log/nginx/error.log || true'
    check 'boot: nginx hands its channels to the workers on a busy host' sh -c "! docker exec '$name' grep -Fq 'sendmsg() failed' /var/log/nginx/error.log"
    wait "$holder" || true
    check 'boot: the web interface answers after the reload' sh -c "docker exec '$name' curl -ksS -o /dev/null -w '%{http_code}' https://localhost/api/system | grep -Fqx 200"

    # Listening sockets must not lie in /config, where some filesystems lose
    # them while the service still runs.
    check 'boot: the socket directory of the web interface is inside the container' sh -c "docker exec '$name' readlink /config/data/unifi-core/config/http | grep -q '^/run/uos/runtime/'"
    check 'boot: the run directory of the Network application is inside the container' sh -c "docker exec '$name' readlink /config/data/unifi/run | grep -q '^/run/uos/runtime/'"
    check 'boot: UniFi OS listens on its socket there' sh -c "docker exec '$name' test -S /run/uos/runtime/data_unifi-core_config_http/uos-http.sock"
    group 'sockets in the state of the web interface and the Network application' docker exec "$name" find /config/data/unifi-core /config/data/unifi -type s
    check 'boot: no socket of the web interface or the Network application lies in /config' sh -c "test -z \"\$(docker exec '$name' find /config/data/unifi-core /config/data/unifi -type s)\""

    # ucs-agent ends by itself about 20 minutes after start. The container
    # must stay healthy without it.
    docker exec "$name" systemctl stop ucs-agent.service
    check 'boot: the health check passes after ucs-agent has ended' sh -c "docker exec '$name' /usr/local/bin/uos-healthcheck | grep -Fqx healthy"

    # A second container on the same folder must refuse to start while this
    # one runs. The running container keeps writing its state, so the folder
    # is not compared.
    EXPECT_UNCHANGED=false expect_exit1 'second container on the same /config' 'one appdata folder serves one container' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config"
}

# state_paths <name>: the "store path" lines of the image's list.
state_paths() {
    docker exec "$1" grep -Ev '^[[:space:]]*(#|$)' /usr/local/lib/uos/state-paths
}

# put_markers <name>, has_markers <name>: a file in every state directory, a
# document in the bundled MongoDB when the Network application uses it and the
# image has a shell for it, and a database in the PostgreSQL cluster of the
# applications when the image has that cluster.
put_markers() {
    local path
    while read -r _ path; do
        docker exec "$1" sh -c "echo marker > '$path/.uos-boot-test'"
    done < <(state_paths "$1")
    docker exec "$1" sh -c 'command -v mongo >/dev/null 2>&1 && mongo --quiet --port 27117 --eval "db.getSiblingDB(\"uos_boot_test\").marker.insert({_id: 1, value: \"kept\"})"' || true
    docker exec "$1" sh -c 'pg_lsclusters -h 2>/dev/null | grep -q " apps " && runuser -u postgres -- psql -p 5434 -qc "create database uos_boot_test" && echo marker > /data/.uos-boot-test-postgres' || true
}

has_markers() {
    local path missing=0
    while read -r _ path; do
        docker exec "$1" test -f "$path/.uos-boot-test" || { echo "no marker in $path"; missing=1; }
    done < <(state_paths "$1")
    if ! uses_mongodb_unit "$1"; then
        echo 'note: the Network application does not use the bundled MongoDB; the document check is skipped'
    elif docker exec "$1" sh -c 'command -v mongo >/dev/null 2>&1'; then
        docker exec "$1" mongo --quiet --port 27117 --eval 'print(db.getSiblingDB("uos_boot_test").marker.findOne({_id: 1}).value)' | grep -Fqx kept || { echo 'no marker document in MongoDB'; missing=1; }
    else
        echo 'note: the image has no mongo shell; the document check is skipped'
    fi
    if docker exec "$1" test -f /data/.uos-boot-test-postgres; then
        docker exec "$1" runuser -u postgres -- psql -p 5434 -Atc "select 1 from pg_database where datname = 'uos_boot_test'" | grep -Fqx 1 || { echo 'no marker database in PostgreSQL'; missing=1; }
    fi
    return "$missing"
}

# all_linked <name>: every state path is a link into /config or a mount.
all_linked() {
    local store path bad=0
    while read -r store path; do
        if [ "$(docker exec "$1" readlink "$path" 2>/dev/null)" != "/config/$store" ]; then
            echo "$path is not a link to /config/$store"
            bad=1
        fi
    done < <(state_paths "$1")
    return "$bad"
}

uuid_of() {
    docker exec "$1" cat /data/uos_uuid | tr -d '[:space:]'
}

# network_uuid_of <name>: the identifier the Network application gives itself
# on its first start and keeps in its data.
network_uuid_of() {
    docker exec "$1" sed -n 's/^uuid=//p' /usr/lib/unifi/data/system.properties | tr -d '[:space:]'
}

case_persist() {
    local name="$prefix-persist" config uuid id since
    config="$(new_config)"
    start_uos "$name" "$config"
    if ! wait_ready "$name" "$READY_TIMEOUT"; then
        fail 'persist: the first start becomes ready'
        return 0
    fi
    pass 'persist: the first start becomes ready'
    uuid="$(uuid_of "$name")"
    put_markers "$name"
    group 'init log of the first start' sh -c "docker logs '$name' 2>&1 | grep -F '[uos-init]'"
    group '/config after the first start' "${as_root[@]}" find "$config" -maxdepth 1 -printf '%P %y %U:%G %m\n'
    check 'persist: every state path is a link into /config' all_linked "$name"
    all_linked "$name" || true
    check 'persist: a private /config was made searchable, and the log says so' sh -c "docker logs '$name' 2>&1 | grep -Fq 'made /config searchable for the service users'"
    check 'persist: the private /config is not made listable' test "$(stat -c '%a' "$config")" = 701
    check 'persist: the RabbitMQ certificates are in their store' "${as_root[@]}" test -f "$config/rabbitmq-ssl/01.pem"
    local root_cert
    root_cert="$("${as_root[@]}" sha256sum "$config/rabbitmq-ssl/root.cert" | cut -d' ' -f1)"
    check 'persist: no nested store directory exists' sh -c "! ${as_root[*]} test -e '$config/data/data'"
    check 'persist: no unfinished copy is left' sh -c "[ -z \"\$(${as_root[*]} find '$config' -maxdepth 1 -name '*.partial')\" ]"

    # Plain restart of the same container, with a file in the place where
    # UniFi OS downloads an installer for itself.
    docker exec "$name" sh -c 'mkdir -p /data/unifi-core/firmware && head -c 1048576 /dev/zero >/data/unifi-core/firmware/fwupdate.bin'
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    docker restart "$name" >/dev/null
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'persist: ready after docker restart'; else fail 'persist: ready after docker restart'; return 0; fi
    group 'init log of the restart' sh -c "docker logs --since '$since' '$name' 2>&1 | grep -F '[uos-init]'"
    check 'persist: the UUID survives a restart' test "$(uuid_of "$name")" = "$uuid"
    check 'persist: the markers survive a restart' has_markers "$name"
    has_markers "$name" || true
    check 'persist: the restart finds the links in place' sh -c "docker logs --since '$since' '$name' 2>&1 | grep -Fq '/data already points to /config/data'"
    check 'persist: the restart removes a downloaded installer' sh -c "docker logs --since '$since' '$name' 2>&1 | grep -Fq '24-installer-download: removed /data/unifi-core/firmware/fwupdate.bin (1 MB)'"
    check 'persist: the restart copies nothing and changes no owner' sh -c "! docker logs --since '$since' '$name' 2>&1 | grep -F '[uos-init] 20-persistence' | grep -Eq 'created|filled|chown|replaced|added'"

    # A new container on the same folder.
    docker stop "$name" >/dev/null
    docker rm -fv "$name" >/dev/null
    name="$prefix-persist-2"
    start_uos "$name" "$config"
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'persist: a new container on the same /config becomes ready'; else fail 'persist: a new container on the same /config becomes ready'; return 0; fi
    group 'init log of the new container' sh -c "docker logs '$name' 2>&1 | grep -F '[uos-init]'"
    check 'persist: the UUID survives a new container' test "$(uuid_of "$name")" = "$uuid"
    check 'persist: the markers survive a new container' has_markers "$name"
    has_markers "$name" || true
    check 'persist: every state path is a link in the new container' all_linked "$name"
    check 'persist: the RabbitMQ root certificate is the same in the new container' test "$(docker exec "$name" sha256sum /etc/rabbitmq/ssl/root.cert | cut -d' ' -f1)" = "$root_cert"
    check 'persist: the new container uses the existing stores' sh -c "docker logs '$name' 2>&1 | grep -Fq '/var/lib/mongodb uses the existing /config/mongodb'"
    check 'persist: no unit has failed in the new container' sh -c "[ -z \"\$(docker exec '$name' systemctl --failed --no-legend --plain)\" ]"
}

case_partial() {
    local name="$prefix-partial" config
    config="$(new_config)"
    mkdir -p "$config/data.partial/leftover"
    start_uos "$name" "$config"
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'partial: becomes ready after an interrupted first start'; else fail 'partial: becomes ready after an interrupted first start'; return 0; fi
    check 'partial: no unfinished copy remains' sh -c "[ -z \"\$(${as_root[*]} find '$config' -maxdepth 1 -name '*.partial')\" ]"
    check 'partial: the leftover content is not used' sh -c "! ${as_root[*]} test -e '$config/data/leftover'"
    check 'partial: the log says the leftover was removed' sh -c "docker logs '$name' 2>&1 | grep -Fq 'removed the unfinished copy /config/data.partial'"
}

case_badstore() {
    local config outside
    config="$(new_config)"
    outside="$(mktemp -d "$work/outside.XXXXXX")"
    echo keep >"$outside/file"
    ln -s /tmp "$config/srv"
    expect_exit1 'store that is a symbolic link' '/config/srv is a symbolic link' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config"
}

case_mounts() {
    local name="$prefix-mounts" config previous empty uuid before
    config="$(new_config)"
    start_uos "$name-seed" "$config"
    if ! wait_ready "$name-seed" "$READY_TIMEOUT"; then
        fail 'mounts: the run that provides previous data becomes ready'
        return 0
    fi
    uuid="$(uuid_of "$name-seed")"
    docker stop "$name-seed" >/dev/null
    docker rm -fv "$name-seed" >/dev/null
    previous="$work/previous-data"
    "${as_root[@]}" cp -a "$config/data" "$previous"
    before="$("${as_root[@]}" find "$previous" -maxdepth 1 -printf '%P %y %U:%G %m\n' | LC_ALL=C sort)"

    config="$(new_config)"
    empty="$(mktemp -d "$work/empty.XXXXXX")"
    start_uos "$name" "$config" -v "$empty:/var/lib/mongodb" -v "$previous:/data"
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'mounts: becomes ready with per-path mounts'; else fail 'mounts: becomes ready with per-path mounts'; return 0; fi
    group 'init log with per-path mounts' sh -c "docker logs '$name' 2>&1 | grep -F '[uos-init]'"
    check 'mounts: the empty mount is filled' sh -c "docker logs '$name' 2>&1 | grep -Fq '/var/lib/mongodb is an empty mount; filled it'"
    check 'mounts: the mount with content is left alone' sh -c "docker logs '$name' 2>&1 | grep -Fq '/data is a mount with content; left as it is'"
    check 'mounts: /config has no store for mounted paths' sh -c "! ${as_root[*]} test -e '$config/mongodb' && ! ${as_root[*]} test -e '$config/data'"
    check 'mounts: the UUID is the one from the previous data' test "$(uuid_of "$name")" = "$uuid"
    check 'mounts: mounted paths are not links' sh -c "! docker exec '$name' test -L /data && ! docker exec '$name' test -L /var/lib/mongodb"
    check 'mounts: the empty mount got the owner of the MongoDB user' test "$(docker exec "$name" stat -c '%U' /var/lib/mongodb)" = mongodb
    check 'mounts: the top level of the mounted data kept its owners' test "$("${as_root[@]}" find "$previous" -maxdepth 1 -printf '%P %y %U:%G %m\n' | LC_ALL=C sort)" = "$before"
}

case_preflight() {
    local config
    config="$(new_config)"
    expect_exit1 'without the cgroup flags' '/sys/fs/cgroup' "$config" \
        --cap-add NET_RAW --cap-add NET_ADMIN --tmpfs /run:exec --tmpfs /run/lock --tmpfs /tmp:exec -v "$config:/config"
    expect_exit1 'read-only /config' '/config is not writable' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config:ro"
    expect_exit1 'without NET_ADMIN' '--cap-add NET_ADMIN' "$config" \
        --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --cap-add NET_RAW \
        --tmpfs /run:exec --tmpfs /run/lock --tmpfs /tmp:exec -v "$config:/config"
    expect_exit1 'without the tmpfs flags' '--tmpfs /run:exec' "$config" \
        --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --cap-add NET_RAW --cap-add NET_ADMIN -v "$config:/config"
    expect_exit1 'tmpfs without exec' 'use --tmpfs /tmp:exec' "$config" \
        --cgroupns=host -v /sys/fs/cgroup:/sys/fs/cgroup:rw --cap-add NET_RAW --cap-add NET_ADMIN \
        --tmpfs /run:exec --tmpfs /run/lock --tmpfs /tmp -v "$config:/config"
}

case_badenv() {
    local config
    config="$(new_config)"
    expect_exit1 'UOS_SYSTEM_IP with a shell command' 'UOS_SYSTEM_IP must be' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'UOS_SYSTEM_IP=1.2.3.4; rm -rf /'
    expect_exit1 'UOS_UUID that is not a UUID' 'UOS_UUID must be' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'UOS_UUID=not-a-uuid'
    expect_exit1 'POSTGRES_PORT that is not a number' 'POSTGRES_PORT must be' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'POSTGRES_HOST=db.example' -e 'POSTGRES_USER=unifi' -e 'POSTGRES_PASS=x' -e 'POSTGRES_PORT=abc'
    expect_exit1 'TZ that is not a zone' 'TZ does not name a time zone' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'TZ=Not/AZone'
    expect_exit1 'POSTGRES_HOST without a user' 'POSTGRES_USER is required with POSTGRES_HOST' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'POSTGRES_HOST=db.example' -e 'POSTGRES_PASS=x'
    expect_exit1 'POSTGRES_HOST without a password' 'POSTGRES_HOST needs a password' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'POSTGRES_HOST=db.example' -e 'POSTGRES_USER=unifi'
    expect_exit1 'a password given both ways' 'set POSTGRES_PASS or FILE__POSTGRES_PASS, not both' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'POSTGRES_HOST=db.example' -e 'POSTGRES_USER=unifi' -e 'POSTGRES_PASS=x' -e 'FILE__POSTGRES_PASS=/etc/hostname'
    expect_exit1 'POSTGRES_DBNAME with a space' 'POSTGRES_DBNAME may hold' "$config" \
        "${RUN_FLAGS[@]}" -v "$config:/config" -e 'POSTGRES_HOST=db.example' -e 'POSTGRES_USER=unifi' -e 'POSTGRES_PASS=x' -e 'POSTGRES_DBNAME=unifi network'
    if [ -z "$(snapshot_config "$config")" ]; then
        pass 'badenv: /config is still empty'
    else
        fail 'badenv: /config is still empty' "$(snapshot_config "$config")"
    fi
}

case_identity() {
    local a="$prefix-id-a" b="$prefix-id-b" config_a config_b since
    local given='aaaaaaaa-bbbb-5ccc-8ddd-eeeeeeeeeeee' vendor_machine_id='180b4443dc634ac3b44f82765b154606'
    config_a="$(new_config)"
    config_b="$(new_config)"
    start_uos "$a" "$config_a" -e "UOS_UUID=${given^^}" -e TZ=America/Toronto
    start_uos "$b" "$config_b" --add-host host.docker.internal:192.0.2.1
    if wait_ready "$a" "$READY_TIMEOUT" && wait_ready "$b" "$READY_TIMEOUT"; then
        pass 'identity: two installations become ready'
    else
        fail 'identity: two installations become ready'
        return 0
    fi

    local uuid_a uuid_b machine_a machine_b key_a key_b
    uuid_a="$(uuid_of "$a")"
    uuid_b="$(uuid_of "$b")"
    machine_a="$(docker exec "$a" cat /etc/machine-id)"
    machine_b="$(docker exec "$b" cat /etc/machine-id)"
    key_a="$(docker exec "$a" sha256sum /etc/ssl/private/ssl-cert-snakeoil.key | cut -d' ' -f1)"
    key_b="$(docker exec "$b" sha256sum /etc/ssl/private/ssl-cert-snakeoil.key | cut -d' ' -f1)"

    check 'identity: UOS_UUID is used on first start, in lower case' test "$uuid_a" = "$given"
    check 'identity: the other installation has a different UUID' test "$uuid_b" != "$uuid_a"
    if [[ "$machine_a" =~ ^[0-9a-f]{32}$ && "$machine_b" =~ ^[0-9a-f]{32}$ ]]; then
        pass 'identity: machine ids are 32 hex digits'
    else
        fail 'identity: machine ids are 32 hex digits'
    fi
    check 'identity: the two machine ids differ' test "$machine_a" != "$machine_b"
    check 'identity: neither machine id is the one the vendor image ships' test "$machine_a" != "$vendor_machine_id" -a "$machine_b" != "$vendor_machine_id"
    check 'identity: the two default TLS keys differ' test "$key_a" != "$key_b"
    check 'identity: /config/identity is private to root' test "$("${as_root[@]}" stat -c '%u:%g %a' "$config_a/identity")" = '0:0 700'
    check 'identity: the given UUID is not printed in the log' sh -c "! docker logs '$a' 2>&1 | grep -Fqi '$given'"
    check 'identity: no unit has failed' sh -c "[ -z \"\$(docker exec '$a' systemctl --failed --no-legend --plain)\" ]"

    group 'time in both installations' sh -c "docker exec '$a' date; docker exec '$a' readlink /etc/localtime; docker exec '$b' date; docker exec '$b' readlink /etc/localtime"
    check 'identity: TZ sets the time zone' sh -c "docker exec '$a' date +%Z | grep -Eqx 'EST|EDT'"
    check 'identity: without TZ the zone is left to UniFi OS, and the log says so' sh -c "docker logs '$b' 2>&1 | grep -Fq 'TZ is not set; the time zone is left to UniFi OS'"
    check 'identity: a host.docker.internal given with --add-host is kept, with a warning' sh -c "docker logs '$b' 2>&1 | grep -Fq 'host.docker.internal points to 192.0.2.1'"
    check 'identity: D-Bus has the same machine id' test "$(docker exec "$a" cat /var/lib/dbus/machine-id)" = "$machine_a"

    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    docker restart "$a" >/dev/null
    if wait_ready "$a" "$READY_TIMEOUT"; then pass 'identity: ready after a restart'; else fail 'identity: ready after a restart'; return 0; fi
    check 'identity: UOS_UUID is ignored on a later start, with a log line' sh -c "docker logs --since '$since' '$a' 2>&1 | grep -Fq 'UOS_UUID is ignored because /data/uos_uuid already exists'"
    check 'identity: the UUID is unchanged after a restart' test "$(uuid_of "$a")" = "$uuid_a"
    check 'identity: the machine id is unchanged after a restart' test "$(docker exec "$a" cat /etc/machine-id)" = "$machine_a"
    check 'identity: the TLS key is unchanged after a restart' test "$(docker exec "$a" sha256sum /etc/ssl/private/ssl-cert-snakeoil.key | cut -d' ' -f1)" = "$key_a"
}

# has_word <word> <list>: the space-separated list holds the word.
has_word() {
    case " $2 " in *" $1 "*) return 0 ;; esac
    return 1
}

# external_sql <container> <database> <query>: the answer of the external
# server, asked as the role that owns it.
external_sql() {
    docker exec "$1" psql -U unifi -d "$2" -Atc "$3"
}

# bundled_databases <name>: how many databases of the Network application the
# cluster for applications inside the container holds.
bundled_databases() {
    docker exec "$1" runuser -u postgres -- psql -p 5434 -Atc "select count(*) from pg_database where datname in ('unifi-network', 'uos-boot-test')"
}

case_postgres_external() {
    local dir="$work/compose" name=unifi-os-server server=unifi-os-server-postgresql project="$prefix-postgres"
    local database=uos-boot-test role=network tables='' try begin elapsed status output since
    # shellcheck disable=SC2016 # the dollar sign is part of the password
    local password='p@ss "w'\''\ $x%{}#;'
    local compose=(docker compose -p "$project" -f compose.external-postgresql.yaml -f boot-test.yaml)
    mkdir -p "$dir/secrets" "$dir/config" "$dir/init"
    cp "$repo/compose.external-postgresql.yaml" "$dir/"
    printf '%s\n' 'owner-password-for-tests' >"$dir/secrets/postgres_password"
    printf '%s\r\n' "$password" >"$dir/secrets/network_password"
    # As the Compose file says: readable by the PostgreSQL user and by nobody else.
    "${as_root[@]}" chown 999:0 "$dir/secrets/postgres_password" "$dir/secrets/network_password"
    "${as_root[@]}" chmod 0400 "$dir/secrets/postgres_password" "$dir/secrets/network_password"
    # The Network application connects as a role that may log in and create
    # databases and nothing more, and its database does not exist yet.
    cat >"$dir/init/10-role.sh" <<'EOF'
psql -v ON_ERROR_STOP=1 -U "$POSTGRES_USER" -d postgres -v password="$(tr -d '\r\n' </run/secrets/network_password)" <<'SQL'
CREATE ROLE network LOGIN CREATEDB PASSWORD :'password';
SQL
EOF
    cat >"$dir/boot-test.yaml" <<EOF
services:
  unifi-os-server:
    environment:
      POSTGRES_USER: $role
      FILE__POSTGRES_PASS: /run/secrets/network_password
      POSTGRES_DBNAME: $database
    secrets:
      - network_password
  postgresql:
    secrets:
      - network_password
    volumes:
      - ./init:/docker-entrypoint-initdb.d:ro
secrets:
  network_password:
    file: ./secrets/network_password
EOF

    compose_projects+=("$project")
    started+=("$name" "$server")
    if ! (cd "$dir" && UOS_IMAGE="$image" UOS_SYSTEM_IP="$SYSTEM_IP" "${compose[@]}" up -d); then
        fail 'postgres_external: the Compose project starts'
        group 'PostgreSQL container log' docker logs "$server"
        return 0
    fi
    if wait_ready "$name" "$READY_TIMEOUT"; then
        pass 'postgres_external: becomes ready on the external PostgreSQL'
    else
        fail 'postgres_external: becomes ready on the external PostgreSQL'
        group 'PostgreSQL container log' sh -c "docker logs '$server' 2>&1 | tail -n 60"
        group 'Network application log' sh -c "docker exec '$name' tail -n 80 /data/unifi/logs/server.log"
        return 0
    fi
    group 'init log with an external PostgreSQL' sh -c "docker logs '$name' 2>&1 | grep -F '[uos-init]'"

    for try in 1 2 3 4 5 6 7 8 9 10 11 12; do
        tables="$(external_sql "$server" "$database" "select count(*) from information_schema.tables where table_schema = 'config'" 2>/dev/null || true)"
        if [ "${tables:-0}" -gt 0 ]; then break; fi
        sleep 10
    done
    echo "tables in the schema config on the external server: ${tables:-none} (after $try tries)"
    if [ "${tables:-0}" -gt 0 ]; then
        pass 'postgres_external: the external server holds the tables of the Network application'
    else
        fail 'postgres_external: the external server holds the tables of the Network application'
    fi
    check 'postgres_external: the role is not a superuser' test "$(external_sql "$server" postgres "select rolsuper from pg_roles where rolname = '$role'")" = f
    check 'postgres_external: the Network application created its database itself' test "$(external_sql "$server" postgres "select pg_get_userbyid(datdba) from pg_database where datname = '$database'")" = "$role"
    check 'postgres_external: the bundled PostgreSQL holds no database of the Network application' test "$(bundled_databases "$name")" = 0
    check 'postgres_external: the Network application reaches its database' network_database_connected "$name"
    check 'postgres_external: Docker reports the container healthy' test "$(docker inspect -f '{{.State.Health.Status}}' "$name")" = healthy
    check 'postgres_external: the log names host, port, database and role' sh -c "docker logs '$name' 2>&1 | grep -Fq '[uos-init] 60-postgresql: using the external PostgreSQL at postgresql:5432, database $database, as $role'"
    check 'postgres_external: the log says that no data is copied' sh -c "docker logs '$name' 2>&1 | grep -Fq '[uos-init] 60-postgresql: data in the bundled PostgreSQL is not copied to it'"
    if docker logs "$name" 2>&1 | grep -Fq -e "$password"; then
        fail 'postgres_external: the password is not in the container log'
    else
        pass 'postgres_external: the password is not in the container log'
    fi
    check 'postgres_external: only root can read the environment file' test "$(docker exec "$name" stat -c '%a %U' /run/uos/external-postgresql.env)" = '600 root'
    # The environment of the Network application is read as the user it runs
    # as: root in the container may not read it.
    # shellcheck disable=SC2016 # evaluated inside the container
    check 'postgres_external: the Network application has the password of the secret file' test "$(docker exec "$name" bash -c '
        pid="$(systemctl show -p MainPID --value unifi.service)"
        got="$(runuser -u "$(stat -c %U "/proc/$pid")" -- cat "/proc/$pid/environ" | tr "\0" "\n" | sed -n "s/^UNIFI_POSTGRESQL_ADMIN_PASSWORD=//p")"
        [ -n "$got" ] && [ "$got" = "$(tr -d "\r\n" </run/secrets/network_password)" ] && echo equal')" = equal
    check 'postgres_external: the database port is not published on the host' sh -c "[ -z \"\$(docker port '$server')\" ]"
    check 'postgres_external: no unit has failed' sh -c "[ -z \"\$(docker exec '$name' systemctl --failed --no-legend --plain)\" ]"
    core_units_active postgres_external "$name"

    # A stopped server shows in the health check, and the container keeps running.
    docker stop "$server" >/dev/null
    begin="$(date +%s)"
    status=0
    output="$(docker exec "$name" /usr/local/bin/uos-healthcheck 2>&1)" || status=$?
    elapsed="$(($(date +%s) - begin))"
    echo "health check with the server stopped: '$output', status $status, after $elapsed seconds"
    check 'postgres_external: the health check names the stopped server' test "$output" = 'the external PostgreSQL at postgresql:5432 does not answer'
    check 'postgres_external: the health check fails then' test "$status" = 1
    check 'postgres_external: the health check answers within 10 seconds' test "$elapsed" -le 10
    check 'postgres_external: the container keeps running' test "$(docker inspect -f '{{.State.Running}}' "$name")" = true
    docker start "$server" >/dev/null
    output=''
    for try in $(seq 1 36); do
        output="$(docker exec "$name" /usr/local/bin/uos-healthcheck 2>&1 || true)"
        if [ "$output" = healthy ] && network_database_connected "$name"; then break; fi
        sleep 5
    done
    echo "health check after the server started again: '$output' (after $try tries)"
    check 'postgres_external: the health check passes again when the server is back' test "$output" = healthy
    check 'postgres_external: the Network application reaches its database again' network_database_connected "$name"

    # The settings are written again at every start.
    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    docker restart -t 120 "$name" >/dev/null
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'postgres_external: ready after a restart'; else fail 'postgres_external: ready after a restart'; return 0; fi
    check 'postgres_external: the restart uses the external server' sh -c "docker logs --since '$since' '$name' 2>&1 | grep -Fq 'using the external PostgreSQL at postgresql:5432'"
    check 'postgres_external: the bundled PostgreSQL still holds no database of the Network application' test "$(bundled_databases "$name")" = 0
    check 'postgres_external: the Network application reaches its database after the restart' network_database_connected "$name"

    # Without the POSTGRES_* variables the bundled database is used, and the
    # external one is left as it is.
    tables="$(external_sql "$server" "$database" "select count(*) from information_schema.tables where table_schema = 'config'")"
    docker stop -t 120 "$name" >/dev/null
    docker rm -fv "$name" >/dev/null
    name="$prefix-postgres-back"
    start_uos "$name" "$dir/config"
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'postgres_external: ready without the POSTGRES variables'; else fail 'postgres_external: ready without the POSTGRES variables'; return 0; fi
    check 'postgres_external: the log says the bundled PostgreSQL is used' sh -c "docker logs '$name' 2>&1 | grep -Fq '[uos-init] 60-postgresql: the Network application keeps its data in the bundled PostgreSQL'"
    check 'postgres_external: no setting of the external server is left' sh -c "! docker exec '$name' sh -c 'ls /run/uos/external-postgresql* /run/systemd/system/unifi.service.d/10-uos-external-postgresql.conf' 2>/dev/null | grep -q ."
    check 'postgres_external: the Network application reaches the bundled database' network_database_connected "$name"
    check 'postgres_external: the bundled PostgreSQL holds the database now' test "$(bundled_databases "$name")" = 1
    check 'postgres_external: the external database is left as it was' test "$(external_sql "$server" "$database" "select count(*) from information_schema.tables where table_schema = 'config'")" = "$tables"
    (cd "$dir" && "${compose[@]}" down -v >/dev/null 2>&1) || true
}

case_stop() {
    local name="$prefix-stop" config begin elapsed code since
    config="$(new_config)"
    start_uos "$name" "$config" -e UOS_LOG_JOURNAL=false
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'stop: becomes ready with UOS_LOG_JOURNAL=false'; else fail 'stop: becomes ready with UOS_LOG_JOURNAL=false'; return 0; fi
    check 'stop: the init lines are still in the container log' sh -c "docker logs '$name' 2>&1 | grep -Fq '[uos-init] the systemd journal is not copied to the container log'"
    check 'stop: no journal line is in the container log' sh -c "! docker logs '$name' 2>&1 | grep -Eq '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:+-]+ '"

    begin="$(date +%s)"
    docker stop -t 120 "$name" >/dev/null
    elapsed="$(($(date +%s) - begin))"
    code="$(docker inspect -f '{{.State.ExitCode}}' "$name")"
    echo "docker stop took $elapsed seconds, exit code $code, OOM killed $(docker inspect -f '{{.State.OOMKilled}}' "$name")"
    if [ "$elapsed" -lt 120 ]; then pass 'stop: the container stops within 120 seconds'; else fail 'stop: the container stops within 120 seconds' "$elapsed seconds"; fi
    if [ "$code" != 137 ]; then pass 'stop: the container was not killed'; else fail 'stop: the container was not killed' 'exit code 137'; fi

    since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    docker start "$name" >/dev/null
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'stop: ready again after the stop'; else fail 'stop: ready again after the stop'; return 0; fi
    group 'database log files' docker exec "$name" sh -c 'ls -la /var/log/mongodb /var/log/postgresql /data/unifi/logs 2>&1'
    check 'stop: MongoDB did not find an unclean shutdown' sh -c "! docker exec '$name' sh -c 'cat /var/log/mongodb/*.log /data/unifi/logs/mongod.log 2>/dev/null' | grep -Fi 'unclean shutdown'"
    check 'stop: PostgreSQL was shut down properly' sh -c "! docker exec '$name' sh -c 'cat /var/log/postgresql/*.log 2>/dev/null' | grep -F 'was not properly shut down'"
    if uses_mongodb_unit "$name"; then
        check 'stop: the database logs exist to be searched' docker exec "$name" sh -c 'ls /var/log/postgresql/*.log /data/unifi/logs/mongod.log >/dev/null'
    else
        check 'stop: the database logs exist to be searched' docker exec "$name" sh -c 'ls /var/log/postgresql/*.log >/dev/null'
    fi
}

case_upgrade() {
    local old="${OLD_IMAGE:-}" name="$prefix-upgrade" config uuid old_version new_version network_uuid old_data new_data
    if [ -z "$old" ]; then
        echo 'note: OLD_IMAGE is not set; the upgrade case is skipped'
        return 0
    fi
    config="$(new_config)"
    START_IMAGE="$old" start_uos "$name-old" "$config"
    if wait_ready "$name-old" "$READY_TIMEOUT"; then pass 'upgrade: the earlier release becomes ready'; else fail 'upgrade: the earlier release becomes ready'; return 0; fi
    uuid="$(uuid_of "$name-old")"
    old_version="$(docker exec "$name-old" sed -n 's/^UOS_VERSION=//p' /build_version)"
    network_uuid="$(network_uuid_of "$name-old")"
    old_data="$(docker exec "$name-old" readlink /usr/lib/unifi/data)"
    put_markers "$name-old"
    docker stop "$name-old" >/dev/null
    docker rm -fv "$name-old" >/dev/null

    start_uos "$name" "$config"
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'upgrade: the new release becomes ready on the earlier data'; else fail 'upgrade: the new release becomes ready on the earlier data'; return 0; fi
    new_version="$(docker exec "$name" sed -n 's/^UOS_VERSION=//p' /build_version)"
    echo "upgraded from $old_version to $new_version"
    group 'init log of the new release' sh -c "docker logs '$name' 2>&1 | grep -F '[uos-init]'"
    group 'version files after the upgrade' docker exec "$name" sh -c 'cat /usr/lib/version; ls -la /persistent/.config; cat /persistent/.config/version /persistent/.config/version.pre 2>&1'
    check 'upgrade: the two images hold different releases' test "$old_version" != "$new_version"
    check 'upgrade: the UUID is unchanged' test "$(uuid_of "$name")" = "$uuid"
    new_data="$(docker exec "$name" readlink /usr/lib/unifi/data)"
    echo "the Network application's data: $old_data in the earlier release, $new_data in the new one"
    if [ -n "$network_uuid" ]; then pass 'upgrade: the earlier Network application had an identifier'; else fail 'upgrade: the earlier Network application had an identifier'; fi
    check 'upgrade: the Network application keeps its identifier' test "$(network_uuid_of "$name")" = "$network_uuid"
    check 'upgrade: the Network application did not start with a new database' sh -c "! docker exec '$name' journalctl -b --no-pager | grep -Fq 'Mongo db directory does not exists'"
    if [ "$old_data" != "$new_data" ]; then
        check 'upgrade: the new place is a link to the old one' test "$(docker exec "$name" readlink "$new_data")" = "$old_data"
        check 'upgrade: the log says so' sh -c "docker logs '$name' 2>&1 | grep -Fq '21-network-data: $new_data is now a link to $old_data'"
        check 'upgrade: the data is still in the old place' docker exec "$name" test -f "$old_data/system.properties"
        check 'upgrade: the packages of the earlier release are kept on the first start' sh -c "! docker logs '$name' 2>&1 | grep -Fq '21-network-data: removed the application packages'"
    fi
    check 'upgrade: the markers are still there' has_markers "$name"
    has_markers "$name" || true
    check 'upgrade: the API reports the new release' sh -c "docker exec '$name' curl -ksS https://localhost/api/system | grep -Fq '\"firmwareVersion\":\"$new_version\"'"
    check 'upgrade: the recorded version follows the image' sh -c "docker exec '$name' cmp -s /usr/lib/version /persistent/.config/version"
    check 'upgrade: no unit has failed' sh -c "[ -z \"\$(docker exec '$name' systemctl --failed --no-legend --plain)\" ]"
    check 'upgrade: every state path is still a link into /config' all_linked "$name"
    core_units_active upgrade "$name"

    # The second start of the new release has nothing left to move.
    docker restart -t 120 "$name" >/dev/null
    if wait_ready "$name" "$READY_TIMEOUT"; then pass 'upgrade: ready again after a restart'; else fail 'upgrade: ready again after a restart'; return 0; fi
    check 'upgrade: the Network application keeps its identifier over the restart' test "$(network_uuid_of "$name")" = "$network_uuid"
    check 'upgrade: the markers are still there after the restart' has_markers "$name"
    check 'upgrade: the link is made once only' sh -c "[ \"\$(docker logs '$name' 2>&1 | grep -Fc '21-network-data: $new_data is now a link')\" -le 1 ]"
    check 'upgrade: the Network application warns of no second set of data' sh -c "! docker logs '$name' 2>&1 | grep -Fq 'both hold data of the Network application'"
    if docker exec "$name" grep -Fq /persistent/.migrated60 /root/uos-entrypoint.sh; then
        check "upgrade: the vendor's own migration is recorded as done" docker exec "$name" test -f /persistent/.migrated60
        check "upgrade: the vendor's migration message appears once only" sh -c "[ \"\$(docker logs '$name' 2>&1 | grep -Fc 'Trixie migration:')\" -le 1 ]"
    fi
}

for name in "$@"; do
    if ! declare -F "case_$name" >/dev/null; then
        echo "boot-test: unknown case '$name'" >&2
        exit 2
    fi
    printf '### case %s\n' "$name"
    printf 'memory before the case, in MB: %s\n' "$(free -m | awk '/^Mem:/ { print "total " $2 ", used " $3 ", available " $7 }')"
    "case_$name"
    remove_started
    # Later cases build on a system that boots; stop when it does not.
    if [ "$name" = 'boot' ] && [ "$failures" -gt 0 ]; then
        echo 'boot-test: the boot case failed; the remaining cases are skipped'
        break
    fi
done

printf '%s check(s) failed\n' "$failures"
[ "$failures" -eq 0 ]
