#!/usr/bin/env bash
# A red `dev`, as the board reads it and acts on it: the claim record read through
# the repo's own script, one lead session kept alive while a claim is open, and
# each converge parked `base-broken` restarted once, when its claims are fixed.
#
# The record is a stand-in `scripts/dev-red.py` in a throwaway checkout, run for
# real through the provider, so what is asserted is the board's reading of that
# script's output rather than a hand-built list. The session backend and the
# converge action are fakes: what matters here is when the board decides to start
# or restart something, and a real Claude would only make that slow and costly.
set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)
BOARD="$ROOT/scripts/board"
WORK=$(mktemp -d)
FAILED=0

cleanup() { rm -rf "$WORK"; }
trap cleanup EXIT

pass() { printf '  ok  %s\n' "$1"; }
fail() {
	printf '  NOT OK  %s\n' "$1"
	FAILED=$((FAILED + 1))
}
expect() {
	if printf '%s\n' "$OUT" | grep -qxF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_COMMON_DIR GIT_PREFIX \
	GIT_NAMESPACE GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES

# A checkout with a record, and one without.
CHECKOUT="$WORK/checkout"
BARE="$WORK/bare"
for dir in "$CHECKOUT" "$BARE"; do
	mkdir -p "$dir"
	git -C "$dir" init -q
done
mkdir -p "$CHECKOUT/scripts"
# Prints whatever claims the test last wrote, and refuses anything but the one
# call the board is meant to make, so a drift in that call fails here.
cat >"$CHECKOUT/scripts/dev-red.py" <<'PY'
import os, sys
args = sys.argv[1:]
if args[2:] != ["list", "--json"] or args[0] != "--repo" or (
    os.path.realpath(args[1]) != os.path.realpath(os.environ["FAKE_CHECKOUT"])
):
    sys.exit(f"unexpected call: {sys.argv[1:]}")
print(open(os.environ["FAKE_CLAIMS"]).read())
PY
export FAKE_CHECKOUT="$CHECKOUT"
export FAKE_CLAIMS="$WORK/claims.json"
echo '[]' >"$FAKE_CLAIMS"

config() {
	# $1 = checkout, $2 = extra TOML
	printf 'name = "dev-red-test-%s"\nrepo_root = "%s"\n%s\n' "$$" "$1" "$2" >"$WORK/board.toml"
}

py() {
	PYTHONPATH="$BOARD" python3 - "$WORK" "$@" 2>&1
}

echo "== the record, read through its own script =="
config "$BARE" ''
OUT=$(py <<'PY'
import pathlib, sys
import config, state
from snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-a")
board = Board(config.load(str(work / "board.toml")))
p = board._dev_red_panel(blocking=True)
print("unconfigured", p.present, "[dev_red]" in p.reason)
PY
)
expect "unconfigured False True" "a board whose config never asked shows the panel as not configured"

config "$BARE" '[dev_red]'
OUT=$(py <<'PY'
import pathlib, sys
import config, state
from snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-a")
board = Board(config.load(str(work / "board.toml")))
p = board._dev_red_panel(blocking=True)
print("missing", p.present, "scripts/dev-red.py" in p.reason, p.data)
print("entry", board.dev_red_entry(blocking=True))
PY
)
expect "missing False True None" "a checkout without scripts/dev-red.py reads as absent, never as an empty record"
expect "entry None" "and the supervisor gets nothing to act on from it"

printf '[{"id":"ios-a","status":"confirmed","half":"ios","owner_alive":true,"fix_pr":77,"targets":[{"kind":"test","target":"T/testA"}]},{"id":"old","status":"fixed","targets":[]},{"status":"confirmed"}]' >"$FAKE_CLAIMS"
config "$CHECKOUT" '[dev_red]'
OUT=$(py <<'PY'
import pathlib, sys, time
import config, devred, state
from snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-a")
board = Board(config.load(str(work / "board.toml")))
p = board._dev_red_panel(blocking=True)
print("present", p.present, p.ok, [c["id"] for c in p.data["claims"]], p.data["lead_enabled"])
items = devred.items(time.time(), p.data["claims"])
print("item", items[0].title, "alive" in items[0].why, "#77" in items[0].why)
PY
)
expect "present True True ['ios-a'] False" "open claims come through the script, a fixed or malformed one never does"
expect "item dev is red: ios: T/testA True True" "and each open claim is still an item at the top of the board"

echo "== which claims a base-broken stop waits on =="
OUT=$(py <<'PY'
import json, pathlib, sys
import devred
from providers import prruns
work = pathlib.Path(sys.argv[1])
tree = work / "wt"
(tree / ".converge-runs").mkdir(parents=True)
def stamp(**extra):
    raw = {"schema": 1, "branch": "feat/x", "stop": "base-broken", "owner_pid": None,
           "updated_at": "2026-10-08T01:00:00Z"}
    raw.update(extra)
    (tree / ".converge-runs" / "feat__x.json").write_text(json.dumps(raw))
    return prruns.load(str(tree), "feat/x", None)
run = stamp(pending=["claimed as ios-a, hooks-ktlint: ios: DEV-RED, exit 73"])
print("pending", run["dev_red_claims"])
run = stamp(pending=["claimed as ios-a: x"], gate={"devRedClaims": ["android-b"]})
print("gate", run["dev_red_claims"])
run = stamp(pending=["claim not named: x"])
print("unnamed", run["dev_red_claims"])
print("held", devred.held_by({"pr_run": run}, ["z", "y"]))
run = stamp(stop="ready", pending=["claimed as ios-a: x"])
print("ready", run["dev_red_claims"], devred.waiting_on_dev({"pr_run": run}))
PY
)
expect "pending ['ios-a', 'hooks-ktlint']" "the claim ids are read from the stop's pending line"
expect "gate ['android-b']" "and from the gate's own list when the stamp kept it"
expect "unnamed []" "a stop that named none carries none"
expect "held ['z', 'y']" "and then waits on every open claim rather than on nothing"
expect "ready [] False" "a run that did not stop base-broken waits on nothing"

echo "== the lead session =="
config "$CHECKOUT" $'[dev_red]\nlead = true\nttl = 0'
OUT=$(py <<'PY'
import json, os, pathlib, sys
import actions, config, devred, sessions, state
from snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-b")
board = Board(config.load(str(work / "board.toml")))
board.snapshot = lambda **_: {"pulls": []}
claims_file = pathlib.Path(os.environ["FAKE_CLAIMS"])

def claims(*ids):
    claims_file.write_text(json.dumps(
        [{"id": i, "status": "confirmed", "half": "ios", "owner_alive": True, "targets": []} for i in ids]))

WORKING = "────\n❯\n────\n  ⏵⏵ bypass permissions on\n⏺ Running the gate"
RESTING = "────\n❯\n────\n  ⏵⏵ bypass permissions on"

class Engine:
    def __init__(self):
        self.up, self.ended, self.view, self.quiet = False, False, "", 0.0
        self.started, self.prompts, self.commands = [], [], []
    def available(self): return True
    def exists(self, name): return self.up and name == sessions.DEV_RED_NAME
    def exited(self, name): return self.ended
    def screen(self, name): return self.view
    def silent_for(self, name): return self.quiet
    def ensure(self, pr, cwd, command, kind):
        name = sessions.session_name(pr, kind)
        fresh = not self.up or self.ended
        if fresh:
            self.started.append((name, str(cwd)))
            self.commands.append(command)
            self.up, self.ended, self.view, self.quiet = True, False, WORKING, 0.0
        return name, fresh
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text, prefix=""):
        self.prompts.append(text)
        return True

eng = Engine()
t = 1_000_000.0
def tick(at):
    return devred.supervise(board, engine=eng, now=at)

claims()
s = tick(t)
print("none", len(eng.started), s["step"])

claims("ios-a")
s = tick(t + 1)
print("appears", len(eng.started), eng.started[0][0], eng.started[0][1] == str(board.dev_red.checkout))
print("briefed", str(devred.BRIEF) in eng.prompts[0], "ios-a" in eng.prompts[0])
print("priority", " PATCHLY_DEV_RED=1 " in eng.commands[0], eng.commands[0].index("PATCHLY_DEV_RED=1") < eng.commands[0].index(actions.CLAUDE_CMD))
s = tick(t + 31)
print("alive", len(eng.started), s["lead"])

# Dies: back after a minute, then after two, then four.
eng.ended = True
s = tick(t + 40)
print("too-soon", len(eng.started), s["step"])
s = tick(t + 61)
print("respawn-1", len(eng.started))
eng.ended = True
s = tick(t + 120)
print("backoff-2", len(eng.started), s["step"], s["next_spawn_at"] - (t + 61))
s = tick(t + 182)
print("respawn-2", len(eng.started))
eng.ended = True
s = tick(t + 300)
print("backoff-3", len(eng.started), s["next_spawn_at"] - (t + 182))

# A lead resting at its prompt is nudged, not restarted, and only when there is
# something new or enough time has passed.
eng.ended, eng.view, eng.quiet = False, RESTING, 120.0
s = tick(t + 400)
print("rest-known", len(eng.started), s["step"])
claims("ios-a", "hooks-b")
before = len(eng.prompts)
s = tick(t + 430)
print("rest-new", len(eng.started), s["step"], len(eng.prompts) - before, "hooks-b" in eng.prompts[-1])
s = tick(t + 460)
print("rest-told", s["step"])

# Fixed: nothing is started, whatever the lead is doing.
claims()
eng.up = False
s = tick(t + 2000)
print("fixed", len(eng.started), s["step"])

# A record that could not be read is never taken for a green dev.
claims_file.write_text("not json")
eng.up = False
s = tick(t + 9000)
print("unreadable", len(eng.started), "error" in s and s.get("open") is None)
PY
)
expect "none 0 wait" "no lead is started while no claim is open"
expect "appears 1 patchly-dev-red-lead True" "a claim appearing starts exactly one lead, in the main checkout"
expect "briefed True True" "and hands it the checked-in brief and the claims"
expect "priority True True" "and launches it as dev-red work, so its builds and devices outrank everyone else's"
expect "alive 1 working" "a lead that is alive is never started again"
expect "too-soon 1 backoff" "a lead that died is not restarted inside its delay"
expect "respawn-1 2" "and is restarted once the delay has passed"
expect "backoff-2 2 backoff 120.0" "a second death in the hour doubles the delay"
expect "respawn-2 3" "and the lead comes back once it has passed"
expect "backoff-3 3 240.0" "a third doubles it again, so a crash loop cannot fork a session per tick"
expect "rest-known 3 wait" "a lead resting at its prompt over claims it was told of is left alone"
expect "rest-new 3 nudge 1 True" "a new claim reaches a resting lead as a nudge, never as a second lead"
expect "rest-told wait" "and is said once"
expect "fixed 3 wait" "no lead is started once every claim is fixed"
expect "unreadable 3 True" "an unreadable record starts nothing and says why"

echo "== converges waiting on dev =="
OUT=$(py <<'PY'
import json, os, pathlib, sys
import actions, config, devred, sessions, state
from snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-c")
board = Board(config.load(str(work / "board.toml")))
claims_file = pathlib.Path(os.environ["FAKE_CLAIMS"])
def claims(*ids):
    claims_file.write_text(json.dumps([{"id": i, "status": "confirmed", "half": "ios", "targets": []} for i in ids]))

def pull(n, stop, named, at):
    return {"number": n, "state": "OPEN", "worktree": str(work),
            "pr_run": {"stop": stop, "running": False, "dev_red_claims": named, "at": at}}
pulls = [pull(1, "base-broken", ["ios-a"], 100.0), pull(2, "base-broken", [], 200.0),
         pull(3, "ready", [], 300.0)]
board.snapshot = lambda **_: {"pulls": pulls}

class Engine:
    def available(self): return True
    def exists(self, name): return True
    def exited(self, name): return False
    def screen(self, name): return "⏺ busy"
    def silent_for(self, name): return 0.0

started, refuse = [], {"on": False}
def fake_start(root, payload, cwd=None, pulls=None):
    if refuse["on"]:
        raise actions.ActionError("#2's review session is already in that worktree", 409)
    started.append((payload["pr"], payload["action"], str(cwd)))
actions.session_action = fake_start

t = 2_000_000.0
claims("ios-a", "ios-b")
s = devred.supervise(board, engine=Engine(), now=t)
print("held", started, sorted(s["cards"]["waiting"]))

claims("ios-b")
s = devred.supervise(board, engine=Engine(), now=t + 30)
print("named-fixed", started, sorted(s["cards"]["waiting"]))

refuse["on"] = True
claims()
s = devred.supervise(board, engine=Engine(), now=t + 60)
print("refused", started, sorted(s["cards"]["refused"]))
refuse["on"] = False
s = devred.supervise(board, engine=Engine(), now=t + 400)
print("retried", started)

s = devred.supervise(board, engine=Engine(), now=t + 800)
s = devred.supervise(board, engine=Engine(), now=t + 1200)
print("once", started)

# A fresh base-broken stop on the same card is a new transition.
pulls[0] = pull(1, "base-broken", ["ios-c"], 900.0)
s = devred.supervise(board, engine=Engine(), now=t + 1600)
print("again", started)
PY
)
expect "held [] ['1', '2']" "nothing restarts while a card's claims are open, and an unnamed stop waits on every claim"
expect "named-fixed [('1', 'converge', '$WORK')] ['2']" "a card is restarted through the converge action in its worktree once its own claims are fixed"
expect "refused [('1', 'converge', '$WORK')] ['2']" "a restart the action refuses is not counted"
expect "retried [('1', 'converge', '$WORK'), ('2', 'converge', '$WORK')]" "so it is tried again on the next sweep"
expect "once [('1', 'converge', '$WORK'), ('2', 'converge', '$WORK')]" "and each stop is restarted exactly once, never in a loop"
expect "again [('1', 'converge', '$WORK'), ('2', 'converge', '$WORK'), ('1', 'converge', '$WORK')]" "a later base-broken stop on the same card is a new transition"

echo "== the lead is no pull request's and no card's =="
OUT=$(py <<'PY'
import pathlib, sys
import backends, sessions, state
state.adopt(pathlib.Path(sys.argv[1]) / "state-d")
print("name", sessions.session_name(sessions.DEV_RED_ID, sessions.DEV_RED_KIND))
print("parse", sessions.parse_name("patchly-dev-red-lead"))
class Pool(backends.PoolPolicy):
    def __init__(self):
        self.killed = []
        self.held = [sessions.Session("patchly-dev-red-lead", "dev-red-lead", "devred", 1.0),
                     sessions.Session("patchly-pr-7", "7", "main", 1.0)]
    def live(self): return self.held
    def kill(self, name): self.killed.append(name)
pool = Pool()
pool.reap(open_prs=set(), ttl=1.0, now=10_000.0)
print("reaped", pool.killed)
PY
)
expect "name patchly-dev-red-lead" "the lead has one fixed name"
expect "parse ('dev-red-lead', 'devred')" "which parses back as the board's own, so its terminal can be opened"
expect "reaped ['patchly-pr-7']" "a closed-PR or idle reap never takes the lead"

if command -v node >/dev/null 2>&1; then
	echo "== the band line =="
	JS="$WORK/devred.js"
	python3 - "$ROOT" "$JS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
start = page.index("const DEVRED_LEAD")
end = page.index("\n}\n", page.index("function devRedLine(")) + 3
out.write_text(
    "function fmtShort(s) { return Math.round(s) + 's'; }\n" + page[start:end] + """
const show = (p, pulls) => { const l = devRedLine(p, pulls || [], 1000); console.log(l ? `${l.tone}|${l.text}` : "hidden"); };
show({ present: false, reason: "no [dev_red] in the board config" });
show({ present: false, reason: "there is no scripts/dev-red.py in /x" });
show({ present: true, data: { claims: [], lead_enabled: true, supervisor: {} } });
show({ present: true, data: { lead_enabled: true, supervisor: { lead: "working" },
  claims: [{ id: "a", status: "confirmed", fix_pr: 77 }, { id: "b", status: "suspected" }] } },
  [{ pr_run: { stop: "base-broken" } }]);
show({ present: true, data: { lead_enabled: true, supervisor: { lead: "ended", next_spawn_at: 1060 },
  claims: [{ id: "a", status: "confirmed" }] } });
show({ present: true, data: { claims: [], lead_enabled: true, supervisor: {} } }, [{ pr_run: { stop: "base-broken" } }]);
""")
EXTRACT
	OUT=$(node "$JS" 2>&1)
	expect "hidden" "a board never configured for it says nothing in the band"
	expect "absent|dev-red record not readable" "a configured record that cannot be read says so, never reads as green"
	expect "|dev red · 2 claims (1 suspected) · lead working · fix #77 · 1 converge waiting" "a red dev is one line: claims, lead, fix PRs, waiting converges"
	expect "|dev red · 1 claim · lead restarts in 60s" "a dead lead says when it comes back"
	expect "waiting|dev fixed · 1 converge waiting" "a fixed dev with converges still to restart says so"
else
	echo "  --  skipped: node is not installed, so the band line cannot be driven"
fi

echo
if [ "$FAILED" -eq 0 ]; then
	echo "board-dev-red: all checks passed"
	exit 0
fi
echo "board-dev-red: $FAILED check(s) failed" >&2
exit 1
