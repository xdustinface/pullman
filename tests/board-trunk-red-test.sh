#!/usr/bin/env bash
# A red trunk, as the board reads it and acts on it: the claim record read through
# the repo's own script, a task card per breakage kept at work until it is fixed, and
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
	"[dev_red]"*) expect "accepted" "an old [dev_red] table is an unknown key like any other, and loads" ;;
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
PY
)
expect "present True True main red main ['ios-a'] False" "open claims come through the script, a fixed or malformed one never does"

blame() {
	GIT_COMMITTER_DATE="1796637600 +0000" git -C "$CHECKOUT" -c user.name=t -c user.email=t@t commit -q --allow-empty -m "$1"
	git -C "$CHECKOUT" rev-parse HEAD
}
CLAIMS=""
for sha in "$(blame "feat: a wider sidebar (#402)")" "$(blame "Merge pull request #403 from x/y")" \
	"$(blame "fix #404 by hand")" "$(printf '%040d' 1)" "--all" ""; do
	CLAIMS="$CLAIMS,{\"id\":\"c$sha\",\"status\":\"confirmed\",\"broke_sha\":\"$sha\"}"
done
echo "[${CLAIMS#,}]" >"$FAKE_CLAIMS"
OUT=$(py <<'PY'
import pathlib, sys
from pullman import config, state
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-a")
board = Board(config.load(str(work / "board.toml")))
blamed = [c["broke"] for c in board._trunk_red_panel(blocking=True).data["claims"]]
print("blamed", [b and b["pr"] for b in blamed], blamed[0]["at"], blamed[0]["subject"])
PY
)
expect "blamed [402, 403, None, None, None, None] 1796637600.0 feat: a wider sidebar (#402)" "a claim names the change that broke the trunk, when this checkout knows it"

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
print("two", brief(two), two["created_at"] == 1796637600.0, two["confirmed_at"] == 1796638260.0, two["broke_sha"])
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
expect "two ci-ci:confirmed:3:3 True True s1" "failed runs in a row confirm it, dated and blamed from the first failure and confirmed at the second"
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
run = stamp(gate={"trunkRedClaims": ["ios-c"], "devRedClaims": []})
print("neutral", run["trunk_red_claims"])
run = stamp(pending=["claim not named: x"])
print("unnamed", run["trunk_red_claims"])
print("held", trunkred.held_by({"pr_run": run}, ["z", "y"]))
run = stamp(stop="ready", pending=["claimed as ios-a: x"])
print("ready", run["trunk_red_claims"], trunkred.waiting_on_trunk({"pr_run": run}))
PY
)
expect "pending ['ios-a', 'hooks-ktlint']" "the claim ids are read from the stop's pending line"
expect "gate ['android-b']" "and from the gate's own list when the stamp kept it"
expect "neutral ['ios-c']" "under either of its names"
expect "unnamed []" "a stop that named none carries none"
expect "held ['z', 'y']" "and then waits on every open claim rather than on nothing"
expect "ready [] False" "a run that did not stop base-broken waits on nothing"

echo "== a task card per breakage =="
config "$CHECKOUT" "$RED"$'\nlead = true\nttl = 0\nsession_env = { ROCKET_TRUNK_RED = "1", NOTE = "a b" }'
# Shared by the sections below: a board on its own state dir, and terminals that start nothing.
cat >"$WORK/fakes.py" <<'PY'
import json, os, pathlib, sys, threading
from pullman import (actions, backends, config, labels, sessions, settings, state, todos, trunkred,
                     workflow)
from pullman.actions import work as tasks
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
claims_file = pathlib.Path(os.environ["FAKE_CLAIMS"])
WORKING = "────\n❯\n────\n  ⏵⏵ bypass permissions on\n⏺ Running the gate"
RESTING = "────\n❯\n────\n  ⏵⏵ bypass permissions on"
TYPED = "────\n❯ wait, not yet\n────\n  ⏵⏵ bypass permissions on"
MENU = "Resume this session?\n❯ 1. Resume from summary\n  2. Resume full session\n\nEnter to confirm · Esc to cancel"

class Engine:
    """Terminals by name. Each is `[screen, seconds quiet, ended]`."""
    def __init__(self):
        self.held, self.started, self.commands, self.prompts, self.killed = {}, [], [], [], []
        self.fail = None
    def available(self): return True
    def live(self):
        return [sessions.Session(n, *p, 1.0) for n in self.held if (p := sessions.parse_name(n))]
    def exists(self, name): return name in self.held
    def exited(self, name): return self.held[name][2]
    def screen(self, name): return self.held[name][0]
    def silent_for(self, name): return self.held[name][1]
    def launched(self, name): return None, 1 << 30
    def touch(self, name): pass
    def kill(self, name):
        self.killed.append(name)
        self.held.pop(name, None)
    def ensure(self, pr, cwd, command, kind):
        if self.fail:
            raise sessions.SessionError(self.fail)
        name = sessions.session_name(pr, kind)
        if name in self.held and not self.held[name][2]:
            return name, False
        self.started.append((name, str(cwd)))
        self.commands.append(command)
        self.held[name] = [WORKING, 0.0, False]
        return name, True
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text, prefix=""):
        self.prompts.append((name, text))
        return True

eng = Engine()
backends.current = lambda: eng
pulls = []

def board_at(name):
    state.adopt(work / name)
    labels.LABELS_DIR = work / f"{name}-labels"
    labels.LABELS_DIR.mkdir()
    board = Board(config.load(str(work / "board.toml")))
    board.snapshot = lambda **_: {"pulls": pulls}
    board.opened_prs = lambda: {}
    return board

def claim(id, **more):
    return {"id": id, "status": "confirmed", "half": "ios", "targets": [], **more}
def claims(*items):
    claims_file.write_text(json.dumps([claim(i) if isinstance(i, str) else i for i in items]))
def name(card): return sessions.session_name(card["id"], "work")
def cards(): return sorted(todos.load(), key=lambda c: c["created_at"])
def steps(status): return [t["step"] for t in status["tasks"].values()]
def act(**payload): return tasks.todo_action(board.cfg.repo_root, payload)
t = 1_000_000.0
def tick(at):
    status = trunkred.supervise(board, engine=eng, now=t + at)
    for sending in threading.enumerate():
        if sending.name == "board-prompt":
            sending.join(5)
    return status
PY
cards_py() {
	{ cat "$WORK/fakes.py"; cat; } | py
}
OUT=$(cards_py <<'PY'
board = board_at("state-b")
claims()
s = tick(0)
print("none", len(cards()), len(eng.started), s["tasks"])

claims(claim("ios-a", targets=[{"kind": "test", "target": "sync"}, {"kind": "test", "target": "send"}]))
s = tick(1)
card = cards()[0]
print("appears", len(cards()), card["claims"], card["plain"], card["auto_title"], steps(s))
print("started", eng.started == [(name(card), str(board.trunk_red.checkout))], bool(card["started_at"]))
prompt = card["prompt"]
print("briefed", str(trunkred.brief()) in prompt, "only these: ios-a." in prompt, prompt.startswith("main is broken"),
      f"script: {board.trunk_red.script}." in prompt)
print("env", "ROCKET_TRUNK_RED=1 NOTE='a b'" in eng.commands[0])
plain = todos.add("something else")
act(action="start", id=plain["id"])
print("other env", "ROCKET_TRUNK_RED" in eng.commands[-1], "ROCKET_TRUNK_RED" in actions.claude._claude_launch(sessions.ASK_KIND))
todos.remove(plain["id"])
eng.started.pop()
s = tick(31)
print("alive", len(eng.started), steps(s), [x["state"] for x in s["tasks"].values()])

# It dies: back after a minute, then after two, then four.
first = workflow.claude_id(card["id"], "work")
eng.held[name(card)][2] = True
print("too-soon", steps(tick(40)), len(eng.started))
tick(61)
again = workflow.claude_id(card["id"], "work")
print("respawn-1", len(eng.started), again != first, first in eng.commands[-1])
eng.held[name(card)][2] = True
s = tick(120)
print("backoff-2", steps(s), s["tasks"][card["id"]]["next_spawn_at"] - (t + 61))
tick(182)
del eng.held[name(card)]
s = tick(300)
print("backoff-3", len(eng.started), s["tasks"][card["id"]]["next_spawn_at"] - (t + 182))
tick(430)
print("respawn-3", len(eng.started), len(cards()))

# At its prompt it is reminded, never restarted, and only after a while.
term = eng.held[name(card)]
term[:2] = RESTING, 120.0
print("rest-early", steps(tick(500)), len(eng.prompts))
print("rest-late", steps(tick(1100)), len(eng.prompts), "only these: ios-a." in eng.prompts[-1][1])
term[0] = TYPED
print("typed", steps(tick(1800)), len(eng.prompts))
term[0] = MENU
s = tick(1900)
print("menu", steps(s), s["tasks"][card["id"]]["state"], len(eng.prompts))

# A second breakage gets its own card while the first one shows a menu.
claims("ios-a", "hooks-b")
tick(1930)
print("second", len(cards()), cards()[1]["claims"], len(eng.started), "ios-a" in cards()[1]["prompt"])
s = tick(1960)
print("told apart", steps(s), len(eng.prompts))

# An unreadable record is never taken for a fixed trunk.
claims_file.write_text("not json")
s = tick(1990)
print("unreadable", bool(s["error"]), "open" in s, [todos.repairing(c) for c in cards()])
PY
)
expect "none 0 0 {}" "no card is made while nothing is broken"
expect "appears 1 ['ios-a'] True Fix main: ios, sync and 1 more ['spawn']" "a breakage gets one task card, named after the check and typed in without the [work] prefix"
expect "started True True" "whose session starts at once in the main checkout"
expect "briefed True True True True" "with the brief, its own claims, the trunk and the script"
expect "env True" "and session_env, each value quoted, so everything it runs inherits it"
expect "other env False False" "no other session gets that"
expect "alive 1 ['wait'] ['working']" "a working session is left alone"
expect "too-soon ['backoff'] 1" "one that died is not restarted inside its delay"
expect "respawn-1 2 True False" "then starts again on a new conversation, which cannot open on a menu"
expect "backoff-2 ['backoff'] 120.0" "a second death in the hour doubles the delay"
expect "backoff-3 3 240.0" "a third doubles it again, so a crash loop cannot start a session per tick"
expect "respawn-3 4 1" "and it is still the same card"
expect "rest-early ['wait'] 0" "a session at its prompt is not reminded at once"
expect "rest-late ['nudge'] 1 True" "and is after ten minutes, of its own claims"
expect "typed ['wait'] 1" "never over text somebody typed and did not send"
expect "menu ['wait'] asking 1" "nor at a menu, which would answer it"
expect "second 2 ['hooks-b'] 5 False" "a second breakage gets its own card and session, whatever the first one waits on"
expect "told apart ['wait', 'wait'] 1" "and the first session is not bothered with it"
expect "unreadable True False [True, True]" "an unreadable record finishes and starts nothing, and says why"

echo "== which card a claim belongs to =="
OUT=$(cards_py <<'PY'
from pullman import drivers
board = board_at("state-e")
claims(claim("a", broke_sha="abc1234"), claim("b", broke_sha="abc1234"), "c", "d")
s = tick(0)
print("grouped", [c["claims"] for c in cards()], sorted(steps(s)))
tick(30); tick(60)
print("one per tick", len(eng.started))

eng.held[name(cards()[0])][:2] = RESTING, 120.0
claims(claim("a", broke_sha="abc1234"), claim("b", broke_sha="abc1234"), claim("e", broke_sha="abc1234"), "c", "d")
tick(90)
print("joined", cards()[0]["claims"], len(cards()), [n == name(cards()[0]) and "a, b, e" in p for n, p in eng.prompts])

# The same claim blaming a later commit stays where it is.
claims(claim("a", broke_sha="def5678"), "c", "d")
tick(120)
print("newer sha", len(cards()))

# Parked and removed cards stay that way for as long as the claim is open.
c, d = cards()[1:3]
act(action="park", id=c["id"])
act(action="remove", id=d["id"], end=True)
before = len(eng.started)
s = tick(5000)
print("left alone", len(eng.started) - before, s["tasks"][c["id"]]["step"], len(cards()), d["id"] in s["tasks"])
# A message to the parked session resumes it in its view.
actions.pr_sessions.switch_view(board.cfg.repo_root, name(c), "terminal", eng, drivers.Drivers())
print("resumed", [x["parked"] for x in cards() if x["id"] == c["id"]], name(c) in eng.held)
act(action="park", id=c["id"])
act(action="start", id=c["id"], again=True)
print("taken up again", [x["parked"] for x in cards() if x["id"] == c["id"]], tick(5030)["tasks"][c["id"]]["step"])

# A claim that closes and comes back is a new breakage, also for a removed card.
claims(claim("a", broke_sha="def5678"), "c")
tick(5060)
claims(claim("a", broke_sha="def5678"), "c", "d")
tick(5090)
print("comes back", cards()[-1]["claims"], cards()[-1]["id"] != d["id"])

# Lost memory must not double the cards, which name their claims themselves.
record = workflow.directory() / trunkred.RECORD
record.unlink()
tick(5120)
print("forgotten", len(cards()))
record.write_text("{")
claims("z")
s = tick(5150)
print("broken record", "trunk-red.json" in s["error"], len(cards()), s["tasks"])
record.unlink()
(todos.state_dir() / "todos.json").write_text("{")
s = tick(5180)
print("broken cards", "todos.json" in s["error"], "waiting" in s["cards"])

# A claim can join a card before its first start, and between two sessions.
board = board_at("state-k")
a, b, e = (claim(i, broke_sha="abc1234") for i in "abe")
eng.fail = "no room"
claims(a)
tick(0)
eng.fail = None
def sent():
    text = (todos.state_dir() / "launch-prompts" / f"{cards()[0]['id']}-work.txt").read_text()
    return text.rpartition("only these: ")[2].partition(".")[0], text.count("replaces any earlier one"), "An earlier session" in text
claims(a, b)
tick(100)
print("joined early", *sent())
eng.held[name(cards()[0])][2] = True
claims(a, b, e)
tick(300)
print("joined between", *sent())
PY
)
expect "grouped [['a', 'b'], ['c'], ['d']] ['spawn', 'wait', 'wait']" "claims broken by one commit share a card, and claims that name none never do"
expect "one per tick 3" "one session starts per tick"
expect "joined ['a', 'b', 'e'] 3 [True]" "a later claim from the same commit joins the card, and its session is told at once"
expect "newer sha 3" "a claim keeps its card when it blames a later commit"
expect "left alone 0 parked 2 False" "a card the user parked or removed is not started or made again"
expect "resumed [False] True" "until the user resumes its session"
expect "taken up again [False] wait" "or starts it"
expect "comes back ['d'] True" "a claim that was fixed and comes back gets a new card"
expect "forgotten 3" "a lost record does not double the cards"
expect "broken record True 3 {}" "an unreadable one makes, starts and finishes nothing"
expect "broken cards True True" "and unreadable cards do not hold up the waiting converges"
expect "joined early a, b 1 False" "a claim that joins before the first start is named as the session's own"
expect "joined between a, b, e 1 True" "and so is one that joins before a restart"

echo "== the fix, and the end of a card =="
OUT=$(cards_py <<'PY'
board = board_at("state-f")
def pull(n, **more): return {"number": n, "state": "OPEN", "checks": "passed", "mergeable": "MERGEABLE", "branch": f"fix/{n}", **more}
def labelled(card, pr): (labels.LABELS_DIR / workflow.claude_id(card["id"], "work")).write_text(f"activity=pr\npr=#{pr}\n")
def of(status, card): return status["tasks"][card["id"]]

# Another live session looks after the fix already.
pulls[:] = [pull(77)]
eng.held["rocket-pr-77"] = [WORKING, 0.0, False]
claims(claim("ios-a", fix_pr=77))
print("elsewhere", len(cards()), tick(0)["elsewhere"], len(cards()))
claims(claim("ios-a", fix_pr=77, owner_alive=True))
eng.held.clear()
print("owner", tick(30)["elsewhere"])
# That session ended, so a card continues the fix.
eng.held["rocket-pr-77"] = [WORKING, 0.0, True]
claims(claim("ios-a", fix_pr=77))
s = tick(60)
card = cards()[0]
print("continued", s["elsewhere"], "already opened as #77" in card["prompt"], sorted(trunkred.repair_prs()))

term = eng.held[name(card)]
term[:2] = RESTING, 120.0
# The pull request's own session holds the card back while it works or asks, also in the background.
eng.held["rocket-pr-77"] = [WORKING, 0.0, False]
working = steps(tick(690))
eng.held["rocket-pr-77"][:2] = MENU, 900.0
asking = steps(tick(692))
eng.held["rocket-pr-77"][:2] = RESTING, 900.0
wrote, actions.pr_sessions.subagents_wrote = actions.pr_sessions.subagents_wrote, lambda *_: True
print("held", working, asking, steps(tick(694)), len(eng.prompts))
actions.pr_sessions.subagents_wrote = wrote
print("ready", steps(tick(700)), steps(tick(1400)), steps(tick(9000)), len(eng.prompts), of(tick(9030), card)["ready"])
pulls[:] = [pull(77, checks="failed")]
s = tick(9060)
print("failed", steps(s), of(s, card)["ready"], len(eng.prompts))
unready = []
for left in ({"checks": "running"}, {"review": "CHANGES_REQUESTED"}):
    pulls[:] = [pull(77, **left)]
    unready.append(of(tick(9090), card)["ready"])
print("unready", unready)
pulls[:] = []
print("gone", steps(tick(9700)), len(eng.prompts), sorted(trunkred.repair_prs()))
# A fix its session opened counts when the claim does not name it.
claims("ios-a")
pulls[:] = [pull(78)]
labelled(card, 78)
print("own", of(tick(9730), card)["ready"], sorted(trunkred.repair_prs()))
act(action="park", id=card["id"])
tick(9760)
print("parked", sorted(trunkred.repair_prs()))
act(action="start", id=card["id"], again=True)

# Fixed. The session gets time to report, and the card is finished once it rested.
claims()
term = eng.held[name(card)]
eng.killed.clear()
print("working on", steps(tick(10000)), eng.killed)
term[:2] = RESTING, 120.0
print("reports", steps(tick(10030)), steps(tick(10600)), eng.killed)
print("finished", steps(tick(10640)), eng.killed == [name(card)], bool(cards()[0]["finished_at"]), tick(10700)["tasks"])
claims("ios-a")
tick(10730)
print("new card", len(cards()), cards()[1]["claims"])

# One that waits on an answer, or holds unsent text, keeps its session.
other = cards()[1]
claims()
eng.held[name(other)][:2] = MENU, 900.0
print("asks", steps(tick(12000)), bool(cards()[1]["finished_at"]))
eng.held[name(other)][:2] = TYPED, 900.0
eng.killed.clear()
tick(12030); tick(12700)
print("kept", eng.killed, bool(cards()[1]["finished_at"]))

# A card that never started, because every start failed, goes with its claim.
eng.fail = "no room"
claims("ios-q")
s = tick(20000)
queued = cards()[-1]
print("no start", of(s, queued)["error"], steps(s), steps(tick(20030)))
claims()
tick(20060)
print("never started", queued["id"] in {c["id"] for c in cards()})

# Two cards on one fix never wake two writers.
board = board_at("state-j")
eng.fail = None
eng.held.clear()
eng.prompts.clear()
pulls[:] = [pull(77)]
claims(claim("a", fix_pr=77), claim("b", fix_pr=77))
s = tick(30000)
older, younger = cards()
print("shared", of(s, older)["step"], of(s, younger)["step"])
act(action="start", id=younger["id"])
for c in (older, younger):
    labelled(c, 77)
    eng.held[name(c)][:2] = RESTING, 900.0
s = tick(31000)
print("one writer", of(s, older)["step"], of(s, younger)["step"], [n == name(older) for n, _ in eng.prompts])
PY
)
expect "elsewhere 0 {'ios-a': '77'} 0" "a claim whose open fix has a live session gets no second one"
expect "owner {'ios-a': '77'}" "also when its owner runs outside the board"
expect "continued {} True ['77']" "a fix whose session ended is continued by a new card"
expect "held ['elsewhere'] ['elsewhere'] ['elsewhere'] 0" "whose session is not woken while another one works on the fix or asks"
expect "ready ['nudge'] ['wait'] ['wait'] 1 77" "beside an idle one, a fix that only waits for a person is brought up once, then left alone"
expect "failed ['nudge'] None 2" "until its checks fail"
expect "gone ['nudge'] 3 []" "or it closed and the claim is still open"
expect "unready [None, None]" "a fix does not wait for a person while its checks run or a review asks for changes"
expect "own 78 ['78']" "the pull request the session itself opened counts as the fix"
expect "parked []" "and a parked session looks after none"
expect "working on ['wait'] []" "a session still working after the fix is not ended"
expect "reports ['wait'] ['wait'] []" "nor one that just reported"
expect "finished ['finished'] True True {}" "after a rest it is ended and its card finished"
expect "new card 2 ['ios-a']" "a finished card is never used again"
expect "asks ['wait'] False" "a session that asks something keeps its card open"
expect "kept [] True" "one with unsent text stays as an ordinary task"
expect "no start the task could not be prepared: no room ['failed'] ['backoff']" "a start that fails says why and backs off"
expect "never started False" "and a card that never started goes once the trunk works"
expect "shared spawn elsewhere" "of two cards on one fix only the older one is started"
expect "one writer nudge elsewhere [True]" "and only that one is reminded when both rest"

echo "== in the agent view, and with every provider =="
OUT=$(cards_py <<'PY'
from pullman import account_moves, agent_driver
board = board_at("state-h")
class Drivers:
    """The board's drivers, each session with a state and how long it was quiet."""
    def __init__(self): self.at, self.sent, self.joining, self.ended = {}, [], set(), []
    def facts(self, now): return dict(self.at)
    def live(self): return [sessions.Session(n, *sessions.parse_name(n), 1.0) for n in self.at]
    def unjoined(self): return [sessions.Session(n, *sessions.parse_name(n), 1.0) for n in self.joining]
    def rejoining(self, name): return name in self.joining
    def running(self, name): return self if name in self.at else None
board.drivers = drivers = Drivers()
seen = []
tasks.start_repair = lambda root, card, note, drivers: seen.append((card, bool(note))) or todos.mark_started(card, sessions.session_name(card, "work"))
trunkred.error_retry.send_claimed = lambda server, engine, name, driven, text, label: (seen.append(("prompt", driven)), account_moves.release(name))
claims("ios-a")
tick(0)
card = cards()[0]
me = name(card)
def at(when, state, quiet=0.0):
    drivers.at = {me: (state, quiet)}
    s = tick(when)["tasks"][card["id"]]
    return s["state"], s["step"]
print("driven", at(30, "starting"), at(60, "working"), at(900, "waiting_input", 500.0), at(930, "idle", 30.0))
print("rests", at(960, "idle", 200.0), at(2000, "error", 200.0), seen[1:])
drivers.at, drivers.joining = {}, {me}
print("rejoining", tick(3000)["tasks"][card["id"]]["state"])
drivers.joining = set()
account_moves.claim(me)
print("moving", tick(3030)["tasks"][card["id"]]["state"], len(seen))
account_moves.release(me)
tick(3060)
print("restarted", seen[-1] == (card["id"], True))

pairs = agent_driver.board_env_pairs
print("env", pairs(me)[-2:], len(pairs("rocket-work-ffffffffffff")), len(pairs("rocket-pr-7")), pairs()[-1][0])
print("codex", "ROCKET_TRUNK_RED=1" in actions.claude._codex_launch(session=me), "ROCKET" in actions.claude._codex_launch(session="rocket-pr-7"))
print("claude", "ROCKET_TRUNK_RED=1" in actions.claude.claude_argv("work", None, me))

from pullman import agents
print("any model", [settings._valid_pick("job_trunkred", m) for m in ("opus", "codex:gpt-6-sol", agents.NEON, "nonsense")])
PY
)
expect "driven ('working', 'wait') ('working', 'wait') ('asking', 'wait') ('working', 'wait')" "a session in the agent view is read from its driver, and a pause is not rest"
expect "rests ('resting', 'nudge') ('resting', 'nudge') [('prompt', True), ('prompt', True)]" "one at rest, or stopped on an error, is reminded through its driver"
expect "rejoining moving" "one the board has yet to rejoin after a restart is not started twice"
expect "moving moving 3" "nor one that changes accounts"
expect "restarted True" "and one that is gone starts again, told that there was an earlier one"
expect "env [('ROCKET_TRUNK_RED', '1'), ('NOTE', 'a b')] 3 3 PULLMAN_STATE_DIR" "session_env reaches the agent view of a repair, and no other session"
expect "codex True False" "Codex in a terminal gets it too"
expect "claude True" "and Claude in the agent view"
expect "any model [True, True, True, False]" "a repair runs on any model a task can"

OUT=$(cards_py <<'PY'
from pullman import accounts, agents
from pullman.accounts import store
def repairing(at, model, drivers=None):
    """Breaks the trunk on a fresh board whose repairs run on `model`."""
    board = board_at(at)
    board.drivers = drivers
    settings.set_personal("repo", {"job_trunkred": model})
    claims("ios-a")
    return board

board = repairing("state-l", "codex:gpt-6-luna")
def sent():
    return [p.read_text() for p in (todos.state_dir() / "launch-prompts").glob(f"{card['id']}-work-*.txt")]
def on_codex(): return " codex " in eng.commands[-1] and " -m gpt-6-luna " in eng.commands[-1]
s = tick(0)
card = cards()[0]
print("codex", steps(s), on_codex(), sent() == [card["prompt"]])
# Codex names its conversation once it runs. A restart must not resume it.
workflow.set_claude_id(card["id"], "work", "codex:11111111-1111-7111-8111-111111111111")
actions.claude.conversation_cwd = lambda *_, **__: board.trunk_red.checkout
eng.held[name(card)][2] = True
print("codex again", steps(tick(100)), on_codex(), " resume " in eng.commands[-1],
      sorted("An earlier session" in text for text in sent()))

class Drivers:
    """The board's drivers, which record each launch and run nothing."""
    def __init__(self): self.launches = []
    def facts(self, now): return {}
    def live(self): return []
    def unjoined(self): return []
    def rejoining(self, name): return False
    def running(self, name): return None
    def launch(self, name, agent, cwd, conversation, model, mode, prompt, **_):
        self.launches.append((name, agent, conversation, model, prompt))
google = Drivers()
accounts.in_use = lambda provider: store.InUse(store.Account(provider, "antigravity-0a1b2c"))
accounts.prepare = lambda account: None
board = repairing("state-m", agents.NEON, google)
s = tick(0)
card = cards()[0]
print("google", steps(s), google.launches == [(name(card), agents.ANTIGRAVITY, None, agents.NEON, card["prompt"])])
workflow.set_claude_id(card["id"], "work", agents.ANTIGRAVITY_PREFIX + "conv-17")
print("google again", steps(tick(100)), google.launches[-1][1:3], "An earlier session" in google.launches[-1][4])

board = repairing("state-n", agents.NEON)
s = tick(0)
print("google in a terminal", steps(s), [x["error"] for x in s["tasks"].values()])
PY
)
expect "codex ['spawn'] True True" "a repair on a Codex model starts Codex in a terminal on the card's prompt"
expect "codex again ['spawn'] True False [False, True]" "and restarts it on a new conversation"
expect "google ['spawn'] True" "one on Antigravity starts in the agent view on the same prompt"
expect "google again ['spawn'] ('antigravity', None) True" "and restarts on a new conversation too"
expect "google in a terminal ['failed'] ['Google Antigravity requires Agent view']" "without the agent view it says what it needs"

echo "== a board upgraded while its old lead runs =="
OUT=$(cards_py <<'PY'
board = board_at("state-g")
eng.held["rocket-trunk-red-lead"] = [MENU, 90000.0, False]
trunkred.store({"lead": {"spawns": [1.0]}, "woken": {"5": "x"}})
claims("ios-a")
tick(0)
print("old lead", eng.killed, len(eng.started), sorted(trunkred.load()))
print("parse", sessions.parse_name("rocket-trunk-red-lead"))
PY
)
expect "old lead ['rocket-trunk-red-lead'] 1 ['owned', 'sweep', 'tasks', 'woken']" "the session that fixed every claim is ended before a card starts"
expect "parse None" "and its name means nothing to the board any more"

echo "== converges waiting on the trunk =="
OUT=$(py <<'PY'
import json, os, pathlib, sys
import pullman.actions.common
import pullman.actions.pr_sessions
from pullman import actions, agent_driver, config, drivers, sessions, state, trunkred, workflow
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
board.drivers = drivers.Drivers()

class Engine:
    def available(self): return True
    def live(self): return []
    def exists(self, name): return "-pr-" in name
    def exited(self, name): return False
    def screen(self, name): return "⏺ busy"
    def silent_for(self, name): return 0.0

started, refuse, seen_drivers, models = [], {"on": False}, [], []
real_refusal = actions.pr_sessions.refuse_busy_replace
def fake_start(root, payload, cwd=None, pulls=None, **kw):
    if refuse["on"]:
        if refuse["on"] == "busy":
            real_refusal(payload["pr"], "review", Engine(), False)
        raise actions.common.ActionError("#2's review session is already in that worktree", 409)
    started.append((payload["pr"], payload["action"], str(cwd)))
    models.append(payload.get("model", "none"))
    seen_drivers.append(kw.get("drivers") is board.drivers)
actions.pr_sessions.session_action = fake_start
trunkred.work.start_repair = lambda *_: None

t = 2_000_000.0
claims("ios-a", "ios-b")
s = trunkred.supervise(board, engine=Engine(), now=t)
print("held", started, sorted(s["cards"]["waiting"]))

claims("ios-b")
s = trunkred.supervise(board, engine=Engine(), now=t + 30)
print("named-fixed", started, sorted(s["cards"]["waiting"]))
print("drivers", seen_drivers)

refuse["on"] = True
claims()
s = trunkred.supervise(board, engine=Engine(), now=t + 60)
print("refused", started, s["cards"]["refused"])
refuse["on"] = "busy"
s = trunkred.supervise(board, engine=Engine(), now=t + 361)
print("busy", s["cards"]["refused"])
refuse["on"] = False
s = trunkred.supervise(board, engine=Engine(), now=t + 700)
print("retried", started)

s = trunkred.supervise(board, engine=Engine(), now=t + 800)
s = trunkred.supervise(board, engine=Engine(), now=t + 1200)
print("once", started)

# A fresh base-broken stop on the same card is a new transition.
pulls[0] = pull(1, "base-broken", ["ios-c"], 900.0)
s = trunkred.supervise(board, engine=Engine(), now=t + 1600)
print("again", started)

def restart(at, meta, cid="codex:run"):
    path = agent_driver.meta_path(sessions.session_name("1", "converge"))
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(meta if isinstance(meta, str) else json.dumps(meta))
    workflow.set_claude_id("1", "converge", cid)
    pulls[0] = pull(1, "base-broken", ["ios-c"], at)
    trunkred.supervise(board, engine=Engine(), now=t + at)
    return models[-1]

run = {"conversation": "codex:run", "model": "codex:gpt-5"}
print("models", restart(2000.0, run), restart(2400.0, run, "claude-run"),
      restart(2800.0, {**run, "model": "unknown"}), restart(3200.0, "{"), len(models))
PY
)
expect "held [] ['1', '2']" "nothing restarts while a card's claims are open, and an unnamed stop waits on every claim"
expect "named-fixed [('1', 'converge', '$WORK')] ['2']" "a card is restarted through the converge action in its worktree once its own claims are fixed"
expect "drivers [True]" "with the board's drivers, so it sees and replaces the agent-view sessions in that worktree"
expect "refused [('1', 'converge', '$WORK')] {'2': \"#2's review session is already in that worktree\"}" "a restart the action refuses is not counted, and says why"
expect "busy {'2': \"#2's review session is busy: it is working\"}" "a busy session is the reason alone, with no advice to press what nobody pressed"
expect "retried [('1', 'converge', '$WORK'), ('2', 'converge', '$WORK')]" "so it is tried again on the next sweep"
expect "once [('1', 'converge', '$WORK'), ('2', 'converge', '$WORK')]" "and each stop is restarted exactly once, never in a loop"
expect "again [('1', 'converge', '$WORK'), ('2', 'converge', '$WORK'), ('1', 'converge', '$WORK')]" "a later base-broken stop on the same card is a new transition"
expect "models codex:gpt-5 none none none 7" "a restart keeps the model of the last run, and an older, unknown or unreadable one is left out"

if command -v node >/dev/null 2>&1; then
	echo "== what the page shows =="
	JS="$WORK/trunkred.js"
	cat >"$JS" <<'PAGEJS'
Date.now = () => 1000_000;
FETCHED_AT = 1000;
const text = html => html.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
const claim = (id, extra) => ({ id, status: "confirmed", half: "web", targets: [{ target: `${id}.spec` }], ...extra });
const card = (id, claims, extra) => ({ id, prompt: "p", title: `Fix ${id}`, claims, session: `rocket-work-${id}`, running: false, started_at: 1, created_at: 1, ...extra });
const board = (claims, todos = [], data = {}, pulls = []) => {
  WFLOW = {}; WORK_CARDS = {}; WORK_ATTENTION = {}; WORK_WAITS = {};
  STATE = { now: 1000, project: { trunk: "main" }, features: {}, todos, pulls,
    panels: { trunk_red: { present: true, ok: true, data: { trunk: "main", claims, lead_enabled: true, supervisor: {}, ...data } } } };
};
const badge = name => { const s = trunkState(); console.log(name, s ? `${s.tone}|main ${s.word}` : "nothing", "|", s ? s.why : ""); };
const column = (name, searching = false) => console.log(name, text(trunkColumn(STATE.todos, searching)) || "nothing");

board([]); STATE.panels.trunk_red = { present: false, reason: "no [trunk_red]" };
badge("unwatched"); column("unwatched column"); console.log("unwatched bar", trunkBadge() === "");
STATE.panels.trunk_red = { present: true, ok: false, error: "there is no script" };
badge("unread");
board([]); badge("green"); column("green column");
board([claim("a", { status: "suspected" })]); badge("suspected");
board([claim("a"), claim("b", { status: "suspected" })]); badge("no task yet");
board([claim("a")], [card("c1", ["a"], { running: true })]); badge("running");
board([claim("a")], [card("c1", ["a"])], { supervisor: { error: "no claude" } }); badge("refused");
board([claim("a")], [card("c1", ["a"], { parked: true })]); badge("parked"); column("parked column");
board([claim("a")], [], { supervisor: { elsewhere: { a: 9 }, open: ["a"] } }); badge("elsewhere"); column("elsewhere column");

// What caused it, and what waits for it.
const broke = { sha: "abcdef0123456", at: 400, subject: "feat: x", pr: 12 };
board([claim("a", { broke }), claim("b", { broke })], [card("c1", ["a", "b"])],
  { supervisor: { tasks: { c1: { step: "backoff", next_spawn_at: 1600 } } } }, [{ number: 5 }, { number: 6 }, { number: 7 }]);
WFLOW = { 5: { converge: { stop: "base-broken", trunk_red_claims: ["a"] } }, 6: { converge: { stop: "base-broken", trunk_red_claims: [] } },
  7: { converge: { stop: "base-broken", trunk_red_claims: ["fixed-long-ago"] } } };
console.log("cause", text(trunkCause(trunkClaims())));
console.log("held", STATE.pulls.map(heldByTrunk).join(), gateStep(STATE.pulls[0]).word, gateStep(STATE.pulls[2]).word === "on hold");
console.log("backoff", trunkTaskState(STATE.todos[0]).word);
board([claim("a", { broke: { ...broke, pr: null, subject: "<img>" } })]);
console.log("no pull", text(trunkCause(trunkClaims())), trunkCause(trunkClaims()).includes("<img>"));

// A breakage without a card.
board([claim("a", { targets: [{ target: "x<b>" }, { target: "y" }] })]);
column("loose"); column("searching", true);
STATE.panels.trunk_red.data.supervisor = { open: ["a"] }; column("removed");
STATE.panels.trunk_red.data.lead_enabled = false; column("by hand");

// The fix that waits for the reader.
const pr = { number: 9, title: "fix: wait for the layout", state: "OPEN" };
board([claim("a")], [card("c1", ["a"])], { supervisor: { tasks: { c1: { step: "wait", ready: 9 } } } }, [pr]);
let holds = "";
mergeHolds = () => holds;
badge("ready");
const need = prNeed(pr);
console.log("need", needGroup(need), need.trunk, text(needsColumn([{ pr, need }])));
console.log("button", /data-fix="9"/.test(fixButton(pr)), "fixMerge", fixButton(pr).includes("data-fix-merge"), text(fixButton(pr)));
holds = "1 check fails"; console.log("held button", fixButton(pr).includes("data-fix-merge"), text(fixButton(pr)));
STATE.todos[0].running = true; console.log("still at work", fixOnPR(pr) === undefined);
STATE.todos[0].running = false; STATE.panels.trunk_red.data.claims = []; console.log("already fixed", fixOnPR(pr) === undefined);

// Presses on the fix inside its card.
const did = [], boardClick = document.listeners.click.find(fn => String(fn).includes("openMention"));
openAndMerge = n => did.push(`merge ${n}`); openPRView = n => did.push(`open ${n}`); todoAction = () => did.push("session");
const press = (dataset, detail = 1) => boardClick({ type: "click", button: 0, detail, preventDefault() {},
  target: { dataset, closest: q => (q === "[data-fix]" || q === "[data-todo]" ? { dataset } : null) } });
press({ fix: "9", fixMerge: "" }); press({ fix: "9", fixMerge: "" }, 2); press({ fix: "9" });
console.log("pressed", did.join());
PAGEJS
	OUT=$(page_js "$JS" 2>&1)
	expect "unwatched nothing | " "a board never configured for it says nothing about the trunk's health"
	expect "unwatched column nothing" "and has no column for it"
	expect "unwatched bar true" "and no mark in the top bar"
	expect "unread idle|main not known | there is no script" "a record that cannot be read never reads as working"
	expect "green ok|main works | Nothing is known to be broken." "a working trunk says so"
	expect "green column nothing" "and takes no column"
	expect "suspected bad|main may be broken | a (not confirmed)" "a breakage nobody confirmed only may be one"
	expect "no task yet bad|main broken | a, b (not confirmed)" "one without a task is not called being fixed"
	expect "running bad|main broken, being fixed | a" "a task at work is"
	expect "refused bad|main broken | a" "a task that cannot start is not"
	expect "parked bad|main broken | a" "nor is one the reader parked"
	expect "elsewhere bad|main broken, being fixed | a" "a fix of another session counts"
	expect "elsewhere column Fixing main 1 web, a.spec Another session fixes it" "and its breakage says who has it"
	expect "cause Broken since #12, merged 10m ago Holds up #5 and #6" "a card names the change that broke the trunk once, and the pull requests that wait"
	expect "held true,true,false on hold false" "only a pull request whose breakage is still open is on hold"
	expect "backoff Starts again in 10m" "a task that waits before its next start says for how long"
	expect "no pull Broken since abcdef012, merged 10m ago false" "a commit without a pull request goes by its hash, its subject escaped"
	expect "loose Fixing main 1 web, x&lt;b&gt; and 1 more Gets a task shortly" "a new breakage shows before it has a task"
	expect "searching nothing" "but not among search results"
	expect "removed Fixing main 1 web, x&lt;b&gt; and 1 more You removed its task" "one whose task was removed says so"
	expect "by hand Fixing main 1 web, x&lt;b&gt; and 1 more Broken" "and a board that starts no tasks promises none"
	expect "ready warn|main broken, needs you | a" "a fix that is ready needs the reader"
	expect "need fix main Fixes for main to merge 1 Wait for the layout #9 The fix is open and nothing more is left for its session. Merge #9" "and leads Needs you with its own button"
	expect "button true fixMerge true Merge #9" "which merges it"
	expect "held button false Review #9" "or only opens it while something holds the merge"
	expect "still at work true" "a session at work keeps its fix"
	expect "already fixed true" "a fix for what works again asks for nothing"
	expect "pressed merge 9,open 9" "a press acts on the fix, never on the card around it, and a double press once"
else
	skip "node is not installed, so the page cannot be driven"
fi

finish
