#!/usr/bin/env bash
# Runs every test script, or the ones named, and fails if any of them does.
#
#   bash tests/run.sh [board-foo-test.sh ...]
#
# PULLMAN_TEST_STRICT=1 turns every skip into a failure.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The whole suite starts boards and agents enough to load a machine, and every
# worktree's push runs it. Whole-suite runs across the clone's worktrees share a few
# slots, counted by `SLOTS` in suite_lock.py.
if [ $# -eq 0 ] && [ -z "${PULLMAN_TEST_SUITE_LOCKED:-}" ] &&
    common="$(git -C "$here" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    top="$(git -C "$here" rev-parse --show-toplevel)"
    branch="$(git -C "$here" branch --show-current)"
    PULLMAN_TEST_SUITE_LOCKED=1 exec python3 "$here/suite_lock.py" "$common/pullman-test-suite" \
        "${branch:-a detached HEAD} in $top" bash "${BASH_SOURCE[0]}"
fi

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
