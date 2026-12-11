#!/usr/bin/env bash
# Tests for build/compare-versions.

set -uo pipefail

cd "$(dirname "$0")/../.." || exit 1
# shellcheck source=tests/unit/lib.sh
. tests/unit/lib.sh

compare=build/compare-versions

assert_eq 'newer' "$(bash $compare 5.1.42 5.1.40)" 'a higher patch is newer'
assert_eq 'equal' "$(bash $compare 5.1.42 5.1.42)" 'the same version is equal'
assert_eq 'older' "$(bash $compare 5.1.42 5.2.0)" 'a lower minor is older'
assert_eq 'newer' "$(bash $compare 5.1.42 5.1.9)" 'patches compare as numbers, not as text'
assert_eq 'newer' "$(bash $compare 10.0.0 9.99.99)" 'majors compare as numbers'
assert_eq 'older' "$(bash $compare 4.3.6 5.0.6)" 'a lower major is older'
assert_eq 'newer' "$(bash $compare 5.1.42 '')" 'nothing published means newer'
assert_eq 'equal' "$(bash $compare 5.01.042 5.1.42)" 'leading zeros do not matter'
assert_exit 2 'a version with two parts is refused' -- bash $compare 5.1 5.1.42
assert_exit 2 'a second value that is not a version is refused' -- bash $compare 5.1.42 latest
assert_exit 2 'a leading v is refused' -- bash $compare v5.1.42 5.1.40
assert_exit 2 'shell metacharacters are refused' -- bash $compare '5.1.42;id' 5.1.40
assert_not_contains "$LAST_OUTPUT" ';' 'the refused value is not echoed verbatim'
assert_exit 2 'one argument is a usage error' -- bash $compare 5.1.42

finish
