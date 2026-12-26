#!/usr/bin/env bash
# Codex sessions: which agent a model names, the models offered, the launch and resume
# lines, and how a Codex launch learns its conversation id.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$HARNESS
$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

# Fakes Codex's store under a throwaway home. The agent commands print the words they
# were handed, so a launch line can be run and read back.
HARNESS='
import json, pathlib, subprocess, tempfile, time, uuid
import pullman.actions.claude
from pullman import actions, agents, conversations, sessions, settings, state, workflow
from pullman.config import ClaudeConfig, CodexConfig

sessions.adopt("rocket")
home = pathlib.Path(tempfile.mkdtemp())
state.adopt(home / "state")
agents.CODEX_HOME = home / ".codex"
PRINT = "python3 -c \"import json, sys; print(json.dumps(sys.argv[1:]))\""
actions.claude.adopt(ClaudeConfig(command=PRINT + " claude"), (), CodexConfig(command=PRINT + " codex"))
tree = home / "tree"
tree.mkdir()

def run(line, where=tree):
    out = subprocess.run(["bash", "-c", line], capture_output=True, text=True, cwd=where).stdout
    return json.loads(out)

def rollout(cwd, prompt, started=None, thread=None, more=()):
    """Writes a Codex conversation started in `cwd` on `prompt`, then `more` records, returning its stored id."""
    thread = thread or str(uuid.uuid4())
    started = time.time() if started is None else started
    day = agents._sessions_dir() / time.strftime("%Y/%m/%d", time.localtime(started))
    day.mkdir(parents=True, exist_ok=True)
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S", time.gmtime(started))
    lines = [
        {"type": "session_meta", "payload": {"id": thread, "cwd": str(cwd), "timestamp": stamp + ".000Z"}},
        {"type": "response_item", "payload": {"type": "message", "role": "user",
            "content": [{"type": "input_text", "text": "<environment_context>x</environment_context>"}]}},
        {"type": "response_item", "payload": {"type": "message", "role": "user",
            "content": [{"type": "input_text", "text": prompt}]}},
        *more,
    ]
    path = day / ("rollout-" + stamp.replace(chr(58), "-") + "-" + thread + ".jsonl")
    path.write_text("".join(json.dumps(line) + "\n" for line in lines))
    return agents.CODEX_PREFIX + thread

def live(pr, kind):
    return sessions.Session(sessions.session_name(pr, kind), pr, kind, 0.0)

def granted(pr, kind="main", *own):
    """Returns the words that let the Codex sandbox write to the session folder and the `own` ones."""
    folder = (home / "state").resolve() / "artifacts" / sessions.session_name(pr, kind)
    return ["-c", "sandbox_workspace_write.writable_roots=" + json.dumps([*own, str(folder)])]

def briefed(pr, kind="main"):
    """Returns the words a new Codex thread of pull request `pr` gets its folder and its brief as."""
    return [*granted(pr, kind), "-c", "developer_instructions=" + actions.claude._brief(kind, pr).read_text().rstrip("\n")]
'

section "a model names its agent"

probe "Codex values pass the allow-list in full, and nothing else does" '
for good in ("codex", "codex:gpt-6-luna", "codex:gpt-5.6-terra", "opus", "claude-opus-5-5"):
    if settings.clean_model(good) != good:
        raise SystemExit("refused " + good)
for bad in ("codex:", "codex:GPT 6", "codex:x;rm -rf ~", "codex:$(id)", "gpt-6-luna", "codex-luna"):
    if settings.clean_model(bad) is not None:
        raise SystemExit("accepted " + repr(bad))
if (agents.of_model("codex"), agents.of_model("codex:gpt-6-luna"), agents.of_model("opus")) != ("codex", "codex", "claude"):
    raise SystemExit("a model names the wrong agent")
if agents.codex_model("codex") is not None or agents.codex_model("codex:gpt-6-luna") != "gpt-6-luna":
    raise SystemExit("the model passed to Codex is wrong")
print("ok")'

probe "the pickers always offer Claude, and Codex with its catalog only when installed" '
(agents.CODEX_HOME).mkdir()
(agents.CODEX_HOME / "models_cache.json").write_text(json.dumps({"models": [
    {"slug": "gpt-6-luna", "display_name": "GPT-6-Luna", "visibility": "list"},
    {"slug": "gpt-reserve", "display_name": "Hidden", "visibility": "hide"},
    {"slug": "bad slug; rm", "display_name": "Bad", "visibility": "list"},
]}))
def offered(claude, codex):
    agents.adopt(claude, codex)
    return [c["id"] for c in settings.model_choices()], settings.default_label()
if agents.codex_label("gpt-6-luna", "Luna") != "gpt-6-luna":
    raise SystemExit("lost the version behind a short Codex name")
both = offered("python3", "python3")
if both != (list(settings.MODELS) + ["codex", "codex:gpt-6-luna"], "Claude default"):
    raise SystemExit("with both installed: " + repr(both))
named = {c["id"]: (c["agent"], c["label"]) for c in settings.model_choices()}
want = {"opus": ("claude", "Opus"), "codex": ("codex", "Codex default"), "codex:gpt-6-luna": ("codex", "GPT-6-Luna")}
if {m: named[m] for m in want} != want or settings.model_label("codex:gpt-6-luna") != "GPT-6-Luna":
    raise SystemExit("a model lost its agent or its catalog name: " + repr(named))
only = offered("no-such-claude-here", "python3")
if only != both or agents.of_model(None) != "claude":
    raise SystemExit("a missed Claude moved the board to Codex: " + repr(only))
neither = offered("no-such-claude-here", "no-such-codex-here")
if neither != (list(settings.MODELS), "Claude default"):
    raise SystemExit("with neither found, the board stopped offering Claude: " + repr(neither))
bin_dir = home / "bin"
bin_dir.mkdir()
shipped = bin_dir / "shipped.json"
shipped.write_text(json.dumps({"models": [{"slug": "gpt-6-luna"}, {"slug": "gpt-reserve"}, {"slug": "gpt-5-old"}]}))
def fake_cli(name, asked_for_shipped=":"):
    """A Codex 0.162.0 that runs `asked_for_shipped` when asked for the catalog it ships."""
    cli = bin_dir / name
    cli.write_text("#!/bin/sh\nif [ \"$*\" = \"debug models --bundled\" ]; then " + asked_for_shipped + "; fi\n"
        "echo codex-cli 0.162.0\n")
    cli.chmod(0o755)
    return str(cli)
knows, fails, junk = (fake_cli("knows", "cat " + str(shipped) + "; exit 0"),
    fake_cli("fails", "cat " + str(shipped) + "; exit 2"), fake_cli("junk"))
def catalog_from(client, cli):
    (agents.CODEX_HOME / "models_cache.json").write_text(json.dumps({"client_version": client, "models": [
        {"slug": "gpt-6-luna", "display_name": "GPT-6-Luna", "visibility": "list"},
        {"slug": "gpt-7-nova", "display_name": "GPT-7-Nova", "visibility": "list"},
        {"slug": "gpt-reserve", "display_name": "Hidden", "visibility": "hide"}]}))
    return offered("python3", cli)[0][len(settings.MODELS):]
if catalog_from("0.174.0", knows) != ["codex", "codex:gpt-6-luna"]:
    raise SystemExit("a catalog a newer Codex wrote should offer the models the installed CLI ships: "
        + repr(catalog_from("0.174.0", knows)))
for cli in (fails, junk):
    if catalog_from("0.174.0", cli) != ["codex"]:
        raise SystemExit("a catalog a newer Codex wrote offered models the installed CLI may not run: " + cli)
for client in ("0.162.0", "0.150.1"):
    if catalog_from(client, junk) != ["codex", "codex:gpt-6-luna", "codex:gpt-7-nova"]:
        raise SystemExit("a catalog the installed CLI can run was cut: " + client)
(agents.CODEX_HOME / "models_cache.json").write_text("not json")
agents.adopt("python3", "python3")
if [c["id"] for c in settings.model_choices()][-1] != "codex":
    raise SystemExit("an unreadable catalog should still offer the Codex default")
print("ok")'

probe "a skill call is written the way each agent calls skills, and a plain prompt is left alone" '
cases = [
    ("/converge 12", "codex", "$converge 12"), ("$converge 12", "claude", "/converge 12"),
    ("/check 7", "claude", "/check 7"), ("fix the build", "codex", "fix the build"),
    ("/", "codex", "/"), ("/ spaced", "codex", "/ spaced"), ("$5 tip", "codex", "$5 tip"),
    ("/acme:check\n7", "codex", "$acme:check\n7"), ("/Users/me/drops/1-a/shot.png look", "codex", "/Users/me/drops/1-a/shot.png look"),
    ("/var/log/run.log", "codex", "/var/log/run.log"), ("$HOME/run.log", "claude", "$HOME/run.log"),
]
for text, agent, want in cases:
    if agents.skill_call(text, agent) != want:
        raise SystemExit(repr(text) + " for " + agent + " became " + repr(agents.skill_call(text, agent)))
print("ok")'

section "launching and resuming Codex"

probe "a Codex model starts Codex on the prompt once, with its model and the board identity, and records the launch" '
settings.set_model("codex:gpt-6-luna")
line, where = actions.claude._claude_command("7", "main", tree, False, prompt="$check 7")
if where != tree or run(line) != ["codex", "--no-alt-screen", "--no-daemon", "-m", "gpt-6-luna", *briefed("7"), "--", "$check 7"]:
    raise SystemExit("launched " + repr(run(line)))
if "PULLMAN_BOARD=rocket" not in line or "PULLMAN_STATE_DIR=" not in line:
    raise SystemExit("the board identity is missing: " + line[:100])
if run(line) != ["codex", "--no-alt-screen", "--no-daemon", "-m", "gpt-6-luna", *briefed("7")]:
    raise SystemExit("a replay from the shell history sent the first prompt again")
launch = workflow.codex_launch("7", "main")
if not launch or launch["cwd"] != str(tree) or launch["probe"] != "$check 7":
    raise SystemExit("the launch was not recorded: " + repr(launch))
if actions.claude.session_agent("7", "main") != "codex":
    raise SystemExit("the session is not known to run Codex")
settings.set_model("codex")
bare, _ = actions.claude._claude_command("8", "main", tree, False)
if run(bare) != ["codex", "--no-alt-screen", "--no-daemon", *briefed("8")]:
    raise SystemExit("the Codex default passed flags: " + repr(run(bare)))
print("ok")'

probe "prompts off starts Codex without approvals, and the board sessions stay on Claude" '
settings.set_model("codex")
settings.set_prompts("off")
line, _ = actions.claude._claude_command("7", "main", tree, True)
if run(line) != ["codex", "--no-alt-screen", "--no-daemon", "--dangerously-bypass-approvals-and-sandbox", *briefed("7")]:
    raise SystemExit("prompts off: " + repr(run(line)))
settings.set_model("codex:gpt-6-luna")
ask, _ = actions.claude._claude_command(sessions.ASK_ID, sessions.ASK_KIND, tree, True)
got = run(ask)
if got[0] != "claude" or any(word.startswith("codex") for word in got):
    raise SystemExit("the chat session ran " + repr(got))
print("ok")'

probe "the poll finds a launch its conversation, and the next open resumes it in Codex whatever is picked" '
settings.set_model("codex")
line, _ = actions.claude._claude_command("7", "main", tree, False, prompt="ship it")
if conversations.follow([live("7", "main")]):
    raise SystemExit("an id was claimed before Codex wrote one")
other = home / "elsewhere"
other.mkdir()
rollout(other, "ship it")
rollout(tree, "ship it", started=time.time() - 3600)
cid = rollout(tree, "ship it")
moved = conversations.follow([live("7", "main")])
if moved != {"rocket-pr-7": cid} or workflow.claude_id("7", "main") != cid:
    raise SystemExit("followed " + repr(moved))
if workflow.codex_launch("7", "main") is not None:
    raise SystemExit("the launch still waits after its id was found")
settings.set_model("opus")
line, where = actions.claude._claude_command("7", "main", home, False)
if where != tree or run(line, where) != ["codex", "resume", "--no-alt-screen", "--no-daemon", *granted("7"), cid.split(":")[1]]:
    raise SystemExit("resumed " + repr(run(line, where)) + " in " + str(where))
import pullman.actions.accounts
moved, _ = actions.accounts.move_command(live("7", "main"), tree, tree, None)
if run(moved) != ["codex", "resume", "--no-alt-screen", "--no-daemon", *granted("7"), cid.split(":")[1]]:
    raise SystemExit("an account switch resumed " + repr(run(moved)))
# The launch line replaces the folders the user already lets Codex write to, so it names them too.
own = agents.CODEX_HOME / "config.toml"
own.parent.mkdir(parents=True, exist_ok=True)
own.write_text("[sandbox_workspace_write]\nwritable_roots = [\"/srv/my cache\", \"near\"]\n")
line, _ = actions.claude._claude_command("7", "main", tree, False)
many = ["/srv/a long folder name/" + str(n) * 40 for n in range(30)]
own.write_text("[sandbox_workspace_write]\nwritable_roots = " + json.dumps(many) + "\n")
crowded, _ = actions.claude._claude_command("8", "converge", tree, True, model="codex")
own.unlink()
from pullman import accounts, backends
backends.ZmxBackend()._check_typed_length(crowded)
if run(crowded)[3:5] != granted("8", "converge", *many):
    raise SystemExit("a long list of folders was not passed on: " + repr(run(crowded)))
# An added account can hold a config of its own instead of the link to the shared one.
account = accounts.current("codex").home
private = account / "config.toml"
private.unlink(missing_ok=True)
private.write_text("[sandbox_workspace_write]\nwritable_roots = [\"/srv/its own\"]\n")
own.write_text("[sandbox_workspace_write]\nwritable_roots = [\"/srv/shared\"]\n")
separate, _ = actions.claude._claude_command("9", "main", tree, True, model="codex")
own.unlink()
private.unlink()
if run(separate)[3:5] != granted("9", "main", "/srv/its own"):
    raise SystemExit("the config of the account was not used: " + repr(run(separate)))
# Codex would use the list of a project or system config, and one on the line would replace it.
nested = home / "project" / "sub"
nested.mkdir(parents=True)
(nested.parent / ".git").mkdir()
agents.CODEX_SYSTEM = home / "system"
for folder in (home / ".codex", nested.parent / ".codex", nested / ".codex", agents.CODEX_SYSTEM):
    folder.mkdir(exist_ok=True)
    listed = folder / "config.toml"
    listed.write_text("[sandbox_workspace_write]\nwritable_roots = [\"/srv/theirs\"]\n")
    other_config, _ = actions.claude._claude_command("10", "main", nested, True, model="codex")
    listed.unlink()
    # A folder above the git root is no part of the project.
    if ("writable_roots" in other_config) != (folder == home / ".codex"):
        raise SystemExit(f"the folders of {listed} were not left to Codex: {other_config}")
# A config the board refuses to read may hold a list.
deeply_nested = "x = " + "[" * 100000 + "]" * 100000
refused = {
    "endless": lambda path: path.symlink_to("/dev/zero"),
    "oversized": lambda path: path.write_text("#" * (agents.CONFIG_MAX + 1)),
    "deeply nested": lambda path: path.write_text(deeply_nested),
}
for folder in (nested / ".codex", account, agents.CODEX_SYSTEM):
    for what, write in refused.items():
        if what == "deeply nested" and folder == nested / ".codex":
            continue
        listed = folder / "config.toml"
        listed.unlink(missing_ok=True)
        write(listed)
        unread, _ = actions.claude._claude_command("10", "main", nested, True, model="codex")
        listed.unlink()
        if "writable_roots" in unread:
            raise SystemExit(f"the {what} config in {folder} was taken for one without folders: {unread}")
# A pull request can bring any project config, so the board searches its text and never parses it.
parsed = []
loads = agents.tomllib.loads
agents.tomllib.loads = lambda text: parsed.append(text) or loads(text)
listed = nested / ".codex" / "config.toml"
for what, text in (("deeply nested", deeply_nested), ("long key", ".".join(["a"] * 3000) + " = 1")):
    listed.write_text(text)
    unparsed, _ = actions.claude._claude_command("10", "main", nested, True, model="codex")
    listed.unlink()
    if text in parsed:
        raise SystemExit(f"the {what} project config was parsed")
    if run(unparsed)[3:5] != granted("10", "main"):
        raise SystemExit(f"the {what} project config kept the folder from the session: {unparsed}")
agents.tomllib.loads = loads
# A list or a profile that the `command` picks would lose to the one on the line.
for words, given in (
    ("-c sandbox_workspace_write.writable_roots=[]", False),
    ("--profile work", False),
    ("-p work", False),
    ("-c profile=work", False),
    ("-m gpt-6-luna", True),
    ("-c sandbox_workspace_write.network_access=true", True),
):
    actions.claude.adopt(ClaudeConfig(command=PRINT + " claude"), (), CodexConfig(command=PRINT + " codex " + words))
    picked, _ = actions.claude._claude_command("10", "main", nested, True, model="codex")
    if (granted("10", "main")[1] in run(picked)) != given:
        raise SystemExit(f"a command with {words} got the wrong folders: {picked}")
actions.claude.adopt(ClaudeConfig(command=PRINT + " claude"), (), CodexConfig(command=PRINT + " codex"))
if run(line)[4:6] != granted("7", "main", "/srv/my cache", str(account / "near")):
    raise SystemExit("the folders in the Codex config were dropped: " + repr(run(line)))
if actions.claude.conversation_age("7", "main", tree) is None or not actions.claude.conversation_exists(cid):
    raise SystemExit("the Codex conversation is not seen as resumable")
print("ok")'

probe "two launches in one directory each claim the conversation holding their own prompt" '
settings.set_model("codex")
actions.claude._claude_command("a1b2c3d4e5f6", "work", tree, False, prompt="first task")
actions.claude._claude_command("f6e5d4c3b2a1", "work", tree, False, prompt="second task")
second = rollout(tree, "second task")
first = rollout(tree, "first task", started=time.time() + 1)
conversations.follow([live("a1b2c3d4e5f6", "work"), live("f6e5d4c3b2a1", "work")])
got = (workflow.claude_id("a1b2c3d4e5f6", "work"), workflow.claude_id("f6e5d4c3b2a1", "work"))
if got != (first, second):
    raise SystemExit("swapped: " + repr(got))
print("ok")'

probe "a launch with no prompt never takes a conversation a parked session already holds" '
settings.set_model("codex")
actions.claude._claude_command("b0b0b0b0b0b0", "work", tree, False)
time.sleep(0.01)
actions.claude._claude_command("a0a0a0a0a0a0", "work", tree, False, prompt="task a")
held = rollout(tree, "task a")
conversations.follow([live("a0a0a0a0a0a0", "work")])
if workflow.claude_id("a0a0a0a0a0a0", "work") != held:
    raise SystemExit("the prompted launch did not learn its id")
line, _ = actions.claude._claude_command("b0b0b0b0b0b0", "work", tree, False)
if workflow.claude_id("b0b0b0b0b0b0", "work") == held or run(line) != ["codex", "--no-alt-screen", "--no-daemon", *briefed("b0b0b0b0b0b0", "work")]:
    raise SystemExit("took the parked session conversation: " + repr(run(line)))
print("ok")'

probe "an older launch with no prompt never takes the conversation a newer prompted launch started" '
settings.set_model("codex")
actions.claude._claude_command("c0c0c0c0c0c0", "work", tree, False)
time.sleep(0.01)
actions.claude._claude_command("d0d0d0d0d0d0", "work", tree, False, prompt="task d")
held = rollout(tree, "task d")
if actions.claude.resumable_conversation("c0c0c0c0c0c0", "work", tree):
    raise SystemExit("the unprompted launch would resume the prompted launch conversation")
conversations.follow([live("c0c0c0c0c0c0", "work"), live("d0d0d0d0d0d0", "work")])
if workflow.claude_id("d0d0d0d0d0d0", "work") != held:
    raise SystemExit("the prompted launch did not learn its id")
if workflow.claude_id("c0c0c0c0c0c0", "work") or workflow.codex_launch("c0c0c0c0c0c0", "work") is None:
    raise SystemExit("the unprompted launch stopped waiting")
print("ok")'

probe "a rule added to a brief later reaches a resumed Claude session, but only new Codex and Antigravity ones" '
actions.claude.adopt(ClaudeConfig(), (), CodexConfig(), repo=tree)
class Started:
    def launch(self, *args, **kwargs): return kwargs
def brief_sent(agent, fresh, model=None):
    launch = actions.claude._plan_conversation("a7a7a7a7a7a7", "work", tree, fresh, None, model, None, None, None, None)
    if (launch.agent, launch.resume) != (agent, not fresh):
        raise SystemExit("planned " + repr(launch))
    asked = actions.claude.launch_driver(Started(), launch)
    if agent != "claude":
        return asked.get("instructions")
    words = asked["claude"]
    return pathlib.Path(words[words.index("--append-system-prompt-file") + 1]).read_text()
claude_id = str(uuid.uuid4())
transcript = actions.claude._conversation_path(tree, claude_id)
transcript.parent.mkdir(parents=True)
transcript.write_text(json.dumps({"type": "user", "cwd": str(tree)}) + "\n")
held = {"claude": claude_id, "codex": rollout(tree, "a task"), "antigravity": agents.ANTIGRAVITY_PREFIX + str(uuid.uuid4())}
rules = tree / ".pullman" / "rules" / "task.md"
rules.parent.mkdir(parents=True)
rules.write_text("Added later.")
for agent, model in (("claude", "opus"), ("codex", "codex"), ("antigravity", agents.NEON)):
    workflow.set_claude_id("a7a7a7a7a7a7", "work", held[agent])
    if "Added later." not in brief_sent(agent, True, model):
        raise SystemExit("a new conversation misses the rule: " + agent)
    resumed = brief_sent(agent, False)
    if ("Added later." in resumed) if agent == "claude" else (resumed is None):
        continue
    raise SystemExit("resumed " + agent + " with " + repr(resumed))
print("ok")'

probe "a launch still waiting for its id is not resumable once its folder is gone" '
settings.set_model("codex")
gone = tree / "gone"
gone.mkdir()
actions.claude._claude_command("e0e0e0e0e0e0", "work", gone, False, prompt="task e")
held = rollout(gone, "task e")
if not actions.claude.resumable_conversation("e0e0e0e0e0e0", "work", gone):
    raise SystemExit("the waiting launch is not resumable in its folder")
gone.rmdir()
if actions.claude.resumable_conversation("e0e0e0e0e0e0", "work", tree):
    raise SystemExit("resumable without the folder")
line, _ = actions.claude._claude_command("e0e0e0e0e0e0", "work", tree, False)
if agents.codex_id(held) in line:
    raise SystemExit("the launch resumed the conversation after all: " + repr(run(line)))
print("ok")'

probe "a reply after merge resumes the saved agent in an isolated worktree until Remove" '
import contextlib, shutil, threading
from types import SimpleNamespace
from unittest.mock import patch
from pullman import agent_driver, config, server
from pullman.actions import pr_sessions
from pullman.actions.common import ActionError, ActionResult
from pullman.providers.worktrees import WorktreeProvider

def git(cwd, *args):
    return subprocess.check_output(["git", "-C", str(cwd), *args], text=True).strip()

tree = tree.resolve()
git(tree, "init", "-q")
def commit(where, text):
    (where / "tracked").write_text(text)
    git(where, "add", "tracked")
    git(where, "-c", "user.name=test", "-c", "user.email=test@example.org", "commit", "-qm", text)
    return git(where, "rev-parse", "HEAD")
origin = home / "origin"
origin.mkdir()
git(origin, "init", "-q")
merged = commit(origin, "merged")
git(tree, "remote", "add", "origin", str(origin))
main = commit(tree, "other branch")
old = tree / ".claude/worktrees/done"
number = "42"
name = sessions.session_name(number, "converge")
payload = {"session": name, "command": "send", "text": "continue"}
pull = {"number": 42, "state": "MERGED", "branch": "topic", "mergeCommit": {"oid": merged}}
def view(n):
    return {"state": pull["state"], "headRefName": pull["branch"], "headRefOid": pull.get("head_sha"),
        "isCrossRepository": pull.get("fork"), "mergeCommit": pull["mergeCommit"]}
def unreachable(n):
    raise RuntimeError("GitHub cannot be reached")
# The PR was looked up while closed, and `lookup` keeps that answer.
github = SimpleNamespace(view=view, lookup=lambda n: {"state": "CLOSED"}, commits=lambda n: [])
toolbox = config.ActionsConfig(commands={"fix": "/fix", "rebase": "/rebase"})
snapshot = {"pulls": [{"number": 42, "pr_run": {"stop": "needs-input", "at": 1.0}}]}
board = SimpleNamespace(cfg=SimpleNamespace(repo_root=tree, actions=toolbox), snapshot=lambda: snapshot, github=github,
    pull=lambda n: pull, listed_merged=lambda n: False, forget_sessions=lambda: None, drivers=None, cache=SimpleNamespace(expire=lambda key: None))
launched, sent = [], []
drivers = server.drivers.Drivers()
drivers.launched = lambda s: old
drivers.command = lambda s, p: sent.append((s, p["text"]))
server.backends.current = lambda: SimpleNamespace(live=lambda: [], exists=lambda n: False)
pr_sessions.reopen = lambda launch, *args: launched.append(launch)
actions.claude._account_home = lambda agent: home
handler = object.__new__(server.BoardHandler)
handler.server = SimpleNamespace(board=board, drivers=drivers, autosend=SimpleNamespace(cancel=lambda n: None),
    attention=SimpleNamespace(rearm=lambda *args: None))
responses = []
handler._json = lambda status, body: responses.append(body)
handler._reply = lambda *args: None
def resumable():
    handler._review({"pr": [number]})
    return "converge" in responses[-1]["resumable"]
def send():
    handler._agent_command(payload)
def remove():
    handler._dismiss({"pr": number})
    workflow.set_merged_removed(number, False)
class Started(Exception): pass
def folder_of(act):
    # `worktree_holders` gets the folder the session starts in, which is `tree` for a PR without its own.
    with patch.object(pr_sessions, "worktree_holders", side_effect=Started) as holders, \
            contextlib.suppress(Started):
        act()
    where = holders.call_args.args[3]
    return None if where == tree else where
def started_in(**fields):
    return folder_of(lambda: handler._session({"pr": number, "action": "reopen-converge", **fields}))
def restored_in():
    workflow.remember_dismissed(number, "a fix", ["converge"], "topic")
    return folder_of(lambda: handler._restore_pr({"pr": number}))
def reopen_refused():
    try:
        handler._session({"pr": number, "action": "reopen-converge"})
    except ActionError as exc:
        return str(exc)
    raise SystemExit("reopened a conversation without its worktree")
def taken(act):
    try:
        act()
    except ActionError as exc:
        return str(exc)
    raise SystemExit("went on in the worktree of another branch")
def refused():
    before = len(sent), len(launched)
    try:
        send()
    except ActionError as exc:
        assert before == (len(sent), len(launched))
        return str(exc)
    raise SystemExit("sent into an unavailable worktree")
second = home / "second"
second.mkdir()
for agent in ("antigravity", "codex", "claude"):
    if agent == "antigravity":
        # Google keeps the transcript. The session record alone names the folder.
        cid = agents.ANTIGRAVITY_PREFIX + str(uuid.uuid4())
        agent_driver.save_meta(name, {"agent": agent, "conversation": cid, "cwd": str(old)})
        agent_driver.log_path(name).write_text("")
    elif agent == "codex":
        cid = rollout(old, "fix it")
    else:
        cid = str(uuid.uuid4())
        path = actions.claude._conversation_path(old, cid)
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps({"type": "user", "cwd": str(old)}) + "\n")
    workflow.set_claude_id(number, "converge", cid)
    saved = actions.claude.saved_conversation(number, "converge", tree)
    gone = "needs the branch" if agent == "antigravity" else "conversation is gone"
    assert saved and saved.conversation == cid
    assert agent == "antigravity" or saved.cwd == old
    assert resumable()
    assert not old.exists()
    pull["state"] = "CLOSED"
    assert not resumable()
    assert started_in() is None, "a closed PR without its worktree starts normally"
    assert gone in reopen_refused()
    pull["state"] = "OPEN"
    assert not resumable()
    pull["worktree"] = str(second)
    assert resumable() == (agent == "antigravity"), "only Antigravity resumes in another worktree"
    if agent == "antigravity":
        for state, fork in (("OPEN", False), ("CLOSED", False), ("OPEN", True)):
            pull.update(state=state, fork=fork)
            assert restored_in() == second and not old.exists(), "Restore left the current worktree"
        pull.update(state="OPEN", fork=False)
        # One Google no longer has is gone for good, so Restore opens a new main session.
        held = agent_driver.load_meta(name)
        agent_driver.save_meta(name, {**held, "missing": cid})
        with patch.object(pr_sessions, "worktree_holders", side_effect=[[], Started]) as holders, \
                contextlib.suppress(Started):
            handler._restore_pr({"pr": number})
        assert holders.call_args.args[1] == "main" and holders.call_args.args[3] == second
        agent_driver.save_meta(name, held)
    del pull["worktree"]
    assert started_in() is None, "an open PR without its worktree starts normally"
    assert gone in reopen_refused()
    with patch.object(github, "view", unreachable):
        assert started_in() is None, "an open PR starts normally when GitHub cannot be reached"
    why = refused()
    assert "worktree is gone" in why and "merge commit" not in why, why
    assert not old.exists()
    pull["state"] = "MERGED"
    attached = SimpleNamespace(live=lambda: [], exists=lambda n: True, exited=lambda n: False)
    with patch.object(server.backends, "current", lambda: attached):
        assert started_in() is None and not old.exists(), "a running session needs no worktree"
    before = len(sent)
    with patch.object(board, "pull", return_value={"state": "CLOSED"}):
        send()
    assert sent[before:] == [(name, "continue")]
    launch = launched[-1]
    assert launch.resume and (launch.agent, launch.conversation, launch.cwd) == (agent, cid, old)
    assert git(old, "rev-parse", "HEAD") == merged and not git(old, "branch", "--show-current")
    assert git(tree, "rev-parse", "HEAD") == main
    (old / "notes").write_text("mine")
    send()
    remove()
    assert (old / "notes").read_text() == "mine"
    (old / "notes").unlink()
    remove()
    assert not old.exists()
    move = {"session": name, "command": "move", "view": "agent"}
    before = len(launched)
    with patch.object(drivers, "running", return_value=SimpleNamespace(state=lambda: "idle")):
        handler._agent_command(move)
    assert len(launched) == before and not old.exists(), "a move to the same view made a checkout"
    handler._agent_command(move)
    assert (launched[-1].conversation, launched[-1].cwd) == (cid, old)
    assert git(old, "rev-parse", "HEAD") == merged, "a move rebuilds the missing worktree"
    terminal = SimpleNamespace(live=lambda: [], exists=lambda n: True, exited=lambda n: False,
        launched=lambda n: (old, None))
    before = len(launched)
    with patch.object(server.backends, "current", lambda: terminal), \
            patch.object(server.merged_worktrees, "for_reply") as restore:
        handler._agent_command({**move, "force": True})
        restore.assert_not_called()
    assert len(launched) == before + 1 and launched[-1].conversation == cid
    remove()
    assert not old.exists()
# Later conversations of the session replace its record, whichever agent holds them.
first = next(c for c in workflow.superseded_ids(number, "converge") if c.startswith(agents.ANTIGRAVITY_PREFIX))
for later in (agents.ANTIGRAVITY_PREFIX + str(uuid.uuid4()), str(uuid.uuid4())):
    agent_driver.save_meta(name, {"conversation": later, "cwd": str(tree)})
assert started_in(cid=first) == old, "an earlier Antigravity conversation gets its worktree back"
assert git(old, "rev-parse", "HEAD") == merged
remove()
assert not old.exists()
pull["state"] = "OPEN"
old.mkdir()
(old / "notes").write_text("mine")
assert started_in() is None, "an open PR starts normally beside a folder that is no worktree"
send()
assert launched[-1].cwd == old and (old / "notes").read_text() == "mine"
pull["state"] = "MERGED"
assert "no longer a worktree" in refused()
(old / "notes").unlink()
send()
assert git(old, "rev-parse", "HEAD") == merged, "an empty leftover folder is rebuilt"
remove()
assert not old.exists()
git(tree, "worktree", "add", "--quiet", "-b", "elsewhere", str(old), merged)
for state in ("OPEN", "CLOSED"):
    pull["state"] = state
    git(old, "branch", "-m", "elsewhere")
    assert "Another worktree" in reopen_refused() and "Another worktree" in refused()
    assert started_in(cid=first) is None, "Antigravity starts in the current worktree of the PR"
    # Every action that resumes a conversation is refused there, as is asking a Converge question
    # again and moving a session whose terminal ended. Opening the main session starts a new one.
    before = len(launched)
    resuming = [action for action, spec in pr_sessions.SESSION_ACTIONS.items() if not spec["fresh"]]
    assert {"open", "fix", "rebase", "reopen-review", "reopen-converge"} <= set(resuming)
    for action in resuming:
        kind = pr_sessions.SESSION_ACTIONS[action]["kind"]
        workflow.set_claude_id(number, kind, workflow.claude_id(number, "converge"))
        why = taken(lambda: handler._session({"pr": number, "action": action, "resume": True}))
        assert "Another worktree" in why, (action, why)
    assert "Another worktree" in taken(lambda: handler._ask_again({"pr": number}))
    ended = SimpleNamespace(live=lambda: [], exists=lambda n: True, exited=lambda n: True,
        launched=lambda n: (old, None))
    with patch.object(server.backends, "current", lambda: ended):
        assert "Another worktree" in taken(lambda: handler._agent_command({**move, "force": True}))
    assert len(launched) == before and git(old, "branch", "--show-current") == "elsewhere"
    assert started_in(action="open") is None, "opening the main session resumes in the taken folder"
    with patch.object(github, "commits", lambda n: [merged]):
        assert started_in() is started_in(action="rebase") is None, "a worktree moved to a follow-up branch is still the one of the PR"
    git(old, "branch", "-m", "topic")
    assert started_in() == started_in(action="fix") == started_in(action="rebase") == old
pull["state"] = "MERGED"
git(tree, "worktree", "remove", str(old))
git(tree, "branch", "-D", "topic")
send()
shutil.rmtree(old)
send()
assert git(old, "rev-parse", "HEAD") == merged, "a folder deleted by hand is rebuilt"
shutil.rmtree(old)
remove()
assert "warning" not in responses[-1], "Remove says it kept a folder that is gone"
assert str(old) not in git(tree, "worktree", "list"), "Remove leaves a deleted folder registered"
earlier = workflow.claude_id(number, "converge")
workflow.set_claude_id(number, "converge", str(uuid.uuid4()))
assert started_in() is None
assert "not one this session replaced" in taken(lambda: started_in(cid=str(uuid.uuid4())))
assert not old.exists()
assert started_in(cid=earlier) == old, "an earlier conversation gets its worktree back"
assert git(old, "rev-parse", "HEAD") == merged
remove()
workflow.set_claude_id(number, "converge", earlier)
waiting = rollout(old, "not recorded yet")
workflow.set_codex_launch(number, "converge", time.time() - 5, old, "not recorded yet")
send()
assert (launched[-1].conversation, launched[-1].cwd) == (waiting, old)
assert git(old, "rev-parse", "HEAD") == merged
remove()
with server.merged_worktrees._lock_for(old.parent / "elsewhere"):
    replying = threading.Thread(target=send, daemon=True)
    replying.start()
    replying.join(30)
    assert not replying.is_alive(), "a checkout for another PR holds up this reply"
assert git(old, "rev-parse", "HEAD") == merged
remove()
started, both = [], threading.Barrier(2)
for_reply = server.merged_worktrees.for_reply
def restore_together(*args):
    # Replies that restore at the same time meet here. A lone one goes on after the timeout.
    with contextlib.suppress(threading.BrokenBarrierError):
        both.wait(1)
    return for_reply(*args)
before = len(sent)
with patch.object(server.merged_worktrees, "for_reply", restore_together), \
        patch.object(drivers, "running", lambda s: started[-1] if started else None), \
        patch.object(pr_sessions, "reopen", lambda *args: started.append(SimpleNamespace(state=lambda: "idle"))):
    replies = [threading.Thread(target=handler._agent_command, args=({**payload, "text": text},), daemon=True)
        for text in ("first", "second")]
    for reply in replies:
        reply.start()
    for reply in replies:
        reply.join(30)
assert len(started) == 1, "two replies at once reopened the session %d times" % len(started)
assert sorted(sent[before:]) == [(name, "first"), (name, "second")], sent[before:]
remove()
started = []
def restore_then_start(*args):
    where = for_reply(*args)
    pr_sessions.session_action(tree, {"pr": number, "action": "reopen-converge"}, cwd=where, drivers=drivers)
    return where
def launch(*args, **options):
    started.append(SimpleNamespace(state=lambda: "idle"))
with patch.object(server.merged_worktrees, "for_reply", restore_then_start), \
        patch.object(settings, "session_view", lambda: "agent"), \
        patch.object(drivers, "launch", launch), \
        patch.object(drivers, "running", lambda s: started[-1] if started else None):
    assert "started meanwhile" in refused(), "a reply ended a session started during the rebuild"
assert len(started) == 1
remove()
send()
def start(text):
    pr_sessions.session_action(tree, {"pr": number, "action": "reopen-converge", "text": text}, cwd=old, drivers=drivers)
def reply(text):
    # Refused when the start wins after this reply found nothing running.
    with contextlib.suppress(ActionError):
        handler._agent_command({**payload, "text": text})
for rival in (start, reply):
    started, told, both = [], [], threading.Barrier(2)
    def launch_together(*args, **options):
        # Launches that both found nothing running meet here. A lone one goes on after the timeout.
        with contextlib.suppress(threading.BrokenBarrierError):
            both.wait(1)
        started.append(SimpleNamespace(state=lambda: "idle", send=told.append))
    with patch.object(settings, "session_view", lambda: "agent"), \
            patch.object(drivers, "launch", launch_together), \
            patch.object(pr_sessions, "reopen", launch_together), \
            patch.object(drivers, "running", lambda s: started[-1] if started else None):
        starts = [threading.Thread(target=act, args=(text,), daemon=True)
            for act, text in ((start, "first"), (rival, "second"))]
        for thread in starts:
            thread.start()
        for thread in starts:
            thread.join(30)
    assert len(started) == 1, "a start beside a %s launched the session %d times" % (rival.__name__, len(started))
    if rival is start:
        assert told in (["first"], ["second"]), told
remove()
git_run = server.merged_worktrees.run
left = "half"
def interrupted(argv, **options):
    if "checkout" in argv:
        (old / "tracked").write_text(left)
        # A killed git leaves its lock behind.
        (pathlib.Path(git(old, "rev-parse", "--absolute-git-dir")) / "index.lock").touch()
        raise RuntimeError("git timed out")
    out = git_run(argv, **options)
    if "add" in argv:
        git(tree, "worktree", "lock", str(old))
        raise RuntimeError("git timed out")
    return out
with patch.object(server.merged_worktrees, "run", interrupted):
    assert "timed out" in refused()
assert not old.exists(), "a timed out checkout stays behind"
send()
assert git(old, "rev-parse", "HEAD") == merged
remove()
hook = tree / ".git/hooks/post-checkout"
hook.parent.mkdir(exist_ok=True)
hook.write_text("#!/bin/sh\nexit 1\n")
hook.chmod(0o755)
before = len(sent)
send()
assert len(sent) == before + 1, "a failing post-checkout hook keeps the reply unsent"
assert git(old, "rev-parse", "HEAD") == merged
marker = pathlib.Path(git(old, "rev-parse", "--absolute-git-dir")) / "pullman-merged-42"
assert marker.read_text() == merged
hook.unlink()
trees = git(tree, "worktree", "list")
with patch.object(server, "open_in_editor") as editor:
    handler._open_editor({"pr": number})
editor.assert_called_once_with({"path": str(old)})
assert git(tree, "worktree", "list") == trees, "Open in editor made another checkout"
# An open PR restored at its head can move on. Its branch then goes beside that worktree, even
# when both want the same folder name.
git(origin, "switch", "-qc", old.name)
pull.update(branch=old.name, head_sha=commit(origin, "newer head"))
board.worktrees = WorktreeProvider(tree, None, "main")
def edited(state):
    pull["state"] = state
    with patch.object(server, "open_in_editor") as editor:
        handler._open_editor({"pr": number})
    return pathlib.Path(editor.call_args.args[0]["path"])
assert edited("CLOSED") == old and edited("MERGED") == old
# Work done in that worktree is what the editor should show.
(old / "notes").write_text("mine")
assert edited("OPEN") == old
(old / "notes").unlink()
made_here = commit(old, "not pushed yet")
assert edited("OPEN") == old
with patch.object(github, "commits", side_effect=RuntimeError("offline")):
    assert edited("OPEN") == old
with patch.object(board, "github", None):
    assert edited("OPEN") == old
# Once pushed, the commit is part of the PR, so the newer head is what the editor should show.
with patch.object(github, "commits", lambda n: [made_here, pull["head_sha"]]):
    (old / "notes").write_text("mine")
    assert edited("OPEN") == old
    (old / "notes").unlink()
    pushed = edited("OPEN")
assert pushed != old and git(pushed, "rev-parse", "HEAD") == pull["head_sha"]
git(tree, "worktree", "remove", str(pushed))
git(tree, "branch", "-D", old.name)
git(old, "reset", "-q", "--hard", merged)
current = edited("OPEN")
assert current == old.parent / (old.name + "-42") and edited("OPEN") == current
assert git(current, "rev-parse", "HEAD") == pull["head_sha"] and git(current, "branch", "--show-current") == old.name
assert git(old, "rev-parse", "HEAD") == merged, "Open in editor moved the restored worktree"
git(tree, "worktree", "remove", str(current))
git(tree, "branch", "-D", old.name)
# An agent resumed on the open PR works on its current commit, unless that would touch work.
pull["state"] = "OPEN"
at = lambda: git(old, "rev-parse", "HEAD")
(old / "notes").write_text("mine")
assert started_in() == old and at() == merged
(old / "notes").unlink()
with patch.object(server.merged_worktrees, "worktree_holders", return_value=["review"]):
    assert started_in() == old and at() == merged, "the checkout moved under another session"
git(old, "switch", "-qc", "mine")
assert started_in() == old and git(old, "branch", "--show-current") == "mine"
git(old, "switch", "-q", "--detach", merged)
git(tree, "branch", "-D", "mine")
with patch.object(github, "view", unreachable):
    assert "cannot be reached" in refused() and at() == merged
with patch.object(server.merged_worktrees, "run", interrupted):
    assert "timed out" in refused()
for state in ("MERGED", "CLOSED", "OPEN"):
    pull["state"] = state
    assert "was interrupted" in refused() and at() == merged, state
git(old, "checkout", "-q", "--", "tracked")
# One cut off before any file changed leaves nothing to discard.
left = "merged"
with patch.object(server.merged_worktrees, "run", interrupted):
    assert "timed out" in refused() and at() == merged
left = "half"
newer = pull["head_sha"]
send()
assert (launched[-1].cwd, at(), git(old, "branch", "--show-current")) == (old, newer, "")
with patch.object(board, "pull", lambda n: {**pull, "head_sha": merged}):
    send()
assert at() == newer, "an older snapshot moved the checkout back"
(tree / ".git/info/exclude").write_text("local.env\n")
(old / "local.env").write_text("mine")
(origin / "local.env").write_text("theirs")
git(origin, "add", "local.env")
pull["head_sha"] = commit(origin, "tracks local.env")
why = refused()
assert "would be overwritten" in why, why
assert (old / "local.env").read_text() == "mine"
(old / "local.env").unlink()
send()
assert at() == pull["head_sha"]
# Bringing an earlier conversation back must not move the files under a session mid-turn.
def recorded(argv, **options):
    if "fetch" in argv:
        state.append(fetched)
    if "checkout" in argv:
        steps.append("checkout")
    return git_run(argv, **options)
@contextlib.contextmanager
def beside_session(run):
    # The session is in the last state of `state`, and `steps` gets its end. `behind` is one at
    # rest that left a command running.
    agent = SimpleNamespace(agent="claude", state=lambda: "idle" if state[-1] == "behind" else state[-1])
    with patch.object(board, "drivers", drivers), \
            patch.object(drivers, "running", return_value=agent), \
            patch.object(drivers, "runs_background", lambda s: state[-1] == "behind"), \
            patch.object(drivers, "outdated", return_value=False), \
            patch.object(drivers, "end", lambda s, hand_over: steps.append((s, hand_over))), \
            patch.object(server.merged_worktrees, "run", run):
        yield
# Some get a message or start a command during the fetch.
for before, fetched, moved in (("working", "working", False), ("behind", "behind", False), ("idle", "working", False),
                               ("idle", "behind", False), ("idle", "idle", True)):
    # Only a commit the repo does not have yet is fetched.
    pull["head_sha"] = commit(origin, f"{before} then {fetched}")
    state, steps = [before], []
    with beside_session(recorded):
        assert started_in(cid=first) == old
    assert steps == ([(name, True), "checkout"] if moved else []), (before, fetched, steps)
    assert (at() == pull["head_sha"]) == moved, (before, fetched)
held = at()
pull["head_sha"] = commit(origin, "beside an idle session")
state, steps = ["idle"], []
with beside_session(git_run), patch.object(drivers, "end", side_effect=agent_driver.AgentError("it hangs")):
    assert "it hangs" in taken(lambda: started_in(cid=first)) and at() == held
with beside_session(interrupted):
    assert "timed out" in taken(lambda: started_in(cid=first))
assert steps == [(name, True)], "an idle session kept running on a half-updated worktree"
assert "was interrupted" in refused() and at() == held
git(old, "checkout", "-q", "--", "tracked")
send()
assert at() == pull["head_sha"]
# The card of a closed PR disappears once its sessions rest, and its checkout goes with it.
from pullman import merged_cards
board.kept_merged = lambda n: False
def rested():
    host = SimpleNamespace(board=board, drivers=drivers, merged_checked_at=0.0)
    sess = sessions.Session(name=name, pr=number, kind="converge", touched=0.0)
    with patch.object(merged_cards, "_at_rest", return_value=True), \
            patch.object(merged_cards.account_moves, "process_table", return_value=[]), \
            patch.object(merged_cards, "dismiss_sessions", return_value=[name]), \
            contextlib.redirect_stdout(None):
        merged_cards.end_finished(host, server.backends.current(), [sess], {}, {}, {number: {"state": "CLOSED"}}, {})
        for thread in threading.enumerate():
            if thread.name == "board-merged-cleanup":
                thread.join(30)
pull["state"] = "CLOSED"
(old / "notes").write_text("mine")
rested()
assert (old / "notes").read_text() == "mine", "the cleanup removed a worktree with work in it"
(old / "notes").unlink()
rested()
assert not old.exists(), "a closed PR left its checkout behind"
assert restored_in() == old and at() == pull["head_sha"]
rested()
assert not old.exists()
# The branch name of a removed fork can match the one checked out here, which is not its own.
with patch.dict(pull, fork=True, branch=git(tree, "branch", "--show-current")):
    remove()
    with patch.object(board, "pull", lambda n: None), contextlib.suppress(Started), \
            patch.object(server.merged_worktrees, "for_reply", side_effect=Started) as restore:
        handler._restore_pr({"pr": number})
assert restore.call_args.kwargs["current"] is None, "a fork took the main checkout for its own"
pull["state"] = "MERGED"
send()
del board.worktrees, pull["head_sha"]
pull.update(branch="topic", state="MERGED")
# Opening the main session starts anew when its folder cannot be used again. A message
# written under the shown conversation is refused instead.
def opened(**fields):
    result = ActionResult(ok=True, exit_code=0, message="open on #42", command=[name])
    def starting(root, payload, restore=None, **options):
        if not payload.get("new"):
            restore("main", cid=payload.get("cid"))
        return result
    with patch.object(server, "session_action", side_effect=starting) as start, \
            patch.object(handler, "_reply") as reply:
        handler._session({"pr": number, "action": "open", **fields})
    return bool(start.call_args.args[1].get("new")), "this is a new one" in reply.call_args.args[0].message
def open_refused(**fields):
    try:
        opened(**fields)
    except ActionError as exc:
        return "Cannot reopen" in str(exc)
main_cid = str(uuid.uuid4())
path = actions.claude._conversation_path(home / "gone", main_cid)
path.parent.mkdir(parents=True, exist_ok=True)
path.write_text(json.dumps({"type": "user", "cwd": str(home / "gone")}) + "\n")
workflow.set_claude_id(number, "main", main_cid)
assert opened() == opened(text="hi") == (True, True)
assert opened(new=True) == (True, False)
assert open_refused(resume=True, text="hi")
workflow.set_claude_id(number, "main", str(uuid.uuid4()))
assert open_refused(cid=main_cid)
assert opened() == (False, False)
# `resume` also holds when the pull request is open, or the transcript itself is gone.
def resume_refused():
    try:
        handler._session({"pr": number, "action": "open", "resume": True, "text": "hi"})
    except ActionError as exc:
        return str(exc)
assert "no saved conversation" in resume_refused()
workflow.set_claude_id(number, "main", main_cid)
pull["state"] = "OPEN"
assert "conversation is gone" in resume_refused()
assert workflow.claude_id(number, "main") == main_cid
pull["state"] = "MERGED"
remove()
assert not old.exists()
with patch.object(pathlib.Path, "write_text", side_effect=OSError("marker failed")) as write:
    refused()
    write.assert_called_once_with(merged, "ascii")
assert not old.exists()
send()
local = commit(old, "local")
remove()
assert git(old, "rev-parse", "HEAD") == local
git(tree, "worktree", "remove", str(old))
git(tree, "worktree", "add", "--detach", "--quiet", str(old), merged)
refused()
remove()
assert old.is_dir(), "removed a worktree the user created"
git(old, "switch", "-qc", "topic")
send()
assert launched[-1].cwd == old and git(old, "branch", "--show-current") == "topic"
pull["fork"] = True
pull["head_sha"] = local
refused()
git(old, "switch", "-q", "--detach", local)
send()
git(old, "switch", "-qC", "topic", local)
send()
assert git(old, "rev-parse", "HEAD") == local
git(old, "switch", "-qc", "pr-42")
send()
git(old, "switch", "-q", "--detach", merged)
send()
git(tree, "worktree", "remove", str(old))
git(tree, "worktree", "add", "--detach", "--quiet", str(old), merged)
refused()
# The final head was pushed from elsewhere, so this checkout only had an earlier commit.
pull["head_sha"] = "f" * 40
github.commits = lambda n: [local, "f" * 40]
assert "Another worktree" in refused()
git(old, "switch", "-qc", "manual", local)
newer = commit(old, "newer")
send()
assert launched[-1].cwd == old and git(old, "branch", "--show-current") == "manual"
with patch.object(github, "commits", unreachable):
    assert "cannot be reached" in refused()
git(tree, "worktree", "remove", str(old))
git(tree, "worktree", "add", "--detach", "--quiet", str(old), newer)
assert "Another worktree" in refused(), "a newer checkout only contains the PR commit as an ancestor"
pull["head_sha"] = local
github.commits = lambda n: []
git(old, "switch", "-q", "pr-42")
send()
remove()
assert old.is_dir()
pull["fork"] = False
board.pull = lambda n: None
github.view = lambda n: {"state": "MERGED", "headRefOid": local, "isCrossRepository": True}
send()
github.view = lambda n: {"state": "MERGED", "headRefName": "topic"}
refused()
git(old, "switch", "-q", "topic")
send()
github.view = unreachable
why = refused()
assert "Could not verify" in why and "GitHub cannot be reached" in why, why
git(tree, "worktree", "remove", str(old))
why = refused()
assert "merge commit" in why and "GitHub cannot be reached" in why, why
board.pull, github.view = lambda n: pull, view
old.symlink_to(tree, target_is_directory=True)
refused()
old.unlink()
git(tree, "init", "-q", "--separate-git-dir", str(home / "shared.git"))
send()
remove()
assert not old.exists(), "Remove misses a worktree when .git is a file"
git(tree, "config", "worktree.useRelativePaths", "true")
send()
remove()
assert not old.exists(), "Remove misses a worktree with relative git paths"
workflow.set_claude_id(number, "converge", "codex:" + str(uuid.uuid4()))
refused()
assert not old.exists()
print("ok")'

probe "a launch not yet written starts Codex again from its first launch time, never a stale resume" '
settings.set_model("codex")
actions.claude._claude_command("9", "main", tree, False)
at = workflow.codex_launch("9", "main")["at"]
time.sleep(0.01)
settings.set_model("codex:gpt-6-luna")
line, _ = actions.claude._claude_command("9", "main", tree, False)
if run(line) != ["codex", "--no-alt-screen", "--no-daemon", "-m", "gpt-6-luna", *briefed("9")] or workflow.codex_launch("9", "main")["at"] != at:
    raise SystemExit("relaunched " + repr(run(line)) + " and moved the launch time")
cid = rollout(tree, "late first message")
settings.set_model("opus")
line, _ = actions.claude._claude_command("9", "main", tree, False)
if run(line) != ["codex", "resume", "--no-alt-screen", "--no-daemon", *granted("9"), cid.split(":")[1]]:
    raise SystemExit("the written conversation was not resumed: " + repr(run(line)))
print("ok")'

probe "reading back a Codex conversation whose launch still waits for its id records nothing" '
settings.set_model("codex")
actions.claude._claude_command("16", "main", tree, False)
waiting = workflow.codex_launch("16", "main")
brief = home / "state" / actions.claude.BRIEFS_SUBDIR / "16.txt"
brief.unlink()
cid = rollout(tree, "look at the diff")
saved = actions.claude.saved_conversation("16", "main", tree)
if saved is None or (saved.agent, saved.conversation) != (agents.CODEX, cid):
    raise SystemExit("read back " + repr(saved))
if waiting is None or workflow.codex_launch("16", "main") != waiting or workflow.claude_id("16", "main") or brief.exists():
    raise SystemExit("reading it wrote " + repr((workflow.codex_launch("16", "main"), workflow.claude_id("16", "main"), brief.exists())))
print("ok")'

probe "a work start resumes a Codex conversation the poll has not claimed yet, without its prompt" '
import pullman.actions.work
from pullman import todos
class Engine:
    def available(self): return True
    def ensure(self, pr, cwd, cmd, kind):
        self.cmd, self.cwd = cmd, cwd
        return ("rocket-work-" + pr, True)
engine = Engine()
actions.work.backends.current = lambda: engine
settings.set_model("codex")
item = todos.add("open the search pull request")
actions.work.todo_action(tree, {"action": "start", "id": item["id"]})
cid = rollout(tree, "open the search pull request")
res, _ = actions.work.todo_action(tree, {"action": "start", "id": item["id"]})
got = run(engine.cmd, engine.cwd)
if got != ["codex", "resume", "--no-alt-screen", "--no-daemon", *granted(item["id"], "work"), cid.split(":")[1]] or not res.message.startswith("brought back"):
    raise SystemExit("restarted with " + repr(got) + ": " + res.message)
print("ok")'

probe "a task card whose conversation is gone starts over only once that is confirmed" '
import pullman.actions.work
from pullman import todos
class Engine:
    live, ended, cmd = False, False, None
    def available(self): return True
    def exists(self, name): return self.live
    def exited(self, name): return self.ended
    def ensure(self, pr, cwd, cmd, kind):
        self.cmd = cmd
        return ("rocket-work-" + pr, True)
def start(**extra):
    engine.cmd = None
    return actions.work.todo_action(tree, {"action": "start", "id": item["id"], **extra})[0].message
def refused():
    try:
        return "started: " + start()
    except actions.common.ActionError as exc:
        if exc.status != 409 or not exc.retry or engine.cmd is not None:
            raise SystemExit("refused as " + repr((exc.status, exc.retry, engine.cmd)))
        return str(exc)
engine = Engine()
actions.work.backends.current = lambda: engine
for model, blamed in (("opus", True), ("codex", False)):
    settings.set_model(model)
    engine.live = engine.ended = False
    item = todos.add("ship the search page")
    if not start().startswith("started"):
        raise SystemExit("the first start asked")
    cid = str(uuid.uuid4())
    workflow.set_claude_id(item["id"], "work", cid if blamed else "codex:" + cid)
    why = refused()
    if "no longer on this machine" not in why or ("Claude Code deletes" in why) != blamed:
        raise SystemExit(model + " was told " + why)
    engine.live = engine.ended = True
    if "no longer on this machine" not in refused():
        raise SystemExit("an exited session started over unasked")
    engine.ended = False
    if "no longer on this machine" in refused():
        raise SystemExit("a running session was not opened")
    engine.live = False
    workflow.set_claude_id(item["id"], "work", cid if blamed else "codex:" + cid)
    if "started again from the prompt" not in start(again=True) or engine.cmd is None:
        raise SystemExit("a confirmed start did not start over")
print("ok")'

probe "a launch Codex never wrote gives way to a new Claude conversation once Claude is picked" '
older = str(uuid.uuid4())
workflow.set_claude_id("12", "main", older)
transcript = actions.claude._conversation_path(tree, older)
transcript.parent.mkdir(parents=True, exist_ok=True)
transcript.write_text("{}\n")
settings.set_model("codex")
actions.claude._claude_command("12", "main", tree, True)
if workflow.codex_launch("12", "main") is None:
    raise SystemExit("the Codex launch was not recorded")
settings.set_model("opus")
if actions.claude.next_agent("12", "main", None) != "claude":
    raise SystemExit("the next launch is still taken for Codex")
line, _ = actions.claude._claude_command("12", "main", tree, False)
cid = workflow.claude_id("12", "main")
if workflow.codex_launch("12", "main") is not None or cid == older or older in line:
    raise SystemExit("launched " + line[-160:])
if "--session-id " + cid not in line or run(line)[0] != "claude":
    raise SystemExit("no new Claude conversation: " + line[-160:])
print("ok")'

probe "a Codex conversation that is gone gives way to a new Claude one, never a Claude id that names Codex" '
gone = agents.CODEX_PREFIX + str(uuid.uuid4())
workflow.set_claude_id("11", "main", gone)
settings.set_model("opus")
line, _ = actions.claude._claude_command("11", "main", tree, False)
cid = workflow.claude_id("11", "main")
if cid == gone or cid.startswith("codex") or "--session-id " + cid not in line:
    raise SystemExit("launched " + line[-160:])
if gone not in workflow.superseded_ids("11", "main"):
    raise SystemExit("the Codex conversation was not kept as replaced")
print("ok")'

section "reading a Codex conversation"

# Invented records in the shapes Codex writes, with a helper per kind.
CODEX_RECORDS='
def said(role, *texts, phase=None):
    kind = "output_text" if role == "assistant" else "input_text"
    payload = {"type": "message", "role": role, "content": [{"type": kind, "text": t} for t in texts]}
    if phase:
        payload["phase"] = phase
    return {"type": "response_item", "payload": payload}

def event(kind, **fields):
    return {"type": "event_msg", "payload": {"type": kind, **fields}}

def counted(total, inp=0):
    usage = {"input_tokens": inp, "cached_input_tokens": 0, "output_tokens": total - inp, "total_tokens": total}
    return event("token_count", info={"total_token_usage": usage, "last_token_usage": usage, "model_context_window": 258400})
'

probe "a Codex transcript shows what was said and hides Codex context, tools and turns taken back" "$CODEX_RECORDS"'
records = [
    said("developer", "<permissions instructions>secret rules</permissions instructions>"),
    said("user", "# AGENTS.md instructions for /tree\n\n<INSTRUCTIONS>house rules</INSTRUCTIONS>"),
    event("user_message", message="the first ask"),
    {"type": "response_item", "payload": {"type": "reasoning", "summary": [], "encrypted_content": "zzz"}},
    said("assistant", "looking around first", phase="commentary"),
    {"type": "response_item", "payload": {"type": "function_call", "name": "exec_command", "arguments": "{\"cmd\": \"ls\"}", "call_id": "c1"}},
    {"type": "response_item", "payload": {"type": "function_call_output", "call_id": "c1", "output": "tool noise"}},
    {"type": "response_item", "payload": {"type": "custom_tool_call", "name": "exec", "input": "more noise", "call_id": "c2"}},
    said("assistant", "the **first** answer", phase="final_answer"),
    said("user", "<image name=[Image #1] path=\"/tmp/x.png\">", "</image>", "a regretted ask"),
    {"type": "response_item", "payload": {"type": "message", "role": "user", "content": [{"type": "input_image", "image_url": "data:"}]}},
    said("assistant", "a regretted answer"),
    event("thread_rolled_back", num_turns=1),
    said("user", "<turn_aborted>\nThe user interrupted.\n</turn_aborted>"),
    said("user", "#5192 needs a look"),
    "not json",
    said("assistant", "the last word"),
]
cid = rollout(tree, "the first ask", more=records)
t = conversations.transcript_text(cid)
order = [t.find(s) for s in ("❯ the first ask", "looking around first", " answer", "❯ #5192 needs a look", "the last word")]
if min(order) < 0 or order != sorted(order):
    raise SystemExit("said, in order: " + repr(order) + " " + repr(t))
hidden = ("environment_context", "AGENTS.md", "house rules", "secret rules", "tool noise", "more noise", "exec_command",
          "zzz", "Image #1", "regretted", "interrupted", "**")
if any(h in t for h in hidden):
    raise SystemExit("leaked " + repr([h for h in hidden if h in t]))
if t.count("the first ask") != 1 or "saved conversation above" not in t or "\n" in t.replace("\r\n", ""):
    raise SystemExit("not drawn for the terminal: " + repr(t))
from pullman import digest
got = digest.exchange(cid)
if got != [("user", "the first ask"), ("agent", "the **first** answer"), ("user", "#5192 needs a look"), ("agent", "the last word")]:
    raise SystemExit("digested as " + repr(got))
for bad in (agents.CODEX_PREFIX + str(uuid.uuid4()), "codex:../../etc/passwd", "codex:"):
    if conversations.transcript_text(bad) != "":
        raise SystemExit("rendered " + repr(bad))
print("ok")'

probe "a Codex conversation is read for the subagents that wrote their transcript lately" '
import os, types
from pullman import account_mover
from pullman.actions import pr_sessions
cid = rollout(tree, "split this up")
thread = agents.codex_id(cid)
workflow.set_claude_id("7", "main", cid)
name = sessions.session_name("7", "main")
def sub(quiet, **meta):
    """Writes a transcript of its own named by `meta`, last written `quiet` seconds ago."""
    path = agents.codex_rollout(rollout(tree, "a part"))
    lines = [json.loads(line) for line in path.read_text().splitlines()]
    # The parent record a forked subagent repeats after its own.
    lines.insert(1, {"type": "session_meta", "payload": {"id": thread, "session_id": thread}})
    lines[0]["payload"].update(meta)
    path.write_text("".join(json.dumps(line) + "\n" for line in lines))
    os.utime(path, (time.time() - quiet,) * 2)
    return path
sub(1, session_id=str(uuid.uuid4()))
(agents.codex_rollout(cid).parent / "rollout-broken.jsonl").write_text("[]\n")
(agents.codex_rollout(cid).parent / "rollout-odd.jsonl").write_text(json.dumps({"payload": "x"}) + "\n")
sub(conversations.WORK_QUIET_SECONDS + 60, session_id=thread)
if conversations.subagents_written(cid) is not None or pr_sessions.subagents_wrote(name):
    raise SystemExit("no subagent of it wrote lately, but one is read")
# In a terminal, its own transcript is quiet and no command runs under it.
os.utime(agents.codex_rollout(cid), (time.time() - conversations.WORK_QUIET_SECONDS - 60,) * 2)
server = types.SimpleNamespace(drivers=types.SimpleNamespace(running=lambda name: None))
engine = types.SimpleNamespace(launched=lambda name: (tree, 10))
table = [{"pid": 10, "ppid": 1, "command": "bash"}, {"pid": 11, "ppid": 10, "command": "codex"}]
def unseen():
    return account_mover.runs_unseen(server, engine, live("7", "main"), {}, table, time.time())
if unseen():
    raise SystemExit("a terminal session with nothing running reads as working")
for key in ("session_id", "parent_thread_id"):
    path = sub(5, **{key: thread})
    if not pr_sessions.subagents_wrote(name):
        raise SystemExit("a subagent named by " + key + " went unnoticed")
    if not unseen():
        raise SystemExit("a terminal session with a subagent named by " + key + " reads as at rest")
    path.unlink()
print("ok")'

probe "a Codex conversation from a terminal reads back as turns of its messages, after the ones the log holds" "$CODEX_RECORDS"'
from pullman import agent_driver
from pullman.saved_events import CODEX_MESSAGES_ONLY, saved_events
cid = rollout(tree, "the first ask", more=[said("user", "the first ask"), said("assistant", "done"), said("user", "go on"), said("assistant", "done"), said("user", "go on"), said("assistant", "all of it")])
read = lambda events: [(e["type"], e.get("text") or e.get("status") or e.get("state")) for e in events]
tail = [("message", "go on"), ("message", "all of it"), ("turn.end", "completed"), ("state", "exited")]
whole = saved_events("rocket-pr-41", cid, tree)
if read(whole)[0] != ("notice", CODEX_MESSAGES_ONLY) or read(whole)[-4:] != tail:
    raise SystemExit("read back " + repr(read(whole)))
turns = [e["turn"] for e in whole if e["type"] == "turn.end"]
if len(turns) != len(set(turns)) or len(turns) != sum(e.get("role") == "user" for e in whole):
    raise SystemExit("the turns were " + repr(turns))
log = agent_driver.EventLog(agent_driver.log_path("rocket-pr-41"))
for role, text in (("user", "the first ask"), ("assistant", "done"), ("user", "go on"), ("assistant", "done")):
    log.append("rocket-pr-41", "message", {"turn": "t", "item": "i%d" % log.seq, "role": role, "text": text})
events = saved_events("rocket-pr-41", cid, tree)
if read(events)[4:] != [("notice", CODEX_MESSAGES_ONLY), *tail]:
    raise SystemExit("after the log it read " + repr(read(events)))
more = [m for n in range(1, 130) for m in (said("assistant", "answer"), said("user", "ask %d" % n))]
events = saved_events("rocket-pr-42", rollout(tree, "ask 0", more=[*more, said("assistant", "answer")]), tree)
asks = [e["text"] for e in events if e.get("role") == "user"]
if asks != ["ask %d" % n for n in range(30, 130)] or (events[1]["text"], events[1]["item"]) != ("ask 30", "saved-60"):
    raise SystemExit("a long conversation read back from " + repr(events[1]) + " with " + str(len(asks)) + " turns")
print("ok")'

probe "a Codex context is its last count, and a count with nothing counted yet is passed over" "$CODEX_RECORDS"'
import os
fresh = rollout(tree, "hello", more=[event("token_count", info=None, rate_limits={})])
if conversations.context_tokens(fresh) is not None:
    raise SystemExit("a count with no info read as " + repr(conversations.context_tokens(fresh)))
used = rollout(tree, "hello", more=[counted(900, 800), said("assistant", "hi"), counted(1500, 1400), event("token_count", info=None)])
if conversations.context_tokens(used) != 1500:
    raise SystemExit("context " + repr(conversations.context_tokens(used)))
squeezed = rollout(tree, "hello", more=[counted(90000, 89000), {"type": "compacted", "payload": {"message": ""}}, counted(23164)])
if conversations.context_tokens(squeezed) != 23164:
    raise SystemExit("after compacting " + repr(conversations.context_tokens(squeezed)))
if conversations.context_tokens(agents.CODEX_PREFIX + str(uuid.uuid4())) is not None:
    raise SystemExit("a missing rollout has a context")
path = agents.codex_rollout(used)
os.utime(path, (1000.0, 1000.0))
if conversations.last_written(used) != 1000.0:
    raise SystemExit("last written " + repr(conversations.last_written(used)))
print("ok")'

section "typing into Codex"

probe "the board reads Codex input line, and never takes a menu for a ready prompt" '
idle = "  >_ OpenAI Codex (v0.162.0)\n\n› Ask Codex to do anything\n\n  GPT-6 medium · ~/tree\n  ? for shortcuts\n"
typed = idle.replace("Ask Codex to do anything", "$check 7")
if sessions.input_line(typed) != "› $check 7":
    raise SystemExit("input line: " + repr(sessions.input_line(typed)))
inline = idle.replace("? for shortcuts", "").replace("~/tree", "~/tree · ← for agents")
if not all(any(m in screen for m in sessions.READY_MARKERS) for screen in (idle, inline)):
    raise SystemExit("an idle Codex is not seen as ready")
menu = "  Trust this folder?\n\n› 1. Trust and continue\n  2. Quit\n\n  enter continue · esc quit\n"
if any(m in menu for m in sessions.READY_MARKERS):
    raise SystemExit("a Codex menu is taken for a ready prompt")
print("ok")'

section "a Codex session waiting on a person"

# Screens as Codex 0.162 draws them, captured from a live session or its own snapshots.
SCREENS='
from pullman import attention
FOOTER = "\n  GPT-6-Astra low · ~/tree · Create note.txt with hi\n  ← for agents · ? for shortcuts\n"
IDLE = """› Create note.txt containing hi.

• Created note.txt containing hi.

  Worked for 21s • 12:55 AM


› Ask Codex to do anything
""" + FOOTER
# Codex keeps its shortcut hint while a turn runs, so only the status row tells the two apart.
WORKING = """› Create note.txt containing hi.


• Working (1s • esc to interrupt)


› Ask Codex to do anything
""" + FOOTER
QUEUED = """› Create note.txt containing hi.

• Investigating rendering code (1h 02m 05s • esc to interrupt)

• Queued follow-up inputs
  ↳ $check 7
  ↳ Also look at the tests.
  ↳ And the docs.
  ↳ Then stop.
    ⇧← edit last queued message

› Ask Codex to do anything
""" + FOOTER
DRAFT = IDLE.replace("› Ask Codex to do anything", "› $check 7").replace("  ← for agents · ? for shortcuts\n", "")
# With `--no-alt-screen` the hints join the status line, and only an empty input gets the agents
# hint. A streaming reply can hide the status row, but the status line spinner stays.
INLINE = "\n  GPT-6-Astra low · ~/tree · Create note2.txt · ← for agents\n"
INLINE_IDLE = IDLE.replace(FOOTER, INLINE)
INLINE_STREAMING = """• I will run sleep 15, then create


› Ask Codex to do anything

  GPT-6-Astra low · ~/tree · ⠸ · ← for agents
"""
INLINE_QUEUED = QUEUED.replace(FOOTER, INLINE)
INLINE_DRAFT = IDLE.replace("› Ask Codex to do anything", "› a draft").replace(
    FOOTER, "\n  GPT-6-Astra low · ~/tree · Create note2.txt             Plan mode\n")
APPROVAL = """• Running touch note.txt


  Would you like to run the following command?

  Environment: local

  Reason: The workspace is read-only, so this command requires write approval.

  $ touch note.txt


› 1. Yes, proceed (y)
  2. Yes, and do not ask again for commands that start with `touch note.txt` (p)
  3. No, and tell Codex what to do differently (esc)

  Press enter to confirm or esc to cancel
"""
QUESTION = """› Ask me whether the plan should use red or blue.



  Question 1/1 (1 unanswered)
  Should the plan use red or blue?

  › 1. Red                Use red for the plan.
    2. Blue               Use blue for the plan.
    3. None of the above  Optionally, add details in notes (tab)

  tab to add notes | enter to submit answer | esc to interrupt
"""
FREEFORM = """  Question 2/2 (2 unanswered)
  Share details.
  › Type your answer (optional)
  enter to submit all | ⌃p / ⌃n change question | esc to interrupt
"""
FORM = """  Field 1/1
  Allow Calendar to create an event
  › 1. Allow   Run the tool and continue
    2. Cancel  Cancel this tool call
  enter to submit | esc to cancel
"""
PLAN = """• Proposed Plan

  1. Append bye as a new line at the end of README.md.

  Worked for 4s • 12:56 AM


  Implement this plan?


› 1. Yes, implement this plan          Switch to Default and start coding
  2. Yes, clear context and implement  Start a fresh thread (current context: 2% used)
  3. No, stay in Plan mode             Continue planning with the model

  enter select · esc back
"""
TRUST = """  Trust this folder? Codex can read, edit, and run files here, subject to your permission settings.

› 1. Trust and continue
  2. Back to Agent Command Center

  enter continue · esc back
"""
'

probe "Codex at its prompt reads as waiting on either screen, and a running turn never does" "$SCREENS"'
for name, screen in (("idle", IDLE), ("idle inline", INLINE_IDLE),
                     ("idle titled inline", INLINE_IDLE.replace("Create note2.txt", "Press enter to submit the search form"))):
    if attention.ready_for_a_prompt(screen, agents.CODEX) != (True, ""):
        raise SystemExit("an " + name + " Codex reads as busy")
for name, screen in (("working", WORKING), ("queued", QUEUED), ("drafting", DRAFT),
                     ("streaming inline", INLINE_STREAMING), ("queued inline", INLINE_QUEUED),
                     ("drafting inline", INLINE_DRAFT),
                     ("titled", WORKING.replace("Create note.txt with hi", "Add a button to submit the form")),
                     ("titled inline", INLINE_QUEUED.replace("Create note2.txt", "Add a button to submit the form")),
                     ("menu-titled inline", INLINE_QUEUED.replace("Create note2.txt", "Press enter to submit the search form"))):
    if attention.waiting_for_a_human(screen, agents.CODEX):
        raise SystemExit("a " + name + " Codex reads as waiting")
    if attention.ready_for_a_prompt(screen, agents.CODEX) != (False, "it is working"):
        raise SystemExit("a " + name + " Codex is not refused as working")
print("ok")'

probe "an approval, a question, a form, a plan popup and the trust screen wait on a choice a prompt must not answer" "$SCREENS"'
for name, screen in (("approval", APPROVAL), ("question", QUESTION), ("free-form question", FREEFORM),
                     ("form", FORM), ("plan popup", PLAN), ("trust screen", TRUST)):
    if not attention.waiting_for_a_human(screen, agents.CODEX):
        raise SystemExit("a Codex " + name + " does not read as waiting")
    ok, why = attention.ready_for_a_prompt(screen, agents.CODEX)
    if ok or "choice" not in why:
        raise SystemExit("a Codex " + name + " would take a prompt: " + repr((ok, why)))
print("ok")'

probe "a screen is read the way its session agent draws it, and the poll asks the session which agent it runs" "$SCREENS"'
for screen in (IDLE, APPROVAL, PLAN):
    if attention.waiting_for_a_human(screen):
        raise SystemExit("a Codex screen read as Claude claims a wait: " + screen[-60:])
claude_menu = "  4. Type something.\nEnter to select · ↑/↓ to navigate · Esc to cancel\n"
if attention.waiting_for_a_human(WORKING.replace("• Created", claude_menu), agents.CODEX):
    raise SystemExit("Claude menu text in a Codex transcript reads as a Codex choice")
if attention.waiting_for_a_human(claude_menu, agents.CODEX) or not attention.waiting_for_a_human(claude_menu):
    raise SystemExit("a Claude menu is read the Codex way")
w = attention.Watch(idle_seconds=60.0)
w.observe("s", IDLE, 1000.0, agent=agents.CODEX)
w.observe("t", IDLE, 1000.0)
if w.waiting_since("s", 1061.0) != 1000.0 or w.waiting_since("t", 1061.0) is not None:
    raise SystemExit("the watch did not read each screen by its agent")
from pullman import workflow_poll
workflow.set_claude_id("12", "main", rollout(tree, "hi"))
workflow.set_codex_launch("13", "review", time.time(), tree, "hi")
workflow.set_claude_id("14", "main", str(uuid.uuid4()))
got = [workflow_poll.drawn_by(live(pr, kind)) for pr, kind in (("12", "main"), ("13", "review"), ("14", "main"), ("15", "main"))]
if got != ["codex", "codex", "claude", "claude"]:
    raise SystemExit("drawn by " + repr(got))
print("ok")'

section "Codex usage and its limit"

out=$(CODEX_HOME=/elsewhere/codex PYTHONPATH="$BOARD" python3 -c "from pullman import agents; print(agents.CODEX_HOME)")
[ "$out" = /elsewhere/codex ] && pass "CODEX_HOME moves where the board reads Codex's files" ||
    fail "CODEX_HOME is not read: $out"
out=$(PYTHONPATH="$BOARD" python3 -c "from pullman import agents; print(agents.CODEX_HOME)")
[ "$out" = "$HOME/.codex" ] && pass "and without it they are read from ~/.codex" || fail "default home: $out"

# Writes a rollout holding one usage reading `back` seconds ago, with its file stamped then.
USAGE='
import os
from datetime import datetime, timezone
from pullman import account_moves
iso = lambda t: datetime.fromtimestamp(t, timezone.utc).isoformat().replace("+00:00", "Z")
def window(pct, minutes, resets=None):
    return {"used_percent": pct, "window_minutes": minutes, "resets_at": resets or time.time() + 86400}
def usage(back, primary, secondary=None, limit_id="codex", plan="plus", extra=()):
    at = time.time() - back
    day = agents._sessions_dir() / time.strftime("%Y/%m/%d", time.localtime(at))
    day.mkdir(parents=True, exist_ok=True)
    path = day / ("rollout-" + str(uuid.uuid4()) + ".jsonl")
    limits = {"limit_id": limit_id, "primary": primary, "secondary": secondary, "plan_type": plan,
              "rate_limit_reached_type": None}
    lines = [{"type": "session_meta", "payload": {"id": "x"}},
             {"timestamp": iso(at), "type": "event_msg", "payload": {"type": "token_count", "info": None, "rate_limits": limits}},
             *extra]
    path.write_text("".join(json.dumps(line) + "\n" for line in lines))
    os.utime(path, (at, at))
    return path
limit = {"type": "event_msg", "timestamp": "2026-12-08T10:00:00.000Z",
         "payload": {"type": "error", "message": "You have hit your usage limit.", "codex_error_info": "usage_limit_exceeded"}}
'

# A stand-in `codex app-server`: it logs what it hears and answers as `FAKE_CODEX` says.
cat >"$HOME/fake-codex" <<'FAKE'
#!/usr/bin/env python3
import json, os, sys
mode = os.environ.get("FAKE_CODEX", "answer")
home = os.environ["CODEX_HOME"]
open(home + "/pid", "w").write(str(os.getpid()))
log = open(home + "/heard", "a")
def say(message):
    print(json.dumps(message), flush=True)
for line in sys.stdin:
    message = json.loads(line)
    log.write(" ".join(sys.argv[1:]) + " " + message["method"] + "\n")
    log.flush()
    if mode == "hang":
        continue
    if mode == "exit" and message["method"] == "account/rateLimits/read":
        sys.exit(0)
    if message["method"] == "initialize":
        say({"id": message["id"], "result": {"userAgent": "fake"}})
    elif message["method"] == "account/rateLimits/read":
        say({"method": "account/rateLimits/updated", "params": {}})
        if mode == "refuse":
            say({"id": message["id"], "error": {"code": -32600, "message": "not signed in with ChatGPT"}})
        elif mode == "blank":
            say({"id": message["id"], "result": {"rateLimits": {"primary": {"usedPercent": None}}}})
        else:
            window = {"usedPercent": 64, "windowDurationMins": 10080, "resetsAt": 1792132218}
            say({"id": message["id"], "result": {
                "rateLimits": {"primary": {"usedPercent": 1, "windowDurationMins": 300, "resetsAt": None}},
                "rateLimitsByLimitId": {"codex": {"limitId": "codex", "primary": window, "secondary": None, "planType": "pro"}}}})
FAKE
chmod +x "$HOME/fake-codex"

probe "a limits check asks a short-lived app-server, and kills it whether it answers, refuses, hangs or exits" "$USAGE"'
from pullman.accounts import ProviderError
from pullman.accounts.codex import CodexAccounts, app_server, usage_of
def ask(program, timeout=30.0):
    with app_server([program], CodexAccounts().env(agents.CODEX_HOME), timeout) as server:
        return usage_of(server.request("account/rateLimits/read"), 1.0)
fake = str(pathlib.Path.home() / "fake-codex")
agents.CODEX_HOME.mkdir(parents=True, exist_ok=True)
got = ask(fake).limits
if [(l.label, l.used_percentage, l.resets_at) for l in got] != [("Weekly", 64.0, 1792132218.0)]:
    raise SystemExit("answered: " + repr(got))
heard = (agents.CODEX_HOME / "heard").read_text().split("\n")
if heard[:3] != ["app-server initialize", "app-server initialized", "app-server account/rateLimits/read"]:
    raise SystemExit("spoke: " + repr(heard))
def gone():
    pid = int((agents.CODEX_HOME / "pid").read_text())
    for _ in range(3000):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.02)
    return False
if not gone():
    raise SystemExit("the server outlived its answer")
for mode, want in (("refuse", "not signed in with ChatGPT"), ("blank", "without any limits"),
                   ("hang", "did not answer"), ("exit", "exited before it answered")):
    os.environ["FAKE_CODEX"] = mode
    started = time.monotonic()
    try:
        # Only a hang has to run into the limit. The others need time to start on a busy machine.
        ask(fake, timeout=0.5 if mode == "hang" else 30.0)
        raise SystemExit(mode + " was taken for an answer")
    except ProviderError as exc:
        if want not in str(exc):
            raise SystemExit(mode + ": " + str(exc))
    if (mode == "hang" and time.monotonic() - started > 10) or not gone():
        raise SystemExit(mode + " was not stopped in time")
try:
    ask(str(home / "no-such-codex"))
    raise SystemExit("a missing Codex answered")
except ProviderError:
    pass
print("ok")'

probe "the accounts panel carries Codex only when it is installed" '
from pullman.providers.accounts import AccountsProvider
agents.adopt("python3", "no-such-codex-here")
def shown():
    provider = AccountsProvider()
    found = [p["id"] for p in provider.read()["providers"]]
    # The read starts a check thread. Exiting under it prints its exception into the answer.
    if provider.checker.running():
        provider.checker._thread.join()
    return found
if shown() != ["claude"]:
    raise SystemExit("without Codex: " + repr(shown()))
agents.adopt("python3", str(pathlib.Path.home() / "fake-codex") + " --some-flag")
if shown() != ["claude", "codex"]:
    raise SystemExit("with Codex: " + repr(shown()))
print("ok")'

probe "a Codex rollout that ends on the usage limit cuts its session off, and anything said after clears it" "$USAGE"'
done = {"type": "event_msg", "payload": {"type": "task_complete"}}
count = {"type": "event_msg", "payload": {"type": "token_count", "rate_limits": None}}
said = {"type": "event_msg", "payload": {"type": "user_message", "message": "go on"}}
item = {"type": "response_item", "payload": {"type": "message", "role": "user"}}
other = dict(limit, payload={"type": "error", "message": "stream disconnected", "codex_error_info": "other"})
untimed = {k: v for k, v in limit.items() if k != "timestamp"}
hit = lambda *extra: account_moves.limit_hit(usage(0, window(100, 10080), extra=extra), agents.CODEX)
cut = hit(limit, done, count)
if cut is None or cut[1] != "You have hit your usage limit.":
    raise SystemExit("not cut off: " + repr(cut))
for name, extra in (("a prompt", (limit, said)), ("a reply", (limit, done, item)),
                    ("another error", (limit, other)), ("an untimed error", (untimed,))):
    if hit(*extra) is not None:
        raise SystemExit(name + " still reads as cut off")
if account_moves.limit_hit(usage(0, window(1, 10080), extra=(limit,))) is not None:
    raise SystemExit("a Codex rollout read as a Claude transcript found a limit")
print("ok")'

probe "a Codex terminal session is at rest only when its rollout closed the turn and nothing is typed or running" "$USAGE"'
event = lambda kind: {"type": "event_msg", "payload": {"type": kind}}
said = {"type": "response_item", "payload": {"type": "message", "role": "assistant"}}
for events, want in (((), None), (("task_started",), True), (("task_started", "task_complete", "token_count"), False),
                     (("task_started", "turn_aborted"), False), (("task_complete", "user_message"), True)):
    got = account_moves.turn_open(usage(0, window(1, 10080), extra=[said, *map(event, events)]), agents.CODEX)
    if got is not want:
        raise SystemExit(repr(events) + " read as " + repr(got))
hint = chr(10) + "  gpt-6-luna · /work · ← for agents"
for text, shown, typed in (("Ask Codex to do anything", hint, False), ("fix the", "", True), ("", "", False)):
    if account_moves.typed_but_not_sent("› " + text + shown, agents.CODEX) is not typed:
        raise SystemExit(repr(text) + " did not read as typed: " + repr(typed))
row = lambda pid, ppid, command: {"pid": pid, "ppid": ppid, "command": command, "started": 5.0}
# An npm install runs the real Codex under a node script of the same name.
(agents.CODEX_HOME / "config.toml").write_text("""
[mcp_servers.some]
command = "npx"
args = ["-y", "some-server"]
[mcp_servers.plain]
command = "/opt/bin/plain-server"
[mcp_servers.remote]
url = "https://example.com/mcp"
""")
rows = [row(1, 0, "bash -lc codex"), row(2, 1, "node /opt/bin/codex resume x"), row(3, 2, "/opt/lib/codex resume x"),
        row(4, 3, "npm exec some-server"), row(5, 3, "node /opt/bin/plain-server"), row(6, 3, "/opt/lib/codex-code-mode-host --listen x")]
found, busy = account_moves.agent_under(rows, 1, agents.CODEX)
if (found["pid"], busy) != (3, False):
    raise SystemExit("found " + repr((found, busy)))
# zsh replaces itself with the last command it runs.
for command in ("make", "npm exec jest", "/bin/zsh -lc make; make install"):
    if not account_moves.agent_under([*rows, row(7, 3, command)], 1, agents.CODEX)[1]:
        raise SystemExit(command + " does not read as running")
if account_moves.agent_under(rows, 1)[0] is not None:
    raise SystemExit("a Codex session read as running Claude")
print("ok")'

probe "a cut-off Codex session moves to the Codex account switched to, on its thread, and one on the account in use does not" "$USAGE"'
import calendar, types
from pullman import account_mover, account_watch
from pullman.drivers import Drivers
agents.adopt("python3", "codex")
cid = rollout(tree, "build it")
with agents.codex_rollout(cid).open("a") as fh:
    fh.write(json.dumps(limit) + "\n" + json.dumps({"type": "event_msg", "payload": {"type": "task_complete"}}) + "\n")
workflow.set_claude_id("21", "main", cid)
workflow.set_claude_id("22", "main", rollout(tree, "other"))
ran = []
class Engine:
    def launched(self, name): return tree, 10
    def relaunch(self, name, cwd, line): ran.append((name, cwd, line))
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text): return text == account_mover.CARRY_ON_PROMPT
engine = Engine()
account_mover.backends.current = lambda: engine
board = types.SimpleNamespace(cfg=types.SimpleNamespace(repo_root=tree), accounts=None, forget_sessions=lambda: None)
server = types.SimpleNamespace(board=board, account_watch=account_watch.Watch(), move_waiting={}, login_checked_at=time.time(),
                               drivers=Drivers(), terminals=types.SimpleNamespace(get=lambda n: None, close=lambda n: None))
hit = calendar.timegm(time.strptime("2026-12-08T10:00:00", "%Y-%m-%dT%H:%M:%S"))
account_moves.process_table = lambda: [{"pid": 10, "ppid": 1, "command": "bash", "started": hit - 60},
                                       {"pid": 11, "ppid": 10, "command": "codex resume x", "started": hit - 60}]
names = [live("21", "main"), live("22", "main")]
facts = {s.name: (False, 0.0, "› Ask Codex to do anything" + chr(10) + "  gpt-6-luna · ← for agents") for s in names}
account_mover.find_cut_off(server, engine, names, facts, None)
if server.account_watch.cut_off != {"rocket-pr-21": account_watch.CUT_ACTIVE} or account_moves.pending():
    raise SystemExit("before a switch " + repr((server.account_watch.cut_off, account_moves.pending())))
account_moves.record_switch("claude-work", "claude-own", now=hit + 60)
server.account_watch.limits_checked_at = 0
account_mover.find_cut_off(server, engine, names, facts, None)
if server.account_watch.cut_off != {"rocket-pr-21": account_watch.CUT_ACTIVE}:
    raise SystemExit("a Claude switch counted for Codex")
account_moves.record_switch("codex-work", "codex-own", now=hit + 60, agent=agents.CODEX)
server.account_watch.limits_checked_at = 0
got = account_mover.advance_account_move(server, engine, names, facts, {})
for _ in range(200):
    if not account_moves.is_moving("rocket-pr-21"):
        break
    time.sleep(0.02)
record = account_moves.pending()
if (record["account"], record["moved"], record.get("unprompted")) != ("codex-work", ["rocket-pr-21"], None):
    raise SystemExit("moved " + repr(record))
(name, cwd, line), = ran
if (name, cwd) != ("rocket-pr-21", tree) or " resume " not in line or not line.endswith(agents.codex_id(cid)):
    raise SystemExit("relaunched " + repr(ran))
# A fresh launch that has no conversation yet must not come back as the one it replaced.
fresh = live("23", "main")
workflow.set_claude_id("23", "main", rollout(tree, "replaced", more=[{"type": "event_msg", "payload": {"type": "task_complete"}}]))
workflow.set_codex_launch("23", "main", time.time(), tree, "new")
account_moves.begin("codex-work", [fresh.name], agent=agents.CODEX)
account_mover.advance_account_move(server, engine, [fresh], {fresh.name: facts["rocket-pr-21"]}, {fresh.name: 1.0})
if len(ran) != 1 or [entry["name"] for entry in account_moves.pending()["left"]] != [fresh.name]:
    raise SystemExit("a fresh launch was moved: " + repr((ran, account_moves.pending())))
print("ok")'

finish
