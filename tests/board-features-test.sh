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
import actions.common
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
owner = config.load(str(fixtures / "owner-board.toml"), cwd=work / "repo")
print("owner", on(owner))
')
expect "minimal ['github']" "a config with only a name and [github] turns on the merge queue and nothing else"
expect "owner ['accounts', 'app_run', 'appruns', 'converge', 'coordinator', 'dev_red', 'fix', 'gate', 'gate_verdicts', 'github', 'lanes', 'leases', 'machine', 'merge', 'processes', 'providers', 'rebase', 'review', 'work_prefix', 'worktrees']" \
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
print("plain on", features.of(plain)["gate"], features.of(plain)["gate_verdicts"])
print("no labels", features.of(load("name = \"rocket\"\n[gate]\nrun = \"x\"\n"))["gate_verdicts"])
print("off", load("name = \"rocket\"\n[gate]\nenabled = false\nrun = \"x\"\n").gate)
print("absent", load("name = \"rocket\"\n[worktrees]\n").gate)
try:
    load("name = \"rocket\"\n[worktrees]\ngates = [\"ios\"]\ngate_dir = \".g\"\n")
    print("moved accepted")
except config.ConfigError as exc:
    print("moved", str(exc).split(": ", 1)[1])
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
expect "plain on False True" "a gate with no run command draws no Run gate button, but its labels still give verdicts"
expect "no labels False" "a gate with no labels gives no verdict to show"
expect "off None" "[gate] enabled = false turns the gate off"
expect "absent None" "a board with worktrees but no gate requires no labels"
expect "moved gate_dir is now [gate] dir, gates is now [gate] labels" \
	"a gate key still under [worktrees] is refused with where it moved, rather than the gate silently going"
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

section "[claude]: how sessions launch, and the prompts switch"

OUT=$(py '
import actions.claude, actions.preferences, settings, snapshot
def launch(model=None):
    return actions.claude._claude_launch("main", model)
bare = load("name = \"rocket\"\n")
actions.claude.adopt(bare.claude)
print("bare", actions.claude.claude_cmd(), "--permission-mode" in launch(), "--model" in launch())
board = snapshot.Board(bare)
print("chip", board.snapshot(blocking=True)["settings"]["prompts"])
print("switch", actions.preferences.settings_action({"prompts": "off"}).message)
print("after", actions.claude.claude_cmd(), board.snapshot(blocking=True)["settings"]["prompts"])
board.close()
try:
    actions.preferences.settings_action({"prompts": "maybe"})
except actions.common.ActionError:
    print("refused junk")
cfg = load("name = \"rocket\"\n[claude]\ncommand = \"/opt/claude\"\npermission_mode = \"acceptEdits\"\nmodel = \"sonnet\"\nbrief_dir = \"briefs\"\n")
actions.claude.adopt(cfg.claude)
settings.save({})
print("config", actions.claude.claude_cmd(), "--model sonnet" in launch(), "--model opus" in launch("opus"))
settings.set_model("haiku")
print("board model", "--model haiku" in launch())
settings.set_prompts("on")
print("on keeps", actions.claude.claude_cmd())
settings.set_prompts("off")
print("off", actions.claude.claude_cmd())
bypass = load("name = \"rocket\"\n[claude]\npermission_mode = \"bypassPermissions\"\n")
actions.claude.adopt(bypass.claude)
settings.save({})
print("bypass", actions.claude.claude_cmd())
settings.set_prompts("on")
print("on drops", actions.claude.claude_cmd())
actions.claude.adopt(cfg.claude)
print("brief fallback", actions.claude.brief_file("ask.md") == actions.claude.PROMPTS_DIR / "ask.md")
(work / "repo" / "briefs").mkdir()
(work / "repo" / "briefs" / "ask.md").write_text("brief")
print("brief own", actions.claude.brief_file("ask.md") == (work / "repo").resolve() / "briefs" / "ask.md")
for bad in ("permission_mode = \"yolo\"", "model = \"gpt\"", "command = \"\""):
    try:
        load("name = \"rocket\"\n[claude]\n" + bad + "\n")
        print("accepted", bad)
    except config.ConfigError:
        print("refused claude")
')
expect "bare claude False False" "with no [claude], sessions launch plain claude with Claude's normal prompting and no model flag"
expect "chip on" "and the header chip says prompts are on"
expect "switch sessions started from now on will act without asking" "switching prompts off says it applies to sessions started from now on"
expect "after claude --permission-mode bypassPermissions off" "and from then on sessions start without prompts, with the chip saying so"
expect "refused junk" "a prompts value that is neither on nor off is refused"
expect "config /opt/claude --permission-mode acceptEdits True True" "[claude] names the command, the mode and a default model a card still overrides"
expect "board model True" "the board's own model dropdown beats the config's default"
expect "on keeps /opt/claude --permission-mode acceptEdits" "prompts on keeps a configured mode that asks"
expect "off /opt/claude --permission-mode bypassPermissions" "prompts off overrides the config"
expect "bypass claude --permission-mode bypassPermissions" "a config can ask for no prompts itself"
expect "on drops claude" "and prompts on removes that mode, leaving Claude's normal prompting"
expect "brief fallback True" "a brief brief_dir does not hold comes from the board's own prompts"
expect "brief own True" "one it holds is used first"
[ "$(printf '%s\n' "$OUT" | grep -c '^refused claude$')" = 3 ] && pass "a [claude] value that cannot be launched is refused" || fail "claude refusals: $OUT"

if have node "the prompts chip cannot be drawn"; then
	OUT=$(page_js - <<'JS'
STATE = { settings: { prompts: "on" } };
renderPrompts();
console.log("on", el("promptsbtn").hidden, el("promptsbtn").textContent, "|", el("prompts-switch").textContent);
STATE.settings.prompts = "off";
renderPrompts();
console.log("off", el("promptsbtn").textContent, "|", el("prompts-switch").textContent);
JS
)
	expect "on false Prompts on | Turn prompts off" "the header chip names the current mode and the panel offers the other"
	expect "off Prompts off | Turn prompts on" "and follows the board when prompts are off"
	if grep -q "applies to sessions started after it" "$BOARD/web/index.html"; then
		pass "the panel says the switch reaches sessions started afterwards"
	else
		fail "the prompts panel does not say when the switch applies"
	fi
fi

section "the page draws only what the config turns on"

if have node "the page cannot be drawn"; then
	draw_pr_view() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
PRVIEW = 412; el("pv-device").options = [];
renderPRView();
const ids = ["pv-act-review", "pv-act-fix", "pv-act-converge", "pv-act-rebase", "pv-merge", "pv-gate", "pv-devrun", "pv-device"];
console.log("pr", ids.filter(i => !el(i).hidden).join(" ") || "none");
const body = el("prviewbody").innerHTML;
console.log("typed", body.includes("Types /check 412"), body.includes("Types /rebase main"), el("pv-merge").title, "|", el("pv-gate").title);
renderMachine(); renderWorkPrefix();
console.log("deck", el("panel-machine").hidden, el("panel-mq").hidden, String(el("deckmain").classList) || "none",
  el("todo-pr-label").hidden, el("todo-pr-prefix").textContent || "none", el("chrome-fixture").hidden);
console.log("machine", /not configured/.test(el("machine").innerHTML), el("machine").innerHTML.length > 0);
JS
	}
	OUT=$(draw_pr_view '?fixture=1')
	expect "pr pv-act-review pv-act-fix pv-act-converge pv-act-rebase pv-merge pv-gate pv-devrun pv-device" \
		"with every feature on, the PR view draws every button and the device picker"
	expect "typed true true Types /merge 412 | Runs make gate in the branch's worktree" "and each one says the command it types or runs"
	expect "deck false false none false /pr false" "the machine panel, merge queue, prefix switch and demo switch are all drawn"
	expect "machine false true" "and the machine panel says nothing about what is not configured"

	OUT=$(draw_pr_view '?fixture=1&features=github')
	expect "pr none" "with none configured, the PR view draws no Review, Fix, Converge, Rebase, Merge, gate or run controls"
	expect "deck true false no-machine true none false" "the machine panel and prefix switch are not drawn, and the queue takes the width"
	OUT=$(draw_pr_view '?fixture=1&features=machine,lanes')
	expect "deck false true no-mq true none false" "a board with no merge queue gives its column to the others"

	draw_unread() {
		page_js - 2>&1 <<'JS'
STATE = { project: { repo: "acme/rocket", trunk: "dev" }, features: {}, pulls: [] };
PRVIEW = 77; el("pv-device").options = [];
renderPRView();
console.log("unread", el("pv-gh").hidden, el("pv-gh").href);
STATE.project.repo = null;
renderPRView();
console.log("norepo", el("pv-gh").hidden);
console.log("fixture", el("chrome-fixture").hidden);
JS
	}
	OUT=$(draw_unread)
	expect "unread false https://github.com/acme/rocket/pull/77" "a pull request the board has not read links through the configured repo"
	expect "norepo true" "and a board with no repo draws no link"
	expect "fixture true" "the demo switch is not drawn on a page that is not the demo"

	OUT=$(page_js - 2>&1 <<'JS'
STATE = { project: { work_prefix: null }, features: {}, todos: [], state: {}, pulls: [] };
renderWork();
console.log("plain", el("work").innerHTML.includes("/pr"));
STATE.project.work_prefix = "/pr ";
renderWork();
console.log("prefixed", el("work").innerHTML.includes("start it as a"));
JS
)
	expect "plain false" "the work panel names no /pr on a board whose config names no prefix"
	expect "prefixed true" "and names the configured prefix on one that does"
fi

if grep -q 'patchly-gold' "$BOARD/web/js/prview.js"; then
	fail "the PR view still links to one hard-coded repo"
else
	pass "the PR view names no repo of its own"
fi
if grep -q 'behind dev' "$BOARD/web/js/prview.js"; then
	fail "the PR view still says behind dev whatever the trunk"
else
	pass "the PR view names the configured trunk"
fi
# Boot's only device read is in bootViews, behind the feature check.
BOOT_READS=$(grep -v '^ *//' "$BOARD/web/js/boot.js" | grep -c 'fetchDevices(' || true)
BOOT_VIEWS=$(awk '/^function bootViews\(\) \{/,/^\}/' "$BOARD/web/js/boot.js")
if [ "$BOOT_READS" != 2 ] || ! printf '%s\n' "$BOOT_VIEWS" | grep -qF 'if (!FIXTURE && feature("appruns")) fetchDevices();' ||
	! grep -q 'feature("appruns") && !el("runner").hidden' "$BOARD/web/js/boot.js"; then
	fail "boot reads devices on a board without [appruns]"
else
	pass "boot reads devices only on a board with [appruns]"
fi

section "board.example.toml documents every feature, and turns on one"

OUT=$(py '
import re
text = (pathlib.Path(config.__file__).parent / "board.example.toml").read_text()
cfg = config.parse(text.encode(), None, work / "repo")
print("as shipped", " ".join(on(cfg)))
# Uncommenting every documented section and key turns every feature on.
full = re.sub(r"(?m)^# (?=\[|[a-z_]+ *=)", "", text)
cfg = config.parse(full.encode(), None, work / "repo")
print("uncommented", sorted(k for k, v in features.of(cfg).items() if not v) or "all on")
print("enabled lines", len(re.findall(r"(?m)^#? *enabled *= *true", text)))
')
expect "as shipped github" "as shipped, the example turns on the merge queue and nothing else"
expect "uncommented all on" "and every commented section in it is valid config that turns its feature on"
expect "enabled lines 0" "it never needs enabled = true, since a section turns its feature on"

section "the owner's block reproduces the board as it was"

# tests/fixtures/owner-board.toml carries the block the PR moving the owner to
# Pullman pastes in. With it the board offers the buttons it offered before
# features were optional, types the same commands and reaches the same verdicts.
OUT=$(py '
import subprocess, shutil
import actions.common, actions.pr_sessions, workflow
from providers.worktrees import WorktreeProvider
owner = config.load(str(fixtures / "owner-board.toml"), cwd=work / "repo")
f = features.of(owner)
print("buttons", all(f[k] for k in config.ACTION_KEYS + ("gate", "work_prefix", "app_run")))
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
tree = work / "repo"
pulls = [{"number": 7, "branch": "feat/x", "base": "dev"}]
for action in ("review", "fix", "rebase", "merge"):
    engine = Engine()
    actions.pr_sessions.session_action(tree, {"pr": "7", "action": action}, cwd=tree, engine=engine, pulls=pulls, actions=owner.actions)
    print(action, engine.sent)
print("converge", owner.actions.command("converge"))
print("work", repr(owner.work.prefix), "gate", owner.gate.run)

# Verdicts, judged in a repo carrying the tier script the owner config names.
repo = work / "owner-repo"
(repo / "scripts").mkdir(parents=True)
shutil.copy(fixtures / "gate-tier.sh", repo / "scripts" / "gate-tier.sh")
git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True)
git("init", "-q", "-b", "dev")
git("-c", "user.email=t@t", "-c", "user.name=t", "-c", "core.hooksPath=/dev/null", "commit", "-q", "--allow-empty", "-m", "one")
git("update-ref", "refs/remotes/origin/dev", "HEAD")
gate = config.load(str(fixtures / "owner-board.toml"), cwd=repo).gate
gate = config.GateConfig(**{**gate.__dict__, "tier_script": repo / "scripts" / "gate-tier.sh"})
provider = WorktreeProvider(repo, config.WorktreeConfig(), "dev", gate)
head = subprocess.run(["git", "-C", str(repo), "rev-parse", "HEAD"], capture_output=True, text=True).stdout.strip()
def judge(label, **art):
    run = provider._judge_label(str(repo), label, [{"tree_hash": "h", "exit_code": 0, "command": "just gate", **art}], "h", head)
    return run.verdict, run.tier
print("hooks", judge("hooks"))
print("hooks pushed", judge("hooks", command="pre-commit run --hook-stage pre-push"))
print("ios fast", judge("ios", gate_tier="fast"))
print("android full", judge("android"))
print("red", judge("ios", exit_code=1))
print("codes", owner.gate.blocked_exit, owner.gate.superseded_exit)

# The owner config as it is today: the gate keys still under [worktrees], no block.
text = (fixtures / "owner-board.toml").read_text()
today = text[:text.index("# -- the block")] + text[text.index("# -- end of the block"):]
today = today.replace("[worktrees]\nenabled  = true\n", "[worktrees]\nenabled  = true\ngate_dir = \".gate-runs\"\ngates = [\"ios\"]\ngate_command = \"x\"\nverify_command = \"y\"\n")
try:
    load(today)
    print("today accepted")
except config.ConfigError as exc:
    print("today", str(exc).split(": ", 1)[1])
')
expect "buttons True" "every button the board drew is drawn"
expect "review /check 7" "Review types /check with the PR number"
expect "fix /fix" "Fix types /fix"
expect "rebase /rebase dev" "Rebase types /rebase onto the PR's base, dev"
expect "merge /merge 7" "Merge types /merge with the PR number"
expect "converge /converge" "Converge types /converge"
expect "work '/pr ' gate just gate" "new work runs through /pr and Run gate runs just gate"
expect "hooks ('verified', None)" "a hooks artifact from the gate verifies"
expect "hooks pushed ('unverified', None)" "one recorded by a push does not"
expect "ios fast ('verified', 'fast')" "a fast ios pass on a tree that needs no more verifies, as a fast tier"
expect "android full ('verified', 'full')" "an android pass with no tier counts as full"
expect "red ('failed', 'full')" "a non-zero exit fails"
expect "today gate_dir is now [gate] dir, gates is now [gate] labels, gate_command is now [gate] copy_command, verify_command is now [gate] verify_command" \
	"the same file with its gate keys still under [worktrees] is refused, naming where each moved"
expect "codes 70 71" "and a run exiting 70 reads as blocked and 71 as superseded, as before"

section "a board with no gate words no gate"

if have node "the queue cannot be drawn"; then
	draw_queue() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
renderQueueColumns();
const cards = el("b-ready").innerHTML + el("b-active").innerHTML + el("b-stale").innerHTML;
const words = ["not gated", "gated ·", "gate stale", "gate skipped", "gated"].filter(w => cards.includes(w));
console.log("cards", words.join(",") || "none", cards.includes("behind"));
console.log("header", JSON.stringify(el("mq-sum").textContent), el("mq-caveat").hidden);
PRVIEW = 412; el("pv-device").options = [];
renderPRView();
console.log("prview", JSON.stringify(el("pv-state").textContent || ""));
JS
	}
	OUT=$(draw_queue '?fixture=1')
	expect "cards not gated,gated ·,gate stale,gate skipped,gated true" "with a gate, the cards word their verdicts"
	expect 'header "2 gated — none reviewed yet" false' "and the header and caveat speak of the gate"
	OUT=$(draw_queue '?fixture=1&features=github')
	expect "cards none true" "without one, a card says how far behind it is and nothing about a gate"
	expect 'header "" true' "and the header and caveat drop their gate clauses"
fi

finish
