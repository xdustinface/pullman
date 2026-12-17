#!/usr/bin/env bash
# `tests/run.sh`: whole-suite runs across a clone's worktrees share a few slots,
# and a killed run never leaves its slot taken.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

R="$PULLMAN_TEST_HOME/suite-lock"
W="$PULLMAN_TEST_HOME/suite-lock-worktree"
PREFIX="$R/.git/pullman-test-suite"
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SLOTS=$(PYTHONPATH="$HERE" python3 -c 'import suite_lock; print(suite_lock.SLOTS)')
export MARK="$PULLMAN_TEST_HOME/suite-lock-ran"
mkdir -p "$R/tests"
cp "$HERE/run.sh" "$HERE/suite_lock.py" "$R/tests/"
# shellcheck disable=SC2016 # $MARK expands when the dummy test runs.
printf '#!/usr/bin/env bash\necho ran >>"$MARK"\n' >"$R/tests/board-a-test.sh"
git init -q -b main "$R"
git -C "$R" add -A
git -C "$R" commit -qm one
git -C "$R" worktree add -q -b other "$W"

# Waits up to five seconds for <command> to succeed.
eventually() {
    local _
    for _ in $(seq 50); do
        eval "$1" && return 0
        sleep 0.1
    done
    return 1
}

# Takes a slot as <label> until the file <release> appears, leaving the helper's pid in HOLDER.
# Its suite waits in a child shell, the way `run.sh` runs each test script as a child.
hold() {
    python3 "$R/tests/suite_lock.py" "$PREFIX" "$1" \
        bash -c "bash -c \"while [ ! -e '$2' ]; do sleep 0.1; done\"; true" &
    HOLDER=$!
    eventually "cat '$PREFIX'.*.lock 2>/dev/null | grep -q 'pid $HOLDER'"
}

# Takes <n> slots as holder-1 to holder-<n>, each released by the file release-<i>.
hold_slots() {
    local i
    for i in $(seq "$1"); do hold "holder-$i in /elsewhere" "$PULLMAN_TEST_HOME/release-$i"; done
}

# Releases every slot `hold_slots` took and waits for the holders to exit.
release_all() {
    touch "$PULLMAN_TEST_HOME"/release-{1..9}
    wait
    # A killed holder's suite is no child of ours, so `wait` misses it. Removing its file
    # before it looks would leave it polling forever, holding the caller's output open.
    eventually "! suite_running '$PULLMAN_TEST_HOME/release-[0-9]*'" ||
        pkill -f "while \\[ ! -e '$PULLMAN_TEST_HOME/release-"
    rm -f "$PULLMAN_TEST_HOME"/release-*
}

# Whether the suite of a slot that `hold` took until <release> is still running.
suite_running() { pgrep -f "while \\[ ! -e '$1' \\]" >/dev/null; }

# Whether a whole-suite run from <checkout> finishes within five seconds, its output in run.out.
runs_at_once() {
    bash "$1/tests/run.sh" >"$PULLMAN_TEST_HOME/run.out" 2>&1 &
    local run=$!
    eventually "! kill -0 $run 2>/dev/null" && return 0
    kill "$run"
    return 1
}

[ "$SLOTS" -ge 2 ] && pass "the limit is $SLOTS slots" || fail "SLOTS is $SLOTS"

section "a free slot"
out=$(bash "$R/tests/run.sh" 2>&1)
[ "$(cat "$MARK")" = ran ] && pass "the suite runs" || fail "the suite did not run: $out"
contains "^main in $R (pid [0-9]*)$" <"$PREFIX.1.lock" && pass "its slot names the branch and the worktree" ||
    fail "the slot reads: $(cat "$PREFIX.1.lock")"
contains waiting <<<"$out" && fail "a free slot made the run wait: $out" || pass "it does not wait"
hold_slots $((SLOTS - 1))
rm -f "$MARK"
runs_at_once "$W" && pass "a run takes the last free slot at once" || fail "it waited: $(cat "$PULLMAN_TEST_HOME/run.out")"
[ "$(cat "$MARK")" = ran ] && pass "and its suite runs" || fail "its suite did not run"
release_all

section "every slot taken"
rm -f "$MARK"
hold_slots "$SLOTS"
bash "$W/tests/run.sh" >"$PULLMAN_TEST_HOME/waiting.out" 2>&1 &
waiter=$!
eventually "grep -q waiting '$PULLMAN_TEST_HOME/waiting.out'"
contains "^all $SLOTS test suite slots are taken, waiting for one of: holder-1 in /elsewhere (pid [0-9]*), " \
    <"$PULLMAN_TEST_HOME/waiting.out" && contains "holder-$SLOTS in /elsewhere" <"$PULLMAN_TEST_HOME/waiting.out" &&
    pass "the waiting run says whose suites it waits for" || fail "it printed: $(cat "$PULLMAN_TEST_HOME/waiting.out")"
[ -e "$MARK" ] && fail "the suite ran with every slot taken" || pass "the suite does not start while it waits"
bash "$R/tests/run.sh" board-a-test.sh >/dev/null 2>&1 && [ "$(cat "$MARK")" = ran ] &&
    pass "a run of named scripts does not wait" || fail "a run of named scripts did not finish"
rm -f "$MARK"
touch "$PULLMAN_TEST_HOME/release-2"
if eventually "! kill -0 $waiter 2>/dev/null"; then
    wait "$waiter" && pass "the waiting run passes once one slot is free" || fail "the waiting run failed"
else
    fail "the waiting run still waits with a slot free"
    kill "$waiter"
fi
[ "$(cat "$MARK")" = ran ] && pass "and its suite runs" || fail "its suite did not run"
contains "starts after waiting" <"$PULLMAN_TEST_HOME/waiting.out" && pass "it says when it starts" ||
    fail "it printed: $(cat "$PULLMAN_TEST_HOME/waiting.out")"
release_all

section "a killed holder"
hold_slots "$SLOTS"
kill -KILL "$HOLDER"
wait "$HOLDER" 2>/dev/null
runs_at_once "$R" && pass "a killed holder frees its slot" || fail "a killed holder kept its slot: $(cat "$PULLMAN_TEST_HOME/run.out")"
# Its suite outlives it and must not hold the slot either.
suite_running "$PULLMAN_TEST_HOME/release-$SLOTS" && pass "even while its suite runs on" ||
    fail "the orphaned suite was not running, so this proves nothing"
release_all

section "a terminated holder"
hold "terminated in /elsewhere" "$PULLMAN_TEST_HOME/release-1"
kill -TERM "$HOLDER"
wait "$HOLDER"
rc=$?
[ "$rc" = 143 ] && pass "SIGTERM ends the run with 143" || fail "the run exited $rc"
eventually "! suite_running '$PULLMAN_TEST_HOME/release-1'" && pass "and stops its suite" || fail "the suite runs on outside its slot"
release_all

finish
