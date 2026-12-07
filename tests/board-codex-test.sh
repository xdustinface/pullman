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

def rollout(cwd, prompt, started=None, thread=None):
    """Writes a Codex conversation started in `cwd` on `prompt`, returning its stored id."""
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
    ]
    path = day / ("rollout-" + stamp.replace(chr(58), "-") + "-" + thread + ".jsonl")
    path.write_text("".join(json.dumps(line) + "\n" for line in lines))
    return agents.CODEX_PREFIX + thread

def live(pr, kind):
    return sessions.Session(sessions.session_name(pr, kind), pr, kind, 0.0)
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
both = offered("python3", "python3")
if both != (list(settings.MODELS) + ["codex", "codex:gpt-6-luna"], "Claude default"):
    raise SystemExit("with both installed: " + repr(both))
if settings.model_label("codex:gpt-6-luna") != "Codex · GPT-6-Luna":
    raise SystemExit("the catalog name is not shown: " + settings.model_label("codex:gpt-6-luna"))
only = offered("no-such-claude-here", "python3")
if only != both or agents.of_model(None) != "claude":
    raise SystemExit("a missed Claude moved the board to Codex: " + repr(only))
neither = offered("no-such-claude-here", "no-such-codex-here")
if neither != (list(settings.MODELS), "Claude default"):
    raise SystemExit("with neither found, the board stopped offering Claude: " + repr(neither))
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
]
for text, agent, want in cases:
    if agents.skill_call(text, agent) != want:
        raise SystemExit(repr(text) + " for " + agent + " became " + repr(agents.skill_call(text, agent)))
print("ok")'

section "launching and resuming Codex"

probe "a Codex model starts Codex on the prompt once, with its model and the board identity, and records the launch" '
settings.set_model("codex:gpt-6-luna")
line, where = actions.claude._claude_command("7", "main", tree, False, prompt="$check 7")
if where != tree or run(line) != ["codex", "-m", "gpt-6-luna", "--", "$check 7"]:
    raise SystemExit("launched " + repr(run(line)))
if "PULLMAN_BOARD=rocket" not in line or "PULLMAN_STATE_DIR=" not in line:
    raise SystemExit("the board identity is missing: " + line[:100])
if run(line) != ["codex", "-m", "gpt-6-luna"]:
    raise SystemExit("a replay from the shell history sent the first prompt again")
launch = workflow.codex_launch("7", "main")
if not launch or launch["cwd"] != str(tree) or launch["probe"] != "$check 7":
    raise SystemExit("the launch was not recorded: " + repr(launch))
if actions.claude.session_agent("7", "main") != "codex":
    raise SystemExit("the session is not known to run Codex")
settings.set_model("codex")
bare, _ = actions.claude._claude_command("8", "main", tree, False)
if run(bare) != ["codex"]:
    raise SystemExit("the Codex default passed flags: " + repr(run(bare)))
print("ok")'

probe "prompts off starts Codex without approvals, and the board sessions stay on Claude" '
settings.set_model("codex")
settings.set_prompts("off")
line, _ = actions.claude._claude_command("7", "main", tree, True)
if run(line) != ["codex", "--dangerously-bypass-approvals-and-sandbox"]:
    raise SystemExit("prompts off: " + repr(run(line)))
settings.set_model("codex:gpt-6-luna")
ask, _ = actions.claude._claude_command(sessions.ASK_ID, sessions.ASK_KIND, tree, True)
got = run(ask)
if got[0] != "claude" or any("codex" in word for word in got):
    raise SystemExit("the ask session ran " + repr(got))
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
if where != tree or run(line, where) != ["codex", "resume", cid.split(":")[1]]:
    raise SystemExit("resumed " + repr(run(line, where)) + " in " + str(where))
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
if workflow.claude_id("b0b0b0b0b0b0", "work") == held or run(line) != ["codex"]:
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

probe "a launch not yet written starts Codex again from its first launch time, never a stale resume" '
settings.set_model("codex")
actions.claude._claude_command("9", "main", tree, False)
at = workflow.codex_launch("9", "main")["at"]
time.sleep(0.01)
settings.set_model("codex:gpt-6-luna")
line, _ = actions.claude._claude_command("9", "main", tree, False)
if run(line) != ["codex", "-m", "gpt-6-luna"] or workflow.codex_launch("9", "main")["at"] != at:
    raise SystemExit("relaunched " + repr(run(line)) + " and moved the launch time")
cid = rollout(tree, "late first message")
settings.set_model("opus")
line, _ = actions.claude._claude_command("9", "main", tree, False)
if run(line) != ["codex", "resume", cid.split(":")[1]]:
    raise SystemExit("the written conversation was not resumed: " + repr(run(line)))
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
if got != ["codex", "resume", cid.split(":")[1]] or not res.message.startswith("brought back"):
    raise SystemExit("restarted with " + repr(got) + ": " + res.message)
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

section "typing into Codex"

probe "the board reads Codex input line, sees it at rest by its hint, and never a working turn or a menu" '
idle = "  >_ OpenAI Codex (v0.162.0)\n\n› Ask Codex to do anything\n\n  GPT-6 medium · ~/tree\n  ? for shortcuts\n"
typed = idle.replace("Ask Codex to do anything", "$check 7")
if sessions.input_line(typed) != "› $check 7":
    raise SystemExit("input line: " + repr(sessions.input_line(typed)))
if not any(m in idle for m in sessions.READY_MARKERS):
    raise SystemExit("an idle Codex is not seen as ready")
menu = "  Trust this folder?\n\n› 1. Trust and continue\n  2. Quit\n\n  enter continue · esc quit\n"
if any(m in menu for m in sessions.READY_MARKERS):
    raise SystemExit("a Codex menu is taken for a ready prompt")
from pullman import attention
if not attention.ready_for_a_prompt(idle)[0]:
    raise SystemExit("an idle Codex reads as busy: " + repr(attention.ready_for_a_prompt(idle)))
working = idle.replace("\n\n› Ask", "\n• Working (4s • esc to interrupt)\n\n› Ask")
if attention.waiting_for_a_human(working) or attention.waiting_for_a_human(typed.replace("  ? for shortcuts\n", "")):
    raise SystemExit("a working or drafting Codex reads as waiting")
if attention.waiting_for_a_human(menu):
    raise SystemExit("a Codex menu reads as a prompt at rest")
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
from pullman import account_codex, account_moves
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

probe "the newest reading in any rollout wins, each window named by its length and never by its slot" "$USAGE"'
if account_codex.from_rollouts() is not None:
    raise SystemExit("a reading came from nowhere")
usage(3600, window(90, 300), window(30, 10080))
got = account_codex.from_rollouts()
if (got["limits"]["five_hour"]["used_percentage"], got["limits"]["seven_day"]["used_percentage"]) != (90.0, 30.0):
    raise SystemExit("older layout: " + repr(got))
usage(60, window(40, 10080))
got = account_codex.from_rollouts()
if "five_hour" in got["limits"] or got["limits"]["seven_day"]["used_percentage"] != 40.0 or got["plan_type"] != "plus":
    raise SystemExit("newer layout, the weekly window as primary: " + repr(got))
if abs(got["limits"]["updated_at"] - (time.time() - 60)) > 2:
    raise SystemExit("not stamped with when Codex wrote it: " + repr(got["limits"]["updated_at"]))
usage(30, window(55, 300), window(41, 10080), limit_id="codex_other_model")
usage(20, None, None)
if account_codex.from_rollouts()["limits"]["seven_day"]["used_percentage"] != 40.0:
    raise SystemExit("another meter or an empty reading replaced the account one")
usage(86400 * 12, window(99, 10080))
if account_codex.from_rollouts()["limits"]["seven_day"]["used_percentage"] != 40.0:
    raise SystemExit("a rollout from before the week counted")
print("ok")'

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
    if message["method"] == "initialize":
        say({"id": message["id"], "result": {"userAgent": "fake"}})
    elif message["method"] == "account/rateLimits/read":
        say({"method": "account/rateLimits/updated", "params": {}})
        if mode == "refuse":
            say({"id": message["id"], "error": {"code": -32600, "message": "not signed in with ChatGPT"}})
        elif mode == "blank":
            say({"id": message["id"], "result": {"rateLimits": {"primary": {"usedPercent": 5, "windowDurationMins": 60}}}})
        else:
            window = {"usedPercent": 64, "windowDurationMins": 10080, "resetsAt": 1792132218}
            say({"id": message["id"], "result": {
                "rateLimits": {"primary": {"usedPercent": 1, "windowDurationMins": 300, "resetsAt": None}},
                "rateLimitsByLimitId": {"codex": {"limitId": "codex", "primary": window, "secondary": None, "planType": "pro"}}}})
FAKE
chmod +x "$HOME/fake-codex"

probe "a live check asks a short-lived app-server, and kills it whether it answers, refuses or hangs" "$USAGE"'
fake = str(pathlib.Path.home() / "fake-codex")
agents.CODEX_HOME.mkdir(parents=True, exist_ok=True)
got = account_codex.check_live(fake)
if got["limits"]["seven_day"] != {"used_percentage": 64.0, "resets_at": 1792132218} or got["plan_type"] != "pro":
    raise SystemExit("answered: " + repr(got))
heard = (agents.CODEX_HOME / "heard").read_text().split("\n")
if heard[:3] != ["app-server initialize", "app-server initialized", "app-server account/rateLimits/read"]:
    raise SystemExit("spoke: " + repr(heard))
def gone():
    pid = int((agents.CODEX_HOME / "pid").read_text())
    for _ in range(50):
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return True
        time.sleep(0.02)
    return False
if not gone():
    raise SystemExit("the server outlived its answer")
for mode, want in (("refuse", "not signed in with ChatGPT"), ("blank", "without any limits"),
                   ("hang", "did not answer")):
    os.environ["FAKE_CODEX"] = mode
    started = time.monotonic()
    try:
        account_codex.check_live(fake, timeout=0.5)
        raise SystemExit(mode + " was taken for an answer")
    except RuntimeError as exc:
        if want not in str(exc):
            raise SystemExit(mode + ": " + str(exc))
    if time.monotonic() - started > 3 or not gone():
        raise SystemExit(mode + " was not stopped in time")
try:
    account_codex.check_live(str(home / "no-such-codex"))
    raise SystemExit("a missing Codex answered")
except RuntimeError:
    pass
print("ok")'

probe "the accounts panel carries Codex only when it is installed, and the refresh button checks it too" "$USAGE"'
from pullman.config import AccountsConfig
from pullman.providers.accounts import AccountsProvider
tool = home / "tool"
tool.write_text("#!/bin/sh\ncase $1 in status) echo \"{\\\"accounts\\\": []}\" ;; refresh) sleep 0.2 ;; esac\n")
tool.chmod(0o755)
fake = str(pathlib.Path.home() / "fake-codex")
provider = AccountsProvider(AccountsConfig(command=tool))
agents.adopt("python3", "no-such-codex-here")
if provider.read()["codex"] is not None:
    raise SystemExit("a board without Codex shows it")
agents.adopt("python3", fake + " --some-flag")
before = provider.read()["codex"]
if before != {"limits": None, "plan_type": None, "checking": False, "check_failed": None}:
    raise SystemExit("unread: " + repr(before))
usage(120, window(12, 10080))
if provider.read()["codex"]["limits"]["seven_day"]["used_percentage"] != 12.0:
    raise SystemExit("the rollout reading is not shown")
def settle():
    for _ in range(100):
        if not provider.read()["refreshing"]:
            return
        time.sleep(0.05)
provider.refresh()
if provider.read()["codex"]["checking"]:
    raise SystemExit("the automatic refresh started Codex")
settle()
if not provider.refresh(codex=True) or not provider.read()["refreshing"]:
    raise SystemExit("the refresh did not start")
settle()
got = provider.read()["codex"]
if got["limits"]["seven_day"]["used_percentage"] != 64.0 or got["plan_type"] != "pro":
    raise SystemExit("the live check is not newer than the rollout: " + repr(got))
os.environ["FAKE_CODEX"] = "refuse"
provider.refresh(codex=True)
settle()
got = provider.read()["codex"]
if "not signed in" not in (got["check_failed"] or "") or got["limits"]["seven_day"]["used_percentage"] != 64.0:
    raise SystemExit("a failed check: " + repr(got))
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

probe "a cut-off Codex session is reported, never moved and never a reason to switch Claude" "$USAGE"'
import types
from pullman import account_auto, account_mover
cid = rollout(tree, "build it")
with agents.codex_rollout(cid).open("a") as fh:
    fh.write(json.dumps(limit) + "\n")
workflow.set_claude_id("21", "main", cid)
workflow.set_claude_id("22", "main", rollout(tree, "other"))
class Engine:
    def launched(self, name): raise SystemExit("a Codex session was looked up as a Claude one")
server = types.SimpleNamespace(board=types.SimpleNamespace(cfg=types.SimpleNamespace(repo_root=tree), accounts=None),
                               account_watch=account_auto.Watch(), move_waiting={})
names = [live("21", "main"), live("22", "main")]
account_mover.find_cut_off(server, Engine(), names, {s.name: (False, 0.0, "") for s in names}, None)
if server.account_watch.cut_off != {"rocket-pr-21": account_auto.CUT_CODEX}:
    raise SystemExit("found " + repr(server.account_watch.cut_off))
if account_moves.pending() is not None or account_auto.CUT_ACTIVE in server.account_watch.cut_off.values():
    raise SystemExit("a Codex session was owed a move or asked for a Claude switch")
report = account_auto.report(server)["cut_off"]
if report != {"rocket-pr-21": "it ran out of Codex usage, so it waits for Codex" + chr(39) + "s limit to reset"}:
    raise SystemExit("reported " + repr(report))
print("ok")'

finish
