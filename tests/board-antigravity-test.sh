#!/usr/bin/env bash
# Google sessions exercise the driver's real pipe with a scripted agent in a private home.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

if PYTHONPATH="$BOARD" python3 - <<'PY'
import json, os, sys, threading, time
from pathlib import Path
from pullman import sessions, state
from pullman.drivers import Drivers
from pullman.agent_driver import log_path, save_meta, EventLog
from pullman.agent_driver import AgentDriver, AgentError, WrongTurn, deliver
from pullman.antigravity_driver import AntigravityDriver
from unittest.mock import patch

home = Path.home().resolve()
state.adopt(home / "state")
def options(case):
    argv = [sys.executable, os.environ["FIXTURES"] + "/antigravity.py", case]
    return dict(argv=argv, env=dict(os.environ), timeout=3)

def make(case, name=None):
    driver = AntigravityDriver(name or case, **options(case))
    assert isinstance(driver, AgentDriver)
    return driver

def wait(driver, expected):
    end = time.monotonic() + 5
    while driver.state() != expected and time.monotonic() < end:
        time.sleep(.01)
    assert driver.state() == expected, driver.history()

for case, reason in [
    ("missing", "Neon"),
    ("refused", "Neon"),
    ("auth", "sign in"),
    ("crash", "agy needs an update"),
    ("late", "Antigravity disconnected"),
]:
    d = make(case)
    try:
        d.open(home)
        raise AssertionError("should have failed")
    except AgentError as exc:
        assert reason in str(exc) and "private detail" not in str(exc), exc
    finally:
        d.stop()

for conversation in ("conv-17", "antigravity:", "antigravity:conv 17"):
    d = make("resume")
    try:
        d.open(home, conversation)
        raise AssertionError("opened a bad conversation id")
    except AgentError as exc:
        assert str(exc) == "Invalid Antigravity conversation id", exc
    assert d._proc is None

for name in ("allow", "deny", "cancel", "interrupt", "exit", "invalid", "nested"):
    case = "cancel" if name == "interrupt" else name
    d = make(case, name)
    try:
        cid = d.open(home)
        assert cid == "antigravity:conv-17"
        receipt = d.send("test")
        log = d.history()
        began = next(i for i, e in enumerate(log) if e["type"] == "turn.start")
        assert receipt == {"turn": log[began]["turn"]}
        # The prompt follows at once, so the page never shows the turn without it.
        assert (log[began + 1]["type"], log[began + 1]["text"]) == ("message", "test"), log[began + 1]
        if case in ("exit", "invalid", "nested"):
            wait(d, "exited")
            end = next(e for e in d.history() if e["type"] == "turn.end")
            assert end["status"] == "failed" and end["error"] == "Antigravity disconnected" and end["lost"], end
            continue
        wait(d, "waiting_approval")
        ask = next(e for e in d.history() if e["type"] == "approval.request")
        assert set(ask["choices"]) == {"accept", "decline", "cancel"}
        assert ask["kind"] == "permissions"
        try:
            d.approve(ask["request"], "accept_session")
            raise AssertionError("permanent grants cannot mean allow for this session")
        except AgentError:
            pass
        if name == "interrupt":
            d.interrupt()
        else:
            choice = {"allow": "accept", "deny": "decline", "cancel": "cancel"}[case]
            d.approve(ask["request"], choice)
        wait(d, "idle")
        events = d.history()
        assert [e["text"] for e in events if e["type"] == "message"] == ["test", "Hello there"]
        resolved = [e for e in events if e["type"] == "approval.resolved"]
        assert len(resolved) == 1 and "answers" not in resolved[0], resolved
        status = next(e["status"] for e in events if e["type"] == "turn.end")
        assert status == ("interrupted" if case == "cancel" else "completed")
        assert not any("error" in e for e in events)
        if case != "cancel":
            assert any(e["type"] == "tool.end" and e["title"] == "ls" for e in events)
    finally:
        d.stop()

# An agent that stops reading must neither hold a send for ever nor keep the session from stopping.
from pullman import agent_driver
for limit in (.3, 60):
    d = make("stuck", f"stuck-{limit}")
    d.open(home)
    agent_driver.WRITE_TIMEOUT = limit
    failed = []
    def send():
        try:
            d.send("x" * 2000000)
        except AgentError as exc:
            failed.append(str(exc))
    sender = threading.Thread(target=send)
    sender.start()
    if limit == 60:
        time.sleep(.3)
        d.stop()
    sender.join(10)
    wait(d, "exited")
    d._proc.wait(10)
    ends = [(e["status"], e["error"], e.get("lost")) for e in d.history() if e["type"] == "turn.end"]
    assert failed == ["Antigravity disconnected"] and ends == [("failed", failed[0], True)], (failed, ends)
agent_driver.WRITE_TIMEOUT = 15

d = make("quit")
try:
    d.open(home)
    d.send("test")
    wait(d, "waiting_approval")
finally:
    d.stop()
assert d.state() == "exited", d.history()
end = next(e for e in d.history() if e["type"] == "turn.end")
assert end["status"] == "interrupted" and "error" not in end and "lost" not in end, end

# A process the agent started keeps the output open after the agent is gone.
for ends, status in ((AntigravityDriver.stop, "interrupted"), (lambda d: d._proc.kill(), "failed")):
    for prompted in (True, False):
        d = make("holds", f"holds-{status}-{prompted}")
        d.open(home)
        if prompted:
            d.send("test")
            wait(d, "waiting_approval")
        ends(d)
        wait(d, "exited")
        d._reader.join(5)
        turns = [e["status"] for e in d.history() if e["type"] == "turn.end"]
        assert turns == [status] * prompted and d.history()[-1].get("state") == "exited", d.history()

for ends in (AntigravityDriver.stop, lambda d: d._proc.kill()):
    d = make("quit", "full")
    d.open(home)
    try:
        d.steer("no turn yet")
        raise AssertionError("steered an idle session")
    except WrongTurn:
        pass
    # The page can pick the wrong command, and an idle session still takes the message.
    deliver(d, "test")
    wait(d, "waiting_approval")
    try:
        deliver(d, "during the turn")
        raise AssertionError("took a message during a turn")
    except AgentError as exc:
        assert "during a turn" in str(exc), exc
    with patch.object(d.log, "_keep", side_effect=OSError()):
        ends(d)
        d._reader.join(5)
        d._proc.wait(10)
    assert d.state() == "exited" and not d._turn, (d.state(), d._turn)
    try:
        deliver(d, "too late")
        raise AssertionError("took a message after the exit")
    except AgentError as exc:
        assert str(exc) == "Antigravity disconnected", exc
    try:
        d.steer("too late")
        raise AssertionError("steered an exited session")
    except WrongTurn:
        pass
    d.stop()

for case, reason in [
    ("expired", "Please sign in to Antigravity and try again."),
    ("broken", "Antigravity refused the prompt. Check your CLI and account."),
    ("refusal", "Antigravity declined to answer this prompt."),
]:
    d = make(case)
    try:
        d.open(home)
        d.send("test")
        wait(d, "idle")
        end = next(e for e in d.history() if e["type"] == "turn.end")
        assert end["status"] == "failed" and end["error"] == reason, end
        assert "private detail" not in str(d.history())
    finally:
        d.stop()

d = make("output")
try:
    d.open(home)
    d.send("test")
    wait(d, "idle")
    for item, printed, output in [("a", ["one", " two"], "one two"), ("b", ["draft"], "final")]:
        events = [e for e in d.history() if e.get("item") == item]
        assert [e["text"] for e in events if e["type"] == "tool.output"] == printed, events
        assert [e["output"] for e in events if e["type"] == "tool.end"] == [output], events
    assert [e["text"] for e in d.history() if e["type"] == "notice"] == [
        "Pullman could not read an Antigravity update."
    ]
    assert [e["status"] for e in d.history() if e["type"] == "turn.end"] == ["completed"]
finally:
    d.stop()

for case in ("change", "unknown"):
    prompts = home / f"{case}-prompts"
    os.environ["AGY_PROMPTS"] = str(prompts)
    board = Drivers({"antigravity": options(case)})
    d = board.launch(case, "antigravity", home, model="antigravity:neon",
        instructions="the brief").started()
    try:
        board.command(case, {"command":"send", "text":"test"})
        wait(d, "idle")
        assert not any(e["type"] == "approval.request" for e in d.history())
        if case == "unknown":
            board.command(case, {"command":"send", "text":"again"})
            wait(d, "idle")
            ends = [e["status"] for e in d.history() if e["type"] == "turn.end"]
            assert ends == ["completed", "completed"], ends
            sent = [[p["text"] for p in json.loads(x)] for x in prompts.read_text().splitlines()]
            assert sent == [["the brief", "test"], ["again"]], sent
            asked = [e["text"] for e in d.history() if e.get("role") == "user"]
            assert asked == ["test", "again"], asked
        if case == "change":
            assert not d.models()
            try:
                d.send("wrong model")
                raise AssertionError("model changed")
            except AgentError:
                pass
    finally:
        board.end(case)

del os.environ["AGY_PROMPTS"]

# The session's folder is granted when Antigravity takes extra folders, and again on a rejoin.
roots = home / "roots"
os.environ["AGY_ROOTS"] = str(roots)
def opened(driver):
    driver.stop()
    return json.loads(roots.read_text().splitlines()[-1])
def granting():
    d = AntigravityDriver("roots", **options("allow"), folder="/work/saved")
    d.open(home)
    return opened(d)
os.environ["AGY_ONE_ROOT"] = "1"
assert granting() == ["session/new", None]
del os.environ["AGY_ONE_ROOT"]
assert granting() == ["session/new", ["/work/saved"]]
again = opened(AntigravityDriver.reattach("roots", **options("resume")))
assert again == ["session/resume", ["/work/saved"]], again
# A record an older board saved names no folder. A Chat question never has one.
sessions.adopt("test")
for name, folders in (
    ("test-pr-7", [str(home / "state/artifacts/test-pr-7")]),
    ("test-ask-0123456789ab", None),
):
    save_meta(name, {"agent": "antigravity", "conversation": "antigravity:conv-17", "cwd": str(home)})
    EventLog(log_path(name)).append(name, "state", {"state": "idle"})
    again = opened(Drivers({"antigravity": options("resume")}).reattach(name))
    assert again == ["session/resume", folders], again
del os.environ["AGY_ROOTS"]

# A board restarted on a full disk rejoins, even when its log ends in a line cut short.
save_meta("full-disk", {"agent": "antigravity", "conversation": "antigravity:conv-17", "cwd": str(home)})
log = EventLog(log_path("full-disk"))
log.append("full-disk", "state", {"state": "idle"})
with log.path.open("a") as out:
    out.write('{"seq": 2, "type": "no')
with patch.object(EventLog, "_keep", side_effect=OSError()), patch.object(agent_driver, "write_json", side_effect=OSError()):
    d = AntigravityDriver.reattach("full-disk", **options("resume"))
    assert d.state() == "idle", d.history()
d.stop()
events = agent_driver.read_events(log.path)
assert [(e["seq"], e["state"]) for e in events] == [(1, "idle"), (2, "exited"), (3, "starting"), (4, "idle"), (5, "exited")], events
assert agent_driver.load_meta("full-disk")["model"] == "antigravity:neon"

# Simulate a crash with a permission still open. Rejoin without a new prompt.
log = EventLog(log_path("allow"))
log.append("allow", "approval.request", {"request": "old"})
log.append("allow", "state", {"state":"waiting_approval"})
board = Drivers({"antigravity": options("resume")})
d = board.reattach("allow")
assert not board.asked("allow")
assert board.describe("allow")["model"] == "antigravity:neon"
try:
    board.command("allow", {"command":"send", "text":"next"})
    wait(d, "idle")
    assert [e["text"] for e in d.history() if e["type"] == "message"] == ["test", "Hello there", "next"]
finally:
    d.stop()
assert AntigravityDriver("unopened").history() == []
try:
    AntigravityDriver("unopened").aside("why", "t1")
    raise AssertionError("took a side question")
except AgentError as exc:
    assert str(exc) == "Antigravity takes no side questions", exc
# A board with no explicitly configured Google account never starts the local CLI.
pending = Drivers().launch("disabled", "antigravity", home)
try:
    pending.started()
    raise AssertionError("implicit login")
except AgentError as exc:
    assert "No Google account" in str(exc)
PY
then pass "Google model confirmation, approvals, cancellation, exit and resume"
else fail "Google driver"
fi
cp "$FIXTURES/fake-agy.sh" "$PULLMAN_TEST_HOME/bin/agy"
chmod +x "$PULLMAN_TEST_HOME/bin/agy"
if PYTHONPATH="$BOARD" GEMINI_API_KEY=unused GOOGLE_API_KEY=unused AGY_ADC_AUTH=true python3 - <<'PY'
import json, os, time
from pathlib import Path
from unittest.mock import patch
from pullman import accounts, agents, backends, sessions, settings, state, todos, workflow, work_facts
from pullman.accounts import sign_ins
from pullman.accounts.antigravity import usage_of
from pullman.actions import whats_left, work
from pullman.actions.common import ActionError
from pullman.agent_driver import AgentError
from pullman.drivers import Drivers

home = Path.home().resolve()
state.adopt(home / "google")
sessions.adopt("test")
key = "antigravity"
# Only `agy` is on the PATH here, and the board still offers Claude.
assert agents.installed() == (agents.CLAUDE, key), agents.installed()
assert not any(c["agent"] == key for c in settings.model_choices())
flow = sign_ins.SignIns()
def until(test):
    end = time.monotonic() + 6
    while not test() and time.monotonic() < end:
        time.sleep(.02)
    assert test(), flow.shown()
with patch("webbrowser.open", return_value=True):
    flow.start(key, None)
    until(lambda: flow.shown()["takes_code"])
    assert flow.shown()["url"].startswith("https://accounts.google.com/")
    assert flow.paste("example-code")
    until(lambda: flow.shown()["step"] == "done")
flow.close()
account = accounts.current(key)
assert account.email == "demo@example.com"
usage = accounts.check(account).usage
assert len(usage.limits) == 1 and usage.limits[0].used_percentage == 25
assert usage.limits[0].resets_at > 0
valid = {"id": "gemini-weekly", "remaining_fraction": 0.5}
mixed = [None, "x", {}, {"buckets": {}}, {"buckets": [None, "x", {}, {"id": []}, {"id": {}}, valid]}]
read = usage_of({"status": "SUCCESS", "command": {"data": {"groups": mixed}}}, 7)
assert [(x.id, x.used_percentage) for x in read.limits] == [("seven_day", 50)], read
assert read.updated_at == 7
for code, expected, error in [
    ("1", accounts.SIGNED_OUT, "Sign in again to the linked Google account in Settings, Accounts."),
    ("3", accounts.UNKNOWN, "agy login --status failed with exit status 3. "
        "Check your Antigravity CLI installation."),
]:
    with patch.dict(os.environ, AGY_STATUS=code):
        report = accounts.check(account)
        assert (report.state, report.error) == (expected, error), report
try:
    accounts.add(key, lambda *_: None)
    raise AssertionError("duplicate account")
except accounts.AlreadyAdded:
    pass
assert not (home/"unexpected-agy").exists()
assert any(c["agent"] == key for c in settings.model_choices())
board = Drivers()
prompts = home / "card-prompts"
os.environ["AGY_PROMPTS"] = str(prompts)
roots = home / "card-roots"
os.environ["AGY_ROOTS"] = str(roots)
def prompted():
    return [[p["text"] for p in json.loads(x)] for x in prompts.read_text().splitlines()]
with patch.object(todos, "main_checkout", return_value=home):
    os.environ["AGY_CASE"] = "brief"
    result, name = work.todo_action(home, {"action":"add","model":"antigravity:neon",
        "prompt":"test","start":True}, prefix="/pr ", drivers=board)
    driver = board.get(name)
    until(lambda: driver.state() == "waiting_approval")
    assert board.describe(name)["agent"] == key
    # The driver contract names this gap: nothing adds a `pullman` command to the board's PATH.
    ran_in = (home/"agy-env").read_text().splitlines()
    assert ran_in == [os.environ["PATH"], str(home/"google")], ran_in
    assert [e["text"] for e in driver.history() if e["type"]=="message"][0] == "test"
    [[brief, asked]] = prompted()
    assert asked == "test" and str(home / "google" / "artifacts" / name) in brief, brief
    item = next(t for t in todos.load() if t.get("session") == name)
    assert workflow.claude_id(item["id"], "work") == "antigravity:conv-17"
    facts = work_facts.read([item])[item["id"]]
    assert facts["agent"] == key and facts["said"] == "Hello there"
    try:
        whats_left.check_card(item["id"])
        raise AssertionError("read a Google conversation as Claude's")
    except ActionError as exc:
        assert exc.status == 409 and "cannot read Google Antigravity" in str(exc), exc
    assert settings.clean_model("antigravity:neon") is None
    board.end(name)
    os.environ["AGY_CASE"] = "resume"
    work.todo_action(home, {"action":"start","id":item["id"]}, drivers=board)
    assert next(t for t in todos.load() if t["id"] == item["id"])["started_at"] > item["started_at"]
    until(lambda: board.get(name).state() == "idle")
    assert len([e for e in board.get(name).history() if e.get("role")=="user"]) == 1
    board.command(name, {"command":"send", "text":"next"})
    until(lambda: board.get(name).state() == "idle")
    assert prompted()[1:] == [["next"]], prompted()
    folder = [str(home / "google" / "artifacts" / name)]
    granted = [json.loads(x) for x in roots.read_text().splitlines()]
    assert granted == [["session/new", folder], ["session/resume", folder]], granted
    board.end(name)
    def start(case, **extra):
        os.environ["AGY_CASE"] = case
        wanted = {"action":"start","id":item["id"],**extra}
        return work.todo_action(home, wanted, drivers=board)[0].message
    # Only a conversation Google says is missing can start over, and only once that is confirmed.
    for case, gone in [("auth", False), ("gone", True)]:
        assert start(case).startswith("brought back")
        until(lambda: board.running(name) is None)
        assert work_facts.read([item])[item["id"]]["gone"] == gone, case
    try:
        start("allow")
        raise AssertionError("started over unasked")
    except ActionError as exc:
        assert exc.status == 409 and exc.retry, exc
    assert board.running(name) is None
    os.environ["AGY_SID"] = "conv-18"
    assert "started again from the prompt" in start("allow", again=True)
    until(lambda: board.get(name).state() == "waiting_approval")
    sent = [e["text"] for e in board.get(name).history() if e.get("role")=="user"]
    assert sent == ["test", "next", "test"], sent
    assert workflow.claude_id(item["id"], "work") == "antigravity:conv-18"
    assert not work_facts.read([item])[item["id"]]["gone"]
    board.end(name)
    # A terminal the card ran in before gives way once it ended, and is attached to while it runs.
    class Terminal(backends.PoolPolicy):
        def __init__(self, ended): self.held, self.ended, self.touched = True, ended, False
        def available(self): return True
        def exists(self, _name): return self.held
        def exited(self, _name): return self.ended
        def kill(self, _name): self.held = False
        def touch(self, _name): self.touched = True
    for ended, answer in [(True, "brought back"), (False, "already running")]:
        terminal = Terminal(ended)
        with patch.object(backends, "current", return_value=terminal):
            assert start("resume").startswith(answer)
            assert terminal.held != ended and terminal.touched != ended
            assert (board.running(name) is not None) == ended
            if ended:
                until(lambda: board.get(name).state() == "idle")
            board.end(name)
(home/"agy-login").write_text("other@example.com")
switched = ("Google switched accounts. Sign in to demo@example.com in Antigravity again, "
    "or remove this link and add the new account.")
report = accounts.check(account)
assert (report.state, report.error) == (accounts.SIGNED_OUT, switched), report
for refused in (lambda: accounts.sign_in_again(account, lambda *_: None),
        lambda: accounts.use(account), lambda: accounts.google_env(account)):
    try:
        refused()
        raise AssertionError("took another Google account for the linked one")
    except accounts.ProviderError as exc:
        assert str(exc) == switched, exc
assert accounts.current(key).email == "demo@example.com"
try:
    board.launch("changed", key, home).started()
    raise AssertionError("wrong Google account")
except AgentError as exc:
    assert "Google" in str(exc)
accounts.remove(account)
assert (home/"agy-login").exists() and not (home/"unexpected-agy").exists()
assert not accounts.listed(key)
PY
then pass "link Google, check quotas, launch and resume a task card, refuse identity changes and unlink"
else fail "Google subscription"
fi

if page_js - <<'JS'
function checkGoogle(ok, why) { if (!ok) throw new Error(why); }
const google = {id:"antigravity", label:"Google Antigravity", api_plan:"", accounts:[]};
HOST_ACCOUNTS = {present:true,data:{providers:[google]}};
checkGoogle(accountsPane().includes("shared by Antigravity"), "no shared login notice");
checkGoogle(accountsPane().includes('data-acct="add"') && !accountsPane().includes('data-acct="ways"'), "asks how you pay, with one way to");
google.in_use = "antigravity-123";
google.accounts.push({id:google.in_use, email:"demo@example.com", state:"ok"});
const pane = accountsPane();
checkGoogle(pane.includes('data-acct="remove"') && !pane.includes('data-acct="add"'), "link actions");
google.accounts[0] = {...google.accounts[0], state:"signed_out", error:"Google <switched> accounts."};
checkGoogle(accountsPane().includes("Google &lt;switched&gt; accounts."), "no way back from a switched login");
checkGoogle(accountsPane().includes(">Sign in again</button>"), "no sign-in for a signed-out login");
google.accounts[0].error = "Google switched accounts. Sign in to demo@example.com in Antigravity again.";
checkGoogle(accountsPane().includes(">Check again</button>") && !accountsPane().includes(">Sign in again</button>"), "a sign-in that cannot undo a switch");
checkGoogle(removeFold({name:"Google",provider:google.id}).includes("stay signed in"), "unlink");
const neon = {id:"antigravity:neon", label:"Gemini 4 Neon", agent:google.id, work_only:true};
boardModels = () => [neon];
checkGoogle(!modelOptions("", "Default").includes("Neon"), "Neon leaked to automated jobs");
checkGoogle(modelOptions("", "Default", [neon]).includes("Neon"), "no Neon on task cards");
checkGoogle(agentModels(google.id,neon.id)[0][1] === neon.label, "wrong model");
boardModels = () => [];
renderModels(neon.id);
checkGoogle(el("todo-model").innerHTML.includes('value="antigravity:neon" selected disabled'), "lost unlinked model");
el("todo-model").value = neon.id;
renderModels();
checkGoogle(composeAgent() === google.id && el("todo-model").innerHTML.includes("Neon"), "poll lost model");
renderModels("codex:gpt-x");
checkGoogle(el("todo-model").innerHTML.includes('value="codex:gpt-x" selected disabled'), "lost unlisted Codex model");
el("todo-model").value = "codex:gpt-x";
checkGoogle(composeAgent() === "codex", "wrong agent for an unlisted Codex model");
el("todo-model").value = neon.id;
workPrefixCommand = () => "/pr";
TODO_CMD = "/pr";
checkGoogle(composePrompt("Hello").prompt === "Hello", "extra prefix");
const idle = {id:"1", session:"work-1"};
for (const [agent, offered] of [["claude", true], [google.id, false]]) {
  WORK_CARDS = {1:{facts:{agent}}};
  checkGoogle(canAskWhatsLeft(idle) === offered, `What's left? on an idle ${agent} card`);
}
JS
then pass "Accounts explains the shared login and only Tasks offers Neon"
else fail "Google page controls"
fi
finish
