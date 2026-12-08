#!/usr/bin/env bash
# A red trunk, as the board reads it and acts on it: the claim record read through
# the repo's own script, one lead session kept alive while a claim is open, and
# each converge parked `base-broken` restarted once, when its claims are fixed.
#
# The record is a stand-in `scripts/trunk-red.py` run through the provider. The
# session backend and the converge action are fakes.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)

expect() {
	if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

CHECKOUT="$WORK/checkout"
BARE="$WORK/bare"
for dir in "$CHECKOUT" "$BARE"; do
	mkdir -p "$dir"
	git -C "$dir" init -q
done
mkdir -p "$CHECKOUT/scripts"
# Prints the claims the test last wrote, and refuses any other call.
cat >"$CHECKOUT/scripts/trunk-red.py" <<'PY'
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

# The trunk is `main`, so every message must name the configured trunk.
RED='[trunk_red]
script = "scripts/trunk-red.py"'
config() {
	# $1 = checkout, $2 = extra TOML
	printf 'name = "rocket"\nrepo_root = "%s"\n[github]\nrepo = "acme/rocket"\ntrunk = "main"\n%s\n' "$1" "$2" >"$WORK/board.toml"
}

# As the fixture board `rocket`, which a snippet building a `Board` adopts again.
py() {
	{ echo "from pullman import sessions; sessions.adopt('rocket')"; cat; } | PYTHONPATH="$BOARD" python3 - "$WORK" 2>&1
}

echo "== the record, read through its own script =="
config "$BARE" ''
OUT=$(py <<'PY'
import pathlib, sys
from pullman import config, state
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-a")
board = Board(config.load(str(work / "board.toml")))
from pullman import features
p = board._trunk_red_panel(blocking=True)
print("unconfigured", p.present, "[trunk_red]" in p.reason, features.of(board.cfg)["trunk_red"])
PY
)
expect "unconfigured False True False" "a board whose config never asked has the feature off and the panel absent"

for bad in '[dev_red]
lead = true' '[trunk_red]
script = ""' "$RED
session_env = { \"1X\" = \"1\" }"; do
	config "$BARE" "$bad"
	OUT=$(py <<'PY'
import pathlib, sys
from pullman import config
try:
    config.load(str(pathlib.Path(sys.argv[1]) / "board.toml"))
    print("accepted")
except config.ConfigError as exc:
    print("refused", str(exc).split(": ", 1)[1])
PY
)
	case "$bad" in
	"[dev_red]"*) expect 'refused [dev_red] is now [trunk_red], and it names its script, which was scripts/dev-red.py when unset: script = "scripts/dev-red.py"' \
		"the old [dev_red] section is refused, naming its new name and the script it used to default to" ;;
	*session_env*) expect 'refused session_env must be a table of NAME = "value"' "a session_env name that is no shell variable is refused" ;;
	*) expect "refused script must name the record's script that answers \`list --json\`" "[trunk_red] with an empty script is refused" ;;
	esac
done

config "$BARE" '[trunk_red]
lead = true'
OUT=$(py <<'PY'
import pathlib, sys
from pullman import config
script = pathlib.Path(config.load(str(pathlib.Path(sys.argv[1]) / "board.toml")).trunk_red.script)
print("default", script.is_absolute(), script.name, script.is_file())
PY
)
expect "default True ci_red.py True" "[trunk_red] naming no script reads CI through the built-in ci_red.py"

config "$BARE" "$RED"
OUT=$(py <<'PY'
import pathlib, sys
from pullman import config, state
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-a")
board = Board(config.load(str(work / "board.toml")))
p = board._trunk_red_panel(blocking=True)
print("missing", p.present, p.ok, "scripts/trunk-red.py" in p.error, "whether main is red" in p.error, p.data)
print("entry", board.trunk_red_entry(blocking=True))
PY
)
expect "missing True False True True None" "a checkout without its script is a configured fault naming the trunk, never an empty record"
expect "entry None" "and the supervisor gets nothing to act on from it"

printf '[{"id":"ios-a","status":"confirmed","half":"ios","owner_alive":true,"fix_pr":77,"targets":[{"kind":"test","target":"T/testA"}]},{"id":"old","status":"fixed","targets":[]},{"status":"confirmed"}]' >"$FAKE_CLAIMS"
config "$CHECKOUT" "$RED"
OUT=$(py <<'PY'
import pathlib, sys, time
from pullman import config, state, trunkred
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-a")
board = Board(config.load(str(work / "board.toml")))
p = board._trunk_red_panel(blocking=True)
print("present", p.present, p.ok, p.title, p.data["trunk"], [c["id"] for c in p.data["claims"]], p.data["lead_enabled"])
items = trunkred.items(time.time(), p.data["claims"], board.cfg.trunk, board.cfg.trunk_red.script)
print("item", items[0].title, "alive" in items[0].why, "#77" in items[0].why, "on main" in items[0].why)
print("command", items[0].key, items[0].command)
ci = trunkred.items(time.time(), [{"id": "ci-ci", "status": "suspected", "half": "CI", "targets": []}], "main", "s")
print("ownerless", "owner" in ci[0].why, "  " in ci[0].why)
PY
)
expect "present True True main red main ['ios-a'] False" "open claims come through the script, a fixed or malformed one never does"
expect "item main is red: ios: T/testA True True True" "and each open claim is an item at the top of the board, naming the trunk"
expect "command trunk-red-ios-a python3 scripts/trunk-red.py show ios-a" "offering the configured script's own show command"
expect "ownerless False False" "a claim with no owner session, as CI's are, says nothing about one"

echo "== the built-in script reads GitHub CI =="
mkdir -p "$WORK/bin"
# Answers the five reads from the files the test writes, logs every call, and fails on demand.
cat >"$WORK/bin/gh" <<'PY'
#!/usr/bin/env python3
import json, os, sys
args = sys.argv[1:]
with open(os.environ["FAKE_GH_LOG"], "a") as log:
    log.write(" ".join(args) + "\n")
if os.environ.get("FAKE_GH_FAIL"):
    sys.exit("HTTP 401: Bad credentials")
if args[:2] == ["repo", "view"]:
    print("main")
elif args[:2] == ["workflow", "list"]:
    runs = json.load(open(os.environ["FAKE_RUNS"]))
    print(json.dumps([{"id": name} for name in dict.fromkeys(r["workflowName"] for r in runs)]))
elif args[:2] == ["run", "list"]:
    runs = json.load(open(os.environ["FAKE_RUNS"]))
    runs = [r for r in runs if r["workflowName"] == args[args.index("--workflow") + 1]]
    print(json.dumps(runs[:int(args[args.index("--limit") + 1])]))
elif args[:2] == ["run", "view"]:
    print(json.dumps({"jobs": json.load(open(os.environ["FAKE_JOBS"])).get(args[2], [])}))
elif args[0] == "api":
    attempt = int(args[1].rsplit("/", 1)[1])
    print(json.dumps({"status": "completed", "conclusion": "failure", "run_attempt": attempt,
                      "updated_at": "2026-12-07T10:20:00Z"}))
elif args[:2] != ["run", "rerun"]:
    sys.exit(f"unexpected gh {args}")
PY
chmod +x "$WORK/bin/gh"
OUT=$(PATH="$WORK/bin:$PATH" FAKE_GH_LOG="$WORK/gh.log" FAKE_RUNS="$WORK/runs.json" FAKE_JOBS="$WORK/jobs.json" \
	py <<'PY'
import json, os, pathlib, subprocess, sys
from pullman import config
work = pathlib.Path(sys.argv[1])

def run(id, workflow, conclusion, minute, attempt=1, status="completed"):
    return {"databaseId": id, "workflowName": workflow, "status": status, "conclusion": conclusion,
            "attempt": attempt, "createdAt": f"2026-12-07T10:{minute:02d}:00Z",
            "updatedAt": f"2026-12-07T10:{minute + 1:02d}:00Z", "url": f"u/{id}", "headSha": f"s{id}"}

(work / "jobs.json").write_text(json.dumps({str(i): [
    {"name": "lint", "conclusion": "success"},
    {"name": "test (3.11)", "conclusion": "failure"},
    {"name": "test (3.13)", "conclusion": "timed_out"},
] for i in range(1, 20)}))

def ci(*args, runs=None, check=True):
    if runs is not None:
        (work / "runs.json").write_text(json.dumps(runs))
    proc = subprocess.run(["python3", config.CI_RED_SCRIPT, "--repo", str(work), *args],
                          capture_output=True, text=True)
    return proc

def claims(runs):
    return json.loads(ci("list", "--json", runs=runs).stdout)

def brief(c):
    return f"{c['id']}:{c['status']}:{c['failed_runs']}:{c['run']}"

print("green", claims([run(2, "CI", "success", 10), run(1, "CI", "failure", 5)]))
one = claims([run(2, "CI", "failure", 10), run(1, "CI", "success", 5)])[0]
print("one", brief(one), one["half"], one["confirmed_at"], [t["target"] for t in one["targets"]])
two = claims([run(3, "CI", "failure", 20), run(2, "CI", "failure", 10), run(1, "CI", "failure", 0, status="completed")])[0]
print("two", brief(two), two["created_at"] == 1796637600.0, two["confirmed_at"] == 1796638260.0)
print("rerun", [brief(c) for c in claims([run(4, "CI", "failure", 10, attempt=2)])])
print("pending", [brief(c) for c in claims([
    run(5, "CI", "", 30, status="in_progress"), run(4, "CI", "cancelled", 20), run(3, "CI", "failure", 10)])])
print("workflows", [brief(c) for c in claims([
    run(6, "Tauri shell", "failure", 30), run(5, "CI", "success", 20), run(4, "CI", "failure", 10)])])
print("rerunning", [brief(c) for c in claims([
    run(8, "CI", "", 10, attempt=2, status="in_progress"), run(7, "CI", "success", 5)])],
    "run view 8 --attempt 1 --json jobs" in (work / "gh.log").read_text())
print("crowded", [brief(c) for c in claims(
    [run(100 + i, "CI", "success", 50) for i in range(120)] + [run(9, "Tauri shell", "failure", 0)])])
print("text", ci("list", runs=[run(7, "CI", "success", 10)]).stdout.strip())

os.environ["FAKE_GH_FAIL"] = "1"
failed = ci("list", "--json")
print("gh down", failed.returncode, failed.stdout == "", "401" in failed.stderr)
del os.environ["FAKE_GH_FAIL"]

shown = ci("show", "ci-ci", runs=[run(8, "CI", "failure", 10)])
print("show", shown.returncode, "gh run view 8 --log-failed" in shown.stdout)
missing = ci("show", "ci-nope")
print("missing", missing.returncode, "open are ci-ci" in missing.stderr)
released = ci("release", "ci-ci")
print("release", released.returncode, "run rerun 8 --failed" in (work / "gh.log").read_text())
PY
)
expect "green []" "a trunk whose every workflow last passed has no claim"
expect "one ci-ci:suspected:1:2 CI None ['test (3.11)', 'test (3.13)']" "one failed run is a suspected claim per workflow, naming its failed jobs"
expect "two ci-ci:confirmed:3:3 True True" "failed runs in a row confirm it, dated from the first failure and confirmed at the second"
expect "rerun ['ci-ci:confirmed:1:4']" "a failed re-run confirms it too"
expect "pending ['ci-ci:suspected:1:3']" "a run still going or cancelled decides nothing, so the last finished one does"
expect "workflows ['ci-tauri-shell:suspected:1:6']" "each workflow is judged on its own runs"
expect "rerunning ['ci-ci:suspected:1:8'] True" "a re-run still going keeps the claim open, as the failed attempt it repeats"
expect "crowded ['ci-tauri-shell:suspected:1:9']" "a workflow that runs rarely stays red behind many runs of another"
expect "text main is green" "the plain listing says the trunk is green"
expect "gh down 1 True True" "a failed read exits non-zero, so the board never reads it as no claims"
expect "show 0 True" "show names the run and how to read its failed logs"
expect "missing 1 True" "show refuses a claim that is not open, listing the open ones"
expect "release 0 True" "release re-runs the failed jobs, so a flake settles in CI"

echo "== which claims a base-broken stop waits on =="
OUT=$(py <<'PY'
import json, pathlib, sys
from pullman import trunkred
from pullman.providers import prruns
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
print("pending", run["trunk_red_claims"])
run = stamp(pending=["claimed as ios-a: x"], gate={"devRedClaims": ["android-b"]})
print("gate", run["trunk_red_claims"])
run = stamp(pending=["claim not named: x"])
print("unnamed", run["trunk_red_claims"])
print("held", trunkred.held_by({"pr_run": run}, ["z", "y"]))
run = stamp(stop="ready", pending=["claimed as ios-a: x"])
print("ready", run["trunk_red_claims"], trunkred.waiting_on_trunk({"pr_run": run}))
PY
)
expect "pending ['ios-a', 'hooks-ktlint']" "the claim ids are read from the stop's pending line"
expect "gate ['android-b']" "and from the gate's own list when the stamp kept it"
expect "unnamed []" "a stop that named none carries none"
expect "held ['z', 'y']" "and then waits on every open claim rather than on nothing"
expect "ready [] False" "a run that did not stop base-broken waits on nothing"

echo "== the lead session =="
config "$CHECKOUT" "$RED"$'\nlead = true\nttl = 0\nsession_env = { ROCKET_TRUNK_RED = "1", NOTE = "a b" }'
OUT=$(py <<'PY'
import json, os, pathlib, sys
import pullman.actions.claude
from pullman import actions, config, sessions, state, trunkred
from pullman.snapshot import Board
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
    def exists(self, name): return self.up and name == sessions.fixed_name(sessions.TRUNK_RED_KIND)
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
    return trunkred.supervise(board, engine=eng, now=at)

claims()
s = tick(t)
print("none", len(eng.started), s["step"])

claims("ios-a")
s = tick(t + 1)
print("appears", len(eng.started), eng.started[0][0], eng.started[0][1] == str(board.trunk_red.checkout))
print("briefed", str(trunkred.brief()) in eng.prompts[0], "ios-a" in eng.prompts[0], "red main" in eng.prompts[0], f"script: {board.trunk_red.script}." in eng.prompts[0])
print("env", " ROCKET_TRUNK_RED=1 NOTE='a b' " in eng.commands[0], eng.commands[0].index("ROCKET_TRUNK_RED=1") < eng.commands[0].index(" " + actions.claude.claude_cmd() + " "))
print("ask env", "ROCKET_TRUNK_RED" in actions.claude._claude_launch(sessions.ASK_KIND))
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

# A record that could not be read is never taken for a green trunk.
claims_file.write_text("not json")
eng.up = False
s = tick(t + 9000)
print("unreadable", len(eng.started), "error" in s and s.get("open") is None)
PY
)
expect "none 0 wait" "no lead is started while no claim is open"
expect "appears 1 rocket-trunk-red-lead True" "a claim appearing starts exactly one lead, in the main checkout"
expect "briefed True True True True" "and hands it the checked-in brief, the claims, the trunk and the script"
expect "env True True" "and launches Claude with session_env set, each value quoted, so everything it runs inherits it"
expect "ask env False" "no other session gets it"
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

echo "== converges waiting on the trunk =="
OUT=$(py <<'PY'
import json, os, pathlib, sys
import pullman.actions.common
import pullman.actions.pr_sessions
from pullman import actions, config, sessions, state, trunkred
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-c")
board = Board(config.load(str(work / "board.toml")))
claims_file = pathlib.Path(os.environ["FAKE_CLAIMS"])
def claims(*ids):
    claims_file.write_text(json.dumps([{"id": i, "status": "confirmed", "half": "ios", "targets": []} for i in ids]))

def pull(n, stop, named, at):
    return {"number": n, "state": "OPEN", "worktree": str(work),
            "pr_run": {"stop": stop, "running": False, "trunk_red_claims": named, "at": at}}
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
def fake_start(root, payload, cwd=None, pulls=None, **_):
    if refuse["on"]:
        raise actions.common.ActionError("#2's review session is already in that worktree", 409)
    started.append((payload["pr"], payload["action"], str(cwd)))
actions.pr_sessions.session_action = fake_start

t = 2_000_000.0
claims("ios-a", "ios-b")
s = trunkred.supervise(board, engine=Engine(), now=t)
print("held", started, sorted(s["cards"]["waiting"]))

claims("ios-b")
s = trunkred.supervise(board, engine=Engine(), now=t + 30)
print("named-fixed", started, sorted(s["cards"]["waiting"]))

refuse["on"] = True
claims()
s = trunkred.supervise(board, engine=Engine(), now=t + 60)
print("refused", started, sorted(s["cards"]["refused"]))
refuse["on"] = False
s = trunkred.supervise(board, engine=Engine(), now=t + 400)
print("retried", started)

s = trunkred.supervise(board, engine=Engine(), now=t + 800)
s = trunkred.supervise(board, engine=Engine(), now=t + 1200)
print("once", started)

# A fresh base-broken stop on the same card is a new transition.
pulls[0] = pull(1, "base-broken", ["ios-c"], 900.0)
s = trunkred.supervise(board, engine=Engine(), now=t + 1600)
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
from pullman import backends, sessions, state
state.adopt(pathlib.Path(sys.argv[1]) / "state-d")
print("name", sessions.session_name(sessions.TRUNK_RED_ID, sessions.TRUNK_RED_KIND))
print("parse", sessions.parse_name("rocket-trunk-red-lead"), sessions.parse_name("rocket-dev-red-lead"))
class Pool(backends.PoolPolicy):
    def __init__(self):
        self.killed = []
        self.held = [sessions.Session(n, *sessions.parse_name(n), 1.0)
                     for n in ("rocket-trunk-red-lead", "rocket-dev-red-lead", "rocket-pr-7")]
    def live(self): return self.held
    def kill(self, name): self.killed.append(name)
pool = Pool()
pool.reap(open_prs=set(), ttl=1.0, now=10_000.0)
print("reaped", pool.killed)
PY
)
expect "name rocket-trunk-red-lead" "the lead has one fixed name"
expect "parse ('trunk-red-lead', 'trunkred') ('dev-red-lead', 'devred')" "which parses back as the board's own, as does its name before the rename, so either terminal can be opened"
expect "reaped ['rocket-pr-7']" "a closed-PR or idle reap never takes the lead, under either name"

echo "== a lead started before the rename =="
OUT=$(py <<'PY'
import json, os, pathlib, sys
from pullman import account_moves, config, sessions, state, trunkred, workflow
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-e")
board = Board(config.load(str(work / "board.toml")))
board.snapshot = lambda **_: {"pulls": []}
pathlib.Path(os.environ["FAKE_CLAIMS"]).write_text(json.dumps(
    [{"id": "ios-a", "status": "confirmed", "half": "ios", "owner_alive": True, "targets": []}]))

WORKING = "────\n❯\n────\n  ⏵⏵ bypass permissions on\n⏺ Running the gate"
RESTING = "────\n❯\n────\n  ⏵⏵ bypass permissions on"
OLD, NEW = "rocket-dev-red-lead", "rocket-trunk-red-lead"

class Engine:
    def __init__(self, held):
        self.held, self.started, self.killed, self.prompts = held, [], [], []
    def available(self): return True
    def exists(self, name): return name in self.held
    def exited(self, name): return self.held[name]["ended"]
    def screen(self, name): return self.held[name]["view"]
    def silent_for(self, name): return self.held[name]["quiet"]
    def kill(self, name):
        self.killed.append(name)
        self.held.pop(name, None)
    def ensure(self, pr, cwd, command, kind):
        name = sessions.session_name(pr, kind)
        self.started.append(name)
        self.held[name] = {"ended": False, "view": WORKING, "quiet": 0.0}
        return name, True
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text, prefix=""):
        self.prompts.append(name)
        return True

def shown(*names):
    board._sessions_live = lambda: [sessions.Session(n, *sessions.parse_name(n), 1.0) for n in names]
    return board._trunk_red_panel(blocking=True).data["lead_session"]

t = 3_000_000.0
old_path = workflow.directory() / "dev-red.json"
old_path.parent.mkdir(parents=True, exist_ok=True)
old_path.write_text(json.dumps({"lead": {"spawns": [t - 100], "told": ["ios-a"], "told_at": t - 30}}))
eng = Engine({OLD: {"ended": False, "view": WORKING, "quiet": 0.0}})

s = trunkred.supervise(board, engine=eng, now=t)
print("adopted", eng.started, eng.killed, s["lead"], s["step"])
print("shown", shown(OLD))
eng.held[OLD].update(view=RESTING, quiet=120.0)
s = trunkred.supervise(board, engine=eng, now=t + 5)
print("old-record", s["step"], eng.prompts)
s = trunkred.supervise(board, engine=eng, now=t + 700)
print("nudged", s["step"], eng.prompts)

account_moves.claim(OLD)
moved = eng.held.pop(OLD)
s = trunkred.supervise(board, engine=eng, now=t + 700)
print("moving", eng.started, s["lead"], s["step"])
account_moves.release(OLD)
eng.held[OLD] = moved

eng.held[OLD]["ended"] = True
s = trunkred.supervise(board, engine=eng, now=t + 701)
print("replaced", eng.killed, eng.started, s["lead"])
print("shown", shown(NEW))
print("files", (workflow.directory() / "trunk-red.json").exists(),
      json.loads(old_path.read_text())["lead"]["spawns"] == [t - 100],
      trunkred.load()["lead"]["spawns"][-1] == t + 701)

eng.held[OLD] = {"ended": True, "view": RESTING, "quiet": 0.0}
s = trunkred.supervise(board, engine=eng, now=t + 702)
print("both", shown(OLD, NEW), s["lead"], eng.started)

account_moves.claim(NEW)
eng.held.pop(NEW)
s = trunkred.supervise(board, engine=eng, now=t + 703)
print("new-moving", eng.killed, eng.started, s["lead"], s["step"])
account_moves.release(NEW)
PY
)
expect "adopted [] [] working wait" "a lead still running under its old name is the lead: no second one starts and it is not ended"
expect "shown rocket-dev-red-lead" "and the page is handed its old name, so its terminal opens"
expect "old-record wait []" "the record under its old name is read, so a resting lead is not told again of a claim it knows"
expect "nudged nudge ['rocket-dev-red-lead']" "a resting old lead is nudged under its own name"
expect "moving [] moving wait" "an old lead killed mid account move is still the lead, so no second one starts in the gap"
expect "replaced ['rocket-dev-red-lead'] ['rocket-trunk-red-lead'] working" "then the ended old lead is ended for good and one lead starts under the new name"
expect "shown rocket-trunk-red-lead" "which the page is handed from then on"
expect "files True True True" "only the record under the new name is written, and it is the one read once it exists"
expect "both rocket-trunk-red-lead working ['rocket-trunk-red-lead']" "an old lead left beside the new one never takes the lead back, so no second start follows"
expect "new-moving ['rocket-dev-red-lead'] ['rocket-trunk-red-lead'] moving wait" "a new lead killed mid account move stays the lead beside an ended old one, so no second one starts in the gap"

if command -v node >/dev/null 2>&1; then
	echo "== the band line =="
	JS="$WORK/trunkred.js"
	cat >"$JS" <<'PAGEJS'
fmtShort = s => Math.round(s) + "s";
STATE = { project: { trunk: "main" } };
const show = (p, pulls) => { const l = trunkRedLine(p, pulls || [], 1000); console.log(l ? `${l.tone}|${l.text}` : "hidden"); };
show({ present: false, reason: "no [trunk_red] in the board config" });
show({ present: true, ok: false, error: "there is no scripts/trunk-red.py in /x" });
show({ present: true, data: { trunk: "main", claims: [], lead_enabled: true, supervisor: {} } });
show({ present: true, data: { trunk: "main", lead_enabled: true, supervisor: { lead: "working" },
  claims: [{ id: "a", status: "confirmed", fix_pr: 77 }, { id: "b", status: "suspected" }] } },
  [{ pr_run: { stop: "base-broken" } }]);
show({ present: true, data: { trunk: "main", lead_enabled: true, supervisor: { lead: "ended", next_spawn_at: 1060 },
  claims: [{ id: "a", status: "confirmed" }] } });
show({ present: true, data: { trunk: "main", claims: [], lead_enabled: true, supervisor: {} } }, [{ pr_run: { stop: "base-broken" } }]);
console.log("titles", trunkRedLine({ present: true, data: { trunk: "main", supervisor: {}, claims: [
  { id: "ci-ci", status: "suspected" }, { id: "a", status: "confirmed", owner_alive: false },
  { id: "b", status: "confirmed", owner_alive: true }] } }, [], 1000).title);
// The page with no [trunk_red] at all: no band button, and no word about it.
STATE = { project: { trunk: "main" }, features: {}, panels: {}, pulls: [] };
renderTrunkRed();
console.log("absent button", el("trunkred").hidden);
PAGEJS
	OUT=$(page_js "$JS" 2>&1)
	expect "hidden" "a board never configured for it says nothing in the band"
	expect "absent|main-red record not readable" "a configured record that cannot be read says so, never reads as green"
	expect "|main red · 2 claims (1 suspected) · lead working · fix #77 · 1 converge waiting" "a red trunk is one line naming it: claims, lead, fix PRs, waiting converges"
	expect "|main red · 1 claim · lead restarts in 60s" "a dead lead says when it comes back"
	expect "waiting|main fixed · 1 converge waiting" "a fixed trunk with converges still to restart says so"
	expect "titles Open claims: ci-ci (suspected), a (confirmed, owner gone), b (confirmed). " "only a claim whose owner died says owner gone, never one read from CI"
	expect "absent button true" "and without [trunk_red] the band draws no button"
else
	skip "node is not installed, so the band line cannot be driven"
fi

finish
