#!/usr/bin/env bash
# Runs every test script, or the ones named, and fails if any of them does.
#
#   bash tests/run.sh [board-foo-test.sh ...]
#
# PULLMAN_TEST_STRICT=1 turns every skip into a failure.
set -uo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# The whole suite starts boards and agents enough to load a machine, and every
# worktree's push runs it. A whole-suite run queues for a lane of the machine's `test`
# pool when `pullman-lane` is built, leaving the queue when a newer run of this worktree
# arrives or its HEAD moves. Inside the lane, or without the program, whole-suite runs
# across the clone's worktrees still share a few slots, counted by `SLOTS` in
# suite_lock.py, which is all a branch from before the lanes knows.
if [ $# -eq 0 ] && [ -z "${PULLMAN_TEST_SUITE_LOCKED:-}" ] &&
    common="$(git -C "$here" rev-parse --path-format=absolute --git-common-dir 2>/dev/null)"; then
    top="$(git -C "$here" rev-parse --show-toplevel)"
    if [ -z "${PULLMAN_LANE_HELD:-}" ]; then
        main="$(git -C "$here" worktree list --porcelain | sed -n '1s/^worktree //p')"
        lane=""
        # Never compiled here: a push in every worktree would each build the program.
        for candidate in "${PULLMAN_LANE_BINARY:-}" "$top/pullman/host/target/release/pullman-lane" \
            "$main/pullman/host/target/release/pullman-lane"; do
            if [ -n "$candidate" ] && [ -x "$candidate" ]; then
                lane="$candidate"
                break
            fi
        done
        if [ -n "$lane" ]; then
            echo "tests/run.sh: the suite queues for a lane through $lane" >&2
            exec "$lane" run --pool test --label "test suite" --lanes 3 --supersede \
                -- bash "${BASH_SOURCE[0]}"
        fi
        echo "tests/run.sh: pullman-lane is not built, so the suite takes the suite lock only" >&2
    fi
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
