#!/usr/bin/env bash
# Runs every unit test file and prints the summed result.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1

passed=0
failed=0
status=0

for test_file in tests/unit/*.test.sh; do
    printf '# %s\n' "$test_file"
    output="$(bash "$test_file" 2>&1)" || status=1
    printf '%s\n' "$output"
    summary="$(printf '%s\n' "$output" | tail -n 1 | tr -d '\r')"
    if [[ "$summary" =~ ^([0-9]+)\ passed,\ ([0-9]+)\ failed$ ]]; then
        passed=$((passed + BASH_REMATCH[1]))
        failed=$((failed + BASH_REMATCH[2]))
    else
        printf 'FAIL %s did not print a summary\n' "$test_file"
        failed=$((failed + 1))
        status=1
    fi
done

printf 'total: %s passed, %s failed\n' "$passed" "$failed"
[ "$failed" -eq 0 ] && [ "$status" -eq 0 ]
