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

section "two boards with automatic switching never both switch"

# One account tool both boards share, as on one machine: status from a file, the last
# switch's time and account, and `use --since` refused under a lock once anyone switched
# after the caller's last known switch. Every switch that lands is logged.
TOOL="$PULLMAN_TEST_HOME/accounts"
mkdir -p "$TOOL"
cat >"$TOOL/tool" <<'TOOLEOF'
#!/bin/bash
dir="$(dirname "$0")"
case "$1" in
status) cat "$dir/status.json" ;;
refresh) exit 0 ;;
use)
    until mkdir "$dir/lock" 2>/dev/null; do sleep 0.05; done
    trap 'rmdir "$dir/lock"' EXIT
    if [ "${3:-}" = "--since" ]; then
        last="$(python3 -c 'import json, sys; print(int(json.load(open(sys.argv[1])).get("switched_at") or 0))' "$dir/status.json")"
        if [ "$last" -gt "$4" ]; then
            echo "another switch landed after $4, so nothing was switched" >&2
            exit 3
        fi
    fi
    python3 -c '
import json, sys, time
path, name = sys.argv[1], sys.argv[2]
status = json.load(open(path))
for account in status["accounts"]:
    account["active"] = account["name"] == name
status.update(active=name, switched_at=int(time.time()), switched_to=name)
json.dump(status, open(path, "w"))
' "$dir/status.json" "$2"
    echo "use $2" >>"$dir/log"
    echo "switched to $2"
    ;;
*) exit 2 ;;
esac
TOOLEOF
chmod +x "$TOOL/tool"
python3 -c '
import json, sys, time
now = int(time.time())
def acct(name, used, active=False):
    return {"name": name, "logged_in": True, "active": active, "probe_failed_at": None,
            "limits": {"updated_at": now, "seven_day": {"used_percentage": used, "resets_at": now + 86400}}}
json.dump({"active": "home", "switched_at": None, "switched_to": None,
           "accounts": [acct("home", 95, True), acct("work", 30), acct("spare", 40)]}, open(sys.argv[1], "w"))
' "$TOOL/status.json"
: >"$TOOL/log"
for b in patch dash; do
    mkdir -p "$PULLMAN_TEST_HOME/boards/$b"
    printf 'name = "%s"\n\n[accounts]\ncommand = "%s"\nswitch_at = 90\n' "$b" "$TOOL/tool" \
        >"$PULLMAN_TEST_HOME/boards/$b/board.toml"
done
# One automatic-switch check on a board, after taking on any switch made elsewhere. It
# decides on the status it read earlier when STALE names a file, else on the tool's now.
CHECK='
import json, os, types
from pullman import account_auto, account_mover, account_moves
stale = os.environ.get("STALE")
read = (lambda: json.load(open(stale))) if stale else board.accounts.read
board.cache.get("accounts", 3600, read, blocking=True)
server = types.SimpleNamespace(board=board, account_watch=account_auto.Watch(), move_waiting={})
account_mover.adopt_outside_switch(server, engine, [], None)
account_auto.consider(server, limit_hit=False)
if server.account_watch.switching is not None:
    server.account_watch.switching.join(10)
own = account_moves.last_switch()
print(own and own["account"], own and own.get("outside", False), server.account_watch.warning)
'
# dash reads the status now, and decides on it only after patch has switched. Its numbers
# make it pick another account, so a second switch would flip the machine to that one.
as_board dash "
import json
saw = board.accounts.read()
for account in saw['accounts']:
    if account['name'] == 'spare':
        account['limits']['seven_day']['used_percentage'] = 10
json.dump(saw, open('$TOOL/dash-saw.json', 'w'))" >/dev/null
out=$(as_board patch "$CHECK" | tail -n 1)
[ "$out" = "work False None" ] && pass "the first board past the threshold switches" || fail "first switch: $out"
out=$(STALE="$TOOL/dash-saw.json" as_board dash "$CHECK" | tail -n 1)
case "$out" in
*"another switch landed after"*"nothing was switched"*)
    pass "a board that decided on numbers from before that switch is refused" ;;
*) fail "stale board: $out" ;;
esac
[ "$(cat "$TOOL/log")" = "use work" ] && pass "so only one switch landed" || fail "switches: $(cat "$TOOL/log")"
out=$(as_board dash "$CHECK" | tail -n 1)
[ "$out" = "work True None" ] && pass "the other board takes on the switch it did not make" ||
    fail "taking on the switch: $out"
# The account switched to fills up at once: neither board may switch again inside the gap.
python3 -c '
import json, sys
status = json.load(open(sys.argv[1]))
for account in status["accounts"]:
    if account["name"] == "work":
        account["limits"]["seven_day"]["used_percentage"] = 96
json.dump(status, open(sys.argv[1], "w"))
' "$TOOL/status.json"
for b in patch dash; do
    out=$(as_board "$b" "$CHECK" | tail -n 1)
    case "$out" in
    *"the last switch was under 15 minutes ago"*) pass "$b waits out the gap after the shared switch" ;;
    *) fail "$b inside the gap: $out" ;;
    esac
done
[ "$(cat "$TOOL/log")" = "use work" ] && pass "and neither board flips to another account" ||
    fail "switches: $(cat "$TOOL/log")"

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
