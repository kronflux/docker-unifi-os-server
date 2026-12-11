# shellcheck shell=bash
# Logging for the init scripts. Every line starts with "[uos-init] <script>:".

UOS_INIT_NAME="${UOS_INIT_NAME:-$(basename "$0")}"

log() {
    printf '[uos-init] %s: %s\n' "$UOS_INIT_NAME" "$*"
}

warn() {
    printf '[uos-init] %s: warning: %s\n' "$UOS_INIT_NAME" "$*" >&2
}

die() {
    printf '[uos-init] %s: error: %s\n' "$UOS_INIT_NAME" "$*" >&2
    exit 1
}
