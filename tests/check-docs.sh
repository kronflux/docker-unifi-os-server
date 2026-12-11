#!/usr/bin/env bash
# Checks that the Dockerfile, the Compose examples, the Unraid template and
# the README agree with each other. See tests/check-docs.py.

set -euo pipefail

here="$(cd "$(dirname "$0")" && pwd)"
for candidate in python3 python; do
    if command -v "$candidate" >/dev/null 2>&1 && "$candidate" -I -c 'import sys' >/dev/null 2>&1; then
        exec "$candidate" -I "$here/check-docs.py" "$here/.."
    fi
done
echo 'check-docs: no Python 3 interpreter found' >&2
exit 2
