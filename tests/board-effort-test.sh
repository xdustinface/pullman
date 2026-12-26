#!/usr/bin/env bash
# Effort levels: which ones each model takes, how a pick reaches a session's launch, the board
# default, and when Claude is asked for its levels.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$HARNESS
$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

HARNESS='
import contextlib, io, json, os, pathlib, subprocess, tempfile
import pullman.actions.claude as launching
from pullman import accounts, agents, config, conversations, efforts, sessions, settings, snapshot, state, todos, workflow
from pullman.actions import accounts as moving, claude_levels, titles, work
from pullman.actions.common import ActionError
from pullman.actions.preferences import settings_action
from pullman.config import ClaudeConfig, CodexConfig

sessions.adopt("rocket")
home = pathlib.Path(tempfile.mkdtemp())
state.adopt(home / "state")
agents.CODEX_HOME = home / ".codex"
agents.CODEX_HOME.mkdir()
(agents.CODEX_HOME / "models_cache.json").write_text(json.dumps({"models": [
    {"slug": "gpt-6-luna", "visibility": "list", "supported_reasoning_levels": [{"effort": "low"}, {"effort": "ultra"}, {"effort": "x; rm"}]},
    {"slug": "gpt-6-terra", "visibility": "list", "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}]},
    {"slug": "gpt-6-plain", "visibility": "list"},
]}))
launching.adopt(ClaudeConfig(command="claude"), (), CodexConfig(command="codex"))
agents.adopt("python3", "python3")
CLAUDE = {"": ["low", "high", "max"], "opus": ["low", "high", "max"], "claude-opus-5-5": ["low", "high", "max"], "haiku": []}
efforts.remember_claude(["claude", 1], CLAUDE)
tree = home / "tree"
tree.mkdir()

def same(got, want, what):
    if got != want:
        raise SystemExit(what + ": " + repr(got))

def refused(payload):
    try:
        settings_action(payload)
    except ActionError:
        return True
    return False
'

section "the levels a model takes"

probe "each model has the levels its agent lists, and one the shell could not carry is left out" '
same(efforts.offered(), {"": CLAUDE[""], "opus": CLAUDE["opus"], "claude-opus-5-5": CLAUDE["opus"], "haiku": [], agents.NEON: [],
    "codex": ["low", "ultra"], "codex:gpt-6-luna": ["low", "ultra"], "codex:gpt-6-terra": ["low", "high"], "codex:gpt-6-plain": []}, "offered")
for value, model, want in ((" HIGH ", "opus", "high"), ("max", None, "max"), ("ultra", "opus", None), ("high", "haiku", None),
        ("ultra", "codex", "ultra"), ("high", "codex:gpt-6-luna", None), ("low; rm", "opus", None), (None, "opus", None)):
    same(efforts.clean(value, model), want, repr((value, model)))
print("ok")'

probe "each model names the level it runs at by itself, and none while its agent names none it takes" '
efforts.remember_claude(["claude", 1], CLAUDE, {"": "high", "opus": "max", "claude-opus-5-5": "ultra", "haiku": "low", "gone": "low"})
catalog = agents.CODEX_HOME / "models_cache.json"
held = json.loads(catalog.read_text())
for model, level in zip(held["models"], ("ultra", "low", "low")):
    model["default_reasoning_level"] = level
catalog.write_text(json.dumps(held))
claude = {"": "high", "opus": "max"}
same(efforts.defaults(), claude | {"codex": "ultra", "codex:gpt-6-luna": "ultra", "codex:gpt-6-terra": "low"}, "each model its own")
(agents.CODEX_HOME / "config.toml").write_text("model = \"gpt-6-terra\"\nmodel_reasoning_effort = \"high\"\n")
agents.forget()
same(efforts.defaults(), claude | {"codex": "high", "codex:gpt-6-terra": "high"}, "the level in the Codex config")
same(efforts.claude_source(), ["claude", 1], "an answer with default levels")
repo = home / "repo"
repo.mkdir()
subprocess.run(["git", "-C", str(repo), "init", "-q"], check=True)
(repo / ".pullman.toml").write_text("name = \"rocket\"\n")
board = snapshot.Board(config.load(str(repo / ".pullman.toml")))
sent = board.snapshot(blocking=True)["settings"]["effort_defaults"]
board.close()
same([sent, sent.get("opus")], [efforts.defaults(), "max"], "the snapshot sends them")
# The board adopted its own commands, and this machine need not have a `codex`.
agents.adopt("python3", "python3")
named = efforts.defaults()
level = lambda: [launching._chosen_effort(None, model) for model in (None, "codex", "opus", "codex:gpt-6-terra")]
same(level(), ["high", "high", "max", "high"], "a project without a config of its own")
deeply_nested = "[" * 100000 + "]" * 100000
for path, text, lost in ((".claude/settings.json", "{\"model\": \"haiku\"}", ""), (".claude/settings.local.json", "{\"model\": \"haiku\"}", ""),
        (".claude/settings.json", "{\"env\": {\"ANTHROPIC_MODEL\": \"haiku\"}}", ""), (".claude/settings.local.json", "{\"env\": {\"ANTHROPIC_MODEL\": \"haiku\"}}", ""),
        (".claude/settings.json", "{\"env\": []}", None),
        (".codex/config.toml", "model = \"gpt-6-luna\"\n", "codex"), (".codex/config.toml", "model_reasoning_effort = \"low\"\n", None),
        (".codex/config.toml", "\"model\" = \"gpt-6-luna\"\nx = " + deeply_nested, "codex"), (".codex/config.toml", "x = " + deeply_nested, None),
        (".codex/config.toml", "#" * (agents.CONFIG_MAX + 1), "codex"), (".claude/settings.json", deeply_nested, None),
        (".claude/settings.json", "not json", None), (".claude/settings.json", "[]", None)):
    own = repo / path
    own.parent.mkdir(exist_ok=True)
    own.write_text(text)
    same(efforts.defaults(), {name: value for name, value in named.items() if name != lost}, path + " with " + text[:60])
    same(level(), [None if lost == "" else "high", None if lost == "codex" else "high", "max", "high"], "launched with " + text[:60])
    own.unlink()
for path in (".claude/settings.json", ".claude/settings.local.json"):
    own = repo / path
    for what, write in (("a level", lambda: own.write_text("{\"env\": {\"CLAUDE_CODE_EFFORT_LEVEL\": \"low\"}}")),
            ("too many bytes", lambda: own.write_text("{}" + " " * agents.CONFIG_MAX)), ("a link to a device", lambda: own.symlink_to("/dev/zero"))):
        write()
        same(efforts.defaults(), {name: value for name, value in named.items() if name not in claude}, what + " in " + path)
        same(level(), [None, "high", None, "high"], "launched with " + what + " in " + path)
        own.unlink()
own = agents.CODEX_HOME / "config.toml"
kept = own.read_text()
picking = ["-p deep", "--profile deep", "--profile=deep", "-m gpt-6-luna", "--model gpt-6-luna", "--model=gpt-6-luna",
    *(form + pick for form in ("-c ", "-c", "-c=", "--config ", "--config=") for pick in ("profile=deep", "model=gpt-6-luna", "model_reasoning_effort=low"))]
for text, command in (("profile = \"deep\"\n" + kept, "python3"), *((kept, "python3 " + words) for words in picking)):
    own.write_text(text)
    agents.adopt("python3", command)
    same([efforts.defaults(), launching._chosen_effort(None, "codex")], [claude, None], "a Codex pick with " + repr((text, command)))
own.write_text(kept)
for command in ("python3 -c model_provider=local --config=model_reasoning_summary=none", "python3"):
    agents.adopt("python3", command)
    same(efforts.defaults(), named, "without a pick in " + command)
answered = todos.state_dir() / efforts.CLAUDE_FILE
answered.write_text(json.dumps({k: v for k, v in json.loads(answered.read_text()).items() if k != "defaults"}))
same([efforts.claude_source(), efforts.offered()["opus"]], [None, CLAUDE["opus"]], "an answer kept without them is asked for again")
answered.write_text(json.dumps({**json.loads(answered.read_text()), "defaults": None}))
same(efforts.defaults().get("opus"), None, "a damaged answer")
print("ok")'

probe "the Codex default takes the levels of the model its own config names, none when that is not listed, and no Codex offers none" '
(agents.CODEX_HOME / "config.toml").write_text("model = \"gpt-6-terra\"\n")
same(efforts.offered()["codex"], ["low", "high"], "with a model of its own")
(agents.CODEX_HOME / "config.toml").write_text("model = \"openai/gpt-oss-120b\"\n")
agents.forget()
settings.set_effort("low")
same([efforts.listed("codex"), "model_reasoning_effort" in launching._codex_launch("codex")], [None, False], "with a model the catalog does not list")
(agents.CODEX_HOME / "config.toml").unlink()
(agents.CODEX_HOME / "models_cache.json").write_text(json.dumps({"models": [
    {"slug": slug, "visibility": shown, "priority": priority, "supported_reasoning_levels": [{"effort": level}]}
    for slug, shown, priority, level in (("gpt-6-odd", "list", "1", "max"), ("gpt-6-astra", "list", 6, "low"),
        ("gpt-6.1-terra", "list", 4, "high"), ("gpt-reserve", "hide", 2, "ultra"))]}))
agents.forget()
same([agents.codex_default_model(), efforts.listed("codex"), [model for model, _ in agents.codex_models()]],
    ["gpt-6.1-terra", ["high"], ["codex:gpt-6.1-terra", "codex:gpt-6-astra", "codex:gpt-6-odd"]], "the lowest priority comes first")
agents.adopt("python3", "no-such-codex-here")
same([name for name in efforts.offered() if name.startswith("codex")], [], "without Codex")
print("ok")'

probe "Claude is asked again after an update, a change of its settings or command, after a try that failed and once its answer is a day old" '
installed = home / "claude"
installed.write_text("#!/bin/sh\n")
installed.chmod(0o755)
agents.adopt(str(installed), "python3")
asked, fail, own = [], [], {"opus": "low"}
def answer(command, **_):
    asked.append(command)
    if fail:
        raise claude_levels.AgentError("no answer")
    return {"opus": ["low"]}, own
claude_levels.list_efforts = answer
same([claude_levels.refresh(), claude_levels.refresh(), len(asked)], [True, True, 1], "one version")
same([efforts.offered()["opus"], efforts.defaults()["opus"]], [["low"], "low"], "kept")
if asked[0][-4:] != [str(installed), "--safe-mode", "--setting-sources", "user"]:
    raise SystemExit("asked " + repr(asked[0]))
os.utime(installed, (1, 1))
fail.append(True)
with contextlib.redirect_stderr(io.StringIO()) as said:
    same([claude_levels.refresh(), efforts.offered()["opus"]], [False, ["low"]], "a failed try")
same(said.getvalue().count("levels are unknown"), 1, "a failed try said " + said.getvalue())
fail.clear()
same([claude_levels.refresh(), len(asked)], [True, 3], "the next try")
wrapper = home / "wrapper"
wrapper.write_text("#!/bin/sh\nexec claude\n")
wrapper.chmod(0o755)
os.environ["PATH"] = str(home) + ":" + os.environ["PATH"]
agents.adopt(str(wrapper), "python3")
same([claude_levels.refresh(), claude_levels.refresh(), len(asked)], [True, True, 4], "a wrapper")
os.utime(installed, (2, 2))
same([claude_levels.refresh(), len(asked)], [True, 5], "an update behind a wrapper")
answered = todos.state_dir() / efforts.CLAUDE_FILE
held = json.loads(answered.read_text())
answered.write_text(json.dumps({**held, "asked": held["asked"] - efforts.ASK_AGAIN_SECONDS}))
same([claude_levels.refresh(), claude_levels.refresh(), len(asked)], [True, True, 6], "an answer a day old")
os.utime(installed, (3, 3))
listed = agents.accounts_root() / "accounts.json"
added = listed.read_text()
listed.write_text(json.dumps({"accounts": [], "in_use": {}}))
with contextlib.redirect_stderr(io.StringIO()) as said:
    same([claude_levels.refresh(), len(asked)], [True, 6], "no Claude account")
same(said.getvalue(), "", "no Claude account said")
listed.write_text(added)
same([claude_levels.refresh(), len(asked)], [True, 7], "the first Claude account")
(accounts.in_use(agents.CLAUDE).account.home / "settings.json").write_text("{}")
same([claude_levels.refresh(), claude_levels.refresh(), len(asked)], [True, True, 8], "new settings")
agents.adopt(str(installed) + " --effort low", "python3")
same([claude_levels.refresh(), claude_levels.refresh(), len(asked)], [True, True, 9], "an option added to the command")
agents.adopt(str(installed) + " --effort max", "python3")
same([claude_levels.refresh(), len(asked)], [True, 10], "an option changed in the command")
agents.adopt("no-such-claude-here", "python3")
same([claude_levels.refresh(), len(asked)], [True, 10], "no Claude")
agents.adopt(str(installed), "python3")
(todos.state_dir() / efforts.CLAUDE_FILE).unlink()
own = None
with contextlib.redirect_stderr(io.StringIO()) as said:
    same([claude_levels.refresh(), efforts.offered()["opus"], efforts.defaults().get("opus")], [False, ["low"], None], "no default levels")
same(said.getvalue().count("default effort levels are unknown"), 1, "no default levels said " + said.getvalue())
own = {"opus": "low"}
same([claude_levels.refresh(), efforts.defaults()["opus"], len(asked)], [True, "low", 12], "asked again for the default levels")
held = json.loads(answered.read_text())
answered.write_text(json.dumps({**held, "asked": held["asked"] - efforts.ASK_AGAIN_SECONDS}))
own = None
with contextlib.redirect_stderr(io.StringIO()):
    same([claude_levels.refresh(), efforts.defaults().get("opus"), len(asked)], [False, "low", 13], "the default levels kept from the same Claude")
    same([claude_levels.refresh(), efforts.defaults().get("opus"), len(asked)], [False, "low", 14], "still asked for the default levels")
    os.utime(installed, (4, 4))
    same([claude_levels.refresh(), efforts.defaults().get("opus"), len(asked)], [False, None, 15], "no default levels from another Claude")
print("ok")'

section "a launch"

probe "a new session starts at the level of its card, else the board default, and only at one its model takes" '
claude = lambda model, effort: launching._claude_launch("main", model, effort=effort).split("claude ", 1)[1]
codex = lambda model, effort: launching._codex_launch(model, effort=effort)
same(["--effort" in claude("opus", None), "model_reasoning_effort" in codex("codex", None)], [False, False], "nothing picked")
settings.set_effort("high")
for line, want in ((claude("opus", "max"), "--model opus --effort max"), (claude("opus", "ultra"), "--model opus --effort high"),
        (claude(None, None), "--effort high"), (codex("codex:gpt-6-terra", None), "-m gpt-6-terra -c model_reasoning_effort=high"),
        (codex("codex:gpt-6-luna", "ultra"), "-m gpt-6-luna -c model_reasoning_effort=ultra")):
    if want not in line:
        raise SystemExit(line + " lacks " + want)
for line in (claude("haiku", "high"), codex("codex:gpt-6-luna", None), codex("codex:gpt-6-plain", "high")):
    if "--effort" in line or "reasoning_effort" in line:
        raise SystemExit("a model was started at a level it does not take: " + line)
same("reasoning_effort" in launching._codex_launch(resume="x"), False, "a resumed thread keeps its own")
picks = lambda *args: launching._codex_picks(*args, True)
same([picks("codex:gpt-6-luna", level) for level in (None, "low", "high", "")], [("codex:gpt-6-luna", level) for level in (None, "low", "", "")],
    "a resumed thread takes a level its model has, and goes back to the default for another")
same([picks("codex:gpt-6-sol", level)[1] for level in (None, "max", "", "x; rm")], [None, "max", "", ""],
    "a resumed thread on a model the catalog does not list keeps its level")
for model in ("codex:openai/gpt-oss-120b", "codex:Meta-Llama-3.1-70B"):
    same([picks(model, level) for level in (None, "low", "high", "")], [(None, None)] * 4,
        "a resumed thread on a model the board cannot name keeps its own model and level")
    line = launching._codex_launch(model, resume="x", effort="high")
    if " -m " in line or "model_reasoning_effort" in line:
        raise SystemExit("a resumed thread was moved off a model the board cannot name: " + line)
line = launching._codex_launch("codex:gpt-6-sol", resume="x", effort="max")
if "-m gpt-6-sol -c model_reasoning_effort=max" not in line:
    raise SystemExit("a resumed thread lost its level: " + line)
same([claude("claude-opus-4-8", level).partition("--effort ")[2] for level in ("max", None, "x; rm")], ["max", "", ""], "a Claude model that is not listed")
settings.set_effort(None)
defaults = {"": "low", "opus": "max", "claude-opus-5-5": "x; rm", "haiku": "low"}
efforts.remember_claude(["claude", 1], CLAUDE, defaults)
(agents.CODEX_HOME / "config.toml").write_text("model_reasoning_effort = \"high\"\n")
agents.forget()
sent = lambda line: (line.partition("--effort ")[2] or line.partition("model_reasoning_effort=")[2]).split(" ")[0]
same([sent(line) for line in (claude("opus", None), claude(None, None), claude("opus", "low"), codex("codex:gpt-6-terra", None), codex("codex:gpt-6-terra", "low"))],
    ["max", "low", "low", "high", "low"], "with nothing set the level the picker names is sent, and a pick still wins")
same([sent(line) for line in (claude("claude-opus-5-5", None), claude("haiku", None), claude("opus", efforts.OWN), codex("codex:gpt-6-luna", None))],
    [""] * 4, "a default the model does not take, or a pick of the agent default, sends none")
same([picks("codex:gpt-6-terra", level)[1] for level in (None, "")], [None, ""], "a resumed thread is not sent the default")
transcript = launching._conversation_path(tree, "cid-7")
transcript.parent.mkdir(parents=True)
transcript.write_text("{}")
workflow.set_claude_id("7", "main", "cid-7")
class Started:
    def launch(self, *args, **kwargs): return kwargs
def views(effort, resume):
    launch = launching.Launch("7", "main", agents.CLAUDE, tree, "cid-7", resume, "opus", effort)
    return [sent(launching._terminal_line(launch)), launching.launch_driver(Started(), launch)["effort"] or ""]
moved = lambda effort: sent(moving.move_command(sessions.Session("rocket-pr-7", "7", "main", 1.0), tree, tree, "opus", effort)[0])
same([views(None, False), views(None, True), moved(None)], [["max"] * 2, [""] * 2, ""], "only a new Claude conversation is sent the model default")
same([views("low", True), moved("low")], [["low"] * 2, "low"], "a resumed Claude conversation keeps its level")
settings.set_effort("high")
same([views(None, True), moved(None)], [["high"] * 2, "high"], "a resumed Claude conversation with no level takes the board default")
same(sent(claude("opus", None)), "high", "the board default wins over the model default")
same(picks("codex:gpt-6-terra", efforts.OWN)[1], "", "a resumed thread put back on the agent default takes no board default")
settings.set_effort(None)
efforts.remember_claude(["claude", 1], CLAUDE)
agents.forget()
flags = lambda text: [flag in " " + text for flag in (" -m ", "reasoning_effort")]
unnamed = "model = \"x; rm\"\n"
for config, want in (("", "-m gpt-6-luna"), ("model = \"gpt-6-terra\"\n", "-m gpt-6-terra"),
        ("model = \"openai/gpt-oss-120b\"\n", "-m openai/gpt-oss-120b"),
        (unnamed + "model_reasoning_effort = \"high\"\n", "-c model_reasoning_effort=high"),
        (unnamed + "model_reasoning_effort = \"x; rm\"\n", ""), (unnamed, "")):
    (agents.CODEX_HOME / "config.toml").write_text(config)
    line = launching._codex_launch("codex", resume="x", effort="")
    if want not in line or flags(line) != flags(want):
        raise SystemExit("the default level is not asked for with " + repr(config) + ": " + line)
same(" -m " in launching._codex_launch(resume="x"), False, "a resumed thread keeps its own model")
(agents.CODEX_HOME / "models_cache.json").write_text("not json")
agents.forget()
same([efforts.listed("codex"), picks("codex:gpt-6-luna", "max")[1]], [None, "max"], "an unreadable catalog")
print("ok")'

section "the board default"

probe "Settings takes a level any model has, and a default model that lacks it puts it back to the default" '
same(refused({"effort": "huge"}), True, "a level no model has")
settings_action({"effort": "ultra"})
same(settings.effort(), "ultra", "a level only another model has")
if "high" not in settings_action({"effort": "high"}).message or settings.effort() != "high":
    raise SystemExit("not stored")
settings_action({"model": "opus"})
same(settings.effort(), "high", "a model that takes it")
said = settings_action({"model": "haiku"}).message
if settings.effort() is not None or "no high effort" not in said:
    raise SystemExit("kept " + repr(settings.effort()) + " and said " + said)
same([refused({"model": "opus", "effort": "huge"}), settings.model()], [True, "haiku"], "a model with a level no model has")
for model, level in (("opus", "high"), ("haiku", "max")):
    settings_action({"model": model, "effort": level})
    same([settings.model(), settings.effort()], [model, level], "a model and a level put back together")
settings_action({"model": "opus", "effort": ""})
same([settings.model(), settings.effort()], ["opus", None], "a model put back with no level")
settings_action({"model": "codex:gpt-6-luna"})
settings_action({"effort": "ultra"})
settings_action({"effort": ""})
same(settings.effort(), None, "cleared")
settings.set_effort("high")
(todos.state_dir() / efforts.CLAUDE_FILE).unlink()
said = settings_action({"model": "opus"}).message
same([settings.effort(), "no high effort" in said], ["high", False], "a model whose levels are not known yet")
print("ok")'

section "cards"

probe "a card keeps the level its model takes through an edit and the list of deleted cards" '
titles.request = lambda item: None
card = work.todo_action(tree, {"action": "add", "prompt": "Fix it", "model": "opus", "effort": "max"})
item = todos.load()[0]
same((item["model"], item["effort"]), ("opus", "max"), "added")
edit = lambda **more: work.todo_action(tree, {"action": "edit", "id": item["id"], "prompt": "Fix it", **more}) and todos.load()[0].get("effort")
same(edit(model="haiku", effort="max"), None, "moved to a model without levels")
same(edit(model="antigravity:neon", effort="high"), None, "moved to Gemini, whose agent lists no levels")
same([edit(model="codex:gpt-6-sol", effort=level) for level in ("max", "x; rm")], ["max", None], "edited while its model is not listed")
same(edit(model="codex:gpt-6-plain", effort="max"), None, "edited once its model is listed without levels")
same(edit(model="codex:gpt-6-luna", effort="ultra"), "ultra", "moved to Codex")
todos.remove(item["id"])
same([t["effort"] for t in todos.recently_removed()], ["ultra"], "deleted")
print("ok")'

probe "a card names the level of the last reply, of either agent" '
said = {"type": "assistant", "effort": "max", "message": {"model": "claude-opus-5-5", "content": [{"type": "text", "text": "Done"}]}}
turn = {"type": "turn_context", "payload": {"model": "gpt-6-luna", "effort": "ultra"}}
same([(conversations.entry_model(e), conversations.entry_effort(e)) for e in (said, turn, {"type": "assistant", "message": {"model": "x"}})],
    [("claude-opus-5-5", "max"), ("gpt-6-luna", "ultra"), ("x", None)], "read")
print("ok")'

probe "personal defaults, local overrides, resets and provider limits" '
def pick(scope, **values):
    settings_action({"personal": values, "scope": scope})

pick("all", palette="lagoon", reading_size=16.5, job_main="codex", job_coordinator="haiku")
pick("repo", palette="pullman", job_merge="opus", job_work="sonnet", labels="github")
same((settings.palette(),settings.job_model("merge"),settings.job_model("converge")), ("pullman","opus","codex"), "overrides")
same(launching.next_agent("12","merge",None), "claude", "specialised agent")
same(launching.next_agent("12","main",None), "codex", "PR agent")
same(launching.next_agent("12","main","opus"), "claude", "explicit model")
settings.set_model("opus")
workflow.set_codex_launch("12", "main", 0.0, tree, "x")
waiting = launching.plan_launch("12", "main", tree, False)
same((waiting.agent, waiting.model, waiting.resume), (agents.CODEX, "codex", False), "a Codex launch that wrote no conversation")
transcript = launching._conversation_path(tree, "cid-13")
transcript.parent.mkdir(parents=True)
workflow.set_claude_id("13", "main", "cid-13")
said = json.dumps({"type": "assistant", "message": {"model": "claude-opus-5-5"}})
for job, text, card, want in (("haiku", "{}", None, "haiku"), ("haiku", "{}", "sonnet", "sonnet"),
        ("haiku", "{}", "codex", "haiku"), ("haiku", "{}", agents.NEON, "haiku"),
        ("haiku", said, None, "claude-opus-5-5"), ("codex", "{}", None, "opus")):
    pick("repo", job_main=job)
    transcript.write_text(text)
    resumed = launching.plan_launch("13", "main", tree, False, model=card)
    same((resumed.agent, resumed.resume, launching._claude_model(resumed.model)), (agents.CLAUDE, True, want), "a resumed Claude conversation")
    same(resumed.model == "codex", False, "a resumed Claude conversation shown on Codex")
pick("repo", job_main=None, job_titles="haiku")
button = launching.plan_launch("14", "titles", tree, False)
same((settings.job_model("titles"), launching._claude_model(button.model)), ("haiku", "opus"), "a button named like a background job")
pick("repo", job_titles=None)
settings.set_model(None)
for bad in ({"job_coordinator":"codex"},{"job_merge":agents.NEON},{"job_review":"opus"},{"job_work":"$(bad)"},{"ui_size":14.1},{"labels":"red"},{"prompts":"off"}):
    try:
        pick("repo", **bad)
    except ActionError:
        continue
    raise AssertionError(bad)
for job in ("work", "converge"):
    pick("repo", **{f"job_{job}": agents.NEON})
    same(settings.job_model(job), agents.NEON, "Neon for " + job)
pick("repo", job_work="sonnet", job_converge=None)
pick("repo",palette=None,job_merge=None)
same((settings.palette(),settings.job_model("merge")),("lagoon","codex"),"reset")
state.adopt(home / "other")
same((settings.palette(),settings.preference("reading_size"),settings.job_model("work")),("lagoon",16.5,None),"other repo")
pick("all", palette=None, reading_size=None, job_main=None, job_coordinator=None)
print("ok")'

finish
