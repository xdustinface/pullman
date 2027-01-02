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
from pullman import config, features, sessions, state
import pullman.actions.common
from pullman import actions
work = pathlib.Path(sys.argv[1])
fixtures = pathlib.Path(sys.argv[2])
state.adopt(work / "state")
sessions.adopt("rocket")
def load(text):
    path = work / "repo" / ".pullman.toml"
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
full = config.load(str(fixtures / "full-board.toml"), cwd=work / "repo")
print("full", on(full))
')
expect "minimal ['accounts', 'check_verdicts', 'github']" "a config with only a name and [github] turns on the merge queue, judged by its GitHub checks, beside the accounts every board has"
expect "full ['accounts', 'app_pair', 'app_run', 'appruns', 'converge', 'coordinator', 'gate', 'gate_verdicts', 'github', 'lanes', 'leases', 'machine', 'merge', 'processes', 'providers', 'rebase', 'trunk_red', 'work_prefix', 'worktrees']" \
	"a full config turns on every section it names"

OUT=$(py '
for section, body in (
    ("github", "repo = \"acme/rocket\""),
    ("worktrees", ""),
    ("processes", ""),
    ("appruns", "dir = \"runs\"\n[appruns.lanes.web]"),
    ("accounts", ""),
    ("trunk_red", "script = \"red.py\""),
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
for section in github worktrees processes appruns accounts trunk_red coordinator; do
	expect "$section True False" "[$section] is on when present and off with enabled = false"
done
expect "pool ['accounts', 'lanes', 'machine'] ['accounts']" "a pool entry follows the same rule, and the machine panel with it"
expect "bad enabled True" "an enabled flag that is not a boolean is refused rather than guessed at"

section "a personal file merges over the project's"

git -C "$WORK/repo" commit -q --allow-empty -m init
git -C "$WORK/repo" worktree add -q "$WORK/repo-wt" -b side
OUT=$(py '
import os
os.environ.pop("PULLMAN_CONFIG", None)
mine = pathlib.Path.home() / ".config" / "pullman"
mine.mkdir(parents=True, exist_ok=True)
personal = mine / "rocket.toml"
repo = (work / "repo").resolve()
project = repo / ".pullman.toml"
project.write_text("name = \"rocket\"\n[github]\nrepo = \"acme/rocket\"\nauthor = \"@me\"\n[claude]\npermission_mode = \"acceptEdits\"\nmodel = \"sonnet\"\n[processes]\nextra_patterns = [\"from-project\"]\n[worktrees]\n[appruns]\nttl = 9\n")
personal.write_text("[claude]\npermission_mode = \"plan\"\n[processes]\nextra_patterns = [\"from-personal\"]\n[worktrees]\nenabled = false\n[appruns]\ndir = \"~/runs\"\n[appruns.lanes.web]\n")
cfg = config.load(cwd=repo)
print("merged", cfg.claude.permission_mode, cfg.claude.model, cfg.github.repo, cfg.github.author)
print("arrays", "from-personal" in cfg.processes.patterns, "from-project" in cfg.processes.patterns)
print("off", cfg.worktrees)
print("completed", cfg.appruns.dir == pathlib.Path.home() / "runs", cfg.appruns.ttl)
print("sources", cfg.source == project, cfg.sources == (project, personal))

(work / "repo-wt" / ".pullman.toml").write_text("name = \"branch-copy\"\n")
cfg = config.load(cwd=work / "repo-wt")
print("worktree", cfg.source == project, cfg.repo_root == repo, cfg.name, len(cfg.sources))

elsewhere = work / "elsewhere.toml"
elsewhere.write_text("name = \"rocket\"\nrepo_root = \"repo\"\n")
cfg = config.load(str(elsewhere))
print("explicit", cfg.claude.permission_mode, cfg.sources == (elsewhere, personal))
solo = mine / "solo.toml"
solo.write_text("name = \"solo\"\n")
print("itself", config.load(str(solo)).sources == (solo,))

project.unlink()
(work / "repo-wt" / ".pullman.toml").unlink()
alone = mine / "repo.toml"
alone.write_text("name = \"rocket\"\n")
cfg = config.load(cwd=repo)
print("alone", cfg.sources == (alone,), cfg.worktrees is None)
alone.unlink()

def error(own, over):
    project.write_text("name = \"rocket\"\n" + own)
    personal.write_text(over)
    try:
        config.load(cwd=repo)
    except config.ConfigError as exc:
        return str(exc)
    return "loaded"
msg = error("", "[claude]\npermission_mode = \"sideways\"\n")
print("bad-value", msg.startswith(str(personal)), "permission_mode" in msg, str(project) not in msg)
print("bad-unnamed", error("", "[coordinator]\nevery_minutes = 0\n") == f"{personal}: [coordinator] every_minutes must be above zero")
msg = error("[claude]\npermission_mode = \"sideways\"\n", "[coordinator]\nevery_minutes = 5\n")
print("project-own", msg.startswith(str(project)), "permission_mode" in msg)
print("needs-both", error("[appruns]\nttl = 3\n[appruns.lanes.web]\n", "[appruns]\ndir = \"runs\"\n"))
print("name", error("", "name = \"other\"\n") == f"{personal}: name can only be set in {project}")
print("repo_root", error("", "repo_root = \"/elsewhere\"\n") == f"{personal}: repo_root can only be set in {project}")
print("syntax", error("", "[claude\n").startswith(f"{personal}: "))

shared = """name = "rocket"
[github]
repo = "a/b"
[[github.steps]]
name = "Lint"
check = "lint"
waiting_label = "wait"
[[github.steps]]
name = "Docs"
check = "docs"
[[actions.buttons]]
id = "audit"
label = "Audit"
command = "/audit {pr}"
[[actions.buttons]]
id = "ship"
label = "Ship"
run = "ship {pr}"
[[pools]]
kind = "slots"
name = "build"
dir = "s"
total = 4
reserve = 1
[[pools]]
kind = "slots"
name = "lint"
dir = "l"
total = 2
[[providers]]
name = "disk"
command = ["df"]
[[providers]]
name = "net"
command = ["ping"]
[[processes.interactive_apps]]
name = "Xcode"
match = ["Xcode.app"]
[[processes.interactive_apps]]
name = "Studio"
match = ["studio"]
[appruns.lanes.phone]
devices = [{ id = "a", name = "A" }, { id = "b", name = "B" }]
"""
def combined(over):
    project.write_text(shared)
    personal.write_text(over)
    cfg = config.load(cwd=repo)
    return {
        "steps": [(s.name, s.check, s.waiting_label) for s in cfg.github.steps],
        "buttons": [(b.id, b.label, cfg.actions.command(b.id) or b.run) for b in cfg.actions.buttons],
        "pools": [(p.name, p.total, p.reserve) for p in cfg.pools],
        "providers": [(p.name, p.command, p.ttl) for p in cfg.providers],
        "apps": [(a.name, a.match, a.label) for a in cfg.processes.interactive_apps],
        "devices": [(d.id, d.name, d.virtual) for d in cfg.appruns.lanes[0].devices],
    }
for kind, found in combined("""
[[github.steps]]
name = "Lint"
check = "lint-all"
[[github.steps]]
name = "Mine"
check = "mine"
[[actions.buttons]]
id = "mine"
label = "Mine"
command = "/mine"
[[actions.buttons]]
id = "ship"
label = "Ship it"
[[pools]]
name = "build"
total = 6
[[pools]]
kind = "slots"
name = "mine"
dir = "m"
total = 1
[[providers]]
name = "disk"
ttl = 9
[[providers]]
name = "mine"
command = ["mine"]
[[processes.interactive_apps]]
name = "Xcode"
label = "Mine"
[[processes.interactive_apps]]
name = "Zed"
match = ["zed"]
[appruns.lanes.phone]
devices = [{ id = "b", virtual = true }, { id = "c" }]
""").items():
    print("combined", kind, found)
print("swapped", combined("""
[[actions.buttons]]
id = "audit"
run = "audit {pr}"
[[actions.buttons]]
id = "ship"
command = "/ship {pr}"
""")["buttons"])
print("dropped", [[entry[0] for entry in found] for found in combined("""
[[github.steps]]
name = "Lint"
enabled = false
[[actions.buttons]]
id = "ship"
enabled = false
[[pools]]
name = "build"
enabled = false
[[providers]]
name = "disk"
enabled = false
[[processes.interactive_apps]]
name = "Xcode"
enabled = false
[appruns.lanes.phone]
devices = [{ id = "a", enabled = false }, { id = "gone", enabled = false }]
""").values()])
def loaded(own, over):
    said = error(own, over)
    return config.load(cwd=repo) if said == "loaded" else said
off = "enabled = false\n"
app = "[[processes.interactive_apps]]\nname = \"Xcode\"\n" + off
print("stray app", loaded("", app).processes)
print("bare section", loaded("", "[processes]\n").processes is not None)
lane = "[appruns.lanes.phone]\n"
gone = "[appruns.lanes.tablet]\ndevices = [{ id = \"a\", enabled = false }]\n"
print("stray device", [lane.id for lane in loaded(lane, gone).appruns.lanes], loaded("", gone).appruns)
print("stray step", loaded("", "[[github.steps]]\nname = \"Lint\"\n" + off).github)
print("emptied", {kind: len(found) for kind, found in combined("pools = []\n[actions]\nbuttons = []\n").items()})
own = shared.removeprefix("name = \"rocket\"\n")
def told(over):
    said = error(own, over)
    return said.removeprefix(str(personal)).lstrip(": ") if said.startswith(str(personal)) else said
print("named twice", told("[[actions.buttons]]\nid = \"ship\"\n[[actions.buttons]]\nid = \"ship\"\nlabel = \"x\"\nrun = \"x\"\n"))
print("device twice", told("[appruns.lanes.phone]\ndevices = [{ id = \"b\" }, { id = \"b\", virtual = true }]\n"))
print("provider twice", told("[[providers]]\nname = \"disk\"\n[[providers]]\nname = \"disk\"\ncommand = [\"du\"]\n"))
build = "[[pools]]\nname = \"build\"\n"
print("dropped twice", told(build + "total = 6\n" + build + off), "|", told(build + off + build + "total = 6\n"))
print("new twice", told("[[github.steps]]\nname = \"Mine\"\ncheck = \"m\"\n[[github.steps]]\nname = \"Mine\"\n" + off))
pool = build + "kind = \"slots\"\ndir = \"s\"\ntotal = 4\n"
for change in ("total = 6\n", off):
    print("live namesake", [(p.name, p.total) for p in loaded(pool + off + pool, build + change).pools])
disk = "[[providers]]\nname = \"disk\"\ncommand = [\"df\"]\n"
print("project twice", error(disk + disk, "") == f"{project}: [[providers]] names two providers the same")
print("both kinds", told("[[actions.buttons]]\nid = \"ship\"\ncommand = \"/ship\"\nrun = \"ship\"\n"))
print("broken entry", told("[[pools]]\nname = \"mine\"\nkind = \"slots\"\ndir = \"m\"\n"))
for total in ("6.5", "6.0", "\"6\"", "true"):
    print("total", total, told(f"[[pools]]\nname = \"build\"\ntotal = {total}\n"))
print("bad flag", told("[[github.steps]]\nname = \"Lint\"\nenabled = 0\n"))
personal.unlink()
solo.unlink()
')
expect "merged plan sonnet acme/rocket @me" "a personal table merges key by key into the project's"
expect "arrays True False" "and a personal array replaces the project's whole"
expect "off None" "a personal enabled = false turns a project's section off"
expect "completed True 9.0" "a personal key completes a project section that needs it, its path expanded"
expect "sources True True" "the config names both files it read, the project's first"
expect "worktree True True rocket 2" "from a linked worktree, the main checkout's file is read, never the worktree's"
expect "explicit plan True" "a file --config names gets the personal file of its name over it"
expect "itself True" "and a --config file that is that personal file is read once"
expect "alone True True" "with no project file the personal file is the whole config, with nothing merged over it"
expect "bad-value True True True" "an error from a personal key names the personal file, not the project's"
expect "bad-unnamed True" "even where the check itself names no file"
expect "project-own True True" "an error the project file makes on its own still names the project file"
expect "needs-both loaded" "a project section the personal file completes is no error"
expect "name True" "the personal file cannot rename the board it is found by"
expect "repo_root True" "nor point it at another repo"
expect "syntax True" "a personal file that is not TOML is named"
expect "combined steps [('Lint', 'lint-all', 'wait'), ('Docs', 'docs', ''), ('Mine', 'mine', '')]" \
	"a personal step merges into the project's of its name, and a new one follows them"
expect "combined buttons [('audit', 'Audit', '/audit {pr}'), ('ship', 'Ship it', 'ship {pr}'), ('mine', 'Mine', '/mine')]" \
	"one personal button leaves the project's in place"
expect "swapped [('audit', 'Audit', 'audit {pr}'), ('ship', 'Ship', '/ship {pr}')]" \
	"a personal run replaces the project's command, and a command its run"
expect "combined pools [('build', 6, 1), ('lint', 2, 0), ('mine', 1, 0)]" "pools combine by name"
expect "combined providers [('disk', ('df',), 9.0), ('net', ('ping',), 300.0), ('mine', ('mine',), 300.0)]" "so do providers"
expect "combined apps [('Xcode', ('Xcode.app',), 'Mine'), ('Studio', ('studio',), 'Studio build'), ('Zed', ('zed',), 'Zed build')]" \
	"and interactive apps"
expect "combined devices [('a', 'A', False), ('b', 'B', True), ('c', 'c', False)]" "a lane's devices combine by id"
expect "dropped [['Docs'], ['audit'], ['lint'], ['net'], ['Studio'], ['b']]" "enabled = false drops one of the project's entries"
expect "emptied {'steps': 2, 'buttons': 0, 'pools': 0, 'providers': 2, 'apps': 2, 'devices': 2}" "and an empty list drops them all"
expect "stray app None" "switching off an app the project lacks does not turn [processes] on"
expect "bare section True" "while an empty personal section still does"
expect "stray device ['phone'] None" "switching off a device adds no lane"
expect "stray step None" "and switching off a step needs no [github]"
expect "named twice [[actions.buttons]] names 'ship' twice" "one file cannot name an entry twice"
expect "device twice [[appruns.lanes.phone.devices]] names 'b' twice" "nor a device of a lane"
expect "provider twice [[providers]] names 'disk' twice" "nor a provider"
expect "dropped twice [[pools]] names 'build' twice | [[pools]] names 'build' twice" "in either order, also when one is switched off"
expect "new twice [[github.steps]] names 'Mine' twice" "nor an entry the project lacks"
expect "live namesake [('build', 6)]" "a personal entry reaches the project's live entry, not a switched-off one of its name"
expect "live namesake []" "and drops it"
expect "project twice True" "and the project file cannot name a provider twice"
expect "both kinds [actions]: button ship needs either a command or a run, not both" "nor give a button both a command and a run"
expect "broken entry [[pools]] #3 (mine): a slots pool needs total >= 1" "an error in an added entry names it and the personal file"
for total in 6.5 6.0 '"6"' true; do
	expect "total $total [[pools]] #1 (build): total must be a whole number" "a pool's total = $total is refused, as the host refuses it"
done
expect "bad flag [github] steps: enabled must be true or false" "an entry's enabled flag is a boolean"

section "the snapshot carries it"

OUT=$(py '
from pullman import snapshot
board = snapshot.Board(load("name = \"rocket\"\n"))
snap = board.snapshot(blocking=True)
print("bare", sorted(k for k, v in snap["features"].items() if v))
print("same", snap["features"] == features.of(board.cfg))
board.close()
')
expect "bare ['accounts']" "a board with only a name has every feature off but the accounts"
expect "same True" "and the snapshot sends the map the config builds"

section "[actions] and [work]: the commands the buttons type"

OUT=$(py '
minimal = load("name = \"rocket\"\n")
print("none", minimal.actions.commands, minimal.work.prefix)
preset = load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\n")
print("preset", sorted(preset.actions.commands.items()))
plugin = load("name = \"rocket\"\n[actions]\npreset = \"pullman\"\n")
print("plugin", sorted(plugin.actions.commands.items()))
print("named", preset.actions.preset, plugin.actions.preset, minimal.actions.preset)
mixed = load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\nmerge = \"\"\nrebase = \"/sync {branch}\"\n[work]\nprefix = \"/plan \"\n")
print("mixed", sorted(mixed.actions.commands), mixed.actions.command("rebase"), repr(mixed.work.prefix))
print("mixed on", on(mixed))
only = load("name = \"rocket\"\n[actions]\nmerge = \"/land {pr}\"\n")
print("only", on(only))
old = load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\nreview = \"/look {pr}\"\nfix = \"/mend\"\n")
print("old", old.actions == preset.actions)
own = load("name = \"rocket\"\n[[actions.buttons]]\nid = \"review\"\nlabel = \"Review\"\ncommand = \"/look {pr}\"\n")
print("own", own.actions.commands, [b.id for b in own.actions.buttons])
for bad, what in (("preset = \"nope\"", "preset"), ("rebase = \"/look {head}\"", "field"), ("rebase = 3", "type")):
    try:
        load("name = \"rocket\"\n[actions]\n" + bad + "\n")
        print("accepted", what)
    except config.ConfigError as exc:
        print("refused", what)
button = lambda bid="audit", label="PR Audit", command="/pr-audit {pr}", extra="": (
    f"[[actions.buttons]]\nid = \"{bid}\"\nlabel = \"{label}\"\ncommand = \"{command}\"\n{extra}")
custom = load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\n" + button(extra="hint = \"look\"\n") + button("lint", "Lint", "/lint {branch}"))
print("buttons", custom.actions.buttons, custom.actions.command("audit"), custom.actions.command("lint"))
print("buttons on", on(custom) == on(load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\n")))
ran = load("name = \"rocket\"\n[[actions.buttons]]\nid = \"ship\"\nlabel = \"Ship\"\nrun = \"gh pr ready {pr} && gh pr comment {pr} --body \\\"/self-reviewed {head}\\\"\"\nwhen = \"draft\"\nconfirm = \"Ship #{pr}?\"\n").actions
print("run", ran.buttons[0].run, "|", ran.buttons[0].when, ran.buttons[0].confirm, "|", ran.commands)
for bad, what in (
    (button("rebase"), "built-in id"), (button("open"), "open id"), (button("main"), "main id"),
    (button("coordinator"), "board session id"), (button("Audit"), "uppercase id"), (button("pr-audit"), "hyphen id"),
    (button() + button(), "duplicate id"), (button(label=" "), "blank label"), (button(command="/a {head}"), "unknown field"),
    ("[[actions.buttons]]\nid = \"audit\"\nlabel = \"PR Audit\"\n", "missing command"), ("buttons = \"audit\"\n", "not a list"),
    (button(extra="run = \"gh pr ready {pr}\"\n"), "command and run"), (button(extra="when = \"merged\"\n"), "unknown when"),
    (button(extra="when = \"waiting\"\n"), "typed waiting"),
    ("[[actions.buttons]]\nid = \"ship\"\nlabel = \"Ship\"\nrun = \"ship {sha}\"\n", "unknown run field"),
    (button(extra="confirm = \"Ship {sha}?\"\n"), "unknown confirm field"),
):
    try:
        load("name = \"rocket\"\n[actions]\n" + bad)
        print("accepted", what)
    except config.ConfigError as exc:
        print("refused", what)
')
expect "none {} None" "with no [actions] or [work], no button types a command and no prefix is offered"
expect "preset [('converge', '/converge'), ('merge', '/merge {pr}'), ('rebase', '/rebase {base}')]" \
	"the claude-toolbox preset fills in the three commands, rebasing onto the PR's own base"
expect "plugin [('converge', '/pullman:converge'), ('merge', '/pullman:merge {pr}'), ('rebase', '/pullman:rebase {base}')]" \
	"the pullman preset types the plugin's skills, each with the arguments it takes"
expect "named claude-toolbox pullman None" "and the config remembers which preset it used"
expect "mixed ['converge', 'rebase'] /sync {branch} '/plan '" "a key beside the preset overrides it, and an empty one removes its button"
expect "mixed on ['accounts', 'converge', 'rebase', 'work_prefix']" "and the features map follows"
expect "only ['accounts', 'merge']" "a single command turns on a single button"
expect "old True" "a config that still names the Review and Fix commands of older versions loads, and they draw nothing"
expect "own {'review': '/look {pr}'} ['review']" "and a button of your own can take either name"
for what in preset field type; do
	expect "refused $what" "an [actions] $what that cannot be typed is refused"
done
expect "buttons (ActionButton(id='audit', label='PR Audit', hint='look', run='', when='', confirm=''), ActionButton(id='lint', label='Lint', hint='', run='', when='', confirm='')) /pr-audit {pr} /lint {branch}" \
	"[[actions.buttons]] adds buttons in order, each typing its own command, the hint optional"
expect "buttons on True" "and a configured button turns on no feature"
expect 'run gh pr ready {pr} && gh pr comment {pr} --body "/self-reviewed {head}" | draft Ship #{pr}? | {}' \
	"a button can run a command instead, naming the head commit, limited to drafts and asking first, and types nothing"
for what in "built-in id" "open id" "main id" "board session id" "uppercase id" "hyphen id" "duplicate id" "blank label" "unknown field" "missing command" "not a list" "command and run" "unknown when" "typed waiting" "unknown run field" "unknown confirm field"; do
	expect "refused $what" "a button is refused for: $what"
done

OUT=$(py '
import pullman.actions.common
import pullman.actions.pr_sessions
import pullman.actions.work
from pullman import actions, todos
from pathlib import Path
sessions.adopt("rocket")
class Engine:
    sent = None
    def available(self): return True
    def live(self): return []
    def exists(self, name): return False
    def launched(self, name): return (None, None)
    def ensure(self, pr, cwd, cmd, kind):
        self.cmd = cmd
        return (f"rocket-pr-{pr}", True)
    def restart(self, pr, cwd, cmd, kind): return f"rocket-pr-{pr}-{kind}"
    def wait_until_ready(self, name, timeout): return True
    def send(self, name, text): self.sent = text
    def send_prompt(self, name, prompt, lead): self.sent = lead + prompt; return True
pulls = [{"number": 7, "branch": "feat/x", "base": "dev"}]
toolbox = config.ActionsConfig(config.ACTION_PRESETS["claude-toolbox"])
tree = work / "repo"
for action in ("converge", "rebase", "merge"):
    engine = Engine()
    actions.pr_sessions.session_action(tree, {"pr": "7", "action": action}, cwd=tree, engine=engine, pulls=pulls, actions=toolbox)
    print(action, engine.sent)
branchy = config.ActionsConfig({"rebase": "/sync {branch} onto {base}"})
engine = Engine()
actions.pr_sessions.session_action(tree, {"pr": "7", "action": "rebase"}, cwd=tree, engine=engine, pulls=pulls, actions=branchy)
print("branch", engine.sent)
from pullman import workflow
class Restarts(Engine):
    def restart(self, pr, cwd, cmd, kind):
        self.where = (cwd, kind)
        return f"rocket-pr-{pr}-{kind}"
withbutton = load("name = \"rocket\"\n[actions]\npreset = \"claude-toolbox\"\n[[actions.buttons]]\nid = \"audit\"\nlabel = \"PR Audit\"\ncommand = \"/pr-audit {pr} {branch}\"\n").actions
branch_tree = work / "wt-7"
branch_tree.mkdir()
engine = Restarts()
res = actions.pr_sessions.session_action(tree, {"pr": "7", "action": "audit"}, cwd=branch_tree, engine=engine, pulls=pulls, actions=withbutton)
print("button", engine.sent, "|", engine.where[1], engine.where[0] == todos.main_checkout(tree), "|", res.command[0])
for acts in (toolbox, withbutton):
    try:
        actions.pr_sessions.session_action(tree, {"pr": "7", "action": "lint"}, cwd=tree, engine=Engine(), pulls=pulls, actions=acts)
        print("unknown ran")
    except actions.common.ActionError as exc:
        print("unknown", exc.status, "audit" in str(exc))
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
    item_id = item["id"]
    res, _ = actions.work.todo_action(tree, {"action": "start", "id": item_id}, prefix=prefix)
    held = todos.state_dir() / "launch-prompts" / f"{item_id}-work.txt"
    print("work", repr(prefix), held.read_text(), "|", "$(cat" in engine.cmd, engine.sent, "|", res.message)
# With a Codex model the same skills are called the way Codex calls them.
from pullman import settings
settings.set_model("codex")
for action in ("rebase", "merge"):
    engine = Engine()
    actions.pr_sessions.session_action(tree, {"pr": "7", "action": action}, cwd=tree, engine=engine, pulls=pulls, actions=toolbox)
    print("codex", action, engine.sent, "codex" in engine.cmd.split() if hasattr(engine, "cmd") else "restarted")
actions.work.backends.current = lambda: engine
for prefix in ("/pr ", None):
    item = todos.add("ship the search page")
    item_id = item["id"]
    res, _ = actions.work.todo_action(tree, {"action": "start", "id": item_id}, prefix=prefix)
    # A Codex launch reads a prompt file of its own, which it removes as it starts.
    held = next((todos.state_dir() / "launch-prompts").glob(f"{item_id}-work-*.txt"))
    print("codex work", repr(prefix), held.read_text(), "|", " codex " in engine.cmd, "|", res.message)
# Attached to a live Claude session, a Codex pick records no launch and types the Claude call.
from pullman import workflow
class Attached(Engine):
    def ensure(self, pr, cwd, cmd, kind): return (f"rocket-pr-{pr}-{kind}", False)
workflow.set_claude_id("8", "main", "11111111-2222-3333-4444-555555555555")
engine = Attached()
actions.pr_sessions.session_action(tree, {"pr": "8", "action": "rebase"}, cwd=tree, engine=engine, pulls=[{"number": 8, "branch": "feat/y", "base": "dev"}], actions=toolbox)
print("codex attached", engine.sent, workflow.codex_launch("8", "main"))
')
expect "converge /converge" "Converge types its command"
expect "rebase /rebase dev" "Rebase onto {base} types the PR's own base branch"
expect "merge /merge 7" "Merge types its command"
expect "branch /sync feat/x onto dev" "{branch} is the PR's own branch"
expect "button /pr-audit 7 feat/x | audit True | rocket-pr-7-audit" \
	"a configured button types its command into a fresh session of its own in the main checkout"
expect "unknown 400 False" "an action no button names is refused"
expect "unknown 400 True" "and the refusal lists the configured buttons with the built-in ones"
expect "unset 404 None" "an action with no command is refused before anything is typed"
expect "unknown base 409 None" "a template naming a branch the board has not read is refused rather than typed half-filled"
expect "open None" "the plain Claude button needs no command"
expect "work '/pr ' /pr ship the search page | True None | started — /pr is planning" "a new task launches Claude on the configured prefix and the prompt, typing nothing"
expect "work None ship the search page | True None | started — Claude has the prompt" "and with no prefix the prompt goes in verbatim"
expect "codex rebase \$rebase dev True" "with a Codex model, Rebase calls the same skill the way Codex does"
expect "codex merge \$merge 7 restarted" "and so does Merge"
expect "codex work '/pr ' \$pr ship the search page | True | started — \$pr is planning" "a work prefix calling a skill is written for Codex"
expect "codex work None ship the search page | True | started — Codex has the prompt" "and a plain prompt goes to Codex verbatim"
expect "codex attached /rebase dev None" "a Codex pick never records a launch for a running Claude session it only attaches to"

section "[[actions.buttons]] run: a command the board runs itself"

OUT=$(py '
from pullman.actions import buttons, common, pr_sessions
tree = work / "runs"
tree.mkdir()
cfg = lambda run, when="": config.ActionsConfig(buttons=(config.ActionButton("ship", "Ship", run=run, when=when),))
sha = "a" * 40
pulls = [{"number": 7, "branch": "feat/x; touch pwned", "base": "dev", "draft": True, "head_sha": sha},
         {"number": 8, "branch": "feat/y", "base": "dev", "draft": False}]
said = buttons.run_button("ship", "7", cfg("printf %s\\| {pr} \"/self-reviewed {head}\" {branch} \"$GH_REPO\" > out"), pulls, cwd=tree, repo="o/r", head=sha)
print("ran", said, "|", (tree / "out").read_text(), "|", (tree / "pwned").exists())
try:
    buttons.run_button("ship", "7", cfg("touch moved"), pulls, cwd=tree, repo=None, head="b" * 40)
    print("moved ran")
except common.ActionError as exc:
    print("moved", exc.status, exc, (tree / "moved").exists())
step = config.StepConfig("Sign-off", "hygiene", "owed", buttons=("ship",))
owed = {"branch": "feat/z", "base": "dev", "draft": False, "author": "dev", "waiting_steps": ["Sign-off"]}
pulls += [{**owed, "number": 10}, {**owed, "number": 11, "waiting_steps": []}, {**owed, "number": 12, "author": "other"}]
for label, pr, viewer in (("waiting", "10", "dev"), ("not waiting", "11", "dev"), ("not yours", "12", "dev"), ("no viewer", "10", None)):
    try:
        print(label, buttons.run_button("ship", pr, cfg("true", "waiting"), pulls, cwd=tree, repo=None, steps=(step,), viewer=viewer))
    except common.ActionError as exc:
        print(label, exc.status, exc)
for label, acts, pr in (
    ("not draft", cfg("true", "draft"), "8"), ("not ready", cfg("true", "ready"), "7"),
    ("no head", cfg("echo {head}"), "8"), ("unknown pr", cfg("true"), "9"),
    ("fails", cfg("echo nope >&2; exit 3"), "7"), ("no button", config.ActionsConfig(), "7"),
):
    try:
        buttons.run_button("ship", pr, acts, pulls, cwd=tree, repo=None)
        print(label, "ran")
    except common.ActionError as exc:
        print(label, exc.status, exc)
try:
    pr_sessions.action_spec("ship", cfg("true"))
    print("session opened")
except common.ActionError as exc:
    print("session", exc.status)
typed = config.ActionsConfig({"audit": "/audit {pr}"}, buttons=(config.ActionButton("audit", "Audit", when="draft"),))
for pr in ("7", "8"):
    try:
        print("typed", pr, pr_sessions.typed_command("audit", pr, typed, pulls))
    except common.ActionError as exc:
        print("typed", pr, exc.status)
')
expect "ran Ship ran on #7 | 7|/self-reviewed $(printf 'a%.0s' $(seq 40))|feat/x; touch pwned|o/r| | False" \
	"a run button fills each field in through a variable, so a branch carrying shell code stays text, and gh is pointed at the board's repository"
expect "moved 409 #7 moved to a new commit since you read it False" "a head the reader saw that is no longer the pull request's stops the run before anything runs"
expect "not draft 409 Ship is for a draft, and #8 is not one" "a draft-only button refuses a pull request that is ready"
expect "not ready 409 Ship is for a pull request ready for review, and #7 is a draft" "and a ready-only one refuses a draft"
expect "waiting Ship ran on #10" "a waiting-only button runs on your own pull request while the step that names it waits"
expect "not waiting 409 #11 is not waiting on its author for Sign-off" "and is refused once the step no longer waits"
expect "not yours 409 #12 is not yours, and only its author can run Ship" "another author's pull request is refused, so a stale page cannot post under your name"
expect "no viewer 409 the board has not read your GitHub login yet" "as is any, while the board does not know who you are"
expect "no head 409 #8's head is not known yet, so Ship cannot run" "a field the board has not read stops it before anything runs"
expect "unknown pr 404 #9 is not on the board" "a pull request the board does not show is refused"
expect "fails 502 Ship on #7 failed: nope" "a failing command says what it printed, without repeating the command"
expect "no button 404 this board's config has no button ship that runs a command" "an id with no run is refused"
expect "session 400" "a run button never opens a session"
expect "typed 7 /audit 7" "a typed button with when still types on a pull request in that state"
expect "typed 8 409" "and refuses one in the other"

OUT=$(page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
PRVIEW = 412;
const pr = STATE.pulls.find(p => p.number === 412);
pr.head_sha = "abc123";
STATE.project.buttons = [{ id: "ship", label: "Ship", hint: "", run: "gh pr ready {pr} --body {head}", when: "draft", confirm: "Ship #{pr} at {head}?" },
  { id: "audit", label: "Audit", hint: "" }];
const own = () => /<div class="pvown">.*?<\/div>/.exec(el("pv-facts").innerHTML)[0];
const shown = () => { renderPRView(); return own().includes('id="pv-act-ship"') ? `shown ${own().includes("Runs gh pr ready 412 --body abc123")}` : "hidden"; };
pr.draft = false;
console.log("ready", shown());
pr.draft = true;
console.log("draft", shown());
console.log("order", [...own().matchAll(/id="pv-act-([a-z]+)"/g)].map(m => m[1]).join(" "));
const asked = [], posted = [];
let answer = false;
askConfirm = async m => { asked.push(m); return answer; };
fetch = async (url, opts) => { posted.push(`${url} ${opts.body}`); return { ok: true, status: 200, json: async () => ({ ok: true, message: "ok" }) }; };
toast = () => {};
poll = () => {};
(async () => {
  await pressPRButton("ship");
  console.log("declined", asked.join(" "), posted.length);
  answer = true;
  await runButton("ship", 412);
  console.log("confirmed", posted.join(" "));
})();
JS
)
expect "order ship audit" "the configured buttons stand in one row under the converge card, in the config's order"
expect "ready hidden" "a draft-only run button is not drawn on a pull request that is ready"
expect "draft shown true" "on a draft it is, saying the command it runs"
expect "declined Ship #412 at abc123? 0" "a press asks its confirm with the fields filled in, and declining runs nothing"
expect 'confirmed /api/pr/run {"pr":"412","id":"ship","head":"abc123"}' "and confirming runs it by id with the head the confirm showed, the same call any other place can make"

section "[[github.steps]]: a repo's own steps on every card"

OUT=$(py '
from pullman import snapshot
from pullman.providers.github import to_pull_request
gh = "name = \"rocket\"\n[github]\nrepo = \"a/b\"\n"
step = "[[github.steps]]\nname = \"Self-review\"\ncheck = \"PR Hygiene\"\nwaiting_label = \"waiting-self-review\"\ndone_label = \"ready-for-human\"\nbuttons = [\"selfreview\"]\n"
run = "[[actions.buttons]]\nid = \"selfreview\"\nlabel = \"Ready + self-reviewed\"\nrun = \"gh pr ready {pr}\"\nwhen = \"draft\"\n"
def refused(text):
    try:
        load(text)
        return "loaded"
    except config.ConfigError as exc:
        return "refused: " + str(exc).split(": ", 1)[1]
cfg = load(gh + step + run)
print("step", cfg.github.steps)
print("bare", load(gh + "[[github.steps]]\nname = \"Lint\"\ncheck = \"lint\"\n").github.steps)
print("none", load(gh).github.steps)
print("typed", refused(gh + step + "[[actions.buttons]]\nid = \"selfreview\"\nlabel = \"x\"\ncommand = \"/x\"\n"))
print("missing", refused(gh + step))
print("no check", refused(gh + "[[github.steps]]\nname = \"Lint\"\n"))
print("builtin", refused(gh + "[[github.steps]]\nname = \"checks\"\ncheck = \"x\"\n"))
print("twice", refused(gh + "[[github.steps]]\nname = \"A\"\ncheck = \"x\"\n" * 2))
print("many", refused(gh + "".join(f"[[github.steps]]\nname = \"S{i}\"\ncheck = \"x\"\n" for i in range(4))))
print("long", refused(gh + "[[github.steps]]\nname = \"A very long step name\"\ncheck = \"x\"\n"))
print("buttons", refused(gh + "[[github.steps]]\nname = \"A\"\ncheck = \"x\"\nbuttons = \"selfreview\"\n"))
rollup = [{"name": "PR Hygiene", "status": "IN_PROGRESS"}, {"name": "unit", "status": "COMPLETED", "conclusion": "SUCCESS"}]
out = step + "in_verdict = false\n"
print("held out", load(gh + out + run).github.steps[0].in_verdict)
print("held kind", refused(gh + step + "in_verdict = \"no\"\n" + run))
print("held label", refused(gh + "[[github.steps]]\nname = \"A\"\ncheck = \"x\"\nin_verdict = false\n"))
print("held required", refused(gh + "required_checks = [\"PR Hygiene\"]\n" + out + run))
print("held none", refused(gh + "verdict = \"none\"\n" + out + run))
print("held artifacts", refused(gh + out + run + "[gate]\nlabels = [\"test\"]\n"))
waits = run.replace("draft", "waiting")
unlabelled = "[[github.steps]]\nname = \"A\"\ncheck = \"x\"\nbuttons = [\"selfreview\"]\n"
print("waiting button", refused(gh + step + waits), "|", refused(gh + waits), "|", refused(gh + unlabelled + waits), "|", refused("name = \"rocket\"\n" + waits))
held = config.GitHubConfig(repo="a/b", steps=load(gh + out + run).github.steps)
pr = to_pull_request({"number": 1, "statusCheckRollup": rollup}, held)
print("held", [c["name"] for c in pr.check_list], pr.step_checks)
print("unreported", to_pull_request({"number": 1, "statusCheckRollup": rollup[1:]}, held).step_checks)
print("no steps", to_pull_request({"number": 1, "statusCheckRollup": rollup}, config.GitHubConfig(repo="a/b")).step_checks)
board = snapshot.Board(cfg)
print("snapshot", board.snapshot(blocking=True)["project"]["steps"])
board.close()
')
expect "step (StepConfig(name='Self-review', check='PR Hygiene', waiting_label='waiting-self-review', done_label='ready-for-human', buttons=('selfreview',), in_verdict=True),)" \
	"a step names its check, the labels that overrule it and the run buttons it offers"
expect "bare (StepConfig(name='Lint', check='lint', waiting_label='', done_label='', buttons=(), in_verdict=True),)" "only its name and check are required"
expect "none ()" "and a board without steps has none"
expect "typed refused: Self-review names 'selfreview', which is not an [[actions.buttons]] button with run" \
	"a step offers only buttons the board runs itself, since a card has no session to type into"
expect "missing refused: Self-review names 'selfreview', which is not an [[actions.buttons]] button with run" "and never a button that does not exist"
expect "no check refused: check must be one line of text" "a step without a check is refused"
expect "builtin refused: 'checks' names another step already" "as is one named like a step the board draws"
expect "twice refused: 'A' names another step already" "or like another of its own"
expect "many refused: a card has room for 3 steps, not 4" "a card takes three steps of the repo's own"
expect "long refused: name 'A very long step name' is longer than 16 characters" "and a name has to fit its cell"
expect "buttons refused: A's buttons must be a list of button ids" "buttons is a list"
expect "held ['unit'] {'PR Hygiene': 'running'}" "a step reads its check even when it keeps that check out of the verdict"
expect "held out False" "in_verdict = false keeps a step's check out of the verdict"
expect "held kind refused: Self-review's in_verdict must be true or false" "and is a switch"
expect "held label refused: A has in_verdict = false, so it needs a waiting_label" "it needs the label that says the step is owed"
expect "held required refused: Self-review has in_verdict = false, so its check cannot also be a required check" \
	"a held-out check that is also required is refused, since it is never counted"
expect 'held none refused: Self-review'"'"'s in_verdict = false applies only under verdict = "checks"' \
	"under any other verdict it is refused, since nothing there would read it"
expect 'held artifacts refused: Self-review'"'"'s in_verdict = false applies only under verdict = "checks"' \
	"as it is under the artifact verdict gate labels choose"
NEVER='refused: button selfreview has when = "waiting", but no [[github.steps]] step with a waiting_label names it in buttons'
expect "waiting button loaded | $NEVER | $NEVER | loaded" \
	"a waiting-only button that no step with a waiting label names would never show, so it is refused, unless the board reads no GitHub"
expect "unreported {}" "a check not reported yet has no state"
expect "no steps None" "and a board without steps reads none"
expect "snapshot [{'name': 'Self-review', 'check': 'PR Hygiene', 'waiting_label': 'waiting-self-review', 'done_label': 'ready-for-human', 'in_verdict': True, 'buttons': ['selfreview']}]" \
	"the snapshot sends the steps to the page"

if have node "the steps cannot be drawn"; then
	OUT=$(page_js - --search '?fixture=1&verdict=checks' 2>&1 <<'JS'
STATE = makeFixture(false);
const pull = n => STATE.pulls.find(p => p.number === n);
const show = n => cardSteps(pull(n)).map(s => `${s.label}:${s.tone}:${s.word}${s.run ? `>${s.run}` : ""}`).join(" ");
console.log("done", show(412));
console.log("waiting", show(409));
console.log("draft", show(407));
console.log("ready", [409, 403].filter(n => STATE.summary.ready.includes(n)).length);
const own = (n, extra) => { Object.assign(pull(n), extra); return cardSteps(pull(n)).find(s => s.label === "Self-review"); };
console.log("failed", own(409, { step_checks: { "Author checklist": "failed" } }).word);
console.log("passed", own(409, { step_checks: { "Author checklist": "passed" }, labels: [] }).word);
console.log("unreported", own(409, { step_checks: {} }).word);
console.log("labelled done", own(407, { labels: ["ready-for-human"] }).run);
const card = prCard(pull(403));
console.log("labels", card.includes(">waiting-self-review<"), card.includes(">backend<"));
console.log("press", prCard(pull(412)).includes("data-step-run"), prCard(Object.assign(pull(407), { labels: [] })).includes('data-step-run="selfreview" data-pr="407"'));
const ran = [];
globalThis.Element = class {};
runButton = (id, n) => ran.push(`${id} ${n}`);
const target = { dataset: { stepRun: "selfreview", pr: "407" }, closest: sel => (sel === "[data-step-run]" ? target : null) };
let stopped = false;
(document.listeners.click || []).forEach(fn => fn({ target, stopPropagation() { stopped = true; } }));
console.log("click", ran.join(), stopped);
const reviewWord = () => cardSteps(pull(412)).find(s => s.key === "review").word;
WFLOW["412"] = { converge: { stale: true, stop: "ready", verdict: "READY", stage: "converge" } };
console.log("stale", reviewWord());
delete WFLOW["412"];
JS
)
	expect "done Review:ok:approved Checks:ok:12/12 Self-review:ok:done Merge:ok:up to date" \
		"on a checks board the card has no Gate step, and a step whose done label is on is done"
	expect "waiting Review:idle:not yet Checks:ok:12/12 Self-review:warn:your turn>selfreviewed Merge:ok:6 behind" \
		"a step whose waiting label is on waits on the author, and offers its waiting-only button on a pull request that is not a draft"
	expect "draft Review:idle:not yet Checks:idle:none Self-review:idle:pending>selfreview Merge:ok:mergeable" \
		"a draft offers the step's draft-only button"
	expect "ready 0" "and the demo counts no pull request that waits on a step as ready"
	expect "failed failed" "a failed check outranks the waiting label"
	expect "passed done" "a passed check is done"
	expect "unreported not yet" "a check not reported yet is not yet"
	expect "labelled done null" "a step that is done offers no press"
	expect "labels false true" "the card's labels leave out the ones a step reads"
	expect "press false true" "only a step with a fitting button is drawn as a press, naming the button and the pull request"
	expect "click selfreview 407 true" "and pressing it runs that button without opening the card"
	expect "stale stale" "a converge verdict of an older tree reads stale on the Review step, over GitHub's approval"

	OUT=$(page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
console.log("gate", cardSteps(STATE.pulls.find(p => p.number === 412)).map(s => s.key).join(" "));
JS
)
	expect "gate review gate checks merge" "a board whose gate decides the verdict has a Gate step and no steps of its own"
fi

section "[gate]: what Run gate runs and how artifacts are read"

OUT=$(py '
full = load("""name = "rocket"
[gate]
run = "make check"
dir = ".checks"
labels = ["unit", "lint"]
tier_script = "tools/tier.sh"
tiered_labels = ["unit"]
push_subset_label = "lint"
blocked_exit = 75
superseded_exit = 76
""")
g = full.gate
print("full", g.run, g.dir, g.labels, g.tier_script == (work / "repo").resolve() / "tools/tier.sh", g.tiered_labels, g.push_subset_label, g.blocked_exit, g.superseded_exit)
print("full on", features.of(full)["gate"])
plain = load("name = \"rocket\"\n[gate]\nlabels = [\"test\"]\n")
g = plain.gate
print("plain", g.run, g.dir, g.labels, g.tier_script, g.tiered_labels, g.push_subset_label, g.blocked_exit, g.superseded_exit)
print("plain on", features.of(plain)["gate"], features.of(plain)["gate_verdicts"])
print("no labels", features.of(load("name = \"rocket\"\n[gate]\nrun = \"x\"\n"))["gate_verdicts"])
print("off", load("name = \"rocket\"\n[gate]\nenabled = false\nrun = \"x\"\n").gate)
print("absent", load("name = \"rocket\"\n[worktrees]\n").gate)
print("dropped keys", load("name = \"rocket\"\n[gate]\nlabels = [\"t\"]\ncopy_command = \"x\"\nverify_command = \"y\"\n").gate.labels)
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
expect "full make check .checks ('unit', 'lint') True ('unit',) lint 75 76" "every [gate] key is read"
expect "full on True" "and a run command turns on the Run gate button"
expect "plain None .gate-runs ('test',) None () None None None" "unset tier and exit keys mean plain pass and fail"
expect "plain on False True" "a gate with no run command draws no Run gate button, but its labels still give verdicts"
expect "no labels False" "a gate with no labels gives no verdict to show"
expect "off None" "[gate] enabled = false turns the gate off"
expect "absent None" "a board with worktrees but no gate requires no labels"
expect "dropped keys ('t',)" "a config still setting the dropped copy_command and verify_command loads and ignores them"
expect "moved gates is now [gate] labels, gate_dir is now [gate] dir" \
	"a gate key still under [worktrees] is refused with where it moved, rather than the gate silently going"
[ "$(printf '%s\n' "$OUT" | grep -c '^refused$')" = 4 ] && pass "a [gate] value of the wrong kind is refused" || fail "gate refusals: $OUT"

OUT=$(py '
from pullman.providers.worktrees import WorktreeProvider
art = {"tree_hash": "h", "exit_code": 0, "command": "pre-commit run --hook-stage pre-push", "gate_tier": "fast"}
def judge(gate, label, **more):
    provider = WorktreeProvider(work / "repo", config.WorktreeConfig(), "main", gate)
    run = provider._judge_label(str(work / "repo"), label, [{**art, **more}], "h", "head")
    return run.verdict, run.tier
plain = config.GateConfig(labels=("hooks",))
print("plain", judge(plain, "hooks"))
pushy = config.GateConfig(labels=("hooks",), push_subset_label="hooks", run="make gate")
print("push", judge(pushy, "hooks"), WorktreeProvider(work, config.WorktreeConfig(), "main", pushy)._judge_label(str(work), "hooks", [art], "h", "head").detail.endswith("run `make gate`"))
print("says whole", judge(pushy, "hooks", partial=False), "says partial", judge(plain, "hooks", command="make lint", partial=True), "says neither", judge(pushy, "hooks", partial=None))
whole, part = {**art, "partial": False, "end_ts": "2026-01-01T10:00:00Z"}, {**art, "partial": True}
def picked(*arts, gate=plain):
    return WorktreeProvider(work, config.WorktreeConfig(), "main", gate)._judge_label(str(work), gate.labels[0], list(arts), "h", "head")
def pick(*arts, gate=plain):
    return picked(*arts, gate=gate).verdict
for when in ("09", "11"):
    timed = {**part, "end_ts": f"2026-01-01T{when}:00:00Z"}
    print("both at", when, pick(whole, timed), pick(timed, whole))
    broke = {**timed, "exit_code": 1}
    print("partial failure at", when, pick(whole, broke), pick(broke, whole))
rerun = {**whole, "exit_code": 1, "end_ts": "2026-01-01T12:00:00Z"}
print("rerun", pick(whole, rerun), pick(rerun, whole))
red, later = {**whole, "exit_code": 1}, {**whole, "end_ts": "2026-01-01T11:00:00Z"}
for name, more in (("blocked", {"could_not_run": True, "exit_code": 70}), ("superseded", {"outcome": "superseded", "exit_code": 71}), ("skipped", {"skipped": True})):
    print("then", name, pick(whole, {**later, **more}), pick(red, {**later, **more}))
    after = picked(red, {**later, **more, "reason": "the disk was full"})
    print("after", name, "|", after.detail)
    print("since", name, "|", after.since)
print("none settles", pick({**whole, "skipped": True}, {**later, "could_not_run": True}))
tiered = config.GateConfig(labels=("ios",), tiered_labels=("ios",))
print("then fast", pick({**whole, "gate_tier": "full"}, later, gate=tiered), pick({**red, "gate_tier": "full"}, later, gate=tiered))
broke, mended = {**part, "exit_code": 1, "end_ts": "2026-01-01T11:00:00Z"}, {**part, "end_ts": "2026-01-01T12:00:00Z"}
print("partial mended", pick(broke, mended), pick(whole, broke, mended))
print("partial not mended", pick(broke, {**mended, "command": "make lint"}), pick(broke, {**mended, "skipped": True}))
print("partial unnamed", pick(whole, {**broke, "command": None}, {**mended, "command": None}))
print("fast mended", pick({**red, "gate_tier": "fast"}, later, gate=tiered))
print("tiered", judge(tiered, "ios"))
')
expect "plain ('verified', None)" "without tier or push keys, a passing artifact is a plain pass"
expect "push ('unverified', None) True" "a push_subset_label artifact from a push vouches for nothing, and the detail names the run command"
expect "says whole ('verified', None) says partial ('unverified', None) says neither ('unverified', None)" \
	"an artifact's own partial field decides for any label, and only without one does its command"
expect "both at 09 verified verified" "a full pass counts beside an earlier partial record, whichever is listed first"
expect "both at 11 verified verified" "and beside a later one"
expect "partial failure at 09 verified verified" "a full pass clears an earlier partial failure"
expect "partial failure at 11 failed failed" "but not a later one, whichever is listed first"
expect "rerun failed failed" "of two whole records the newest is judged"
for name in blocked superseded skipped; do
	expect "then $name verified failed" "a later $name record hides neither a full pass nor a full failure"
done
expect "after blocked | the \`hooks\` gate exited 1. Since then, the \`hooks\` gate could not run: the disk was full. This is not a verdict on the branch, so run it again" \
	"a later blocked record adds its reason after the older result"
expect "after superseded | the \`hooks\` gate exited 1. Since then, the \`hooks\` gate was replaced by a newer run: the disk was full. This is not a verdict on the branch" \
	"and so does a later superseded one"
expect "after skipped | the \`hooks\` gate exited 1" "but a later skipped one adds nothing"
expect "since blocked | the \`hooks\` gate could not run: the disk was full. This is not a verdict on the branch, so run it again" \
	"the later blocked reason is also kept on its own"
expect "since superseded | the \`hooks\` gate was replaced by a newer run: the disk was full. This is not a verdict on the branch" \
	"and so is the superseded one"
expect "since skipped | None" "and a later skipped one leaves none"
expect "none settles blocked" "when no record settles the matter, the newest is reported"
expect "then fast verified failed" "a later fast pass that is not enough leaves the full result standing"
expect "partial mended unverified verified" "a later pass of the same partial run clears its failure, so an older full pass counts again"
expect "partial not mended failed failed" "but a partial pass of another command does not, nor one with nothing in scope"
expect "partial unnamed failed" "nor one that names no command, even when the failure names none either"
expect "fast mended unverified" "a later fast pass clears an earlier fast failure"
expect "tiered ('unverified', 'fast')" "a fast pass on a tiered label with no tier script is not taken as enough"

section "[claude]: how sessions launch, and the prompts switch"

OUT=$(py '
import pullman.actions.claude
import pullman.actions.preferences
from pullman import actions, settings, snapshot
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
expect "chip on" "and the snapshot says prompts are on"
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

section "Settings: one store for every board preference, and the screen"

OUT=$(py '
import types
from pullman import server, settings, snapshot
from pullman.actions.common import ActionError
from pullman.actions.preferences import settings_action
settings.save({})
print("cold", settings.mode(), settings.palette(), settings.keys())
print("night", settings_action({"mode": "night"}).message, settings.load().get("mode"))
print("system", settings_action({"mode": "system"}).message, "mode" in settings.load())
print("palette", settings_action({"palette": "pullman"}).message, "palette" in settings.load())
settings.save({"palette": "fern"})
print("retired", settings.palette())
settings.save({})
print("keys", [settings.clean_key(k) for k in ("Shift+Mod+Enter", "meta+w", "f5", "alt+,")])
print("bad keys", [settings.clean_key(k) for k in ("k", "ctrl+r", "ctrl+shift+r", "mod+mod+k", "hyper+k", "meta+home", "")])
settings_action({"keys": {"ask": "Meta+J"}})
print("stored", settings.keys())
for bad in ({"mode": "dusk"}, {"palette": "neon"}, {"keys": {"ask": "ctrl+r"}}, {"keys": {"nope": "meta+j"}}, {"keys": ["meta+j"]},
            {"work_view": {"by": "mood", "show": {}}}, {"work_view": {"by": "time", "show": {"nope": True}}}, {"work_view": {"by": "time"}},
            {"queue_view": {"show": {"nope": True}}}, {"queue_view": {}}, {"queue_view": None}):
    try:
        settings_action(bad)
        print("accepted", bad)
    except ActionError:
        print("refused setting")
print("kept", settings.keys())
first = settings.work_view()
settings_action({"work_view": {"by": "time", "show": {"prs": 0}}})
print("view", first, settings.work_view(), settings.load().get("work_view") == settings.work_view())
settings.store("work_view", {"by": "time", "show": {"stage": False, "said": False}})
print("retired", settings.work_view(), settings_action({"work_view": {"by": "time", "show": {"stage": True}}}).message, settings.work_view())
import os, re
page = re.search(r"const WORK_PARTS = \{(.*?)\};", open(os.environ["PKG"] + "/web/js/work.js").read(), re.S).group(1)
print("page parts", set(re.findall(r"^  (\w+): \[", page, re.M)) == settings.WORK_PARTS)
page = re.search(r"const KEEP_DROPS_LABELS = \{(.*?)\};", open(os.environ["PKG"] + "/web/js/settings.js").read()).group(1)
print("page keeps", re.findall(r"(\w+):", page) == list(settings.DROP_DAYS))
first = settings.queue_view()
settings_action({"queue_view": {"show": {"said": 1}}})
print("queue view", first, settings.queue_view())
page = re.search(r"const QUEUE_PARTS = \{(.*?)\n\};", open(os.environ["PKG"] + "/web/js/queue.js").read(), re.S).group(1)
print("queue parts", set(re.findall(r"^    (\w+): \[", page, re.M)) == settings.QUEUE_PARTS)
settings.store("work_view", None)
settings.store("queue_view", None)
settings.set_model("haiku")
settings_action({"keys": {}})
print("cleared", sorted(settings.load()))
cfg = load("name = \"rocket\"\n[claude]\nmodel = \"sonnet\"\npermission_mode = \"acceptEdits\"\n")
settings.set_mode("day")
board = snapshot.Board(cfg)
got = board.snapshot(blocking=True)["settings"]
board.close()
print("snapshot", got["mode"], got["palette"], got["keys"], got["config_model"], got["config_permission_mode"])
sent = []
fake = types.SimpleNamespace(_send=lambda status, body, kind: sent.append((int(status), body.decode(), kind)))
server.BoardHandler._board_theme_js(fake, {})
print("script", sent)
')
expect "cold system pullman {}" "with nothing stored the mode follows the system, the palette is Pullman and every shortcut is on its default"
expect "night the board stays night night" "a mode is stored with the board"
expect "system the board follows the system appearance False" "and System, the default, is stored as nothing"
expect "palette theme saved True" "while the default palette is kept as the repo's own pick"
expect "retired pullman" "a stored palette the board no longer has shows the default"
expect "view {'by': 'stage', 'show': {}} {'by': 'time', 'show': {'prs': False}} True" "what the Tasks tab shows is stored, its stages by default"
expect "page parts True" "the board accepts every card part the Tasks tab offers"
expect "page keeps True" "Settings offers every time the board can keep a dropped file for"
expect "retired {'by': 'time', 'show': {'said': False}} saved {'by': 'time', 'show': {}}" \
	"a view naming a part the card no longer has keeps its other parts, stored or sent"
expect "queue view {'show': {}} {'show': {'said': True}}" "what the merge queue's cards show is stored"
expect "queue parts True" "the board accepts every card part the merge queue offers"
expect "keys ['mod+shift+enter', 'meta+w', 'f5', 'alt+,']" "a shortcut is stored in one spelling, its modifiers in order"
expect "bad keys [None, None, None, None, None, None, None]" "a bare key, a Ctrl letter the terminal needs and a malformed key are refused"
expect "stored {'ask': 'meta+j'}" "a moved shortcut is stored"
[ "$(printf '%s\n' "$OUT" | grep -c '^refused setting$')" = 11 ] && pass "an unknown mode, palette, command, key, Task column or card part is refused" || fail "setting refusals: $OUT"
expect "kept {'ask': 'meta+j'}" "and a refusal leaves what was stored"
expect "cleared ['model']" "every setter writes through one store, so clearing the shortcuts keeps the model"
expect "snapshot day pullman {} sonnet acceptEdits" "the snapshot carries the mode, the palette, the shortcuts and the config's fallbacks"
expect "script [(200, 'window.BOARD_THEME = {\"mode\": \"day\", \"palette\": \"pullman\"};\n', 'text/javascript; charset=utf-8')]" "the board serves its mode and palette as a script for the first paint"

OUT=$(PULLMAN_STATE_ROOT="$WORK/shared" py '
import json, subprocess
from pullman import settings
from pullman.actions.preferences import settings_action
from pullman.providers import UnreadableState
def board(name):
    state.adopt(state.default_dir(name))
own = lambda name: (state.default_dir(name) / "settings.json").read_text()
shared = state.state_root() / ".host" / "settings.json"
board("acme"); settings_action({"mode": "night"}); settings_action({"palette": "heather"})
board("gizmo")
print("apart", settings.mode(), settings.shared(), shared.parent.exists())
shared.parent.mkdir()
settings_action({"mode": "day"})
print("no file yet", json.loads(own("gizmo")), shared.exists())
shared.write_text(json.dumps({"mode": "day", "model": "opus", "prompts": "off", "moved": {
    "model": {"from": "acme", "others": {"gizmo": "haiku"}}, "mode": {"from": None, "others": {"acme": "night"}}}}))
board("acme"); before = own("acme")
print("read", settings.mode(), settings.model(), settings.palette(), settings.prompts(), sorted(settings.moved()))
settings_action({"model": "sonnet"})
print("own file", own("acme") == before, sorted(settings.moved()))
settings_action({"palette": "nord"})
print("repo setting", json.loads(own("acme")), "palette" in json.loads(shared.read_text()))
board("gizmo")
print("other board", settings.model(), settings.palette(), oct(shared.stat().st_mode & 0o777), oct((shared.parent / "settings.lock").stat().st_mode & 0o777))

# A running board holds its last snapshot, which a save in another board cannot drop.
import time
from pullman import snapshot
running = snapshot.Board(load("name = \"rocket\"\n"))
def polled():
    return running.snapshot()["settings"]["model"]
held = polled()
subprocess.run([sys.executable, "-c", """
import sys
from pullman import settings, state
state.adopt(state.default_dir("acme"))
settings.store("model", "fable")
"""], check=True)
saved_at = time.time()
while polled() != "fable" and time.time() - saved_at < 60:
    time.sleep(0.05)
# The memo is what kept the old value, and it ends before the page asks again.
print("reaches", held, polled(), snapshot.SNAPSHOT_MEMO_SECONDS < 2)
running.close()

# Each board is the only one to save its key, so an older value read back is a lost save.
saver = """
import pathlib, sys, time
from pullman import settings, state
key, gate = sys.argv[1], pathlib.Path(sys.argv[3])
state.adopt(state.default_dir(sys.argv[2]))
gate.with_suffix("." + key).touch()
while not gate.exists():
    time.sleep(0.005)
lost = 0
for n in range(150):
    value = sys.argv[4 + n % 2]
    settings.store(key, value)
    lost += settings.load().get(key) != value
print(lost)
"""
gate = work / "gate"
savers = [subprocess.Popen([sys.executable, "-c", saver, key, name, str(gate), *values], stdout=subprocess.PIPE, text=True)
          for key, name, values in (("mode", "acme", ("day", "night")), ("model", "gizmo", ("opus", "haiku")))]
while not all(gate.with_suffix("." + key).exists() for key in ("mode", "model")):
    assert all(s.poll() is None for s in savers), "a board died before its first save"
    time.sleep(0.01)
gate.touch()
print("lost", [s.communicate()[0].strip() for s in savers], settings.mode(), settings.model())

shared.write_text("{")
print("damaged", settings.mode(), settings.model(), settings.palette())
try:
    settings_action({"mode": "day"})
except UnreadableState as exc:
    print("refused", str(shared) in str(exc), shared.read_text())
print("repo still saves", settings_action({"palette": "umber"}).ok, settings.palette())
settings_action({"palette": "pullman"})
settings_action({"personal": {"palette": "nord"}, "scope": "all"})
print("own default", settings.palette())
')
expect "apart system () False" "where no host ever ran, each board keeps its own settings"
expect "no file yet {'mode': 'day'} False" "and still does while the host has not made the shared file"
expect "read day opus heather None ['mode', 'model']" "once it exists, a board takes the shared settings from it and the repo's from its own file"
expect "own file True ['mode']" "a shared setting saved leaves the board's own file alone, and no longer says where it came from"
expect "repo setting {'mode': 'night', 'palette': 'nord'} False" "a repo's setting stays in its board's file, beside what the board held before"
expect "other board sonnet pullman 0o600 0o600" "every other board reads the new value, from a file only the owner reads"
expect "reaches sonnet fable True" "a setting saved in one board shows in another running one within a poll"
expect "lost ['0', '0'] night haiku" "two boards saving different settings at the same time lose neither"
expect "damaged system None pullman" "a damaged shared file reads as nothing set"
expect "refused True {" "and a save names the file and leaves it as it is"
expect "repo still saves True umber" "while a repo's own settings still save"
expect "own default pullman" "a repo that picked the default theme keeps it when the All repos theme changes"

OUT=$(PULLMAN_STATE_ROOT="$WORK/first-host" py '
import json, threading
from pullman import settings
state.adopt(state.default_dir("acme"))
host = state.state_root() / ".host"
settings.set_personal("all", {"mode": "day"})
print("no host", settings.mode(), json.loads((host / "preferences.json").read_text()))
saving = threading.Thread(target=settings.set_personal, args=("all", {"mode": "night"}))
with state.locked(host / "settings.lock"):
    saving.start()
    saving.join(0.5)
    print("waits", saving.is_alive())
    (host / "settings.json").write_text(json.dumps({"mode": "day"}))
saving.join(30)
print("first host", saving.is_alive(), settings.mode(), json.loads((host / "settings.json").read_text()))
try:
    settings.set_personal("all", {"mode": "day", "labels": "flat"})
except ValueError as exc:
    print("mixed", exc, settings.mode())
')
expect "no host day {'mode': 'day'}" "an All repos mode is kept with the personal defaults while no host has run"
expect "waits True" "saving one waits for a host that is making the shared file"
expect "first host False night {'mode': 'night'}" "and then lands in that file"
expect "mixed Save the shared mode separately night" "a shared mode sent with another preference is refused"

PAGE_HEAD=$(sed -n '/<head>/,/<\/head>/p' "$PKG/web/index.html")
if printf '%s\n' "$PAGE_HEAD" | grep -A1 'src="board-theme.js"' | contains -F 'src="js/theme.js"'; then
	pass "the page loads the board's theme straight before the script that paints it"
else
	fail "board-theme.js is not loaded straight before js/theme.js in the page's head"
fi

OUT=$(PYTHONPATH="$BOARD" python3 -c '
import re, sys
from pullman import settings
page = open(sys.argv[1]).read()
table = page[page.index("const KEYMAP = ["):page.index("];", page.index("const KEYMAP = ["))]
print("ids", tuple(re.findall(r"id: \"(\w+)\"", table)) == settings.SHORTCUTS)
theme = open(sys.argv[2]).read()
registry = theme[theme.index("var PALETTES = ["):theme.index("];", theme.index("var PALETTES = ["))]
css = open(sys.argv[3]).read()
blocks = re.findall(r"\[data-palette=\"(\w+)\"\] \{", css)
print("palettes", tuple(re.findall(r"id: \"(\w+)\"", registry)) == settings.palettes() == tuple(dict.fromkeys(blocks)))
host = re.search(r"const SHARED: .*? = \[(.*?)\];", open(sys.argv[4]).read(), re.S).group(1)
print("shared", {"mode", *re.findall(r"\"(\w+)\"", host)} == set(settings.SHARED))
' "$PKG/web/js/keys.js" "$PKG/web/js/theme.js" "$PKG/web/board.css" "$PKG/host/src/settings.rs" 2>&1)
expect "shared True" "the host and the boards name the same shared settings"
expect "ids True" "the page's keymap and the board's list of shortcuts name the same commands"
expect "palettes True" "the page's palettes and the stylesheet's blocks, which the board reads, name the same palettes"

if have node "the Settings screen cannot be driven"; then
	if OUT=$(page_js "$FIXTURES/board-settings-host-harness.js" --search 'b/rocket/?x=1' 2>&1); then
		pass "under a host, Settings lists the machine's pages, then one per repo ($(printf '%s\n' "$OUT" | grep -c '^ok') checks)"
	else
		fail "settings under a host: $(printf '%s\n' "$OUT" | grep -v '^ok' | tr '\n' ' ')"
	fi
	if OUT=$(page_js "$FIXTURES/board-settings-harness.js" 2>&1); then
		pass "the Settings screen, its keymap and the theme work as drawn ($(printf '%s\n' "$OUT" | grep -c '^ok') checks)"
	else
		fail "settings: $(printf '%s\n' "$OUT" | grep -v '^ok' | tr '\n' ' ')"
	fi
	paint_with() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
STATE.settings.mode = "day";
syncTheme();
console.log("theme", document.documentElement.getAttribute("data-theme"));
JS
	}
	OUT=$(paint_with '?theme=night')
	expect "theme day" "a tab still carrying the old ?theme= follows the board's mode"
	OUT=$(paint_with '?pin=night')
	expect "theme night" "?pin= holds the page on its theme, for a screenshot"
	grep -qE 'id="(boardmodel|boardlanes|boardeditor|promptsbtn|chrome-theme)"' "$PKG/web/index.html" &&
		fail "a header control Settings replaced is still on the page" ||
		pass "the header's model, lanes, editor, prompts and theme controls live only in Settings"
	grep -qE '\b(confirm|prompt|alert)\(' "$PKG/web/js/settings.js" &&
		fail "Settings asks through a native dialog" ||
		pass "Settings confirms in place, never through a native dialog"
fi

section "the page draws only what the config turns on"

if have node "the page cannot be drawn"; then
	draw_pr_view() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
PRVIEW = 412;
renderPRView();
const ids = html => [...html.matchAll(/id="pv-([a-z-]+)"/g)].map(m => m[1].replace(/^act-/, "")).join(" ") || "none";
const head = () => el("pv-acts").innerHTML, side = () => el("pv-facts").innerHTML;
console.log("header", ids(head()));
console.log("side", ids(side()));
console.log("typed", side().includes("Types /converge 412"), head().includes("Types /merge 412"), side().includes("Runs make gate in the branch&#39;s worktree"),
  viewMenuHTML("next").includes("Types /rebase main"));
console.log("custom", />PR Audit<\/button>/.test(side()), side().includes("Read-only audit of the pull request. Types /pr-audit 412"));
const pr = STATE.pulls.find(p => p.number === 412);
const drawn = (state, busy = []) => {
  pr.state = state; WF_BUSY = new Set(busy); renderPRView();
  return `${ids(head())} / ${ids(side())}`;
};
console.log("states", [drawn("OPEN"), drawn("MERGED"), drawn("CLOSED"), drawn("MERGED", ["412"])].join(" | "));
pr.state = "OPEN"; WF_BUSY = new Set();
const pill = (state, draft) => {
  pr.state = state; pr.draft = draft; renderPRView();
  const m = /^<span class="stblock ([a-z]*)"><svg [^]*<\/svg>([A-Za-z]+)<\/span>$/.exec(el("pv-pill").innerHTML);
  return m ? `${m[1] || "plain"} ${m[2]}` : el("pv-pill").innerHTML || "none";
};
console.log("title", el("pv-title").textContent, el("pv-num").textContent);
console.log("pill", [pill("OPEN", false), pill("OPEN", true), pill("MERGED", false), pill("CLOSED", true), pill("OPEN", false)].join(" | "));
const tabs = el("pv-tabs");
console.log("tabs", tabs.hidden, (tabs.innerHTML.match(/data-pv-tab="[a-z]+"/g) || []).join(" "), PR_TAB);
showPRTab("checks");
console.log("checks tab", PR_TAB, /All checks have passed|Some checks/.test(el("pv-checks-list").innerHTML), /\d+ of \d+ done/.test(el("pv-checks-list").innerHTML));
PRVIEW_LIVE = ["main"]; WFLOW["412"] = { superseded: { audit: ["a1"], review: ["r1"], converge: ["c1"] } };
drawFacts();
console.log("live", ids(side()));
renderPastSessions();
const folded = el("pv-past").hidden;
togglePastSessions();
console.log("past", folded, el("pv-past").hidden, /1 conversation</.test(side()), (el("pv-past").innerHTML.match(/data-past="[^"]*"/g) || []).join(" "));
PRVIEW = "work:rocket-work-1"; renderPRView();
console.log("work tabs", el("pv-tabs").hidden, PR_TAB, head() === "", el("pv-num").textContent === "");
PRVIEW = 412; PRVIEW_BUILT = null;
renderMachine(); todoAction("open");
console.log("deck", el("machinesum").hidden, el("panel-mq").hidden, el("panel-work").hidden,
  el("todo-cmd").hidden, el("todo-cmd-name").textContent || "none", el("chrome").hidden);
todoAction("close");
console.log("machine", /not configured/.test(el("machine").innerHTML), el("machine").innerHTML.length > 0);
const queued = el("machine").innerHTML.split('class="mrow"').find(row => row.includes("waiting for browsers")) || "";
console.log("device queue", /#401/.test(queued), /gives up in 1h\b/.test(queued));
JS
	}
	OUT=$(draw_pr_view '?fixture=1')
	expect "header devrun merge" "with every feature on, the header has Run and the next step, and nothing else of its own"
	expect "side converge audit editor gate hand open" "and the side panel has every other button, each on the row it changes"
	expect "custom true true" "a configured button is drawn with its label, and says the command it types"
	expect 'tabs false data-pv-tab="session" data-pv-tab="conversation" data-pv-tab="commits" data-pv-tab="checks" data-pv-tab="files" session' \
		"a pull request opens on its Session tab"
	expect "states devrun merge / converge audit editor gate hand open | devrun / audit editor dismiss open | devrun / audit editor dismiss open | devrun / audit editor open" \
		"a merged or closed pull request has no Merge, Converge, gate or draft button, and has Remove unless a session still works"
	expect "live converge audit editor gate hand park past-toggle" "a session that runs is parked from the panel"
	expect "pill ok Open | plain Draft | merged Merged | bad Closed | ok Open" \
		"the header marks the pull request open, draft, merged or closed in GitHub's colours"
	expect "checks tab checks true true" "the Checks tab lists the checks under a summary, grouped by workflow"
	expect "title feat(api): paginate the search endpoint #412" "a pull request's number follows its title"
	expect "work tabs true session true true" "a task session has no tabs, no pull request actions and no number"
	expect 'past true false true data-past="converge"' "only a conversation some action can bring back is offered, once asked for"
	expect "typed true true true true" "and each button says the command it types or runs"
	expect "deck false false true false /pr false" "the machine panel, merge queue, work prefix command and demo switch are all drawn"
	expect "machine false true" "and the machine panel says nothing about what is not configured"
	expect "device queue true true" "a device pool lists who waits for it, with the PR its worktree carries and when it gives up"

	OUT=$(draw_pr_view '?fixture=1&features=github')
	expect "header none" "with none configured, the header draws no Run, Rebase or Merge"
	expect "side editor open" "the side panel no Converge or gate"
	expect "custom false false" "and no button of its own"
	expect "states none / editor open | none / editor dismiss open | none / editor dismiss open | none / editor open" "and a finished pull request there still has Remove"
	expect "deck true false true true none false" "the machine summary and work prefix command are not drawn, and the queue takes the width"
	OUT=$(draw_pr_view '?fixture=1&features=machine,lanes')
	expect "deck false true false true none false" "a board with no merge queue shows Tasks in its place"
	OUT="tabs $(grep -oE 'data-board-tab="[a-z]+"' "$PKG/web/index.html" | cut -d'"' -f2 | tr '\n' ' ')"
	expect "tabs queue work review pulls issues runner coord ask " "Tasks sits right after the merge queue in the tab row"

	OUT=$(page_js - --search '?fixture=1&verdict=checks' 2>&1 <<'JS'
STATE = makeFixture(false);
PRVIEW = 412;
const pr = STATE.pulls.find(p => p.number === 412);
pr.head_sha = "abc123";
const shown = () => { renderPRView(); return el("pv-facts").innerHTML.includes('id="pv-act-selfreviewed"') ? "shown" : "hidden"; };
console.log("unset", shown());
Object.assign(pr, { verdict: "checks_waiting", waiting_steps: ["Self-review"] });
STATE.project.viewer = null;
console.log("no viewer", shown());
STATE.project.viewer = pr.author;
console.log("waiting", shown(), "|", verdictWord(pr));
STATE.project.viewer = "someone-else";
console.log("not yours", shown(), "|", verdictWord(pr));
STATE.project.viewer = pr.author;
pr.state = "MERGED";
console.log("merged", shown());
JS
)
	expect "unset hidden" "a waiting-only button is not drawn on a pull request that is not waiting"
	expect "waiting shown | waiting on Self-review · approved" \
		"one whose step waits offers the button, and its card names the step it waits on"
	expect "no viewer hidden" "while the board does not know who the viewer is, no button is drawn"
	expect "not yours hidden | waiting on Self-review · approved" \
		"another author's pull request has no button, but its card still says what it waits on"
	expect "merged hidden" "and a finished one has no button"

	OUT=$(page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
STATE.project.trunk = "main";
const pr = STATE.pulls.find(p => p.number === 412);
const which = html => html.includes(`data-pr-ready="412"`) ? "ready" : html.includes(`data-pr-draft="412"`) ? "draft" : "none";
// The state in the card header, then the button that the card, the PR view and the Pull requests tab offer.
const everywhere = () => {
  renderPRView();
  const card = prCard(pr), state = /class="n"><svg[^>]* data-state="(\w+)"/.exec(card);
  return [state && state[1], which(card), which(el("pv-facts").innerHTML),
    which(pullRowHTML({ ...pr, state: (pr.state || "OPEN").toLowerCase() }, true))].join(" ");
};
PRVIEW = 412;
el("prview").hidden = false;
STATE.project.can_write = false;
pr.draft = false;
STATE.project.viewer = pr.author;
console.log("own open", everywhere());
pr.draft = true;
console.log("own draft", everywhere());
pr.state = "MERGED";
console.log("merged", everywhere());
delete pr.state;
STATE.project.viewer = "someone-else";
console.log("reader draft", everywhere());
pr.draft = false;
console.log("reader open", everywhere());
STATE.project.can_write = true;
console.log("writer open", everywhere());
pr.draft = true;
console.log("writer draft", everywhere());
STATE.project.can_write = false;
STATE.project.viewer = null;
console.log("no viewer", everywhere());
STATE.project.viewer = pr.author;
const asked = [], posted = [];
let answer = false;
askConfirm = async m => { asked.push(m); return answer; };
fetch = async (url, opts) => { posted.push(`${url} ${opts.body}`); return { ok: true, status: 200, json: async () => ({ ok: true, message: "ok" }) }; };
toast = () => {};
poll = () => {};
(async () => {
  pr.base = "main";
  await readyPR(412);
  console.log("trunk", asked.length, posted.length);
  pr.base = "feat/lower";
  await readyPR(412);
  console.log("stacked declined", asked.length, posted.length, asked[0].includes("feat/lower"));
  answer = true;
  await readyPR(412);
  console.log("stacked confirmed", asked.length, posted.join(" "));
  posted.length = 0;
  await readyPR(412, true);
  console.log("to draft stacked", asked.length, posted.join(" "));
})();
JS
)
	expect "own open open none draft draft" "a card shows an open pull request's state and no button, and your own has To draft in the PR view and the Pull requests tab"
	expect "own draft draft none ready ready" "a draft's card shows it is one, and your own has Mark ready in both"
	expect "merged  none none none" "a merged one offers neither anywhere"
	expect "reader draft draft none none none" "without write access another author's draft offers neither, as on GitHub"
	expect "reader open open none none none" "nor does one that is not a draft"
	expect "writer open open none draft draft" "with write access another author's has To draft in both"
	expect "writer draft draft none ready ready" "and a draft of theirs has Mark ready in both"
	expect "no viewer draft none none none" "while the board does not know who the viewer is, no button is drawn, but the card still shows a draft"
	expect "trunk 0 1" "a draft on the trunk is marked ready without a confirm"
	expect "stacked declined 1 1 true" "a stacked draft asks first, naming its base, and declining sends nothing"
	expect 'stacked confirmed 2 /api/pr/ready {"pr":"412"} /api/pr/ready {"pr":"412"}' "and confirming marks it ready"
	expect 'to draft stacked 2 /api/pr/ready {"pr":"412","draft":true}' "converting even a stacked one to a draft asks nothing and posts the draft flag"

	too_old() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
const warned = n => /class="step t-warn" data-step="merge"[\s\S]*?<span>\d+ behind<\/span>/.test(prCard(STATE.pulls.find(p => p.number === n)));
console.log("old", warned(403));
console.log("fresh", warned(409));
JS
	}
	OUT=$(too_old '?fixture=1')
	expect "old true" "a gate pass too many commits behind the trunk shows its distance as a warning"
	expect "fresh false" "a pass close to the trunk does not"
	OUT=$(too_old '?fixture=1&verdict=checks')
	expect "old false" "checks run on the merged result, so their pass is never called too old"

	draw_unread() {
		page_js - 2>&1 <<'JS'
STATE = { project: { repo: "acme/rocket", trunk: "dev" }, features: {}, pulls: [] };
PRVIEW = 77;
renderPRView();
console.log("unread", el("pv-gh").hidden, el("pv-gh").href);
STATE.project.repo = null;
renderPRView();
console.log("norepo", el("pv-gh").hidden);
PRVIEW = "work:rocket-new-1";
renderPRView();
console.log("work", el("pv-gh").hidden, el("pv-related").hidden);
console.log("fixture", el("chrome").hidden);
JS
	}
	OUT=$(draw_unread)
	expect "unread false https://github.com/acme/rocket/pull/77" "a pull request the board has not read links through the configured repo"
	expect "norepo true" "and a board with no repo draws no link"
	expect "work true true" "a session with no pull request and no card draws neither the link nor the side panel"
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

if grep -qE 'github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+' "$PKG/web/js/prview.js" "$PKG/web/js/viewpanel.js" "$PKG/web/js/refs.js"; then
	fail "the PR view links to one hard-coded repo"
else
	pass "the PR view names no repo of its own"
fi
if grep -q 'behind dev' "$PKG/web/js/prview.js" "$PKG/web/js/viewpanel.js"; then
	fail "the PR view says behind dev whatever the trunk"
else
	pass "the PR view names the configured trunk"
fi
# Boot's only device read is in bootViews, behind the feature check.
BOOT_READS=$(grep -v '^ *//' "$PKG/web/js/boot.js" | grep -c 'fetchDevices(' || true)
BOOT_VIEWS=$(awk '/^function bootViews\(\) \{/,/^\}/' "$PKG/web/js/boot.js")
if [ "$BOOT_READS" != 1 ] || ! printf '%s\n' "$BOOT_VIEWS" | grep -qF 'if (!FIXTURE && feature("appruns")) fetchDevices();' ||
	! grep -q 'setInterval(refreshDevices,' "$PKG/web/js/boot.js"; then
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
# in_verdict = false needs verdict = "checks", so it is read apart from the artifact verdict.
cfg = config.parse(re.sub(r"(?m)^in_verdict.*\n", "", full).encode(), None, work / "repo")
print("uncommented", sorted(k for k, v in features.of(cfg).items() if not v) or "all on", cfg.github.verdict)
checks = full.replace("verdict = \"artifacts\"", "verdict = \"checks\"")
print("held out", [s.check for s in config.parse(checks.encode(), None, work / "repo").github.steps if not s.in_verdict])
print("enabled lines", len(re.findall(r"(?m)^#? *enabled *= *true", text)))
')
expect "as shipped accounts check_verdicts github" "as shipped, the example turns on the merge queue, judged by its checks, and nothing else but the accounts every board has"
expect "uncommented ['check_verdicts'] artifacts" "and every commented section in it is valid config that turns its feature on, the one verdict source it names among them"
expect "held out ['Author checklist']" "and its step kept out of the verdict is valid config under the checks verdict"
expect "enabled lines 0" "it never needs enabled = true, since a section turns its feature on"

section "the full config's block offers the buttons, commands and verdicts"

# tests/fixtures/full-board.toml with its config block offers the same buttons,
# types the same commands and reaches the same verdicts as the built-in defaults did.
OUT=$(py '
import subprocess, shutil
import pullman.actions.common
import pullman.actions.pr_sessions
from pullman import actions, workflow
from pullman.providers.worktrees import WorktreeProvider
full = config.load(str(fixtures / "full-board.toml"), cwd=work / "repo")
f = features.of(full)
print("buttons", all(f[k] for k in config.ACTION_KEYS + ("gate", "work_prefix", "app_run")))
sessions.adopt("rocket")
class Engine:
    sent = None
    def available(self): return True
    def live(self): return []
    def exists(self, name): return False
    def launched(self, name): return (None, None)
    def ensure(self, pr, cwd, cmd, kind):
        self.cmd = cmd
        return (f"rocket-pr-{pr}", True)
    def restart(self, pr, cwd, cmd, kind): return f"rocket-pr-{pr}-{kind}"
    def wait_until_ready(self, name, timeout): return True
    def send(self, name, text): self.sent = text
tree = work / "repo"
pulls = [{"number": 7, "branch": "feat/x", "base": "dev"}]
for action in ("rebase", "merge"):
    engine = Engine()
    actions.pr_sessions.session_action(tree, {"pr": "7", "action": action}, cwd=tree, engine=engine, pulls=pulls, actions=full.actions)
    print(action, engine.sent)
print("converge", full.actions.command("converge"))
print("work", repr(full.work.prefix), "gate", full.gate.run)

# Verdicts, judged in a repo carrying the tier script the config names.
repo = work / "full-repo"
(repo / "scripts").mkdir(parents=True)
shutil.copy(fixtures / "gate-tier.sh", repo / "scripts" / "gate-tier.sh")
git = lambda *a: subprocess.run(["git", "-C", str(repo), *a], check=True, capture_output=True)
git("init", "-q", "-b", "dev")
git("-c", "user.email=t@t", "-c", "user.name=t", "-c", "core.hooksPath=/dev/null", "commit", "-q", "--allow-empty", "-m", "one")
git("update-ref", "refs/remotes/origin/dev", "HEAD")
gate = config.load(str(fixtures / "full-board.toml"), cwd=repo).gate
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
print("codes", full.gate.blocked_exit, full.gate.superseded_exit)
red = full.trunk_red
print("trunk_red", red.script, red.lead, red.session_env, full.github.verdict)

# The full config without the block, its gate keys still under [worktrees].
text = (fixtures / "full-board.toml").read_text()
today = text[:text.index("# -- the block")] + text[text.index("# -- end of the block"):]
today = today.replace("[worktrees]\nenabled  = true\n", "[worktrees]\nenabled  = true\ngate_dir = \".gate-runs\"\ngates = [\"ios\"]\n")
try:
    load(today)
    print("today accepted")
except config.ConfigError as exc:
    print("today", str(exc).split(": ", 1)[1])
')
expect "buttons True" "every button the board drew is drawn"
expect "rebase /rebase dev" "Rebase types /rebase onto the PR's base, dev"
expect "merge /merge 7" "Merge types /merge with the PR number"
expect "converge /converge" "Converge types /converge"
expect "work '/pr ' gate just gate" "a new task runs through /pr and Run gate runs just gate"
expect "hooks ('verified', None)" "a hooks artifact from the gate verifies"
expect "hooks pushed ('unverified', None)" "one recorded by a push does not"
expect "ios fast ('verified', 'fast')" "a fast ios pass on a tree that needs no more verifies, as a fast tier"
expect "android full ('verified', 'full')" "an android pass with no tier counts as full"
expect "red ('failed', 'full')" "a non-zero exit fails"
expect "today gate_dir is now [gate] dir, gates is now [gate] labels" \
	"the same file with its gate keys still under [worktrees] is refused, naming where each moved"
expect "codes 70 71" "and a run exiting 70 reads as blocked and 71 as superseded, as before"
expect "trunk_red scripts/dev-red.py True (('ROCKET_DEV_RED', '1'),) artifacts" \
	"the red trunk keeps its old script, its lead and the variable marking the lead's work, and the gate artifacts stay the verdict"

section "[github] verdict: where a pull request's verdict comes from"

OUT=$(py '
import shlex
gate = "[gate]\nlabels = [\"test\"]\n"
def verdict(text):
    try:
        cfg = load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\n" + text)
        f = features.of(cfg)
        return cfg.github.verdict, f["gate_verdicts"], f["check_verdicts"]
    except config.ConfigError as exc:
        return "refused: " + str(exc).split(": ", 1)[1]
print("default", verdict(""))
print("labelled", verdict(gate))
print("unlabelled gate", verdict("[gate]\nrun = \"x\"\n"))
print("checks over gate", verdict("verdict = \"checks\"\n" + gate))
print("none", verdict("verdict = \"none\"\n" + gate))
print("artifacts bare", verdict("verdict = \"artifacts\"\n"))
print("unknown", verdict("verdict = \"ci\"\n"))
cfg = load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\ntrunk = \"dev\"\ntrunk_patterns = [\"v*-dev\"]\nauthor = \"@me\"\nrequired_checks = [\"lint\"]\n")
gh = cfg.github
print("keys", gh.author, gh.required_checks, [b for b in ("dev", "v2-dev", "v2-dev-x", "main", "feat/v2-dev", None) if gh.is_trunk(b)])
print("bracket", verdict("trunk_patterns = [\"v[0-9]-dev\"]\n"))
print("no github", load("name = \"rocket\"\n" + gate).verdict, load("name = \"rocket\"\n").verdict)
self_review = "[github.self_review]\ncheck = \"PR Hygiene\"\ncomment = \"/self-reviewed\"\nwaiting_label = \"waiting-self-review\"\n"
gh = "name = \"rocket\"\n[github]\nrepo = \"a/b\"\n"
cfg = load(gh + self_review)
print("self_review step", cfg.github.steps)
print("self_review button", cfg.actions.buttons)
print("self_review note", cfg.notes, load(gh).notes)
own = "[[github.steps]]\nname = \"Hygiene\"\ncheck = \"PR Hygiene\"\nwaiting_label = \"waiting-self-review\"\ndone_label = \"done\"\nbuttons = [\"selfreview\"]\n"
own += "[actions]\npreset = \"claude-toolbox\"\n[[actions.buttons]]\nid = \"selfreview\"\nlabel = \"Ready\"\nrun = \"gh pr ready {pr}\"\nwhen = \"draft\"\n"
cfg = load(gh + self_review + own)
print("self_review joined", cfg.github.steps, [b.id for b in cfg.actions.buttons], cfg.actions.preset)
print("self_review joined note", "buttons = [\"selfreview\", \"selfreviewed\"] on" in cfg.notes[0])
others = [f"[[github.steps]]\nname = \"S{i}\"\ncheck = \"x{i}\"\n" for i in range(4)]
full = load(gh + self_review + "".join(others[:3]))
room = ". A card has room for 3 steps, so remove one of yours first"
print("self_review fourth", [s.name for s in full.github.steps], full.notes[0].endswith(room), room in load(gh + self_review + "".join(others[:2])).notes[0])
print("self_review many", verdict(self_review + "".join(others)))
off = own.replace("[actions]", "enabled = false\n[actions]").replace("\"selfreview\"\nlabel", "\"selfreviewed\"\nenabled = false\nlabel")
cfg = load(gh + self_review + "".join(others[:2]) + off)
print("self_review off", [(s.name, s.buttons) for s in cfg.github.steps], [(b.id, b.when) for b in cfg.actions.buttons], room in cfg.notes[0])
cfg = load("accent = 1\n" + gh + "limt = 1\n" + self_review + own + "hnt = \"x\"\n[theme]\naccent_day = \"#000\"\n")
print("self_review unused", [keys for path, keys in config.unused_keys(cfg) if path == cfg.source])
named = "[[github.steps]]\nname = \"self-review\"\ncheck = \"x\"\n"
print("self_review named", [(s.name, s.check) for s in load(gh + self_review + named).github.steps])
def migrated(button):
    cfg = load(gh + self_review + "[[actions.buttons]]\nid = \"selfreviewed\"\nlabel = \"Mine\"\n" + button)
    return cfg.github.steps[0].buttons, [(b.id, b.run) for b in cfg.actions.buttons]
print("self_review typed id", migrated("command = \"/mine\"\n"))
print("self_review other id", migrated("run = \"mine\"\n"))
print("self_review own id", migrated("run = \"mine\"\nwhen = \"waiting\"\n"))
button = load(gh + self_review.replace("/self-reviewed", "/it\x27s {head} {x}")).actions.buttons[0]
print("self_review braces", config.template_fields(button.run), shlex.split(button.run)[-1], "|", button.confirm)
print("self_review steps", verdict("steps = 3\n" + self_review))
print("self_review gap", verdict("self_review = { check = \"PR Hygiene\", comment = \"/self-reviewed\" }\n"))
print("self_review blank", verdict("self_review = { check = \"PR Hygiene\", comment = \" \", waiting_label = \"x\" }\n"))
print("self_review kind", verdict("self_review = \"PR Hygiene\"\n"))
print("self_review none", verdict("verdict = \"none\"\n" + self_review), "|", verdict("verdict = \"none\"\n" + self_review + own))
print("self_review required", verdict("required_checks = [\"PR Hygiene\"]\n" + self_review))
bot = "[github.review_bot]\nlogin = \"manki-review\"\ncheck = \"Manki\"\nalso = [\"coderabbitai\"]\nci_skip = [\"PR Hygiene\"]\nrequest = \"/manki review\"\n"
print("review_bot", load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\n" + bot).github.review_bot)
print("review_bot bare", load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\n[github.review_bot]\nlogin = \"m\"\ncheck = \"M\"\n").github.review_bot)
print("no review_bot", load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\n").github.review_bot)
print("review_bot gap", verdict("review_bot = { login = \"m\" }\n"))
print("review_bot quote", verdict("review_bot = { login = \"m\", check = \"it\x27s\" }\n"))
print("review_bot also", verdict("review_bot = { login = \"m\", check = \"M\", also = \"coderabbitai\" }\n"))
print("review_bot kind", verdict("review_bot = \"manki-review\"\n"))
print("review_bot request", verdict("review_bot = { login = \"m\", check = \"M\", request = \"\" }\n"))
')
expect "default ('checks', False, True)" "with no gate labels, GitHub checks decide the verdict"
expect "labelled ('artifacts', True, False)" "with gate labels, local gate artifacts do"
expect "unlabelled gate ('checks', False, True)" "a gate that names no labels leaves it to the checks"
expect "checks over gate ('checks', False, True)" "verdict = \"checks\" wins over gate labels"
expect "none ('none', False, False)" "verdict = \"none\" turns both off"
expect 'artifacts bare refused: verdict = "artifacts" needs [gate] labels, the artifacts that make the verdict' \
	"an artifact verdict with no gate labels to read is refused"
expect "unknown refused: verdict must be one of artifacts, checks, none (got 'ci')" "an unknown verdict source is refused"
expect "keys @me ('lint',) ['dev', 'v2-dev']" "author, required checks and trunk patterns are read, a pattern matching whole branch names"
expect "bracket refused: trunk_patterns take only * and ? as wildcards" "a bracket pattern the page could not match is refused"
expect "no github artifacts none" "without [github], gate labels still judge worktrees"
expect "self_review step (StepConfig(name='Self-review', check='PR Hygiene', waiting_label='waiting-self-review', done_label='', buttons=('selfreviewed',), in_verdict=False),)" \
	"a [github.self_review] table of older versions is read as a step kept out of the verdict"
expect "self_review button (ActionButton(id='selfreviewed', label='Self-reviewed', hint='', run='gh pr comment {pr} --body /self-reviewed', when='waiting', confirm='Post /self-reviewed on #{pr}? It goes out under your GitHub name.'),)" \
	"with a button that posts its comment while the step waits"
expect "self_review note ('[github.self_review] is an older setting. Replace it with waiting_label = \"waiting-self-review\", in_verdict = false and buttons = [\"selfreviewed\"] on the [[github.steps]] step for \"PR Hygiene\", and an [[actions.buttons]] button with id = \"selfreviewed\", when = \"waiting\" and a run that posts \"/self-reviewed\"',) ()" \
	"and a note that says what to write instead"
expect "self_review joined (StepConfig(name='Hygiene', check='PR Hygiene', waiting_label='waiting-self-review', done_label='done', buttons=('selfreview', 'selfreviewed'), in_verdict=False),) ['selfreview', 'selfreviewed'] claude-toolbox" \
	"a step that already reads the check takes it over and keeps its own buttons"
expect "self_review joined note True" "and the note lists those buttons too"
expect "self_review fourth ['S0', 'S1', 'S2', 'Self-review'] True False" \
	"the added step fits beside three steps of the repo's own, and only then the note says to remove one before writing it out"
expect "self_review many refused: a card has room for 3 steps, not 4" "but four of the repo's own are still refused"
expect "self_review off [('S0', ()), ('S1', ()), ('Self-review', ('selfreviewed',))] [('selfreviewed', 'waiting')] False" \
	"a step or a button switched off is left out, so the added ones take its place"
expect "self_review unused [['accent', '[github] limt (did you mean limit?)', '[[actions.buttons]] hnt (did you mean hint?)']]" \
	"and only the keys nothing reads are named as unused beside the older table"
expect "self_review named [('self-review', 'x'), ('Self-review 2', 'PR Hygiene')]" "and it takes a free name when a step reading another check has its own"
expect "self_review typed id (('selfreviewa',), [('selfreviewed', ''), ('selfreviewa', 'gh pr comment {pr} --body /self-reviewed')])" \
	"its button takes a free id when a button that types a command has its own"
expect "self_review other id (('selfreviewa',), [('selfreviewed', 'mine'), ('selfreviewa', 'gh pr comment {pr} --body /self-reviewed')])" \
	"or when one that runs something else does"
expect "self_review own id (('selfreviewed',), [('selfreviewed', 'mine')])" "but a waiting-only run button of that id is the replacement, so it is used"
expect "self_review braces {'pr'} /it's {head} {x} | Post the self-review comment on #{pr}? It goes out under your GitHub name." \
	"a comment with braces is posted as written, since it was never a template"
expect "self_review steps refused: steps must be a list of [[github.steps]] tables" "steps that are not tables are still refused as such"
expect "self_review gap refused: waiting_label must be one line of text" "a self-review missing a key is refused"
expect "self_review blank refused: comment must be one line of text" "as is one with a blank value"
expect "self_review kind refused: self_review must be a table" "and one that is not a table"
expect 'self_review none refused: self_review applies only under verdict = "checks" | refused: self_review applies only under verdict = "checks"' \
	"under any other verdict the error names the table the user wrote, whether its step was added or taken over"
expect "self_review required refused: the self_review check cannot also be a required check" "as it does when the check is also required"
expect "review_bot ReviewBotConfig(login='manki-review', check='Manki', also=('coderabbitai',), ci_skip=('PR Hygiene',), request='/manki review')" \
	"a review-bot table names the bot, its check, the bots read beside it, the checks CI leaves out and how to ask it to review"
expect "review_bot bare ReviewBotConfig(login='m', check='M', also=(), ci_skip=(), request=None)" "and needs only the bot and its check"
expect "no review_bot None" "and a board without one has none"
expect "review_bot gap refused: check must be one line of text with no quote" "a review bot missing its check is refused"
expect "review_bot quote refused: check must be one line of text with no quote" "as is a quote, which converge's shell commands cannot carry"
expect "review_bot also refused: also must be a list of names with no quote" "and an also that is not a list"
expect "review_bot kind refused: review_bot must be a table" "and one that is not a table"
expect "review_bot request refused: request must be one line of text with no quote" "and a blank request"

# A fake `gh` answers the list with one pull request per case, all based on
# main unless named. It records its arguments, so the author filter is visible.
mkdir -p "$WORK/bin"
cat >"$WORK/bin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_ARGS"
if [ "$1 $2" = "api user" ]; then printf '%s\n' "${GH_VIEWER-dev}"; exit; fi
if [ "$1 $2" = "repo view" ]; then printf '%s\n' "${GH_ROLE-READ}"; exit; fi
if [ "$1 $2" = "pr view" ] && [ -n "${GH_VIEW-}" ]; then printf '%s\n' "$GH_VIEW"; exit; fi
cat "$GH_PULLS"
SH
chmod +x "$WORK/bin/gh"
python3 - "$WORK/pulls.json" <<'PY'
import json, sys
def run(name, conclusion="SUCCESS", status="COMPLETED"):
    return {"__typename": "CheckRun", "name": name, "conclusion": conclusion, "status": status,
            "startedAt": "2026-07-20T00:00:00Z", "completedAt": "2026-07-20T00:10:00Z"}
def pull(number, checks, **kw):
    return {"number": number, "title": f"pull {number}", "url": f"https://example.invalid/{number}",
            "headRefName": f"feat/{number}", "headRefOid": f"{number:040d}", "baseRefName": "main",
            "isDraft": False, "author": {"login": "dev"}, "createdAt": "2026-07-01T00:00:00Z",
            "updatedAt": "2099-07-20T00:00:00Z", "mergeable": "MERGEABLE", "labels": [],
            "additions": 1, "deletions": 0, "statusCheckRollup": checks, "state": "OPEN", **kw}
json.dump([
    pull(21, [run("unit")], reviewDecision="APPROVED"),
    pull(22, [run("unit", "FAILURE"), run("lint")]),
    pull(23, [run("unit", None, "IN_PROGRESS")]),
    pull(24, []),
    pull(25, [run("unit")], reviewDecision="CHANGES_REQUESTED"),
    pull(26, [run("unit")], reviewDecision="REVIEW_REQUIRED"),
    pull(27, [run("unit")], isDraft=True),
    pull(28, [run("unit")], baseRefName="v2-dev"),
    pull(29, [run("unit")], mergeable="CONFLICTING"),
    pull(30, [{"__typename": "StatusContext", "context": "ci/legacy", "state": "FAILURE"}],
         updatedAt="2020-01-01T00:00:00Z"),
    pull(31, [run("unit"), run("PR Hygiene", None, "IN_PROGRESS")], labels=[{"name": "waiting-self-review"}]),
    pull(32, [run("unit"), run("PR Hygiene", None, "IN_PROGRESS")], labels=[{"name": "too-many-open-prs"}]),
    pull(33, [run("unit", "FAILURE"), run("PR Hygiene", None, "IN_PROGRESS")], labels=[{"name": "waiting-self-review"}]),
    pull(34, [run("unit"), run("PR Hygiene", None, "IN_PROGRESS")], reviewDecision="CHANGES_REQUESTED", labels=[{"name": "waiting-self-review"}]),
    pull(35, [run("unit"), run("PR Hygiene", "FAILURE")]),
    pull(36, [run("unit"), run("PR Hygiene", None, "IN_PROGRESS")], isDraft=True, labels=[{"name": "waiting-self-review"}]),
    pull(37, [run("unit"), run("PR Hygiene", None, "IN_PROGRESS")], author={"login": "other"}, labels=[{"name": "waiting-self-review"}]),
    pull(38, [run("unit"), run("PR Hygiene", None, "IN_PROGRESS")]),
    pull(39, [run("unit")], labels=[{"name": "waiting-self-review"}]),
    pull(40, [], labels=[{"name": "waiting-self-review"}]),
], open(sys.argv[1], "w"))
PY

board_of() {
	EXTRA="$1" GH_PULLS="$WORK/pulls.json" GH_ARGS="$WORK/gh-args" PATH="$WORK/bin:$PATH" TMPDIR="$WORK" py '
import os
from pullman import snapshot
extra = os.environ["EXTRA"]
board = snapshot.Board(load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\ncache_seconds = 0\n" + extra))
snap = board.snapshot(blocking=True)
for p in snap["pulls"]:
    print(p["number"], p["verdict"], p["bucket"], ",".join(p["checks_failing"]) or "-", p["number"] in snap["summary"]["ready"])
print("holds", {p["number"]: p["hold"] for p in snap["pulls"] if p["number"] in (21, 26, 27, 29)})
data = snap["panels"]["github"]["data"]
print("panel", data["verdict"], data["required_checks"], snap["project"]["trunk_patterns"])
print("features", snap["features"]["gate_verdicts"], snap["features"]["check_verdicts"])
print("step why", *next(((p["verdict_detail"], "|", p["hold"]) for p in snap["pulls"] if p["number"] == 31), ()))
print("steps waiting", sorted(p["number"] for p in snap["pulls"] if p["waiting_steps"]), snap["project"]["viewer"])
board.close()
'
}
OUT=$(board_of 'author = "@me"')
expect "21 checks_passed green - True" "checks: a pull request whose checks pass is green and ready"
expect "22 checks_failed active unit False" "a failing check is red, in progress, and named"
expect "23 checks_running active - False" "a pending check is still running"
expect "24 checks_none active - False" "a pull request with no checks is never green"
expect "25 checks_passed active - False" "changes requested keep a passing pull request in progress"
expect "26 checks_passed green - False" "a review GitHub still requires holds it back from ready"
expect "27 checks_passed green - False" "a draft is never ready"
expect "28 checks_passed green - False" "a base that is not the trunk is stacked, never ready"
expect "29 checks_passed green - False" "a conflict is never ready"
expect "holds {29: 'it conflicts with the trunk', 27: 'it is a draft', 26: 'a review is still required', 21: None}" "and each pull request says what holds it back from ready"
expect "30 checks_failed stale ci/legacy False" "a commit status counts as a check, and a quiet pull request without a pass goes stale"
expect "panel checks [] []" "the merge queue panel says where its verdict comes from"
expect "features False True" "and the snapshot turns on the check verdicts alone"
if grep -q -- "--author @me" "$WORK/gh-args"; then pass "author is passed to gh pr list in the one call"; else fail "gh never got --author: $(cat "$WORK/gh-args")"; fi
: >"$WORK/gh-args"

OUT=$(board_of $'required_checks = ["lint", "ci/legacy"]\ntrunk_patterns = ["v*-dev"]')
expect "22 checks_running active - False" "with required checks, only they count, and one not reported yet is still running"
expect "21 checks_running active - False" "so a pull request missing a required check is not green"
expect "panel checks ['lint', 'ci/legacy'] ['v*-dev']" "and the panel names them"
if grep -q -- "--author" "$WORK/gh-args"; then fail "gh got --author with no author configured"; else pass "with no author, gh lists every author's pull requests"; fi

SIGN_OFF=$'[[github.steps]]\nname = "Sign-off"\ncheck = "PR Hygiene"\nwaiting_label = "waiting-self-review"\n'
OUT=$(board_of "$SIGN_OFF")
expect "31 checks_running active - False" "a step whose check counts leaves the pull request with a check still running"
expect "steps waiting [31, 33, 34, 37, 39, 40] dev" "its label alone says the step waits, except on a draft, and the page is given the login gh posts as"

OUT=$(board_of "$SIGN_OFF"$'in_verdict = false\n')
expect "31 checks_waiting green - False" "in_verdict = false: with every other check passed, the step's pending check waits on the author, in the review column but never ready"
expect "32 checks_passed green - True" "a pending check without the waiting label owes nothing, so it is green and ready"
expect "38 checks_passed green - True" "as is one the bot has not labelled at all"
expect "33 checks_failed active unit False" "a failing check still fails, the held-out check not counted"
expect "34 checks_passed active - False" "changes requested mean work is left, so it does not read as waiting on the step"
expect "35 checks_failed active PR Hygiene False" "a held-out check that failed still shows as a failure"
expect "36 checks_passed green - False" "a draft does not wait on the step"
expect "37 checks_waiting green - False" "another author's pull request waits on its step too"
expect "39 checks_waiting green - False" "a held-out check not reported on this commit yet is still owed"
expect "40 checks_none active - False" "but with no check reported at all, nothing passed"
expect "step why every check passed on the head commit, and it waits on its author for Sign-off | it waits on its author for Sign-off" \
	"its card says what passed and names the step it waits on, and so does the queue's hold"

OUT=$(board_of $'required_checks = ["unit"]\n'"$SIGN_OFF"$'in_verdict = false\n')
expect "step why the required checks (unit) passed on the head commit, and it waits on its author for Sign-off | it waits on its author for Sign-off" \
	"and with required checks, it names those rather than claiming every check passed"

OUT=$(EXTRA="$SIGN_OFF"$'in_verdict = false\nbuttons = ["signoff"]\n[[actions.buttons]]\nid = "signoff"\nlabel = "Sign off"\nrun = "gh pr comment {pr} --body /signed"\nwhen = "waiting"\n' \
	GH_PULLS="$WORK/pulls.json" GH_ARGS="$WORK/gh-args" PATH="$WORK/bin:$PATH" TMPDIR="$WORK" py '
import os, types
from pullman import server, snapshot
from pullman.actions import buttons
from pullman.actions.common import ActionError
ran = []
buttons.run = lambda argv, **kw: ran.append(kw["env"]["PULLMAN_PR"])
board = snapshot.Board(load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\ncache_seconds = 0\n" + os.environ["EXTRA"]))
board.snapshot(blocking=True)
replies = []
handler = types.SimpleNamespace(server=types.SimpleNamespace(board=board), _json=lambda status, body: replies.append(body["message"]))
def sign(pr):
    try:
        server.BoardHandler._run_button(handler, {"pr": pr, "id": "signoff"})
        return replies[-1]
    except ActionError as exc:
        return f"refused {exc}"
print("signed", sign("31"), ran)
print("not owed", sign("32"))
print("not yours", sign("37"), ran)
board.close()
')
expect "signed Sign off ran on #31 ['31']" "the run route runs a waiting-only button on your own pull request whose step waits"
expect "not owed refused #32 is not waiting on its author for Sign-off" "and refuses one that is not waiting"
expect "not yours refused #37 is not yours, and only its author can run Sign off ['31']" "or that is another author's"

OUT=$(GH_PULLS="$WORK/pulls.json" GH_ARGS="$WORK/gh-args" PATH="$WORK/bin:$PATH" TMPDIR="$WORK" py '
import json, os, types
from pullman import server, snapshot
from pullman.actions.common import ActionError
board = snapshot.Board(load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\ncache_seconds = 0\n"))
board.snapshot(blocking=True)
replies = []
handler = types.SimpleNamespace(server=types.SimpleNamespace(board=board), _json=lambda status, body: replies.append(body["message"]))
def ready(pr, **extra):
    try:
        server.BoardHandler._ready(handler, {"pr": pr, **extra})
        return replies[-1]
    except ActionError as exc:
        return f"refused {exc}"
def called():
    return [a for a in open(os.environ["GH_ARGS"]).read().splitlines() if "ready" in a]
open(os.environ["GH_ARGS"], "w").close()
print("draft", ready("27"), "|", called())
print("not draft", ready("21"))
print("unknown", ready("99"))
open(os.environ["GH_ARGS"], "w").close()
print("to draft", ready("21", draft=True), "|", called())
print("to draft already", ready("27", draft=True))
print("to draft unknown", ready("99", draft=True))
unheld = {"number": 98, "isDraft": False, "state": "CLOSED", "author": {"login": "other"}}
os.environ["GH_VIEW"] = json.dumps(unheld)
board.github.lookup("98")
print("unheld closed", ready("98", draft=True))
os.environ["GH_VIEW"] = json.dumps({**unheld, "state": "OPEN"})
print("unheld reader", ready("98", draft=True))
board.github.can_write = True
board.github._searches = {"pulls": (0, {})}
open(os.environ["GH_ARGS"], "w").close()
print("unheld writer", ready("98", draft=True), "|", called(), board.github._searches)
board.github.viewer = "other"
print("writer", ready("27"), "|", ready("21", draft=True))
board.github.viewer = "dev"
for role in ("READ", "TRIAGE", "", "WRITE", "MAINTAIN", "ADMIN"):
    os.environ["GH_ROLE"] = role
    board.github.can_write = False
    board.github.read()
    print("role", role or "unsaid", board.github.can_write)
os.environ["GH_ROLE"] = "READ"
board.github.can_write = False
print("to draft truthy", ready("21", draft="yes"))
board.pull("21")["state"] = "MERGED"
print("to draft merged", ready("21", draft=True))
board.pull("21")["state"] = "OPEN"
board.github.viewer = "other"
print("not yours", ready("27"))
print("to draft not yours", ready("21", draft=True))
board.github.viewer = None
print("no viewer", ready("27"))
print("to draft no viewer", ready("21", draft=True))
board.github.viewer = "dev"
os.environ["PATH"] = "/nonexistent"
print("gh down", ready("27"))
print("to draft gh down", ready("21", draft=True))
board.close()
')
expect "draft #27 is ready for review | ['pr ready 27 --repo a/b']" "a draft is marked ready for review through gh"
expect "not draft refused #21 is not a draft" "a pull request that is not a draft is refused"
expect "unknown refused #99 could not be read from GitHub: gh returned something other than pull request #99" "as is one neither the board nor GitHub knows"
expect "not yours refused #27 is not yours and you have no write access to a/b" \
	"another author's draft is refused without write access"
expect "no viewer refused the board has not read your GitHub login yet" "as is any, while the board does not know who you are"
expect "gh down refused marking #27 ready failed: gh is not on PATH" "a gh that cannot run is reported, not swallowed"
expect "to draft #21 is a draft now | ['pr ready 21 --repo a/b --undo']" "an open pull request is converted to a draft through gh"
expect "to draft already refused #27 is a draft already" "converting a draft to a draft is refused"
expect "to draft unknown refused #99 could not be read from GitHub: gh returned something other than pull request #99" "as is converting one nobody knows"
expect "unheld closed refused #98 is not open" "one the board does not hold is read from GitHub, and refused while closed"
expect "unheld reader refused #98 is not yours and you have no write access to a/b" \
	"once reopened it is read again and held to the same rule"
expect "unheld writer #98 is a draft now | ['pr ready 98 --repo a/b --undo'] {}" \
	"with write access it is converted, and the cached lists that show its old state are dropped"
expect "writer #27 is ready for review | #21 is a draft now" "write access allows both directions on another author's pull request"
for role in READ TRIAGE unsaid; do expect "role $role False" "the role $role may not change another author's draft state"; done
for role in WRITE MAINTAIN ADMIN; do expect "role $role True" "the role $role may"; done
expect "to draft truthy refused #21 is not a draft" "only a literal true asks for a draft, anything else means mark ready"
expect "to draft merged refused #21 is not open" "a merged pull request is not converted"
expect "to draft not yours refused #21 is not yours and you have no write access to a/b" \
	"another author's pull request is not converted without write access"
expect "to draft no viewer refused the board has not read your GitHub login yet" "nor any, while the board does not know who you are"
expect "to draft gh down refused converting #21 to a draft failed: gh is not on PATH" "a failed conversion is reported, not swallowed"

OUT=$(board_of $'trunk_patterns = ["v*-dev"]')
expect "28 checks_passed green - True" "a base matching a trunk pattern is not stacked, and can be ready"

OUT=$(py '
import json, time, types
from pullman import snapshot
from pullman.model import Worktree
from pullman.providers import github
board = snapshot.Board(load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\n"))
raw = lambda n, fork: {"number": n, "title": "t", "url": "u", "headRefName": "feat/x", "headRefOid": f"{n:040d}",
                      "baseRefName": "main", "isCrossRepository": fork, "mergeable": "MERGEABLE"}
entry = types.SimpleNamespace(value={"pulls": [raw(1, False), raw(2, True), raw(3, True)]}, error=None, ts=0.0, stale=False, loading=False)
trees = [Worktree(path="/w/x", name="x", head="0" * 40, branch="feat/x"), Worktree(path="/w/y", name="y", head=f"{3:040d}", branch="other")]
pulls, _ = board._github_panel(entry, trees, time.time())
print("fork", [(p.number, p.worktree) for p in sorted(pulls, key=lambda p: p.number)])
# Like `gh`, answers with only the fields asked for.
github.run = lambda cmd, **_: json.dumps([{k: v for k, v in raw(4, True).items() if k in cmd[-1].split(",")}])
print("merged fork", [github.to_pull_request(r, board.cfg.github).fork for r in board.github.merged(0)])
board.close()
')
expect "fork [(1, '/w/x'), (2, None), (3, '/w/y')]" "a fork's pull request is never joined to a local branch of the same name, only to its head commit"
expect "merged fork [True]" "a merged pull request still says it came from a fork"

OUT=$(board_of 'verdict = "none"')
expect "21 none green - True" "none: an approved pull request is up for review and ready"
expect "22 none green unit True" "a failing check means nothing on a board with no verdict source"
expect "25 none active - False" "changes requested keep it in progress"
expect "26 none green - False" "a review GitHub still requires holds it back"
expect "27 none active - False" "a draft stays in progress"
expect "features False False" "and both verdict features are off"

OUT=$(board_of $'verdict = "artifacts"\n[gate]\nlabels = ["test"]')
expect "21 no_worktree active - False" "artifacts: GitHub checks are not the verdict, and no worktree means no gate state"
expect "features True False" "and the gate verdicts are on"

if have node "the verdict cannot be drawn"; then
	draw_verdict() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
STATE.features.coordinator = false;
renderQueueColumns();
// Each card as its number, then each step's tone and word, the Merge step left out.
const cards = id => el(id).innerHTML.split('data-pr-open="').slice(1).map(card => `#${parseInt(card, 10)} `
  + [...card.matchAll(/class="step t-(\w+)[^"]*" data-step="([\w-]+)"[\s\S]*?<\/svg><span>([^<]*)<\/span>/g)]
    .filter(m => ["review", "gate", "checks"].includes(m[2])).map(m => `${m[2]}:${m[1]}:${m[3]}`).join(" "));
console.log("review|" + cards("b-ready").join("|"));
console.log("active|" + cards("b-active").join("|"));
console.log("caveat", el("mq-why").hidden, el("mq-caveat").textContent);
JS
	}
	OUT=$(draw_verdict '?fixture=1&verdict=checks')
	expect "review|#412 review:ok:approved checks:ok:12/12|#409 review:idle:not yet checks:ok:12/12|#403 review:idle:not yet checks:ok:12/12|#401 review:idle:not yet checks:ok:12/12|#410 review:idle:not yet checks:ok:12/12" \
		"checks: passing pull requests wait in Review, with no Gate step, their Checks and Review steps saying how they stand"
	expect "active|#405 review:bad:changes checks:bad:1 failing|#415 review:idle:not yet checks:run:5/12|#407 review:idle:not yet checks:idle:none" \
		"failing, running and missing checks sit in progress, each Checks step worded by its state"
	expect 'caveat false Green here means every GitHub check passed on the head commit. A pull request with no checks is never green.' \
		"and the note behind the info button says the checks decide, folded until asked for"
	OUT=$(draw_verdict '?fixture=1&verdict=none')
	expect "review|#412 review:ok:approved checks:ok:12/12|#409 review:idle:not yet checks:ok:12/12|#403 review:idle:not yet checks:ok:12/12|#401 review:idle:not yet checks:ok:12/12|#415 review:idle:not yet checks:run:5/12|#410 review:idle:not yet checks:ok:12/12|#407 review:idle:not yet checks:idle:none" \
		"none: every pull request up for review waits in Review"
	expect "active|#405 review:bad:changes checks:bad:1 failing" "and one with changes requested stays in progress"
	expect 'caveat false Nothing verifies a pull request on this board: green means it is up for review, and a draft or one with changes requested is not.' \
		"and the note says nothing verifies one"
	OUT=$(draw_verdict '?fixture=1')
	expect "review|#412 review:ok:approved gate:ok:passed checks:ok:12/12|#409 review:idle:not yet gate:ok:passed checks:ok:12/12|#403 review:idle:not yet gate:ok:passed checks:ok:12/12" \
		"artifacts: only gated pull requests wait in Review, as before, and each card has a Gate step"
	expect 'caveat false Green here means a local gate artifact matches this exact tree. GitHub checks are shown but are not the source of truth.' \
		"and the note speaks of the gate"
	OUT=$(page_js - 2>&1 <<'JS'
STATE = { project: { trunk: "dev", trunk_patterns: ["v*-dev", "release-?"] } };
console.log("trunk", ["dev", "v2-dev", "release-3", "release-30", "v2.dev", "feat/x"].map(isTrunk).join(" "));
STATE = { project: {} };
console.log("unknown", isStacked({ base: "anything" }));
JS
)
	expect "trunk true true true false false false" "the page matches trunk patterns as the server does, a dot being a dot"
	expect "unknown false" "and calls nothing stacked while the trunk is unknown"
fi

section "[review]: the pull requests waiting on the operator's review"

OUT=$(py '
github = "name = \"rocket\"\n[github]\nrepo = \"a/b\"\n"
print("on", "to_review" in on(load(github + "[review]\ncommand = [\"x\"]\n")))
print("off", "to_review" in on(load(github + "[review]\nenabled = false\ncommand = [\"x\"]\n")))
for name, text in (
    ("no github", "name = \"rocket\"\n[review]\ncommand = [\"x\"]\n"),
    ("string", github + "[review]\ncommand = \"x\"\n"),
    ("empty", github + "[review]\ncommand = []\n"),
    ("missing", github + "[review]\nttl = 5\n"),
):
    try:
        load(text)
        print(name, "loaded")
    except config.ConfigError as exc:
        print(name, "refused:", str(exc).split("[review]", 1)[1].lstrip(": "))
')
expect "on True" "[review] turns on the review switch"
expect "off False" "and enabled = false turns it off"
expect "no github refused: needs [github], which reads the pull requests it names" "a review command without [github] is refused"
expect "string refused: command must be a non-empty list of strings" "a command that is a plain string is refused"
expect "empty refused: command must be a non-empty list of strings" "an empty command is refused"
expect "missing refused: missing required key 'command'" "a section without a command is refused"

OUT=$(py '
from pullman.providers.review import flagged, MAX_FLAGGED
def check(name, payload):
    try:
        print(name, flagged(payload))
    except ValueError as exc:
        print(name, "refused:", exc)
check("good", [{"number": 5, "why": " approved "}, {"number": 6}, {"number": 5, "why": "again"}, {"number": 7, "why": ""}])
check("object", {"number": 5})
check("bool", [{"number": True}])
check("string", [{"number": "5"}])
check("zero", [{"number": 0}])
check("why", [{"number": 5, "why": 3}])
check("bare", [5])
check("many", [{"number": n + 1} for n in range(MAX_FLAGGED + 1)])
')
expect "good [{'number': 5, 'why': 'approved'}, {'number': 6, 'why': None}, {'number': 7, 'why': None}]" \
	"a review list keeps each pull request once, its first reason trimmed, and an empty reason as none"
expect "object refused: the answer must be a JSON list" "an answer that is not a list is refused"
expect "bool refused: entry #1 number must be a pull request number" "a number that is a boolean is refused"
expect "string refused: entry #1 number must be a pull request number" "a number written as a string is refused"
expect "zero refused: entry #1 number must be a pull request number" "a number that cannot be a pull request is refused"
expect "why refused: entry #1 why must be a string" "a reason that is not a string is refused"
expect "bare refused: entry #1 must be an object" "a bare number is refused"
expect "many refused: the answer names 51, more than 50" "a runaway answer is refused rather than drawn"

# The fake `gh` lists the author's own pull requests when asked for them and every
# author's otherwise, and views any one of them by number, so a review list read
# from the wrong place shows.
mkdir -p "$WORK/rbin"
cat >"$WORK/rbin/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_ARGS"
case " $* " in
*" pr view "*) python3 -c 'import json, sys; print(json.dumps(next(p for p in json.load(open(sys.argv[1])) if p["number"] == int(sys.argv[2]))))' "$GH_ALL" "$3" ;;
*" --author "*) cat "$GH_MINE" ;;
*) cat "$GH_ALL" ;;
esac
SH
chmod +x "$WORK/rbin/gh"
python3 - "$WORK" <<'PY'
import json, pathlib, sys
work = pathlib.Path(sys.argv[1])
def pull(number, author):
    return {"number": number, "title": f"pull {number}", "url": f"https://example.invalid/{number}",
            "headRefName": f"feat/{number}", "headRefOid": f"{number:040d}", "baseRefName": "main",
            "isDraft": False, "author": {"login": author}, "createdAt": "2026-07-01T00:00:00Z",
            "updatedAt": "2099-07-20T00:00:00Z", "mergeable": "MERGEABLE", "labels": [],
            "additions": 1, "deletions": 0, "statusCheckRollup": [], "state": "OPEN"}
mine = [pull(41, "me")]
(work / "mine.json").write_text(json.dumps(mine))
# 45 merged after the command last ran.
(work / "all.json").write_text(json.dumps(mine + [pull(42, "ann"), pull(43, "bo"), pull(44, "cy"), {**pull(45, "di"), "state": "MERGED"}]))
(work / "flagged.json").write_text(json.dumps([{"number": 43, "why": "approved, self-reviewed"}, {"number": 42}, {"number": 45}]))
PY
printf '#!/bin/sh\npwd >"%s/review-cwd"\ncat "%s/flagged.json"\n' "$WORK" "$WORK" >"$WORK/flag.sh"
printf '#!/bin/sh\necho "no token" >&2\nexit 3\n' >"$WORK/broken.sh"
# The fake `gh pr view` fails for 47, which `all.json` does not hold.
printf '#!/bin/sh\necho %s\n' "'[{\"number\": 43}, {\"number\": 47}, {\"number\": 42}]'" >"$WORK/unreadable.sh"
chmod +x "$WORK/flag.sh" "$WORK/broken.sh" "$WORK/unreadable.sh"

review_board() {
	EXTRA="$1" GH_ALL="$WORK/all.json" GH_MINE="$WORK/mine.json" GH_ARGS="$WORK/review-args" \
		PATH="$WORK/rbin:$PATH" TMPDIR="$WORK" py '
import os
from pullman import snapshot
board = snapshot.Board(load("name = \"rocket\"\n[github]\nrepo = \"a/b\"\ncache_seconds = 0\n" + os.environ["EXTRA"]))
snap = board.snapshot(blocking=True)
panel = snap["panels"]["review"]
print("pulls", [p["number"] for p in snap["pulls"]])
print("review", [(p["number"], p["author"]) for p in snap["review_pulls"]])
print("panel", panel["present"], (panel["data"] or {}).get("why"), (panel["data"] or {}).get("missing"), panel["error"])
# The merged list is its own read, so only the open lists are counted.
asked = [a for a in pathlib.Path(os.environ["GH_ARGS"]).read_text().splitlines() if "--state merged" not in a]
print("asked", sum("--author" in a for a in asked), sorted(a.split()[2] for a in asked if a.startswith("pr view")), sum(a.startswith("pr list") and "--author" not in a for a in asked))
print("lookup", (board.pull("42") or {}).get("number"), (board.pull("41") or {}).get("number"), board.pull("44"))
board.close()
'
}

: >"$WORK/review-args"
OUT=$(review_board $'author = "@me"\n[review]\ncommand = ["'"$WORK"$'/broken.sh"]\nttl = 0')
expect "review []" "a failing review command with no earlier list lists nothing"
if printf '%s\n' "$OUT" | contains -F "no token"; then pass "and the panel says why it failed"; else fail "the failure is not reported: $OUT"; fi

: >"$WORK/review-args"
OUT=$(review_board $'author = "@me"\n[review]\ncommand = ["'"$WORK"$'/flag.sh"]\nttl = 0')
expect "pulls [41]" "with an author set, the board's own list stays the author's"
expect "review [(43, 'bo'), (42, 'ann')]" "and the review list holds the named pull requests, each read on its own, newest first"
expect "panel True {'43': 'approved, self-reviewed'} [45] None" "the panel carries each reason, and names one no longer open rather than drawing it"
expect "lookup 42 41 None" "a pull request waiting on review opens like the board's own, and one never named does not"
expect "asked 1 ['42', '43', '45'] 0" "the author's list is read once, each named pull request once, and every author's never"
if [ "$(cat "$WORK/review-cwd")" = "$(cd "$WORK/repo" && pwd -P)" ]; then
	pass "the review command runs in the main checkout"
else
	fail "the review command ran in $(cat "$WORK/review-cwd")"
fi

: >"$WORK/review-args"
OUT=$(review_board $'[review]\ncommand = ["'"$WORK"$'/flag.sh"]\nttl = 0')
expect "review [(43, 'bo'), (42, 'ann')]" "with no author, the review list comes from the board's own list"
expect "asked 0 [] 1" "and gh is asked only for the one list"

OUT=$(review_board $'author = "@me"\n[review]\ncommand = ["'"$WORK"$'/unreadable.sh"]\nttl = 0')
expect "review [(43, 'bo'), (42, 'ann')]" "a pull request that cannot be read leaves the others listed"
expect "panel True {} [47] None" "and the panel names it as missing rather than failing"

# Each run persists the last good review list, so a failing command keeps whatever an
# earlier run read.
OUT=$(review_board $'author = "@me"\n[review]\ncommand = ["'"$WORK"$'/broken.sh"]\nttl = 0')
expect "review [(43, 'bo'), (42, 'ann')]" "a failing review command keeps the last good list"
if printf '%s\n' "$OUT" | contains -F "no token"; then pass "and the panel says why it failed"; else fail "the failure is not reported: $OUT"; fi

OUT=$(review_board 'author = "@me"')
expect "review []" "a board without [review] has no review list"
expect "panel False None None None" "and its review panel is absent"

if have node "the review list cannot be drawn"; then
	draw_review() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
STATE.features.coordinator = false;
const rows = () => [...el("review-list").innerHTML.matchAll(/class="irow rrow" data-review-open="(\d+)"/g)].map(m => m[1]).join(",") || "none";
const show = tag => console.log(tag, el("panel-review").hidden, el("panel-mq").hidden, rows());
showDeck("queue");
show("queue");
showDeck("review");
show("review");
console.log("why", el("review-list").innerHTML.includes("<b>alice</b> · approved by kestrel-review, self-reviewed"),
  JSON.stringify(el("review-sum").textContent));
el("rq").value = "address";
renderReviewTab();
show("search");
el("rq").value = "nothing like it";
renderReviewTab();
console.log("nomatch", /matches that/.test(el("review-list").innerHTML));
el("rq").value = "";
STATE.review_pulls = [Object.assign({}, STATE.review_pulls[0], { author: "<b>x</b>" })];
renderReviewTab();
console.log("escaped", el("review-list").innerHTML.includes("<b>&lt;b&gt;x&lt;/b&gt;</b>"));
STATE.review_pulls = [];
renderReviewTab();
console.log("empty", /Nothing is waiting on your review/.test(el("review-list").innerHTML));
STATE.panels.review = { name: "review", present: true, ts: null, data: { loading: true } };
renderReviewTab();
const asks = html => /class="ghwait"/.test(html);
console.log("asking", asks(el("review-list").innerHTML), /Nothing is waiting/.test(el("review-list").innerHTML),
  JSON.stringify(el("review-sum").textContent));
STATE.panels.review.error = "no token";
renderReviewTab();
console.log("review failed", asks(el("review-list").innerHTML), /Nothing is waiting/.test(el("review-list").innerHTML),
  el("review-list").innerHTML.includes("no token"));
const opened = [];
openPRView = n => opened.push(`#${n}`);
showPRTab = tab => opened.push(tab);
openReview("431");
console.log("open", opened.join(" "));
showDeck("queue");
show("back");
showDeck("review");
STATE.features.to_review = false;
layoutDeck();
show("off");
const counts = [{ textContent: "" }];
document.querySelectorAll = sel => sel === "[data-queue-count]" ? counts : [];
renderQueueColumns();
console.log("count", counts[0].textContent > 0);
const read = STATE.panels.github, pulls = STATE.pulls;
const column = id => el(id).innerHTML;
STATE.panels.github = { name: "github", present: true, ts: null, data: { loading: true } };
STATE.pulls = [];
const needOfWork = workNeed;
workNeed = todo => (/rate-limit/.test(todo.title) ? { kind: "plan", ask: "", since: 0 } : null);
renderQueueColumns();
console.log("queue asking", el("buckets").classList.contains("asking"), asks(column("mq-wait")),
  ["b-ready", "b-active", "b-stale"].every(id => column(id) === ""), JSON.stringify(counts[0].textContent));
console.log("known", /Send rate-limit headers/.test(column("b-needs")));
const otherNeeds = otherRepoNeeds;
otherRepoNeeds = () => [{ repo: "cursors", need: { kind: "question", since: 0 }, html: `<div data-other-repo="cursors"></div>` }];
renderQueueColumns();
console.log("other repos", column("b-needs").includes('data-other-repo="cursors"'));
otherRepoNeeds = otherNeeds;
workNeed = needOfWork;
STATE.todos = [];
STATE.coordinator = null;
renderQueueColumns();
console.log("no claim", JSON.stringify(column("b-needs")));
STATE.panels.github.error = "not logged in";
renderQueueColumns();
console.log("queue failed", el("buckets").classList.contains("asking"), column("b-ready").includes("not logged in"),
  ["b-needs", "b-active", "b-stale"].every(id => column(id) === ""));
el("mqq").value = "launch panel";
renderQueueColumns();
console.log("failed search", GH_SEARCH.query, /asking GitHub/.test(column("b-ready")));
el("mqq").value = "";
STATE.panels.github = read;
STATE.pulls = pulls;
renderQueueColumns();
console.log("queue read", el("buckets").classList.contains("asking"), column("b-ready") !== "");
STATE.panels.github = { present: false, reason: "not read" };
renderQueueColumns();
console.log("count gone", JSON.stringify(counts[0].textContent));
JS
	}
	OUT=$(draw_review '?fixture=1')
	expect "queue true false none" "the queue shows its columns, and the To review tab is drawn only when open"
	expect "review false true 431,427" "the To review tab takes the queue's place, a row per pull request waiting on review"
	expect 'why true "2 pull requests by other people wait on your review"' "each row says whose it is and why it waits, and the bar counts them"
	expect "search false true 427" "its search narrows the rows"
	expect "nomatch true" "and says when nothing matches"
	expect "escaped true" "the author is escaped"
	expect "empty true" "an empty list says nothing is waiting"
	expect "open #431 files" "a row opens its pull request on Files changed"
	expect "back true false none" "and the Merge queue tab brings the columns back"
	expect "off true false none" "turning To review off while its tab is open brings the merge queue back"
	expect 'asking true false ""' "before the first answer the tab shows it is asking, not that nothing waits"
	expect "review failed false false true" "a first answer that failed shows its error, without the wait or a claim"
	expect 'queue asking true true true ""' "so does the merge queue, with no column called empty and no count"
	expect "known true" "while a task card that needs you still shows"
	expect "other repos true" "and so do the asks of the other repos on its host"
	expect 'no claim ""' "and without one, Needs you does not say nothing needs you"
	expect "queue failed false true true" "a failed first read ends the wait, shows its error and still calls no column empty"
	expect "failed search launch panel true" "and a search that matches nothing then still asks GitHub"
	expect "queue read false true" "the first answer takes the wait away"
	expect "count true" "the Merge queue tab counts the open pull requests"
	expect 'count gone ""' "and drops the count once the queue can no longer be read"
	OUT=$(draw_review '?fixture=1&features=github')
	expect "review true false none" "a board without [review] never opens the tab"
fi

section "Needs you: what waits on the reader leaves its column"

if have node "the Needs you column cannot be drawn"; then
	draw_needs() {
		page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
const api = STATE.workflow_api;
WFLOW = api.workflow; WORK_WAITS = api.work_waits; WORK_FOLDED = api.work_folded;
WORK_ATTENTION = api.work_attention; WORK_CHOOSING = { "4d5e6f708192": { at: STATE.now - 4 * 3600 } };
const nums = id => [...el(id).innerHTML.matchAll(/prnum">#?(\w+)</g)].map(m => m[1]).join(",") || "none";
WORK_CARDS = api.work_cards;
renderMergeQueue();
const text = html => html.replace(/<(?!\/?(code|strong)\b)[^>]*>/g, "").replace(/\s+/g, " ").trim();
// Each group as its heading and its rows' titles, in the order drawn.
const groups = () => el("b-needs").innerHTML.split('<section class="nygrp">').slice(1).map(g =>
  text(g.match(/<h4>[^]*?<\/h4>/)[0].replace(/<svg[^]*?<\/svg>/, "").replace('<span class="c">', " "))
  + ": " + [...g.matchAll(/class="nm">([^]*?)<\/span><\/?span/g)].map(m => text(m[1])).join(", ")).join(" | ") || "none";
const needs = el("b-needs").innerHTML;
console.log("needs", groups(), "=", el("c-needs").textContent);
const rowOf = name => needs.split('<button class="nyrow"').find(r => r.includes(name)) || "";
console.log("ask", text(needLine(prNeed({ number: 405 }))), "|",
  rowOf("#405").includes('data-need-pr="405" data-need-session="converge"'), rowOf("#405").includes("waited for you"));
const planned = STATE.todos.find(t => t.id === "1a2b3c4d5e6f");
console.log("plan", text(needLine(workNeed(planned), planned.id)));
const words = need => text(needLine(need));
console.log("approve", words(prNeed({ number: 407 })), "|", rowOf("#407").includes("It connects to a host outside this machine"), Math.round((STATE.now - prNeed({ number: 407 }).since) / 60));
for (const asked of [{ kind: "command", text: "rm -f *.tmp && echo <b>`x`</b>", titled: true }, { kind: "file_change", text: "/a/b/app.py", titled: true },
  { kind: "permissions", text: "Grant permissions", titled: true, reason: "needs <net>" },
  { kind: "question", text: "Both change it. Rebase **first**?", more: 2 }, { at: 5 }]) console.log("words", words(choiceNeed(asked)));
const line = (need, said) => { WORK_CARDS = { x: { facts: { said } } }; return JSON.stringify(text(needLine(need, "x"))); };
const plan = { kind: "plan", since: 5, ask: "The plan is written" };
console.log("bare plan", line(plan, ""), line({ ...plan, since: null }, "Building."), line(plan, "**Branch:** `feat/x` Task: y"),
  choiceNeed({ kind: "permissions", at: 5, text: "ExitPlanMode", titled: true }).kind);
console.log("menu", line({ kind: "menu", since: 5, ask: "A menu." }, "Pick **one**:"));
console.log("edits", line(choiceNeed({ kind: "file_change", text: "Apply file changes", titled: true, reason: "outside <the> sandbox" })),
  line(choiceNeed({ kind: "command", text: "", titled: true, reason: "needs net" })));
WORK_CARDS = api.work_cards;
el("b-needs").innerHTML = needsColumn(Object.keys(NEED_KINDS).reverse().map(kind => ({ need: { kind }, pr: { number: 1, title: "feat(x)!: <b>", mergeable: "CONFLICTING", base: "main", draft: true } })));
console.log("kinds", groups().replace(/: [^|]*/g, ""), el("b-needs").innerHTML.includes("&lt;b&gt; <span"));
console.log("held", text(el("b-needs").innerHTML.match(/class="q t-warn">([^<]*)/)[1]));
renderMergeQueue();
console.log("links", needRow({ todo: planned, need: { kind: "question", ask: "See [it](https://a.b) and #412?", reason: 'a "b"' } }).match(/<a\b|title="See[^>]*>/g).join().replace("\n", " / "));
WORK_CHOOSING["4d5e6f708192"] = { at: 5, kind: "command", text: "Run it", titled: false };
WORK_CARDS = { "4d5e6f708192": { facts: { said: "Tidying up." } } };
console.log("line", workSays({ id: "4d5e6f708192" }));
WORK_CARDS = {};
WORK_CHOOSING["4d5e6f708192"] = { at: STATE.now - 600 };
console.log("left", /prnum">#40[57]</.test(el("b-ready").innerHTML + el("b-active").innerHTML));
console.log("idle", /idle <span class="age/.test(el("b-ready").innerHTML), /class="card [^"]*waiting/.test(el("b-ready").innerHTML));
showDeck("work");
console.log("work", (el("work").innerHTML.match(/class="wc ask"/g) || []).length, el("panel-mq").hidden, el("panel-work").hidden);
for (const query of ["slow queries", "changelog into the docs"]) {
  el("mqq").value = query; renderMergeQueue();
  console.log("search", query, /task under Needs you/.test(el("b-ready").innerHTML), /asking GitHub/.test(el("b-ready").innerHTML));
}
el("mqq").value = ""; renderMergeQueue();
WORK_CARDS = api.work_cards;
// Old enough to have a column to itself in every timezone, since Finished starts folded beside other cards.
STATE.todos.find(t => t.id === "6f708192a3b4").started_at = now() - 10 * 86400;
keepWorkView({ by: "time" });
const row = id => el("work").innerHTML.split(/<div class="(?:wc |wrow")/).find(r => r.includes(`data-id="${id}"`)) || "";
const prs = id => [...row(id).matchAll(/class="wpr2?"[^>]*data-mention="(\d+)"/g)].map(m => m[1]).join(",") || "none";
console.log("stages", ["1a2b3c4d5e6f", "2b3c4d5e6f70", "6f708192a3b4", "5e6f708192a3"].map(id =>
  (row(id).match(/class="wrl"><div class="ws"[^>]*>([^]*?)<\/div>/) || [, "none"])[1].replace(/<[^>]*>/g, "").trim()).join("|"));
console.log("state", ["1a2b3c4d5e6f", "2b3c4d5e6f70"].map(id => (row(id).match(/class="sdot (\w+)"[^>]*><i><\/i>([^<]*)/) || []).slice(1).join(":").trim()).join("|"));
// Pinned, so it stays a full card with its pull requests rather than a quiet row.
STATE.todos.find(t => t.id === "6f708192a3b4").pinned = true;
renderWork();
const sum = /wsum[^]*?2 merged[^]*?1 closed/;
console.log("folded", prs("6f708192a3b4"), sum.test(row("6f708192a3b4")));
todoAction("workprs", "6f708192a3b4");
console.log("unfolded", prs("6f708192a3b4"), row("6f708192a3b4").includes("github.com/mintkite/rocket/pull/366"));
todoAction("workprs", "6f708192a3b4");
console.log("again", prs("6f708192a3b4"));
STATE.todos.find(t => t.id === "6f708192a3b4").pinned = false;
WORK_CARDS["2b3c4d5e6f70"] = { stage: "review", branch: "", prs: [{ number: 407, title: "feat(x)!: <b>", state: "open" },
  { number: 9, title: "t", state: "merged" }] };
renderMergeQueue();
console.log("lines", prs("2b3c4d5e6f70"), /class="tl"><b>#407<\/b>&lt;b&gt;</.test(row("2b3c4d5e6f70")), /class="st t-\w+"[^>]*>\w/.test(row("2b3c4d5e6f70")));
WORK_CARDS = {};
renderMergeQueue();
console.log("older", /class="wprs/.test(el("work").innerHTML));
const keptPulls = STATE.pulls, checks = (...states) => states.map(state => ({ name: state, state }));
const pull = (number, extra = {}) => ({ number, base: "main", mergeable: "MERGEABLE", review: "APPROVED", check_list: checks("passed"), verdict: "verified", ...extra });
STATE.pulls = [pull(1, { mergeable: "CONFLICTING", check_list: checks("failed") }), pull(2, { check_list: checks("failed", "failed", "running") }),
  pull(3, { review: "CHANGES_REQUESTED", check_list: checks("running") }), pull(4, { check_list: checks("running") }), pull(5, { review: "" }), pull(6), pull(7, { base: "feat/x" }),
  pull(8, { verdict: "unverified" }), pull(9, { check_list: [] })];
console.log("status", [{ number: 6, state: "draft" }, ...[1, 2, 3, 4, 5, 6, 7, 8, 9, 99].map(number => ({ number, state: "open" }))]
  .map(p => workPRStatus(p).join(":")).join("|"));
const keptSteps = STATE.project.steps;
STATE.project.steps = [{ name: "Hygiene", check: "H" }];
STATE.pulls = [pull(10, { check_list: checks("running"), step_checks: { H: "failed" } })];
console.log("failed", workPRStatus({ number: 10, state: "open" }).join(":"));
STATE.project.steps = [{ name: "Self-review", check: "H", waiting_label: "waits", in_verdict: false }];
const keptGate = STATE.features.gate_verdicts;
STATE.features.gate_verdicts = false;
console.log("held out", [{ verdict: "checks_passed" }, { verdict: "checks_running", check_list: [] }, { verdict: "checks_waiting", labels: ["waits"] }]
  .map(extra => {
    STATE.pulls = [pull(11, { step_checks: { H: "pending" }, ...extra })];
    return workPRStatus({ number: 11, state: "open" }).join(":");
  }).join("|"));
STATE.features.gate_verdicts = keptGate;
STATE.project.steps = keptSteps;
STATE.pulls = keptPulls;
const gh = STATE.panels.github;
STATE.panels.github = { present: false, reason: "off" };
renderMergeQueue();
const alone = el("work").innerHTML;
console.log("alone", alone.includes("Waiting on a choice."), alone.includes("Plan to approve."));
STATE.panels.github = gh;
WORK_FOLDED = Object.assign({}, api.work_folded, { "4d5e6f708192": ["407"] });
renderMergeQueue();
const chose = el("b-needs").innerHTML;
console.log("choose", needs.includes('data-need-pr="407" data-need-session="work"'),
  chose.includes('data-todo="opensession" data-id="4d5e6f708192"'), chose.includes('data-need-pr="407"'), el("c-needs").textContent);
WORK_FOLDED = api.work_folded;
WFLOW["409"] = { review: "ready", gate: "passed" };
renderMergeQueue();
console.log("land", groups().startsWith("Ready to merge 1: Keep the sidebar width on reload #409 | Questions"),
  el("b-needs").innerHTML.includes('data-need-pr="409" data-need-session=""'),
  /prnum">#409</.test(el("b-ready").innerHTML), /can land/.test(el("b-ready").innerHTML));
STATE.pulls.find(p => p.number === 409).base = "feat/web-invoice-export";
STATE.features.coordinator = false;
renderMergeQueue();
console.log("stacked", groups().includes("#409"), /prnum">#409</.test(el("b-active").innerHTML));
WFLOW = {}; WORK_WAITS = {}; WORK_CHOOSING = {}; STATE.coordinator = null;
renderMergeQueue();
console.log("empty", /Nothing needs you/.test(el("b-needs").innerHTML), el("c-needs").textContent);
JS
	}
	OUT=$(draw_needs)
	expect "needs Questions to answer 5: Find the slow queries behind the search page, Rebuild the settings page #405, Invoice export — part 2, CSV rows #415, Label every address it hands out #427, Coordinator | Plans to approve 1: Send rate-limit headers from the public API | Requests to allow 1: Retry failed webhook deliveries with backoff #407 = 7" \
		"what waits on the reader is in a group per kind of ask, the longest waiting first in each and the coordinator's undated questions last"
	expect "ask Should the settings page keep the old URL as a redirect? | true true" \
		"a row says what is asked and how long it has waited, and opens the session that asked"
	expect "plan The plan has <strong>two steps</strong>: a counter per key in Redis, then the three headers." \
		"a plan's row shows what its session said last, since every plan asks the same"
	expect 'bare plan "" "" "" plan' "and no line when it said nothing, has moved on since or only posted the plan's header"
	expect 'menu "Pick <strong>one</strong>:"' "a terminal's menu shows what its session said last too"
	expect 'edits "Apply file changes · outside &lt;the&gt; sandbox" "needs net"' "a request with no words of its own gives its reason"
	expect "kinds Ready to merge 1| Questions to answer 2| Plans to approve 1| Requests to allow 3| Converge runs to decide 2| Errors to fix 1 true" \
		"every kind of ask has a group, in a fixed order"
	expect "held Still a draft. Conflicts with main. Rebase it, or merge main in." "a pull request that is ready but cannot merge as it stands says why"
	expect 'links title="See [it](https://a.b) and #412? / a &quot;b&quot;">' "a link in an ask is plain words, since the row is a button, and its hint is escaped"
	expect "approve Replay the slow queries against the staging database · It connects to a host outside this machine | true 25" \
		"a session at an approval says what it asks and why, timed from that request"
	expect "words <code>rm -f *.tmp &amp;&amp; echo &lt;b&gt;\`x\`&lt;/b&gt;</code>" "a command with no description is shown as code, escaped"
	expect "words Edit app.py" "an edit names its file"
	expect "words Grant permissions · needs &lt;net&gt;" "a grant says why it is asked"
	expect "words Rebase <strong>first</strong>?+2 more" "a question is its asking sentence, with the others counted"
	expect "words Its session stopped on a menu, an approval or a question." "a terminal's menu keeps the general words"
	expect 'line <b class="t-warn">Approve a command:</b> Run it' "a task card in Tasks says it too, in place of what the session said last"
	expect "left false" "a pull request in Needs you is not drawn in its own column too"
	expect "idle true false" "a session at rest with nothing asked keeps its column with a quiet idle chip, not the waiting tint"
	expect "choose true true false 6" \
		"a menu in a task session folded into the card opens that task session, which the pull request's own sessions leave out"
	expect "work 2 true false" "a task card waiting on the reader is marked in Tasks too, which shows in the merge queue's place"
	expect "search slow queries true false" "a search that finds only a task card waiting on the reader points at Needs you"
	expect "search changelog into the docs false true" "and one that finds a card only the Tasks tab draws asks GitHub"
	expect "stages none|none|2 pull requests merged Its conversation was not found on this machine.|" "a task card draws no stage, and a quiet one's row says how far it got"
	expect "state warn:Plan waits for you|idle:Idle" "and its state line says what its session is doing before the stage"
	expect "folded none true" "its finished pull requests are one line of counts"
	expect "unfolded 366,362,355 true" "which opens into a line each, linking to GitHub"
	expect "again none" "and folds again"
	expect "lines 407,9 true true" "an open one has a box with its status, and a single finished one is named rather than counted"
	expect "status idle:Draft|bad:Conflicts, needs a rebase|bad:2 checks failing|warn:Changes requested|run:Checks running|idle:Waiting for review|ok:Ready to merge|warn:Merge: stacked|idle:Gate: not run|ok:Ready to merge|idle:Open" \
		"an open pull request's status is its first problem, else its review, else any unfinished step but missing checks, else ready, and one the board has not read is just open"
	expect "failed bad:Hygiene: failed" "a failed step of the repo's own outranks running checks"
	expect "held out ok:Ready to merge|idle:Self-review: pending|warn:Self-review: your turn" \
		"a held-out step without its waiting label holds up nothing once the checks passed, but still shows while they have not"
	expect "older false" "a board server without the stages draws the cards without them"
	expect "alone true true" "and without the Needs you column as well"
	expect "land true true false false" "a pull request ready to merge is the first group of Needs you, and still counts as landable"
	expect "stacked false true" "a stacked pull request reviewed and gated stays in In progress, since merging it lands in its parent's branch"
	expect "empty true 0" "with nothing waiting the column says so"
fi

section "the Tasks tab puts every task card in a column"

if have node "the Tasks tab cannot be drawn"; then
	OUT=$(page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
poll = async () => {};
FETCHED_AT = Date.now() / 1000;
const api = STATE.workflow_api;
WORK_WAITS = api.work_waits; WORK_CARDS = api.work_cards; WORK_ATTENTION = api.work_attention;
const html = () => el("work").innerHTML;
const cols = () => html().split('<section class="wcol" data-col="').slice(1)
  .map(c => `${c.split('"')[0]}:${[...c.matchAll(/class="wname"[^>]*data-id="(\w)/g)].map(m => m[1]).join("")}`).join("|") || "none";
const card = id => html().split('<div class="wc ').find(c => c.includes(`data-id="${id}`)) || "";
const press = (name, data = {}) => {
  const target = { dataset: data, closest: q => (q === `[data-work-${name}]` ? target : null), getBoundingClientRect: () => ({ bottom: 0, left: 0 }) };
  return workClick({ target });
};
FRONT_VIEWS.forEach(([, id]) => { el(id).hidden = true; });
showDeck("queue");
console.log("hidden", el("panel-work").hidden, html() === "");
showDeck("work");
console.log("stage", cols());
console.log("bar", html().includes('class="stg'));
const rows = () => [...html().matchAll(/class="wrow"[^>]*data-id=.(\w)/g)].map(m => m[1]).join("") || "none";
const groups = () => [...html().matchAll(/data-work-group=.([^>]*?). data-open=.(\w+)[^>]*>[^]*?class=.n.>(\d+)</g)].map(m => m.slice(1).join(":")).join("|") || "none";
console.log("quiet", rows(), groups(), !/class=.wc [^>]*data-id=.6/.test(html()),
  /class="wrow"[^>]*data-todo="opensession" data-id="6f708192a3b4"/.test(html()));
press("group", { workGroup: "stage/Merged/done", open: "true" });
console.log("quiet folded", rows(), groups());
press("group", { workGroup: "stage/Merged/done", open: "false" });
console.log("quiet shown", rows());
// Each kind of quiet card in one column, beside the cards that need something.
const four = STATE.todos.find(t => t.id[0] === "4"), gate = WORK_WAITS[four.id], keptCategories = STATE.todos.map(t => t.category);
delete WORK_WAITS[four.id];
STATE.todos.forEach(t => { t.category = "b2c3d4"; });
keepWorkView({ by: "category" });
const quietRow = id => html().split('<div class="wrow"').slice(1).find(r => r.split("data-id=")[1].slice(1).startsWith(id)) || "";
console.log("groups", groups().replaceAll(/[^|]*\//g, ""), rows());
console.log("partway", /<b>While building<\/b> Two queries have no index/.test(quietRow("4")), /data-todo="opensession" data-id="4d5e6f708192">Resume</.test(quietRow("4")),
  quietRow("5").includes('data-todo="start" data-id="5e6f708192a3">Start<'), quietRow("4").startsWith(' draggable="true"'));
el("wq").value = "changelog"; renderWork();
console.log("found", rows(), / disabled>/.test(html()));
el("wq").value = ""; renderWork();
WORK_CARDS[four.id].facts.gone = true; renderWork();
const goneRow = () => ["Its conversation was not found on this machine.", `<div class="ws" title="${WORK_GONE}">`, "Resume"].map(s => quietRow("4").includes(s)).join(" ");
console.log("gone", goneRow());
keepWorkView({ show: { gone: false } });
console.log("gone unsaid", goneRow());
keepWorkView({ show: {} });
delete WORK_CARDS[four.id].facts.gone;
WORK_WAITS[four.id] = gate;
STATE.todos.forEach((t, i) => { t.category = keptCategories[i]; });
keepWorkView({ by: "stage" });
const told = { workflow: WFLOW, busy: [...WF_BUSY], pins: [...PINS], work_attention: WORK_ATTENTION, work_errors: WORK_ERRORS, work_folded: WORK_FOLDED,
  work_waits: WORK_WAITS, work_cards: WORK_CARDS, work_choosing: WORK_CHOOSING, work_background: [...WORK_BACKGROUND] };
applyWorkflow(told, null);
applyWorkflow({ ...told, work_lost: { "6f708192a3b4": "It ran on <another> login." } }, null);
renderWork();
console.log("lost", rows(), card("6").includes("<i></i>Disconnected</span>"), card("6").includes('<div class="ws lost">It ran on &lt;another&gt; login.</div>'));
applyWorkflow(told, null);
renderWork();
// Pinned, so the checks below read their full cards rather than their quiet rows.
const pinQuiet = on => { ["5", "6"].forEach(c => { STATE.todos.find(t => t.id[0] === c).pinned = on; }); renderWork(); };
pinQuiet(true);
console.log("says", card("1").includes("Plan to approve.</b> The plan has <strong>two steps</strong>"),
  card("3").includes('<div class="ws">Columns are in.'), /Now:|Running/.test(card("2")), card("4").includes("gate failed</span>, the `lint` gate"));
console.log("facts", card("2").includes("feat/health-check"), card("3").includes("feat/web-invoice-export"),
  card("6").includes("conversation not found"), html().includes("k tokens"));
console.log("model", /class="wst">[^]*?class="plogo claude[^]*?<\/svg><\/span><span class="mn">Opus 5\.5 · High<\/span>/.test(card("1")),
  /class="plogo codex[^]*?<\/svg><\/span><span class="mn">gpt-6-luna · Ultra</.test(card("2")), card("3").includes("Sonnet 5.5 · Medium"),
  card("5").includes(">Opus 5.5 · Max</span>"), card("6").includes("plogo"), sessionModelName("claude", "claude-haiku-4-5-20251001"));
console.log("answer", /class="ws ask"><div class="tx">[^]*?data-todo="opensession" data-id="1a2b3c4d5e6f">Review plan</.test(card("1")),
  card("3").includes("ws ask"));
console.log("act", card("1").includes('data-todo="park"'), card("5").includes('data-todo="start"'), card("5").startsWith('" data-todo="edit"'));
console.log("prompt", card("4").split(">")[0].includes('data-todo="opensession"') && card("4").includes('<div class="wq">')
  && /<button [^>]*data-todo="workprompt" data-id="4d5e6f708192" aria-expanded="false">Show all/.test(card("4")),
  card("4").includes('<span class="tx">why is this page so slow??</span>'), card("1").includes('class="wq"'));
const six = STATE.todos.find(t => t.id[0] === "6"), was = { ...six };
Object.assign(six, { title: "Docs move", prompt: "/pr docs move." }); renderWork();
console.log("repeated", card("6").includes('class="wq"'));
Object.assign(six, { prompt: "/pr docs move, from the issue" }); renderWork();
console.log("contains", card("6").includes('<span class="tx">/pr docs move, from the issue</span>'));
Object.assign(six, was);
pinQuiet(false);
const three = WORK_CARDS["3c4d5e6f7081"], keptPRs = three.prs;
three.prs = [[1, "draft"], [2, "open"], [3, "open"], [4, "draft"], [5, "open"], [6, "merged"]].map(([number, state]) => ({ number, title: `t${number}`, state }));
renderWork();
const lines = () => [...card("3").matchAll(/class="wpr2?"[^>]*data-mention="(\d+)"/g)].map(m => m[1]).join(",");
console.log("capped", lines(), /wsum[^]*?\+2 more open[^]*?1 merged/.test(card("3")));
todoAction("workprs", "3c4d5e6f7081");
console.log("capped open", lines());
todoAction("workprs", "3c4d5e6f7081");
three.prs = keptPRs; renderWork();
const boardClick = document.listeners.click.find(fn => String(fn).includes("openMention"));
const pressFold = () => {
  const [, todo, id] = card("4").match(/<button [^>]*data-todo="(workprompt)" data-id="(\w+)"/);
  const target = { dataset: { todo, id }, closest: q => (q === "[data-todo]" ? target : null) };
  boardClick({ target });
};
pressFold();
console.log("unfold", card("4").includes('<div class="wq open">'), card("4").includes('aria-expanded="true"'), card("4").includes("Show less"));
pressFold();
console.log("fold", card("4").includes('aria-expanded="false"'));
for (const query of ["415", "#371", "CSV rows", "database that is down", "invoice", "nothing like it"]) {
  el("wq").value = query; renderWork();
  console.log("find", query, cols());
}
console.log("clear", press("clear"), el("wq").value === "", cols().split("|").length);
press("open"); console.log("open", cols());
press("open"); console.log("all", cols().split("|").length);
const todo = c => STATE.todos.find(t => t.id[0] === c);
// Local midnight, so the columns are the same in every timezone.
const yesterday = new Date(now() * 1000);
yesterday.setHours(0, 0, 0, 0);
yesterday.setDate(yesterday.getDate() - 1);
todo("4").started_at = WORK_CARDS[todo("4").id].facts.at = yesterday / 1000;
todo("5").created_at = yesterday / 1000 - 1;
press("by", { workBy: "time" });
console.log("time", cols());
WORK_CARDS[STATE.todos[3].id].facts.at = now() - 40 * 86400;
STATE.todos[3].started_at = now(); renderWork();
console.log("reopened", cols());
press("menu", { workMenu: "show" });
console.log("menu", el("work-menu").hidden, (el("work-menu").innerHTML.match(/aria-checked="true"/g) || []).length);
for (const part of ["context", "subagents", "files", "turns", "prs", "said", "branch", "model", "prompt"]) press("show", { workShow: part });
console.log("parts", /152k tokens<\/span><span>6 messages<\/span><span>5 subagents<\/span><span>11 files</.test(card("3")),
  html().includes('class="wq"'),
  html().includes('class="wpr'), card("4").includes("Two queries"), card("4").includes("fix/slow-search"), html().includes("plogo"));
press("menu", { workMenu: "queue" });
const labels = () => [queueShows("labels"), queueShows("branch"), el("work-menu").innerHTML.includes('aria-checked="true" data-work-queue="labels"')].join(" ");
console.log("queue menu", el("work-menu").hidden, labels());
press("queue", { workQueue: "labels" });
console.log("queue off", labels());
press("queue", { workQueue: "labels" });
console.log("queue on", labels());
closeWorkMenu();
const kept = workView();
console.log("kept", kept.by, kept.show.prs, kept.show.context);
[["1", 5], ["3", 40], ["5", 0], ["6", 10]].forEach(([c, days]) => { todo(c).created_at = now() - days * 86400; });
todo("4").created_at = yesterday / 1000;
todo("2").created_at = yesterday / 1000 - 1;
press("by", { workBy: "created" });
console.log("created", cols(), el("work-by").innerHTML.includes('data-work-by="created" aria-pressed="true">Created<'),
  card("3").includes(`data-since="${todo("3").created_at}"`), workView().by);
todo("1").pinned = true; renderWork();
console.log("created pinned", cols());
todo("1").pinned = false; keepWorkView({ by: "time" });
press("group", { workGroup: "time/Today/saved", open: "true" });
console.log("folded opened", groups());
keepWorkView({ by: "created" });
console.log("folded created", groups());
keepWorkView({ by: "time" });
press("menu", { workMenu: "card", id: "5e6f708192a3" });
console.log("card menu", [...el("work-menu").innerHTML.matchAll(/data-todo="(\w+)" data-id="5e6f708192a3"/g)].map(m => m[1]).join(" "));
press("menu", { workMenu: "card", id: "1a2b3c4d5e6f" });
console.log("park menu", [...el("work-menu").innerHTML.matchAll(/data-todo="(\w+)" data-id="1a2b3c4d5e6f"/g)].map(m => m[1]).join(" "));
press("menu", { workMenu: "card", id: "4d5e6f708192" });
console.log("left offered", [["4", true], ["5", false], ["6", false]].every(([c, on]) => canAskWhatsLeft(todo(c)) === on),
  el("work-menu").innerHTML.includes('data-todo="whatsleft" data-id="4d5e6f708192"'));
console.log("left busy", canAskWhatsLeft(todo("3")));
console.log("escape", workKey({ key: "Escape", target: {} }), el("work-menu").hidden, workKey({ key: "Escape", target: {} }));
keepWorkView({ by: "stage", show: {} });
STATE.todos[3].pinned = true; renderWork();
console.log("pinned", cols());
STATE.todos[3].pinned = false;
keepWorkView({ by: "category" });
console.log("categories", cols(), html().includes('draggable="true"'));
el("wq").value = "invoice"; renderWork();
console.log("narrowed", cols());
el("wq").value = ""; renderWork();
const bar = () => [...el("work-cats").innerHTML.matchAll(/data-cat="(\w+)"/g)].map(m => m[1]).join(" ") + " " + (el("work-cats").innerHTML.match(/File \d+/) || ["-"])[0];
console.log("buttons", bar());
const filers = () => [...el("work-cats").innerHTML.matchAll(/title=.Claude (.+?) puts/g)].map(m => m[1]).join();
const filedBy = filers(), personal = STATE.settings.personal;
STATE.settings.personal = { all: { job_filing: "opus" }, repo: {} }; renderWork();
console.log("filers", filedBy === [modelName("haiku"), modelName("haiku")].join(), filers());
STATE.settings.personal = personal; renderWork();
placeWork("5e6f708192a3", "d4e5f6");
console.log("moved", cols());
press("menu", { workMenu: "card", id: "5e6f708192a3" });
console.log("places", [...el("work-menu").innerHTML.matchAll(/aria-checked="(\w+)" data-work-place="(\w*)"/g)].map(m => m[2] + (m[1] === "true" ? "*" : "")).join(" ").trim());
press("place", { id: "5e6f708192a3", workPlace: "" });
const names = () => workCategories().map(c => c.name + (c.note ? "!" : "")).join(",");
openCategory("a1b2c3");
console.log("dialog", el("cat-name").value, el("cat-note").value, el("cat-left").disabled, el("cat-right").disabled, frontView());
el("cat-name").value = "Money"; el("cat-note").value = ""; saveCategory();
console.log("renamed", names(), el("catdim").hidden, cols());
openCategory("a1b2c3"); el("cat-name").value = "Cash"; moveCategory(1);
console.log("reordered", names(), el("cat-name").value, el("cat-left").disabled, el("cat-right").disabled);
closeCategory();
openCategory(""); el("cat-name").value = "docs"; saveCategory();
console.log("twice", names(), el("catdim").hidden);
el("cat-name").value = "Later";
const enter = extra => workKey({ key: "Enter", target: el("cat-name"), ...extra });
console.log("composing", enter({ isComposing: true }), enter({ keyCode: 229 }), el("catdim").hidden, enter());
console.log("added", names(), /^[a-z0-9]{4,32}$/.test(workCategories()[4].id));
STATE.todos.find(t => t.id === "1a2b3c4d5e6f").placed = true;
openCategory("b2c3d4"); removeCategory();
console.log("removed", names(), cols(), bar());
setBoardSetting("categories", [], renderWork);
console.log("bare", html().includes("No categories yet"), html().includes('data-cat="suggest"'), bar());
TODO_EDITING = null; renderTodoCategory();
console.log("sheet", el("todo-category-chip").hidden);
setBoardSetting("categories", [{ id: "a1b2c3", name: "Billing", note: "" }], renderWork); renderTodoCategory();
console.log("sheet", el("todo-category-chip").hidden, el("todo-category").innerHTML.replace(/<[^>]*>/g, "|"));
STATE.todos = []; renderWork();
console.log("none", html().includes("No tasks yet"));
askCategories = async action => {
  if (action !== "suggest") return null;
  setBoardSetting("categories", [...workCategories(), { id: "b2c3d4", name: "Mine", note: "" }], renderWork);
  return { categories: [{ id: "c3d4e5", name: "mine", note: "" }, { id: "d4e5f6", name: "Docs", note: "" }] };
};
askConfirm = async () => true;
suggestCategories().then(async () => {
  console.log("suggested", names());
  await Promise.all([...BOARD_SETTING_HELD.values()].map(held => held.saved));
  clearTimeout(toastTimer);
});
JS
)
	expect "hidden true true" "it is drawn only while its tab is picked"
	expect "stage Planning:1|Building:24|In review:3|Merged:6|Not started:5" "a column per stage, without the empty ones"
	expect "bar false" "where no card repeats its stage"
	expect "lost 5 true true" "a card whose session the board could not reconnect to shows in full and says why"
	expect "quiet 65 stage/Merged/done:true:1|stage/Not started/saved:true:1 true true" "a card with nothing running, asked or open is a row in a group for what is left to do, which opens its session"
	expect "quiet folded 5 stage/Merged/done:false:1|stage/Not started/saved:true:1" "the heading folds that group's rows away"
	expect "quiet shown 65" "and shows them again"
	expect "groups part:true:1|saved:true:1|done:false:1 45" "what is unfinished comes first, and Finished starts folded beside other cards"
	expect "partway true true true true" "a row says where it stopped and what its session said last, with the button that goes on"
	expect "found 6 true" "a search opens every group, so a match in Finished shows"
	expect "gone true true false" "a session whose conversation is gone says so and offers no Resume"
	expect "gone unsaid false true false" "and with that part turned off, its hover title still says why"
	expect "says true true false true" "a card says what it asks, what a busy session does, and a failed gate, and an idle one is not called busy"
	expect "answer true false" "what a session asks sits in a box with the button that answers it"
	expect "facts true false true false" "it names its branch until a pull request is open, and a lost conversation, and no size until asked to"
	expect "model true true true true false Haiku 4.5" "a card names the provider, model and effort that last answered, or those it overrides before that"
	expect "act false true true" "a card has no Park button, and one not started can be started or opens its prompt"
	expect "prompt true true false" "a card with an automatic title quotes its prompt under it, with a button to show it all, and one named by its prompt does not"
	expect "repeated false" "nor does one whose prompt only repeats its title"
	expect "contains true" "but one whose prompt says more than its title does"
	expect "capped 2,3,5 true" "a card lists three open pull requests, drafts after the rest, and counts the others"
	expect "capped open 2,3,5,1,4,6" "which a click lists"
	expect "unfold true true true" "Show all shows the whole prompt"
	expect "fold true" "and Show less folds it again"
	expect "find 415 In review:3" "a card is found by a pull request's number"
	expect "find #371 In review:3" "a merged one's too"
	expect "find CSV rows In review:3" "by its title"
	expect "find database that is down Building:2" "by the agent's last words"
	expect "find invoice In review:3|Not started:5" "and by name"
	expect "find nothing like it none" "and a search that finds nothing"
	expect "clear true true 5" "can be cleared"
	expect "open In review:3" "the cards with an open pull request can be shown alone"
	expect "all 5" "and all of them again"
	expect "time Now:123|Yesterday:4|This week:5" "by when they were last opened, running ones under Now, and yesterday from its midnight"
	expect "reopened Now:123|Today:4|This week:5" "a parked card opened today is in Today, however old its last message"
	expect "menu false 6" "a menu lists what cards show"
	expect "parts true false false false false false" "and each part can be turned on and off"
	expect "queue menu false true true true" "the merge queue's own menu opens with its parts on"
	expect "queue off false true false" "a click on one turns only that part off, and its row says so"
	expect "queue on true true true" "and a second click turns it back on"
	expect "kept time false true" "which the board remembers"
	expect "created Today:5|Yesterday:4|This week:21|This month:6|Older:3 true true created" \
		"by when they were made, newest first even before a running or asking card, each aged from its making"
	expect "created pinned Today:5|Yesterday:4|This week:12|This month:6|Older:3" "though a pinned card still leads its column"
	expect "folded opened time/Today/saved:false:1|time/This week/done:true:1" "a group folds in one view"
	expect "folded created created/Today/saved:true:1|created/This month/done:true:1" "and stays open in another view's column of the same name"
	expect "card menu pin rename edit remove" "a card's own menu has the rest of its actions"
	expect "park menu park pin rename edit whatsleft remove" "and a running card's menu leads with Park"
	expect "left offered true true" "What's left? is offered for a session with a conversation, not for a card never started or a lost one"
	expect "left busy false" "nor while a turn is under way"
	expect "escape true true false" "and Escape closes it"
	expect "pinned Planning:1|Building:42|In review:3|Merged:6|Not started:5" "a pinned card leads its column"
	expect "categories Billing:3|Public API:12|Docs:6|Desktop:|Unsorted:45 true" "the user's categories keep their order, an empty one included, with the rest under Unsorted"
	expect "narrowed Billing:3|Unsorted:5" "a search leaves out the columns with nothing in them"
	expect "buttons review add file filing File 2" "the bar has the columns reviewed, adds one, files the unsorted cards and turns filing on and off"
	expect "filers true Opus 5.5,Opus 5.5" "their tooltips name the model picked for filing, else Haiku"
	expect "moved Billing:3|Public API:12|Docs:6|Desktop:5|Unsorted:4" "a card moves at once"
	expect "places a1b2c3 b2c3d4 c3d4e5 d4e5f6*" "and its menu moves it too, the place it has ticked"
	expect "dialog Billing Invoices and payments true false category" "a column's name opens what it is called and what belongs there"
	expect "renamed Money,Public API,Docs,Desktop true Money:3|Public API:12|Docs:6|Desktop:|Unsorted:45" "a renamed category keeps its cards"
	expect "reordered Public API,Money,Docs,Desktop Cash false false" "a column moves one place, and what was typed stays"
	expect "twice Public API,Money,Docs,Desktop false" "a second category of the same name is refused, and what was typed stays"
	expect "composing false false false true" "Enter saves it, but not while an input method is composing"
	expect "added Public API,Money,Docs,Desktop,Later true" "a new one goes last"
	expect "removed Money,Docs,Desktop,Later Money:3|Docs:6|Desktop:|Later:|Unsorted:1245 review add file filing File 3" "a removed category's cards go to Unsorted, where Claude files none the user placed"
	expect "bare true true add -" "a board with no category offers to make one or to have some suggested"
	expect "sheet true" "and asks for none on a new prompt"
	expect "sheet false |File it for me||Billing|" "a new prompt can name its category or leave it to Claude"
	expect "none true" "a board with no card says so"
	expect "suggested Billing,Mine,Docs" "suggested categories join the ones added while Claude was reading the cards"
	OUT=$(page_js - 2>&1 <<'JS'
(async () => {
const toasts = [], sent = [];
let answer = {}, hold = null;
toast = (text, undo, bad, label) => toasts.push({ text, undo, label });
fetch = async (url, opts) => { sent.push([url, JSON.parse(opts.body)]); await hold; return { ok: !answer.error, status: 409, json: async () => answer }; };
poll = async () => {};
FRONT_VIEWS.forEach(([, id]) => { el(id).hidden = true; });
el("askdim").hidden = true;
WORK_ON = true;
const was = [["aaaa", "Billing"], ["bbbb", "Docs"], ["cccc", "Guides"], ["dddd", "Old"]].map(([id, name]) => ({ id, name, note: "" }));
STATE = { settings: { categories: was, work_view: { by: "category", show: {} } }, todos: [
  { id: "1", title: "Find <b>it</b>", prompt: "x", category: "aaaa" }, { id: "2", title: "Loose", prompt: "x", category: null },
  { id: "3", title: "Guide", prompt: "x", category: "cccc" }, { id: "4", title: "Guide to billing", prompt: "x", category: "cccc" }] };
const review = { ok: true, was, columns: [{ op: "add", id: "nnnn", name: "Search", note: "Finding <i>", why: "w" }, { op: "edit", id: "aaaa", name: "Money", note: "", why: "w" },
  { op: "merge", id: "cccc", into: "bbbb", why: "same" }, { op: "remove", id: "dddd", why: "w" }],
  moves: [{ id: "1", from: "aaaa", to: "nnnn", why: "<u>why</u>" }, { id: "2", from: null, to: "aaaa", why: "" }, { id: "4", from: "cccc", to: "aaaa", why: "" }, { id: "9", from: null, to: "aaaa", why: "" }] };
const list = () => el("catreview-list").innerHTML, flat = () => list().replace(/<[^>]*>/g, "|").replace(/\|+/g, "|").replace(/[“”]/g, "'");
const button = () => el("work-cats").innerHTML.match(/data-cat="review"[^>]*>([^<]*)/)[1];
const tick = (id, checked) => document.listeners.change.find(fn => String(fn).includes("REVIEW_PICKS"))({ target: { checked, dataset: { review: id } } });
const cat = name => workClick({ target: { closest: s => (s === "[data-cat]" ? { dataset: { cat: name } } : null) } });
const settle = () => new Promise(done => setTimeout(done));

let answered; hold = new Promise(done => { answered = done; });
answer = review;
cat("review"); cat("review");
console.log("reading", sent.length, sent[0][0].endsWith("api/categories"), JSON.stringify(sent[0][1]), button(), el("work-cats").innerHTML.includes("disabled"));
answered(); hold = null; await settle();
console.log("sheet", frontView(), el("review-head").textContent, el("review-ok").textContent);
console.log("rows", flat());
console.log("escaped", /<[bui]>/.test(list()), list().includes("&lt;u&gt;why"));
tick("nnnn", false);
console.log("unticked", el("review-ok").textContent, /data-review="1" disabled/.test(list()), list().includes("needs the new column"));
tick("nnnn", true);
console.log("ticked", el("review-ok").textContent, /data-review="1" checked/.test(list()));
closeInnermostView(true);
console.log("escape", el("reviewdim").hidden, button());
cat("review");
console.log("again", sent.length, el("reviewdim").hidden);
const renamed = was.map(c => (c.id === "bbbb" ? { ...c, name: "Manuals" } : c));
closeInnermostView(true);
STATE.settings.categories = renamed;
cat("review"); await settle();
console.log("outdated", sent.length, REVIEW, el("reviewdim").hidden, button(), toasts.at(-1).text);
STATE.settings.categories = was;
hold = new Promise(done => { answered = done; });
cat("review");
STATE.settings.categories = renamed;
toasts.length = 0;
answered(); hold = null; await settle();
console.log("overtaken", sent.length, REVIEW, el("reviewdim").hidden, button(), toasts.map(t => t.text).join("|"));
STATE.settings.categories = was;
cat("review"); await settle();
console.log("reviewed again", sent.length, el("reviewdim").hidden, el("review-ok").textContent);
STATE.todos.push({ id: "5", title: "Late", prompt: "x", category: "dddd" });
renderReview();
console.log("filled", flat().match(/Remove 'Old'\|[^|]*/)[0]);
STATE.todos.pop();
answer = { error: "the columns changed" };
const from = [];
for (const [category, placed] of [["cccc", false], ["dddd", false], ["dddd", true], ["bbbb", false]]) {
  Object.assign(STATE.todos[1], { category, placed });
  cat("applyreview"); await settle();
  from.push(sent.at(-1)[1].moves.filter(m => m.id === "2").map(m => `${m.from}>${m.to}`).join());
}
console.log("filed since", from.join(" "));
const removed = STATE.todos.pop();
cat("applyreview"); await settle();
console.log("removed since", removed.id, sent.at(-1)[1].moves.map(m => m.id).join());
STATE.todos.push(removed);
Object.assign(STATE.todos[1], { category: null, placed: false });
tick("aaaa", false); tick("2", false);
cat("applyreview"); cat("applyreview"); await settle();
console.log("refused", sent.length, toasts.at(-1).text, el("reviewdim").hidden, el("review-ok").textContent);
answer = { ok: true, skipped: 1, undo: { was: [], categories: was, moves: [] } };
cat("applyreview"); await settle();
const { action, categories, moves } = sent.at(-1)[1];
console.log("applied", action, categories.map(c => c.name).join(), moves.map(m => `${m.id}:${m.from}>${m.to}`).join());
console.log("said", toasts.at(-1).text, el("reviewdim").hidden, button());
toasts.at(-1).undo(); await settle();
console.log("undo", JSON.stringify(sent.at(-1)[1]), toasts.at(-1).text);
answer = review;
el("prview").hidden = false;
cat("review"); await settle();
console.log("elsewhere", el("reviewdim").hidden, toasts.at(-1).text, toasts.at(-1).label, button());
el("prview").hidden = true;
["nnnn", "aaaa", "cccc", "dddd", "1", "2", "4"].forEach(id => tick(id, false));
console.log("nothing", el("review-ok").textContent, el("review-ok").disabled);
hold = new Promise(done => { answered = done; });
answer = { error: "too late" };
cat("applyreview"); cat("dropreview");
answered(); hold = null; await settle();
console.log("dropped", REVIEW, button(), el("reviewdim").hidden, toasts.at(-1).text);
answer = { ok: true, was, columns: [], moves: [] };
cat("review"); await settle();
console.log("fits", el("reviewdim").hidden, toasts.at(-1).text);
})();
JS
)
	expect "reading 1 true {\"action\":\"review\"} Claude is reading your cards… true" "a second press while Claude reads asks nothing"
	expect "sheet review Claude suggests 4 column changes and 3 moves Apply 7 changes" "the sheet opens with everything ticked, without a card removed meanwhile"
	expect "rows |Columns|Add 'Search'|w|Belongs here: Finding &lt;i&gt;|Rename 'Billing' to 'Money'|w|Merge 'Guides' into 'Docs'|2 cards in it|same|Remove 'Old'|it is empty|w|To Search|Find &lt;b&gt;it&lt;/b&gt;|from Billing|&lt;u&gt;why&lt;/u&gt;|To Money|Loose|from Unsorted|Guide to billing|from Guides|" "column changes come first, then the cards by the column they go to"
	expect "escaped false true" "and what Claude and the cards say is never markup"
	expect "unticked Apply 5 changes true true" "without its new column a card cannot move there"
	expect "ticked Apply 7 changes true" "and with it back the card is ticked again"
	expect "escape true Show suggestions" "Escape shuts the sheet and keeps the suggestions"
	expect "again 1 false" "which the bar's button opens again without asking Claude"
	expect "outdated 1 null true Review columns The columns changed since this review, so review them again" "but not once the columns changed, since the board would refuse it"
	expect "overtaken 2 null true Review columns The columns changed since this review, so review them again" "nor when they changed while Claude was reading"
	expect "reviewed again 3 false Apply 7 changes" "and the next press asks Claude again"
	expect "filled Remove 'Old'|1 card in it" "a column to remove that got a card since says so"
	expect "filed since cccc>aaaa dddd>aaaa null>aaaa null>aaaa" "a card filed since into a column that ends moves out of that one, any other is left for the board to skip"
	expect "removed since 4 1,2,3" "a card removed since is not sent, so the toast does not say it stayed"
	expect "refused 9 the columns changed false Apply 5 changes" "a refused save is sent once and keeps the sheet as it was"
	expect "applied apply Billing,Docs,Search 1:aaaa>nnnn,4:cccc>aaaa,3:cccc>bbbb" "only what is ticked is sent, and a merged column's other cards go along"
	expect "said Columns updated. 1 card changed since and stayed true Review columns" "the toast says which cards stayed"
	expect "undo {\"action\":\"apply\",\"was\":[],\"categories\":[{\"id\":\"aaaa\",\"name\":\"Billing\",\"note\":\"\"},{\"id\":\"bbbb\",\"name\":\"Docs\",\"note\":\"\"},{\"id\":\"cccc\",\"name\":\"Guides\",\"note\":\"\"},{\"id\":\"dddd\",\"name\":\"Old\",\"note\":\"\"}],\"moves\":[]} Put back, except 1 card moved since" "and its Undo sends back what the board returned, and says which cards it left"
	expect "elsewhere true Claude reviewed the task columns Show Show suggestions" "over another view the sheet waits behind a toast"
	expect "nothing Apply true" "with nothing ticked there is nothing to apply"
	expect "dropped null Review columns true too late" "Cancel drops the suggestions, also while a save is under way that is then refused"
	expect "fits true Everything fits. Claude suggests no change" "and a board that fits says so"
	OUT=$(page_js - 2>&1 <<'JS'
(async () => {
const said = [], asked = []; let sent = 0, answer = {}, opened = "";
toast = text => said.push(text);
askConfirm = async (text, opts) => { asked.push([text, opts.ok, ...opts.list.map(i => `${i.name} (${i.note})`)].join("|")); return true; };
todoAction = async (kind, id) => { opened = `${kind} ${id}`; };
fetch = async (url, opts) => { sent++; return { ok: !answer.error, status: 409, json: async () => answer }; };
const id = "4d5e6f708192";
STATE = { todos: [{ id, title: "Slow page", prompt: "x", session: "s" }] };
answer = { ok: true, verdict: "done", items: [] };
await Promise.all([askWhatsLeft(id), askWhatsLeft(id)]);
console.log("left done", sent, said.at(-1).startsWith("Nothing is left in “"), asked.length);
answer = { ok: true, verdict: "decide", items: [{ kind: "promised", what: "File it", evidence: "later" }, { kind: "open-pr", what: "#4 is open" },
  { kind: "decision", what: "Which one" , evidence: "A or B?" }] };
await askWhatsLeft(id);
console.log("left asks", asked[0].replace(/“[^”]*”/, "X").replace(/[“”]/g, "'"), opened);
answer = { error: "Claude is not installed on this machine" };
await askWhatsLeft(id);
console.log("left error", said.at(-1), WHATS_LEFT.size);
})();
JS
)
	expect "left done 1 true 0" "a finished session says so without a dialog, and a second press while Claude reads asks nothing"
	expect "left asks Left in X|Open session|Which one (Waits for your decision: 'A or B?')|File it (The agent said it would: 'later')|#4 is open (Pull request) opensession 4d5e6f708192" \
		"what is left is listed with the words that show it, the user's decisions first, and opens the session"
	expect "left error Claude is not installed on this machine 0" "a refusal is shown and can be tried again"
fi

section "with a coordinator, the columns say who has each pull request"

if have node "the Coordinated and WIP columns cannot be drawn"; then
	draw_twice() {
		page_js - --search '?fixture=1' 2>&1 <<'JS'
renderPRView = () => {};
STATE = makeFixture(false);
WFLOW = STATE.workflow_api.workflow;
const ids = ["b-needs", "b-ready", "b-active", "b-stale"];
const written = [];
for (const id of ids) {
  let html = "";
  Object.defineProperty(el(id), "innerHTML", { get: () => html, set: v => { html = v; written.push(id); } });
}
const draw = tag => { written.length = 0; renderMergeQueue(); console.log(tag, written.join() || "nothing"); };
const ages = () => ids.map(id => (el(id).innerHTML.match(/class="age-live [^>]*>[^<]*/g) || []).join()).join();
draw("first");
draw("same");
const before = ages();
STATE.now += 120;
draw("older");
console.log("ages", before !== "" && before === ages());
const shown = ids.map(id => el(id).innerHTML);
ids.forEach(id => { el(id).dataset.html = ""; });
renderMergeQueue();
console.log("moved", ids.some((id, i) => el(id).innerHTML !== shown[i]));
const pull = STATE.pulls.find(p => p.number === 412);
pull.title += " again";
draw("title");
console.log("shows it", ids.filter(id => el(id).innerHTML.includes(esc(pull.title))).join());
const github = STATE.panels.github;
STATE.panels.github = { present: false };
draw("no github");
STATE.panels.github = github;
draw("github back");
JS
	}
	OUT=$(draw_twice)
	expect "same nothing" "columns drawn again with nothing new are left alone, so focus, menus and scroll stay"
	expect "older nothing" "and so are columns whose ages only grew, since those tick on their own"
	expect "ages true" "which the skipped draw leaves to the tick"
	expect "moved true" "though a full draw at that moment would have written other ages"
	expect "title b-ready" "a changed card redraws its own column and no other"
	expect "shows it b-ready" "with the change in it"
	expect "no github b-needs,b-ready,b-active,b-stale" "without GitHub the columns are emptied"
	expect "github back b-ready,b-needs,b-active,b-stale" "and drawn again once it is back"

	draw_owners() {
		page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
WFLOW = STATE.workflow_api.workflow;
const nums = id => [...el(id).innerHTML.matchAll(/prnum">#(\d+)</g)].map(m => m[1]).join(",") || "none";
const card = (id, n) => el(id).innerHTML.split('<div class="card ').find(c => c.includes(`data-pr-open="${n}"`)) || "";
const words = () => `${el("h-ready").textContent}/${el("h-active").textContent}`;
const show = tag => console.log(tag, words(), nums("b-ready"), nums("b-active"), el("c-ready").textContent, el("c-active").textContent);
renderPRView = () => {};
renderMergeQueue();
show("start");
console.log("tint", card("b-ready", 412).startsWith("plain"), card("b-ready", 401).startsWith("plain"));
console.log("button", card("b-ready", 412).includes('data-pr-hand="412"'), card("b-ready", 412).includes(">Take back</button>"),
  card("b-ready", 412).includes('draggable="true"'));
console.log("no worktree", card("b-active", 410).includes("data-pr-hand"), card("b-active", 410).includes("draggable"));
console.log("needs", el("b-needs").innerHTML.includes('data-need-pr="405"'), el("b-needs").innerHTML.includes("draggable"));
let answer = true;
const sent = [];
poll = async () => {};
let undo = null;
toast = (text, fn) => { undo = fn; console.log("toast", text); };
fetch = async (url, init) => { sent.push(`${url} ${init.body}`); return { ok: answer, status: answer ? 200 : 409, json: async () => ({ ok: answer }) }; };
const at = name => ({ classList: { contains: c => c === name, add() {}, remove() {} } });
const over = name => ({ closest: () => (name ? at(name) : null) });
(async () => {
  const pending = handPR(412, false);
  show("pressed");
  await pending;
  STATE.coordinated = STATE.coordinated.filter(n => n !== 412);
  renderMergeQueue();
  console.log("wip", card("b-active", 412).includes(">Hand over</button>"), HAND_PENDING.size);
  const takenBack = undo;
  answer = false;
  await handPR(412, true);
  console.log("refused", nums("b-active").includes("412"));
  console.log("sent", sent.join(" | "));
  answer = true;
  sent.length = 0;
  await takenBack();
  console.log("undone", nums("b-ready").includes("412"));
  await undo();
  console.log("undo sent", sent.join(" | "), nums("b-active").includes("412"));
  DRAGGED = "412";
  console.log("drop", dropColumn(over("ready")).want, dropColumn(over("active")), dropColumn(over(null)));
  issueWrite(el("b-ready"), "held");
  renderMergeQueue();
  console.log("held", el("b-ready").innerHTML === "held");
  endDrag();
  console.log("released", DRAGGED, el("b-ready").innerHTML !== "held");
  STATE.coordinated = [];
  HAND_PENDING.clear();
  STATE.pulls.find(p => p.bucket === "stale").worktree = "/w";
  STATE.coordinated = [STATE.pulls.find(p => p.bucket === "stale").number];
  renderMergeQueue();
  show("revived");
  const old = STATE.pulls.find(p => p.bucket === "stale");
  const where = () => ["b-ready", "b-active", "b-stale"].filter(id => nums(id).split(",").includes(String(old.number))).join(",");
  old.handed = true;
  const takingBack = handPR(old.number, false);
  console.log("stale pressed", where());
  await takingBack;
  STATE.coordinated = [];
  renderMergeQueue();
  console.log("stale taken back", where());
  old.handed = null;
  renderMergeQueue();
  console.log("stale untouched", where());
  await handPR(old.number, true);
  await undo();
  renderMergeQueue();
  console.log("stale undone", where());
  const everyPull = STATE.pulls;
  STATE.pulls = [{ ...everyPull.find(p => p.number === 401), base: "feat/web-invoice-export" }];
  STATE.coordinated = [];
  renderMergeQueue();
  console.log("stacked", nums("b-ready"), nums("b-active"), card("b-active", 401).includes("data-pr-hand"), card("b-active", 401).includes("draggable"));
  toggleStacked();
  console.log("stacked away", nums("b-ready"), el("b-active").innerHTML);
  console.log("stacked tip", el("stacked-toggle").title);
  toggleStacked();
  STATE.pulls = everyPull;
  STATE.features.coordinator = false;
  renderMergeQueue();
  console.log("off", words(), el("b-ready").innerHTML.includes("data-pr-hand"), el("b-ready").innerHTML.includes("draggable"));
})();
JS
	}
	OUT=$(draw_owners)
	expect "start Coordinated/WIP 412,409,403,401,415 410 5 1" "what the coordinator works on is in Coordinated, ready ones first, and the rest is in WIP"
	expect "tint false true" "only one that passed is tinted green"
	expect "button true true true" "its card can be taken back by button or by dragging"
	expect "no worktree false false" "one with no worktree cannot be handed over, since the coordinator would have nowhere to work"
	expect "needs true false" "a row under Needs you cannot be dragged, since it stays there whoever has it"
	expect "pressed Coordinated/WIP 409,403,401,415 412,410 4 2" "a press moves the card before the board has answered"
	expect "toast #412 is back in WIP, and the coordinator leaves it alone" "and says what it did once the board took it"
	expect "wip true 0" "in WIP the card offers to hand it over"
	expect "refused true" "a press the board refuses puts the card back"
	expect 'sent /api/pr/hand {"pr":"412","handed":false} | /api/pr/hand {"pr":"412","handed":true}' "each press sends the choice itself, never a flip"
	expect "undone true" "Undo puts the card back"
	expect 'undo sent /api/pr/hand {"pr":"412","handed":null} | /api/pr/hand {"pr":"412","handed":false} true' "with the choice from before the press, where null is none, and undoing that takes it back again"
	expect "drop true null null" "a drop counts only over the other of the two columns"
	expect "held true" "the queue is not redrawn under a drag, which would end it"
	expect "released null true" "and is once the drag ends"
	expect "revived Coordinated/WIP 356 412,409,403,401,415,410 1 6" "a stale pull request the coordinator has is drawn in Coordinated, not in Stale"
	expect "stale pressed b-active" "taking a stale one back moves it to WIP at once, since the Stale column may be hidden"
	expect "stale taken back b-active" "and it stays there once the board agrees"
	expect "stale untouched b-stale" "one the operator never moved is in Stale"
	expect "toast #356 is back where it was, and the coordinator leaves it alone" "undoing a first hand over does not claim the card went to WIP"
	expect "stale undone b-stale" "and puts a stale one back in Stale"
	expect "stacked none 401 false false" "a stacked pull request is in WIP and cannot be handed over, though it has a worktree"
	expect 'stacked away none <div class="empty">1 stacked, hidden</div>' "and WIP says how many it hides once the stacked ones are hidden"
	expect "stacked tip Show the 1 pull request aimed at another branch, in WIP" "and the Stacked checkbox names the column by its coordinator title"
	expect "off Review/In progress false false" "without a coordinator the columns are Review and In progress, and nothing can be handed over"
fi

section "the machine folds into one line in the band"

if have node "the machine summary cannot be drawn"; then
	draw_machine() {
		page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
const line = () => { const s = machineSummary(); return `${s.tone} ${s.cells.map(c => c.state).join(",")} | ${s.words.join(", ")}`; };
renderMachine();
console.log("drawn", el("machinesum").hidden, el("machinesum").innerHTML.includes("lane 2 wedged"));
console.log("alarm", line());
const procs = STATE.panels.processes.data;
const cpu = busy => {
  procs.cpu_busy = busy;
  renderMachineSummary();
  const unit = /class="cpu ([a-z]*)".*?<b>([^<]*)<\/b>/.exec(el("machinesum").innerHTML);
  return unit ? `${unit[1] || "plain"} ${unit[2]}` : "none";
};
console.log("cpu", cpu(procs.cpu_busy), "|", cpu(84.4), cpu(84.6), cpu(94.4), cpu(94.6), cpu(0), cpu(null));
console.log("cpuless", el("machinesum").title.includes("CPU"), el("machinesum").title.includes("Load 499 on 12 cores"));
cpu(97.4);
console.log("cputitle", el("machinesum").title.includes("CPU 97% busy, the line showing the last two minutes. Load 499 on 12 cores."));
procs.level = "informational";
Object.values(procs.lane_activity).forEach(pool => Object.values(pool).forEach(a => { a.wedged = false; }));
STATE.panels.lanes.data.waiters = [];
console.log("strain", line());
procs.condition = "unread";
console.log("blind", line());
procs.condition = "calm";
console.log("calm", line());
STATE.panels.processes.ts = null;
console.log("unread", line());
const slots = STATE.panels.lanes.data.slots;
STATE.panels.lanes.data.slots = [
  ...[1, 2].map(n => ({ ...slots[0], n })),
  ...[3, 4].map(n => ({ ...slots[0], n, held: true, label: "board: lane cap 4" })),
  ...[5, 6].map(n => ({ ...slots[3], n })),
];
renderMachine();
console.log("held", line(), "|", el("machine-chip").textContent, "|",
  /<span class="lanes">.*? busy<\/span>/.exec(el("machinesum").innerHTML)[0]);
Object.assign(STATE.settings, { lanes_host: true, lanes_max: 6 });
Object.assign(STATE.panels.lanes.data, { total: 6, reserve: 2 });
renderMachine();
console.log("agents", /Agents may run <b>(\d+)<\/b>/.exec(el("machine").innerHTML)[1]);
STATE.panels.lanes.data.slots = slots;
// The stand-in shows every element, so every other view is hidden first.
["issuedlg", "compose", "catdim", "reviewdim", "trashdim", "palette", "settings", "runner", "issueview", "prview"].forEach(id => { el(id).hidden = true; });
showMachine(true);
console.log("open", el("panel-machine").hidden, el("machine-scrim").hidden, el("machinesum").getAttribute("aria-expanded"),
  frontView());
closeInnermostView();
console.log("esc", el("panel-machine").hidden, el("machine-scrim").hidden);
JS
	}
	OUT=$(draw_machine)
	expect "drawn false true" "the machine's summary is drawn in the status bar"
	# The stand-in DOM finds an element by its id alone, so it cannot notice a second one.
	TWICE=$(grep -oE '[[:space:]]id="[^"]*"' "$PKG/web/index.html" | sort | uniq -d)
	[ -z "$TWICE" ] && pass "no id occurs twice in the page" || fail "ids that occur twice in the page: $TWICE"
	if grep -qF 'id="machine-scrim" data-machine="close" hidden' "$PAGE_SRC" &&
		grep -qF 'id="panel-machine" role="dialog" aria-label="Machine" hidden' "$PAGE_SRC"; then
		pass "and the panel starts folded"
	else
		fail "the machine panel or its backdrop is not hidden when the page loads"
	fi
	expect "cpu bad 97% | plain 84% warn 85% warn 94% bad 95% plain 0% none" \
		"the CPU figure is the cores' busy share, not the load over the cores, amber from 85 and red from 95"
	expect "cpuless false true" "without a busy share the bar claims no CPU figure and still names the load"
	expect "cputitle true" "and with one its title gives both"
	expect "alarm bad busy,wedged,gone,reserved | lane 2 wedged, analyzer lanes 1 wedged, heavy load outside the lanes, 2 of 3 lanes busy, 4 waiting" \
		"a wedged lane in any pool and an alarm outside the lanes lead, in red, before the counts"
	expect "strain ok busy,busy,gone,reserved | 2 of 3 lanes busy, nobody waiting, strain outside the lanes" \
		"a machine under strain with few uncapped builds is not called calm"
	expect "blind ok busy,busy,gone,reserved | 2 of 3 lanes busy, nobody waiting, outside not read" \
		"and one whose health could not be read says so rather than reassuring"
	expect "calm ok busy,busy,gone,reserved | 2 of 3 lanes busy, nobody waiting, calm outside" \
		"a calm machine reads as counts, and a reserved lane is not counted"
	expect "unread ok busy,busy,gone,reserved | 2 of 3 lanes busy, nobody waiting" "an unread process table claims nothing about outside"
	expect 'held ok busy,busy,held,held,reserved,reserved | 2 of 2 lanes busy, nobody waiting | 2 branches waiting to build | <span class="lanes"><b>2 of 2</b> busy</span>' \
		"a lane the board holds counts neither as busy nor as open, and a build waiting in another pool is still a branch waiting"
	expect "agents 2" "and on a board whose lanes the host keeps, the builds agents may run leave out the held lanes"
	expect "open false false true machine" "the summary opens the panel as a drawer in front of the board"
	expect "esc true true" "and Escape folds it again"
fi

section "the machine drawer: one row per branch, and a Stop that asks once"

if have node "the machine drawer cannot be drawn"; then
	draw_drawer() {
		page_js - --search '?fixture=1&hosted=1' 2>&1 <<'JS'
FIXTURE_STATE = STATE = makeFixture(false);
const hosted = HOST_MACHINE = STATE.host_machine;
// A pool whose lane script does not rank by picks.
delete hosted.panels.lanes.data.next;
const draw = () => { renderMachine(); return el("machine").innerHTML; };
const part = (from, to) => draw().split(`<b>${from}</b>`)[1].split(to ? `<b>${to}</b>` : "\0")[0];
const count = (html, re) => (html.match(re) || []).length;
const names = ["rust clippy", "cargo test -p x", "cargo build", "Python -m pytest tests", "gradle assembleDebug", "gradle compile for testDebugUnitTest",
  "gradle tests for testDebugUnitTest", "gradle build", "ios-test unit", "xcodebuild -scheme App build", "make check", "",
  "/w/gradle-fix/bin/cargo test --manifest-path /w/gradle-fix/Cargo.toml", "/w/target/debug/deps/core-1f --ignored", "rust tests"];
console.log("names", names.map(buildName).join(" | "));
const lanes = hosted.panels.lanes.data, all = draw();
console.log("tiles", count(all, /class="mtile /g), all.includes("31 of 32 GB"), all.includes("18.5 GB swapped to disk"), count(all, /<polyline/g));
console.log("lines", all.match(/aria-label="[^"]* over the last [^"]*"/g).join());
const over = (...points) => count(timeLine(points, 10, "CPU"), /<polyline/g);
console.log("gaps", over([0, 5], [10, 5], [20, 5]), over([0, 5], [10, 5], [20, null], [30, 5], [40, 5]), over([0, 5], [10, 5], [200, 5], [210, 5]));
console.log("shares", count(all, /%<\/b>/g), /Python tests/.test(part("Running without a lane")));
// A machine with device pools and no lane pool still has builds waiting for a device.
const { lanes: mainLanes, lanes_extra: otherLanes } = hosted.panels, browsers = hosted.panels.pools.data[0].data, queue = browsers.waiters;
hosted.panels.lanes = hosted.panels.lanes_extra = { present: false };
console.log("devices only", draw().includes("waiting for browsers"), el("machine-chip").textContent);
browsers.waiters = [];
console.log("no queue", draw().includes("Waiting to build"), `[${el("machine-chip").textContent}]`);
browsers.waiters = queue;
Object.assign(hosted.panels, { lanes: mainLanes, lanes_extra: otherLanes });
renderSettings = () => {};
showMachine(true);
el("settings").hidden = true;
setLanes(lanePool("lanes:build lanes"), 2);
console.log("fewer", SETTINGS_FOLD.running.map(s => s.n).join(), el("panel-machine").hidden, el("settings").hidden);
SETTINGS_FOLD = null;
const cards = part("Building now", "Waiting to build");
console.log("now", count(cards, /class="mcard/g), count(cards, /data-mstop="ask"/g), cards.includes("Stuck: nothing in it is working. It waits on sccache, pid 41902."),
  cards.includes("Ended without giving its lane back"), cards.includes("Yours, started from the app"), cards.includes("longer than usual"));
// Two builds of one branch share its row, and the order stays the queue's.
lanes.waiters.push({ ...lanes.waiters[0], pid: 1, label: "cargo clippy", rank: 9 });
const waiting = part("Waiting to build", "Running without a lane");
console.log("grouped", count(waiting, /class="mrow"/g), count(waiting, /class="wb /g), count(waiting, />#409</g), waiting.indexOf("#409") < waiting.indexOf("#405"),
  el("machine-chip").textContent);
console.log("fold", count(waiting, /data-mmore/g), (lanes.waiters.push(...Array.from({ length: 6 }, (_, n) => ({ ...lanes.waiters[1], pid: 50 + n, branch: `b${n}`, worktree: null }))),
  /Show 3 more/.test(draw())), (MACH_ALL = true, /Show fewer/.test(draw())));
MACH_ALL = false;
{
  const box = el("machine"), { contains, querySelector } = box, saved = { setLanes, settingSaving }, asked = [];
  globalThis.CSS = { escape: text => text };
  box.contains = node => !!node;
  // Finds a button in the drawer's markup, as the browser would after a redraw.
  box.querySelector = selector => {
    const wanted = [...selector.matchAll(/\[([^\]]*)\]/g)].map(m => " " + m[1]);
    const tag = box.innerHTML.match(/<button[^>]*>/g).find(t => wanted.every(w => t.includes(w)));
    const attributes = [...(tag || "").matchAll(/([\w-]+)="([^"]*)"/g)].map(([, name, value]) => ({ name, value }));
    const get = name => attributes.find(a => a.name === name)?.value ?? null;
    return tag ? { tagName: "BUTTON", attributes, getAttribute: get,
      dataset: Object.fromEntries(attributes.filter(a => a.name.startsWith("data-")).map(a => [a.name.slice(5), a.value])),
      closest(sel) { return attributes.some(a => sel === `[${a.name}]`) ? this : null; },
      focus() { document.activeElement = this; } } : null;
  };
  const click = document.listeners.click.find(fn => String(fn).includes("[data-mlanes]"));
  // The attribute `name` of what has the focus once the button was drawn again, or "lost".
  const after = (selector, name, act) => {
    const node = document.activeElement = box.querySelector(selector);
    act(node);
    return document.activeElement === node ? "lost" : document.activeElement.getAttribute(name);
  };
  const press = node => click({ target: node });
  let saving = false;
  settingSaving = () => saving;
  setLanes = (pool, value) => { asked.push(value); saving = true; };
  draw();
  const fewer = '[data-mlanes="-1"]';
  console.log("step focus", after(fewer, "data-mlanes", press), box.querySelector(fewer).getAttribute("aria-disabled"), asked.length);
  press(box.querySelector(fewer));
  console.log("step saving", asked.length);
  console.log("more focus", after('[data-mmore="1"]', "data-mmore", press), MACH_ALL);
  console.log("bump focus", after(`[data-prio="${lanes.waiters[1].pid}"]`, "data-to", () => { lanes.waiters[1].priority = "high"; draw(); }));
  MACH_ALL = false;
  ({ setLanes, settingSaving } = saved);
  Object.assign(box, { contains, querySelector });
  document.activeElement = null;
}
// Another repo's branch of the same name is not this repo's pull request.
lanes.slots[1].worktree = "/src/shop/.claude/worktrees/search";
console.log("other repo", part("Building now", "Waiting to build").includes("#412"), draw().includes("search (shop)"));
const ran = root => workOfProcess({ pid: 1, worktree: "search-pagination", command: `cargo test --manifest-path ${root}/.claude/worktrees/search-pagination/Cargo.toml` });
console.log("other process", ran("/Users/dev/repo").pr.number, ran("/src/shop").pr, ran("/src/shop").title);
Object.assign(lanes.slots[2], { pid: null, malformed: "the lane file could not be read" });
console.log("unreadable", draw().includes("Lane 3 is taken"), draw().includes("the lane file could not be read"));

const key = [...MACH_STOPS.keys()][0], sent = [], said = [];
toast = (text, undo, bad) => said.push(`${bad ? "bad " : ""}${text}`);
stopOne = async request => {
  sent.push(JSON.stringify(request));
  return sent.length > 1 ? { ok: true, message: "stopped the tests in lane 1" } : { ok: false, message: "the build in lane 1 has already ended" };
};
(async () => {
  await machineStop("ask", key);
  let html = draw();
  console.log("ask", sent.length, count(html, /data-mstop="go"/g), html.includes("Stop it? Whoever started it is told and can run it again."));
  await machineStop("keep", key);
  console.log("keep", sent.length, count(draw(), /data-mstop="go"/g));
  await machineStop("ask", key);
  const going = machineStop("go", key);
  console.log("going", draw().includes("Stopping…"));
  await going;
  console.log("refused", said.at(-1), draw().includes("Stopping…"));
  await machineStop("go", key);
  console.log("sent", sent.at(-1).replace(/"since":[\d.]+/, '"since":<since>'), "|", said.at(-1));
  const loner = [...MACH_STOPS.values()].flat().find(r => !r.pool);
  console.log("loner", Object.keys(loner).join());
  delete hosted.stop;
  console.log("old host", /data-mstop/.test(draw()), /31 of 32 GB/.test(draw()));
  HOST_MACHINE = null;
  const alone = draw();
  console.log("no host", /data-mstop/.test(alone), / GB<\/strong>/.test(alone), /What is using the CPU/.test(alone), /class="mtile /.test(alone), /data-prio/.test(alone));
})();
JS
	}
	OUT=$(draw_drawer)
	expect "names Rust lint | Rust tests | Rust build | Python tests | Android build | Android build | Android tests | Gradle build | iOS tests | Xcode build | Make check | Build | Rust tests | Rust tests | Rust tests" \
		"a build is named by what it does, never by a folder in its path, and a label no rule knows is kept"
	expect "tiles 2 true true 2" "CPU and memory each have their number and their line"
	expect 'lines aria-label="CPU over the last 10m",aria-label="Memory swapped to disk over the last 10m"' "and each line is named for what it plots"
	expect "gaps 1 2 2" "a missing reading and a machine that slept each break the line"
	expect "shares 4 true" "the CPU is split four ways, and a Python test run without a lane is named"
	expect "devices only true 1 branch waiting to build" "without a lane pool, a build waiting for a device is still listed and counted"
	expect "no queue false []" "and with nobody waiting there is no list"
	expect "fewer 2 true false" "lowering the lane count past a running build closes the drawer, which would cover the question in Settings"
	expect "now 6 4 true true true true" "a stuck lane, one its build left, your own build and a slow one are each told apart, and only live builds have a Stop"
	expect "grouped 6 7 1 true 6 branches waiting to build" "two builds of one branch share a row, in the queue's order"
	expect "fold 0 true true" "a long queue folds"
	expect "step focus -1 true 1" "a lane step keeps the keyboard focus while its pick is saved"
	expect "step saving 1" "and a press meanwhile sends nothing"
	expect "more focus 1 true" "unfolding the queue keeps the focus on its button"
	expect "bump focus normal" "and so does a build that was moved, whose button now moves it back"
	expect "other repo false true" "another repo's build is named with its repo, never as this repo's pull request"
	expect "other process 412 null search-pagination" "nor is a process in another repo's worktree of the same name"
	expect "unreadable true true" "a lane whose holder is unreadable is shown as taken"
	expect "ask 0 1 true" "Stop asks first and sends nothing"
	expect "keep 0 0" "Keep closes the question"
	expect "going true" "the row says it is stopping"
	expect "refused bad The build in lane 1 has already ended false" "a refusal is shown, and the Stop comes back"
	expect 'sent {"pool":"build lanes","lane":1,"pid":38104,"since":<since>} | Stopped the tests in lane 1' "a stop names the pool, the lane, its holder and since when"
	expect "loner pid,started,command" "and one without a lane by its pid, start and command"
	expect "old host false true" "a host that cannot stop a build gets no Stop"
	expect "no host false false false true true" "without a host there is no Stop, no memory and no split, and the queue can still be reordered"
	grep -qE '^\.mwork \.num \{ flex: none;' "$PKG/web/board.css" &&
		pass "a pull request's number never gives way to a long title" || fail ".mwork .num can shrink"
fi

section "the machine drawer: what builds next, picked by hand"

if have node "the lists cannot be drawn"; then
	draw_next() {
		page_js - --search '?fixture=1&hosted=1' 2>&1 <<'JS'
FIXTURE_STATE = STATE = makeFixture(false);
const hosted = HOST_MACHINE = STATE.host_machine, lanes = hosted.panels.lanes.data;
const draw = () => { renderMachine(); return el("machine").innerHTML; };
const count = (html, re) => (html.match(re) || []).length;
const lists = () => {
  const [, picked, rest] = draw().split(/<b>(?:Next, picked by you|Then automatically)<\/b>/);
  return [picked, rest.split("<b>Running without a lane</b>")[0]];
};
const short = trees => trees.map(t => t.split("/").pop()).join();
const tree = name => lanes.waiters.find(w => (w.worktree || "").endsWith(name)).worktree;
const said = [];
let undo = null;
toast = (text, again, bad) => { said.push(`${bad ? "bad " : ""}${text}`); undo = again; };

let [picked, rest] = lists();
console.log("lists", picked.indexOf("#405") < picked.indexOf("#415"), picked.includes("building now"), count(picked, /data-next="drop"/g),
  rest.includes("#405"), count(rest, /data-next="add"/g), count(rest, /older script/g), /data-prio/.test(draw()));
console.log("note", rest.includes("One build here runs an older copy of the lane script"), rest.includes("ahead of the rest"));
lanes.waiters[0].priority = "trunk-red";
console.log("trunk", count(lists()[1], /data-next="add"/g), lists()[1].includes("repairs the trunk, goes first"));
lanes.waiters[0].priority = "high";
lanes.waiters[1].picks = false;
console.log("old pick", count(lists()[0], /older script/g));
lanes.waiters[1].picks = true;

(async () => {
  const settled = () => new Promise(done => setTimeout(done, 5));
  pickNext(tree("sidebar-width"), 0);
  console.log("at once", short(nextPool().next));
  await settled();
  console.log("first", short(lanes.next), "|", said.at(-1));
  undo();
  await settled();
  console.log("undo", short(lanes.next), "|", said.at(-1));
  pickNext(tree("sidebar-width"), Infinity);
  await settled();
  console.log("last", short(lanes.next), "|", said.at(-1));
  const calls = said.length;
  pickNext(tree("sidebar-width"), 2);
  await settled();
  console.log("same place", said.length === calls);
  pickNext(tree("sidebar-width"), null);
  await settled();
  console.log("back", short(lanes.next), "|", said.at(-1));

  // Where a drop lands, and that the panel holds still meanwhile.
  const row = (name, half) => ({ dataset: { tree: lanes.next.find(t => t.endsWith(name)) },
    getBoundingClientRect: () => ({ top: 0, height: 40 }), y: half === "below" ? 30 : 10 });
  const over = (zone, onto) => nextDrop({ clientY: onto ? onto.y : 0, target: { closest: q => (q === "[data-zone]" ? { dataset: { zone } } : onto || null) } });
  const at = drop => drop && `${drop.to} ${drop.mark}`;
  NEXT_DRAG = tree("sidebar-width");
  const still = el("machine").innerHTML;
  lanes.waiters[0].arrival -= 5000;
  console.log("still", draw() === still);
  console.log("drops", [at(over("picked", row("settings-page", "above"))), at(over("picked", row("settings-page", "below"))),
    at(over("picked", row("invoice-export-pt2", "below"))), at(over("picked")), at(over("rest"))].join(", "));
  NEXT_DRAG = lanes.next[0];
  console.log("own", at(over("picked", row("settings-page", "above"))), at(over("picked", row("invoice-export-pt2", "above"))), at(over("rest")));
  NEXT_DRAG = null;

  // The requests go out one after the other, and a refusal puts the list back.
  const sent = [];
  let refuse = false;
  fixtureNext = async picks => {
    sent.push(short(picks));
    await new Promise(done => setTimeout(done, sent.length === 1 ? 20 : 1));
    if (refuse) return { ok: false, message: "the lane script does not let its queue be ordered" };
    lanes.next = picks;
    return { ok: true };
  };
  const told = said.length;
  pickNext(lanes.next[0], 1);
  pickNext(tree("sidebar-width"), 0);
  await new Promise(done => setTimeout(done, 60));
  console.log("sent", sent.join(" | "), "|", said.length - told, short(nextPool().next));
  refuse = true;
  pickNext(tree("sidebar-width"), null);
  await new Promise(done => setTimeout(done, 20));
  console.log("refused", short(nextPool().next), "|", said.at(-1));
  lanes.next = [];
  console.log("empty", lists()[0].includes("Nothing picked. Drag a branch here or press Next."));
  for (const list of [lanes.waiters, hosted.panels.lanes_extra.data[0].data.waiters, hosted.panels.pools.data.flatMap(p => p.data.waiters)]) list.length = 0;
  hosted.panels.pools.data.forEach(p => { p.data.waiters = []; });
  console.log("idle", draw().includes("Nobody is waiting."), draw().includes("picked by you"));
})();
JS
	}
	OUT=$(draw_next)
	expect "lists true true 2 false 1 1 false" \
		"the picks come first in their order, one with nothing waiting says so, and the rest can be picked unless an older script waits"
	expect "note true true" "builds that do not read the order are counted in a note"
	expect "trunk 0 true" "a build that repairs the trunk goes before every pick, so it offers none"
	expect "old pick 1" "a pick whose builds do not read the order says so"
	expect "at once sidebar-width,settings-page,invoice-export-pt2" "a change shows before the host has answered"
	expect "first sidebar-width,settings-page,invoice-export-pt2 | #409 builds next" "a branch can be put first"
	expect "undo settings-page,invoice-export-pt2 | Put back as it was" "and the change undone"
	expect "last settings-page,invoice-export-pt2,sidebar-width | #409 is number 3 to build next" "Next adds a branch after the picks"
	expect "same place true" "a move to its own place asks for nothing"
	expect "back settings-page,invoice-export-pt2 | #409 is back to automatic" "and a pick can be dropped"
	expect "still true" "the panel is not redrawn under a drag"
	expect "drops 0 above, 1 below, 2 below, 2 into, " "a drop lands beside the row it is over, or after the picks"
	expect "own null 0 above null into" "a pick dropped on itself does nothing, and one dropped below goes back to automatic"
	expect "sent invoice-export-pt2,settings-page | sidebar-width,invoice-export-pt2,settings-page | 1 sidebar-width,invoice-export-pt2,settings-page" \
		"quick moves are sent in order, and only the last one is announced"
	expect "refused sidebar-width,invoice-export-pt2,settings-page | bad The lane script does not let its queue be ordered" "a refusal puts the list back"
	expect "empty true" "with nothing picked the list says how to pick"
	expect "idle true false" "and with nobody waiting there is no list to order"
fi

section "the full config supplies the machine panel"

# The full config supplies the reserved lanes, IDE builds and process
# patterns that were once built in.
OUT=$(py '
from pullman import lanes
from pullman.providers.processes import classify, interactive_builds, matches, parse_ps
full = config.load(str(fixtures / "full-board.toml"), cwd=work / "repo")
pool = full.pools_of("slots")[0]
print("agents", lanes.agent_cap(pool.total, pool.reserve), lanes.agent_cap(4, pool.reserve))
p = full.processes
rows = parse_ps("""  PID  PPID  %CPU     ELAPSED      TIME    RSS COMMAND
    1     0   0.1 40-02:00:00   0:10.00  12000 /sbin/launchd
 3000     1  60.7 01-04:00:00  90:00.00 900000 /Applications/Android Studio.app/Contents/MacOS/studio
 3100  3000 480.0    04:22.00  30:00.00 800000 /opt/jdk/bin/java -cp x.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14
 5000     1   0.0 01-00:00:00   1:00.00  50000 /Applications/Xcode.app/Contents/MacOS/Xcode
 5100  5000 210.0    03:00.00  10:00.00 600000 /Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService
 7000     1 150.0    03:00.00  10:00.00 600000 tippecanoe -o out.mbtiles in.geojson
""")
found = interactive_builds(rows, classify(rows, p, {}), p)
print("apps", sorted((b.kind, b.label) for b in found))
print("tippecanoe", matches("tippecanoe -o out.mbtiles", "tippecanoe", p.patterns), matches("tippecanoe -o x", "tippecanoe", config.DEFAULT_PATTERNS))
print("gradle", p.gradle_markers)
')
expect "agents 4 2" "the build lanes hold two back for interactive builds, as the constant did"
expect "apps [('Android Studio', 'Android Studio is running Gradle work'), ('Xcode', 'Xcode build')]" \
	"a Studio build and an Xcode build are the user's, labelled by the config's IDE rules"
expect "tippecanoe tippecanoe None" "tippecanoe is watched, from the config's own patterns rather than the defaults"
expect "gradle ('gradle', 'android-build')" "and the android-build recipe still marks a Gradle lane"

section "a board with no gate words no gate"

if have node "the queue cannot be drawn"; then
	draw_queue() {
		page_js - --search "$1" 2>&1 <<'JS'
STATE = makeFixture(false);
renderQueueColumns();
const cards = el("b-ready").innerHTML + el("b-active").innerHTML + el("b-stale").innerHTML;
const gates = [...cards.matchAll(/data-step="gate"[\s\S]*?<\/svg><span>([^<]*)</g)].map(m => m[1]);
console.log("cards", [...new Set(gates)].sort().join(",") || "none", cards.includes("behind"));
console.log("header", el("mq-why").hidden, /gate artifact/.test(el("mq-caveat").textContent));
PRVIEW = 412;
renderPRView();
console.log("prview", JSON.stringify(el("pv-state").textContent || ""));
JS
	}
	OUT=$(draw_queue '?fixture=1')
	expect "cards not run,passed,skipped,stale true" "with a gate, each card has a Gate step worded with its verdict"
	expect 'header false true' "and the note behind the info button speaks of the gate"
	OUT=$(draw_queue '?fixture=1&features=github')
	expect "cards none true" "without one, a card has no Gate step and still says how far behind it is"
	expect 'header false false' "and without one the note never mentions a gate"
fi

section "a card names its author only when several people have pull requests open"

if have node "the queue cannot be drawn"; then
	OUT=$(page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = makeFixture(false);
const cards = () => el("b-ready").innerHTML + el("b-active").innerHTML + el("b-stale").innerHTML;
const named = who => cards().includes(`title="Opened by ${who}">· ${who}</span>`);
renderQueueColumns();
console.log("many", named("alice"), named("bob"), named("dev"));
const first = STATE.pulls[0];
STATE.pulls = STATE.pulls.map(p => Object.assign({}, p, { author: p === first ? "<b>x</b>" : "dev" }));
renderQueueColumns();
console.log("escaped", named("&lt;b&gt;x&lt;/b&gt;"), cards().includes("<b>x</b>"));
STATE.pulls = STATE.pulls.map(p => Object.assign({}, p, { author: "alice" }));
renderQueueColumns();
console.log("one", /Opened by/.test(cards()));
STATE.pulls = STATE.pulls.map(p => p.number === first.number ? Object.assign({}, p, { author: "bob", state: "MERGED" }) : p);
renderQueueColumns();
console.log("merged", /Opened by/.test(cards()));
STATE.pulls[1] = Object.assign({}, STATE.pulls[1], { author: "" });
renderQueueColumns();
console.log("blank", /Opened by/.test(cards()));
JS
)
	expect "many true true true" "with several authors, every card says whose it is"
	expect "escaped true false" "and the login is escaped"
	expect "one false" "with one author, no card repeats the same login"
	expect "merged false" "a merged pull request is not an author with one open"
	expect "blank false" "and a pull request with no login names nobody"
fi

section "the demo opens without a board"

if have node "the demo cannot be opened"; then
	demo() {
		page_js - --search "$1" 2>&1 <<'JS'
FIXTURE_STATE = FIXTURE ? makeFixture(SCENARIO === "calm") : null;
console.log(FIXTURE ? "demo" : "board", SCENARIO);
if (HOSTED) readBoards().then(() => console.log("repos", HOST_BOARDS.length > 1, pauseTargets().includes("rocket")));
if (FIXTURE) (async () => {
  await loadPulls(1);
  await loadPullCounts();
  await loadIssues(true);
  await loadClosedIssues(true);
  console.log("pulls", PULLS.state, PULLS.rows.length > 0, PULL_SIDE.state);
  console.log("issues", ISSUES.error, ISSUES.rows.length > 0, ISSUES_CLOSED.state, ISSUES_CLOSED.error, ISSUES_CLOSED.rows.length > 0);
  const pr = FIXTURE_STATE.pulls.find(p => p.number === 412);
  await refreshPRFiles(pr);
  await refreshCommits(pr);
  await refreshConversation("412", pr);
  console.log("pull 412", PR_FILES.files.length > 0, (PR_COMMITS.commits || []).length > 0, PR_CONV.get("412").data.timeline.length > 0);
  if (!HOSTED) return;
  await readBoards();
  STATE = FIXTURE_STATE;
  takeRepoNeeds();
  const others = HOST_BOARDS.filter(b => b.running && b.name !== "rocket").map(b => b.name);
  console.log("others", others.length > 0, others.every(name => REPO_READS.has(name)), others.every(name => (REPO_NEEDS.get(name) || [0]).length === 0));
})();
JS
	}
	OUT=$(demo 'file:///clone/pullman/web/index.html')
	expect "demo busy" "a page opened from disk is the demo, also when the browser got the address without its query"
	OUT=$(demo '')
	expect "board busy" "a served page asks its board"
	OUT=$(demo '?fixture=1&hosted=1&scenario=calm')
	expect "repos true true" "the quiet demo has the same repos on the bar as the busy one"
	expect "pulls done true done" "and lists pull requests with their counts"
	expect "issues null true done null true" "and lists open and closed issues"
	expect "pull 412 true true true" "and opens a pull request with its files, commits and conversation"
	expect "others true true true" "and reads every other running repo, where nothing needs you"
fi

finish
