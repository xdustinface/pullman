#!/usr/bin/env bash
# Runs every test script, or the ones named, and fails if any of them does.
#
#   bash tests/run.sh [board-foo-test.sh ...]
#
# PULLMAN_TEST_STRICT=1 turns every skip into a failure.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
if [ $# -gt 0 ]; then
    scripts=("$@")
else
    scripts=("$here"/board*-test.sh)
fi

failed=()
for script in "${scripts[@]}"; do
    [ -f "$script" ] || script="$here/$script"
    name="$(basename "$script")"
    echo "### $name"
    if bash "$script"; then
        echo "### $name: passed"
    else
        echo "### $name: FAILED"
        failed+=("$name")
    fi
    echo
done

if [ ${#failed[@]} -gt 0 ]; then
    echo "${#failed[@]} of ${#scripts[@]} test scripts failed: ${failed[*]}" >&2
    exit 1
fi
echo "all ${#scripts[@]} test scripts passed"
