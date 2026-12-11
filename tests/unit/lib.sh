#!/usr/bin/env bash
# Assertion helpers for the unit tests. Source this file, call the assertions,
# then call finish.

TESTS_PASSED=0
TESTS_FAILED=0
LAST_OUTPUT=''

_pass() {
    TESTS_PASSED=$((TESTS_PASSED + 1))
    printf 'ok   %s\n' "$1"
}

_fail() {
    TESTS_FAILED=$((TESTS_FAILED + 1))
    printf 'FAIL %s\n' "$1"
    shift
    printf '     %s\n' "$@"
}

# assert_eq <expected> <actual> <name>
assert_eq() {
    if [ "$1" = "$2" ]; then
        _pass "$3"
    else
        _fail "$3" "expected: $1" "actual:   $2"
    fi
}

# assert_contains <haystack> <needle> <name>
assert_contains() {
    case "$1" in
        *"$2"*) _pass "$3" ;;
        *) _fail "$3" "expected to contain: $2" "actual: $1" ;;
    esac
}

# assert_not_contains <haystack> <needle> <name>
assert_not_contains() {
    case "$1" in
        *"$2"*) _fail "$3" "expected not to contain: $2" "actual: $1" ;;
        *) _pass "$3" ;;
    esac
}

# assert_exit <code> <name> -- <command...>
# Passes when the command exits with exactly that code. Its combined output is
# left in LAST_OUTPUT.
assert_exit() {
    local want="$1" name="$2" got=0
    shift 3
    LAST_OUTPUT="$("$@" 2>&1)" || got=$?
    if [ "$got" = "$want" ]; then
        _pass "$name"
    else
        _fail "$name" "expected exit: $want" "actual exit:   $got" "output: $LAST_OUTPUT"
    fi
}

# assert_fail <name> -- <command...>
# Passes when the command exits non-zero. Its combined output is left in
# LAST_OUTPUT.
assert_fail() {
    local name="$1" got=0
    shift 2
    LAST_OUTPUT="$("$@" 2>&1)" || got=$?
    if [ "$got" != 0 ]; then
        _pass "$name"
    else
        _fail "$name" "expected a non-zero exit" "output: $LAST_OUTPUT"
    fi
}

finish() {
    printf '%s passed, %s failed\n' "$TESTS_PASSED" "$TESTS_FAILED"
    [ "$TESTS_FAILED" -eq 0 ]
}
