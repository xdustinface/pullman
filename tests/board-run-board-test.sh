#!/usr/bin/env bash
# scripts/run-board.sh, the app runner that runs a Pullman pull request on the
# repo's own board by restarting the board in place on its code.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

T="$PULLMAN_TEST_HOME/run-board"
FAKES="$T/bin"
RUNS="$T/runs"
mkdir -p "$FAKES" "$RUNS"
# `gh` knows no pull request, so a run names no branch.
printf '#!/bin/sh\nexit 1\n' >"$FAKES/gh"
chmod +x "$FAKES/gh"
export PATH="$FAKES:$PATH"

pullman() { (cd "$REPO" && python3 "$BOARD" "$@"); }
lock_home() { pullman locate --json 2>/dev/null | python3 -c 'import json, sys; print(json.load(sys.stdin)["home"])'; }
field() { sed -n "$1p" "$RUNS/run-board" 2>/dev/null; }

# An origin whose pull request 7 holds a copy of this Pullman, and a clone of it the board serves.
ORIGIN="$T/origin.git"
SEED="$T/seed"
REPO="$T/repo"
git init -q --bare "$ORIGIN"
mkdir -p "$SEED"
git -C "$SEED" init -q
cp "$BOARD/__main__.py" "$SEED/" && cp -R "$PKG" "$SEED/pullman"
find "$SEED" -name __pycache__ -prune -exec rm -rf {} +
git -C "$SEED" add -A && git -C "$SEED" commit -q -m seed
git -C "$SEED" push -q "$ORIGIN" HEAD:refs/heads/main HEAD:refs/pull/7/head
PR_SHA="$(git -C "$SEED" rev-parse HEAD)"
git clone -q "$ORIGIN" "$REPO"
REPO="$(cd "$REPO" && pwd -P)"
cat >"$REPO/.pullman.toml" <<EOF
name = "selfrun"

[appruns]
runner = "$SCRIPTS/run-board.sh"
dir = "$RUNS"

[appruns.lanes.board]
devices = [{ id = "board", name = "This board" }]
EOF
TREE="$REPO/.claude/worktrees/run-board"

(cd "$REPO" && exec python3 "$BOARD" --no-open --port 0 >"$T/serve.log" 2>&1) &
SERVER=$!
disown "$SERVER"
on_exit "kill $SERVER 2>/dev/null"
for _ in $(seq 150); do
    pullman locate >/dev/null 2>&1 && break
    sleep 0.1
done

# Starts the runner in its own session, as the board does, with the board's run variables.
start_runner() {
    (cd "$REPO" && PULLMAN_RUN_DIR="$RUNS" PULLMAN_RUN_LANE=board PULLMAN_RUN_HOME="$SCRIPTS" \
        PULLMAN_RUN_PYTHON=python3 exec python3 -c \
        'import os, sys; os.setsid(); os.execvp(sys.argv[1], sys.argv[1:])' \
        env PYTHONHOME="$T/missing" bash "$SCRIPTS/run-board.sh" --platform board "$@" >>"$RUNS/run-board.log" 2>&1) &
    RUNNER=$!
}
await_phase() {
    for _ in $(seq 300); do
        [ "$(field 9)" = "$1" ] && return 0
        sleep 0.1
    done
    return 1
}
await_exit() {
    for _ in $(seq 300); do
        kill -0 "$1" 2>/dev/null || return 0
        sleep 0.1
    done
    return 1
}
# Posts `$2` to the board's route `$1`, as the page does. Prints whether it answered ok.
post() {
    (cd "$REPO" && PYTHONPATH="$BOARD" python3 -c '
import json, sys
from pullman import commands
print(commands._post(sys.argv[1], sys.argv[2], json.loads(sys.argv[3]))[0])
' "$(pullman locate)" "$1" "$2")
}

section "a pull request runs on the board, and stopping it puts the board back"

start_runner --pr 7
if await_phase running; then
    pass "the run reaches running"
else
    fail "the run never ran: $(cat "$RUNS/run-board" "$RUNS/run-board.log" 2>&1)"
fi
[ "$(lock_home)" = "$TREE" ] && pass "the board runs the run's own checkout" ||
    fail "the board runs $(lock_home), not $TREE"
[ "$(git -C "$TREE" rev-parse HEAD)" = "$PR_SHA" ] && pass "which is at the pull request's head" ||
    fail "the checkout is at $(git -C "$TREE" rev-parse HEAD)"
[ "$(field 1)" = "$RUNNER" ] && [ "$(field 3)" = 7 ] && [ "$(field 4)" = "$PR_SHA" ] && [ "$(field 7)" = "$TREE" ] &&
    pass "the status names the runner, the pull request, its sha and the checkout" ||
    fail "status: $(cat "$RUNS/run-board")"
[ "$(tail -n 1 "$RUNS/history-board" | cut -d'|' -f2-)" = "7|$PR_SHA||1" ] &&
    pass "and the history records it as run" || fail "history: $(cat "$RUNS/history-board")"
grep -qx "app-run: streaming" "$RUNS/run-board.log" && pass "the log marks where the board's run starts" ||
    fail "log: $(cat "$RUNS/run-board.log")"

kill -TERM "$RUNNER"
await_exit "$RUNNER" && [ "$(field 9)" = stopped ] && pass "a stop ends the run as stopped" ||
    fail "after a stop: $(cat "$RUNS/run-board")"
[ "$(lock_home)" = "$BOARD" ] && pass "and puts the board back on its launch code" ||
    fail "the board runs $(lock_home) after the stop"

section "a second run from the board takes the lane over"

[ "$(post /api/run '{"platform": "board", "ref": "main"}')" = True ] && await_phase running &&
    pass "the board starts a run" || fail "the first run never ran: $(cat "$RUNS/run-board.log")"
first="$(field 1)"
said="$(post /api/run '{"platform": "board", "pr": "7"}')"
for _ in $(seq 300); do
    [ "$(field 1)" != "$first" ] && [ "$(field 9)" = running ] && break
    sleep 0.1
done
[ "$said" = True ] && [ "$(field 9)" = running ] && [ "$(field 3)" = 7 ] && [ "$(lock_home)" = "$TREE" ] &&
    pass "a second run reaches running on the board while the first one ran" ||
    fail "the second run ($said): $(cat "$RUNS/run-board" "$RUNS/run-board.log")"
await_exit "$first" && pass "and the first run ends" || fail "the first run $first is still alive"
second="$(field 1)"
[ "$(post /api/run/stop '{"platform": "board"}')" = True ] && await_exit "$second" &&
    [ "$(lock_home)" = "$BOARD" ] && pass "stopping it puts the board back" ||
    fail "after stopping the second run: $(lock_home) $(cat "$RUNS/run-board")"

section "the run ends once the board moves on"

start_runner --ref main
await_phase running && [ "$(lock_home)" = "$TREE" ] && pass "a ref runs like a pull request" ||
    fail "the ref never ran: $(cat "$RUNS/run-board.log")"
pullman restart >/dev/null 2>&1
await_exit "$RUNNER" && [ "$(field 9)" = closed ] && [ "$(field 10)" = "the board moved to $BOARD" ] &&
    pass "a restart by hand closes the run" || fail "after a restart by hand: $(cat "$RUNS/run-board")"

section "a run that cannot start says why"

start_runner --pr 99
wait "$RUNNER"
rc=$?
[ "$rc" = 1 ] && [ "$(field 9)" = failed ] && [ "$(field 10)" = "refs/pull/99/head could not be fetched from origin" ] &&
    [ "$(tail -n 1 "$RUNS/history-board" | cut -d'|' -f2-)" = "99|||0" ] && [ "$(lock_home)" = "$BOARD" ] &&
    pass "a pull request origin lacks fails, and the board is left alone" ||
    fail "rc $rc: $(cat "$RUNS/run-board")"
[ "$(post /api/run '{"platform": "board", "pr": "7"}')" = True ] && await_phase running &&
    [ "$(lock_home)" = "$TREE" ] || fail "the run to replace never ran: $(cat "$RUNS/run-board.log")"
first="$(field 1)"
post /api/run '{"platform": "board", "pr": "99"}' >/dev/null
for _ in $(seq 300); do
    [ "$(field 1)" != "$first" ] && [ "$(field 9)" = failed ] && break
    sleep 0.1
done
await_exit "$(field 1)" && [ "$(field 9)" = failed ] && [ "$(field 3)" = 99 ] && [ "$(lock_home)" = "$BOARD" ] &&
    pass "a run that fails after replacing another puts the board back" ||
    fail "after the failed replacement: $(lock_home) $(cat "$RUNS/run-board")"
out="$(cd "$REPO" && bash "$SCRIPTS/run-board.sh" --platform board 2>&1)"
[ $? = 2 ] && contains "PULLMAN_RUN_DIR set, and --pr or --ref" <<<"$out" &&
    pass "without a pull request or a ref it refuses" || fail "no target: $out"

finish
