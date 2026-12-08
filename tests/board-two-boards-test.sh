#!/usr/bin/env bash
# Two boards on one machine (sessions.py, backends.py, server.py).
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
from pullman.drivers import Drivers
stale = os.environ.get("STALE")
read = (lambda: json.load(open(stale))) if stale else board.accounts.read
board.cache.get("accounts", 3600, read, blocking=True)
server = types.SimpleNamespace(board=board, account_watch=account_auto.Watch(), move_waiting={}, drivers=Drivers())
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

if use_real zmx "two boards cannot be shown sharing one session daemon"; then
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

section "each board gets its own port from its name"

out=$(PYTHONHASHSEED=1 PYTHONPATH="$BOARD" python3 -c '
from pullman import server
ports = server.default_ports("rocket")
print(ports[0], sorted(ports) == list(server.PORT_RANGE), ports[ports.index(server.PORT_RANGE[-1]) - len(ports) + 1])
print(len({server.default_ports(f"board-{i}")[0] for i in range(100)}))')
again=$(PYTHONHASHSEED=2 PYTHONPATH="$BOARD" python3 -c '
from pullman import server
print(server.default_ports("rocket")[0])')
first=$(sed -n 1p <<<"$out")
[ "${first%% *}" = "$again" ] && pass "a name gets the same port in every process" ||
    fail "rocket's port moved between runs: ${first%% *} then $again"
[ "${first#* }" = "True 8700" ] && pass "and tries every port in the range once, wrapping past the end" ||
    fail "the order of ports to try: $first"
spread=$(sed -n 2p <<<"$out")
[ "$spread" -ge 60 ] && pass "different names spread over the range ($spread ports for 100 names)" ||
    fail "100 names share only $spread ports"

# Starts board <name> with <config lines> and <flags>, and prints the port it bound,
# or its exit code and output when it refused to start.
cat >"$PULLMAN_TEST_HOME/ports.py" <<'PY'
import fcntl, os, re, socket, subprocess, sys, time

from pullman import server

board, root, home, name, lines, hold, *flags = sys.argv[1:]
# Runs of this test on one machine take turns, or one holding the whole range would
# leave another's board no port at all.
turn = open("/tmp/pullman-test-ports.lock", "w")
fcntl.flock(turn, fcntl.LOCK_EX)
d = os.path.join(home, "ports", name)
os.makedirs(d, exist_ok=True)
with open(os.path.join(d, "board.toml"), "w") as fh:
    fh.write(f'name = "{name}"\nrepo_root = "{root}"\n{lines}\n')
for attempt in range(5):
    held, unheld = [], set()
    for port in (server.PORT_RANGE if hold == "range" else [int(p) for p in hold.split()]):
        sock = socket.socket()
        # As the server does. On macOS, without it a port another program holds on
        # every address (sharingd on 8771) cannot be held here, yet the board binds it.
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        try:
            sock.bind(("127.0.0.1", port))
            sock.listen()
            held.append(sock)
        except OSError:
            sock.close()
            unheld.add(port)
    with open(os.path.join(d, "err.log"), "w") as err:
        proc = subprocess.Popen(
            [sys.executable, board, "--config", os.path.join(d, "board.toml"),
             "--state-dir", os.path.join(d, "state"), "--no-open", *flags],
            stdin=subprocess.DEVNULL, stdout=err, stderr=err)
    deadline = time.time() + 30
    while time.time() < deadline:
        log = open(os.path.join(d, "err.log")).read()
        bound = re.search(r" on http://127\.0\.0\.1:(\d+)/", log)
        if bound or proc.poll() is not None:
            break
        time.sleep(0.1)
    proc.kill()
    proc.wait()
    for sock in held:
        sock.close()
    # A port we could not hold belongs to another program. If the board got one, that
    # program held it only briefly, such as another run of this test, so try again.
    if not (bound and int(bound.group(1)) in unheld):
        break
    time.sleep(0.5)
print(f"port {bound.group(1)}" if bound else f"exit {proc.returncode}", log.replace("\n", " "))
PY
ports() { PYTHONPATH="$BOARD" python3 "$PULLMAN_TEST_HOME/ports.py" "$BOARD" "$ROOT" "$PULLMAN_TEST_HOME" "$@"; }

assert_isolated
rocket=$(PYTHONPATH="$BOARD" python3 -c 'from pullman import server; print(server.default_ports("rocket")[0])')
out=$(ports rocket "" "$rocket")
case "$out" in
"port $rocket "*) fail "the board bound its own port while something else held it: $out" ;;
"port 87"* | "port 88"*) case "$out" in
    *"port $rocket is taken"*) pass "a board whose port is taken binds the next free one, and says so" ;;
    *) fail "the board moved to another port without saying why: $out" ;;
    esac ;;
*) fail "a board whose port is taken did not start: $out" ;;
esac

out=$(ports rocket "" range)
case "$out" in
"exit 2 "*"no port 8700-8849 is available"*"Pass --port"*)
    pass "with the whole range taken it refuses, and names --port" ;;
*) fail "the whole range taken: $out" ;;
esac

free=$(python3 -c 'import socket; s = socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])')
out=$(ports rocket "port = $free" "")
case "$out" in
"port $free "*) pass "port in the config wins over the name" ;;
*) fail "the config's port $free was not used: $out" ;;
esac

out=$(ports rocket "port = $rocket" "$rocket" --port "$free")
case "$out" in
"port $free "*) pass "and --port wins over the config" ;;
*) fail "--port $free did not win over the config's taken port: $out" ;;
esac

out=$(ports rocket "port = $rocket" "$rocket")
case "$out" in
"exit 2 "*"port $rocket is not available"*) pass "a chosen port that is taken is refused, not moved" ;;
*) fail "a taken configured port: $out" ;;
esac

out=$(PATH="$(path_without_zmx)" ports rocket "" "")
case "$out" in
"port "*"zmx is not on PATH, which only the terminal view needs"*) pass "a board without zmx starts, and says only the terminal view needs it" ;;
*) fail "a board without zmx: $out" ;;
esac
out=$(ports rocket "" "")
case "$out" in
*"zmx is not on PATH"*) fail "a board with zmx said it was missing: $out" ;;
*) pass "a board with zmx says nothing about it" ;;
esac

out=$(ports rocket 'port = "8800"' "")
case "$out" in
"exit 2 "*"port must be a whole number from 0 to 65535"*) pass "a port that is not a number is refused" ;;
*) fail "a text port: $out" ;;
esac

finish
