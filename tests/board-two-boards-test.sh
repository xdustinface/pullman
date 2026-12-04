#!/usr/bin/env bash
# Two boards on one machine (sessions.py, backends.py).
#
# zmx lists every board's sessions, and each board's cleanup ends the ones it
# reads as its own and unwanted. The boards are `rocket` and `rocket-work`,
# whose names share a prefix. Both share the real zmx in the sandbox's socket dir.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Runs <python> as board <name>, with its own config and state directory.
as_board() {
    local name="$1" home="$PULLMAN_TEST_HOME/boards/$1"
    mkdir -p "$home"
    [ -f "$home/board.toml" ] || printf 'name = "%s"\n' "$name" >"$home/board.toml"
    PYTHONPATH="$BOARD" python3 -c "
import pathlib
from pullman import backends, config, sessions, state, todos
from pullman.snapshot import Board
from pullman.workflow_poll import SESSION_TTL
home = pathlib.Path('$home')
state.adopt(home / 'state')
board = Board(config.load(str(home / 'board.toml')))
engine = backends.current()
def live(): return ' '.join(sorted(s.name for s in engine.live()))
$2" 2>&1
}

# Each board's own sessions: one for pull request 7, its converge, a work card
# it holds, and its coordinator.
START='
item = todos.add("ship it")
work = sessions.session_name(item["id"], sessions.WORK_KIND)
todos.mark_started(item["id"], work)
for name in (sessions.session_name(7), sessions.session_name(7, "converge"), work,
             sessions.fixed_name(sessions.COORD_KIND)):
    engine.create(name, home, "sleep 300")
print(work)
'

section "two boards each end only their own sessions"

if use_real_zmx "two boards cannot be shown sharing one session daemon"; then
    assert_isolated
    rocket_work=$(as_board rocket "$START")
    other_work=$(as_board rocket-work "$START")
    rocket_own="rocket-coordinator rocket-pr-7 rocket-pr-7-converge $rocket_work"
    other_own="rocket-work-coordinator rocket-work-pr-7 rocket-work-pr-7-converge $other_work"

    [ "$(as_board rocket 'print(live())')" = "$rocket_own" ] &&
        pass "rocket lists only its own sessions" || fail "rocket lists: $(as_board rocket 'print(live())')"
    [ "$(as_board rocket-work 'print(live())')" = "$other_own" ] &&
        pass "rocket-work lists only its own, though its name extends rocket's" ||
        fail "rocket-work lists: $(as_board rocket-work 'print(live())')"

    # Each board's cleanup, with pull request 7 open on both.
    REAP='print(engine.reap(open_prs={"7"}, ttl=SESSION_TTL), live())'
    out=$(as_board rocket "$REAP")
    [ "$out" = "[] $rocket_own" ] && pass "rocket's cleanup ends nothing" || fail "rocket's cleanup: $out"
    out=$(as_board rocket-work "$REAP")
    [ "$out" = "[] $other_own" ] && pass "and rocket-work's ends nothing" || fail "rocket-work's cleanup: $out"

    # Pull request 7 closes on rocket's repo only.
    out=$(as_board rocket 'print(sorted(engine.reap(open_prs=set(), ttl=SESSION_TTL)))')
    [ "$out" = "['rocket-pr-7', 'rocket-pr-7-converge']" ] &&
        pass "a closed pull request ends this board's sessions for it" || fail "closed reap: $out"
    [ "$(as_board rocket-work 'print(live())')" = "$other_own" ] &&
        pass "and never the other board's for the same number" ||
        fail "rocket-work after: $(as_board rocket-work 'print(live())')"
fi

finish
