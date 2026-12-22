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

# Each board's own sessions: one for pull request 7, its converge, a task card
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

section "two boards share the account in use"

# Switches through one board, as its page does, and has both take on what the other did.
# The sandbox has no Claude, so the check of the new account is stubbed.
SWITCH='
from dataclasses import replace
from pullman import accounts
from pullman.accounts import store
from pullman.actions.accounts import account_action
work = replace(store.new_home("claude"), email="work@example.org")
store.save(work)
accounts.check = lambda account, limits: accounts.Report(account, accounts.OK)
print(account_action(None, {"op": "use", "provider": "claude", "account": work.id}).ok)
'
SEEN='
import types
from pullman import account_mover, account_moves
from pullman.actions import claude
from pullman.drivers import Drivers
# A busy machine can be too slow to list its processes, and the board asks again at its next poll.
for _ in range(10):
    account_mover.adopt_outside_switch(types.SimpleNamespace(drivers=Drivers()), engine, [], None, "claude")
    if account_moves.last_switch():
        break
own = account_moves.last_switch()
print(own["account"], own.get("outside", False), "claude-session.sh claude-" in claude._claude_launch("main"))
'
out=$(as_board patch "$SWITCH" | tail -n 1)
[ "$out" = "True" ] && pass "one board switches" || fail "the switch: $out"
out=$(as_board patch "$SEEN" | tail -n 1)
[ "$out" = "work@example.org False True" ] && pass "it does not take its own switch for someone else's" ||
    fail "the board that switched: $out"
out=$(as_board dash "$SEEN" | tail -n 1)
[ "$out" = "work@example.org True True" ] && pass "the other takes it on, and starts its sessions on the same account" ||
    fail "the other board: $out"
rm "$HOME/.local/share/pullman/accounts.json"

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
