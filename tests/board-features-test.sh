#!/usr/bin/env bash
# Every feature is optional (features.py, config.py). A section's presence turns
# its feature on and `enabled = false` turns it off, the snapshot sends the map,
# and a board configured with only a name and a GitHub repo draws only that.
#
# Configs are parsed and snapshots built in-process against a throwaway
# checkout. Nothing here starts a server or a session.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
mkdir -p "$WORK/repo"
git -C "$WORK/repo" init -q

expect() {
	if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

# Runs <python> with `load(toml)` parsing a config for the throwaway checkout.
py() {
	PYTHONPATH="$BOARD" python3 - "$WORK" "$FIXTURES" 2>&1 <<PY
import pathlib, sys
import config, features, sessions, state
work = pathlib.Path(sys.argv[1])
fixtures = pathlib.Path(sys.argv[2])
state.adopt(work / "state")
def load(text):
    path = work / "repo" / ".board.toml"
    path.write_text(text)
    return config.load(str(path))
def on(cfg):
    return sorted(k for k, v in features.of(cfg).items() if v is True)
$1
PY
}

section "the features map follows the config"

OUT=$(py '
minimal = load("name = \"rocket\"\n[github]\nrepo = \"acme/rocket\"\n")
print("minimal", on(minimal))
legacy = config.load(str(fixtures / "legacy-board.toml"), cwd=work / "repo")
print("legacy", on(legacy))
')
expect "minimal ['github']" "a config with only a name and [github] turns on the merge queue and nothing else"
expect "legacy ['accounts', 'app_run', 'appruns', 'converge', 'coordinator', 'dev_red', 'fix', 'gate', 'github', 'lanes', 'leases', 'machine', 'merge', 'processes', 'providers', 'rebase', 'review', 'work_prefix', 'worktrees']" \
	"a full config turns on every section it names"

OUT=$(py '
for section, body in (
    ("github", "repo = \"acme/rocket\""),
    ("worktrees", ""),
    ("processes", ""),
    ("appruns", "dir = \"runs\""),
    ("accounts", "command = \"acct.sh\""),
    ("dev_red", ""),
    ("coordinator", ""),
):
    present = on(load(f"name = \"rocket\"\n[{section}]\n{body}\n"))
    off = on(load(f"name = \"rocket\"\n[{section}]\nenabled = false\n{body}\n"))
    print(section, section in present, section in off)
pool = "[[pools]]\nkind = \"slots\"\nname = \"lanes\"\ndir = \"s\"\ntotal = 2\n"
print("pool", on(load("name = \"rocket\"\n" + pool)), on(load("name = \"rocket\"\n" + pool + "enabled = false\n")))
try:
    load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\nenabled = \"no\"\n")
except config.ConfigError as exc:
    print("bad enabled", "enabled must be true or false" in str(exc))
')
for section in github worktrees processes appruns accounts dev_red coordinator; do
	expect "$section True False" "[$section] is on when present and off with enabled = false"
done
expect "pool ['lanes', 'machine'] []" "a pool entry follows the same rule, and the machine panel with it"
expect "bad enabled True" "an enabled flag that is not a boolean is refused rather than guessed at"

section "the snapshot carries it"

OUT=$(py '
import snapshot
board = snapshot.Board(load("name = \"rocket\"\n"))
snap = board.snapshot(blocking=True)
print("bare", sorted(k for k, v in snap["features"].items() if v))
print("same", snap["features"] == features.of(board.cfg))
board.close()
')
expect "bare []" "a board with only a name has every feature off"
expect "same True" "and the snapshot sends the map the config builds"

section "[actions] and [work]: the commands the buttons type"

OUT=$(py '
minimal = load("name = \"rocket\"\n")
print("none", minimal.actions.commands, minimal.work.prefix)
preset = load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\n")
print("preset", sorted(preset.actions.commands.items()))
mixed = load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\nmerge = \"\"\nfix = \"/fix-all {branch}\"\n[work]\nprefix = \"/plan \"\n")
print("mixed", sorted(mixed.actions.commands), mixed.actions.command("fix"), repr(mixed.work.prefix))
print("mixed on", on(mixed))
only = load("name = \"rocket\"\n[actions]\nreview = \"/look {pr}\"\n")
print("only", on(only))
for bad, what in (("preset = \"nope\"", "preset"), ("review = \"/look {head}\"", "field"), ("review = 3", "type")):
    try:
        load("name = \"rocket\"\n[actions]\n" + bad + "\n")
        print("accepted", what)
    except config.ConfigError as exc:
        print("refused", what)
legacy = config.load(str(fixtures / "legacy-board.toml"), cwd=work / "repo")
print("legacy", sorted(legacy.actions.commands.items()), repr(legacy.work.prefix))
print("legacy on", all(features.of(legacy)[k] for k in config.ACTION_KEYS + ("work_prefix",)))
newer = load((fixtures / "legacy-board.toml").read_text() + "\n[work]\nprefix = \"/go \"\n")
print("opted out", newer.actions.commands, repr(newer.work.prefix))
')
expect "none {} None" "with no [actions] or [work], no button types a command and no prefix is offered"
expect "preset [('converge', '/converge'), ('fix', '/fix'), ('merge', '/merge {pr}'), ('rebase', '/rebase {base}'), ('review', '/check {pr}')]" \
	"the claude-toolbox preset fills in the five commands, rebasing onto the PR's own base"
expect "mixed ['converge', 'fix', 'rebase', 'review'] /fix-all {branch} '/plan '" "a key beside the preset overrides it, and an empty one removes its button"
expect "mixed on ['converge', 'fix', 'rebase', 'review', 'work_prefix']" "and the features map follows"
expect "only ['review']" "a single command turns on a single button"
for what in preset field type; do
	expect "refused $what" "an [actions] $what that cannot be typed is refused"
done
expect "legacy [('converge', '/converge'), ('fix', '/fix'), ('merge', '/merge {pr}'), ('rebase', '/rebase {base}'), ('review', '/check {pr}')] '/pr '" \
	"a config written before [actions] keeps the toolbox commands and the /pr prefix"
expect "legacy on True" "so every button it drew before is still drawn"
expect "opted out {} '/go '" "naming any of the new sections opts a config out of those defaults"

OUT=$(py '
import actions.common, actions.pr_sessions, actions.work, todos
from pathlib import Path
sessions.adopt("rocket")
class Engine:
    sent = None
    def available(self): return True
    def live(self): return []
    def exists(self, name): return False
    def launched(self, name): return (None, None)
    def ensure(self, pr, cwd, cmd, kind): return (f"rocket-pr-{pr}", True)
    def restart(self, pr, cwd, cmd, kind): return f"rocket-pr-{pr}-{kind}"
    def wait_until_ready(self, name, timeout): return True
    def send(self, name, text): self.sent = text
    def send_prompt(self, name, prompt, lead): self.sent = lead + prompt; return True
pulls = [{"number": 7, "branch": "feat/x", "base": "dev"}]
toolbox = config.ActionsConfig(config.ACTION_PRESETS["claude-toolbox"])
tree = work / "repo"
for action in ("review", "fix", "rebase", "merge"):
    engine = Engine()
    actions.pr_sessions.session_action(tree, {"pr": "7", "action": action}, cwd=tree, engine=engine, pulls=pulls, actions=toolbox)
    print(action, engine.sent)
branchy = config.ActionsConfig({"rebase": "/sync {branch} onto {base}"})
engine = Engine()
actions.pr_sessions.session_action(tree, {"pr": "7", "action": "rebase"}, cwd=tree, engine=engine, pulls=pulls, actions=branchy)
print("branch", engine.sent)
for label, acts, wanted in (("unset", config.ActionsConfig(), pulls), ("unknown base", toolbox, [])):
    engine = Engine()
    try:
        actions.pr_sessions.session_action(tree, {"pr": "7", "action": "rebase"}, cwd=tree, engine=engine, pulls=wanted, actions=acts)
        print(label, "ran")
    except actions.common.ActionError as exc:
        print(label, exc.status, engine.sent)
engine = Engine()
actions.pr_sessions.session_action(tree, {"pr": "7", "action": "open"}, cwd=tree, engine=engine, pulls=pulls)
print("open", engine.sent)
actions.work.backends.current = lambda: engine
for prefix in ("/pr ", None):
    item = todos.add("ship the search page")
    engine.sent = None
    res, _ = actions.work.todo_action(tree, {"action": "start", "id": item["id"]}, prefix=prefix)
    print("work", repr(prefix), engine.sent, "|", res.message)
')
expect "review /check 7" "Review types the review command with the PR number"
expect "fix /fix" "Fix types its command"
expect "rebase /rebase dev" "Rebase onto {base} types the PR's own base branch"
expect "merge /merge 7" "Merge types its command"
expect "branch /sync feat/x onto dev" "{branch} is the PR's own branch"
expect "unset 404 None" "an action with no command is refused before anything is typed"
expect "unknown base 409 None" "a template naming a branch the board has not read is refused rather than typed half-filled"
expect "open None" "the plain Claude button needs no command"
expect "work '/pr ' /pr ship the search page | started — /pr is planning" "new work types the configured prefix before the prompt"
expect "work None ship the search page | started — Claude has the prompt" "and with no prefix the prompt goes in verbatim"

section "[gate]: what Run gate runs and how artifacts are read"

OUT=$(py '
full = load("""name = "rocket"
[gate]
run = "make check"
dir = ".checks"
labels = ["unit", "lint"]
copy_command = "make check  # in {worktree}"
verify_command = "make verify {worktree}"
tier_script = "tools/tier.sh"
tiered_labels = ["unit"]
push_subset_label = "lint"
blocked_exit = 75
superseded_exit = 76
""")
g = full.gate
print("full", g.run, g.dir, g.labels, g.copy_command, g.verify_command, g.tier_script == (work / "repo").resolve() / "tools/tier.sh", g.tiered_labels, g.push_subset_label, g.blocked_exit, g.superseded_exit)
print("full on", features.of(full)["gate"])
plain = load("name = \"rocket\"\n[gate]\nlabels = [\"test\"]\n")
g = plain.gate
print("plain", g.run, g.dir, g.labels, g.tier_script, g.tiered_labels, g.push_subset_label, g.blocked_exit, g.superseded_exit)
print("plain on", features.of(plain)["gate"])
print("off", load("name = \"rocket\"\n[gate]\nenabled = false\nrun = \"x\"\n").gate)
print("absent", load("name = \"rocket\"\n[worktrees]\n").gate)
legacy = config.load(str(fixtures / "legacy-board.toml"), cwd=work / "repo")
g = legacy.gate
print("legacy", g.run, g.dir, g.labels, g.copy_command, g.verify_command)
print("legacy rules", g.tier_script == fixtures.resolve() / "scripts/gate-tier.sh", g.tiered_labels, g.push_subset_label, g.blocked_exit, g.superseded_exit)
mixed = load((fixtures / "legacy-board.toml").read_text() + "\n[actions]\npreset = \"claude-toolbox\"\n")
g = mixed.gate
print("mixed", g.run, g.labels, g.tier_script, g.blocked_exit)
for bad in ("blocked_exit = 0", "blocked_exit = \"70\"", "labels = \"unit\"", "run = 3"):
    try:
        load("name = \"rocket\"\n[gate]\n" + bad + "\n")
        print("accepted", bad)
    except config.ConfigError:
        print("refused")
')
expect "full make check .checks ('unit', 'lint') make check  # in {worktree} make verify {worktree} True ('unit',) lint 75 76" "every [gate] key is read"
expect "full on True" "and a run command turns on the Run gate button"
expect "plain None .gate-runs ('test',) None () None None None" "unset tier and exit keys mean plain pass and fail"
expect "plain on False" "and a gate with no run command draws no Run gate button"
expect "off None" "[gate] enabled = false turns the gate off"
expect "absent None" "a board with worktrees but no gate requires no labels"
expect "legacy just gate .gate-runs ('ios', 'hooks', 'android') just gate   # in {worktree} bash scripts/gate-verify.sh --dir {worktree} ios hooks android" \
	"an older config's [worktrees] gate keys are still read, and it keeps running the gate it ran"
expect "legacy rules True ('ios', 'android') hooks 70 71" "and it keeps the tier, push and exit rules it was judged by, the tier script under the repo"
expect "mixed None ('ios', 'hooks', 'android') None None" "a config that opts into the new sections reads the old keys without those defaults"
[ "$(printf '%s\n' "$OUT" | grep -c '^refused$')" = 4 ] && pass "a [gate] value of the wrong kind is refused" || fail "gate refusals: $OUT"

OUT=$(py '
from providers.worktrees import WorktreeProvider
art = {"tree_hash": "h", "exit_code": 0, "command": "pre-commit run --hook-stage pre-push", "gate_tier": "fast"}
def judge(gate, label):
    provider = WorktreeProvider(work / "repo", config.WorktreeConfig(), "main", gate)
    run = provider._judge_label(str(work / "repo"), label, [art], "h", "head")
    return run.verdict, run.tier
plain = config.GateConfig(labels=("hooks",))
print("plain", judge(plain, "hooks"))
pushy = config.GateConfig(labels=("hooks",), push_subset_label="hooks", run="make gate")
print("push", judge(pushy, "hooks"), WorktreeProvider(work, config.WorktreeConfig(), "main", pushy)._judge_label(str(work), "hooks", [art], "h", "head").detail.endswith("run `make gate`"))
tiered = config.GateConfig(labels=("ios",), tiered_labels=("ios",))
print("tiered", judge(tiered, "ios"))
')
expect "plain ('verified', None)" "without tier or push keys, a passing artifact is a plain pass"
expect "push ('unverified', None) True" "a push_subset_label artifact from a push vouches for nothing, and the detail names the run command"
expect "tiered ('unverified', 'fast')" "a fast pass on a tiered label with no tier script is not taken as enough"

finish
