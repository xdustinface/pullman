#!/usr/bin/env bash
# The agent driver: the contract in docs/agent-driver.md, the per-session event log, the
# recorded Codex fixtures against the installed Codex's schema, the Codex driver against a fake
# app-server that replays those fixtures, and the Claude host and driver against a fake `claude`.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

# A short state directory, since the Claude host's socket lives in it and macOS caps a socket
# path near 104 bytes. Any host a failed probe left running is stopped on the way out.
AGENT_STATE="$(cd "$(mktemp -d /tmp/pullman-agent.XXXXXX)" && pwd -P)"
export AGENT_STATE
on_exit 'pkill -f "agenthost --state-dir $AGENT_STATE" 2>/dev/null; rm -rf "$AGENT_STATE"'

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$HARNESS
$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

# Every probe shares one state directory, so a later probe is a board restarted on it.
HARNESS='
import contextlib, io, json, os, pathlib, subprocess, sys, time
from pullman import agent_driver, agents, claude_driver, codex_driver, efforts, state
from pullman.agent_driver import AgentError, DECISIONS
from pullman.claude_driver import ClaudeDriver
from pullman.codex_driver import CodexDriver

home = pathlib.Path(os.environ["PULLMAN_TEST_HOME"])
state.adopt(pathlib.Path(os.environ["AGENT_STATE"]))
SCRIPTS = pathlib.Path(os.environ["FIXTURES"]) / "codex-app-server"
RECORD = home / "sent.ndjson"
TH = "0b9e6a52-3c1d-7e4f-9a2b-5c8d7e6f1a20"
T1, T3 = "0b9e6a52-4d2e-7f50-8b3c-6d9e8f7a2b31", "0b9e6a52-6f40-7172-8d5e-8f1a0b9c4d53"
UNLOADS = {"thread_unload_delay_secs": codex_driver.UNLOAD_DELAY}
CMD = "/bin/zsh -lc '"'"'just test'"'"'"
# The Codex account every test home has, which a Codex conversation runs on.
ACCOUNT = agents.accounts_root() / "accounts/codex" / os.environ["PULLMAN_TEST_CODEX_ACCOUNT"]

def argvs(script, refuse=False, then_exit=False):
    """Points both of the driver commands at the fake, replaying `script`."""
    RECORD.unlink(missing_ok=True)
    path = script if isinstance(script, pathlib.Path) else SCRIPTS / (script + ".ndjson")
    fake = [sys.executable, os.environ["FIXTURES"] + "/codex-app-server.py", str(path), "--record", str(RECORD)]
    fake += ["--then-exit"] if then_exit else []
    return {"proxy_argv": fake + ["--ws"] + (["--refuse"] if refuse else []), "stdio_argv": fake, "timeout": 5,
            "home": str(ACCOUNT)}

def sent():
    return [json.loads(line) for line in RECORD.read_text().splitlines()] if RECORD.exists() else []

def request(method):
    return next(m for m in sent() if m.get("method") == method)

def asked(method):
    return [m["params"] for m in sent() if m.get("method") == method]

def answer(rpc_id):
    return next(m for m in sent() if m.get("id") == rpc_id and "method" not in m)

def left_by_a_board(session):
    """Leaves `session` as a board that went away holds it: idle on the thread after turn.ndjson."""
    agent_driver.save_meta(session, {"agent": "codex", "conversation": "codex:" + TH, "cwd": str(WORK), "model": None, "mode": {},
                                     "home": str(ACCOUNT)})
    log = agent_driver.EventLog(agent_driver.log_path(session))
    log.append(session, "turn.end", {"turn": T1, "status": "completed"})
    log.append(session, "state", {"state": "idle"})

def spawn_and_leave(session, story=None):
    """Leaves `session` as a board that went away holds it: a turn ended while its subagent runs on.

    The lines of `story` stand in for the ones that start the subagent.
    """
    lines = (SCRIPTS / "subagent.ndjson").read_text().splitlines()
    started = max(i for i, line in enumerate(lines) if '"'"'"kind":"started"'"'"' in line)
    script = home / "spawn-and-leave.ndjson"
    begun = lines[: started + 1] if story is None else lines[: started - 1] + story
    script.write_text("\n".join(begun + lines[-2:]) + "\n")
    driver = CodexDriver(session, **argvs(script))
    driver.open(WORK)
    driver.send("Spawn one subagent.")
    wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
    driver.detach()
    return driver.log.seq

def wait_for(driver, what, test):
    end = time.time() + 60
    while time.time() < end:
        for event in driver.history():
            if test(event):
                return event
        time.sleep(0.02)
    raise SystemExit("never saw " + what + " in " + repr([e["type"] for e in driver.history()]))

def of(driver, kind, after=0):
    return [e for e in driver.history(after) if e["type"] == kind]

def aside(driver, text, thread="t1"):
    """Asks `text` on the side and returns its answer, or the error in its place."""
    before = driver.history()[-1]["seq"]
    driver.aside(text, thread)
    asked = wait_for(driver, "the side question", lambda e: e["seq"] > before and e.get("question") == text)
    told = wait_for(driver, "its answer", lambda e: e["type"] == "aside" and e["aside"] == asked["aside"] and "question" not in e)
    if asked["thread"] != thread or told["thread"] != thread:
        raise SystemExit("the thread reads " + repr((asked, told)))
    return told.get("answer") or {"error": told["error"]}

def refused_aside(driver, text, thread="t1"):
    try:
        driver.aside(text, thread)
    except AgentError as exc:
        return str(exc)
    raise SystemExit("took the side question " + repr((text, thread)))

DOING, STILL = "Running the test suite, to see whether the retry holds.", "Yes, 12 tests so far."

def settled(driver, want):
    """Returns the state once it reads `want`, or after 60 s.

    The Claude driver learns a state over its socket, a moment after the host logs it.
    """
    end = time.time() + 60
    while driver.state() != want and time.time() < end:
        time.sleep(0.02)
    return driver.state()

CLAUDE = pathlib.Path(os.environ["FIXTURES"]) / "claude-stream"
SID = "5e55a0d1-0001-4abc-8def-000000000001"
WORK = home / "work"
WORK.mkdir(exist_ok=True)

def fake(script, *flags):
    """Points the Claude driver at the fake `claude`, replaying `script`."""
    RECORD.unlink(missing_ok=True)
    claude = [sys.executable, os.environ["FIXTURES"] + "/claude-stream.py", str(CLAUDE / (script + ".ndjson"))]
    return {"claude": claude + ["--record", str(RECORD), *flags], "timeout": 5}

def argv():
    return next(m["argv"] for m in sent() if "argv" in m)

def flag(args, name):
    return args[args.index(name) + 1] if name in args else None

def answered(request):
    return next(m["response"]["response"] for m in sent() if m.get("type") == "control_response" and m["response"]["request_id"] == request)

def controls(subtype):
    return [m["request"] for m in sent() if m.get("type") == "control_request" and m["request"]["subtype"] == subtype]

def transcript(cid, records=({},)):
    path = home / "home" / ".claude" / "projects" / "-work-rocket" / (cid + ".jsonl")
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in records))

def gone(session, pid):
    end = time.time() + 60
    while time.time() < end:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            return not agent_driver.socket_path(session).exists()
        time.sleep(0.05)
    return False
'

section "the contract"

probe "the doc names every event, state, command and decision the code knows" '
doc = (pathlib.Path(os.environ["ROOT"]) / "docs" / "agent-driver.md").read_text()
names = agent_driver.EVENTS + agent_driver.STATES + agent_driver.COMMANDS + DECISIONS
missing = [n for n in names if "`" + n + "`" not in doc]
if missing:
    raise SystemExit("the doc leaves out " + repr(missing))
print("ok")'

probe "a page command reaches the driver method it names, and a bad one is refused" '
class Stub:
    agent, session = "stub", "rocket-pr-1"
    def __init__(self): self.calls = []
    def __getattr__(self, name):
        return lambda *args: self.calls.append((name,) + args) or name
stub = Stub()
for command in (
    {"command": "send", "text": "fix it", "skill": "check"},
    {"command": "steer", "text": "faster"}, {"command": "unqueue", "item": "m1"},
    {"command": "approve", "request": "0", "decision": "accept_session", "answers": {"q": "yes"}},
    {"command": "open", "cwd": "/work/rocket", "conversation": "codex:x"},
    {"command": "open", "cwd": "/work/rocket", "conversation": "codex:x", "effort": ""},
    {"command": "history", "after": 4},
    {"command": "set_model", "model": "codex"}, {"command": "set_effort", "effort": "high"}, {"command": "set_effort"},
    {"command": "set_mode", "mode": {"sandbox": "read-only"}},
    {"command": "interrupt"}, {"command": "background"}, {"command": "stop_workflow", "item": "toolu_1"},
    {"command": "stop_task", "item": "toolu_2"}, {"command": "aside", "text": "why", "thread": "t1"}, {"command": "detach"}, {"command": "stop"},
):
    agent_driver.dispatch(stub, command)
want = [
    ("send", "fix it", "check"), ("steer", "faster"), ("unqueue", "m1"), ("approve", "0", "accept_session", {"q": "yes"}),
    ("open", pathlib.Path("/work/rocket"), "codex:x", None, None, None),
    ("open", pathlib.Path("/work/rocket"), "codex:x", None, None, ""), ("history", 4), ("set_model", "codex"),
    ("set_effort", "high"), ("set_effort", None),
    ("set_mode", {"sandbox": "read-only"}), ("interrupt",), ("background",), ("stop_workflow", "toolu_1"), ("stop_task", "toolu_2"),
    ("aside", "why", "t1"), ("detach",), ("stop",),
]
if stub.calls != want:
    raise SystemExit(repr(stub.calls))
for bad in ({"command": "fly"}, {"command": "send"}, {"command": "unqueue"}, {"command": "stop_workflow"}, {"command": "stop_task"}, {"command": "aside", "text": "why"}, {"command": "approve", "request": "0", "decision": "maybe"}, {}):
    try:
        agent_driver.dispatch(stub, bad)
    except AgentError:
        continue
    raise SystemExit("accepted " + repr(bad))
if not isinstance(CodexDriver("rocket-pr-1", home=str(ACCOUNT)), agent_driver.AgentDriver):
    raise SystemExit("the Codex driver does not meet the AgentDriver protocol")
if not isinstance(ClaudeDriver("rocket-pr-1"), agent_driver.AgentDriver):
    raise SystemExit("the Claude driver does not meet the AgentDriver protocol")
print("ok")'

probe "the event log numbers on across a restart, skips a torn line and refuses an unsafe name" '
from unittest.mock import patch
path = home / "log-probe" / "s.ndjson"
log = agent_driver.EventLog(path)
for n in range(3):
    log.append("s", "notice", {"text": str(n)})
with path.open("a") as out:
    out.write("{\"seq\": 4, \"type\": \"no")
again = agent_driver.EventLog(path)
event = again.append("s", "state", {"state": "idle"})
if event["seq"] != 4 or [e["seq"] for e in again.read()] != [1, 2, 3, 4]:
    raise SystemExit("numbered " + repr([e["seq"] for e in again.read()]))
if [e["seq"] for e in again.read(after=2)] != [3, 4] or again.read()[-1]["state"] != "idle":
    raise SystemExit("read after 2: " + repr(again.read(after=2)))
# Only the end of a long log is read, so its number, turn and state can lie further back than that.
def lines(*events):
    return "".join(json.dumps({"seq": n, "at": n, "session": "s", **e}) + "\n" for n, e in enumerate(events, 1))
say = lambda text: {"type": "message", "role": "assistant", "text": text}
filler = "x" * (agent_driver.TAIL_READ // 3)
idle, start = {"type": "state", "state": "idle"}, {"type": "turn.start", "turn": "1"}
for case, (what, text, seq, state, turn) in enumerate((
    ("an empty log", "", 0, None, []),
    ("only a torn line", "{\"seq\": 9, \"ty", 0, None, []),
    ("a whole last line without its newline", lines(idle, start)[:-1], 2, "idle", [2]),
    ("a torn line longer than one read", lines(idle, start) + "{\"seq\": 3, \"text\": \"" + filler * 4, 2, "idle", [2]),
    ("a long latest turn", lines(idle, say("old"), start, *[say(filler)] * 9), 12, "idle", list(range(3, 13))),
    ("a long log without a state or a turn", lines(*[say(filler)] * 9), 9, None, list(range(1, 10))),
)):
    path = home / "log-probe" / (str(case) + ".ndjson")
    path.write_text(text)
    opened = agent_driver.EventLog(path)
    got = (opened.append("s", "notice", {"text": "next"})["seq"] - 1, agent_driver.last_state(agent_driver.newest_events(path, agent_driver.last_state)),
           [e["seq"] for e in agent_driver.last_turn(path)][:-1])
    if got != (seq, state, turn) or json.loads(path.read_text().splitlines()[-1])["seq"] != seq + 1:
        raise SystemExit(what + " reads as " + repr(got))
path = home / "log-probe" / "long.ndjson"
path.write_text(lines(*[say(filler)] * 20, idle))
with patch.object(agent_driver, "_parse_event", wraps=agent_driver._parse_event) as parsed:
    agent_driver.EventLog(path)
    if parsed.call_count > 4:
        raise SystemExit("opening a long log parsed " + str(parsed.call_count) + " lines")
path.write_text(lines(idle, say("\"type\":\"state\""), {"type": "tool.end", "output": "\"type\": \"state\""}, start))
tail = agent_driver.LiveTail(path, lambda line, start: agent_driver.line_type(line) in ("state", "turn.start"))
if [e["seq"] for e in tail.read()] != [1, 4] or tail.read():
    raise SystemExit("a read of two types of event took others, or left some for the next read")
for bad in ("../x", "", "a/b", ".hidden"):
    try:
        agent_driver.log_path(bad)
    except AgentError:
        continue
    raise SystemExit("took the session name " + repr(bad))
print("ok")'

section "the Codex driver against a fake app-server"

probe "a Codex workflow role hands every event to its listener and logs none" '
heard = []
role = CodexDriver("role-1", **argvs("turn"))
role.transient = True
def slow(event):
    heard.append(event["text"])
    if len(heard) == 1:
        # More than the queue of a logged session holds, all while the listener is busy.
        for n in range(1, codex_driver.PUBLICATION_LIMIT + 5):
            role._emit("notice", text=str(n))
role.listener = slow
role._emit("notice", text="0")
if heard != [str(n) for n in range(codex_driver.PUBLICATION_LIMIT + 5)] or agent_driver.log_path("role-1").exists():
    raise SystemExit("heard " + str(len(heard)) + " events")
print("ok")'

probe "a turn through the shared daemon reports its events, an approval and the usage" '
driver = CodexDriver("rocket-pr-7", **argvs("turn"))
cid = driver.open(WORK, model="codex:gpt-6-luna", mode={"approval_policy": "on-request", "sandbox": "workspace-write"}, effort="high")
if cid != "codex:" + TH or driver.transport != "proxy":
    raise SystemExit("opened " + cid + " over " + str(driver.transport))
driver.send("7", skill="check")
ask = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
if (ask["kind"], ask["title"], ask["turn"], ask["choices"]) != ("command", CMD, T1, list(DECISIONS)) or "outside the sandbox" not in ask["reason"]:
    raise SystemExit("asked " + repr(ask))
if driver.state() != "waiting_approval":
    raise SystemExit("waiting for an approval reads as " + driver.state())
driver.approve(ask["request"], "accept")
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
states = [e["state"] for e in of(driver, "state")]
if states != ["idle", "working", "waiting_approval", "working", "idle"]:
    raise SystemExit("states " + repr(states))
messages = [(e["role"], e["text"]) for e in of(driver, "message")]
if messages != [("user", "$check 7"), ("assistant", "I'"'"'ll run the test suite first."), ("assistant", "All 12 tests pass.")]:
    raise SystemExit("messages " + repr(messages))
if [e.get("prompt") for e in of(driver, "turn.start")] != ["$check 7"]:
    raise SystemExit("started " + repr(of(driver, "turn.start")))
if "".join(e["text"] for e in of(driver, "message.delta")) != "I'"'"'ll run the test suite first.All 12 tests pass.":
    raise SystemExit("deltas " + repr(of(driver, "message.delta")))
start, end = of(driver, "tool.start")[0], of(driver, "tool.end")[0]
output = "".join(e["text"] for e in of(driver, "tool.output"))
if (start["kind"], start["title"]) != ("command", CMD) or (end["status"], end["exit_code"]) != ("completed", 0) or output != end["output"]:
    raise SystemExit("the tool reads " + repr((start, end, output)))
tokens = [e for e in of(driver, "usage") if "tokens" in e]
if len(tokens) != 1 or tokens[0]["tokens"]["total"] != 16240 or tokens[0]["last"]["total"] != 16240 or tokens[0]["context_window"] != 258400:
    raise SystemExit("usage " + repr(tokens))
# The read at open takes the account meter of several, and Codex reports the weekly window in its primary slot.
week = lambda used: {"plan": "pro", "seven_day": {"used_percentage": used, "resets_at": 1796888508}}
limits = [e["limits"] for e in of(driver, "usage") if "limits" in e]
if limits != [week(7.0), week(8.0)] or "params" in request("account/rateLimits/read"):
    raise SystemExit("limits " + repr(limits))
if [(e["request"], e["decision"]) for e in of(driver, "approval.resolved")] != [(ask["request"], "accept")]:
    raise SystemExit("resolved " + repr(of(driver, "approval.resolved")))
if [e["status"] for e in of(driver, "turn.end")] != ["completed"] or driver.turn is not None:
    raise SystemExit("the turn did not end")
if [e["seq"] for e in driver.history()] != list(range(1, len(driver.history()) + 1)):
    raise SystemExit("the log is not numbered in order")
start_params, turn_params = request("thread/start")["params"], request("turn/start")["params"]
if start_params != {"cwd": str(WORK), "model": "gpt-6-luna", "approvalPolicy": "on-request", "sandbox": "workspace-write", "config": {**UNLOADS, "model_reasoning_effort": "high"}}:
    raise SystemExit("thread/start " + repr(start_params))
if turn_params["input"][0]["text"] != "$check 7" or turn_params["effort"] != "high" or turn_params["sandboxPolicy"] != {"type": "workspaceWrite"}:
    raise SystemExit("turn/start " + repr(turn_params))
if answer(0) != {"id": 0, "result": {"decision": "accept"}} or {"pong": "are you there"} not in sent():
    raise SystemExit("sent " + repr(sent()))
proc = driver._proc
driver.detach()
if proc.poll() is None or driver.state() == "exited":
    raise SystemExit("a detach left the proxy running or ended the conversation")
meta = agent_driver.load_meta("rocket-pr-7")
if abs(meta.pop("opened_at") - time.time()) > 60 or meta.pop("home", "") != str(ACCOUNT) or meta != {"agent": "codex", "conversation": cid, "cwd": str(WORK), "model": "codex:gpt-6-luna", "effort": "high", "mode": {"approval_policy": "on-request", "sandbox": "workspace-write"}, "env": {}, "subagents": {}}:
    raise SystemExit("meta " + repr(meta))
print("ok")'

probe "a side question to Codex goes to a copy without tools, and the running turn never hears of it" '
driver = CodexDriver("rocket-as-1", **argvs("aside"))
driver.open(WORK, model="codex:gpt-6-luna", mode={"approval_policy": "on-request", "sandbox": "workspace-write"}, effort="high")
driver.send("7", skill="check")
wait_for(driver, "the first message", lambda e: e["type"] == "message" and e["role"] == "assistant")
if (first := aside(driver, "What are you doing?")) != DOING or (then := aside(driver, "Still?")) != STILL:
    raise SystemExit("answered " + repr((first, then)))
if (failed := aside(driver, "Alone", "t2")) != {"error": "You have hit your usage limit."}:
    raise SystemExit("a failed answer reads " + repr(failed))
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
if [e["state"] for e in of(driver, "state")] != ["idle", "working", "idle"] or of(driver, "notice") or of(driver, "approval.request"):
    raise SystemExit("the session heard of it: " + repr(driver.history()))
if [e["text"] for e in of(driver, "message")] != ["$check 7", "I'"'"'ll run the test suite first.", "All 12 tests pass."] or len(of(driver, "turn.start")) != 1:
    raise SystemExit("the conversation holds " + repr(of(driver, "message")))
for fork in asked("thread/fork"):
    if {k: fork.get(k) for k in ("threadId", "ephemeral", "excludeTurns", "sandbox", "approvalPolicy")} != {"threadId": TH, "ephemeral": True, "excludeTurns": True, "sandbox": "read-only", "approvalPolicy": "never"}:
        raise SystemExit("copied with " + repr(fork))
    if not codex_driver.SIDE_CONFIG.items() <= fork["config"].items():
        raise SystemExit("the copy keeps tools: " + repr(fork["config"]))
    if fork["config"].get("mcp_servers") != {"docs.search": {"enabled": False}}:
        raise SystemExit("the copy keeps its MCP servers: " + repr(fork["config"]))
words = [p["input"][0]["text"] for p in asked("turn/start") if p["threadId"] != TH]
if not words[0].endswith("\n\nSide question: What are you doing?") or "Earlier" in words[0] + words[2]:
    raise SystemExit("asked " + repr(words))
if "Earlier side question: What are you doing?\nYour answer: " + DOING not in words[1]:
    raise SystemExit("the follow-up knows nothing of the first: " + repr(words[1]))
if "error" not in answer(7) or len(asked("thread/unsubscribe")) != 3:
    raise SystemExit("the copy was let ask, or was kept: " + repr(sent()))
driver.stop()
if "no agent running" not in (why := refused_aside(driver, "Gone?")):
    raise SystemExit("asked an exited session: " + why)
print("ok")'

probe "Codex takes one side question at a time, and each one gets an end" '
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
turn = (SCRIPTS / "turn.ndjson").read_text().splitlines()
limits = next(i for i, line in enumerate(turn) if json.loads(line)["msg"].get("method") == "account/rateLimits/read")
read = {"dir": "out", "msg": {"id": 89, "method": "config/read", "params": {}}}
config = {"dir": "in", "msg": {"id": 89, "result": {"config": {}, "origins": {}}}}
ask = {"dir": "out", "msg": {"id": 90, "method": "thread/fork", "params": {}}}
def opened(session, *then, then_exit=False):
    script = home / (session + ".ndjson")
    script.write_text("\n".join([*turn[: limits + 2], *map(json.dumps, then)]) + "\n")
    driver = CodexDriver(session, **argvs(script, then_exit=then_exit))
    driver.open(WORK)
    return driver
driver = opened("rocket-as-2", read, config, ask)
driver.aside("One", "t1")
if "still being answered" not in (why := refused_aside(driver, "Two")) or "not a thread" not in (bad := refused_aside(driver, "Two", "a b")):
    raise SystemExit("refused with " + why)
driver.stop()
if "error" not in wait_for(driver, "the end of the question", lambda e: e["type"] == "aside" and "question" not in e):
    raise SystemExit("a question survived its session: " + repr(of(driver, "aside")))
driver = opened("rocket-as-3", read, config, ask, {"dir": "in", "msg": {"id": 90, "error": {"code": -32600, "message": "no rollout found for thread id " + TH}}})
if aside(driver, "Early") != {"error": "Codex can be asked here once it has had a message"}:
    raise SystemExit("a conversation without a message reads " + repr(of(driver, "aside")))
driver.stop()
driver = opened("rocket-as-7", read, {"dir": "in", "msg": {"id": 89, "error": {"code": -32600, "message": "bad config"}}})
if "bad config" not in aside(driver, "Which servers?")["error"] or asked("thread/fork"):
    raise SystemExit("copied with its MCP servers unknown: " + repr(of(driver, "aside")))
driver.stop()
for n, result in enumerate(([], {"thread": {"id": "copy"}})):
    driver = opened(f"rocket-as-6{n}", read, config, ask, {"dir": "in", "msg": {"id": 90, "result": result}})
    if "did not name the copy" not in (unnamed := aside(driver, "Which copy?"))["error"]:
        raise SystemExit("a malformed copy reads " + repr(unnamed))
    driver.stop()
copied = {"dir": "in", "msg": {"id": 90, "result": {"thread": {"id": "0b9e6a52-3c1d-7e4f-9a2b-5c8d7e6f1b01"}}}}
begin = {"dir": "out", "msg": {"id": 91, "method": "turn/start", "params": {}}}
begun = {"dir": "in", "msg": {"id": 91, "result": {"turn": {"id": T3}}}}
driver = opened("rocket-as-8", read, config, ask, copied, begin, begun, then_exit=True)
if "the proxy stopped" not in (lost := aside(driver, "Still there?"))["error"] or driver._aside_lock.locked():
    raise SystemExit("a lost connection left the question " + repr(lost))
driver.stop()
left_by_a_board("rocket-as-4")
log = agent_driver.EventLog(agent_driver.log_path("rocket-as-4"))
log.append("rocket-as-4", "aside", {"aside": "a1", "thread": "t1", "question": "Done?"})
log.append("rocket-as-4", "aside", {"aside": "a1", "thread": "t1", "answer": "Yes"})
log.append("rocket-as-4", "aside", {"aside": "a2", "thread": "t1", "question": "Cut off?"})
driver = CodexDriver("rocket-as-4", **argvs("resume"))
driver.open(WORK, "codex:" + TH)
ends = [(e["aside"], "error" in e) for e in of(driver, "aside") if "question" not in e]
if ends != [("a1", False), ("a2", True)]:
    raise SystemExit("a restarted board left " + repr(of(driver, "aside")))
driver.stop()
print("ok")'

probe "a level cleared on Codex becomes the one its config or else the model starts at, sent like any other" '
lines = (SCRIPTS / "models.ndjson").read_text().splitlines()
hello = next(i for i, line in enumerate(lines) if json.loads(line)["msg"].get("method") == "model/list")
def listed():
    """Returns the steps that list the models, with two malformed entries ahead of the real ones."""
    steps = [json.loads(line) for line in lines[hello : hello + 4]]
    steps[1]["msg"]["result"]["data"][:0] = ["gpt-6-luna", {"model": 6}]
    return steps
def script_of(*configs):
    """Writes a script that answers config/read with each of `configs`. It lists the models after an empty one and at the end."""
    steps = [json.loads(line) for line in lines[:hello]]
    for n, config in enumerate(configs):
        steps += [{"dir": "out", "msg": {"id": 50 + n, "method": "config/read", "params": {}}},
                  {"dir": "in", "msg": {"id": 50 + n, "result": {"config": config, "origins": {}}}}]
        steps += [] if config.get("model_reasoning_effort") else listed()
    steps += listed()
    path = home / "own-effort.ndjson"
    path.write_text("\n".join(json.dumps(s) for s in steps) + "\n")
    return path
driver = CodexDriver("rocket-ef-1", **argvs(script_of({"model_reasoning_effort": "high"}, {"model": "gpt-6-terra"}, {}, {"model_reasoning_effort": "High"})))
driver._connect(None)
for want in ("high", "low", "low"):
    driver.set_effort("max")
    driver.set_effort(None)
    if driver.effort != want or driver._settings(False).get("effort") != want:
        raise SystemExit("cleared to " + repr(driver.effort) + ", not " + want)
try:
    driver.set_effort(None)
    raise SystemExit("took a level a reattach would refuse: " + repr(driver.effort))
except AgentError as exc:
    if "High" not in str(exc) or driver.effort != "low":
        raise SystemExit("refused with " + str(exc) + " at " + repr(driver.effort))
found = [model["id"] for model in driver.models()]
if found != ["codex:gpt-6-luna", "codex:gpt-6-terra"]:
    raise SystemExit("listed " + repr(found) + " beside malformed entries")
driver.stop()
print("ok")'

probe "a thread still opens, at its last level, when the default one cannot be read" '
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
opened = next(i for i, line in enumerate(lines) if json.loads(line)["msg"].get("method") == "thread/resume")
refusal = [{"dir": "out", "msg": {"id": 50, "method": "config/read", "params": {}}},
           {"dir": "in", "msg": {"id": 50, "error": {"code": -32600, "message": "bad config"}}}]
script = home / "no-own-effort.ndjson"
script.write_text("\n".join([*lines[:opened], *map(json.dumps, refusal), *lines[opened:]]) + "\n")
left_by_a_board("rocket-ef-2")
driver = CodexDriver("rocket-ef-2", **argvs(script))
if driver.open(WORK, "codex:" + TH, effort="") != "codex:" + TH:
    raise SystemExit("opened " + repr(driver.thread))
if request("thread/resume")["params"]["config"] != UNLOADS or driver.effort is not None:
    raise SystemExit("resumed with " + repr(request("thread/resume")))
if not any("bad config" in e["text"] and "keeps its last one" in e["text"] for e in of(driver, "notice")):
    raise SystemExit("the kept level went unexplained: " + repr(of(driver, "notice")))
driver.stop()
print("ok")'

probe "Later reaches Codex as a fresh turn after the active one finishes" '
from pullman import backlog, drivers, sessions
from pullman.actions.work import BacklogAutosend
import threading
sessions.adopt("rocket")
state.adopt(home / "later-state")
name = "rocket-work-abc123"
board = drivers.Drivers()
sent_event = threading.Event()
auto = BacklogAutosend(board, lambda session: sent_event.set(), delay=0.05)
board.observers.append(auto.heard)
lines = (SCRIPTS / "turn.ndjson").read_text().splitlines()
next_turn = next(i for i, line in enumerate(lines) if json.loads(line)["msg"].get("method") == "turn/start")
script = home / "later.ndjson"
script.write_text("\n".join(lines + lines[next_turn:next_turn+2]) + "\n")
driver = CodexDriver(name, **argvs(script))
board.add(name, driver)
driver.open(WORK)
driver.send("first")
ask = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
backlog.add("work-abc123", "follow up")
driver.approve(ask["request"], "accept")
if not sent_event.wait(3) or asked("turn/steer") or [p["input"][0]["text"] for p in asked("turn/start")] != ["first", "follow up"]:
    raise SystemExit("sent " + repr(asked("turn/start")))
data = backlog.load("work-abc123")
if data["items"] or [(m["prompt"], m.get("turn")) for m in data["sent"]] != [("follow up", T1)]:
    raise SystemExit("backlog " + repr(data))
driver.detach()
print("ok")'

probe "Codex lists background commands across pages and stops only the selected item in this thread" '
from pullman import drivers
lines = (SCRIPTS / "turn.ndjson").read_text().splitlines()
opened = next(i for i, line in enumerate(lines) if json.loads(line)["msg"].get("method") == "turn/start")
steps = lines[:opened]
def rpc(action, result):
    key = len(steps)
    steps.append(json.dumps({"dir": "out", "msg": {"id": key, "method": "thread/backgroundTerminals/" + action}}))
    steps.append(json.dumps({"dir": "in", "msg": {"id": key, "result": result}}))
first = {"processId": "7", "itemId": "build", "command": "make"}
second = {"processId": "9", "itemId": "check", "command": "make check"}
rpc("list", {"data": [first], "nextCursor": "more"})
rpc("list", {"data": [second]})
rpc("list", {"data": [first, second]})
rpc("terminate", {"terminated": True})
rpc("list", {"data": []})
rpc("list", {"data": []})
rpc("list", {"data": []})
script = home / "commands.ndjson"
script.write_text("\n".join(steps) + "\n")
driver = CodexDriver("rocket-pr-321", **argvs(script))
driver.open(WORK)
board = drivers.Drivers()
board.add(driver.session, driver)
from pullman.server import BoardServer
server = BoardServer.__new__(BoardServer)
server.drivers = board
server.service_actions()
tasks = wait_for(driver, "background commands", lambda e: e["type"] == "tasks")["tasks"]
if [(t["item"], t["title"], t["kind"]) for t in tasks] != [("build", "make", "command"), ("check", "make check", "command")]:
    raise SystemExit("listed " + repr(tasks))
if asked("thread/backgroundTerminals/list")[1] != {"threadId": TH, "limit": codex_driver.TASK_PAGE, "cursor": "more"}:
    raise SystemExit("lost the next page")
board.command(driver.session, {"command": "stop_task", "item": "check"})
if asked("thread/backgroundTerminals/terminate") != [{"threadId": TH, "processId": "9"}]:
    raise SystemExit("stopped the wrong command")
driver._next_task_poll = 0
server.service_actions()
wait_for(driver, "natural completion", lambda e: e["type"] == "tasks" and not e["tasks"])
driver.stop_task("check")
try:
    driver.stop_task("another-thread")
    raise SystemExit("accepted an unknown tool call")
except AgentError:
    pass
if [[t["item"] for t in e["tasks"]] for e in of(driver, "tasks")] != [["build", "check"], ["build"], []]:
    raise SystemExit("stale task list " + repr(of(driver, "tasks")))
driver.detach()
print("ok")'

probe "Codex task refresh survives transient failures, clears unsupported lists and respects exit" '
from unittest.mock import patch
driver = CodexDriver("rocket-pr-323", **argvs("turn"))
driver.open(WORK)
channel = driver._channel
task = {"kind": "command", "item": "a", "title": "build", "started": None}
driver._emit("tasks", tasks=[task])
driver._restore_pending()
def refresh():
    driver._next_task_poll = 0
    driver.poll_tasks()
    assert driver._tasks_lock.acquire(timeout=2)
    driver._tasks_lock.release()
with patch("threading.Thread.start", side_effect=RuntimeError()):
    refresh()
assert driver._tasks_due and driver._tasks == [task]
with patch.object(driver, "_background_terminals", side_effect=AgentError("timeout")):
    try:
        driver.stop_task("a")
        raise SystemExit("stopped a command it could not list")
    except AgentError:
        pass
    assert driver._tasks == [{**task, "stale": True}] and driver._tasks_due
    driver._publish_tasks(channel, [task])
    refresh()
assert driver._tasks == [{**task, "stale": True}]
with patch.object(driver.log, "_keep", side_effect=OSError()):
    refresh()
assert not driver._tasks and not driver._tasks_supported
assert of(driver, "tasks")[-1]["tasks"] == []
driver._remember_tasks(str(i) for i in range(2000))
assert len(driver._known_tasks) <= codex_driver.TASK_LIMIT * 4 and "0" not in driver._known_tasks
driver._child_states = {"a": "waiting_approval", "b": "waiting_input"}
driver._settle("working")
assert driver.state() == "waiting_input"
driver.listener = lambda event: driver._settle("exited") if event["type"] == "tasks" else None
driver._publish_tasks(channel, [task])
driver._settle("idle")
assert not driver._publish_tasks(channel, [task])
assert driver.history()[-1]["state"] == "exited"
driver.detach()
# A board that went away without an exit leaves its commands listed in the log.
driver.log.append(driver.session, "tasks", {"tasks": [{**task, "item": "old"}]})
driver = CodexDriver("rocket-pr-323", **argvs("turn"))
driver.open(WORK)
driver._known_tasks["old"] = None
driver._restore_pending()
assert of(driver, "tasks")[-1]["reset"] and not driver._tasks and "old" not in driver._known_tasks
driver.detach()
print("ok")'

probe "an unwritable log ends neither the Codex reader nor the report of its exit" '
from unittest.mock import patch
steps = (SCRIPTS / "turn.ndjson").read_text().splitlines()
began = next(i for i, line in enumerate(steps) if json.loads(line)["msg"].get("method") == "turn/started")
# A message the driver cannot handle, ahead of the rest of the turn.
steps.insert(began, json.dumps({"dir": "in", "msg": {"method": "turn/started", "params": ["odd"]}}))
script = home / "odd-message.ndjson"
script.write_text("\n".join(steps) + "\n")
driver = CodexDriver("rocket-full", **argvs(script, refuse=True))
driver.open(WORK)
with patch.object(driver.log, "_keep", side_effect=OSError()):
    driver.send("7", skill="check")
    ask = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
    if not any("could not read Codex" in e["text"] for e in of(driver, "notice")) or settled(driver, "waiting_approval") != "waiting_approval":
        raise SystemExit("asked as " + driver.state() + " after " + repr(of(driver, "notice")))
    driver._proc.kill()
    wait_for(driver, "the exit", lambda e: e.get("state") == "exited")
    ends = [(e["type"], e.get("request") or e.get("turn") or e.get("state")) for e in driver.log.read(ask["seq"])
            if e["type"] in ("approval.resolved", "turn.end") or e.get("state") == "exited"]
if ends != [("approval.resolved", ask["request"]), ("turn.end", T1), ("state", "exited")] or driver.state() != "exited" or driver.turn:
    raise SystemExit("the lost connection left " + repr((ends, driver.state(), driver.turn)))
print("ok")'

probe "a private Codex that never confirms an interrupt still leaves its turn ended in the log" '
def silent(*args, **kwargs): raise AgentError("Codex did not answer in time")
for transport, end, want in (("stdio", "stop", [("t", "interrupted")]), ("stdio", "detach", [("t", "interrupted")]),
                             ("proxy", "stop", []), ("proxy", "detach", [])):
    driver = CodexDriver("rocket-end-" + transport + "-" + end, **argvs("turn"))
    driver.open(WORK)
    driver.transport, driver.turn, driver._request = transport, "t", silent
    getattr(driver, end)()
    ends = [(e["turn"], e["status"]) for e in of(driver, "turn.end")]
    if ends != want or driver.turn:
        raise SystemExit(end + " over " + transport + " left " + repr((ends, driver.turn)))
# The daemon still lets go of a conversation whose interrupt it refused.
driver = CodexDriver("rocket-end-refused", **argvs("turn"))
driver.open(WORK)
asked = []
def refusing(method, *args, **kwargs):
    asked.append(method)
    if method == "turn/interrupt": raise AgentError("refused")
    return {"data": []}
driver.turn, driver._request = "t", refusing
driver.stop(hand_over=True)
if asked != ["turn/interrupt", "thread/unsubscribe", "thread/loaded/list"]:
    raise SystemExit("a refused interrupt cut the hand-over short: " + repr(asked))
print("ok")'

probe "the log holds what a question was answered with, without a secret answer or a declined one" '
from unittest.mock import Mock
from pullman.claude_driver import ClaudeSession
given = {"pick": ["A", "B"], "token": "s3cret"}
asked = {"questions": [{"id": "pick"}, {"id": "token", "isSecret": True}]}
for agent, want in (("codex", {"pick": ["A", "B"]}), ("claude", given)):
    name = "rocket-given-" + agent
    if agent == "codex":
        driver, held = CodexDriver(name, **argvs("turn")), (7, "item/tool/requestUserInput", asked)
    else:
        driver, held = ClaudeSession(name, **fake("turn")), {"tool_name": "AskUserQuestion", "input": {}}
    driver._send = Mock()
    for decision, answers in (("accept", given), ("decline", None)):
        driver._pending["r"] = held
        driver.approve("r", decision, answers)
    logged = [(e["decision"], e.get("answers")) for e in driver.log.read() if e["type"] == "approval.resolved"]
    if logged != [("accept", want), ("decline", None)]:
        raise SystemExit(agent + " logged " + repr(logged))
    if agent == "codex" and "s3cret" in repr(driver.log.read()):
        raise SystemExit("a secret answer reached the log")
print("ok")'

probe "an answer Codex or Claude did not take in time can be given again, and one to a lost agent is resolved" '
from unittest.mock import patch
from pullman.claude_driver import ClaudeSession
class Stuck:
    """A connection that takes nothing, or that breaks and so ends the session."""
    def __init__(self, driver, cut): self.driver, self.cut = driver, cut
    def send(self, *args):
        raise agent_driver.WriteCut("cut") if self.cut else TimeoutError("full")
for agent in ("codex", "claude"):
    for cut in (False, True):
        name = "rocket-answer-" + agent + str(int(cut))
        if agent == "codex":
            driver = CodexDriver(name, **argvs("turn"))
            driver.thread, held = TH, (7, "item/commandExecution/requestApproval", {"threadId": TH})
        else:
            driver = ClaudeSession(name, **fake("turn"))
            driver.conversation, held = "c", {"tool_name": "Bash", "input": {"command": "ls"}}
            driver.turn = "t"
        driver._state = "waiting_approval"
        driver._pending["r"] = held
        driver._channel = stuck = Stuck(driver, cut)
        resolved = lambda: [(e["request"], e["decision"]) for e in driver.log.read() if e["type"] == "approval.resolved"]
        with patch.object(sys.modules[type(driver).__module__], "end_child"), patch.object(codex_driver, "end_child_later"):
            try:
                driver.approve("r", "accept")
                raise SystemExit(agent + " took an answer it never got")
            except AgentError:
                pass
        if cut:
            if driver._pending or resolved() != [("r", None)] or driver.state() != "exited":
                raise SystemExit(agent + " lost with an answer under way left " + repr((driver._pending, resolved(), driver.state())))
            continue
        if driver._pending != {"r": held} or resolved() or driver.state() != "waiting_approval":
            raise SystemExit(agent + " no longer waits: " + repr((driver._pending, resolved(), driver.state())))
        took = []
        stuck.send = lambda *args: took.append(args[0])
        driver.approve("r", "accept")
        if len(took) != 1 or driver._pending or resolved() != [("r", "accept")]:
            raise SystemExit(agent + " answered again with " + repr((took, driver._pending, resolved())))
print("ok")'

probe "a slow listener hears every Codex event once and in order, with few held in memory" '
import threading
codex_driver.PUBLICATION_LIMIT = 3
driver = CodexDriver("rocket-slow", **argvs("turn"))
heard, gate = [], threading.Event()
def listen(event):
    heard.append(event["seq"])
    gate.wait(10)
driver.listener = listen
first = threading.Thread(target=driver._emit, args=("notice",), kwargs={"level": "info", "text": "0"})
first.start()
while not heard:
    time.sleep(0.01)
for n in range(1, 12):
    driver._emit("notice", level="info", text=str(n))
if heard != [1] or len(driver._publications) > 3:
    raise SystemExit("held " + repr((heard, len(driver._publications))))
gate.set()
first.join(10)
driver._emit("notice", level="info", text="last")
if heard != list(range(1, 14)):
    raise SystemExit("heard " + repr(heard))
print("ok")'

probe "a refused Codex open starts nothing and leaves the settings of the open conversation alone" '
driver = CodexDriver("rocket-keep", **argvs("turn"))
def refused(*args):
    try:
        driver.open(*args)
        raise SystemExit("opened with " + repr(args))
    except AgentError as exc:
        return str(exc)
if "not a directory" not in refused(home / "gone") or driver._proc is not None:
    raise SystemExit("started Codex for a checkout that is gone")
driver.open(WORK, model="codex:gpt-6-luna", mode={"sandbox": "read-only"})
held = driver.model, driver.mode, agent_driver.load_meta("rocket-keep")
refused(WORK, None, "codex:gpt-6-terra", {"sandbox": "workspace-write"}, "low")
refused(WORK, "codex:not-an-id", "codex:gpt-6-terra")
if held != (driver.model, driver.mode, agent_driver.load_meta("rocket-keep")) or driver.effort:
    raise SystemExit("a refused open left " + repr((driver.model, driver.mode, driver.effort)))
driver.detach()
driver.thread = None
def fails(*args, **kwargs):
    raise AgentError("no")
driver._request = fails
refused(WORK, None, "codex:gpt-6-terra", {"sandbox": "workspace-write"})
if held[:2] != (driver.model, driver.mode):
    raise SystemExit("a failed open left " + repr((driver.model, driver.mode)))
print("ok")'

probe "a turn that ended with its connection is corrected once Codex says it completed" '
driver = CodexDriver("rocket-lost", **argvs("turn"))
driver.thread = TH
for turn in ("done", "cut"):
    driver._emit("turn.end", turn=turn, status="failed", error="gone", lost=True)
answer = {"type": "agentMessage", "id": "m1", "text": "All set."}
driver._turns = lambda thread, known: iter([{"id": "cut", "status": "interrupted"}, {"id": "done", "status": "completed", "items": [answer]}])
for _ in range(2):
    driver._backfill()
ends = [(e["turn"], e["status"]) for e in of(driver, "turn.end")[2:]]
if ends != [("done", "completed")] or [e["text"] for e in of(driver, "message")] != ["All set."]:
    raise SystemExit("corrected to " + repr((ends, of(driver, "message"))))
print("ok")'

probe "a Codex turn that ends while it is looked up is not taken as running" '
driver = CodexDriver("rocket-adopt", **argvs("turn"))
driver.thread, driver._main_state = TH, "working"
driver._latest_turn = lambda *a, **kw: {"id": "late", "status": "inProgress"}
begin = driver._begin
def ends_meanwhile(turn, *rest):
    begin(turn, *rest)
    driver._ended.add(turn)
driver._begin = ends_meanwhile
driver.adopt_turn()
if driver.turn is not None:
    raise SystemExit("took the ended turn " + driver.turn)
# The next turn, started by the time the end is noticed, stays the running one.
class Ended(set):
    def __contains__(self, turn):
        if driver.turn == turn:
            driver.turn = "next"
            return True
        return False
driver._begin, driver._ended = begin, Ended()
driver.adopt_turn()
if driver.turn != "next":
    raise SystemExit("dropped the next turn for " + repr(driver.turn))
print("ok")'

probe "a Codex turn that ends before the reply to its start is not taken as running" '
lines = (SCRIPTS / "turn.ndjson").read_text().splitlines()
methods = [json.loads(line)["msg"].get("method") for line in lines]
start, began, ended = (methods.index(m) for m in ("turn/start", "turn/started", "turn/completed"))
script = home / "early-end.ndjson"
script.write_text("\n".join([*lines[: start + 1], lines[began], lines[ended], lines[start + 1]]) + "\n")
driver = CodexDriver("rocket-early-end", **argvs(script))
driver.open(WORK)
if driver.send("hello") != {"turn": T1} or driver.turn is not None:
    raise SystemExit("still running " + repr(driver.turn))
driver.detach()
print("ok")'

probe "Codex refuses incomplete listings and invalid stop confirmations" '
driver = CodexDriver("rocket-pr-322", **argvs("turn"))
driver.thread = TH
driver._state = "idle"
driver._channel = object()
for reply in ({}, {"turn": True}, {"turn": {"id": ""}}, {"turn": {"id": "a" * 257}}):
    driver._request = lambda *a, **kw: reply
    try:
        driver.send("hello")
        raise SystemExit("accepted malformed turn")
    except AgentError:
        pass
def never(*args, **kwargs):
    raise SystemExit("started a turn beside another")
driver._request = never
driver.turn = "running"
for held in (contextlib.nullcontext(), driver._sending):
    with held:
        try:
            driver.send("hello")
            raise SystemExit("took a prompt while a turn ran or started")
        except AgentError:
            driver.turn = None
import threading
steered, starting = [], threading.Event()
def slowly(method, params, on_result=None, **kwargs):
    if method == "turn/steer":
        steered.append(params["expectedTurnId"])
        return {}
    starting.set()
    time.sleep(0.2)
    on_result({"result": {"turn": {"id": "new"}}})
    return {"turn": {"id": "new"}}
driver._request = slowly
first = threading.Thread(target=driver.send, args=("hello",))
first.start()
starting.wait(5)
driver.steer("and this")
first.join(5)
if steered != ["new"]:
    raise SystemExit("steered into " + repr(steered))
# Only the turn Codex named in its reply starts with the prompt.
for turn in ("new", "elsewhere"):
    driver._on_notification("turn/started", {"threadId": TH, "turn": {"id": turn}})
if [(e["turn"], e.get("prompt")) for e in of(driver, "turn.start")] != [("new", "hello"), ("elsewhere", None)]:
    raise SystemExit("started " + repr(of(driver, "turn.start")))
# A prompt from elsewhere, sent while the state still reads idle.
driver.turn = None
starting.clear()
first = threading.Thread(target=driver.send, args=("hello",))
first.start()
starting.wait(5)
agent_driver.deliver(driver, "a button")
first.join(5)
if steered != ["new", "new"]:
    raise SystemExit("a prompt beside a starting turn went to " + repr(steered))
# A turn that ends while a message for it is under way leaves that message to start the next one.
class Refusing:
    """Answers each request by its method, with an error when the answer is one."""
    def __init__(self, ends): self.ends, self.asked = ends, []
    def __call__(self, method, params, on_result=None, **kwargs):
        self.asked.append(method)
        if method == "turn/steer":
            if self.ends:
                driver.turn = None
            raise codex_driver._Refused("no active turn to steer")
        return {"turn": {"id": "next"}}
driver._state = "working"
for ends, want in ((True, ["turn/steer", "turn/start"]), (False, ["turn/steer"])):
    driver.turn, driver._request = "old", Refusing(ends)
    try:
        agent_driver.deliver(driver, "late")
        refused_too = False
    except AgentError:
        refused_too = True
    if driver._request.asked != want or refused_too == ends:
        raise SystemExit("a refused message went on as " + repr((driver._request.asked, refused_too)))
driver._state = "idle"
driver.turn = None
row = {"processId": "7", "itemId": "build", "command": "x" * 5000}
for page in ({}, {"data": None}, {"data": 2}, {"data": ["bad"]}, {"data": [{}]},
             {"data": [row, row]}, {"data": [], "nextCursor": 1}, {"data": [row] * (codex_driver.TASK_LIMIT + 1)}):
    driver._request = lambda *a, **kw: page
    try:
        driver.background_commands()
        raise SystemExit("accepted malformed response")
    except AgentError:
        pass
driver._request = lambda method, *a, **kw: {"data": [row]} if method.endswith("/list") else {"terminated": "false"}
assert len(driver._background_terminals()[0]["command"]) == codex_driver.TASK_TITLE
try:
    driver.stop_task("build")
    raise SystemExit("accepted unconfirmed termination")
except AgentError as exc:
    assert "did not confirm" in str(exc), exc
    assert driver._tasks[0]["stale"] and driver._tasks_due
from pullman import drivers
board = drivers.Drivers()
board.add(driver.session, driver)
requests = []
def rpc(method, params, *, deadline):
    requests.append((method, params, deadline))
    if method.endswith("/list"):
        return {"data": [row, {**row, "itemId": "check", "processId": "9"}, {**row, "itemId": "later", "processId": "10"}]}
    return {"terminated": True}
driver._request = rpc
board.command(driver.session, {"command": "stop_task", "items": ["build", "check"]})
assert len(requests) == 3 and len({r[2] for r in requests}) == 1
assert {r[1]["processId"] for r in requests[1:]} == {"7", "9"}
assert [t["item"] for t in driver._tasks] == ["later"]
with driver._stop_lock:
    try:
        driver.stop_task("later")
        raise SystemExit("queued a second Stop")
    except AgentError:
        pass
print("ok")'

probe "a handover returns once the shared daemon let go of the conversation, and a plain stop does not wait" '
codex_driver.UNLOAD_POLL = 0.01
lines = (SCRIPTS / "turn.ndjson").read_text().splitlines()
opened = next(i for i, line in enumerate(lines) if json.loads(line)["msg"].get("method") == "account/rateLimits/read")
def asks(rpc_id, method, result):
    return [json.dumps({"dir": "out", "msg": {"id": rpc_id, "method": method, "params": {}}}),
            json.dumps({"dir": "in", "msg": {"id": rpc_id, "result": result}})]
script = home / "handover.ndjson"
script.write_text("\n".join([*lines[: opened + 2], *asks(90, "thread/backgroundTerminals/list", {"data": [{"processId": "1", "itemId": "a", "command": "make"}]}),
    *asks(91, "thread/unsubscribe", {}), *asks(92, "thread/loaded/list", {"data": [TH]}), *asks(93, "thread/loaded/list", {"data": []})]) + "\n")
driver = CodexDriver("rocket-ho-1", **argvs(script))
driver.open(WORK)
if driver.background_commands() != 1:
    raise SystemExit("a command left running was not counted")
driver.stop(hand_over=True)
if len(asked("thread/loaded/list")) != 2 or driver.state() != "exited":
    raise SystemExit("sent " + repr([m.get("method") for m in sent()]))
driver = CodexDriver("rocket-ho-2", **argvs("turn"))
driver.open(WORK)
driver.stop()
if asked("thread/loaded/list"):
    raise SystemExit("a plain stop waited for the daemon")
print("ok")'

probe "a conversation on an added account joins the server of that folder, also after a board restart" '
fake = home / "codex"
folder = agents.accounts_root() / "accounts/codex/codex-0a1b2c"
folder.mkdir(parents=True)
def program(script):
    words = argvs(script)
    fake.write_text("#!/bin/sh\necho \"$@ $CODEX_HOME ${CODEX_ACCESS_TOKEN-}\" >>" + str(home / "ran") + "\n"
        + "[ \"$2\" = proxy ] && exec " + " ".join(map(str, words["proxy_argv"])) + "\nexec " + " ".join(map(str, words["stdio_argv"])) + "\n")
    fake.chmod(0o755)
program("turn")
os.environ["CODEX_ACCESS_TOKEN"] = "another-login"
driver = CodexDriver("rocket-ac-1", codex=[str(fake)], home=str(folder), timeout=5)
driver.open(WORK)
opened = driver.opened_at
driver.detach()
program("resume")
again = CodexDriver.reattach("rocket-ac-1", codex=[str(fake)], timeout=5)
ran = (home / "ran").read_text().splitlines()
if [line.strip() for line in ran] != ["app-server proxy " + str(folder)] * 2:
    raise SystemExit("ran " + repr(ran))
if (driver.transport, again.home, again.opened_at) != ("proxy", str(folder), opened):
    raise SystemExit("reattached on " + repr((driver.transport, again.home, again.opened_at, opened)))
if any("could not be reached" in e["text"] for e in of(again, "notice")):
    raise SystemExit("its own server was reported as a problem: " + repr(of(again, "notice")))
again.stop()
del os.environ["CODEX_ACCESS_TOKEN"]
print("ok")'

probe "Codex lists the enabled skills of the conversation's directory once each, and again when they change" '
driver = CodexDriver("rocket-sk-1", **argvs("skills"))
saved = []
driver.listener = lambda e: e["type"] == "skills" and saved.append(agent_driver.offered_skills().get("codex"))
driver.open(WORK)
wait_for(driver, "the changed list", lambda e: e["type"] == "skills" and e["skills"][0]["name"] == "changelog" and len(saved) == 2)
skill =lambda name, said: {"name": name, "description": said, "kind": "skill"}
rest = [skill("skill-creator", "Create or update a skill"), skill("pages:write-page", "Create and edit content with native page tools")]
first = [skill("release-notes", "Draft release notes from the merged pull requests."), skill("plan", "Plan a change through a short interview, then file it as an issue."), *rest]
second = [skill("changelog", "Write the changelog entry for the change."), skill("plan", "Plan a change the way this repo does."), first[0], *rest]
if [e["skills"] for e in of(driver, "skills")] != [first, second]:
    raise SystemExit("listed " + repr(of(driver, "skills")))
# The list is saved before the event, so a listener reacting to it reads the new list.
if saved != [first, second]:
    raise SystemExit("saved " + repr(saved))
if asked("skills/list") != [{"cwds": [str(WORK)]}] * 2:
    raise SystemExit("asked " + repr(sent()))
# The board keeps the last list for the new prompt dialog, and skips one it cannot read.
agent_driver.skills_path("broken").write_text("{")
if agent_driver.offered_skills() != {"codex": second}:
    raise SystemExit("kept " + repr(agent_driver.offered_skills()))
driver.stop()
print("ok")'

probe "a restarted board reattaches with its picks, logs what it missed once, and answers every kind of request" '
from pullman import sessions
from pullman.actions import claude as launching, pr_sessions
sessions.adopt("rocket")
picked = lambda: [agent_driver.load_meta("rocket-pr-7").get(key) for key in ("model_picked", "effort_picked")]
def relaunched():
    """Returns the model and effort a relaunch takes for a conversation whose last turn ran on others."""
    last = launching.Launch("7", "main", "codex", WORK, "codex:" + TH, True, "codex:gpt-6-terra", "low")
    launch = pr_sessions.keep_settings(last, None)
    return launch.model, launch.effort
if picked() != [None, None] or relaunched() != ("codex:gpt-6-terra", "low"):
    raise SystemExit("a model and effort nobody switched to count as picked")
# This is what picking both on the page leaves.
agent_driver.save_meta("rocket-pr-7", {**agent_driver.load_meta("rocket-pr-7"), "model_picked": True, "effort_picked": True, "folder": "/work/saved"})
seen = agent_driver.EventLog(agent_driver.log_path("rocket-pr-7")).seq
driver = CodexDriver.reattach("rocket-pr-7", **argvs("resume"))
if request("thread/resume")["params"] != {"threadId": TH, "excludeTurns": True, "cwd": str(WORK), "runtimeWorkspaceRoots": [str(WORK), "/work/saved"], "model": "gpt-6-luna", "approvalPolicy": "on-request", "sandbox": "workspace-write", "config": {**UNLOADS, "model_reasoning_effort": "high"}}:
    raise SystemExit("resumed with " + repr(request("thread/resume")))
if picked() != [True, True] or relaunched() != ("codex:gpt-6-luna", "high"):
    raise SystemExit("a reattach forgot the picks: " + repr((picked(), relaunched())))
if [m["method"] for m in sent() if m.get("method") == "thread/turns/list"] != ["thread/turns/list"]:
    raise SystemExit("read the history past the last turn the log saw end")
fresh = driver.history(after=seen)
if fresh[0]["seq"] != seen + 1:
    raise SystemExit("the log restarted its numbering")
# The reply and the turn end also arrive live while the history is on its way.
said = [(e["role"], e["text"], bool(e.get("backfill"))) for e in fresh if e["type"] == "message"]
if said != [("assistant", "The changelog has a line for the fix.", False), ("user", "Also update the changelog.", True)]:
    raise SystemExit("logged the missed messages as " + repr(said))
# A missed item keeps the time Codex completed it, which Codex gives in milliseconds.
at = [e["at"] for e in fresh if e["type"] == "message" and e.get("backfill")]
if at != [1796650101.5]:
    raise SystemExit("logged the missed messages at " + repr(at))
# The turn began unheard, and its start is logged before the first of it that arrives live.
begun = [(e["type"], e.get("turn")) for e in fresh if e["type"] in ("turn.start", "message", "turn.end")]
if begun[0] != ("turn.start", "0b9e6a52-5e3f-7061-9c4d-7e0f9a8b3c42") or [k for k, _ in begun].count("turn.start") != 1:
    raise SystemExit("logged the missed start as " + repr(begun))
ends = [(e["turn"], e["status"], bool(e.get("backfill"))) for e in fresh if e["type"] == "turn.end"]
if ends != [("0b9e6a52-5e3f-7061-9c4d-7e0f9a8b3c42", "completed", False)]:
    raise SystemExit("logged the missed turn ends as " + repr(ends))
live_ends = lambda: [e for e in of(driver, "turn.end", seen) if not e.get("backfill")]
driver.send("Rename the flag to --fast.")
if picked() != [None, None]:
    raise SystemExit("a model and effort a turn started with still read as only picked")
asks = lambda: of(driver, "approval.request", seen)
wait_for(driver, "the file approval", lambda e: e["type"] == "approval.request" and e["seq"] > seen)
change = asks()[0]
if (change["kind"], change["choices"]) != ("file_change", list(DECISIONS)) or "sandbox" not in change["reason"]:
    raise SystemExit("file change " + repr(change))
driver.approve(change["request"], "accept_session")
wait_for(driver, "the question", lambda e: e["type"] == "approval.request" and e.get("kind") == "question")
question = asks()[1]
if question["questions"][0]["options"] != [{"label": "Keep it", "description": "Scripts using --quick still work."}, {"label": "Drop it", "description": "One name only."}] or driver.state() != "waiting_input":
    raise SystemExit("question " + repr(question) + " in " + driver.state())
try:
    driver.approve(question["request"], "accept")
except AgentError:
    pass
else:
    raise SystemExit("an answer without answers was sent")
driver.approve(question["request"], "accept", {"alias": "Keep it"})
wait_for(driver, "the permissions", lambda e: e["type"] == "approval.request" and e.get("kind") == "permissions")
grant = asks()[2]
if grant["permissions"] != {"network": {"enabled": True}} or grant["choices"] != ["accept", "accept_session", "decline"]:
    raise SystemExit("permissions " + repr(grant))
driver.approve(grant["request"], "accept")
wait_for(driver, "the partial reply", lambda e: e["type"] == "message.delta" and e["seq"] > seen)
driver.steer("Keep the help text short.")
try:
    driver.background()
except AgentError:
    pass
else:
    raise SystemExit("Codex took a move to the background")
driver.interrupt()
wait_for(driver, "the interrupted turn", lambda e: e["type"] == "turn.end" and e["turn"] == T3)
elsewhere = asks()[3]
resolved = [(e["request"], e["decision"]) for e in of(driver, "approval.resolved", seen)]
if resolved != [(change["request"], "accept_session"), (question["request"], "accept"), (grant["request"], "accept"), (elsewhere["request"], None)]:
    raise SystemExit("resolved " + repr(resolved))
if [e.get("answers") for e in of(driver, "approval.resolved", seen)] != [None, {"alias": "Keep it"}, None, None]:
    raise SystemExit("logged " + repr(of(driver, "approval.resolved", seen)))
try:
    driver.approve(elsewhere["request"], "decline")
except AgentError:
    pass
else:
    raise SystemExit("answered a request the TUI had already answered")
if not any("item/tool/call" in e["text"] for e in of(driver, "notice", seen)):
    raise SystemExit("the unhandled request went unmentioned")
if [e["status"] for e in live_ends()] != ["completed", "interrupted"] or of(driver, "tool.end", seen)[-1]["status"] != "declined":
    raise SystemExit("ended " + repr(live_ends()))
if answer(0)["result"] != {"decision": "acceptForSession"} or answer(1)["result"] != {"answers": {"alias": {"answers": ["Keep it"]}}}:
    raise SystemExit("answers " + repr(sent()))
if answer(2)["result"] != {"permissions": {"network": {"enabled": True}}, "scope": "turn"}:
    raise SystemExit("granted " + repr(answer(2)))
if answer(3)["error"]["code"] != -32601:
    raise SystemExit("the unhandled request was answered " + repr(answer(3)))
steer, stop = request("turn/steer")["params"], request("turn/interrupt")["params"]
if steer["expectedTurnId"] != T3 or steer["input"][0]["text"] != "Keep the help text short." or stop["turnId"] != T3:
    raise SystemExit("steered " + repr((steer, stop)))
try:
    driver.steer("too late")
except AgentError:
    pass
else:
    raise SystemExit("steered a turn that had ended")
driver.set_model("codex")
if picked() != [True, None]:
    raise SystemExit("a picked model was saved as " + repr(picked()))
driver.set_effort("max")
driver.set_mode({"sandbox": "read-only"})
if picked() != [True, True] or relaunched() != ("codex", "max"):
    raise SystemExit("a relaunch before the next turn takes " + repr(relaunched()))
meta = agent_driver.load_meta("rocket-pr-7")
if (meta["model"], meta["mode"], meta["conversation"]) != ("codex", {"sandbox": "read-only"}, "codex:" + TH):
    raise SystemExit("a setting change was not saved: " + repr(meta))
proc = driver._proc
driver.stop()
if driver.state() != "exited" or proc.poll() is None or of(driver, "state")[-1]["state"] != "exited":
    raise SystemExit("stop left " + driver.state())
print("ok")'

probe "a turn that started unheard is the one a pause reads, while it runs and once it ended" '
from pullman import sessions
from pullman.drivers import Drivers
sessions.adopt("rocket")
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
listed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/turns/list"'"'"' in line)
missed = next(i for i, line in enumerate(lines) if line.startswith('"'"'{"dir":"in","msg":{"id":3,'"'"'))
limits = next(i for i, line in enumerate(lines) if "account/rateLimits/read" in line)
reply = json.loads(lines[missed])
turn = reply["msg"]["result"]["data"][0]
script = home / "reattach-unheard.ndjson"
for session, status, end, dropped in (
    ("rocket-pr-97", "inProgress", "", False),
    ("rocket-pr-98", "completed", "completed", False),
    # The connection to the daemon ended during the turn, which went on without it.
    ("rocket-pr-99", "inProgress", "", True),
):
    left_by_a_board(session)
    log = agent_driver.EventLog(agent_driver.log_path(session))
    log.append(session, "turn.start", {"turn": "paused"})
    seen = log.append(session, "turn.end", {"turn": "paused", "status": "interrupted"})["seq"]
    if dropped:
        log.append(session, "turn.start", {"turn": turn["id"]})
        seen = log.append(session, "state", {"state": "exited"})["seq"]
    turn.update(status=status, completedAt=None)
    script.write_text("\n".join(lines[: listed + 1] + [json.dumps(reply)] + lines[limits : limits + 2]) + "\n")
    board = Drivers({"codex": argvs(script)})
    # A restarted board leaves an exited session alone. Opening it again joins the thread.
    driver = CodexDriver.reattach(session, **argvs(script)) if dropped else board.reattach(session)
    starts = [(e["turn"], e["at"], e.get("backfill")) for e in of(driver, "turn.start", seen)]
    if starts != [(turn["id"], turn["startedAt"], True)] or board.pause_facts(session) != (turn["id"], end, set()):
        raise SystemExit(session + " logged " + repr(starts) + " and reads " + repr(board.pause_facts(session)))
    driver.stop()
print("ok")'

probe "a missed turn skipped for a newer live one never reads as running after its end" '
from pullman import sessions
from pullman.drivers import Drivers
sessions.adopt("rocket")
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
listed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/turns/list"'"'"' in line)
missed = next(i for i, line in enumerate(lines) if line.startswith('"'"'{"dir":"in","msg":{"id":3,'"'"'))
limits = next(i for i, line in enumerate(lines) if "account/rateLimits/read" in line)
reply = json.loads(lines[missed])
turn, before = reply["msg"]["result"]["data"]
turn.update(status="inProgress", completedAt=None)
reply["msg"]["result"]["data"] = [turn, dict(turn, id="skipped", status="completed", items=[]), before]
def item_of(name):
    heard = json.loads(lines[listed + 1])
    heard["msg"]["params"]["turnId"] = name
    return json.dumps(heard)
script = home / "reattach-skipped.ndjson"
running, ended = ("turn.start", turn["id"]), ("turn.end", "skipped")
# An item of `early` is heard before the history arrives, and one of the skipped turn after it.
for session, early, want in (
    ("rocket-pr-101", turn["id"], [running, ended]),
    # A late item of a turn whose end is logged, and one of an ended turn the log never saw.
    ("rocket-pr-102", T1, [("turn.start", "skipped"), ended, running]),
    ("rocket-pr-103", "skipped", [("turn.start", "skipped"), ended, running]),
):
    script.write_text("\n".join(lines[: listed + 1] + [item_of(early), json.dumps(reply)] + lines[limits : limits + 2] + [item_of("skipped")]) + "\n")
    left_by_a_board(session)
    seen = agent_driver.EventLog(agent_driver.log_path(session)).seq
    board = Drivers({"codex": argvs(script)})
    driver = board.reattach(session)
    heard = [early, "skipped"]
    wait_for(driver, "the late item", lambda e: [m["turn"] for m in of(driver, "message", seen) if not m.get("backfill")] == heard)
    logged = [(e["type"], e["turn"]) for e in driver.history(after=seen) if e["type"] in ("turn.start", "turn.end")]
    if logged != want or board.pause_facts(session) != (turn["id"], "", set()):
        raise SystemExit(session + " logged " + repr(logged) + " and reads " + repr(board.pause_facts(session)))
    driver.stop()
print("ok")'

probe "a turn still running after its history could not be read is interrupted or steered: heard live, quiet, or waiting for an answer" '
from pullman import sessions
from pullman.drivers import Drivers
sessions.adopt("rocket")
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
listed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/turns/list"'"'"' in line)
limits = next(i for i, line in enumerate(lines) if "account/rateLimits/read" in line)
refused = {"dir": "in", "msg": {"id": 3, "error": {"code": -32603, "message": "busy"}}}
live = json.loads(lines[listed + 1])
turn = live["msg"]["params"]["turnId"]
# An item of a turn that already ended arrives first and is not taken for the running turn.
late = json.loads(lines[listed + 1])
late["msg"]["params"]["turnId"] = T1
stop = [{"dir": "out", "msg": {"id": 9, "method": "turn/interrupt"}}, {"dir": "in", "msg": {"id": 9, "result": {}}}]
steer = [{"dir": "out", "msg": {"id": 7, "method": "turn/steer"}}, {"dir": "in", "msg": {"id": 7, "result": {}}}]
# With no live item, the interrupt or steer reads the running turn from the thread.
latest = [{"dir": "out", "msg": {"id": 8, "method": "thread/turns/list"}},
          {"dir": "in", "msg": {"id": 8, "result": {"data": [{"id": turn, "status": "inProgress", "startedAt": 5}]}}}]
asks = {"dir": "in", "msg": {"method": "thread/status/changed", "params": {"threadId": TH, "status": {"type": "active", "activeFlags": ["waitingOnApproval"]}}}}
request = {"dir": "in", "msg": {"id": 40, "method": "item/commandExecution/requestApproval", "params": {"threadId": TH, "turnId": turn, "itemId": "exec-1", "command": "make", "cwd": "/work/rocket"}}}
answered = {"dir": "out", "msg": {"id": 40, "result": {"decision": "accept"}}}
script = home / "reattach-no-history.ndjson"
for session, logged, then in (
    ("rocket-pr-100", True, (late, live, *stop)),
    ("rocket-pr-104", True, (*latest, *stop)),
    ("rocket-pr-105", False, (*latest, *stop)),
    ("rocket-pr-106", False, (asks, *latest, *stop)),
    ("rocket-pr-107", False, (*latest, *steer, *stop)),
    ("rocket-pr-108", False, (asks, request, answered, *latest, *steer, *stop)),
    # A request still waiting names the turn, so nothing asks Codex to list the turns.
    ("rocket-pr-109", False, (asks, request, *stop)),
    ("rocket-pr-110", False, (asks, request, *steer, *stop)),
):
    script.write_text("\n".join(lines[: listed + 1] + [json.dumps(refused)] + lines[limits : limits + 2] + [json.dumps(m) for m in then]) + "\n")
    left_by_a_board(session)
    log = agent_driver.EventLog(agent_driver.log_path(session))
    seen = log.append(session, *(("turn.start", {"turn": turn}) if logged else ("state", {"state": "idle"})))["seq"]
    board = Drivers({"codex": argvs(script)})
    driver = board.reattach(session)
    if asks in then:
        wait_for(driver, "the approval", lambda e: e["type"] == "state" and e["state"] == "waiting_approval" and e["seq"] > seen)
    if request in then:
        wait_for(driver, "the request", lambda e: e["type"] == "approval.request" and e["seq"] > seen)
    if answered in then:
        # Answering does not look up the turn first, which would fail while Codex cannot list it.
        board.command(session, {"command": "approve", "request": of(driver, "approval.request", seen)[0]["request"], "decision": "accept"})
    if live in then:
        wait_for(driver, "the live item", lambda e: e["type"] == "message" and e["turn"] == turn and e["seq"] > seen)
    if not any("earlier history is missing" in e["text"] for e in of(driver, "notice", seen)):
        raise SystemExit("the history was read")
    if steer[0] in then:
        # A message from the page joins the turn too, also while the turn waits for an answer.
        board.command(session, {"command": "send", "text": "Keep it short."})
        if [s["expectedTurnId"] for s in asked("turn/steer")] != [turn]:
            raise SystemExit(session + " steered " + repr(asked("turn/steer")))
    driver.interrupt()
    if asked("turn/interrupt") != [{"threadId": TH, "turnId": turn}]:
        raise SystemExit(session + " interrupted " + repr(asked("turn/interrupt")))
    begun = [(e["turn"], e["at"] == 5) for e in of(driver, "turn.start", seen)]
    # Only the list of turns tells when the turn started.
    if begun != ([] if logged else [(turn, latest[0] in then)]):
        raise SystemExit(session + " logged the starts " + repr(begun))
    driver.stop()
print("ok")'

probe "a restarted board starts a command still running again only when the session exited meanwhile and its turn goes on" '
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
listed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/turns/list"'"'"' in line)
missed = next(i for i, line in enumerate(lines) if line.startswith('"'"'{"dir":"in","msg":{"id":3,'"'"'))
limits = next(i for i, line in enumerate(lines) if "account/rateLimits/read" in line)
reply = json.loads(lines[missed])
turn, before = reply["msg"]["result"]["data"]
done = dict(next(i for i in before["items"] if i["type"] == "commandExecution"), id="exec-running")
turn["items"] = [dict(done, status="inProgress", aggregatedOutput=None, exitCode=None)]
live = {"dir": "in", "msg": {"method": "item/completed", "params": {"item": done, "threadId": TH, "turnId": turn["id"]}}}
script = home / "reattach-running.ndjson"
started, ended = ("tool.start", "exec-running", True), ("tool.end", "exec-running", False)
for session, exited, status, want in (
    ("rocket-pr-26", True, "inProgress", [started, ended]),
    ("rocket-pr-27", False, "inProgress", [ended]),
    ("rocket-pr-28", True, "interrupted", [ended]),
):
    left_by_a_board(session)
    log = agent_driver.EventLog(agent_driver.log_path(session))
    seen = log.append(session, "tool.start", {"turn": turn["id"], "item": "exec-running", "kind": "command", "title": CMD})["seq"]
    if exited:
        seen = log.append(session, "state", {"state": "exited"})["seq"]
    turn.update(status=status, completedAt=None)
    script.write_text("\n".join(lines[: listed + 1] + [json.dumps(reply)] + lines[limits : limits + 2] + [json.dumps(live)]) + "\n")
    driver = CodexDriver.reattach(session, **argvs(script))
    wait_for(driver, "the end of the command", lambda e: e["type"] == "tool.end" and e["item"] == "exec-running")
    logged = [(e["type"], e["item"], bool(e.get("backfill"))) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if logged != want:
        raise SystemExit(session + " logged " + repr(logged))
    driver.stop()
print("ok")'

probe "with no daemon to reach it runs its own app-server, lists the models and reports refusals" '
driver = CodexDriver("rocket-pr-9", **argvs("models", refuse=True, then_exit=True))
models = driver.models()
want = [
    {"id": "codex:gpt-6-luna", "label": "GPT-6-Luna", "default": True, "efforts": ["low", "high"]},
    {"id": "codex:gpt-6-terra", "label": "GPT-6-Terra", "default": False, "efforts": ["low", "high"]},
]
if models != want or driver.transport != "stdio":
    raise SystemExit("models " + repr(models) + " over " + str(driver.transport))
if not any("control socket" in e["text"] for e in of(driver, "notice")):
    raise SystemExit("the fallback went unexplained: " + repr(of(driver, "notice")))
driver.set_effort("ultra")
agents.CODEX_HOME = home / "listing"
agents.CODEX_HOME.mkdir()
(agents.CODEX_HOME / "models_cache.json").write_text(json.dumps({"models": [
    {"slug": "gpt-6-luna", "visibility": "list", "supported_reasoning_levels": [{"effort": "low"}, {"effort": "high"}]}]}))
agents.forget()
driver.set_effort("high")
for bad in (lambda: driver.set_model("opus"), lambda: driver.set_effort("high; rm"), lambda: driver.set_effort(3), lambda: driver.set_effort("ultra"),
            lambda: driver.open(WORK, effort="high; rm"), lambda: driver.set_mode({"sandbox": "everywhere"}),
            lambda: driver.set_mode({"permission_mode": "plan"}), lambda: driver.open(WORK, "codex:not-an-id")):
    try:
        bad()
    except AgentError:
        continue
    raise SystemExit("accepted a bad setting")
try:
    driver.open(WORK, "codex:7f000000-0000-7000-8000-000000000000", effort="ultra")
except AgentError as exc:
    if "no rollout found" not in str(exc):
        raise SystemExit("refused with " + str(exc))
else:
    raise SystemExit("resumed a conversation Codex does not have")
began = time.time()
try:
    driver.open(WORK)
except AgentError:
    pass
else:
    raise SystemExit("opened on an app-server that exited")
if time.time() - began > 3:
    raise SystemExit("an exited app-server was waited out instead of noticed")
print("ok")'

probe "a thread that comes back with a malformed id, or another id than the resumed one, is refused" '
OTHER = "7f000000-0000-7000-8000-000000000000"
for name, asked_for, came, why in (
    ("turn", None, "not-an-id", "without a valid id"),
    ("turn", None, None, "without a valid id"),
    ("turn", None, 7, "without a valid id"),
    ("resume", "codex:" + TH, OTHER, "instead of " + TH),
):
    steps = [json.loads(line) for line in (SCRIPTS / (name + ".ndjson")).read_text().splitlines()]
    reply = next(s["msg"]["result"] for s in steps if "thread" in (s["msg"].get("result") or {}))
    reply["thread"]["id"] = came
    script = home / "wrong-thread.ndjson"
    script.write_text("\n".join(map(json.dumps, steps)) + "\n")
    driver = CodexDriver("rocket-wrong-thread", **argvs(script))
    try:
        driver.open(WORK, asked_for, model="codex:gpt-6-luna")
    except AgentError as exc:
        if why not in str(exc):
            raise SystemExit("refused with " + str(exc))
    else:
        raise SystemExit("opened thread " + repr(came))
    if driver.thread is not None or agent_driver.load_meta("rocket-wrong-thread"):
        raise SystemExit("kept thread " + repr(driver.thread))
    driver.detach()
print("ok")'

probe "a daemon that is down is started when installed, without the session environment, and never installed" '
started = home / "daemon-env.json"
START = "import json, os, sys; json.dump([dict(os.environ), os.getcwd()], open(sys.argv[1], \"w\"))"
FAIL = "import sys; sys.exit(\"Error: no start\\n\\nCaused by:\\n    the disk is full\")"
os.environ.update(PULLMAN_SESSION="rocket-pr-1", CLAUDECODE="1", ZMX_SESSION="rocket", ROCKET="kept")
installed = ACCOUNT / "packages" / "app-server-daemon" / "current"

def connect(session, code):
    started.unlink(missing_ok=True)
    args = argvs("models")
    args["proxy_argv"] += ["--needs", str(started)]
    driver = CodexDriver(session, daemon_argv=[sys.executable, "-c", code, str(started)], **args)
    driver.models()
    driver.detach()
    return driver.transport, [e["text"] for e in of(driver, "notice")]

transport, notices = connect("rocket-daemon-1", START)
if transport != "stdio" or started.exists() or len(notices) != 1 or "control socket" not in notices[0]:
    raise SystemExit("with no daemon installed: " + repr((transport, started.exists(), notices)))
installed.mkdir(parents=True)
if connect("rocket-daemon-2", START) != ("proxy", []):
    raise SystemExit("the installed daemon was not started and joined")
env, cwd = json.loads(started.read_text())
if env.get("ROCKET") != "kept" or [k for k in env if k.startswith(("PULLMAN_", "CLAUDE", "ZMX_"))]:
    raise SystemExit("the daemon started in " + repr(sorted(env)))
if pathlib.Path(cwd).resolve() != pathlib.Path.home().resolve():
    raise SystemExit("the daemon started in the directory " + cwd)
transport, notices = connect("rocket-daemon-3", FAIL)
if transport != "stdio" or len(notices) != 1 or "the disk is full" not in notices[0]:
    raise SystemExit("with a failed start: " + repr((transport, notices)))
codex_driver.DAEMON_START_TIMEOUT = 0.5
transport, notices = connect("rocket-daemon-4", "import time; time.sleep(30)")
if transport != "stdio" or len(notices) != 1 or "too long" not in notices[0]:
    raise SystemExit("with a start that hangs: " + repr((transport, notices)))
print("ok")'

probe "a Codex conversation too large to read at once still resumes and takes a message" '
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
def steps(*pairs):
    """Returns script lines that answer each request method of `pairs` with its reply."""
    return [json.dumps({"dir": way, "msg": {"id": 90 + i, **msg}})
            for i, (method, reply) in enumerate(pairs) for way, msg in (("out", {"method": method}), ("in", reply))]
def turn(name, count, size):
    items = [{"type": "agentMessage", "id": f"{name}-{i}", "text": f"{name} {i} ".ljust(size, ".")} for i in range(count)]
    return {"id": name, "status": "completed", "items": items, "startedAt": 1796650100, "completedAt": 1796650120}
def listing(*turns):
    return "thread/turns/list", {"result": {"data": list(turns)}}
def resumed(session, *history):
    """Resumes `session`, whose log saw the turn `seen` end, and sends it a message."""
    left_by_a_board(session)
    agent_driver.EventLog(agent_driver.log_path(session)).append(session, "turn.end", {"turn": "seen", "status": "completed"})
    script = home / "large-history.ndjson"
    script.write_text("\n".join(lines[:5] + steps(*history) + lines[10:16]) + "\n")
    driver = CodexDriver.reattach(session, **argvs(script))
    driver.send("Rename the flag to --fast.")
    return driver, [e["text"] for e in of(driver, "message") if e.get("backfill")], of(driver, "notice")
codex_driver.MESSAGE_LIMIT = 20000
seen = turn("seen", 3, 9000)
driver, said, notices = resumed("rocket-large-1", listing(seen))
if said or notices or asked("thread/items/list"):
    raise SystemExit("read a turn the log holds: " + repr((said, notices, asked("thread/items/list"))))
driver.stop()
missed = turn("missed", 45, 600)
driver, said, notices = resumed("rocket-large-2", listing(missed, seen))
if said != [item["text"] for item in missed["items"]] or notices:
    raise SystemExit("logged the missed turn as " + repr((len(said), notices)))
pages = [(p["turnId"], p.get("cursor"), p["limit"], p["deferImages"]) for p in asked("thread/items/list")]
if pages != [("missed", at, 20, True) for at in (None, "20", "40")]:
    raise SystemExit("read its items with " + repr(pages))
driver.stop()
# Codex refuses to list the items of a conversation in its older format.
missed = turn("missed", 2, 20)
driver, said, notices = resumed("rocket-large-3", listing(missed, seen),
    ("thread/items/list", {"error": {"code": -32601, "message": "thread/items/list is not supported yet"}}), listing(missed))
views = [p["itemsView"] for p in asked("thread/turns/list")]
if said != [item["text"] for item in missed["items"]] or notices or views != ["notLoaded", "full"]:
    raise SystemExit("read an older conversation as " + repr((said, notices, views)))
driver.stop()
print("ok")'

probe "a Codex that exits mid-conversation reads as exited, with its last words as a notice" '
said = "the proxy stopped: could not write to it: Broken pipe (os error 32)"
for session, refuse, want in (
    ("rocket-pr-8", True, said),
    ("rocket-pr-8-proxy", False, "Lost the connection to Codex\x27s shared server (" + said + "). Codex restarts"),
):
    driver = CodexDriver(session, **argvs("turn", refuse=refuse, then_exit=True))
    driver.open(WORK, model="codex:gpt-6-luna", mode={"approval_policy": "on-request", "sandbox": "workspace-write"})
    driver.send("$check 7")
    ask = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
    driver.approve(ask["request"], "accept")
    wait_for(driver, "the exit", lambda e: e["type"] == "state" and e["state"] == "exited")
    errors = [e["text"] for e in of(driver, "notice") if e["level"] == "error"]
    if driver.state() != "exited" or len(errors) != 1 or not errors[0].startswith(want):
        raise SystemExit("after the exit over " + driver.transport + " " + driver.state() + " " + repr(errors))
    if [e["status"] for e in of(driver, "turn.end")] != ["completed"]:
        raise SystemExit("the turn before the exit was lost")
print("ok")'

probe "a closed connection resolves its open approvals, and the next connection never reuses their keys" '
driver = CodexDriver("rocket-pr-6", **argvs("turn"))
driver.open(WORK)
driver.send("$check 7")
old = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
driver.detach()
if [(e["request"], e["decision"]) for e in of(driver, "approval.resolved")] != [(old["request"], None)]:
    raise SystemExit("the detach left the approval open: " + repr(of(driver, "approval.resolved")))
driver = CodexDriver("rocket-pr-6", **argvs("turn"))
driver.open(WORK)
driver.send("$check 7")
new = wait_for(driver, "the new approval", lambda e: e["type"] == "approval.request" and e["request"] != old["request"])
try:
    driver.approve(old["request"], "accept")
except AgentError:
    pass
else:
    raise SystemExit("an approval from the closed connection answered " + new["request"])
if any("result" in m for m in sent()):
    raise SystemExit("answered a request: " + repr(sent()))
driver.detach()
print("ok")'

probe "a restarted board resolves the request the last one left open, and its card names the one Codex waits on" '
from pullman import sessions
from pullman.drivers import Drivers
sessions.adopt("rocket")
lines = (SCRIPTS / "resume.ndjson").read_text().splitlines()
at = lambda part: next(i for i, line in enumerate(lines) if part in line)
listed, limits = at("thread/turns/list"), at("account/rateLimits/read")
resumed = json.loads(lines[listed - 1])
resumed["msg"]["result"]["thread"]["status"] = {"type": "active", "activeFlags": ["waitingOnApproval"]}
missed = next(line for line in lines if json.loads(line)["dir"] == "in" and json.loads(line)["msg"].get("id") == 3)
script = home / "reattach-waiting.ndjson"
asking = lines[at("item/fileChange/requestApproval")]
script.write_text("\n".join(lines[: listed - 1] + [json.dumps(resumed), asking, lines[listed], missed] + lines[limits : limits + 2]) + "\n")
session = "rocket-pr-61"
left_by_a_board(session)
log = agent_driver.EventLog(agent_driver.log_path(session))
for key, state_left in (("older-0", "exited"), ("old-0", "waiting_approval")):
    log.append(session, "approval.request", {"request": key, "kind": "command", "title": "rm -f " + key})
    seen = log.append(session, "state", {"state": state_left})["seq"]
board = Drivers({"codex": argvs(script)})
driver = board.reattach(session)
resolved = [(e["request"], e["decision"]) for e in of(driver, "approval.resolved", seen)]
if resolved != [("old-0", None)] or driver.state() != "waiting_approval":
    raise SystemExit("resolved " + repr(resolved) + " in " + driver.state())
new, asked = of(driver, "approval.request", seen)[0], board.asked(session)
if (asked["kind"], asked["at"], asked["text"]) != ("file_change", new["at"], new["title"]):
    raise SystemExit("the card says " + repr(asked) + " of " + repr(new))
driver.stop()
print("ok")'

probe "the WebSocket handshake matches the RFC, and the reader takes every frame size, unmasks, answers a ping and stops at close" '
import types
from pullman.agent_driver import Pipe
from pullman.codex_driver import WebSocket, ws_accept, ws_frame
if ws_accept("dGhlIHNhbXBsZSBub25jZQ==") != "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=":
    raise SystemExit("the handshake key differs from the example in RFC 6455")
server_r, client_w = os.pipe()
client_r, server_w = os.pipe()
proc = types.SimpleNamespace(stdin=os.fdopen(client_w, "wb", buffering=0), stdout=os.fdopen(client_r, "rb", buffering=0), poll=lambda: None)
ws = WebSocket(Pipe(proc))
big = json.dumps({"text": "x" * 70000}).encode()
mid = json.dumps({"text": "y" * 300}).encode()
import threading
def serve():
    for frame in (ws_frame(0x1, b"{}", mask=False), ws_frame(0x9, b"hi", mask=False), ws_frame(0x1, mid, mask=True),
                  ws_frame(0x1, big, mask=False), ws_frame(0x8, b"", mask=False)):
        os.write(server_w, frame)
threading.Thread(target=serve).start()
got = [ws.recv(), ws.recv(), ws.recv(), ws.recv()]
if got[:3] != ["{}", mid.decode(), big.decode()] or got[3] is not None:
    raise SystemExit("read " + repr([g[:20] if g else g for g in got]))
pong = os.read(server_r, 64)
if pong[0] != 0x8A or not pong[1] & 0x80:
    raise SystemExit("the pong frame is " + repr(pong))
codex_driver.MESSAGE_LIMIT = 2
os.write(server_w, b"\x01\x01{" + ws_frame(9, b"ping", mask=False) + b"\x80\x01}")
assert ws.recv() == "{}"
codex_driver.FRAME_LIMIT = 2
os.write(server_w, b"\x01\x00\x00\x00")
try:
    ws.recv()
    raise SystemExit("accepted too many fragments")
except ValueError:
    pass
def refuses(raw, what):
    ws.pipe._buf.clear()
    os.write(server_w, raw)
    try:
        ws.recv()
        raise SystemExit("accepted " + what)
    except ValueError:
        pass
refuses(b"\x80\x01}", "a continuation of no message")
refuses(b"\x01\x01{" + ws_frame(1, b"}", mask=False), "a new message inside another")
refuses(ws_frame(2, b"{}", mask=False), "a binary message")
ws.pipe._buf.clear()
os.write(server_w, ws_frame(9, b"ping", mask=False) * 5 + ws_frame(1, b"{}", mask=False))
if ws.recv() != "{}":
    raise SystemExit("keepalives used up the frames of a message")
with proc.stdin._lock:
    try:
        ws.send("busy", time.monotonic() + 0.02)
        raise SystemExit("waited beyond deadline")
    except TimeoutError:
        pass
try:
    ws.send("x" * 300000, time.monotonic() + 1)
    raise SystemExit("a blocked pipe did not time out")
except agent_driver.WriteCut:
    assert proc.stdin.closed
import fcntl, resource
_, most = resource.getrlimit(resource.RLIMIT_NOFILE)
resource.setrlimit(resource.RLIMIT_NOFILE, (4096, most))
def piped(least):
    """Returns a pipe to a child that reads nothing, on descriptors of at least `least`."""
    held, end = os.pipe()
    ours = types.SimpleNamespace(stdin=os.fdopen(fcntl.fcntl(end, fcntl.F_DUPFD, least), "wb", buffering=0), stdout=os.fdopen(held, "rb", buffering=0), poll=lambda: None)
    return ours, Pipe(ours)
high, pipe = piped(2000)
pipe.write(b"above the limit of select", time.monotonic() + 5)
if pipe.exact(5, time.monotonic() + 5) != b"above":
    raise SystemExit("a high descriptor lost the message")
closed, pipe = piped(3)
ended = []
def blocked():
    try:
        pipe.write(b"x" * 2000000, time.monotonic() + 60)
    except OSError as exc:
        ended.append(type(exc))
writer = threading.Thread(target=blocked)
writer.start()
time.sleep(0.2)
closed.stdin.close()
writer.join(5)
if ended != [BrokenPipeError]:
    raise SystemExit("closing the input left its writer blocked: " + repr(ended))
print("ok")'

probe "an agent that stops reading in the middle of a message ends its session, for Codex and Claude" '
from pullman.claude_driver import ClaudeSession
CHILD = """
import json, sys, time
for line in sys.stdin:
    asked = json.loads(line)
    if sys.argv[1] == "claude":
        answer = {"subtype": "success", "request_id": asked["request_id"], "response": {}}
        print(json.dumps({"type": "control_response", "response": answer}), flush=True)
        break
    if "id" in asked:
        result = {"thread": {"id": sys.argv[2]}} if asked["method"] == "thread/start" else {}
        print(json.dumps({"id": asked["id"], "result": result}), flush=True)
    if asked["method"] == "skills/list":
        break
time.sleep(60)
"""
child = lambda *args: [sys.executable, "-c", CHILD, *args]
codex = CodexDriver("rocket-cut-1", proxy_argv=["/usr/bin/false"], stdio_argv=child("codex", TH), home=str(ACCOUNT), timeout=5)
claude = ClaudeSession("rocket-cut-2", claude=child("claude"), timeout=5)
for driver in (codex, claude):
    driver.open(WORK)
    proc = driver._proc
    agent_driver.WRITE_TIMEOUT = 0.3
    try:
        driver.send("x" * 2000000)
        raise SystemExit(driver.agent + " took a message nobody read")
    except AgentError as exc:
        if "stopped reading" not in str(exc):
            raise SystemExit(driver.agent + " failed with " + str(exc))
    agent_driver.WRITE_TIMEOUT = 15
    said = [e["text"] for e in driver.log.read() if e["type"] == "notice"]
    if driver.state() != "exited" or not any("stopped reading" in text for text in said):
        raise SystemExit(driver.agent + " still reads " + driver.state())
    proc.wait(10)
print("ok")'

section "the Claude host and driver against a fake claude"

probe "a turn runs in a host of its own, with an approval, and the host outlives the board" '
driver = ClaudeDriver("rocket-cl-1", **fake("turn"))
cid = driver.open(WORK, model="haiku", mode={"permission_mode": "default"})
args = argv()
if (flag(args, "--session-id"), flag(args, "--model"), flag(args, "--permission-mode")) != (cid, "haiku", "default"):
    raise SystemExit("started claude with " + repr(args))
wanted = ("-p", "--input-format", "--output-format", "--verbose", "--include-partial-messages", "--replay-user-messages")
if any(f not in args for f in wanted) or flag(args, "--permission-prompt-tool") != "stdio" or "--bare" in args or "--resume" in args:
    raise SystemExit("started claude with " + repr(args))
# Claude sees the PYTHONPATH of the board, not the one the host needs to import the board.
pythonpath = next(m["pythonpath"] for m in sent() if "argv" in m)
if pythonpath != os.environ["PYTHONPATH"]:
    raise SystemExit("claude saw PYTHONPATH " + repr(pythonpath))
if controls("initialize") != [{"subtype": "initialize", "hooks": None}] or driver.state() != "idle":
    raise SystemExit("did not initialize: " + repr(sent()) + " " + driver.state())
receipt = driver.send("7", skill="check")
ask = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
assert receipt == {"message": next(m["uuid"] for m in sent() if m.get("type") == "user")}, receipt
try:
    driver.send("not a steer")
    raise SystemExit("accepted a second send during a turn")
except AgentError:
    pass
if (ask["kind"], ask["title"], ask["cwd"], ask["choices"]) != ("command", "touch made.txt", str(WORK), list(DECISIONS)):
    raise SystemExit("asked " + repr(ask))
# The description Claude gives a command is not a reason, and the session-wide answer names the rule and the folder it adds.
if (ask["description"], ask["scope"], "reason" in ask) != ("Create empty file made.txt in current directory", "touch made.txt, /work/rocket", False):
    raise SystemExit("asked " + repr(ask))
if settled(driver, "waiting_approval") != "waiting_approval":
    raise SystemExit("waiting for an approval reads as " + driver.state())
driver.approve(ask["request"], "accept")
end = wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
states = [e["state"] for e in of(driver, "state")]
if states != ["idle", "working", "waiting_approval", "working", "idle"] or settled(driver, "idle") != "idle":
    raise SystemExit("states " + repr(states))
messages = [(e["role"], e["text"], e["turn"]) for e in of(driver, "message")]
prompt = "Run the shell command `touch made.txt` with the Bash tool, then say done in one word."
if messages != [("user", prompt, end["turn"]), ("assistant", "done", end["turn"])] or end["status"] != "completed":
    raise SystemExit("messages " + repr(messages) + " ended " + repr(end))
deltas = of(driver, "message.delta")
if [d["text"] for d in deltas] != ["done"] or deltas[0]["item"] != of(driver, "message")[1]["item"]:
    raise SystemExit("deltas " + repr(deltas))
start, done = of(driver, "tool.start")[0], of(driver, "tool.end")[0]
if (start["kind"], start["title"], done["status"], done["exit_code"], done["output"]) != ("command", "touch made.txt", "completed", 0, "(Bash completed with no output)"):
    raise SystemExit("the tool reads " + repr((start, done)))
usage = [e for e in of(driver, "usage") if "cost_usd" in e][0]
if (usage["cost_usd"], usage["context_window"], usage["tokens"]["output"]) != (0.00184963, 1000000, 88):
    raise SystemExit("usage " + repr(usage))
# Each request reports the context once, however many lines its message takes, from the table of
# windows before any result names it.
context = [(e["last"]["total"], e["context_window"], e["turn"]) for e in of(driver, "usage") if "last" in e]
if context != [(21711, 1000000, end["turn"]), (23707, 1000000, end["turn"])]:
    raise SystemExit("context " + repr(context))
limits = [e["limits"] for e in of(driver, "usage") if "limits" in e]
if limits != [{"seven_day": {"used_percentage": 8.0, "resets_at": 1797310800}}]:
    raise SystemExit("limits " + repr(limits))
if of(driver, "notice") or [e["seq"] for e in driver.history()] != list(range(1, len(driver.history()) + 1)):
    raise SystemExit("noticed " + repr(of(driver, "notice")) + " or numbered out of order")
user = next(m for m in sent() if m.get("type") == "user")
if user["message"] != {"role": "user", "content": "/check 7"}:
    raise SystemExit("sent the prompt as " + repr(user))
if answered(ask["request"]) != {"behavior": "allow", "updatedInput": {"command": "touch made.txt", "description": "Create empty file made.txt in current directory"}}:
    raise SystemExit("answered " + repr(answered(ask["request"])))
meta = agent_driver.load_meta("rocket-cl-1")
if meta != {"agent": "claude", "conversation": cid, "cwd": str(WORK), "model": "haiku", "effort": None, "mode": {"permission_mode": "default"}}:
    raise SystemExit("meta " + repr(meta))
# The board goes away with the next prompt still in flight.
seen = driver.history()[-1]["seq"]
driver.send("touch other.txt")
(home / "rocket-cl-1.json").write_text(json.dumps({"cid": cid, "seen": seen}))
print("ok")'

probe "a side question to Claude stays out of the turn it runs beside" '
driver = ClaudeDriver("rocket-as-5", **fake("aside"))
driver.open(WORK, model="haiku")
driver.send("7", skill="check")
wait_for(driver, "the prompt", lambda e: e["type"] == "message")
if (first := aside(driver, "What are you doing?")) != DOING or (then := aside(driver, "Still?")) != STILL:
    raise SystemExit("answered " + repr((first, then)))
if (none := aside(driver, "Alone", "t2")) != {"error": "(API error: usage limit reached)"}:
    raise SystemExit("words that stand in for an answer read " + repr(none))
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
if controls("side_question") != [
    {"subtype": "side_question", "question": "What are you doing?"},
    {"subtype": "side_question", "question": "Still?", "history": [{"question": "What are you doing?", "response": DOING}]},
    {"subtype": "side_question", "question": "Alone"},
]:
    raise SystemExit("asked " + repr(controls("side_question")))
if [e["role"] for e in of(driver, "message")] != ["user", "assistant"] or [e["state"] for e in of(driver, "state")] != ["idle", "working", "idle"] or of(driver, "notice"):
    raise SystemExit("the session heard of it: " + repr(driver.history()))
if "the script ended" not in aside(driver, "Late").get("error", ""):
    raise SystemExit("a refusal of Claude reads " + repr(of(driver, "aside")[-1]))
if "not a thread" not in (why := refused_aside(driver, "Two", "a b")):
    raise SystemExit("refused with " + why)
driver.stop()
script = home / "aside-waits.ndjson"
script.write_text("\n".join([*(CLAUDE / "turn.ndjson").read_text().splitlines()[:2],
    json.dumps({"dir": "out", "msg": {"type": "control_request", "request_id": "r9", "request": {"subtype": "side_question"}}}),
    json.dumps({"dir": "out", "msg": {"type": "control_request", "request_id": "r8", "request": {"subtype": "side_question"}}})]) + "\n")
driver = ClaudeDriver("rocket-as-6", **fake(str(script.with_suffix(""))))
driver.open(WORK)
driver.aside("One", "t1")
if "still being answered" not in (why := refused_aside(driver, "Two")):
    raise SystemExit("refused with " + why)
driver.stop()
print("ok")'

probe "Claude lists its commands and skills as it starts, tells them apart from its first turn on, follows a change, and a replayed command reads as typed" '
driver = ClaudeDriver("rocket-sk-2", **fake("skills"))
driver.open(WORK, model="haiku")
said = {
    "plan": "Plan a change through a short interview, then file it as an issue.",
    "check": "Review the change.",
    "design:sketch": "(design) Sketch a screen in a few variations",
    "code-review": "Review the current diff or a PR for bugs",
    "compact": "Free up context by summarizing the conversation so far",
}
kinds = {"plan": "skill", "check": "command", "design:sketch": "skill", "code-review": "skill", "compact": "command"}
first = [{"name": name, "description": text} for name, text in said.items()]
second = [{**entry, "kind": kinds[entry["name"]]} for entry in first]
# A command that appears mid-conversation is a skill or a command once the next turn says.
third = second + [{"name": "release-notes", "description": "Draft release notes from the merged pull requests."}]
if [e["skills"] for e in of(driver, "skills")] != [first]:
    raise SystemExit("opened with " + repr(of(driver, "skills")))
for n, prompt in enumerate(("Reply with the single word: hi", "/check 7"), 1):
    driver.send(prompt)
    wait_for(driver, "turn " + str(n), lambda e: len(of(driver, "turn.end")) == n)
# Claude replays a slash command in tags, which read as the command typed.
asked = [e["text"] for e in of(driver, "message") if e["role"] == "user"]
if asked != ["Reply with the single word: hi", "/check 7"]:
    raise SystemExit("the prompts read " + repr(asked))
# The second turn names the same commands and skills again, which is not logged twice.
if [e["skills"] for e in of(driver, "skills")] != [first, second, third]:
    raise SystemExit("listed " + repr(of(driver, "skills")))
if agent_driver.offered_skills().get("claude") != third:
    raise SystemExit("kept " + repr(agent_driver.offered_skills()))
driver.stop()
print("ok")'

probe "a restarted board reattaches to the running host, replays the log and answers what came meanwhile" '
saved = json.loads((home / "rocket-cl-1.json").read_text())
driver = ClaudeDriver.reattach("rocket-cl-1", **fake("turn"))
if any("argv" in m for m in sent()) or driver.conversation != saved["cid"]:
    raise SystemExit("started a second claude, or joined " + str(driver.conversation))
ask = wait_for(driver, "the approval logged with no board", lambda e: e["type"] == "approval.request" and e["seq"] > saved["seen"])
if ask["title"] != "touch other.txt" or settled(driver, "waiting_approval") != "waiting_approval":
    raise SystemExit("asked " + repr(ask) + " in " + driver.state())
again = subprocess.run([sys.executable, "-m", "pullman.agenthost", "--state-dir", os.environ["AGENT_STATE"], "--session", "rocket-cl-1", "--cwd", str(WORK)], capture_output=True, text=True)
if again.returncode != 1 or "already runs" not in again.stdout:
    raise SystemExit("a second host for the session said " + repr((again.returncode, again.stdout, again.stderr)))
driver.approve(ask["request"], "decline")
wait_for(driver, "the second turn end", lambda e: e["type"] == "turn.end" and e["seq"] > saved["seen"])
if of(driver, "tool.end")[-1]["status"] != "declined" or answered(ask["request"]) != {"behavior": "deny", "message": "The user declined this."}:
    raise SystemExit("declined as " + repr((of(driver, "tool.end")[-1], sent())))
if [e["status"] for e in of(driver, "turn.end")] != ["completed", "completed"] or not of(driver, "message")[-1]["text"].startswith("The `touch other.txt` command was declined"):
    raise SystemExit("the log replays " + repr([e["type"] for e in driver.history()]))
if [e["seq"] for e in driver.history()] != list(range(1, len(driver.history()) + 1)):
    raise SystemExit("the log restarted its numbering")
# A window the event leaves out keeps its last reading.
limits = [e["limits"] for e in of(driver, "usage", saved["seen"]) if "limits" in e]
if limits != [{"seven_day": {"used_percentage": 8.0, "resets_at": 1797310800}, "five_hour": {"used_percentage": 91.0, "resets_at": 1796738400}}]:
    raise SystemExit("limits " + repr(limits))
heard = []
driver.listener = heard.append
driver.detach()
heard.clear()
pid = driver._info["pid"]
made = []
class Kept(ClaudeDriver):
    def __init__(self, *args, **kwargs):
        super().__init__(*args, **kwargs)
        made.append(self)
meta = agent_driver.load_meta("rocket-cl-1")
agent_driver.save_meta("rocket-cl-1", {**meta, "effort": "high"})
try:
    Kept.reattach("rocket-cl-1", **fake("turn"))
except AgentError as exc:
    if "no effort level" not in str(exc) or made[0]._info.get("pid") != pid or made[0]._sock is not None:
        raise SystemExit("a refused reattach kept its connection: " + repr((str(exc), made[0]._info, made[0]._sock)))
else:
    raise SystemExit("reattached at a level the host refuses")
agent_driver.save_meta("rocket-cl-1", meta)
driver = ClaudeDriver.reattach("rocket-cl-1", **fake("turn"))
if driver._info["pid"] != pid:
    raise SystemExit("a refused reattach ended the host " + repr((pid, driver._info["pid"])))
driver.stop()
if driver.state() != "exited" or of(driver, "state")[-1]["state"] != "exited" or not gone("rocket-cl-1", pid):
    raise SystemExit("stop left " + driver.state() + " with the host " + str(pid))
if heard:
    raise SystemExit("a detached driver still heard " + repr(heard))
if of(driver, "notice"):
    raise SystemExit("a stop was reported as a failure: " + repr(of(driver, "notice")))
print("ok")'

probe "a move to the background reaches Claude only while a turn runs, and the command ends moved" '
driver = ClaudeDriver("rocket-cl-11", **fake("background"))
driver.open(WORK)
driver.background()
driver.send("Run a long command.")
ask = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
driver.approve(ask["request"], "accept")
settled(driver, "working")
driver.background()
end = wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
done = of(driver, "tool.end")
if end["status"] != "completed" or [e["status"] for e in done] != ["completed"] or "manually backgrounded" not in done[0]["output"]:
    raise SystemExit("ended " + repr((end, done)))
if controls("background_tasks") != [{"subtype": "background_tasks"}] or of(driver, "notice"):
    raise SystemExit("sent " + repr(sent()) + " noting " + repr(of(driver, "notice")))
driver.stop()
print("ok")'

probe "a command Claude Code cannot parse is declined unasked once a turn, and a second one asks" '
from pullman.claude_driver import UNPARSED_DECLINE
driver = ClaudeDriver("rocket-cl-36", **fake("unparsed"))
driver.open(WORK)
driver.send("List the logs, then clean them up.")
ask = wait_for(driver, "the second command", lambda e: e["type"] == "approval.request")
first, second = "0c1d2e3f-0012-4abc-8def-000000000012", "0c1d2e3f-0015-4abc-8def-000000000015"
if answered(first) != {"behavior": "deny", "message": UNPARSED_DECLINE}:
    raise SystemExit("answered the first with " + repr(answered(first)))
if ask["request"] != second or not ask["reason"].startswith("Claude Code can"):
    raise SystemExit("asked " + repr(ask))
notices = [(e["level"], e["text"]) for e in of(driver, "notice")]
if len(notices) != 1 or notices[0][0] != "info" or "may delete something" not in notices[0][1]:
    raise SystemExit("noticed " + repr(notices))
driver.approve(second, "decline")
end = wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
if end["status"] != "completed" or len(of(driver, "approval.request")) != 1:
    raise SystemExit("ended " + repr(end) + " asking " + repr(of(driver, "approval.request")))
driver.stop()
print("ok")'

probe "a turn Claude starts for a background task that ended takes the notice of the task as its prompt" '
driver = ClaudeDriver("rocket-cl-12", **fake("wake"))
driver.open(WORK)
driver.send("Run it in the background.")
wait_for(driver, "the turn the task started", lambda e: e["type"] == "turn.end" and len(of(driver, "turn.end")) == 2)
turns = [e["turn"] for e in of(driver, "turn.start")]
said = [(turns.index(e["turn"]), e["role"], e.get("origin"), e["text"]) for e in of(driver, "message")]
if said[0][:3] != (0, "user", None) or said[-2:] != [
    (1, "user", "task", "Background command \"Sleep 4 seconds then echo done\" completed (exit code 0)"), (1, "assistant", None, "seen")]:
    raise SystemExit("said " + repr(said))
driver.stop()
print("ok")'

probe "a background task notice from before the turn the person starts stays out of it, and one from before its prompt is replayed follows the prompt" '
steps = [json.loads(line) for line in (CLAUDE / "wake.ndjson").read_text().splitlines()]
prompt = {**steps[4], "msg": {**steps[4]["msg"], "uuid": "u-2", "message": {"role": "user", "content": "Thanks."}}}
late = {**steps[13], "msg": {**steps[13]["msg"], "uuid": "n-2", "summary": "Agent \"scan\" completed"}}
# A subagent still at work in the background can speak before the prompt is replayed.
busy = {**steps[4], "msg": {"type": "assistant", "parent_tool_use_id": "toolu_scan", "message": {"id": "msg_scan", "role": "assistant", "content": [{"type": "text", "text": "Scanning."}]}}}
script = home / "quiet-wake.ndjson"
script.write_text("".join(json.dumps(s) + "\n" for s in steps[:15] + [steps[2], steps[15], busy, late, prompt, steps[16], steps[17]]))
claude = fake("wake")
claude["claude"][2] = str(script)
driver = ClaudeDriver("rocket-cl-13", **claude)
driver.open(WORK)
driver.send("Run it in the background.")
wait_for(driver, "the first turn", lambda e: e["type"] == "turn.end")
driver.send("Thanks.")
wait_for(driver, "the second turn", lambda e: e["type"] == "turn.end" and len(of(driver, "turn.end")) == 2)
turns = [e["turn"] for e in of(driver, "turn.start")]
said = [(turns.index(e["turn"]), e["role"], e.get("origin"), e["text"]) for e in of(driver, "message") if e["role"] == "user"]
if said[1:] != [(1, "user", None, "Thanks."), (1, "user", "task", "Agent \"scan\" completed")]:
    raise SystemExit("said " + repr(said))
driver.stop()
print("ok")'

probe "a background task Claude lists is logged with the call that started it until it ends, and is stopped by its id" '
driver = ClaudeDriver("rocket-cl-30", **fake("wake"))
driver.open(WORK)
driver.send("Run it in the background.")
wait_for(driver, "the turn the task started", lambda e: e["type"] == "turn.end" and len(of(driver, "turn.end")) == 2)
call = next(e["item"] for e in of(driver, "tool.start") if e["kind"] == "command")
want = {"item": call, "task_id": "bw3nbuh7f", "kind": "command", "title": "Sleep 4 seconds then echo done", "started": 1797156775.859}
# Claude lists the task before it says which call started it.
listed = [e["tasks"] for e in of(driver, "tasks")]
if listed != [[{**want, "item": None}], [want], []]:
    raise SystemExit("listed " + repr(listed))
try:
    driver.stop_task("toolu_none")
except AgentError:
    pass
else:
    raise SystemExit("stopped a task nobody started")
driver.stop_task(call)
if controls("stop_task"):
    raise SystemExit("stopped a task that had ended")
driver.stop()

steps = [json.loads(line) for line in (CLAUDE / "wake.ndjson").read_text().splitlines()]
cut = next(i for i, s in enumerate(steps) if s["msg"].get("type") == "result") + 1
script = home / "running-wake.ndjson"
script.write_text("".join(json.dumps(s) + "\n" for s in steps[:cut]))
claude = fake("wake")
claude["claude"][2] = str(script)
driver = ClaudeDriver("rocket-cl-31", **claude)
driver.open(WORK)
driver.send("Run it in the background.")
wait_for(driver, "the task with its call", lambda e: e["type"] == "tasks" and e["tasks"] and e["tasks"][0]["item"])
call = next(e["item"] for e in of(driver, "tool.start") if e["kind"] == "command")
try:
    driver.stop_task(call)
except AgentError:
    # The script has ended, so the fake refuses what it was asked.
    pass
if controls("stop_task") != [{"subtype": "stop_task", "task_id": "bw3nbuh7f"}]:
    raise SystemExit("asked " + repr(controls("stop_task")))
driver.stop()
try:
    CodexDriver("rocket-cl-32", **argvs("turn")).stop_task("x")
except AgentError:
    print("ok")'

probe "a background workflow is followed to its end and through a resume, with what its agents run and how it ended" '
def follow(session, name, task, journal, agents):
    """Replays the recording `name` with the files of its run in the temporary directory."""
    script = home / (session + ".ndjson")
    root = home / session
    script.write_text((CLAUDE / (name + ".ndjson")).read_text().replace("/work/claude/projects/-work-rocket/" + SID, str(root)))
    launched = next(json.loads(line)["msg"]["tool_use_result"] for line in script.read_text().splitlines() if "\"runId\"" in line)
    runs = pathlib.Path(launched["transcriptDir"])
    runs.mkdir(parents=True)
    (runs / "journal.jsonl").write_text("".join(json.dumps(row) + "\n" for row in journal) + "{\"type\":\"res")
    for agent, calls in agents.items():
        rows = [{"message": {"content": [{"type": "tool_use", "name": name, "input": given}]}} for name, given in calls]
        (runs / ("agent-" + agent + ".jsonl")).write_text("".join(json.dumps(row) + "\n" for row in rows))
    ended = runs.parent.parent.parent / "workflows"
    ended.mkdir()
    (ended / (launched["runId"] + ".json")).write_text(json.dumps({"taskId": task, "result": {"stop": "ready"}, "durationMs": 5000}))
    claude = fake(name)
    claude["claude"][2] = str(script)
    return ClaudeDriver(session, **claude), launched
driver, launched = follow("rocket-wf-1", "workflow", "w777bkn0b", [],
    {"ab5f35fdb5efddb96": [("Bash", {"command": "\n  echo one\n  echo more"}), ("StructuredOutput", {"word": "one"})],
     "a3bb95fc4935eb594": [("Read", {"file_path": "/work/rocket/a.rs"})]})
driver.open(WORK)
driver.send("Run the probe workflow.")
wait_for(driver, "the outcome", lambda e: e["type"] == "workflow" and e["outcome"])
runs = of(driver, "workflow")
first, last = runs[0], runs[-1]
turn = of(driver, "turn.start")[0]["turn"]
if (first["name"], first["status"], first["steps"], first["turn"]) != ("probe", "running", [], turn) or first["run"] != launched["runId"]:
    raise SystemExit("launched " + repr(first))
if {e["item"] for e in runs} != {first["item"]} or first["item"] != next(e["item"] for e in of(driver, "tool.start") if e["title"] == "Workflow"):
    raise SystemExit("items " + repr(runs))
steps = [(s["phase"], s["state"], s["models"], s["agents"]) for s in last["steps"]]
if steps != [("One", "done", ["Haiku 5.5"], 2), ("Two", "done", ["Haiku 5.5"], 1)] or last["phases"] != ["One", "Two"] or "findings" in last:
    raise SystemExit("steps " + repr(last))
if (last["status"], last["outcome"]) != ("completed", "ready") or last["ended"] is None or first["ended"] is not None:
    raise SystemExit("ended " + repr(last))
if [a for a, b in zip(runs, runs[1:]) if {**a, "seq": 0, "at": 0} == {**b, "seq": 0, "at": 0}]:
    raise SystemExit("logged the same state twice")
doing = [e["text"] for e in of(driver, "workflow.now")]
if doing != ["echo one", "Read /work/rocket/a.rs"]:
    raise SystemExit("doing " + repr(doing))
wait_for(driver, "the message that it ended", lambda e: e["type"] == "message" and e.get("origin") == "task")
told = [e["text"] for e in of(driver, "message") if e.get("origin") == "task"]
if told != ["Dynamic workflow \"probe\" completed"]:
    raise SystemExit("an agent of the workflow reached the session: " + repr(told))
driver.send("Resume it.")
again = wait_for(driver, "the resumed run", lambda e: e["type"] == "workflow" and e["item"] != first["item"] and e["status"] == "completed")
if again["run"] != first["run"] or again["turn"] == turn or again["earlier"] <= 0 or again["outcome"] is not None:
    raise SystemExit("resumed " + repr(again))
if [s["seconds"] for s in again["steps"]] != [2.6, 5.3]:
    raise SystemExit("a replayed step lost its time " + repr(again["steps"]))
try:
    driver.stop_workflow("toolu_none")
except AgentError:
    pass
else:
    raise SystemExit("stopped a workflow nobody started")
driver.stop_workflow(first["item"])
if controls("stop_task"):
    raise SystemExit("stopped a run that had ended")
driver.stop()

driver, launched = follow("rocket-wf-2", "workflow-stop", "other", [], {})
driver.open(WORK)
driver.send("Run the probe workflow.")
item = wait_for(driver, "an agent at work", lambda e: e["type"] == "workflow" and e["steps"])["item"]
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
driver.stop_workflow(item)
end = wait_for(driver, "the stopped run", lambda e: e["type"] == "workflow" and e["status"] != "running")
if (end["status"], end["outcome"], end["item"]) != ("stopped", "user", item) or [s["state"] for s in end["steps"]] != ["done", "stopped"]:
    raise SystemExit("stopped " + repr(end))
if [c["task_id"] for c in controls("stop_task")] != ["whpu10b91"]:
    raise SystemExit("asked " + repr(controls("stop_task")))
driver.stop()
try:
    CodexDriver("rocket-wf-3", **argvs("turn")).stop_workflow("x")
except AgentError:
    print("ok")'

probe "an option of a question carries its description, and leaves it out when there is none" '
if agent_driver.question_option({"label": "A", "description": "why"}) != {"label": "A", "description": "why"}:
    raise SystemExit("described " + repr(agent_driver.question_option({"label": "A", "description": "why"})))
if agent_driver.question_option({"label": "A", "description": ""}) != {"label": "A"} or agent_driver.question_option({"label": "A"}) != {"label": "A"}:
    raise SystemExit("undescribed " + repr(agent_driver.question_option({"label": "A", "description": ""})))
print("ok")'

probe "a question is answered with the picked option, and an unknown request and a missing capability are reported" '
driver = ClaudeDriver("rocket-cl-2", **fake("ask", "--drop-capability", "interrupt_receipt_v1", "--ask-unknown"))
driver.open(WORK)
driver.send("Ask me.")
ask = wait_for(driver, "the question", lambda e: e["type"] == "approval.request")
question = {"id": "Which colour do you want?", "header": "Colour", "question": "Which colour do you want?", "options": [{"label": "Red", "description": "Choose red"}, {"label": "Blue", "description": "Choose blue"}], "other": True, "secret": False, "multiple": False}
if (ask["kind"], ask["title"], ask["choices"], ask["questions"]) != ("question", "Colour", ["accept", "decline"], [question]):
    raise SystemExit("asked " + repr(ask))
if settled(driver, "waiting_input") != "waiting_input" or of(driver, "tool.start"):
    raise SystemExit("a question reads as " + driver.state() + " with tools " + repr(of(driver, "tool.start")))
try:
    driver.approve(ask["request"], "accept")
except AgentError:
    pass
else:
    raise SystemExit("an answer without answers was sent")
driver.approve(ask["request"], "accept", {"Which colour do you want?": "Blue"})
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
given = answered(ask["request"])
if given["behavior"] != "allow" or given["updatedInput"]["answers"] != {"Which colour do you want?": "Blue"} or len(given["updatedInput"]["questions"]) != 1:
    raise SystemExit("answered " + repr(given))
if [e.get("answers") for e in of(driver, "approval.resolved")] != [{"Which colour do you want?": "Blue"}]:
    raise SystemExit("logged " + repr(of(driver, "approval.resolved")))
if of(driver, "message")[-1]["text"] != "Your answer is blue.":
    raise SystemExit("replied " + repr(of(driver, "message")))
notices = " ".join(e["text"] for e in of(driver, "notice"))
if "interrupt_receipt_v1" not in notices or "elicitation" not in notices:
    raise SystemExit("noticed " + notices)
driver.stop()
print("ok")'

probe "set_model, set_effort and set_mode reach Claude, a steer waits for the running turn and an interrupt ends it" '
driver = ClaudeDriver("rocket-cl-3", **fake("interrupt"))
driver.open(WORK)
for bad in (lambda: driver.set_model("codex"), lambda: driver.set_model("gpt-6-luna"), lambda: driver.set_effort("ultra"), lambda: driver.set_mode({"sandbox": "read-only"}),
            lambda: driver.set_mode({"permission_mode": "yolo"}), lambda: driver.steer("no turn runs")):
    try:
        bad()
    except AgentError:
        continue
    raise SystemExit("accepted a bad setting or a steer with no turn")
driver.set_model("sonnet")
driver.set_effort("high")
driver.set_mode({"permission_mode": "plan"})
driver.set_mode({"permission_mode": "default"})
picked = lambda: [agent_driver.load_meta("rocket-cl-3").get(key) for key in ("model_picked", "effort_picked")]
if picked() != [True, True]:
    raise SystemExit("a model and effort no turn ran on yet are not saved as picked")
driver.send("Count slowly from 1 to 200, one number per line.")
wait_for(driver, "the partial reply", lambda e: e["type"] == "message.delta")
if picked() != [True, True]:
    raise SystemExit("a picked model or effort was forgotten before it replied")
driver.steer("Then say queued.")
driver.interrupt()
wait_for(driver, "the interrupted turn", lambda e: e["type"] == "turn.end")
if picked() != [None, None]:
    raise SystemExit("a model and effort that replied still read as only picked")
driver.send("Say ok.")
end = time.time() + 60
while len(of(driver, "turn.end")) < 3 and time.time() < end:
    time.sleep(0.02)
ends = of(driver, "turn.end")
if [e["status"] for e in ends] != ["interrupted", "completed", "completed"] or settled(driver, "idle") != "idle":
    raise SystemExit("ended " + repr(ends) + " in " + driver.state())
users = [(e["text"], e["turn"]) for e in of(driver, "message") if e["role"] == "user"]
if users != [("Count slowly from 1 to 200, one number per line.", ends[0]["turn"]), ("Then say queued.", ends[1]["turn"]), ("Say ok.", ends[2]["turn"])]:
    raise SystemExit("the prompts ran as " + repr(users))
if [c.get("model") for c in controls("set_model")] != ["sonnet"] or [c["settings"] for c in controls("apply_flag_settings")] != [{"effortLevel": "high"}] or [c["mode"] for c in controls("set_permission_mode")] != ["plan", "default"] or len(controls("interrupt")) != 1:
    raise SystemExit("sent " + repr(sent()))
costs = [e["cost_usd"] for e in of(driver, "usage") if "cost_usd" in e]
if costs != [0.0303625, 0.095292, 0.0038532]:
    raise SystemExit("cost per turn " + repr(costs))
meta = agent_driver.load_meta("rocket-cl-3")
if (meta["model"], meta["effort"], meta["mode"]) != ("sonnet", "high", {"permission_mode": "default"}):
    raise SystemExit("meta " + repr(meta))
driver.stop(True)
transcript(meta["conversation"])
agent_driver.save_meta("rocket-cl-3", {**meta, "model_picked": True, "effort_picked": True})
driver = ClaudeDriver("rocket-cl-3", **fake("limit"))
driver.open(WORK, conversation=meta["conversation"], model="sonnet", effort="high")
if flag(argv(), "--effort") != "high":
    raise SystemExit("opened with " + repr(argv()))
driver.send("What word did I ask you to say last time? One word.")
wait_for(driver, "the turn the limit ended", lambda e: e["type"] == "turn.end" and e["status"] == "failed")
if picked() != [True, True]:
    raise SystemExit("a picked model or effort was forgotten by a turn it never replied in")
driver.stop()
print("ok")'

probe "a queued message is withdrawn by its id, the rest leave as Claude takes them, and one it took is refused" '
def queue(session, script):
    """Runs `script` up to four queued messages and returns its driver and their items by text."""
    driver = ClaudeDriver(session, **script)
    driver.open(WORK)
    driver.send("Write a 300 word story about a lighthouse.")
    wait_for(driver, "the partial reply", lambda e: e["type"] == "message.delta")
    for what in ("apple", "banana", "cherry", "date"):
        driver.steer("Say " + what + ".")
    full = wait_for(driver, "the full queue", lambda e: e["type"] == "queued" and len(e["messages"]) == 4)
    return driver, {m["text"]: m["item"] for m in full["messages"]}

def refused(driver, item):
    try:
        driver.unqueue(item)
    except AgentError as exc:
        return str(exc)
    raise SystemExit("withdrew " + item)

def lists(driver):
    return [" ".join(m["text"][4:-1] for m in e["messages"]) for e in of(driver, "queued")]

driver, items = queue("rocket-cl-33", fake("queue"))
if refused(driver, "nobody") != "that message is no longer queued" or controls("cancel_async_message"):
    raise SystemExit("asked Claude for a message nobody queued")
driver.unqueue(items["Say banana."])
wait_for(driver, "the empty queue", lambda e: e["type"] == "queued" and not e["messages"])
if [c["message_uuid"] for c in controls("cancel_async_message")] != [items["Say banana."]]:
    raise SystemExit("asked " + repr(controls("cancel_async_message")))
# Claude joins what it takes together into one prompt, so the last one never comes back under its own text.
if lists(driver) != ["apple", "apple banana", "apple banana cherry", "apple banana cherry date", "apple cherry date", "cherry date", "date", ""]:
    raise SystemExit("listed " + repr(lists(driver)))
wait_for(driver, "the second turn to end", lambda e: e["type"] == "turn.end" and len(of(driver, "turn.end")) == 2)
users = [(e["text"], e["turn"]) for e in of(driver, "message") if e["role"] == "user"]
prompts = ["Write a 300 word story about a lighthouse.", "Say apple.\nSay cherry.\nSay date."]
if users != list(zip(prompts, [e["turn"] for e in of(driver, "turn.end")])):
    raise SystemExit("the prompts ran as " + repr(users))
began = of(driver, "turn.start")[1]
if (began.get("prompt"), began.get("item")) != (prompts[1], items["Say date."]):
    raise SystemExit("the second turn started with " + repr(began))
if refused(driver, items["Say date."]) != "that message is no longer queued":
    raise SystemExit("a taken message reads as queued")
driver.stop()

# The recording again, with Claude taking the message just before it is asked to drop it.
script = home / "queue-taken.ndjson"
text = (CLAUDE / "queue.ndjson").read_text()
script.write_text(text.replace("\"cancelled\":true", "\"cancelled\":false").replace("\"state\":\"cancelled\"", "\"state\":\"started\""))
claude = fake("queue")
claude["claude"][2] = str(script)
driver, items = queue("rocket-cl-34", claude)
if refused(driver, items["Say banana."]) != "Claude already took that message" or "apple cherry date" not in lists(driver):
    raise SystemExit("a message taken first left " + repr(lists(driver)))
driver.stop()
refused(CodexDriver("rocket-cl-35", **argvs("turn")), "x")
print("ok")'

probe "a mode Claude changes to by itself is saved as the mode of the session, and a status that names none or an unknown one is not" '
steps = [json.loads(line) for line in (CLAUDE / "turn.ndjson").read_text().splitlines()]
result = next(s for s in steps if s["msg"]["type"] == "result")
def status(**fields):
    return {"dir": "in", "msg": {"type": "system", "subtype": "status", "status": None, **fields}}
script = home / "own-mode.ndjson"
script.write_text("".join(json.dumps(s) + "\n" for s in steps[:6] + [status(permissionMode="acceptEdits"), status(), status(permissionMode="yolo"), result]))
claude = fake("turn")
claude["claude"][2] = str(script)
driver = ClaudeDriver("rocket-cl-49", **claude)
driver.open(WORK, mode={"permission_mode": "plan"})
if agent_driver.load_meta("rocket-cl-49")["mode"] != {"permission_mode": "plan"}:
    raise SystemExit("opened with " + repr(agent_driver.load_meta("rocket-cl-49")))
driver.send("Go ahead.")
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
if agent_driver.load_meta("rocket-cl-49")["mode"] != {"permission_mode": "acceptEdits"} or controls("set_permission_mode"):
    raise SystemExit("saved " + repr(agent_driver.load_meta("rocket-cl-49")) + " after " + repr(sent()))
driver.stop()
print("ok")'

probe "the board learns versions from Claude without changing aliases or blocking a poll" '
import shlex
from functools import partial
from unittest.mock import patch
from pullman import accounts, claude_driver, settings
from pullman.actions import claude
from pullman.cache import Cache
from pullman.config import ClaudeConfig

claude.adopt(ClaudeConfig(command=shlex.join(fake("wake")["claude"])))
cache = Cache()
account = accounts.Account("claude", "a")
other = accounts.Account("claude", "b")
# Switch accounts between choosing the cache key and running its background lookup.
with patch.object(accounts, "current", return_value=account) as current, patch.object(cache, "get") as get:
    claude.model_labels(cache)
    key, _, read = get.call_args.args
    assert key == "claude-models:a"
    current.return_value = other
    with patch.object(accounts, "prepare") as prepare, patch.object(claude, "list_models", return_value=[]) as lookup:
        read()
        prepare.assert_called_once_with(account)
        assert account.id in lookup.call_args.args[0]
        prepare.side_effect = accounts.ProviderError("unavailable")
        assert read().labels == {} and lookup.call_count == 1
with patch.object(accounts, "current", return_value=account), patch.object(accounts, "prepare"):
    assert claude.model_labels(cache) == {}
    for _ in range(100):
        labels = claude.model_labels(cache)
        if labels:
            break
        time.sleep(.05)
    choices = [m for m in settings.model_choices(labels) if m["agent"] == "claude"]
    assert [m["id"] for m in choices] == list(settings.MODELS)
    assert [m["label"] for m in choices] == ["Fable 5.2", "Opus 5.5", "Sonnet 5.5", "Haiku 5.5"], choices
    assert settings.model_label("opus", labels) == "Opus 5.5"
    assert settings.model_label("claude-opus-4-8", labels) == "Opus 4.8"
    assert "--safe-mode" in argv() and "--no-session-persistence" in argv()
    assert len(controls("initialize")) == 1
    # Run refreshes synchronously so each assertion sees the result at that instant.
    start = cache.peek(key).ts
    replies = [AgentError("timeout"), [], [{"id": "opus", "label": "Opus 6"}]]
    with (
        patch.object(cache, "get", partial(cache.get, blocking=True)),
        patch("pullman.cache.time") as clock,
        patch.object(claude, "list_models", side_effect=replies) as lookup,
    ):
        clock.time.return_value = start + 3599
        assert claude.model_labels(cache) == labels and lookup.call_count == 0
        clock.time.return_value = start + 3600
        assert claude.model_labels(cache) == labels and lookup.call_count == 1
        clock.time.return_value = start + 4199
        assert claude.model_labels(cache) == labels and lookup.call_count == 1
        with patch.object(accounts, "current", return_value=other):
            assert claude.model_labels(cache) == {}
        clock.time.return_value = start + 4200
        assert claude.model_labels(cache) == {"opus": "Opus 6"} and lookup.call_count == 3
cache.close()
models = claude_driver._models({"models": [
    {"value": "haiku", "displayName": "Haiku", "resolvedModel": "claude-haiku-4-5-20251001"},
    {"value": "sonnet"}, {"value": "claude-opus-5"}]})
assert [m["label"] for m in models] == ["Haiku 4.5", "Sonnet", "Opus 5"], models
print("ok")'

probe "a resume passes --resume, the models come from Claude, and a Claude that dies reads as exited" '
LEVELS = ["low", "medium", "high", "xhigh", "max"]
transcript(SID)
driver = ClaudeDriver("rocket-cl-4", **fake("resume", "--then-die", "API Error: the connection broke"))
if driver.open(WORK, conversation=SID) != SID or flag(argv(), "--resume") != SID or "--session-id" in argv():
    raise SystemExit("resumed with " + repr(argv()))
want = [
    {"id": "opus", "label": "Opus 5.5", "default": True, "efforts": LEVELS}, {"id": "fable", "label": "Fable 5.2", "default": False, "efforts": LEVELS},
    {"id": "sonnet", "label": "Sonnet 5.5", "default": False, "efforts": LEVELS}, {"id": "haiku", "label": "Haiku 5.5", "default": False, "efforts": LEVELS},
    {"id": "claude-opus-4-8", "label": "Opus 4.8", "default": False, "efforts": []},
]
if driver.models() != want:
    raise SystemExit("models " + repr(driver.models()))
pid = driver._info["pid"]
driver.send("What word did I ask you to say last time? One word.")
wait_for(driver, "the exit", lambda e: e["type"] == "state" and e["state"] == "exited")
if [e["status"] for e in of(driver, "turn.end")] != ["completed"] or of(driver, "message")[-1]["text"] != "Done":
    raise SystemExit("the turn before the exit was lost: " + repr(driver.history()))
if [(e["level"], e["text"]) for e in of(driver, "notice")] != [("error", "API Error: the connection broke")]:
    raise SystemExit("noticed " + repr(of(driver, "notice")))
if not gone("rocket-cl-4", pid) or settled(driver, "exited") != "exited":
    raise SystemExit("the host outlived its claude in " + driver.state())
idle = ClaudeDriver("rocket-cl-9", **fake("resume"))
if idle.models() != want or "--no-session-persistence" not in argv() or "--session-id" in argv() or agent_driver.socket_path("rocket-cl-9").exists():
    raise SystemExit("listed the models with " + repr(argv()))
lines = (CLAUDE / "resume.ndjson").read_text().splitlines()[:2]
script = home / "defaults.ndjson"
def asking(*flags):
    script.write_text("\n".join(lines) + "\n")
    return fake(str(script.with_suffix("")), *flags)["claude"]
# Past the end of its script the fake refuses every request.
named, own = claude_driver.list_efforts(asking())
if own:
    raise SystemExit("a Claude that tells no default level gave " + repr(own))
if [named.get(name) for name in ("", "opus", "claude-opus-5-5", "claude-opus-4-8", "gpt-6-luna")] != [LEVELS, LEVELS, LEVELS, [], None]:
    raise SystemExit("the levels read " + repr(named))
# A Claude that tells the level it applies to the model it was switched to, and refuses one model.
applied = [("default", "medium"), ("opus", "medium"), ("fable", None), ("sonnet", "x; rm"), ("haiku", "high")]
for n, (model, level) in enumerate(applied):
    for subtype, more, answer in (("set_model", {"model": model}, {}), ("get_settings", {}, {"applied": {"effort": level}})):
        rid = subtype + str(n)
        refused = model == "fable"
        reply = {"subtype": "error", "error": "no access"} if refused else {"subtype": "success", "response": answer}
        lines.append(json.dumps({"dir": "out", "msg": {"type": "control_request", "request_id": rid, "request": {"subtype": subtype, **more}}}))
        lines.append(json.dumps({"dir": "in", "msg": {"type": "control_response", "response": {**reply, "request_id": rid}}}))
        if refused:
            break
# Before the first switch Claude is on the model the user picked, whose level can differ from the "default" entry.
lines[2:2] = [
    json.dumps({"dir": "out", "msg": {"type": "control_request", "request_id": "start", "request": {"subtype": "get_settings"}}}),
    "",
]
for start, mine in ((None, {}), ("low", {"": "low"})):
    lines[3] = json.dumps({"dir": "in", "msg": {"type": "control_response", "response": {"subtype": "success", "request_id": "start", "response": {"applied": {"effort": start}}}}})
    own = claude_driver.list_efforts(asking())[1]
    if own != {**mine, "opus": "medium", "claude-opus-5-5": "medium", "haiku": "high", "claude-haiku-5-5": "high"}:
        raise SystemExit("the default levels read " + repr(own) + " with the level " + repr(start) + " at the start")
if [c["model"] for c in controls("set_model")] != [model for model, _ in applied]:
    raise SystemExit("switched to " + repr(controls("set_model")))
# The first model has told its level by then.
del lines[8:]
partway = claude_driver.list_efforts(asking("--then-die", "gone"))
if partway != (named, None):
    raise SystemExit("a Claude that exits partway gave " + repr(partway))
print("ok")'

probe "a resume logs the turns of the transcript the log lacks, once, as backfill before the live turn" '
cid = "5e55a0d1-0003-4abc-8def-000000000003"
said = lambda role, text, **more: {"type": role, "message": {"role": role, "content": text}, **more}
used = lambda tool, name, given: said("assistant", [{"type": "tool_use", "id": tool, "name": name, "input": given}])
done = lambda tool, text, **more: said("user", [{"type": "tool_result", "tool_use_id": tool, "content": text, "is_error": "is_error" in more}], **{k: v for k, v in more.items() if k != "is_error"})
stamp = lambda s: "2026-12-08T10:%02d:%02d.000Z" % divmod(s, 60)
records = [
    said("user", "<system-reminder>kept out</system-reminder>", uuid="meta-1", isMeta=True),
    said("user", "Make the file", uuid="u-1", promptId="p-1", timestamp=stamp(0)),
    {"type": "assistant", "timestamp": stamp(5), "message": {"id": "msg_1", "model": "claude-haiku-4-5", "content": [{"type": "text", "text": "Writing it."}],
     "usage": {"input_tokens": 2, "cache_read_input_tokens": 100, "output_tokens": 5}}},
    used("toolu_1", "Write", {"file_path": "made.txt", "content": "new\n"}),
    done("toolu_1", "written", toolUseResult={"type": "update", "originalFile": "old\n"}, timestamp=stamp(8)),
    used("toolu_2", "Bash", {"command": "rm made.txt"}),
    done("toolu_2", "refused", is_error=True, permissionDecision={"decision": "reject"}, timestamp=stamp(12)),
    {"type": "assistant", "isSidechain": True, "message": {"id": "msg_side", "content": [{"type": "text", "text": "a subagent"}]}},
    said("user", [{"type": "text", "text": "Now wait"}], uuid="u-2", promptId="p-2", timestamp=stamp(60)),
    used("toolu_3", "Bash", {"command": "sleep 99"}),
    said("user", [{"type": "text", "text": "[Request interrupted by user for tool use]"}], uuid="u-3", promptId="p-2", timestamp=stamp(90)),
]
(WORK / "made.txt").write_text("not what the transcript replaced\n")
transcript(cid, records)
filled = lambda d: [(e["type"], e.get("turn"), e.get("item"), e.get("text") or e.get("status")) for e in d.history() if e.get("backfill")]
driver = ClaudeDriver("rocket-cl-20", **fake("resume"))
driver.open(WORK, conversation=cid)
want = [
    ("message", "p-1", "u-1", "Make the file"), ("message", "p-1", "msg_1:0", "Writing it."),
    ("tool.end", "p-1", "toolu_1", "completed"), ("tool.end", "p-1", "toolu_2", "declined"), ("turn.end", "p-1", None, "completed"),
    ("message", "p-2", "u-2", "Now wait"), ("turn.end", "p-2", None, "interrupted"), ("usage", None, None, None),
]
if filled(driver) != want:
    raise SystemExit("backfilled " + repr(filled(driver)))
# Each event keeps the time of its transcript record, and a turn ends at its last one.
from datetime import datetime
at = lambda s: datetime.fromisoformat(stamp(s)).timestamp()
timed = {e.get("item") or e["turn"]: e["at"] for e in driver.history() if e.get("backfill") and e["type"] != "usage"}
if timed != {"u-1": at(0), "msg_1:0": at(5), "toolu_1": at(8), "toolu_2": at(12), "p-1": at(12), "u-2": at(60), "p-2": at(90)}:
    raise SystemExit("backfilled at " + repr(timed))
write = next(e for e in driver.history() if e.get("item") == "toolu_1")["changes"][0]
if (write["change"], write["added"], write["removed"], write["diff"]) != ("update", 1, 1, "@@ -1 +1 @@\n-old\n+new\n"):
    raise SystemExit("the write read " + repr(write))
usage = of(driver, "usage")[-1]
if usage["last"]["input"] != 102 or usage["context_window"] != 200_000:
    raise SystemExit("usage " + repr(usage))
driver.send("What word did I ask you to say last time? One word.")
wait_for(driver, "the live turn", lambda e: e["type"] == "turn.end" and not e.get("backfill"))
last = max(e["seq"] for e in driver.history() if e.get("backfill"))
if any(e["seq"] < last for e in driver.history() if e["type"] == "message" and not e.get("backfill")):
    raise SystemExit("the live turn came before the backfill")
driver.stop()
woke = "<task-notification>\n<task-id>b1</task-id>\n<summary>Monitor event: &quot;push &amp; gate&quot;</summary>\n<event>PUSH-EXIT=0\n</event>\n</task-notification>"
records += [said("user", "And a third", uuid="u-4", promptId="p-4"), {"type": "assistant", "message": {"id": "msg_4", "content": [{"type": "text", "text": "Third."}]}},
            used("toolu_4", "Agent", {"description": "Look around"}), done("toolu_4", "launched", toolUseResult={"isAsync": True, "status": "async_launched"}),
            used("toolu_5", "Agent", {"description": "Look again"}), done("toolu_5", "seen", toolUseResult={"status": "completed", "content": [{"type": "text", "text": "seen"}]}),
            said("user", woke, uuid="u-5"), {"type": "assistant", "message": {"id": "msg_5", "content": [{"type": "text", "text": "Pushed."}]}}]
transcript(cid, records)
again = ClaudeDriver("rocket-cl-20", **fake("resume"))
again.open(WORK, conversation=cid)
if filled(again) != want + [("message", "p-4", "u-4", "And a third"), ("message", "p-4", "msg_4:0", "Third."),
                            ("tool.end", "p-4", "toolu_4", "completed"), ("tool.end", "p-4", "toolu_5", "completed"), ("turn.end", "p-4", None, "completed"),
                            ("message", "u-5", "u-5", "Monitor event: \"push & gate\": `PUSH-EXIT=0`"), ("message", "u-5", "msg_5:0", "Pushed."),
                            ("turn.end", "u-5", None, "completed"), ("usage", None, None, None)]:
    raise SystemExit("backfilled again " + repr(filled(again)[len(want):]))
# Only the subagent launched into the background works on after its call.
if [e["item"] for e in of(again, "tool.end") if e.get("background")] != ["toolu_4"]:
    raise SystemExit("marked as in the background " + repr(of(again, "tool.end")))
# Only the background task notice says where it came from.
if [e.get("origin") for e in of(again, "message") if e["role"] == "user" and e.get("backfill")] != [None, None, None, "task"]:
    raise SystemExit("origins " + repr(of(again, "message")))
again.stop()
print("ok")'

probe "a resume that lost a background agent counts each turn from the cost Claude restored" '
cid = "5e55a0d1-0004-4abc-8def-000000000004"
transcript(cid, [{"type": "cost-state", "totalCostUSD": 0.001}, {"type": "cost-state", "totalCostUSD": 0.00608642}])
driver = ClaudeDriver("rocket-cl-21", **fake("lost"))
driver.open(WORK, conversation=cid)
empty = wait_for(driver, "the empty turn", lambda e: e["type"] == "turn.end")
driver.send("What word did I ask you to say last time? One word.")
wait_for(driver, "the turn after it", lambda e: e["type"] == "turn.end" and e["turn"] != empty["turn"])
costs = [(e["cost_usd"], e["total_cost_usd"]) for e in of(driver, "usage") if "cost_usd" in e]
if costs != [(0.0, 0.00608642), (0.00065639, 0.00674281)]:
    raise SystemExit("cost per turn " + repr(costs))
named = [e["text"] for e in of(driver, "message") if e["turn"] == empty["turn"] and e.get("origin") == "task"]
if len(named) != 1 or "Run 100-second sleep and report" not in named[0]:
    raise SystemExit("the empty turn names the lost agent as " + repr(named))
driver.stop()
print("ok")'

probe "a resume where Claude does not restore the saved cost counts the turn from zero" '
cid = "5e55a0d1-0005-4abc-8def-000000000005"
transcript(cid, [{"type": "cost-state", "totalCostUSD": 5.0}])
driver = ClaudeDriver("rocket-cl-22", **fake("resume"))
driver.open(WORK, conversation=cid)
driver.send("What word did I ask you to say last time? One word.")
wait_for(driver, "the live turn", lambda e: e["type"] == "turn.end")
costs = [(e["cost_usd"], e["total_cost_usd"]) for e in of(driver, "usage") if "cost_usd" in e]
if costs != [(0.00276824, 0.00276824)]:
    raise SystemExit("cost per turn " + repr(costs))
driver.stop()
print("ok")'

probe "a refused resume or a bad setting fails the open and leaves no host behind" '
other = "5e55a0d1-0002-4abc-8def-000000000002"
transcript(other)
driver = ClaudeDriver("rocket-cl-5", **fake("resume", "--refuse", "No conversation found with session ID: " + other))
try:
    driver.open(WORK, conversation=other)
except AgentError as exc:
    if "No conversation found" not in str(exc):
        raise SystemExit("refused with " + str(exc))
else:
    raise SystemExit("opened a conversation Claude refused")
if agent_driver.socket_path("rocket-cl-5").exists() or agent_driver.load_meta("rocket-cl-5") or driver.state() != "exited":
    raise SystemExit("a refused open left a host behind")
for bad in (lambda: driver.open(WORK, conversation="not-an-id"), lambda: driver.open(WORK, model="codex"),
            lambda: driver.open(WORK, effort="high; rm"), lambda: driver.open(WORK, mode={"approval_policy": "never"}), lambda: driver.send("hi")):
    try:
        bad()
    except AgentError as exc:
        # The fake refuses every start, so its own words mean a bad setting reached it.
        if "No conversation found" not in str(exc):
            continue
    raise SystemExit("accepted a bad open")
print("ok")'

probe "a Claude prompt holds its place until taken, and can be recalled when a background turn got ahead" '
from pullman.claude_driver import ClaudeSession
session = ClaudeSession("rocket-cl-ahead", **fake("turn"))
session._say = lambda text, **fields: None
hear = session._on_message
state = lambda item, to: hear({"type": "command_lifecycle", "command_uuid": item, "state": to})
begin = lambda turn: hear({"type": "system", "subtype": "init", "uuid": turn})
result = lambda: hear({"type": "result", "subtype": "success"})
queued = lambda: [[m["text"] for m in e["messages"]] for e in session.log.read() if e["type"] == "queued"]
def busy():
    try:
        session.send("second")
        return False
    except AgentError:
        return True
def steers():
    try:
        session.steer("and this")
        return True
    except AgentError:
        return False
if steers():
    raise SystemExit("steered with no turn running or starting")
first = session.send("$first")["message"]
if not steers():
    raise SystemExit("lost a message sent before the turn started")
begin("background")
state(first, "queued")
result()
if not busy() or queued() != [["$first"]]:
    raise SystemExit("a background turn let a second prompt in, with " + repr(queued()))
state(first, "started")
begin("own")
hear({"type": "user", "isReplay": True, "uuid": first, "message": {"role": "user", "content": "/first"}})
if not busy():
    raise SystemExit("took a prompt while the first one ran")
result()
state(first, "completed")
# Withdrawn before Claude took it, and one Claude never echoes.
recalled = session.send("recalled")["message"]
begin("background-2")
state(recalled, "queued")
state(recalled, "cancelled")
result()
session.send("never echoed")
begin("quiet")
result()
# Taken and then withdrawn, so the turn Claude opens next is not for it.
withdrawn = session.send("withdrawn")["message"]
state(withdrawn, "started")
state(withdrawn, "cancelled")
begin("background-3")
result()
if busy() or queued() != [["$first"], [], ["recalled"], []]:
    raise SystemExit("still held a place after " + repr(queued()))
starts = [(e["turn"], e.get("prompt"), e.get("item")) for e in session.log.read() if e["type"] == "turn.start"]
if starts != [("background", None, None), ("own", "/first", first), ("background-2", None, None), ("quiet", None, None), ("background-3", None, None)]:
    raise SystemExit("the turns started with " + repr(starts))
print("ok")'

probe "Claude and Codex say once that a retry got through" '
from pullman.claude_driver import ClaudeSession
told = lambda session: [e["type"] for e in session.log.read()
                        if e["type"] == "retry.over" or e.get("retry")]
claude = ClaudeSession("rocket-cl-retry", **fake("turn"))
begin = {"type": "stream_event", "event": {"type": "message_start", "message": {"id": "msg_1"}}}
retry = {"type": "system", "subtype": "api_retry", "error": "overloaded"}
for message in ({"type": "system", "subtype": "init", "uuid": "t1"}, begin, retry, retry, {**begin, "parent_tool_use_id": "toolu_1"}, begin, begin):
    claude._on_message(message)
if told(claude) != ["notice", "notice", "retry.over"]:
    raise SystemExit("Claude told " + repr(told(claude)))
codex = CodexDriver("rocket-codex-retry", **argvs("turn"))
codex.thread, codex._children = TH, {"child": ("call", "t1")}
def hear(method, thread=TH, **params):
    codex._on_notification(method, {"threadId": thread, "turnId": "t1", "turn": {"id": "t1"}, **params})
begun = lambda thread=TH: hear("item/started", thread, item={"type": "reasoning", "id": "r"})
hear("turn/started"), begun(), hear("error", willRetry=True, error={"message": "Reconnecting... 1/5"}), begun("child")
if told(codex) != ["notice"]:
    raise SystemExit("a subagent ended the retry: " + repr(told(codex)))
begun(), begun(), hear("error", willRetry=False, error={"message": "Reconnecting... failed"})
if told(codex) != ["notice", "retry.over"]:
    raise SystemExit("Codex told " + repr(told(codex)))
print("ok")'

probe "a prompt reaches the agent when a turn starts or ends just before it, and is sent once" '
from pullman.agent_driver import WrongTurn, deliver
class Turns:
    """Reports `state`, while `runs` says for each command in turn whether a turn runs."""
    def __init__(self, state, *runs): self.state, self.runs, self.took = lambda: state, list(runs), []
    def send(self, text): return self.take("send", self.runs.pop(0), text)
    def steer(self, text): return self.take("steer", not self.runs.pop(0), text)
    def take(self, name, refused, text):
        if refused:
            raise WrongTurn(name)
        self.took.append(name)
for turns, want in ((Turns("idle", False), "send"), (Turns("working", True), "steer"), (Turns("idle", True, True), "steer"),
                    (Turns("working", False, False), "send"), (Turns("idle", True, False, False), "send")):
    deliver(turns, "go")
    if turns.took != [want] or turns.runs:
        raise SystemExit("delivered with " + repr((turns.took, turns.runs)) + ", not " + want)
broken = Turns("idle")
def cut(text): raise AgentError("the Claude host is gone")
broken.send = cut
try:
    deliver(broken, "go")
    raise SystemExit("hid a lost connection")
except AgentError as exc:
    if broken.took or "gone" not in str(exc):
        raise SystemExit("answered a lost connection with " + repr((broken.took, exc)))
# The refusal keeps its kind on the way through the host.
driver = ClaudeDriver("rocket-cl-wrong", **fake("turn"))
driver.open(WORK)
for command in (driver.steer, driver.send):
    if command == driver.send:
        driver.send("Run the tests.")
    try:
        command("too early or too late")
        raise SystemExit("took a prompt in the wrong turn")
    except WrongTurn:
        pass
driver.stop()
print("ok")'

probe "an unwritable log keeps no Claude running and no session busy when it ends over an open approval" '
from unittest.mock import patch
from pullman.claude_driver import ClaudeSession
for end in ("stop", "exit"):
    session = ClaudeSession("rocket-cl-full-" + end, **fake("turn"))
    session.open(WORK)
    session.send("Run the tests.")
    for _ in range(500):
        if session.state() == "waiting_approval":
            break
        time.sleep(0.02)
    child = session._proc
    if session.state() != "waiting_approval" or not session._pending:
        raise SystemExit("never asked, in " + session.state())
    with patch.object(session.log, "_keep", side_effect=OSError()):
        if end == "stop":
            session.stop()
        else:
            child.kill()
        if not session.exited.wait(10):
            raise SystemExit("the host would never exit after a " + end)
    if session.state() != "exited" or session.turn or child.poll() is None:
        raise SystemExit("after a " + end + " left " + repr((session.state(), session.turn, child.poll())))
print("ok")'

probe "a full disk delays events but loses none, and never stops a Claude turn or answer halfway" '
import errno
from unittest.mock import patch
from pullman import account_moves, sessions
from pullman.actions import questions
from pullman.claude_driver import ClaudeSession
from pullman.drivers import Drivers
full = OSError(errno.ENOSPC, "No space left on device")
# The disk takes part of a line before it is full.
log = agent_driver.EventLog(home / "full.ndjson")
log.append("s", "notice", {"text": "before"})
class Partial:
    """A file on a disk that takes three more bytes."""
    def __init__(self, out): self.out, self.room = out, 3
    def __enter__(self): return self
    def __exit__(self, *args): self.out.close()
    def __getattr__(self, name): return getattr(self.out, name)
    def write(self, data):
        if not self.room:
            raise full
        took, self.room = self.out.write(data[:self.room]), 0
        return took
real = pathlib.Path.open
def filling(path, *args, **kwargs):
    out = real(path, *args, **kwargs)
    return Partial(out) if args[:1] == ("ab",) else out
with patch.object(pathlib.Path, "open", filling):
    for text in ("one", "two"):
        log.append("s", "notice", {"text": text}, hold=True)
    try:
        log.append("s", "notice", {"text": "not held"})
        raise SystemExit("hid a failed write from a caller that asked for it")
    except OSError:
        pass
    if [e["text"] for e in log.read(1)] != ["one", "two"]:
        raise SystemExit("history lacks what is held: " + repr(log.read()))
if [e["text"] for e in agent_driver.read_events(log.path)] != ["before"]:
    raise SystemExit("a part of a line stayed")
# A session opened again before the retry numbers on after the events its last log still holds.
agent_driver.HELD_RETRY = 0.3
name = "rocket-reopened"
first = agent_driver.EventLog(agent_driver.log_path(name))
first.append(name, "state", {"state": "idle"})
with patch.object(first, "_keep", side_effect=full):
    first.append(name, "notice", {"text": "held"}, hold=True)
    first.append(name, "state", {"state": "exited"}, hold=True)
agent_driver.settle_exited(name)
second = agent_driver.EventLog(first.path)
second.append(name, "state", {"state": "starting"})
time.sleep(0.6)
second.append(name, "state", {"state": "idle"})
if [(e["seq"], e.get("state") or e["text"]) for e in agent_driver.read_events(first.path)] != [(1, "idle"), (2, "held"), (3, "exited"), (4, "starting"), (5, "idle")]:
    raise SystemExit("a session opened again logged " + first.path.read_text())
# What a Claude host held when it died is written from the copies of the board.
name = "rocket-host-died"
first = agent_driver.EventLog(agent_driver.log_path(name))
first.append(name, "state", {"state": "idle"})
agent_driver.shared_log(first.path).copy([{"seq": 2, "at": 1.0, "session": name, "type": "state", "state": "working"}])
agent_driver.log_starting(name)
if [(e["seq"], e["state"]) for e in agent_driver.read_events(first.path)] != [(1, "idle"), (2, "working"), (3, "starting")]:
    raise SystemExit("after its host died, the session logged " + first.path.read_text())
agent_driver.HELD_RETRY = 0.05
log.append("s", "notice", {"text": "after"})
if [e["text"] for e in agent_driver.read_events(log.path)] != ["before", "one", "two", "after"] or log.read() != agent_driver.read_events(log.path):
    raise SystemExit("the log caught up as " + log.path.read_text())
# With no further event, the held ones still reach the file once there is space.
with patch.object(log, "_keep", side_effect=full) as tries:
    log.append("s", "notice", {"text": "last"}, hold=True)
    for _ in range(500):
        if tries.call_count > 2:
            break
        time.sleep(0.02)
for _ in range(500):
    if log.read() == agent_driver.read_events(log.path):
        break
    time.sleep(0.02)
if [e["text"] for e in agent_driver.read_events(log.path)][-2:] != ["after", "last"] or tries.call_count < 3:
    raise SystemExit("an idle log never caught up: " + log.path.read_text())
# What looks only at the latest turn or a whole saved log takes the held events too, each once.
sessions.adopt("rocket")
name = "rocket-ask-0123456789ab"
latest = agent_driver.EventLog(agent_driver.log_path(name))
def turn(number, status, **end):
    latest.append(name, "turn.start", {"turn": number}, hold=True)
    latest.append(name, "message", {"turn": number, "role": "assistant", "text": "said in " + number}, hold=True)
    latest.append(name, "turn.end", {"turn": number, "status": status, **end}, hold=True)
def check(when, error, number, count):
    found = account_moves.last_error(latest.path, log=True)
    said = agent_driver.said_last_turn(latest.path)
    copied = [e["seq"] for e in agent_driver.LogCopy(latest.path).read()]
    replies = [row["replies"] for row in questions.questions(Drivers()) if row["session"] == name]
    got = (found and found.text, said, copied, replies)
    if got != (error, "said in " + number, list(range(1, count + 1)), [int(number)]):
        raise SystemExit(when + " the log reads as " + repr(got))
turn("1", "failed", error="API Error: 500")
check("after a failed turn", "API Error: 500", "1", 3)
before = latest.path.read_bytes()
with patch.object(latest, "_keep", side_effect=full):
    turn("2", "completed")
    check("while a turn is held", None, "2", 6)
    if latest.path.read_bytes() != before:
        raise SystemExit("the disk was not full")
latest.append(name, "state", {"state": "exited"})
check("once written", None, "2", 7)
# The board still has copies of events that the Claude host has written.
copies, shared = agent_driver.read_events(latest.path)[3:], agent_driver.shared_log(latest.path)
# A retry still due would write the copies to the file.
for _ in range(500):
    if shared.retry is None:
        break
    time.sleep(0.02)
shared.copy(copies)
check("with copies of written events", None, "2", 7)
latest.path.unlink()
if agent_driver.last_turn(latest.path) != copies:
    raise SystemExit("without its file the turn reads as " + repr(agent_driver.last_turn(latest.path)))
# A turn that starts, asks, is answered and ends while nothing can be written.
session = ClaudeSession("rocket-cl-disk", **fake("turn"))
session.open(WORK)
def until(what, done):
    for _ in range(500):
        if done():
            return
        time.sleep(0.02)
    raise SystemExit("never " + what + ", in " + repr((session.state(), session.turn)))
with patch.object(session.log, "_keep", side_effect=full), patch.object(agent_driver, "write_json", side_effect=full):
    session.send("Run the tests.")
    until("asked", lambda: session.state() == "waiting_approval")
    session.approve(next(iter(session._pending)), "accept")
    until("ended", lambda: session.state() == "idle" and session.turn is None)
session._emit("notice", level="info", text="space again")
kept = agent_driver.read_events(session.log.path)
if [e["seq"] for e in kept] != list(range(1, len(kept) + 1)):
    raise SystemExit("the log has gaps: " + repr([e["seq"] for e in kept]))
if [e["status"] for e in kept if e["type"] == "turn.end"] != ["completed"] or [e["decision"] for e in kept if e["type"] == "approval.resolved"] != ["accept"]:
    raise SystemExit("the log misses the end of the turn or the answer: " + repr(kept[-6:]))
# Settings picked meanwhile read as picked at once, and reach the file with no further change.
codex = CodexDriver("rocket-codex-disk", **argvs("turn"))
codex.open(WORK, mode={"sandbox": "danger-full-access"})
def stored(driver):
    return json.loads(agent_driver.meta_path(driver.session).read_text())["mode"]
for driver, new in ((session, {"permission_mode": "bypassPermissions"}), (codex, {"sandbox": "read-only"})):
    old = stored(driver)
    with patch.object(agent_driver, "write_json", side_effect=full) as tries:
        driver.set_mode(new)
        if stored(driver) != old or agent_driver.load_meta(driver.session)["mode"] != new:
            raise SystemExit(driver.agent + " reads " + repr((stored(driver), agent_driver.load_meta(driver.session))))
        until("tried to save again", lambda: tries.call_count > 2)
    until("saved " + repr(new), lambda: stored(driver) == new)
# A retry never undoes what was saved after it, here or by another process.
newest = {"sandbox": "workspace-write"}
elsewhere = lambda: agent_driver.meta_path(codex.session).write_text(json.dumps({"mode": newest}))
for save in (lambda: codex.set_mode(newest), elsewhere):
    with patch.object(agent_driver, "write_json", side_effect=full):
        codex.set_mode({"sandbox": "danger-full-access"})
    save()
    time.sleep(0.2)
    if stored(codex) != newest or agent_driver.load_meta(codex.session)["mode"] != newest:
        raise SystemExit("an old retry brought back " + repr(stored(codex)))
codex.detach()
session.stop()
print("ok")'

probe "the board reads what was picked for a Claude session on a full disk, also after it restarts" '
from pullman.drivers import Drivers
name = "rocket-pr-83"
board = Drivers()
# After the picks, Claude changes its mode by itself during a turn.
steps = [json.loads(line) for line in (CLAUDE / "interrupt.ndjson").read_text().splitlines()]
own = {"dir": "in", "msg": {"type": "system", "subtype": "status", "status": None, "permissionMode": "acceptEdits"}}
script = home / "own-mode-disk.ndjson"
script.write_text("".join(json.dumps(s) + "\n" for s in steps[:9] + steps[12:16] + [own, steps[-1]] + steps[9:12]))
claude = fake("interrupt")
claude["claude"][2] = str(script)
driver = ClaudeDriver(name, **claude)
driver.open(WORK, mode={"permission_mode": "bypassPermissions"})
board.add(name, driver)
path = agent_driver.meta_path(name)
before = path.read_text()
picks = {"model": "sonnet", "effort": "high", "mode": {"permission_mode": "plan"}}
def check(when, board):
    meta, shown = agent_driver.load_meta(name), board.describe(name)
    if {key: meta.get(key) for key in picks} != picks or {key: shown.get(key) for key in picks} != picks:
        raise SystemExit(when + " the board reads " + repr((meta, shown)))
    if not meta.get("model_picked") or not meta.get("effort_picked"):
        raise SystemExit(when + " the picks do not read as picked: " + repr(meta))
# A folder nobody can write stands in for the full disk, as the Claude host is another process.
path.parent.chmod(0o500)
try:
    for key, value in picks.items():
        board.command(name, {"command": "set_" + key, key: value})
        if agent_driver.load_meta(name).get(key) != value:
            raise SystemExit("a picked " + key + " reads as " + repr(agent_driver.load_meta(name)))
    check("on a full disk", board)
    driver.send("Go ahead.")
    picks["mode"] = {"permission_mode": "acceptEdits"}
    end = time.time() + 60
    while agent_driver.load_meta(name).get("mode") != picks["mode"] and time.time() < end:
        time.sleep(0.02)
    check("after Claude changed its mode", board)
    # A restarted board has no copies, and gets them from the host.
    driver.detach()
    agent_driver._copied.clear()
    if agent_driver.load_meta(name) != json.loads(before):
        raise SystemExit("the disk was not full")
    driver = ClaudeDriver.rejoin(name)
    board = Drivers()
    board.add(name, driver)
    check("after a restart", board)
    if path.read_text() != before:
        raise SystemExit("the disk took the settings")
finally:
    path.parent.chmod(0o700)
end = time.time() + 60
while path.read_text() == before and time.time() < end:
    time.sleep(0.02)
check("once saved", board)
# The copy ends with the file it stood in for.
board.command(name, {"command": "set_mode", "mode": {"permission_mode": "default"}})
if agent_driver.load_meta(name) != json.loads(path.read_text()) or board.describe(name)["mode"] != {"permission_mode": "default"}:
    raise SystemExit("an old copy hides " + path.read_text())
driver.stop()
print("ok")'

probe "a log that holds too much drops finished pieces first, then other pieces, then the oldest events, and says how many were lost" '
from unittest.mock import patch
log = agent_driver.EventLog(home / "overfull.ndjson")
agent_driver.HELD_EVENTS = 20
def add(kind, times=1, **fields):
    for _ in range(times):
        log.append("s", kind, fields, hold=True)
def told():
    return [e["text"] for e in log.read() if "disk stayed full" in e.get("text", "")]
said = "Events lost because the disk stayed full: "
with patch.object(log, "_keep", side_effect=OSError()):
    add("turn.start", turn="t")
    add("message.delta", 10, item="a", text="x")
    add("message", item="a", role="assistant", text="x" * 10)
    add("approval.request", request="r")
    add("message.delta", 8, item="b", text="y")
    if [e["seq"] for e in log.read()] != [1, 2, *range(12, 22)] or told():
        raise SystemExit("finished pieces left " + repr(log.read()))
    add("usage", 9)
    if [e["type"] for e in log.read()[:3]] != ["turn.start", "message", "approval.request"] or told() != [said + "3."]:
        raise SystemExit("other pieces left " + repr(log.read()))
    agent_driver.HELD_BYTES = 2000
    add("notice", text="z" * 3000)
log.append("s", "state", {"state": "idle"})
kept = agent_driver.read_events(log.path)
# All but the nine finished pieces and the last two events is lost.
if [(e["seq"], e["type"]) for e in kept] != [(30, "notice"), (31, "notice"), (32, "state")] or told() != [said + "21."] or log.read() != kept:
    raise SystemExit("the log kept " + repr([(e["seq"], e["type"]) for e in kept]) + " and says " + repr(told()))
print("ok")'

probe "a board restarted on a full disk rejoins its Codex session, one it cannot rejoin leaves no Codex running, and a start that fails on a full disk logs why" '
import errno
from unittest.mock import patch
from pullman.drivers import Drivers
agent_driver.HELD_RETRY = 0.05
full = OSError(errno.ENOSPC, "No space left on device")
name = "rocket-codex-rejoin"
left_by_a_board(name)
path = agent_driver.log_path(name)
before = path.read_text()
with patch.object(agent_driver.EventLog, "_keep", side_effect=full), patch.object(agent_driver, "write_json", side_effect=full):
    driver = CodexDriver.reattach(name, **argvs("resume"))
    if driver.state() != "idle" or driver.thread != TH or path.read_text() != before:
        raise SystemExit("rejoined as " + repr((driver.state(), driver.thread)))
for _ in range(500):
    kept = agent_driver.read_events(path)
    if kept == driver.history() and "opened_at" in agent_driver.meta_path(name).read_text():
        break
    time.sleep(0.02)
else:
    raise SystemExit("the files never caught up: " + path.read_text())
if [e["seq"] for e in kept] != list(range(1, len(kept) + 1)):
    raise SystemExit("the log has gaps: " + path.read_text())
driver.detach()
children, start = [], codex_driver.start_child
def starting(*args):
    children.append(start(*args))
    return children[-1]
with patch.object(codex_driver, "start_child", starting), patch.object(CodexDriver, "_backfill", side_effect=full):
    try:
        CodexDriver.reattach(name, **argvs("resume"))
        raise SystemExit("rejoined without its history")
    except OSError:
        pass
if not children or any(child.poll() is None for child in children):
    raise SystemExit("left Codex running")
# The disk fills once `starting` is logged, in this board or before a restart.
keep = agent_driver.EventLog._keep
def filling(log, event):
    if event.get("state") != "starting":
        raise full
    keep(log, event)
def launched(name):
    try:
        Drivers({"codex": argvs("turn")}).launch(name, "codex", WORK).started()
        raise SystemExit("a start whose settings were not saved reads as started")
    except AgentError:
        pass
left_by_a_board("rocket-codex-midstart")
agent_driver.log_starting("rocket-codex-midstart")
for name, fail, why in (("rocket-codex-nostart", launched, "No space left on device"),
                        ("rocket-codex-midstart", Drivers().reattach, "while the session started")):
    path = agent_driver.log_path(name)
    with patch.object(agent_driver.EventLog, "_keep", filling), patch.object(agent_driver, "write_json", side_effect=full):
        fail(name)
        if agent_driver.last_state(agent_driver.read_events(path)) != "starting":
            raise SystemExit("the disk was not full for " + name)
    for _ in range(500):
        kept = agent_driver.read_events(path)
        if agent_driver.last_state(kept) == "exited":
            break
        time.sleep(0.02)
    if why not in kept[-2].get("text", "") or kept[-1].get("state") != "exited":
        raise SystemExit("a failed start of " + name + " logged " + repr(kept[-3:]))
print("ok")'

probe "a Codex turn that started counts as sent when its settings cannot be saved" '
from unittest.mock import patch
driver = CodexDriver("rocket-unsaved", **argvs("turn"))
driver.thread, driver._state = TH, "idle"
driver.set_model("codex:gpt-6-luna")
driver._request = lambda *args, **kwargs: {"turn": {"id": "t"}}
with patch.object(agent_driver, "write_json", side_effect=OSError()):
    if driver.send("go") != {"turn": "t"} or driver._picked:
        raise SystemExit("a started turn read as refused")
print("ok")'

probe "a Claude that dies during a turn ends that turn with its reason, and takes prompts once reopened" '
from pullman.claude_driver import ClaudeSession
CHILD = """
import json, sys
for line in sys.stdin:
    asked = json.loads(line)
    if asked["type"] == "user":
        if asked["message"]["content"] == "work":
            print(json.dumps({"type": "system", "subtype": "init", "uuid": "t1"}), flush=True)
        if asked["message"]["content"] == "nested":
            print(json.dumps({"type": "system", "subtype": "init", "uuid": "t2"}) + chr(10) + "[" * 200000, flush=True)
            continue
        sys.exit("out of memory")
    answer = {"subtype": "success", "request_id": asked["request_id"], "response": {}}
    print(json.dumps({"type": "control_response", "response": answer}), flush=True)
"""
session = ClaudeSession("rocket-cl-dies", claude=[sys.executable, "-c", CHILD], timeout=5)
for text in ("not taken", "work", "nested"):
    session.exited.clear()
    session.open(WORK)
    session.send(text)
    if not session.exited.wait(10):
        raise SystemExit("never noticed the exit")
ends = [(e["turn"], e["status"], e["error"]) for e in session.log.read() if e["type"] == "turn.end"]
if ends != [("t1", "failed", "out of memory"), ("t2", "failed", "Claude sent a message nested too deeply")] or session.state() != "exited":
    raise SystemExit("ended with " + repr(ends))
print("ok")'

probe "a malformed or oversized line from the Claude host does not leave the board waiting on it" '
import socket
from pullman import agenthost
ours, host = socket.socketpair()
driver = ClaudeDriver("rocket-cl-wire", **fake("turn"))
driver._sock = ours
import threading
threading.Thread(target=driver._read, args=(ours,), daemon=True).start()
def say(raw):
    host.sendall(raw + b"\n")
for bad in (b"{\"id\": [1]}", b"{\"id\": {}}", b"[" * 200000):
    say(bad)
say(b"{\"event\": {\"type\": \"state\", \"state\": \"idle\"}}")
if settled(driver, "idle") != "idle":
    raise SystemExit("a malformed reply stopped the reader")
claude_driver.WIRE_LIMIT = agenthost.WIRE_LIMIT = 300
event = {"seq": 7, "at": 1.5, "session": "s", "type": "tool.output", "text": "x" * 400}
shown = json.loads(agenthost._line({"event": event}))["event"]
if (shown["seq"], shown["type"], shown["level"]) != (7, "notice", "warning"):
    raise SystemExit("the host sent " + repr(shown))
agenthost.WIRE_LIMIT = 500
if json.loads(agenthost._line({"event": event, "held": [event]})) != {"event": shown, "held": [shown]}:
    raise SystemExit("an oversized held event no longer counts as held")
agenthost.WIRE_LIMIT = 300
if "too large" not in json.loads(agenthost._line({"id": 3, "result": "x" * 400}))["error"]:
    raise SystemExit("an oversized answer went out")
say(b"x" * 400)
if settled(driver, "exited") != "exited" or driver._sock is not None:
    raise SystemExit("read past the limit")
print("ok")'

probe "an agent that exits while a process it started holds its output open reads as exited" '
from pullman.claude_driver import ClaudeSession
def held(argv):
    return ["sh", "-c", "sleep 20 & exec \"$@\"", "sh", *argv]
shared, private, claude = argvs("turn"), argvs("turn", refuse=True), fake("turn")
shared["proxy_argv"], private["stdio_argv"], claude["claude"] = held(shared["proxy_argv"]), held(private["stdio_argv"]), held(claude["claude"])
# A turn on the shared server goes on without the proxy.
for driver, skill, ends in (
    (CodexDriver("rocket-pr-held", **shared), None, []),
    (CodexDriver("rocket-pr-held-own", **private), None, [("failed", True)]),
    (ClaudeSession("rocket-cl-held", **claude), "check", [("failed", True)]),
):
    driver.open(WORK)
    driver.send("7" if skill else "$check 7", *([skill] if skill else []))
    driver.history = driver.log.read
    wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
    began = time.monotonic()
    driver._proc.kill()
    wait_for(driver, "the exit", lambda e: e["type"] == "state" and e["state"] == "exited")
    if time.monotonic() - began > 10 or [(e["status"], e.get("lost")) for e in of(driver, "turn.end")] != ends:
        raise SystemExit("after the exit " + repr(driver.history()[-4:]))
print("ok")'

probe "a Claude that exits before the first message to it still fails the open with its reason" '
import threading
from pullman.claude_driver import ClaudeSession
class Late(ClaudeSession):
    """Sends nothing before Claude exited, and before the reader saw that when `seen`."""
    def _control(self, request, timeout=None):
        self._proc.wait(10) if not self.seen else self.exited.wait(10)
        return super()._control(request, timeout)
    def _read(self, proc, channel):
        if not self.seen:
            held.wait(10)
        super()._read(proc, channel)
held = threading.Event()
for seen in (True, False):
    session = Late("rocket-cl-late", **fake("turn", "--refuse", "the MCP config is broken"))
    session.seen = seen
    try:
        session.open(WORK)
    except AgentError as exc:
        if str(exc) != "the MCP config is broken":
            raise SystemExit("with the exit " + ("seen" if seen else "unseen") + ", failed with " + str(exc))
    else:
        raise SystemExit("opened a Claude that exited")
held.set()
print("ok")'

probe "a message sent any time before Claude reports the first turn joins it, and a late one starts the next" '
import threading
from pullman.drivers import Drivers
heard, gate = home / "early-heard", home / "early-gate"
CHILD = """
import json, pathlib, sys, time
for line in sys.stdin:
    asked = json.loads(line)
    if asked["type"] == "user":
        with open(sys.argv[1], "a") as out:
            out.write(json.dumps(asked["message"]["content"]) + chr(10))
        continue
    while not pathlib.Path(sys.argv[2]).exists():
        time.sleep(0.02)
    answer = {"subtype": "success", "request_id": asked["request_id"], "response": {}}
    print(json.dumps({"type": "control_response", "response": answer}), flush=True)
"""
def said(count):
    for _ in range(500):
        lines = [json.loads(line) for line in heard.read_text().splitlines()] if heard.exists() else []
        if len(lines) >= count:
            break
        time.sleep(0.02)
    return lines
board = Drivers({"claude": {"claude": [sys.executable, "-c", CHILD, str(heard), str(gate)], "timeout": 5}})
def prompted(driver, cid): driver.send("first")
pending = board.launch("rocket-pr-41", "claude", WORK, then=prompted)
failed = []
def page(command):
    try:
        board.command("rocket-pr-41", command)
    except AgentError as exc:
        failed.append(str(exc))
waiting = [threading.Thread(target=page, args=(c,)) for c in
           ({"command": "send", "text": "while starting"}, {"command": "send", "text": "notes", "skill": "plan"})]
for t in waiting:
    t.start()
time.sleep(0.2)
gate.touch()
for t in waiting:
    t.join(20)
driver = pending.started()
# Claude has yet to report the turn, so the session still reads idle.
if driver.state() != "idle":
    raise SystemExit("the turn began early, in " + driver.state())
page({"command": "send", "text": "just after"})
got = said(4)
if failed or got[0] != "first" or got[-1] != "just after" or sorted(got[1:3]) != ["/plan notes", "while starting"]:
    raise SystemExit("Claude heard " + repr(got) + " and the page " + repr(failed))
board.end("rocket-pr-41")
heard.unlink()
board.launch("rocket-pr-42", "claude", WORK).started()
board.command("rocket-pr-42", {"command": "steer", "text": "ahead of the first"})
if said(1) != ["ahead of the first"]:
    raise SystemExit("a message with no turn to join was lost: " + repr(said(1)))
for bad in ({"command": "steer"}, {"command": "send", "text": ""}, {"command": "send", "text": 3}):
    try:
        board.command("rocket-pr-42", bad)
        raise SystemExit("took " + repr(bad))
    except AgentError as exc:
        if "needs text" not in str(exc):
            raise SystemExit("refused " + repr(bad) + " with " + str(exc))
board.end("rocket-pr-42")
print("ok")'

probe "Claude starts able to switch to never asking later, except as root or where it never asks already" '
from pullman.claude_driver import ClaudeSession
allow = "--allow-dangerously-skip-permissions"
for uid, modes, want in ((501, (None, "default", "plan"), True), (501, ("bypassPermissions",), False), (0, (None, "default", "plan"), False)):
    os.geteuid = lambda: uid
    for mode in modes:
        session = ClaudeSession("rocket-cl-allow", **fake("turn"))
        session.open(WORK, mode={"permission_mode": mode})
        session.stop()
        args = argv()
        if (allow in args) != want or flag(args, "--permission-mode") != mode:
            raise SystemExit(f"as {uid} in {mode}, started claude with " + repr(args))
print("ok")'

probe "a launch returns while Claude starts, reads starting, holds commands until the start ends, and logs why a start failed, also after the agent ran, and steers a message sent meanwhile into the turn the start began" '
import threading
from pullman import sessions
from pullman.drivers import Drivers
sessions.adopt("rocket")
gate = RECORD.parent / "claude-may-start"
gate.unlink(missing_ok=True)
board = Drivers({"claude": fake("turn", "--hold", str(gate))})
order = []
pending = board.launch("rocket-pr-31", "claude", WORK, then=lambda driver, cid: order.append("then"), prompt="first words")
events = agent_driver.read_events(agent_driver.log_path("rocket-pr-31"))
logged = agent_driver.last_state(events)
if [e.get("messages") for e in events] != [None, [{"item": None, "text": "first words"}]]:
    raise SystemExit("the prompt of a held start was logged as " + repr(events))
if pending.state() != "starting" or board.running("rocket-pr-31") is not pending or logged != "starting":
    raise SystemExit("a held start read " + pending.state() + " and logged " + repr(logged))
if board.describe("rocket-pr-31") != {"view": "agent", "agent": "claude", "model": None, "effort": None, "mode": {}}:
    raise SystemExit("a held start was described as " + repr(board.describe("rocket-pr-31")))
if [s.name for s in board.live()] != ["rocket-pr-31"] or board.launched("rocket-pr-31") != WORK:
    raise SystemExit("a held start was left out of the live sessions")
command = threading.Thread(target=lambda: (board.command("rocket-pr-31", {"command": "send", "text": "hello"}), order.append("send")))
command.start()
time.sleep(0.2)
if order:
    raise SystemExit("a command went out before the agent ran: " + repr(order))
gate.touch()
command.join(60)
driver = board.running("rocket-pr-31")
if order != ["then", "send"] or driver is pending or driver.state() == "starting":
    raise SystemExit("after the start the order was " + repr(order) + " with " + repr(driver))
end = time.time() + 60
while not [m for m in sent() if m.get("type") == "user"] and time.time() < end:
    time.sleep(0.02)
if [m["message"]["content"] for m in sent() if m.get("type") == "user"] != ["hello"]:
    raise SystemExit("Claude was sent " + repr(sent()))
board.end("rocket-pr-31")

board = Drivers({"claude": fake("turn", "--refuse", "the MCP config is broken")})
pending = board.launch("rocket-pr-32", "claude", WORK, prompt="first words")
try:
    pending.started()
    raise SystemExit("a refused start reads as started")
except AgentError as exc:
    if "the MCP config is broken" not in str(exc):
        raise SystemExit("the refused start said " + str(exc))
tail = [(e["type"], e.get("state") or e.get("text")) for e in agent_driver.read_events(agent_driver.log_path("rocket-pr-32"))]
if tail[0] != ("state", "starting") or tail[-1] != ("state", "exited") or "the MCP config is broken" not in tail[-2][1]:
    raise SystemExit("a refused start logged " + repr(tail))
if [kind for kind, _ in tail].count("queued") != 1:
    raise SystemExit("a refused start lost its prompt: " + repr(tail))
if board.running("rocket-pr-32") is not None or board.describe("rocket-pr-32") != {"view": "terminal"}:
    raise SystemExit("a refused start is still held")

def unrecorded(driver, cid):
    raise OSError("the state directory is read-only")
board = Drivers({"claude": fake("turn")})
pending = board.launch("rocket-pr-33", "claude", WORK, then=unrecorded)
try:
    pending.started()
    raise SystemExit("a start whose launch was not recorded reads as started")
except AgentError as exc:
    if "the state directory is read-only" not in str(exc):
        raise SystemExit("the unrecorded start said " + str(exc))
tail = [(e["type"], e.get("state") or e.get("text")) for e in agent_driver.read_events(agent_driver.log_path("rocket-pr-33"))]
if ("state", "exited") not in tail or "the state directory is read-only" not in str(tail[-1][1]):
    raise SystemExit("an unrecorded start logged " + repr(tail))
if board.running("rocket-pr-33") is not None or pending.driver.state() != "exited":
    raise SystemExit("an unrecorded start left its agent running")

gate.unlink()
board = Drivers({"claude": fake("turn", "--hold", str(gate))})
calls = []
def prompted(driver, cid):
    driver.state = lambda: "working"
    driver.steer = lambda text: calls.append(("steer", text))
    driver.send = lambda text, skill=None: calls.append(("send", text, skill))
board.launch("rocket-pr-34", "claude", WORK, then=prompted)
waiting = [threading.Thread(target=board.command, args=("rocket-pr-34", c)) for c in
           ({"command": "send", "text": "hello"}, {"command": "send", "text": "notes", "skill": "plan"})]
for t in waiting:
    t.start()
time.sleep(0.2)
gate.touch()
for t in waiting:
    t.join(60)
if sorted(calls) != [("steer", "/plan notes"), ("steer", "hello")]:
    raise SystemExit("a message sent while the start ran reached a working agent as " + repr(calls))
calls.clear()
board.command("rocket-pr-34", {"command": "send", "text": "more"})
driver = board.running("rocket-pr-34")
driver.agent = "antigravity"
board.command("rocket-pr-34", {"command": "send", "text": "wait"})
del driver.agent
log = agent_driver.EventLog(agent_driver.log_path("rocket-pr-34"))
log.append("rocket-pr-34", "turn.start", {"turn": "t1"})
driver.state = lambda: "waiting_approval"
board.command("rocket-pr-34", {"command": "send", "text": "in the turn"})
log.append("rocket-pr-34", "turn.end", {"turn": "t1", "status": "completed"})
board.command("rocket-pr-34", {"command": "send", "text": "between turns"})
board.command("rocket-pr-34", {"command": "steer", "text": "steered between turns"})
# Codex can hold a running turn before its start is logged.
driver.turn = "t2"
for kind in ("send", "steer"):
    board.command("rocket-pr-34", {"command": kind, "text": "adopted " + kind})
if calls != [("steer", "more"), ("steer", "wait"), ("steer", "in the turn"), ("send", "between turns", None),
             ("send", "steered between turns", None), ("steer", "adopted send"), ("steer", "adopted steer")]:
    raise SystemExit("messages sent to a busy agent reached it as " + repr(calls))
board.end("rocket-pr-34")
print("ok")'

probe "the host runs the board's code even when the session directory holds a pullman package, from a relative state directory" '
state_root = pathlib.Path(os.environ["AGENT_STATE"])
os.chdir(state_root.parent)
state.adopt(pathlib.Path(state_root.name))
decoy = home / "decoy"
(decoy / "pullman").mkdir(parents=True, exist_ok=True)
(decoy / "pullman" / "__init__.py").write_text("")
(decoy / "pullman" / "agenthost.py").write_text("raise SystemExit(3)\n")
driver = ClaudeDriver("rocket-cl-6", **fake("turn"))
driver.open(decoy)
if agent_driver.load_meta("rocket-cl-6")["cwd"] != str(decoy) or driver.state() != "idle":
    raise SystemExit("opened in " + repr(agent_driver.load_meta("rocket-cl-6")) + " as " + driver.state())
driver.stop()
print("ok")'

probe "a host reads outdated once a file it loaded changes or it runs another folder's package, as one that reports no code does" '
import shutil
from pullman.drivers import Drivers
from pullman.providers import file_stamp
board = Drivers()
driver = ClaudeDriver("rocket-cl-7", **fake("turn"))
driver.open(WORK)
board.add("rocket-cl-7", driver)
if driver.outdated() or "outdated" in board.describe("rocket-cl-7"):
    raise SystemExit("a fresh host reads outdated: " + repr(board.describe("rocket-cl-7")))
if board.describe("rocket-cl-7").get("commands") != list(agent_driver.PAGE_COMMANDS):
    raise SystemExit("a fresh host names its commands as " + repr(board.describe("rocket-cl-7")))
driver.stop()
if driver.outdated() or driver.host_commands() is not None:
    raise SystemExit("a stopped driver reads outdated or names commands")
copy = home / "older"
shutil.rmtree(copy, ignore_errors=True)
shutil.copytree(pathlib.Path(agent_driver.__file__).parent, copy / "pullman", ignore=shutil.ignore_patterns("__pycache__", "target"))
# The host imports an unchanged copy, as one started before the board restarted on another folder.
boot = f"import sys, runpy; sys.path.insert(0, {str(copy)!r}); runpy.run_module(\"pullman.agenthost\", run_name=\"__main__\", alter_sys=True)"
older = ClaudeDriver("rocket-cl-8", host_argv=[sys.executable, "-c", boot], **fake("turn"))
older.open(WORK)
board.add("rocket-cl-8", older)
if not older.outdated() or board.describe("rocket-cl-8").get("outdated") is not True:
    raise SystemExit("a host on another folder reads current: " + repr(board.describe("rocket-cl-8")))
older.stop()
code = copy / "pullman" / "agenthost.py"
stamps = {str(code): file_stamp(code)}
if agent_driver.code_changed(stamps):
    raise SystemExit("an unchanged file reads changed")
code.write_text(code.read_text() + "\n")
if not agent_driver.code_changed(stamps):
    raise SystemExit("a changed file reads unchanged")
if not agent_driver.code_changed(None) or not agent_driver.code_changed({}):
    raise SystemExit("a host that names no code reads current")
print("ok")'

section "subagents and file changes"

probe "a Codex subagent's tool calls sit inside its agent call, which ends with its answer, and a file change carries its diff" '
driver = CodexDriver("rocket-pr-3", **argvs("subagent"))
driver.open(WORK)
driver.send("Spawn one subagent.")
end = wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
CALL = "call_rocketsub0001"
starts, ends = of(driver, "tool.start"), of(driver, "tool.end")
call = next(e for e in starts if e["item"] == CALL)
if (call["kind"], call["title"], call.get("detached"), "parent" in call) != ("agent", "echo_task", True, False):
    raise SystemExit("the agent call started as " + repr(call))
inside = [(e["type"], e["title"], e["turn"], e.get("output")) for e in starts + ends if e.get("parent") == CALL]
if inside != [("tool.start", "/bin/zsh -lc '"'"'echo hi'"'"'", end["turn"], None), ("tool.end", "/bin/zsh -lc '"'"'echo hi'"'"'", end["turn"], "hi\n")]:
    raise SystemExit("inside the agent call " + repr(inside))
done = next(e for e in ends if e["item"] == CALL)
if (done["status"], done["output"]) != ("completed", "finished") or done["seq"] < max(e["seq"] for e in ends if e.get("parent") == CALL):
    raise SystemExit("the agent call ended as " + repr(done))
# The subagent'"'"'s own messages, turn and states stay out of the conversation.
said = [e["text"] for e in of(driver, "message")]
if len(said) != 3 or said[-1] != "done" or "finished" in said or "finished" in "".join(e["text"] for e in of(driver, "message.delta")):
    raise SystemExit("messages " + repr(said))
if len(of(driver, "turn.start")) != 1 or len(of(driver, "turn.end")) != 1 or [e["state"] for e in of(driver, "state")] != ["idle", "working", "idle"]:
    raise SystemExit("logged " + repr([e["type"] for e in driver.history()]))
changes = next(e for e in ends if e["kind"] == "file_change")["changes"]
want = [
    {"path": "/work/rocket/done.txt", "change": "add", "added": 1, "removed": 0, "diff": "@@ -0,0 +1 @@\n+ok\n"},
    {"path": "/work/rocket/notes.txt", "change": "update", "added": 1, "removed": 1, "diff": "@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three\n"},
]
if changes != want or next(e for e in starts if e["kind"] == "file_change")["changes"] != want:
    raise SystemExit("changes " + repr(changes))
if agent_driver.load_meta("rocket-pr-3")["subagents"] != {}:
    raise SystemExit("a subagent that ended is still recorded: " + repr(agent_driver.load_meta("rocket-pr-3")))
driver.stop()
print("ok")'

probe "a Codex session at rest runs something while a subagent works or left a command running" '
from pullman.actions import pr_sessions
lines = (SCRIPTS / "subagent.ndjson").read_text().splitlines()
started = max(i for i, line in enumerate(lines) if '"'"'"kind":"started"'"'"' in line)
def asks(rpc_id, method, answer):
    return [json.dumps({"dir": "out", "msg": {"id": rpc_id, "method": method, "params": {}}}),
            json.dumps({"dir": "in", "msg": {"id": rpc_id, **answer}})]
# Sent inside a request of its own, so that no check is under way when these arrive.
def arrives(rpc_id, *events):
    ask, answer = asks(rpc_id, "thread/backgroundTerminals/list", commands(0))
    return [ask, *events, answer]
def turn(status): return {"result": {"data": [{"id": "t", "items": [], "status": status}]}}
def refused(why): return {"error": {"code": -32600, "message": why}}
def commands(count): return {"result": {"data": [{"processId": "1", "itemId": "a", "command": "make"}] * count}}
gone = refused("thread not loaded: x")
cases = [(commands(0), turn("inProgress"), True), (commands(0), turn("completed"), False), (commands(0), refused("busy"), True), (gone, gone, False)]
steps = lines[: started + 1] + lines[-2:]
for i, (left, answer, _) in enumerate(cases):
    steps += asks(90 + 3 * i, "thread/backgroundTerminals/list", commands(0)) + asks(91 + 3 * i, "thread/backgroundTerminals/list", left)
    steps += asks(92 + 3 * i, "thread/turns/list", answer)
# Its record dropped, only its commands are asked about. Then it finishes and one is listed.
steps += asks(198, "thread/backgroundTerminals/list", commands(0)) + asks(199, "thread/backgroundTerminals/list", commands(0))
steps += arrives(202, *[line for line in lines if '"'"'"kind":"completed"'"'"' in line])
steps += asks(200, "thread/backgroundTerminals/list", commands(0)) + asks(201, "thread/backgroundTerminals/list", commands(1))
script = home / "subagent-outlives-turn.ndjson"
script.write_text("\n".join(steps) + "\n")
driver = CodexDriver("rocket-bg-1", **argvs(script))
driver.open(WORK)
driver.send("Spawn one subagent.")
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
if settled(driver, "idle") != "idle":
    raise SystemExit("the session reads " + driver.state())
for left, answer, runs in cases:
    if pr_sessions.left_running(driver) is not runs:
        raise SystemExit("a subagent Codex answers " + repr((left, answer)) + " for reads as " + ("ended" if runs else "running"))
if {(p["threadId"], p["itemsView"]) for p in asked("thread/turns/list")} != {("0b9e6a52-9004-7004-8a00-000000000004", "notLoaded")}:
    raise SystemExit("asked about " + repr(asked("thread/turns/list")))
if agent_driver.load_meta("rocket-bg-1")["subagents"] != {}:
    raise SystemExit("a subagent whose thread is gone is still recorded: " + repr(agent_driver.load_meta("rocket-bg-1")))
if pr_sessions.left_running(driver) is not False:
    raise SystemExit("a subagent whose thread is gone still reads as running")
driver.background_commands()
wait_for(driver, "the end of the subagent", lambda e: e["type"] == "tool.end" and e["kind"] == "agent")
if pr_sessions.left_running(driver) is not True:
    raise SystemExit("the command a finished subagent left running went unnoticed")
if [p["threadId"] for p in asked("thread/backgroundTerminals/list")][-2:] != [driver.thread, "0b9e6a52-9004-7004-8a00-000000000004"]:
    raise SystemExit("asked for the commands of " + repr(asked("thread/backgroundTerminals/list")))
driver.detach()
# A restarted board still knows of the finished subagent, until Codex lists no command for it.
lines = (SCRIPTS / "reattach-ended-turn.ndjson").read_text().splitlines()
steps = lines[:7] + lines[13:15]
def listed(first, *counts):
    return [line for i, count in enumerate(counts) for line in asks(first + i, "thread/backgroundTerminals/list", commands(count))]
steps += listed(90, 0, 1, 0, 0, 0)
# Then the agent gives it more work, so the board follows it again.
CH1 = "0b9e6a52-9004-7004-8a00-000000000004"
nudge = {"type": "subAgentActivity", "id": "nudge-1", "kind": "interacted", "agentThreadId": CH1, "agentPath": "/root/echo_task"}
def tells(method, thread, **params): return json.dumps({"dir": "in", "msg": {"method": method, "params": {"threadId": thread, **params}}})
steps += arrives(96, tells("item/completed", "0b9e6a52-9001-7001-8a00-000000000001", item=nudge, turnId="t"),
                 *asks(97, "thread/resume", {"result": {}}))
steps.append(json.dumps({"dir": "in", "msg": {"id": 7, "method": "item/commandExecution/requestApproval", "params": {"threadId": CH1, "turnId": "t", "itemId": "c", "command": "make"}}}))
steps += listed(98, 0, 0) + asks(100, "thread/turns/list", turn("inProgress"))
steps += arrives(101, tells("serverRequest/resolved", CH1, requestId=7))
steps += asks(102, "thread/turns/list", turn("inProgress")) + asks(103, "turn/interrupt", {"result": {}})
steps += arrives(104, tells("item/completed", "0b9e6a52-9001-7001-8a00-000000000001", item=dict(nudge, id="done-1", kind="completed"), turnId="t"))
script.write_text("\n".join(steps) + "\n")
driver = CodexDriver.reattach("rocket-bg-1", **argvs(script))
settled(driver, "idle")
if [pr_sessions.left_running(driver) for _ in range(3)] != [True, False, False]:
    raise SystemExit("after a restart, the command of a finished subagent went unnoticed or outlived its end")
driver.background_commands()
if list(agent_driver.load_meta("rocket-bg-1")["subagents"]) != [CH1]:
    raise SystemExit("a finished subagent that was given more work is not recorded: " + repr(agent_driver.load_meta("rocket-bg-1")))
asks_for = wait_for(driver, "the approval the subagent asks for", lambda e: e["type"] == "approval.request" and e["title"] == "make")
opened = [(e["title"], e.get("parent")) for e in of(driver, "tool.start") if e["item"] == "nudge-1"]
if asks_for["parent"] != "nudge-1" or opened != [("echo_task", None)]:
    raise SystemExit("its new work shows under " + repr((asks_for, opened)))
if pr_sessions.left_running(driver) is not True:
    raise SystemExit("a finished subagent that was given more work reads as ended")
driver.background_commands()
if not driver.interrupt_children(set()) or asked("turn/interrupt")[-1]["threadId"] != CH1:
    raise SystemExit("a pause left a finished subagent that was given more work running")
driver.background_commands()
wait_for(driver, "the end of its new work", lambda e: e["type"] == "tool.end" and e["item"] == "nudge-1")
if agent_driver.load_meta("rocket-bg-1")["subagents"] != {}:
    raise SystemExit("it is still recorded after its new work: " + repr(agent_driver.load_meta("rocket-bg-1")))
driver.stop()
print("ok")'

probe "a restarted board follows the subagents that started before it, and fills each agent call's answer" '
left_by_a_board("rocket-pr-11")
seen = agent_driver.EventLog(agent_driver.log_path("rocket-pr-11")).seq
driver = CodexDriver.reattach("rocket-pr-11", **argvs("reattach-subagent"))
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end" and e["seq"] > seen and not e.get("backfill"))
CH1 = "0b9e6a52-9004-7004-8a00-000000000004"
if request("thread/resume")["params"]["threadId"] != TH or asked("thread/resume")[1] != {"threadId": CH1, "excludeTurns": True}:
    raise SystemExit("resumed " + repr(asked("thread/resume")))
fresh = driver.history(after=seen)
calls = [(e["type"], e["item"], e.get("parent"), e.get("output"), bool(e.get("backfill"))) for e in fresh if e["type"] in ("tool.start", "tool.end")]
want = [
    # Finished while nobody listened: its answer and its steps are read from the subagent.
    ("tool.end", "call_rocketsub0009", None, "notes read", True),
    ("tool.end", "exec-0b9e6a52-9a16-7a16-8a00-00000000aa16", "call_rocketsub0009", "hi\n", True),
    # Still running: its call opens, its finished work is logged inside it, and it ends live.
    ("tool.start", "call_rocketsub0001", None, None, True),
    ("tool.end", "exec-0b9e6a52-9006-7006-8a00-000000000006", "call_rocketsub0001", "hi\n", True),
    ("tool.end", "call_rocketsub0001", None, "finished", False),
    # Spawned through the collab tool: its subagent sits inside the spawn, and the wait carries its answer.
    ("tool.end", "call_rocketsub0030", None, None, False),
    ("tool.end", "exec-0b9e6a52-9a26-7a26-8a00-00000000aa26", "call_rocketsub0030", "hi\n", False),
    ("tool.end", "call_rocketsub0031", None, "all good", False),
]
if calls != want:
    raise SystemExit("logged " + repr(calls))
if "finished" in [e.get("text") for e in fresh if e["type"] == "message"]:
    raise SystemExit("the subagent said its answer into the conversation")
# Only the spawn ended while its subagent worked on.
if [e["item"] for e in fresh if e.get("background")] != ["call_rocketsub0030"]:
    raise SystemExit("marked as in the background " + repr([e for e in fresh if e.get("background")]))
if agent_driver.load_meta("rocket-pr-11")["subagents"] != {}:
    raise SystemExit("a subagent that ended is still recorded: " + repr(agent_driver.load_meta("rocket-pr-11")))
driver.stop()
print("ok")'

probe "a restarted board follows a subagent still running from a turn the log saw end, whether or not it was messaged or the session exited meanwhile" '
CH1, CALL = "0b9e6a52-9004-7004-8a00-000000000004", "call_rocketsub0001"
# The second run finds the parent messaged the subagent in a later turn the board missed.
lines = (SCRIPTS / "reattach-ended-turn.ndjson").read_text().splitlines()
missed = next(i for i, line in enumerate(lines) if line.startswith('"'"'{"dir":"in","msg":{"id":3,'"'"'))
reply = json.loads(lines[missed])
nudge = {"type": "subAgentActivity", "id": "subagent-interacted-1", "kind": "interacted", "agentThreadId": CH1, "agentPath": "/root/echo_task"}
later = dict(reply["msg"]["result"]["data"][0], id="0b9e6a52-9003-7003-8a00-000000000003", items=[nudge])
reply["msg"]["result"]["data"].insert(0, later)
messaged = home / "reattach-messaged.ndjson"
messaged.write_text("\n".join(lines[:missed] + [json.dumps(reply)] + lines[missed + 1 :]) + "\n")
for session, script in (("rocket-pr-12", "reattach-ended-turn"), ("rocket-pr-14", messaged), ("rocket-pr-20", "reattach-ended-turn")):
    seen = spawn_and_leave(session)
    # The third run finds a log that shows the call as failed since the `exited`.
    if session == "rocket-pr-20":
        seen = agent_driver.EventLog(agent_driver.log_path(session)).append(session, "state", {"state": "exited"})["seq"]
    recorded = agent_driver.load_meta(session)["subagents"]
    if list(recorded) != [CH1] or recorded[CH1]["item"]["id"] != CALL:
        raise SystemExit("recorded " + repr(recorded))
    driver = CodexDriver.reattach(session, **argvs(script))
    wait_for(driver, "the end of the agent call", lambda e: e["type"] == "tool.end" and e["item"] == CALL)
    if [p["threadId"] for p in asked("thread/resume")] != ["0b9e6a52-9001-7001-8a00-000000000001", CH1]:
        raise SystemExit(session + " resumed " + repr(asked("thread/resume")))
    calls = [(e["type"], e["item"], e.get("parent"), e.get("output"), bool(e.get("backfill"))) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    want = [
        ("tool.end", "exec-0b9e6a52-9006-7006-8a00-000000000006", CALL, "hi\n", True),
        ("tool.end", CALL, None, "finished", False),
    ]
    if session == "rocket-pr-20":
        want.insert(0, ("tool.start", CALL, None, None, True))
    if calls != want:
        raise SystemExit(session + " logged " + repr(calls))
    if agent_driver.load_meta(session)["subagents"] != {}:
        raise SystemExit("a subagent that ended is still recorded: " + repr(agent_driver.load_meta(session)))
    driver.stop()
# The next run finds a message to a subagent whose call had ended, so nothing records it.
session = "rocket-pr-26"
spawn_and_leave(session)
agent_driver.save_meta(session, {**agent_driver.load_meta(session), "subagents": {}})
seen = agent_driver.EventLog(agent_driver.log_path(session)).append(session, "tool.end", {"turn": "t", "item": CALL, "kind": "agent", "title": "echo_task", "status": "completed"})["seq"]
driver = CodexDriver.reattach(session, **argvs(messaged))
wait_for(driver, "the end of its new work", lambda e: e["type"] == "tool.end" and e["item"] == nudge["id"])
calls = [(e["type"], e["item"], e.get("parent"), e.get("output"), bool(e.get("backfill"))) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
want = [
    ("tool.start", nudge["id"], None, None, True),
    ("tool.end", "exec-0b9e6a52-9006-7006-8a00-000000000006", nudge["id"], "hi\n", True),
    ("tool.end", nudge["id"], None, "finished", False),
]
if calls != want or [p["threadId"] for p in asked("thread/resume")] != ["0b9e6a52-9001-7001-8a00-000000000001", CH1]:
    raise SystemExit(session + " logged " + repr(calls) + " and resumed " + repr(asked("thread/resume")))
driver.stop()
# The last run finds that the subagent finished twice in a turn still going, and is on a step of its third run.
session, STEP = "rocket-pr-22", "exec-0b9e6a52-9006-7006-8a00-000000000006"
kinds = ((CALL, "started"), ("subagent-completed-1", "completed"), ("subagent-interacted-1", "interacted"), ("subagent-completed-2", "completed"), ("subagent-interacted-2", "interacted"))
later["items"] = [dict(nudge, id=item, kind=kind) for item, kind in kinds]
later.update(status="inProgress", completedAt=None)
listed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/turns/list"'"'"' in line and CH1 in line)
ask, going = json.loads(lines[listed]), json.loads(lines[listed + 1])
items = going["msg"]["result"]["data"][0]["items"]
step = next(i for i in items if i["id"] == STEP)
items[items.index(step)] = dict(step, status="inProgress")
items.append({"type": "agentMessage", "id": "msg_rocketsub0006", "text": "on it"})

def again(rpc_id):
    return [json.dumps(dict(line, msg=dict(line["msg"], id=rpc_id))) for line in (ask, going)]

resumed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/resume"'"'"' in line and CH1 in line)
limits = next(i for i, line in enumerate(lines) if "account/rateLimits/read" in line)
live = {"dir": "in", "msg": {"method": "item/completed", "params": {"item": step, "threadId": CH1, "turnId": "t"}}}
# The third run ends only once the board asks for the models, so what is recorded before can be read.
asks = [{"dir": "out", "msg": {"id": 9, "method": "model/list"}}, {"dir": "in", "msg": {"id": 9, "result": {"data": []}}}]
finish = [next(line for line in lines if text in line) for text in ('"'"'"text":"finished"'"'"', '"'"'"kind":"completed"'"'"')]
script = home / "reattach-rerun.ndjson"
script.write_text("\n".join(
    lines[:missed] + [json.dumps(reply)] + lines[missed + 1 : listed] + again(40) + again(41)
    + lines[resumed : resumed + 2] + again(42) + lines[limits : limits + 2]
    + [json.dumps(live)] + [json.dumps(a) for a in asks] + finish
) + "\n")
spawn_and_leave(session)
log = agent_driver.EventLog(agent_driver.log_path(session))
seen = log.append(session, "tool.start", {"turn": "t", "item": STEP, "parent": CALL, "kind": "command", "title": "echo hi"})["seq"]
driver = CodexDriver.reattach(session, **argvs(script))
wait_for(driver, "the end of the step", lambda e: e["type"] == "tool.end" and e["item"] == STEP)
if [p["threadId"] for p in asked("thread/resume")] != ["0b9e6a52-9001-7001-8a00-000000000001", CH1]:
    raise SystemExit(session + " resumed " + repr(asked("thread/resume")))
calls = [(e["type"], e["item"], e.get("parent"), e["status"], e.get("output"), bool(e.get("backfill"))) for e in of(driver, "tool.end", seen)]
# Each run ends the call of the message that started it. The answers before the last one cannot be told.
FIRST, SECOND = "subagent-interacted-1", "subagent-interacted-2"
if calls != [("tool.end", CALL, None, "completed", None, True), ("tool.end", FIRST, None, "completed", None, True), ("tool.end", STEP, SECOND, "completed", "hi\n", False)]:
    raise SystemExit(session + " logged " + repr(calls))
if [e["item"] for e in of(driver, "tool.start", seen)] != [SECOND]:
    raise SystemExit(session + " started " + repr(of(driver, "tool.start", seen)))
recorded = agent_driver.load_meta(session)["subagents"]
if list(recorded) != [CH1] or recorded[CH1]["item"]["id"] != SECOND:
    raise SystemExit("a subagent running again is recorded as " + repr(recorded))
driver.models()
done = wait_for(driver, "the end of its last run", lambda e: e["type"] == "tool.end" and e["item"] == SECOND)
if done.get("output") != "finished":
    raise SystemExit("its last run ended as " + repr(done))
end = time.time() + 60
while agent_driver.load_meta(session)["subagents"] and time.time() < end:
    time.sleep(0.02)
if agent_driver.load_meta(session)["subagents"] != {}:
    raise SystemExit("a subagent that ended again is still recorded: " + repr(agent_driver.load_meta(session)))
driver.stop()
# A subagent messaged after its call ended is on a step when the board goes away, whichever way Codex names it.
MAIN = "0b9e6a52-9001-7001-8a00-000000000001"

def told(method, thread, item):
    return json.dumps({"dir": "in", "msg": {"method": method, "params": {"item": item, "threadId": thread, "turnId": "t"}}})

def collab(item, tool, status):
    return {"type": "collabAgentToolCall", "id": item, "tool": tool, "status": "completed", "receiverThreadIds": [CH1], "agentsStates": {CH1: {"status": status}}}

activity = [dict(nudge, id=item, kind=kind) for item, kind in kinds[:3]]
# The state a message call carries can be the one from before the message.
calls = [collab(CALL, "spawnAgent", "pendingInit"), collab("call_wait", "wait", "completed"), collab("call_send", "sendInput", "completed")]
script.write_text("\n".join(lines[:listed] + again(40) + lines[resumed : resumed + 2] + again(41) + lines[limits : limits + 2] + [json.dumps(live)]) + "\n")
# The last run finds a log that shows the step as failed since an `exited`, for the second time.
for session, story in (("rocket-pr-23", activity), ("rocket-pr-24", calls), ("rocket-pr-25", calls)):
    seen = spawn_and_leave(session, [told("item/completed", MAIN, item) for item in story] + [told("item/started", CH1, dict(step, status="inProgress"))])
    # An ended call is not used again, and only an activity reports an end.
    call = nudge["id"] if story is activity else CALL
    recorded = agent_driver.load_meta(session)["subagents"]
    if list(recorded) != [CH1] or recorded[CH1]["item"]["id"] != call:
        raise SystemExit(session + " recorded " + repr(recorded))
    if session == "rocket-pr-25":
        log = agent_driver.EventLog(agent_driver.log_path(session))
        log.append(session, "state", {"state": "exited"})
        log.append(session, "tool.start", {"turn": "t", "item": STEP, "parent": CALL, "kind": "command", "title": "echo hi", "backfill": True})
        seen = log.append(session, "state", {"state": "exited"})["seq"]
    driver = CodexDriver.reattach(session, **argvs(script))
    wait_for(driver, "the end of the step", lambda e: e["type"] == "tool.end" and e["item"] == STEP)
    if [p["threadId"] for p in asked("thread/resume")] != [MAIN, CH1]:
        raise SystemExit(session + " resumed " + repr(asked("thread/resume")))
    logged = [(e["type"], e["item"], e.get("parent"), e.get("status"), bool(e.get("backfill"))) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    want = [("tool.end", STEP, call, "completed", False)]
    if session == "rocket-pr-25":
        want.insert(0, ("tool.start", STEP, CALL, None, True))
    if logged != want:
        raise SystemExit(session + " logged " + repr(logged))
    driver.stop()
# The main turn still goes on, so its history repeats the end from before the message.
session = "rocket-pr-44"
later["items"] = activity
script.write_text("\n".join(lines[:missed] + [json.dumps(reply)] + lines[missed + 1 :]) + "\n")
seen = spawn_and_leave(session, [told("item/completed", MAIN, item) for item in activity])
driver = CodexDriver.reattach(session, **argvs(script))
wait_for(driver, "the end of its new work", lambda e: e["type"] == "tool.end" and e["item"] == nudge["id"])
logged = [(e["type"], e["item"], e.get("parent"), e.get("output"), bool(e.get("backfill"))) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
want = [
    ("tool.start", nudge["id"], None, None, True),
    ("tool.end", STEP, nudge["id"], "hi\n", True),
    ("tool.end", nudge["id"], None, "finished", False),
]
if logged != want:
    raise SystemExit(session + " logged " + repr(logged))
driver.stop()
print("ok")'

probe "a restarted board ends the steps a subagent was on when it finished meanwhile, whichever of its turns held them" '
CH1, CALL, STEP = "0b9e6a52-9004-7004-8a00-000000000004", "call_rocketsub0001", "exec-0b9e6a52-9006-7006-8a00-000000000006"
lines = (SCRIPTS / "reattach-ended-turn.ndjson").read_text().splitlines()
listed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/turns/list"'"'"' in line and CH1 in line)
turn = json.loads(lines[listed + 1])["msg"]["result"]["data"][0]
turn["status"] = "completed"
turn["items"].append({"type": "agentMessage", "id": "msg_rocketsub0003", "text": "finished"})
limits = next(i for i, line in enumerate(lines) if "account/rateLimits/read" in line)
# The second run finds the subagent finished, messaged again and finished again in one missed turn.
missed = next(i for i, line in enumerate(lines) if line.startswith('"'"'{"dir":"in","msg":{"id":3,'"'"'))
main = json.loads(lines[missed])
kinds = (("call_rocketsub0001", "started"), ("subagent-completed-1", "completed"), ("subagent-interacted-1", "interacted"), ("subagent-completed-2", "completed"))
acts = [{"type": "subAgentActivity", "id": item, "kind": kind, "agentThreadId": CH1, "agentPath": "/root/echo_task"} for item, kind in kinds]
again = dict(main["msg"]["result"]["data"][0], id="0b9e6a52-9003-7003-8a00-000000000003", items=acts)
main["msg"]["result"]["data"].insert(0, again)
# The third finds the step in the turn before the latest, and another one in no turn at all.
latest = {"id": "0b9e6a52-9007-7007-8a00-000000000007", "status": "completed", "items": [{"type": "agentMessage", "id": "msg_rocketsub0005", "text": "finished again"}]}
# The fifth finds it finished after a subagent of its own, which the log holds open inside its call.
CH2, NESTED = "0b9e6a52-9008-7008-8a00-000000000008", "call_rocketsub0002"
nested = [{"type": "subAgentActivity", "id": item, "kind": kind, "agentThreadId": CH2, "agentPath": "/root/echo_task/nested_task"}
          for item, kind in ((NESTED, "started"), ("subagent-completed-3", "completed"))]
delegated = dict(turn, items=nested + turn["items"])

def answered_with(rpc_id, turns):
    return [json.dumps({"dir": "out", "msg": dict(json.loads(lines[listed])["msg"], id=rpc_id)}),
            json.dumps({"dir": "in", "msg": {"id": rpc_id, "result": {"data": turns, "nextCursor": None}}})]

step = (STEP, CALL, "completed", "hi\n")
# Once it is known to have finished, the agent messages it live, first without giving it work.
def tells(item, thread="0b9e6a52-9001-7001-8a00-000000000001"):
    return json.dumps({"dir": "in", "msg": {"method": "item/completed", "params": {"item": item, "threadId": thread, "turnId": "t"}}})

def arrives(rpc_id, *lines):
    ask = {"id": rpc_id, "method": "thread/backgroundTerminals/list"}
    return [json.dumps({"dir": "out", "msg": ask}), *lines, json.dumps({"dir": "in", "msg": {"id": rpc_id, "result": {"data": []}}})]

LIVE = "subagent-interacted-9"
told = arrives(60, tells(dict(acts[2], id=LIVE)), json.dumps({"dir": "out", "msg": {"id": 61, "method": "thread/resume"}}),
               json.dumps({"dir": "in", "msg": {"id": 61, "result": {}}}))

def works(number, answer):
    return [tells({"type": "commandExecution", "id": f"exec-live-{number}", "command": "make", "status": "completed"}, CH1),
            tells({"type": "agentMessage", "id": f"msg-live-{number}", "text": answer}, CH1), tells(dict(acts[3], id=f"subagent-completed-{number}"))]

AGAIN = "subagent-interacted-10"
told += arrives(62, *works(9, "built")) + arrives(63, tells(dict(acts[2], id=AGAIN)), *works(10, "built again"))
for session, listing, replies, call_ended, want in (
    ("rocket-pr-15", lines[missed], answered_with(4, [turn]), False, [(CALL, None, "completed", "finished"), step]),
    ("rocket-pr-16", json.dumps(main), answered_with(4, [turn]), True, [step, (acts[2]["id"], None, "completed", "finished")]),
    ("rocket-pr-17", lines[missed], answered_with(4, [latest]) + answered_with(8, [latest, turn]), False,
     [(CALL, None, "completed", "finished again"), step, ("exec-lost", CALL, "failed", None)]),
    # The fourth finds it finished, but Codex does not say what it did.
    ("rocket-pr-19", json.dumps(main), [answered_with(4, [])[0], json.dumps({"dir": "in", "msg": {"id": 4, "error": {"code": -32603, "message": "busy"}}})],
     True, [(acts[2]["id"], None, "completed", None), (STEP, CALL, "failed", None)]),
    ("rocket-pr-21", lines[missed], answered_with(4, [delegated]) + answered_with(8, [latest]) + answered_with(9, [latest]), False,
     [(CALL, None, "completed", "finished"), (NESTED, CALL, "completed", "finished again"), step]),
):
    spawn_and_leave(session)
    log = agent_driver.EventLog(agent_driver.log_path(session))
    if call_ended:
        log.append(session, "tool.end", {"turn": "t", "item": CALL, "kind": "agent", "title": "echo_task", "status": "completed"})
    for item in (STEP, "exec-lost") if session == "rocket-pr-17" else (STEP,):
        log.append(session, "tool.start", {"turn": "t", "item": item, "parent": CALL, "kind": "command", "title": "echo hi"})
    if session == "rocket-pr-21":
        log.append(session, "tool.start", {"turn": "t", "item": NESTED, "parent": CALL, "kind": "agent", "title": "nested_task"})
        meta = agent_driver.load_meta(session)
        meta["subagents"][CH2] = {"turn": "t", "item": {key: nested[0][key] for key in ("type", "id", "agentPath")}}
        agent_driver.save_meta(session, meta)
    seen = log.seq
    script = home / "subagent-finished.ndjson"
    script.write_text("\n".join(lines[:missed] + [listing] + lines[missed + 1 : listed] + replies + lines[limits : limits + 2] + told) + "\n")
    driver = CodexDriver.reattach(session, **argvs(script))
    wait_for(driver, "the end of the step", lambda e: e["type"] == "tool.end" and e["item"] == STEP)
    ended = [(e["item"], e.get("parent"), e["status"], e.get("output")) for e in of(driver, "tool.end", seen)]
    if ended != want:
        raise SystemExit(session + " logged " + repr(ended))
    at = next(e["at"] for e in of(driver, "tool.end", seen) if e["item"] == STEP)
    if step in want and at != 1796738002.685:
        raise SystemExit("the step ended at " + repr(at))
    if len(asked("thread/turns/list")) != 1 + len(replies) // 2:
        raise SystemExit(session + " listed " + repr(asked("thread/turns/list")))
    settled(driver, "idle")
    seen = driver.log.seq
    driver.background_commands()
    if asked("thread/resume")[-1]["threadId"] != CH1 or of(driver, "tool.start", seen):
        raise SystemExit(session + " did not follow it, or shows work for a mere message: " + repr(driver.history(after=seen)))
    driver.background_commands()
    calls = [(e["type"], e["item"], e.get("parent"), e.get("output")) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if calls != [("tool.start", LIVE, None, None), ("tool.end", "exec-live-9", LIVE, None), ("tool.end", LIVE, None, "built")]:
        raise SystemExit(session + " logged its new work as " + repr(calls))
    seen = driver.log.seq
    driver.background_commands()
    calls = [(e["type"], e["item"], e.get("parent"), e.get("output")) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if calls != [("tool.start", AGAIN, None, None), ("tool.end", "exec-live-10", AGAIN, None), ("tool.end", AGAIN, None, "built again")]:
        raise SystemExit(session + " logged its second follow-up as " + repr(calls))
    driver.stop()
# A message that gave the finished subagent no work is no call, whether it was missed or heard live.
# The message is newer than every end the board hears live here.
SENT = int(time.time()) + 3600

def dated(item, at):
    return dict(item, startedAtMs=at * 1000, completedAtMs=at * 1000)

def said(*items):
    return [tells(item) for item in items]

mere = dated(acts[2], SENT)
unheard = json.loads(lines[missed])
unheard["msg"]["result"]["data"].insert(0, dict(again, items=[mere]))

def going_on(*items):
    """Returns the history with a main turn on top that still runs and holds `items`."""
    reply = json.loads(lines[missed])
    reply["msg"]["result"]["data"].insert(0, dict(again, items=items, status="inProgress", completedAt=None))
    return json.dumps(reply)

ran_step = next(item for item in turn["items"] if item["id"] == STEP)
steered = [*said(acts[0], acts[2]), tells(ran_step, CH1), *said(acts[1])]
# `took` is when the last turn of the subagent ended, counted from the message.
for session, listing, story, held, took, reads, want in (
    ("rocket-pr-41", json.dumps(unheard), said(*acts[:2]), [], -2, 1, []),
    ("rocket-pr-42", lines[missed], said(*acts[:2], mere), [mere["id"]], -2, 1, []),
    # The third messages it before its first call ended, and the log shows that call as failed since an `exited`.
    ("rocket-pr-43", lines[missed], said(acts[0], mere), [CALL], -2, 1, [(CALL, None, "completed", "finished"), step]),
    # In the others the main turn goes on, so its history repeats what was heard live.
    ("rocket-pr-45", going_on(*acts[:2], mere), said(*acts[:2], mere), [mere["id"]], -2, 1, []),
    ("rocket-pr-46", going_on(*acts[:2], mere, acts[3]), said(*acts[:2], mere), [mere["id"]], 2, 1,
     [(mere["id"], None, "completed", "finished"), (STEP, mere["id"], "completed", "hi\n")]),
    # Its end and the message were both missed, and the answer is that of the first call.
    ("rocket-pr-47", going_on(*acts[:2], mere), said(acts[0]), [CALL], -2, 2, [(CALL, None, "completed", "finished"), step]),
    # Another subagent sent the message, so the main history only repeats the end from before it.
    ("rocket-pr-54", going_on(*[dated(item, SENT - 5) for item in acts[:2]]),
     [*said(*acts[:2], nested[0]), tells(mere, CH2), *said(nested[1])], [mere["id"]], -2, 1, []),
    # The same without a date on that end. The last turn of the subagent tells that it came first.
    ("rocket-pr-60", going_on(*acts[:2]), [*said(*acts[:2], nested[0]), tells(mere, CH2), *said(nested[1])], [mere["id"]], -2, 2, []),
    # The message came before the end and all of it was heard live, so it is part of the first call.
    ("rocket-pr-55", going_on(acts[0], acts[2], acts[1]), steered, [], -2, 1, []),
    # The same, with the start in an earlier turn that ended, which the board does not read again.
    ("rocket-pr-56", going_on(dated(acts[2], SENT - 7200), dated(acts[1], SENT - 7195)), steered, [], -2, 0, []),
    # Here the message came after the end, and it was missed together with its work.
    ("rocket-pr-57", going_on(mere, dated(acts[3], SENT + 2)), said(*acts[:2]), [], 2, 1,
     [(mere["id"], None, "completed", "finished"), (STEP, mere["id"], "completed", "hi\n")]),
):
    seen = spawn_and_leave(session, story)
    recorded = [record["item"]["id"] for record in agent_driver.load_meta(session)["subagents"].values()]
    if recorded != held:
        raise SystemExit(session + " recorded " + repr(recorded))
    if session == "rocket-pr-43":
        seen = agent_driver.EventLog(agent_driver.log_path(session)).append(session, "state", {"state": "exited"})["seq"]
    script.write_text("\n".join(lines[:missed] + [listing] + lines[missed + 1 : listed]
        + [line for i in range(reads) for line in answered_with(4 + 4 * i, [dict(turn, completedAt=SENT + took)])]
        + lines[limits : limits + 2] + told) + "\n")
    driver = CodexDriver.reattach(session, **argvs(script))
    settled(driver, "idle")
    calls = [(e["item"], e.get("parent"), e.get("status"), e.get("output")) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if calls != want or len(asked("thread/turns/list")) != 1 + reads or agent_driver.load_meta(session)["subagents"] != {}:
        raise SystemExit(session + " logged " + repr(calls) + " and recorded " + repr(agent_driver.load_meta(session)))
    seen = driver.log.seq
    driver.background_commands()
    driver.background_commands()
    calls = [(e["type"], e["item"], e.get("parent"), e.get("output")) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if calls != [("tool.start", LIVE, None, None), ("tool.end", "exec-live-9", LIVE, None), ("tool.end", LIVE, None, "built")]:
        raise SystemExit(session + " logged the work of a later message as " + repr(calls))
    driver.stop()
# A subagent messages its own finished subagent again, which still runs when the board is back.
NEXT = "subagent-interacted-3"
undated = list(nested)
nested[1] = dated(nested[1], SENT - 5)
followup = dated(dict(nested[1], id=NEXT, kind="interacted"), SENT)
ran = {"type": "commandExecution", "id": "exec-nested", "command": "make", "status": "completed"}
busy = {"id": "0b9e6a52-9010-7010-8a00-000000000010", "status": "inProgress", "items": [ran]}

def begins(item, *thread):
    return tells(item, *thread).replace("item/completed", "item/started")

heard = [begins(acts[0]), begins(nested[0], CH1), tells(nested[1], CH1), tells(followup, CH1), tells(ran, CH2)]
listed_all = [*nested, followup]
followed = [*answered_with(50, [busy]), json.dumps({"dir": "out", "msg": {"id": 51, "method": "thread/resume"}}),
            json.dumps({"dir": "in", "msg": {"id": 51, "result": {}}}), *answered_with(52, [busy])]
answers = arrives(64, tells({"type": "agentMessage", "id": "msg-nested", "text": "built"}, CH2), tells(dict(nested[1], id="subagent-completed-4"), CH1))
ended, stepped = ("tool.end", CALL, None, "finished"), ("tool.end", STEP, CALL, "hi\n")
began = [("tool.start", NEXT, CALL, None), ("tool.end", "exec-nested", NEXT, None)]
# The first two heard the message, the third missed it, and the next two missed the end before it too.
unended = ("tool.end", NESTED, CALL, None)
for session, story, listing, backwards, reads, want in (
    ("rocket-pr-48", heard, listed_all, False, [], [ended, stepped]),
    ("rocket-pr-49", heard, listed_all, True, [], [ended, stepped]),
    ("rocket-pr-50", heard[:3], listed_all, False, [], [ended, stepped, *began]),
    ("rocket-pr-51", heard[:2], listed_all, False, answered_with(49, [busy]), [ended, unended, stepped, *began]),
    ("rocket-pr-52", heard[:2], listed_all, True, answered_with(49, [busy]), [ended, unended, stepped, *began]),
    # The main agent sent the message, so the history of the parent does not list it.
    ("rocket-pr-53", [*heard[:3], tells(followup), heard[4]], nested, False, [], [ended, stepped]),
    # The same without a date on the end before the message.
    ("rocket-pr-63", [*heard[:3], tells(followup), heard[4]], undated, False, answered_with(49, [busy]), [ended, stepped]),
    # The same with the end and the message both missed. The main history that lists the message is read before the end.
    ("rocket-pr-58", heard[:2], nested, False, answered_with(49, [busy]), [ended, unended, stepped, ("tool.start", NEXT, None, None), began[1]]),
    # No history lists the message, so the new work stays in the call that ended.
    ("rocket-pr-59", heard[:2], nested, False, answered_with(49, [busy]), [ended, unended, stepped, ("tool.end", "exec-nested", NESTED, None)]),
):
    seen = spawn_and_leave(session, story)
    meta = agent_driver.load_meta(session)
    if backwards:
        meta["subagents"] = dict(reversed(meta["subagents"].items()))
        agent_driver.save_meta(session, meta)
    told_again = dict(turn, items=[*listing, *turn["items"]])
    before = lines[:missed] + [going_on(followup)] + lines[missed + 1 : listed] if session == "rocket-pr-58" else lines[:listed]
    script.write_text("\n".join(before + answered_with(4, [told_again]) + reads + followed + lines[limits : limits + 2] + answers) + "\n")
    driver = CodexDriver.reattach(session, **argvs(script))
    calls = [(e["type"], e["item"], e.get("parent"), e.get("output")) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if calls != want:
        raise SystemExit(session + " logged " + repr(calls))
    if list(agent_driver.load_meta(session)["subagents"]) != [CH2]:
        raise SystemExit(session + " recorded " + repr(agent_driver.load_meta(session)))
    if [p["threadId"] for p in asked("thread/resume")] != ["0b9e6a52-9001-7001-8a00-000000000001", CH2]:
        raise SystemExit(session + " resumed " + repr(asked("thread/resume")))
    seen = driver.log.seq
    driver.background_commands()
    calls = [(e["type"], e["item"], e.get("parent"), e.get("output")) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if calls != ([] if session == "rocket-pr-59" else [("tool.end", NEXT, CALL, "built")]) or agent_driver.load_meta(session)["subagents"] != {}:
        raise SystemExit(session + " ended the new work as " + repr(calls))
    driver.stop()
print("ok")'

probe "a restarted board drops a recorded subagent whose thread Codex no longer has, and ends the step it was on" '
CH1, CALL, STEP = "0b9e6a52-9004-7004-8a00-000000000004", "call_rocketsub0001", "exec-0b9e6a52-9006-7006-8a00-000000000006"
# Codex refuses to list the subagent'"'"'s turns, as for a thread whose rollout is gone.
lines = (SCRIPTS / "reattach-ended-turn.ndjson").read_text().splitlines()
listed = next(i for i, line in enumerate(lines) if '"'"'"method":"thread/turns/list"'"'"' in line and CH1 in line)
refused = {"dir": "in", "msg": {"id": json.loads(lines[listed])["msg"]["id"], "error": {"code": -32600, "message": "thread not loaded: " + CH1}}}
limits = next(i for i, line in enumerate(lines) if "account/rateLimits/read" in line)
script = home / "subagent-gone.ndjson"
script.write_text("\n".join(lines[: listed + 1] + [json.dumps(refused)] + lines[limits : limits + 2]) + "\n")
for session, call_ended in (("rocket-pr-13", False), ("rocket-pr-18", True)):
    spawn_and_leave(session)
    log = agent_driver.EventLog(agent_driver.log_path(session))
    if call_ended:
        log.append(session, "tool.end", {"turn": "t", "item": CALL, "kind": "agent", "title": "echo_task", "status": "completed"})
    log.append(session, "tool.start", {"turn": "t", "item": STEP, "parent": CALL, "kind": "command", "title": "echo hi"})
    seen = log.seq
    driver = CodexDriver.reattach(session, **argvs(script))
    wait_for(driver, "the end of the step", lambda e: e["type"] == "tool.end" and e["item"] == STEP)
    ended = [(e["type"], e["item"], e.get("parent"), e.get("status"), bool(e.get("backfill"))) for e in driver.history(after=seen) if e["type"] in ("tool.start", "tool.end")]
    if ended != [("tool.end", CALL, None, "failed", True)][call_ended:] + [("tool.end", STEP, CALL, "failed", True)]:
        raise SystemExit(session + " logged " + repr(ended))
    if not any("thread not loaded" in e["text"] for e in of(driver, "notice", seen)):
        raise SystemExit("no notice in " + repr(of(driver, "notice", seen)))
    if [p["threadId"] for p in asked("thread/resume")] != ["0b9e6a52-9001-7001-8a00-000000000001"]:
        raise SystemExit("resumed " + repr(asked("thread/resume")))
    if agent_driver.load_meta(session)["subagents"] != {}:
        raise SystemExit("a subagent Codex no longer has is still recorded: " + repr(agent_driver.load_meta(session)))
    driver.stop()
print("ok")'

probe "a Claude subagent's tool calls and approvals sit inside its agent call, which ends with its answer, and an edit carries its diff" '
# The recorded paths moved into a real directory, where the file the subagent writes already exists.
script = home / "subagent.ndjson"
script.write_text((CLAUDE / "subagent.ndjson").read_text().replace("/work/rocket", str(WORK)))
(WORK / "done.txt").write_text("old\nline\n")
RECORD.unlink(missing_ok=True)
claude = [sys.executable, os.environ["FIXTURES"] + "/claude-stream.py", str(script), "--record", str(RECORD)]
driver = ClaudeDriver("rocket-cl-10", claude=claude, timeout=5)
driver.open(WORK)
driver.send("Use the Agent tool.")
asks = []
end = time.time() + 60
while len(asks) < 2 and time.time() < end:
    fresh = [e for e in of(driver, "approval.request") if e["request"] not in [a["request"] for a in asks]]
    for ask in fresh:
        asks.append(ask)
        driver.approve(ask["request"], "accept")
    time.sleep(0.02)
wait_for(driver, "the end of the turn", lambda e: e["type"] == "turn.end")
CALL = "toolu_01RocketSub0001"
call = next(e for e in of(driver, "tool.start") if e["item"] == CALL)
if (call["kind"], call["title"], "parent" in call) != ("agent", "Edit notes.txt and create done.txt", False):
    raise SystemExit("the agent call started as " + repr(call))
inside = [(e["type"], e["title"].replace(str(WORK), "~")) for e in driver.history() if e.get("parent") == CALL]
want = [("tool.start", "Read ~/notes.txt"), ("tool.end", "Read ~/notes.txt"), ("tool.start", "~/notes.txt"), ("approval.request", "~/notes.txt"),
        ("tool.end", "~/notes.txt"), ("tool.start", "~/done.txt"), ("approval.request", "~/done.txt"), ("tool.end", "~/done.txt")]
if inside != want or [a["parent"] for a in asks] != [CALL, CALL]:
    raise SystemExit("inside the agent call " + repr(inside))
done = next(e for e in of(driver, "tool.end") if e["item"] == CALL)
if (done["status"], done["output"]) != ("completed", "finished"):
    raise SystemExit("the agent call ended as " + repr(done))
if [e["text"] for e in of(driver, "message") if e["role"] == "assistant"] != ["done"] or [e["text"] for e in of(driver, "message.delta")] != ["done"]:
    raise SystemExit("a subagent message reached the conversation: " + repr(of(driver, "message")))
if any("origin" in e for e in of(driver, "message")):
    raise SystemExit("the end of a foreground subagent was logged as a background task: " + repr(of(driver, "message")))
if "parent" in of(driver, "tool.start")[-1]:
    raise SystemExit("the main conversation'"'"'s own command carries a parent")
edit, write = (e["changes"] for e in of(driver, "tool.end") if e["kind"] == "file_change")
if [{k: c[k] for k in ("change", "added", "removed", "diff")} for c in edit + write] != [
    {"change": "update", "added": 1, "removed": 1, "diff": "@@ -1 +1 @@\n-two\n+TWO\n"},
    {"change": "update", "added": 1, "removed": 2, "diff": "@@ -1,2 +1 @@\n-old\n-line\n+ok\n"},
]:
    raise SystemExit("changes " + repr(edit + write))
if asks[0]["changes"] != edit:
    raise SystemExit("the approval shows " + repr(asks[0]["changes"]))
driver.stop()
print("ok")'

section "the board's driver sessions"

probe "a restarted board rejoins a running Claude host and a Codex thread, and reads a dead host, a stopped session and an unfinished start as exited" '
from pullman import sessions
from pullman.drivers import Drivers
sessions.adopt("rocket")
live = ClaudeDriver("rocket-cl-7", **fake("turn"))
cid = live.open(WORK)
live.detach()
dead = ClaudeDriver("rocket-cl-8", **fake("turn"))
dead.open(WORK)
pid = dead._info["pid"]
dead.detach()
os.kill(pid, 9)
gone("rocket-cl-8", pid)
left_by_a_board("rocket-pr-4")
question = "rocket-ask-0123456789ab"
left_by_a_board(question)
unstarted = ClaudeDriver("rocket-cl-9", **fake("turn"))
unstarted.open(WORK)
pid = unstarted._info["pid"]
unstarted.detach()
os.kill(pid, 9)
gone("rocket-cl-9", pid)
left_by_a_board("rocket-pr-9")
for name in ("rocket-cl-9", "rocket-pr-9"):
    agent_driver.log_starting(name)
left_by_a_board("rocket-pr-5")
meta = agent_driver.load_meta("rocket-pr-5")
del meta["home"]
agent_driver.save_meta("rocket-pr-5", meta)
stopped = agent_driver.read_events(agent_driver.log_path("rocket-pr-7"))
board = Drivers({"codex": argvs("resume")})
board.expect_saved()
if not board.rejoining("rocket-pr-4") or board.rejoining("rocket-pr-404"):
    raise SystemExit("a board that starts does not know which sessions it has yet to join")
with contextlib.redirect_stdout(io.StringIO()):
    board.reattach_all()
if any(board.rejoining(name) for name in ("rocket-pr-4", "rocket-pr-5")):
    raise SystemExit("a session still reads as rejoining after the board tried it")
notice, ended = agent_driver.read_events(agent_driver.log_path("rocket-pr-5"))[-2:]
lost = board.lost(set())
if board.get("rocket-pr-5") is not None or ended.get("state") != "exited" or notice.get("level") != "error" or lost != {"rocket-pr-5": notice["text"]}:
    raise SystemExit("a session that could not be joined again logged " + repr((notice, ended)) + " and is lost as " + repr(lost))
if "Settings, Accounts. Open it again" not in notice["text"]:
    raise SystemExit("the reason does not say what to do: " + notice["text"])
again = Drivers()
again.reattach("rocket-pr-5")
if again.lost({"rocket-pr-4"}) != lost:
    raise SystemExit("a second restart forgot why the session is lost")
if again.lost({"rocket-pr-5"}) or again.lost(set()):
    raise SystemExit("a session that runs again still reads as lost")
joined = board.get("rocket-cl-7")
if joined is None or joined.conversation != cid or joined.state() != "idle" or any("argv" in m for m in sent()):
    raise SystemExit("did not rejoin the running host, or started another claude")
codex = board.get("rocket-pr-4")
if codex is None or codex.state() != "idle" or codex.transport != "proxy" or request("thread/resume")["params"]["threadId"] != TH:
    raise SystemExit("did not resume the Codex thread through the daemon")
# The records name no artifacts folder, as ones an older board saved.
saved_in = str(pathlib.Path(os.environ["AGENT_STATE"]).resolve() / "artifacts/rocket-pr-4")
if [str(WORK), saved_in] not in [p.get("runtimeWorkspaceRoots") for p in asked("thread/resume")]:
    raise SystemExit("the rejoined thread cannot write to its folder: " + repr(asked("thread/resume")))
if agent_driver.load_meta("rocket-pr-4").get("folder") != saved_in:
    raise SystemExit("the next restart would lose the folder: " + repr(agent_driver.load_meta("rocket-pr-4")))
if board.get(question) is None or "folder" in agent_driver.load_meta(question):
    raise SystemExit("a Chat question was not rejoined, or got a folder: " + repr(agent_driver.load_meta(question)))
board.get(question).stop()
# Later probes share this state and list every question left in it.
agent_driver.log_path(question).unlink()
agent_driver.meta_path(question).unlink()
if board.get("rocket-cl-8") is not None or agent_driver.last_state(agent_driver.read_events(agent_driver.log_path("rocket-cl-8"))) != "exited":
    raise SystemExit("the dead host reads as " + repr(agent_driver.read_events(agent_driver.log_path("rocket-cl-8"))[-1]))
logged = len(agent_driver.read_events(agent_driver.log_path("rocket-cl-8")))
Drivers().reattach("rocket-cl-8")
if len(agent_driver.read_events(agent_driver.log_path("rocket-cl-8"))) != logged:
    raise SystemExit("a second restart logged the dead host exited again")
if board.get("rocket-pr-7") is not None or board.get("rocket-cl-1") is not None or agent_driver.read_events(agent_driver.log_path("rocket-pr-7")) != stopped:
    raise SystemExit("rejoined a session that was stopped")
for name in ("rocket-cl-9", "rocket-pr-9"):
    events = agent_driver.read_events(agent_driver.log_path(name))
    if board.get(name) is not None or agent_driver.last_state(events) != "exited" or "while the session started" not in str(events[-2:]):
        raise SystemExit("an unfinished start of " + name + " was rejoined or logged " + repr(events[-2:]))
if not {"rocket-cl-7", "rocket-pr-4"} <= set(board.facts(time.time())):
    raise SystemExit("holds " + repr(board.facts(time.time())))
joined.stop()
print("ok")'

probe "an approval asked on a full disk shows in Agent view and on the card, and can be answered there" '
import http.client, threading, types
from pullman import server, sessions
from pullman.drivers import Drivers
sessions.adopt("rocket")
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="rocket", repo_root=WORK), features={}, accounts=None)
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()

for make, name, prompt in (
    (lambda name: ClaudeDriver(name, **fake("turn")), "rocket-pr-81", ("Run the tests.",)),
    (lambda name: CodexDriver(name, **argvs("turn", refuse=True)), "rocket-pr-82", ("7", "check")),
):
    driver = make(name)
    driver.open(WORK)
    httpd.drivers.add(name, driver)
    log = agent_driver.log_path(name)
    conn = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=30)
    conn.request("GET", "/api/agent?session=" + name, headers={"X-Board-Token": "tok"})
    res = conn.getresponse()
    while res.fp.readline() != b"event: ready\n":
        pass
    got = []
    def read_until(test):
        while not got or not test(got[-1]):
            if not (line := res.fp.readline()):
                raise SystemExit("the stream ended after " + repr(got[-3:]))
            if line.startswith(b"data: {\"seq\""):
                got.append(json.loads(line[6:]))
    # A log nobody can write stands in for the full disk, as the Claude host is another process.
    log.chmod(0o400)
    before = log.read_bytes()
    driver.send(*prompt)
    read_until(lambda e: e["type"] == "approval.request")
    ask = got[-1]
    if (httpd.drivers.asked(name) or {}).get("at") != ask["at"]:
        raise SystemExit("the card of " + name + " says " + repr(httpd.drivers.asked(name)))
    if driver.agent == "claude":
        # A restarted board has no copies, and gets them from the host.
        shared = agent_driver.shared_log(log)
        driver.detach()
        with shared.lock:
            shared.written(shared.seq)
        driver = ClaudeDriver.rejoin(name)
        httpd.drivers.add(name, driver)
        for _ in range(500):
            if card := Drivers().asked(name):
                break
            time.sleep(0.02)
        if not card or card["at"] != ask["at"]:
            raise SystemExit("a restarted board shows " + repr(card))
    httpd.drivers.command(name, {"command": "approve", "request": ask["request"], "decision": "accept"})
    read_until(lambda e: e["type"] == "turn.end")
    if log.read_bytes() != before or driver.history()[-1]["seq"] < got[-1]["seq"]:
        raise SystemExit("the disk was not full for " + name + ", or its history lacks what is held")
    log.chmod(0o600)
    driver.stop()
    read_until(lambda e: e.get("state") == "exited")
    conn.close()
    kept = agent_driver.read_events(log)
    if [e["seq"] for e in kept] != list(range(1, len(kept) + 1)) or got != kept[-len(got):]:
        raise SystemExit(name + " streamed " + repr([e["seq"] for e in got]) + " and logged " + repr([e["seq"] for e in kept]))
print("ok")'

probe "the board streams a session's history then its live events, runs each command and a move through its route, and the card waits on the driver's state" '
import http.client, threading, types
from pullman import attention, drivers, server, sessions, work_stage, workflow, workflow_poll
sessions.adopt("rocket")
pulls = [{"number": n, "head_sha": "abc", "branch": "b" + str(n), "state": "OPEN"} for n in (2, 3)]
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="rocket", repo_root=WORK), pull=lambda number: {"worktree": str(WORK)}, features={}, accounts=None, forget_sessions=lambda: None, forget_snapshot=lambda: None,
                              opened_prs=lambda: {}, finished_prs=lambda *_: {}, work_facts=lambda: {}, snapshot=lambda: {"pulls": pulls, "todos": [], "worktrees": []})
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
httpd.attention = attention.Watch(idle_seconds=0)
PORT = httpd.server_address[1]

def post(body):
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    conn.request("POST", "/api/agent", json.dumps(body), {"Content-Type": "application/json", "X-Board-Token": "tok"})
    res = conn.getresponse()
    return res.status, json.loads(res.read())

left_by_a_board("rocket-pr-2")
httpd.drivers.options = {"codex": argvs("resume")}
httpd.drivers.reattach("rocket-pr-2")
history = len(agent_driver.read_events(agent_driver.log_path("rocket-pr-2")))
stream = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
stream.request("GET", "/api/agent?session=rocket-pr-2&after=1", headers={"X-Board-Token": "tok"})
res = stream.getresponse()
if res.status != 200 or not res.getheader("Content-Type").startswith("text/event-stream"):
    raise SystemExit("the stream answered " + str(res.status))

order = []

def read_until(test, res=res, stop_named=False):
    got, ids, named = [], [], ""
    while not got or not test(got[-1]):
        line = res.fp.readline().decode()
        if line.startswith("event: "):
            named = line[7:].strip()
        elif line.startswith("id: "):
            ids.append(int(line[4:]))
        elif line.startswith("data: ") and named:
            order.append(named)
            named = ""
            if stop_named:
                break
        elif line.startswith("data: "):
            got.append(json.loads(line[6:]))
            order.append(got[-1]["seq"])
    return got, ids

past, ids = read_until(lambda e: e["seq"] == history)
status, answer = post({"session": "rocket-pr-2", "command": "send", "text": "Rename the flag to --fast."})
if (status, answer) != (200, {"ok": True, "result": None}):
    raise SystemExit("send answered " + repr((status, answer)))
live, live_ids = read_until(lambda e: e["type"] == "approval.request")
seqs = [e["seq"] for e in past + live]
if seqs != list(range(2, seqs[-1] + 1)) or ids + live_ids != seqs or past[0]["type"] != "state":
    raise SystemExit("streamed " + repr(seqs) + " with ids " + repr(ids + live_ids))
if not any(e["type"] == "turn.start" for e in live):
    raise SystemExit("the live part holds " + repr([e["type"] for e in live]))
# The marker ends what the first read of the log held. That can include an event logged
# after `history` was counted, but never one the send started.
ready = order.index("ready") if order.count("ready") == 1 else -1
started = next(e["seq"] for e in live if e["type"] == "turn.start")
if ready < len(past) or order.index(started) < ready or [x for x in order if x != "ready"] != seqs:
    raise SystemExit("the ready marker does not sit between the history and the live events: " + repr(order))
order.clear()
empty = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
empty.request("GET", "/api/agent?session=rocket-pr-2&after=" + str(seqs[-1] + 1000), headers={"X-Board-Token": "tok"})
read_until(None, empty.getresponse(), stop_named=True)
empty.close()
if order != ["ready"]:
    raise SystemExit("a stream with no history does not open with the ready marker: " + repr(order))

long = agent_driver.EventLog(agent_driver.log_path("rocket-pr-77"))
def log(type_, **fields):
    return long.append("rocket-pr-77", type_, {"turn": "t", **fields})["seq"]
def ran(item, kind="command"):
    log("tool.start", item=item, kind=kind, title="make")
    pieces = [log("tool.output", item=item, text="x" * 1500) for _ in range(2)]
    return pieces, log("tool.end", item=item, kind=kind, title="make", status="completed", output="\u00e9" + "x" * 3000)
pieces, cut = ran("c1")
_, told = ran("a1", "agent")
def get(path, **headers):
    conn = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    conn.request("GET", path, headers={"X-Board-Token": "tok", **headers})
    return conn, conn.getresponse()
def follow(**headers):
    conn, res = get("/api/agent?session=rocket-pr-77", **headers)
    got, ids = read_until(lambda e: False, res, stop_named=True)
    return conn, res, {e["seq"]: e for e in got}, ids
conn, res, got, ids = follow()
if ids != [1, cut, cut + 1, told] or list(got) != ids:
    raise SystemExit("the history left in " + repr(ids))
if got[cut]["output"] != "\u00e9" + "x" * 1999 or got[cut]["cut"] != 3001:
    raise SystemExit("a long output was sent as " + repr(got[cut])[:300])
if len(got[told]["output"]) != 3001 or "cut" in got[told]:
    raise SystemExit("a subagent answer was cut")
pieces, end = ran("c2")
whole, _ = read_until(lambda e: e["seq"] == end, res)
if [e["seq"] for e in whole] != [pieces[0] - 1, *pieces, end] or len(whole[-1]["output"]) != 3001 or "cut" in whole[-1]:
    raise SystemExit("live events were trimmed: " + repr([e["seq"] for e in whole]))
conn.close()
# A browser that lost the stream in the middle of a call resumes there.
conn, _, got, ids = follow(**{"Last-Event-ID": str(pieces[0])})
conn.close()
if ids != [pieces[1], end]:
    raise SystemExit("resumed with " + repr(ids))

# A long history can come without the details of the steps in its older part, which another route answers whole.
def recent(session="rocket-pr-77", **headers):
    conn, res = get("/api/agent?session=" + session + "&after=0&recent=1", **headers)
    got, until = [], 0
    while (line := res.fp.readline()) != b"event: ready\n":
        if line == b"event: recent\n":
            until = json.loads(res.fp.readline()[6:])["until"]
        elif line.startswith(b"data: "):
            got.append(json.loads(line[6:]))
    res.fp.readline()
    return conn, res, got, until
def earlier(until):
    conn, res = get("/api/agent/earlier?session=rocket-pr-77&until=" + str(until))
    return res.status, json.loads(res.read())
whole = agent_driver.trimmed_history(long.read())
conn, _, got, until = recent()
conn.close()
if until or got != whole:
    raise SystemExit("a short history came in two parts: " + repr((until, [e["seq"] for e in got])))
size = lambda: long.path.stat().st_size
log("message", item="u2", role="user", text="Go on")
log("tool.start", item="s1", kind="command", title="find", parent="a1")
log("tool.start", item="c4", kind="command", title="x" * 300, cwd="/w")
log("tool.end", item="c4", kind="command", title="make", status="failed", output="no", exit_code=2)
edits = [{"path": "a.rs", "change": "add", "added": 1, "removed": 0, "diff": "@@ -0,0 +1 @@\n+a\n"}]
log("tool.start", item="e1", kind="file_change", title="a.rs", changes=edits)
split = size()
start = log("tool.start", item="c3", kind="command", title="make")
agent_driver.RECENT_BYTES = size() - split
conn, res, got, until = recent()
steps = [e for e in got if e["seq"] < start and e["type"].startswith("tool.") and e["kind"] != "agent"]
if until != split or any({"output", "cwd"} & set(e) or len(e["title"]) > 200 for e in steps) or [
    e["item"] for e in got
] != ["c1", "c1", "a1", "a1", "c2", "c2", "u2", "c4", "c4", "e1", "c3"]:
    raise SystemExit("the recent history holds " + repr((until, [(e["seq"], e["type"]) for e in got])))
if not all(e["light"] for e in steps) or steps[-2]["exit_code"] != 2 or steps[-1]["changes"] != edits:
    raise SystemExit("an older call lost its exit code, its changes or its mark: " + repr(steps[-2:]))
end = log("tool.end", item="c3", kind="command", title="make", status="completed", output="ok")
if [e["seq"] for e in read_until(lambda e: e["seq"] == end, res)[0]] != [end]:
    raise SystemExit("the recent history was not followed by the live events")
conn.close()
status, answer = earlier(until)
if status != 200 or answer != {"ok": True, "events": [e for e in agent_driver.trimmed_history(long.read()) if e["seq"] < start]}:
    raise SystemExit("the older part reads " + repr((status, answer))[:400])
if earlier(0) != (200, {"ok": True, "events": []}) or earlier("x")[0] != 400:
    raise SystemExit("an odd start of the recent part answered " + repr((earlier(0), earlier("x"))))
conn, _, got, until = recent(**{"Last-Event-ID": str(cut)})
conn.close()
if until or got[0]["seq"] != cut + 1 or not any(e["type"] == "tool.start" and e["kind"] == "command" for e in got):
    raise SystemExit("a resumed stream left out steps: " + repr((until, [e["seq"] for e in got])))

def output(seq):
    conn, res = get("/api/agent/output?session=rocket-pr-77&seq=" + str(seq))
    return res.status, json.loads(res.read())
if output(cut) != (200, {"ok": True, "output": "\u00e9" + "x" * 3000}):
    raise SystemExit("the whole output reads " + repr(output(cut))[:300])
for seq, status in ((1, 404), (9999, 404), ("x", 400)):
    if output(seq)[0] != status or not output(seq)[1].get("error"):
        raise SystemExit("the output of " + str(seq) + " answered " + repr(output(seq)))

def card(pr):
    return workflow_poll.poll(httpd)["workflow"].get(pr, {})

if settled(httpd.drivers.get("rocket-pr-2"), "waiting_approval") != "waiting_approval" or not card("2").get("attention"):
    raise SystemExit("a session waiting on an approval leaves its card " + repr(card("2")))
if not card("2").get("choosing"):
    raise SystemExit("an approval is a choice, so the card must say so: " + repr(card("2")))
asked, request = card("2")["choosing"], live[-1]
if asked != {"session": "main", "kind": "file_change", "at": request["at"], "text": request["title"], "titled": True, "reason": request["reason"]}:
    raise SystemExit("the card says " + repr(asked) + " of " + repr(request))

class Stub:
    agent, session, listener = "codex", "rocket-pr-3", None
    def __init__(self): self.calls, self.now = [], "working"
    def state(self): return self.now
    def __getattr__(self, name):
        return lambda *args: self.calls.append((name,) + args)

stub = Stub()
httpd.drivers.add("rocket-pr-3", stub)
if card("3").get("attention") or card("3").get("choosing"):
    raise SystemExit("a working session waits on a person")
if card("3").get("working") is not True or "working" in card("2"):
    raise SystemExit("only the session at work must say so: " + repr((card("3"), card("2"))))
work = Stub()
work.now = "waiting_approval"
httpd.drivers.add(sessions.session_name("1a2b3c4d5e6f", sessions.WORK_KIND), work)
WORKER = sessions.session_name("1a2b3c4d5e6f", sessions.WORK_KIND)
log = agent_driver.EventLog(agent_driver.log_path(WORKER))
def asks():
    found = workflow_poll.poll(httpd)["work_choosing"].get("1a2b3c4d5e6f") or {}
    return {k: v for k, v in found.items() if k != "at"}
def wait_on(key, **fields):
    log.append(WORKER, "approval.request", {"request": key, **fields})
if list(workflow_poll.poll(httpd)["work_choosing"]) != ["1a2b3c4d5e6f"] or asks():
    raise SystemExit("a task session at an approval its log does not hold is named " + repr(asks()))
wait_on("a", kind="command", title="rm -f x\n" + "y" * 900, description="Clear  the\nshots", reason="It deletes")
wait_on("b", kind="question", title="Order", questions=[{"question": "Rebase first?"}, {"question": "Then?"}])
if asks() != {"kind": "command", "text": "Clear the shots", "titled": False, "reason": "It deletes"}:
    raise SystemExit("the oldest request reads " + repr(asks()))
log.append(WORKER, "approval.resolved", {"request": "a", "decision": "accept"})
if asks() != {"kind": "question", "text": "Rebase first?", "more": 1}:
    raise SystemExit("the next request reads " + repr(asks()))
# A subagent still waits on its request after the main turn ended.
for now in ("waiting_approval", "idle", "waiting_approval"):
    log.append(WORKER, "state", {"state": now})
if asks() != {"kind": "question", "text": "Rebase first?", "more": 1}:
    raise SystemExit("a request open across an idle main thread reads " + repr(asks()))
log.append(WORKER, "approval.resolved", {"request": "b", "decision": "answered"})
wait_on("c", kind="file_change", title="/work/" + "deep/" * 60 + "pod.py")
if not asks()["text"].endswith("/pod.py"):
    raise SystemExit("an edit of a file on a long path reads " + repr(asks()))
log.append(WORKER, "state", {"state": "exited"})
wait_on("c", kind="command", title="rm -f x\n" + "y" * 900)
if len(asks()["text"]) != 200 or not asks()["text"].startswith("rm -f x yy") or not asks()["titled"]:
    raise SystemExit("a request left open by an ended process, or a script in full: " + repr(asks()))
work.now = "working"
if workflow_poll.poll(httpd)["work_choosing"]:
    raise SystemExit("a working task session still reads as waiting on a choice")
# A parked card has no session to ask, and keeps its links. A live one shows on the first only.
pulls.append({"number": 4, "head_sha": "abc", "branch": "b4", "state": "OPEN", "created_ts": 50.0})
pulls.append({"number": 5, "head_sha": "abc", "branch": "b5", "state": "OPEN", "created_ts": 60.0})
cards = [{"id": i, "session": sessions.session_name(i, sessions.WORK_KIND)} for i in ("1a2b3c4d5e6f", "aaaaaaaaaaaa")]
for c in cards:
    workflow.set_claude_id(c["id"], sessions.WORK_KIND, "conv-" + c["id"])
spans = {"4": [[49.0, 51.0]], "5": [[59.0, 61.0]]}
board.opened_prs = lambda: {c["id"]: spans for c in cards}
board.snapshot = lambda: {"pulls": pulls, "todos": cards, "worktrees": []}
polled = workflow_poll.poll(httpd)
if polled["pr_sessions"] != {"2": ["main"], "3": ["main"]}:
    raise SystemExit("a work session is listed under a pull request: " + repr(polled["pr_sessions"]))
if polled["work_folded"] != {c["id"]: ["5", "4"] for c in cards}:
    raise SystemExit("the cards are linked to " + repr(polled["work_folded"]))
if polled["workflow"]["5"].get("work_session") != "running" or polled["workflow"].get("4", {}).get("work_session"):
    raise SystemExit("the live session shows on " + repr(polled["workflow"]))
drivers.lost_path().write_text(json.dumps({name: "why" for name in (*(c["session"] for c in cards), "rocket-pr-3-converge")}))
work.now = "starting"
workflow_poll.poll(httpd)
if WORKER not in (held := json.loads(drivers.lost_path().read_text())):
    raise SystemExit("a start that can still fail forgot why the session was lost, leaving " + repr(held))
work.now = "working"
if (told := workflow_poll.poll(httpd)["work_lost"]) != {"aaaaaaaaaaaa": "why"}:
    raise SystemExit("the page is told it lost " + repr(told))
# The stamp says a plan waits, but only a session that stopped waits on a person.
del pulls[2:]
board.opened_prs = lambda: {}
stamp = work_stage.stamp_path(workflow.directory(), "1a2b3c4d5e6f")
stamp.parent.mkdir(parents=True, exist_ok=True)
stamp.write_text(json.dumps({"phase": "awaiting-approval", "stop": None, "branch": None, "owner_pid": os.getpid(), "at": time.time()}))
for now, want in (("working", {}), ("idle", {"1a2b3c4d5e6f": {"plan": True}}), ("working", {})):
    work.now = now
    if (told := workflow_poll.poll(httpd)["work_waits"]) != want:
        raise SystemExit("a stamped plan of a session that is " + now + " reads " + repr(told))
board.snapshot = lambda: {"pulls": pulls, "todos": [], "worktrees": []}
stub.now = "waiting_input"
if not card("3").get("attention") or not card("3").get("choosing"):
    raise SystemExit("a session waiting on an answer leaves its card " + repr(card("3")))
commands = [
    {"command": "send", "text": "go", "skill": "check"}, {"command": "steer", "text": "faster"}, {"command": "unqueue", "item": "m1"}, {"command": "interrupt"}, {"command": "background"},
    {"command": "stop_workflow", "item": "toolu_1"}, {"command": "stop_task", "item": "toolu_2"},
    {"command": "approve", "request": "r1", "decision": "decline"}, {"command": "set_model", "model": "codex"},
    {"command": "set_effort", "effort": "high"}, {"command": "set_mode", "mode": {"sandbox": "read-only"}},
    {"command": "aside", "text": "why", "thread": "t1"}, {"command": "stop"},
]
for command in commands:
    status, answer = post({"session": "rocket-pr-3", **command})
    if status != 200:
        raise SystemExit(repr(command) + " answered " + repr(answer))
if [c[0] for c in stub.calls] != ["steer"] + [c["command"] for c in commands[1:]] or stub.calls[0] != ("steer", "/check go"):
    raise SystemExit("the driver got " + repr(stub.calls))
for body, want in (({"session": "rocket-pr-3", "command": "open", "cwd": "/"}, 409), ({"session": "rocket-pr-3", "command": "history"}, 409),
                   ({"session": "rocket-pr-9", "command": "stop"}, 409), ({"session": "../x", "command": "stop"}, 400),
                   ({"session": "rocket-pr-3", "command": "move", "view": "tui"}, 400),
                   ({"session": "rocket-ask", "command": "send", "text": "go"}, 409),
                   ({"session": "rocket-ask", "command": "move", "view": "agent"}, 409)):
    status, answer = post(body)
    if status != want or "error" not in answer:
        raise SystemExit(repr(body) + " answered " + repr((status, answer)))
# The earlier shared Chat is read only, so it refuses a restart as it refuses a move.
status, answer = post({"session": "rocket-ask", "command": "restart"})
if status != 409 or answer.get("error") != post({"session": "rocket-ask", "command": "move", "view": "agent"})[1].get("error"):
    raise SystemExit("a restart answered " + repr((status, answer)))
status, answer = post({"session": "rocket-pr-3", "command": "move", "view": "agent"})
if (status, answer.get("view")) != (200, "agent") or len(stub.calls) != len(commands):
    raise SystemExit("a session already in the agent view moved: " + repr((status, answer)))
post({"session": "rocket-pr-2", "command": "stop"})
# A board still joining its saved sessions starts no second agent for one it has not tried.
server.MOVE_ATTACH_WAIT = 0.2
httpd.drivers.expect_saved()
for body in ({"command": "send", "text": "go"}, {"command": "move", "view": "agent"}):
    status, answer = post({"session": "rocket-pr-2", **body})
    if status != 409 or "restarting" not in answer.get("error", "") or httpd.drivers.running("rocket-pr-2"):
        raise SystemExit("a session not joined yet answered " + repr(body) + " with " + repr((status, answer)))
httpd.shutdown()
print("ok")'

probe "the page learns which sessions show in the agent view, and a limit menu opened from outdated usage is closed" '
import http.client, threading, types
from pullman import attention, server, sessions, workflow, workflow_poll
sessions.adopt("rocket")
pulls = [{"number": 5, "head_sha": "abc", "branch": "b5", "state": "OPEN"}]
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="rocket", repo_root=WORK), features={}, accounts=None, forget_sessions=lambda: None, forget_snapshot=lambda: None,
                              opened_prs=lambda: {}, finished_prs=lambda *_: {}, work_facts=lambda: {}, snapshot=lambda: {"pulls": pulls, "todos": [], "worktrees": []})
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
name = "rocket-pr-5"
agent_driver.save_meta(name, {"agent": "claude", "conversation": SID, "cwd": str(WORK), "model": "haiku", "mode": {}})
httpd.drivers.add(name, types.SimpleNamespace(agent="claude", session=name, listener=None, state=lambda: "working"))
# A shell left under the name of the session, which the poll and the list below leave out.
from pullman import backends
backends.ZmxBackend.live = lambda self: [sessions.Session(name=name, pr="5", kind="main", touched=1.0)]
polled = workflow_poll.poll(httpd)
if polled["agent_sessions"] != {name: {"view": "agent", "agent": "claude", "model": "haiku", "effort": None, "mode": {}}}:
    raise SystemExit("the page is told " + repr(polled["agent_sessions"]))
if polled["pr_sessions"] != {"5": ["main"]}:
    raise SystemExit("the live sessions by pull request are " + repr(polled["pr_sessions"]))
conn = http.client.HTTPConnection("127.0.0.1", httpd.server_address[1], timeout=10)
conn.request("GET", "/api/sessions?pr=5", headers={"X-Board-Token": "tok"})
listed = json.loads(conn.getresponse().read())["sessions"]
if [(s["name"], s["kind"], s["view"], s["agent"]) for s in listed] != [(name, "main", "agent", "claude")]:
    raise SystemExit("the session list holds " + repr(listed))
# A converge terminal opened the menu after its agent started, and the account was checked since.
# Its run also stopped on a question before that start, which the poll would ask again.
from pullman import account_moves, error_retry
now, stuck = time.time(), "rocket-pr-5-converge"
MENU = "What do you want to do?\n❯ 1. Stop and wait for limit to reset\n  2. Switch to usage credits\nEnter to confirm · Esc to cancel"
usage = {"updated_at": now - 10, "limits": [{"id": "seven_day", "label": "Weekly", "used_percentage": 0.0, "resets_at": now + 3600, "model": None}]}
checked = types.SimpleNamespace(ok=True, value={"providers": [{"id": "claude", "in_use": "a", "switched_at": None, "accounts": [{"id": "a", "state": "ok", "usage": usage}]}]})
board.accounts = types.SimpleNamespace(refresh=lambda: False)
board.cache = types.SimpleNamespace(peek=lambda key: checked)
httpd.login_checked_at = httpd.account_watch.limits_checked_at = now
account_moves.process_table = lambda: [{"pid": 100, "ppid": 1, "command": "bash", "started": now - 350},
                                       {"pid": 101, "ppid": 100, "command": "claude --resume x", "started": now - 350}]
pulls[0]["pr_run"] = {"stop": "needs-input", "running": False, "stale": False, "at": now - 400}
prompts = []
error_retry.send_claimed = lambda server, engine, name, *rest, **more: prompts.append(name)
keys = []
for method, stand_in in {
    "live": lambda self: [sessions.Session(name=stuck, pr="5", kind="converge", touched=1.0)],
    "exited": lambda self, name: False,
    "silent_for": lambda self, name: 300.0,
    "screen": lambda self, name: MENU,
    "launched": lambda self, name: (WORK, 100),
    "write": lambda self, name, text: keys.append((name, text)),
}.items():
    setattr(backends.ZmxBackend, method, stand_in)
with contextlib.redirect_stdout(io.StringIO()):
    workflow_poll.poll(httpd)
if keys != [(stuck, "\x1b")]:
    raise SystemExit("the limit menu got the keys " + repr(keys))
if prompts:
    raise SystemExit("the poll that closed the limit menu also sent a prompt to " + repr(prompts))
httpd.shutdown()
print("ok")'

probe "the page learns which resting task session on a merged card still runs something in the background" '
import types
from pullman import account_mover, account_moves, attention, conversations, labels, server, sessions, workflow, workflow_poll
sessions.adopt("rocket")
TODO = "2b3c4d5e6f70"
labels.LABELS_DIR = home / "background-labels"
labels.LABELS_DIR.mkdir()
(labels.LABELS_DIR / "conv-background").write_text("pr=#6\n")
workflow.set_claude_id(TODO, sessions.WORK_KIND, "conv-background")
pull = {"number": 6, "head_sha": "abc", "branch": "b6", "state": "MERGED"}
pulls = [pull]
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="rocket", repo_root=WORK), features={}, accounts=None, forget_sessions=lambda: None, forget_snapshot=lambda: None,
                              opened_prs=lambda: {}, finished_prs=lambda *_: {}, work_facts=lambda: {}, snapshot=lambda: {"pulls": pulls, "todos": [], "worktrees": []})
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
httpd.attention = attention.Watch(idle_seconds=0)
# The table below is too short to tell the login from.
httpd.login_checked_at = time.time()
name = sessions.session_name(TODO, sessions.WORK_KIND)
driver = types.SimpleNamespace(agent="claude", session=name, listener=None, state=lambda: "idle")
httpd.drivers.add(name, driver, time.time() - 300)
httpd.drivers.root = lambda session: 1
log = agent_driver.EventLog(agent_driver.log_path(name))
quiet = [{"pid": 1, "ppid": 0, "command": "python3 -m pullman.agenthost"}, {"pid": 2, "ppid": 1, "command": "claude --resume x"}]
build = quiet + [{"pid": 3, "ppid": 2, "command": "/bin/zsh -c cargo build"}]
table = quiet
account_moves.process_table = lambda: table

def expect(want, what):
    httpd.background_checked_at = 0.0
    got = workflow_poll.poll(httpd)["work_background"]
    if got != want:
        raise SystemExit(what + " reads as " + repr(got))

expect([], "a session with nothing running")
log.append(name, "workflow", {"run": "wf_1", "status": "running"})
expect([TODO], "a running workflow")
pull["state"] = "OPEN"
expect([], "a running workflow on an open card")
pull["state"] = "MERGED"
pulls.insert(0, {"number": 7, "head_sha": "abc", "branch": "b7", "state": "OPEN"})
(labels.LABELS_DIR / "conv-background").write_text("pr=#7,#6\n")
expect([TODO], "a running workflow on a merged card and an open one")
log.append(name, "workflow", {"run": "wf_1", "status": "completed"})
expect([], "an ended workflow")
log.append(name, "workflow", {"run": "wf_2", "status": "running"})
log.append(name, "state", {"state": "exited"})
expect([], "a workflow that went with its process")
table = build
expect([TODO], "a background build")
table = None
expect([TODO], "an unreadable process table")
table = quiet
httpd.drivers.add(name, driver, time.time() - 100)
expect([TODO], "a session whose subagent logged a step over a minute ago")

# Terminal sessions: one at rest, one with a build and one whose root pid is unknown.
table = build + [{"pid": 10, "ppid": 0, "command": "bash"}, {"pid": 11, "ppid": 10, "command": "claude"}]
roots = {"quiet": 10, "build": 1, "unknown": None}
engine = types.SimpleNamespace(launched=lambda name: (None, roots[name]))
def check(now, *names, driven={}):
    held = [sessions.Session(name=n, pr=n, kind=sessions.WORK_KIND, touched=0.0) for n in names]
    return workflow_poll.background_work(httpd, engine, held, driven, now)
now = time.time() + 100
if check(now, *roots) != ["build", "unknown"]:
    raise SystemExit("the terminal sessions read as " + repr(check(now, *roots)))
# Codex runs a command as a child of its own, and through the board only its server knows of one.
workflow.set_claude_id("codex", sessions.WORK_KIND, "codex:0199a213-81c0-7800-8aa1-bbab2a035a53")
roots["codex"] = 20
at_rest = [{"pid": 20, "ppid": 0, "command": "bash"}, {"pid": 21, "ppid": 20, "command": "codex"}]
for below, want in (([], []), ([{"pid": 22, "ppid": 21, "command": "cargo build"}], ["codex"])):
    table, httpd.background_checked_at = at_rest + below, 0.0
    if check(now, "codex") != want:
        raise SystemExit("a Codex terminal running " + repr(below) + " reads as " + repr(check(now, "codex")))
httpd.drivers.root = lambda session: None
for count, want in ((0, []), (1, ["codex"])):
    httpd.drivers.add("codex", types.SimpleNamespace(agent="codex", session="codex", listener=None, state=lambda: "idle", runs_commands=lambda: count > 0, runs_subagents=lambda: False))
    httpd.background_checked_at = 0.0
    if check(now, "codex", driven={"codex": ("idle", 3600.0)}) != want:
        raise SystemExit("a Codex session with " + str(count) + " commands left running does not read as " + repr(want))
table = build + [{"pid": 10, "ppid": 0, "command": "bash"}, {"pid": 11, "ppid": 10, "command": "claude"}]
roots["quiet"], httpd.background_checked_at = 1, now
httpd.background = {"quiet": False}
if check(now + 1, "quiet") or check(now + workflow_poll.BACKGROUND_CHECK_SECONDS, "quiet") != ["quiet"]:
    raise SystemExit("the check does not keep its answer for its interval")
roots["fresh"] = 1
if check(now + workflow_poll.BACKGROUND_CHECK_SECONDS + 1, "fresh") != ["fresh"]:
    raise SystemExit("a session not checked yet reads as having nothing running")

# Subagents run inside Claude, so no shell child shows them, in a terminal or through a driver.
conversations.PROJECTS_DIR = home / "background-projects"
transcript = conversations.PROJECTS_DIR / "repo" / "conv-agents.jsonl"
step = transcript.with_suffix("") / "subagents" / "workflows" / "wf_1" / "agent-a.jsonl"
step.parent.mkdir(parents=True)
workflow.set_claude_id("agents", sessions.WORK_KIND, "conv-agents")
roots["agents"] = 10
httpd.drivers.root = lambda session: 10
later = now + 10 * workflow_poll.BACKGROUND_CHECK_SECONDS
for path, age in ((transcript, 3600), (step, 60)):
    path.write_text("{}\n")
    os.utime(path, (later - age, later - age))
for view, driven in (("terminal", {}), ("driver", {"agents": ("idle", 3600.0)})):
    httpd.background_checked_at = 0.0
    if check(later, "agents", driven=driven) != ["agents"]:
        raise SystemExit("a " + view + " session whose subagent just wrote reads as having nothing running")
    if check(later + account_mover.WORK_QUIET_SECONDS, "agents", driven=driven):
        raise SystemExit("a " + view + " session whose subagents went quiet still reads as running something")
httpd.server_close()
print("ok")'

section "launching sessions through a driver"

# A board whose terminal backend refuses to start anything, so every launch must go to a driver.
LAUNCH='
from pullman import config, sessions, settings, todos, workflow
from pullman.actions import claude as launching, pr_sessions, work as working
from pullman.actions.common import ActionError
from pullman import drivers as registry
sessions.adopt("rocket")
os.environ["CLAUDE_CODE_CHILD_SESSION"] = "1"

class Drivers(registry.Drivers):
    """Waits out each start, so a check reads the session once its agent runs."""
    def launch(self, *args, **kwargs):
        pending = super().launch(*args, **kwargs)
        try:
            pending.started()
        except AgentError:
            pass
        return pending

class Engine:
    def __init__(self): self.killed = []
    def available(self): return True
    def live(self): return []
    def exists(self, name): return False
    def launched(self, name): return (None, None)
    def kill(self, name): self.killed.append(name)
    def ensure(self, *args): raise SystemExit("a terminal was started")
    def restart(self, *args): raise SystemExit("a terminal was restarted")

engine = Engine()
working.backends.current = lambda: engine
toolbox = config.ActionsConfig(config.ACTION_PRESETS["claude-toolbox"])
pulls = [{"number": 7, "branch": "feat/x", "base": "dev", "state": "OPEN"}]
settings.set_session_view("agent")
# Settings are kept in the state directory, so a model or effort an earlier probe chose is dropped.
settings.set_model(None)
settings.set_effort(None)

def press(action, force=False, board=None, cwd=WORK):
    payload = {"pr": "7", "action": action, "force": force}
    return pr_sessions.session_action(WORK, payload, cwd=cwd, engine=engine, pulls=pulls, actions=toolbox, drivers=board)

def started():
    return [m for m in sent() if "argv" in m]

def said(count=0):
    """Returns the messages the fake Claudes were sent, once there are `count` of them or after 60 s."""
    end = time.time() + 60
    while True:
        found = [m["message"]["content"] for m in sent() if m.get("type") == "user"]
        if len(found) >= count or time.time() > end:
            return found
        time.sleep(0.02)

def released(session):
    held = agent_driver.hold_lock(agent_driver.lock_path(session))
    if held is not None:
        held.close()
    return held is not None
'

probe "Settings keeps the session view, terminal by default where zmx runs, and a choice made without zmx kept" '
from pullman import settings
from pullman.actions.common import ActionError
from pullman.actions.preferences import settings_action
settings.store("session_view", None)
if settings.session_view() != "terminal":
    raise SystemExit("the default view is " + settings.session_view())
said = settings_action({"session_view": "agent"}).message
if settings.session_view() != "agent" or settings.load().get("session_view") != "agent" or "agent view" not in said:
    raise SystemExit("agent was not kept: " + said)
settings_action({"session_view": "terminal"})
if "session_view" in settings.load():
    raise SystemExit("the default was stored")
zmx, settings.backends.ZmxBackend.available = settings.backends.ZmxBackend.available, lambda self: False
if settings.session_view() != "agent":
    raise SystemExit("without zmx the default is " + settings.session_view())
settings_action({"session_view": "terminal"})
if settings.session_view() != "terminal":
    raise SystemExit("a terminal chosen without zmx was dropped")
settings_action({"session_view": "agent"})
settings.backends.ZmxBackend.available = zmx
if settings.session_view() != "agent":
    raise SystemExit("an agent view chosen without zmx was dropped once zmx was there")
settings.store("session_view", None)
try:
    settings_action({"session_view": "tui"})
    raise SystemExit("an unknown view was taken")
except ActionError:
    pass
print("ok")'

probe "with the agent view chosen, open, rebase, review, fix and converge start and drive Claude through a driver, as the terminal launch would, and an exited one resumes unless another session holds its worktree" "$LAUNCH"'
launching.adopt(config.ClaudeConfig(command=" ".join(fake("turn")["claude"])))
settings.set_model("haiku")
settings.set_prompts("on")
board = Drivers({"claude": {"timeout": 5}})
res = press("open", board=board)
main = board.running("rocket-pr-7")
cid = workflow.claude_id("7", "main")
first = started()[0]
if res.command[0] != "rocket-pr-7" or main is None or main.conversation != cid:
    raise SystemExit("open ran " + repr(res.command) + " holding " + repr(main and main.conversation))
if flag(first["argv"], "--session-id") != cid or flag(first["argv"], "--model") != "haiku" or "--permission-mode" in first["argv"]:
    raise SystemExit("Claude started with " + repr(first["argv"]))
def granted(args, session):
    return flag(args, "--add-dir") == str(todos.state_dir().resolve() / "artifacts" / session) and args.count("--add-dir") == 1
if not granted(first["argv"], "rocket-pr-7"):
    raise SystemExit("Claude cannot write to its folder: " + repr(first["argv"]))
if "they mean #7." not in pathlib.Path(flag(first["argv"], "--append-system-prompt-file")).read_text():
    raise SystemExit("Claude was not told its pull request: " + repr(first["argv"]))
want = {"PULLMAN_BOARD": "rocket", "PULLMAN_STATE_DIR": str(todos.state_dir().resolve()), "PULLMAN_SESSION": "rocket-pr-7", "CLAUDE_CODE_CHILD_SESSION": None}
if first["env"] != want or agent_driver.load_meta("rocket-pr-7")["cwd"] != str(WORK):
    raise SystemExit("Claude ran with " + repr(first["env"]) + " in " + agent_driver.load_meta("rocket-pr-7")["cwd"])
main.set_mode({"permission_mode": "bypassPermissions"})
if agent_driver.load_meta("rocket-pr-7")["mode"] != {"permission_mode": "bypassPermissions"}:
    raise SystemExit("the switch to never asking left " + repr(agent_driver.load_meta("rocket-pr-7")))
press("rebase", board=board)
if said(1) != ["/rebase dev"] or len(started()) != 1:
    raise SystemExit("the rebase sent " + repr(said()) + " to " + str(len(started())) + " processes")
settings.set_prompts("off")
if settled(main, "waiting_approval") != "waiting_approval":
    raise SystemExit("the rebase never reached its approval")
try:
    press("converge", board=board)
    raise SystemExit("a converge ended a busy session without asking")
except ActionError as exc:
    if not exc.retry or "waits for an approval" not in str(exc):
        raise SystemExit("the refusal was " + str(exc))
press("converge", force=True, board=board)
converge = board.running("rocket-pr-7-converge")
if board.running("rocket-pr-7") or not released("rocket-pr-7"):
    raise SystemExit("the converge left main running in its worktree")
if converge is None or said(2)[-1] != "/converge" or converge.conversation == cid:
    raise SystemExit("the converge said " + repr(said()))
if flag(started()[-1]["argv"], "--permission-mode") != "bypassPermissions":
    raise SystemExit("the converge started with " + repr(started()[-1]["argv"]))
if engine.killed:
    raise SystemExit("terminals were ended: " + repr(engine.killed))
ran = converge.conversation
converge.stop()
saved = launching._conversation_path(WORK, ran)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
pr_sessions.switch_view(WORK, "rocket-pr-7-converge", "agent", engine, board)
back = board.running("rocket-pr-7-converge")
if back is None or back.conversation != ran or flag(started()[-1]["argv"], "--resume") != ran:
    raise SystemExit("a message to the exited converge started " + repr(started()[-1]["argv"]))
if not granted(started()[-1]["argv"], "rocket-pr-7-converge"):
    raise SystemExit("the resumed converge cannot write to its folder: " + repr(started()[-1]["argv"]))
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
try:
    pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", engine, board)
    raise SystemExit("main resumed beside the converge in its worktree")
except ActionError as exc:
    if "converge session works in that worktree" not in str(exc):
        raise SystemExit("the refusal of main was " + str(exc))
back.stop()
print("ok")'

probe "a task card and a merge on Codex start through the shared daemon, with the prompt, model, mode and the board environment, and the merge with its pull request as instructions" "$LAUNCH"'
settings.set_model("codex:gpt-6-luna")
settings.set_prompts("off")
board = Drivers({"codex": argvs("turn")})
item = todos.add("Rename the flag to --fast.")
res, name = working.todo_action(WORK, {"action": "start", "id": item["id"]}, drivers=board)
driver = board.running(name)
def prompts():
    return [e["messages"] for e in agent_driver.read_events(agent_driver.log_path(name)) if e["type"] == "queued"]
if prompts() != [[{"item": None, "text": "Rename the flag to --fast."}]]:
    raise SystemExit("the page reads the waiting prompt as " + repr(prompts()))
cid = workflow.claude_id(item["id"], "work")
params = request("thread/start")["params"]
env = {**UNLOADS, "shell_environment_policy.set.PULLMAN_BOARD": "rocket", "shell_environment_policy.set.PULLMAN_STATE_DIR": str(todos.state_dir().resolve()), "shell_environment_policy.set.PULLMAN_SESSION": name}
if driver is None or cid != "codex:" + TH or params.get("config") != env or params.get("model") != "gpt-6-luna" or name not in params.get("developerInstructions", ""):
    raise SystemExit("the task card opened " + repr(cid) + " with " + repr(params))
folder = str(todos.state_dir().resolve() / "artifacts" / name)
if params.get("runtimeWorkspaceRoots") != [str(WORK), folder] or agent_driver.load_meta(name).get("folder") != folder:
    raise SystemExit("the task cannot write to its folder: " + repr(params))
if "owner/repo#123" not in params.get("developerInstructions", "") or "they mean #" in params["developerInstructions"]:
    raise SystemExit("the task needs qualified references without a PR context")
if (params["approvalPolicy"], params["sandbox"]) != ("never", "danger-full-access") or params["cwd"] != str(WORK):
    raise SystemExit("Codex asks " + repr(params))
if request("turn/start")["params"]["input"][0]["text"] != "Rename the flag to --fast." or workflow.codex_launch(item["id"], "work"):
    raise SystemExit("the prompt was " + repr(request("turn/start")["params"]["input"]))
if agent_driver.load_meta(name)["env"] != {"PULLMAN_BOARD": "rocket", "PULLMAN_STATE_DIR": str(todos.state_dir().resolve()), "PULLMAN_SESSION": name}:
    raise SystemExit("a reattach would lose the environment: " + repr(agent_driver.load_meta(name)))
again, _ = working.todo_action(WORK, {"action": "start", "id": item["id"]}, drivers=board)
if board.running(name) is not driver or len([m for m in sent() if m.get("method") == "thread/start"]) != 1:
    raise SystemExit("a second start replaced the running session: " + again.message)
working.todo_action(WORK, {"action": "park", "id": item["id"]}, drivers=board)
if board.running(name) is not None:
    raise SystemExit("park left the session running")
try:
    working.todo_action(WORK, {"action": "start", "id": item["id"]}, drivers=board)
    raise SystemExit("a card with no conversation on disk started over unasked")
except ActionError as exc:
    if not exc.retry or board.running(name) is not None:
        raise SystemExit("the start after park was refused as " + str(exc))
working.todo_action(WORK, {"action": "start", "id": item["id"], "again": True}, drivers=board)
if board.running(name) is None:
    raise SystemExit("a confirmed start after park did not reopen the session")
working.todo_action(WORK, {"action": "remove", "id": item["id"], "end": True}, drivers=board)
if board.running(name) is not None or any(i["id"] == item["id"] for i in todos.load()):
    raise SystemExit("remove with end left the session or the card behind")
board.options = {"codex": argvs("turn")}
press("merge", board=board)
if board.running("rocket-pr-7-merge") is None or request("turn/start")["params"]["input"][0]["text"] != "$merge 7":
    raise SystemExit("the merge sent " + repr(request("turn/start")["params"]))
if "they mean #7." not in asked("thread/start")[-1].get("developerInstructions", ""):
    raise SystemExit("the merge was not told its pull request: " + repr(asked("thread/start")[-1]))
board.end("rocket-pr-7-merge")
print("ok")'

probe "a queued prompt runs in a driver session, and waits while it is busy unless forced" "$LAUNCH"'
from pullman import account_moves, backlog
class Stub:
    agent, session, listener = "claude", "rocket-pr-7", None
    def __init__(self): self.calls, self.now = [], "working"
    def state(self): return self.now
    def send(self, text): self.calls.append(("send", text))
    def steer(self, text): self.calls.append(("steer", text))
stub = Stub()
board = Drivers()
board.add("rocket-pr-7", stub)
backlog.add("pr-7", "first")
backlog.add("pr-7", "second")
try:
    working.backlog_action({"action": "run", "subject": "pr-7"}, board)
    raise SystemExit("a busy session took a queued prompt")
except ActionError as exc:
    if "it is working" not in str(exc) or stub.calls:
        raise SystemExit("the refusal was " + str(exc))
account_moves.claim("rocket-pr-7")
try:
    working.backlog_action({"action": "run", "subject": "pr-7", "force": True}, board)
    raise SystemExit("a restarting session took a queued prompt")
except ActionError as exc:
    if "restarting" not in str(exc) or stub.calls:
        raise SystemExit("the refusal was " + str(exc))
account_moves.release("rocket-pr-7")
board.add("rocket-pr-7", stub, time.time() - 60)
working.backlog_action({"action": "run", "subject": "pr-7", "force": True}, board)
if time.time() - board.live()[0].touched > 30:
    raise SystemExit("a queued prompt did not count the session as heard from")
stub.now = "idle"
working.backlog_action({"action": "run", "subject": "pr-7"}, board)
if stub.calls != [("steer", "first"), ("send", "second")] or backlog.load("pr-7")["items"]:
    raise SystemExit("the session got " + repr(stub.calls))
print("ok")'

# A terminal backend that holds sessions, and records when each starts and ends.
TERMINALS='
class Term(Engine):
    def __init__(self, screen=""):
        super().__init__()
        self.held, self.lines, self.order, self.text = {}, [], [], screen
    def exists(self, name): return name in self.held
    def launched(self, name): return (self.held.get(name), None)
    def screen(self, name): return self.text
    def kill_and_wait(self, name):
        self.order.append(("ended", name, len(started())))
        self.held.pop(name, None)
    def ensure(self, pr, where, command, kind):
        name = sessions.session_name(pr, kind)
        # The driver must be gone before the terminal starts on its conversation.
        self.order.append(("started", name, released(name)))
        self.held[name] = where
        self.lines.append(command)
        return name, True
'

probe "Open in terminal and Open in agent view move a Claude session on its conversation, never with two processes on it" "$LAUNCH$TERMINALS"'
launching.adopt(config.ClaudeConfig(command=" ".join(fake("turn")["claude"])))
board = Drivers({"claude": {"timeout": 5}})
term = Term()
press("open", board=board)
cid = workflow.claude_id("7", "main")
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
settled(board.running("rocket-pr-7"), "idle")
pr_sessions.switch_view(WORK, "rocket-pr-7", "terminal", term, board)
if board.running("rocket-pr-7") or term.order != [("started", "rocket-pr-7", True)] or f"--resume {cid}" not in term.lines[0]:
    raise SystemExit("to the terminal: " + repr(term.order) + " " + repr(term.lines))
if board.describe("rocket-pr-7") != {"view": "terminal"} or workflow.claude_id("7", "main") != cid:
    raise SystemExit("the terminal session reads as " + repr(board.describe("rocket-pr-7")))
pr_sessions.switch_view(WORK, "rocket-pr-7", "terminal", term, board)
if len(term.lines) != 1:
    raise SystemExit("a session already in the terminal was started again")
try:
    pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board)
    raise SystemExit("a busy terminal was ended without asking")
except ActionError as exc:
    if not exc.retry or "rocket-pr-7" not in term.held or not str(exc).startswith("#7" + chr(39) + "s main session is busy: "):
        raise SystemExit("the refusal was " + str(exc))
before = len(started())
pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, force=True)
back = board.running("rocket-pr-7")
if term.order[-1] != ("ended", "rocket-pr-7", before) or len(started()) != before + 1 or "rocket-pr-7" in term.held:
    raise SystemExit("to the agent view: " + repr(term.order))
if back is None or back.conversation != cid or flag(started()[-1]["argv"], "--resume") != cid:
    raise SystemExit("the agent view resumed " + repr(started()[-1]["argv"]))
pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board)
if len(started()) != before + 1:
    raise SystemExit("a session already in the agent view was started again")
host = back.host_pid()
# The fake Claude takes no such switch, so this is what picking both on the page leaves.
agent_driver.save_meta("rocket-pr-7", {**agent_driver.load_meta("rocket-pr-7"), "mode": {"permission_mode": "plan"}, "model": "claude-haiku-5-5", "model_picked": True, "effort": "max", "effort_picked": True})
efforts.remember_claude([], {"claude-haiku-5-5": ["low", "max"]})
settings.set_prompts("on")
pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, restart=True)
back = board.running("rocket-pr-7")
if len(started()) != before + 2 or back is None or back.host_pid() in (None, host) or back.conversation != cid:
    raise SystemExit("the restart left " + repr((host, back and back.host_pid(), back and back.conversation)))
if flag(started()[-1]["argv"], "--resume") != cid or term.order[-1][0] != "ended":
    raise SystemExit("the restart resumed " + repr(started()[-1]["argv"]))
if flag(started()[-1]["argv"], "--permission-mode") != "plan" or flag(started()[-1]["argv"], "--model") != "claude-haiku-5-5" or flag(started()[-1]["argv"], "--effort") != "max":
    raise SystemExit("the restart dropped the picked mode, model or effort: " + repr(started()[-1]["argv"]))
allow = "--allow-dangerously-skip-permissions"
if allow not in started()[-1]["argv"]:
    raise SystemExit("with prompts on, the restart cannot switch to never asking: " + repr(started()[-1]["argv"]))
settings.set_prompts("off")
pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, restart=True)
back = board.running("rocket-pr-7")
if len(started()) != before + 3 or flag(started()[-1]["argv"], "--model") != "claude-haiku-5-5":
    raise SystemExit("a second restart before any turn dropped the picked model: " + repr(started()[-1]["argv"]))
if flag(started()[-1]["argv"], "--permission-mode") != "plan" or allow not in started()[-1]["argv"]:
    raise SystemExit("with prompts off, the restart cannot go back to never asking: " + repr(started()[-1]["argv"]))
# This is what picking the default effort on the page leaves. The board default must not replace it.
agent_driver.save_meta("rocket-pr-7", {**agent_driver.load_meta("rocket-pr-7"), "effort": None, "effort_picked": True})
settings.set_effort("low")
pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, restart=True)
back = board.running("rocket-pr-7")
if back.conversation != cid or len(started()) != before + 4 or "--effort" in started()[-1]["argv"]:
    raise SystemExit("the restart replaced the picked default effort: " + repr(started()[-1]["argv"]))
# Until a reply names a model, a restart keeps the one the session started on over its job model.
meta = agent_driver.load_meta("rocket-pr-7")
whole = saved.read_text()
settings.set_personal("repo", {"job_main": "sonnet"})
reply = json.dumps({"type": "assistant", "message": {"id": "m", "model": "claude-opus-5-5", "content": []}}) + "\n"
for start, text, want in (("opus", whole, "opus"), (None, whole, None), ("opus", None, "opus"), ("haiku", whole + reply, "claude-opus-5-5")):
    saved.unlink(missing_ok=True)
    if text:
        saved.write_text(text)
    agent_driver.save_meta("rocket-pr-7", {**meta, "model": start, "model_picked": False})
    pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, force=True, restart=True)
    if flag(started()[-1]["argv"], "--model") != want:
        raise SystemExit("a session started on " + repr(start) + " restarted with " + repr(started()[-1]["argv"]))
saved.write_text(whole)
settings.set_personal("repo", {"job_main": None})
agent_driver.save_meta("rocket-pr-7", meta)
back = board.running("rocket-pr-7")
for name, view in (("rocket-pr-9", "agent"), ("rocket-coordinator", "agent"), ("rocket-trunk-red-lead", "agent"), ("rocket-pr-7", "tui")):
    try:
        pr_sessions.switch_view(WORK, name, view, term, board)
        raise SystemExit(name + " moved to " + view)
    except ActionError:
        pass
# A shell left under the name of the session ends first, or the terminal could not start.
term.held["rocket-pr-7"] = WORK
term.order.clear()
pr_sessions.switch_view(WORK, "rocket-pr-7", "terminal", term, board)
if [step[0] for step in term.order] != ["ended", "started"]:
    raise SystemExit("the move left the old shell in place: " + repr(term.order))
if f"{allow} --permission-mode plan " not in term.lines[-1] or "bypassPermissions" in term.lines[-1]:
    raise SystemExit("the terminal dropped the picked mode: " + term.lines[-1])
if "--effort" in term.lines[-1]:
    raise SystemExit("the terminal replaced the picked default effort: " + term.lines[-1])
# Until a reply names a model, a terminal session keeps the one its Claude runs with over its job model.
from pullman import account_moves
term.launched = lambda name: (term.held.get(name), 10)
settings.set_personal("repo", {"job_main": "sonnet"})
for view, command, want in (("terminal", "claude -- try --model haiku", None), ("terminal", "vim", "sonnet"), ("terminal", "claude --model opus", "opus"), ("agent", "claude --model opus", "opus")):
    account_moves.process_table = lambda: [{"pid": 10, "ppid": 1, "command": "-zsh"}, {"pid": 11, "ppid": 10, "command": command}]
    pr_sessions.switch_view(WORK, "rocket-pr-7", view, term, board, force=True, restart=True)
    args = started()[-1]["argv"] if view == "agent" else term.lines[-1].split()
    if flag(args, "--model") != want:
        raise SystemExit("a terminal running " + repr(command) + " reopened in " + view + " with " + repr(args))
settings.set_personal("repo", {"job_main": None})
# An old review session in the main checkout is a second writer once the branch is checked out there.
beside = sessions.Session(name="rocket-pr-7-review", pr="7", kind="review", touched=1.0)
term.live, term.launched = (lambda: [beside]), (lambda name: (WORK, None))
try:
    pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, force=True, restart=True, tree=WORK)
    raise SystemExit("a session restarted beside an old review session on its branch")
except ActionError as exc:
    if "review session works in that worktree" not in str(exc):
        raise SystemExit("the refusal beside a review session was " + str(exc))
pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, force=True, restart=True)
board.end("rocket-pr-7")
print("ok")'

probe "a session at rest that still runs something in the background is ended only on a second press" "$LAUNCH$TERMINALS"'
import types
steps = [json.loads(line) for line in (CLAUDE / "wake.ndjson").read_text().splitlines()]
cut = next(i for i, s in enumerate(steps) if s["msg"].get("type") == "result") + 1
script = home / "left-running.ndjson"
script.write_text("".join(json.dumps(s) + "\n" for s in steps[:cut]))
command = fake("wake")["claude"]
command[2] = str(script)
launching.adopt(config.ClaudeConfig(command=" ".join(command)))
board, term, name = Drivers({"claude": {"timeout": 5}}), Term(), "rocket-pr-7"
press("open", board=board)
cid = workflow.claude_id("7", "main")
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
driver = board.running(name)
settled(driver, "idle")
driver.send("Run it in the background.")
wait_for(driver, "the task with its call", lambda e: e["type"] == "tasks" and e["tasks"] and e["tasks"][0]["item"])
settled(driver, "idle")
host = driver.host_pid()
for view, restart, ending in (("agent", True, "restart it"), ("terminal", False, "move it")):
    try:
        pr_sessions.switch_view(WORK, name, view, term, board, restart=restart)
        raise SystemExit("background work was ended without asking to " + ending)
    except ActionError as exc:
        if not exc.retry or "something in the background" not in str(exc) or "Press again to " + ending not in str(exc):
            raise SystemExit("the refusal was " + str(exc))
    if board.running(name) is not driver or driver.host_pid() != host or term.order:
        raise SystemExit("the refused press to " + ending + " ended the session")
pr_sessions.switch_view(WORK, name, "agent", term, board, force=True, restart=True)
back = board.running(name)
if back is None or back.host_pid() in (None, host) or back.conversation != cid:
    raise SystemExit("the second press left " + repr((host, back and back.host_pid())))
settled(back, "idle")
def check_free(what, free):
    try:
        pr_sessions.refuse_busy_replace("7", "main", term, False, drivers=board)
        refused = False
    except ActionError as exc:
        refused = exc.retry and "something in the background" in str(exc)
    if refused is free:
        raise SystemExit(what + " read as " + ("refused" if refused else "free to end"))
check_free("a session that runs nothing", True)
with agent_driver.log_path(name).open("a") as out:
    out.write(json.dumps({"seq": 10**6, "at": 0, "session": name, "type": "tool.start", "title": "ScheduleWakeup", "kind": "tool"}) + "\n")
# Only a move or a restart asks about a timer, so this must not raise.
pr_sessions.refuse_busy_replace("7", "main", term, False, drivers=board)
for view, restart, ending in (("agent", True, "restart it"), ("terminal", False, "move it")):
    try:
        pr_sessions.switch_view(WORK, name, view, term, board, restart=restart)
        raise SystemExit("a timer was lost without asking to " + ending)
    except ActionError as exc:
        if not exc.retry or "set itself a timer" not in str(exc) or "Press again to " + ending not in str(exc):
            raise SystemExit("the refusal over a timer was " + str(exc))

# A host on older code logs no background command, so only its processes show one.
from pullman import account_moves
root = back.host_pid()
rows = [{"pid": root, "ppid": 1, "command": "python3 -m pullman.agenthost"}, {"pid": root + 100000, "ppid": root, "command": "claude -p"}]
shell = {"pid": root + 100001, "ppid": root + 100000, "command": "/bin/zsh -c npm run dev"}
for old, table, free in ((True, rows, True), (True, [*rows, shell], False), (True, None, False), (False, [*rows, shell], True)):
    board.outdated = lambda session: old
    account_moves.process_table = lambda: table
    check_free(("an outdated" if old else "a current") + " Claude session with the processes " + repr(table), free)
# Nor does it log a subagent, which runs inside Claude and shows only by its transcript.
account_moves.process_table = lambda: rows
step = saved.with_suffix("") / "subagents" / "agent-a.jsonl"
step.parent.mkdir(parents=True)
step.write_text("{}\n")
for old, age, free in ((True, 0, False), (True, 3600, True), (False, 0, True)):
    board.outdated = lambda session: old
    os.utime(step, (time.time() - age,) * 2)
    check_free(("an outdated" if old else "a current") + " Claude session whose subagent wrote " + str(age) + " seconds ago", free)
board.end(name)

# Only the Codex server knows of the commands a Codex session left running, and Antigravity
# has no processes to read.
def unreadable(): raise AgentError("no answer")
for agent, commands, subagents, free in (("codex", False, False, True), ("codex", True, False, False), ("codex", False, True, False), ("codex", None, False, False), ("antigravity", None, None, True)):
    board.add(name, types.SimpleNamespace(agent=agent, session=name, listener=None, state=lambda: "idle", runs_subagents=lambda: subagents,
                                          runs_commands=unreadable if commands is None else lambda: commands))
    check_free("a session of " + agent, free)
print("ok")'

probe "an account switch ends a cut-off Claude host, waits for it, and resumes the conversation in a new one told to carry on" "$LAUNCH"'
import types
from pullman import account_mover, account_moves, account_watch
launching.adopt(config.ClaudeConfig(command=" ".join(fake("limit")["claude"])))
board = Drivers({"claude": {"timeout": 5}})
name = "rocket-pr-7"
press("open", board=board)
old = board.running(name)
cid = workflow.claude_id("7", "main")
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
# Earlier probes left turns of their own in the log of this session.
after = old.history()[-1]["seq"]
old.send("go")
wait_for(old, "the limit", lambda e: e["type"] == "turn.end" and e["seq"] > after)
settled(old, "idle")
host = old.host_pid()
# The host that hit the limit started before the switch, and any later one after it.
began = time.time() - 100
account_moves.record_switch("work", "home", now=began + 50)
def table():
    root = board.root(name)
    at = began if root == host else time.time()
    return [{"pid": root, "ppid": 1, "command": "python3 -m pullman.agenthost", "started": at},
            {"pid": root + 100000, "ppid": root, "command": "claude -p", "started": at}]
account_moves.process_table = table
launching.adopt(config.ClaudeConfig(command=" ".join(fake("turn")["claude"])))
class Terms:
    def get(self, name): return None
home_board = types.SimpleNamespace(cfg=types.SimpleNamespace(repo_root=WORK), accounts=None, forget_sessions=lambda: None)
server = types.SimpleNamespace(terminals=Terms(), board=home_board, move_waiting={}, drivers=board,
                               account_watch=account_watch.Watch(), login_checked_at=time.time())
live = [sessions.Session(name=name, pr="7", kind="main", touched=0.0)]
got = account_mover.advance_account_move(server, engine, live, {}, {name: time.time()})
if server.account_watch.cut_off != {name: account_watch.CUT_PREVIOUS} or got["waiting"] != {name: "restarting now"}:
    raise SystemExit("the cut-off session read as " + repr(server.account_watch.cut_off) + " " + repr(got["waiting"]))
end = time.time() + 60
while account_moves.is_moving(name) and time.time() < end:
    time.sleep(0.05)
new = board.running(name)
if new is None or new is old or new.conversation != cid or flag(started()[-1]["argv"], "--resume") != cid:
    raise SystemExit("the move resumed " + repr(started()[-1]["argv"]) + " holding " + repr(new and new.conversation))
try:
    os.kill(host, 0)
    raise SystemExit("the old host still runs beside the new one")
except ProcessLookupError:
    pass
if said(2)[-1] != account_mover.CARRY_ON_PROMPT or account_moves.pending()["moved"] != [name]:
    raise SystemExit("after the move it was told " + repr(said()) + ", the move reads " + repr(account_moves.pending()))
server.account_watch.limits_checked_at = 0.0
account_mover.find_cut_off(server, engine, live, {}, None)
if server.account_watch.cut_off:
    raise SystemExit("the resumed session still reads as cut off: " + repr(server.account_watch.cut_off))
from pullman.accounts import store
gone = store.new_home("claude")
store.save(gone)
store.use(gone)
store.delete_home(gone)
account_moves.begin("gone", [name])
def move():
    account_mover.move_in_background(server, live[0], WORK, "claude", saved, 0, WORK, stuck=True, driven=True)
    end = time.time() + 60
    while account_moves.is_moving(name) and time.time() < end:
        time.sleep(0.05)
# The fake turn asks for approvals, and a move leaves the session alone until they are answered.
if settled(new, "waiting_approval") != "waiting_approval":
    raise SystemExit("the resumed session reads " + new.state())
move()
if board.running(name) is not new or account_moves.pending()["sessions"] != [name]:
    raise SystemExit("a session waiting on an approval was restarted: " + repr(account_moves.pending()))
answered = set()
end = time.time() + 60
while new.state() != "idle" and time.time() < end:
    for e in new.history():
        if e["type"] == "approval.request" and e["seq"] > after and e["request"] not in answered:
            answered.add(e["request"])
            new.approve(e["request"], "accept")
    time.sleep(0.05)
move()
why = [entry["reason"] for entry in account_moves.pending()["left"]]
if board.running(name) is not new or len(why) != 1 or "could not be set up" not in why[0]:
    raise SystemExit("a move to an account without a folder ended the session: " + repr(why))
store.drop(gone)
new.stop()
print("ok")'

probe "a Claude host on older code is restarted once at rest, on its conversation and mode, and never over work or twice" "$LAUNCH"'
import shutil, types
from pullman import account_mover, account_moves, account_watch, code_restart, error_retry
launching.adopt(config.ClaudeConfig(command=" ".join(fake("turn")["claude"])))
account_mover.WORK_QUIET_SECONDS = 0
code_restart.print = lambda *args, **kwargs: None
name = "rocket-pr-7"
current = [sys.executable, "-m", "pullman.agenthost"]
copy = home / "older-code"
shutil.copytree(pathlib.Path(agent_driver.__file__).parent, copy / "pullman", ignore=shutil.ignore_patterns("__pycache__", "target"))
boot = f"import sys, runpy; sys.path.insert(0, {str(copy)!r}); runpy.run_module(\"pullman.agenthost\", run_name=\"__main__\", alter_sys=True)"
board = Drivers({"claude": {"timeout": 5, "host_argv": [sys.executable, "-c", boot]}})
press("open", board=board)
board.options["claude"].pop("host_argv")
old = board.running(name)
# A board that restarted on new code holds the old host through a driver that starts new ones.
old.host_argv = current
cid = workflow.claude_id("7", "main")
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
os.utime(saved, (time.time() - 60, time.time() - 60))
agent_driver.save_meta(name, {**agent_driver.load_meta(name), "mode": {"permission_mode": "plan"}})
settled(old, "idle")
child = []
def table():
    root = board.root(name)
    return [{"pid": root, "ppid": 1, "command": "python3 -m pullman.agenthost"}, {"pid": root + 100000, "ppid": root, "command": "claude -p"},
            *({"pid": root + 100001, "ppid": root + 100000, "command": c} for c in child)]
account_moves.process_table = table
home_board = types.SimpleNamespace(cfg=types.SimpleNamespace(repo_root=WORK), forget_sessions=lambda: None)
server = types.SimpleNamespace(board=home_board, drivers=board, account_watch=account_watch.Watch(),
                               error_retry=error_retry.Watch(), code_watch=code_restart.Watch())
live = [sessions.Session(name=name, pr="7", kind="main", touched=0.0)]
def poll(facts=None, waiting=1.0, pulls={}):
    """Runs one check and returns whether it restarted the session."""
    before = board.running(name)
    server.code_watch.checked_at = 0.0
    code_restart.advance(server, engine, live, facts or board.facts(time.time()), {name: waiting}, pulls, time.time())
    end = time.time() + 20
    while account_moves.is_moving(name) and time.time() < end:
        time.sleep(0.02)
    return board.running(name) is not before
# The log of the session as its host would go on writing it. Only the board reads these lines.
def logged(kind, fields):
    with agent_driver.log_path(name).open("a") as out:
        out.write(json.dumps({"seq": 10**6, "at": 0, "session": name, "type": kind, **fields}) + "\n")
def refuse(what, **args):
    if poll(**args) or board.running(name) is not old or server.code_watch.tried:
        raise SystemExit("a session was restarted " + what)

for state in ("working", "waiting_approval", "waiting_input"):
    refuse("while " + state, facts={name: (state, 500.0)})
refuse("just after it finished", waiting=None)
refuse("on a merged pull request", pulls={"7": {"state": "MERGED"}})
child.append("/bin/zsh -c cargo build")
refuse("over a background build")
child.clear()
logged("workflow", {"run": "wf_1", "status": "running"})
refuse("over a workflow")
logged("workflow", {"run": "wf_1", "status": "completed"})
logged("tasks", {"tasks": [{"item": "a", "kind": "agent", "title": "Review"}]})
refuse("over a subagent")
logged("tasks", {"tasks": []})
server.account_watch.cut_off = {name: account_watch.CUT_ACTIVE}
refuse("after a usage limit stopped it")
server.account_watch.cut_off = {}
server.error_retry.current = {name}
refuse("while its API error is retried")
server.error_retry.current = set()
account_moves.begin("work", [name])
refuse("while an account move is owed")
account_moves.settle(done=[name])
code = server.code_watch.code
server.code_watch.code = {**code, next(iter(code)): "older"}
refuse("by a board that runs older code itself")
server.code_watch.code = code
account_mover.WORK_QUIET_SECONDS = 5
os.utime(saved, (time.time() - 60, time.time() - 60))
board.add(name, old, time.time() - 60)
old.check_host = lambda: board.touch(name)
refuse("over a message that came while the new code was tried")
del old.check_host
account_mover.WORK_QUIET_SECONDS = 0

host, before = old.host_pid(), len(started())
if not poll():
    raise SystemExit("a session at rest on older code was not restarted")
new, args = board.running(name), started()[-1]["argv"]
if len(started()) != before + 1 or new.conversation != cid or flag(args, "--resume") != cid or new.outdated():
    raise SystemExit("the restart resumed " + repr(args))
if flag(args, "--permission-mode") != "plan" or said():
    raise SystemExit("the restart changed the mode or sent a prompt: " + repr((args, said())))
try:
    os.kill(host, 0)
    raise SystemExit("the old host still runs")
except ProcessLookupError:
    pass
settled(new, "idle")
if poll():
    raise SystemExit("a current session was restarted")

# Still on older code after its one try, it is left alone until the board runs again.
board.outdated = lambda session: True
if poll():
    raise SystemExit("a session was restarted twice")
server.code_watch.tried.clear()
logged("tool.start", {"title": "CronCreate", "kind": "tool"})
if poll() or server.code_watch.tried:
    raise SystemExit("a session that set itself a timer was restarted")
logged("state", {"state": "starting"})
meta = agent_driver.load_meta(name)
removed = home / "removed-tree"
stray = launching._conversation_path(removed, cid)
stray.parent.mkdir(parents=True, exist_ok=True)
stray.write_text(json.dumps({"cwd": str(removed)}) + "\n")
agent_driver.save_meta(name, {**meta, "cwd": str(removed)})
if poll() or new.state() != "idle" or server.code_watch.tried != {name} or server.code_watch.failed:
    raise SystemExit("a session whose folder is gone was ended")
stray.unlink()
agent_driver.save_meta(name, meta)
server.code_watch.tried.clear()
new.host_argv = [sys.executable, "-c", "import no_such_module"]
if poll() or new.state() != "idle" or server.code_watch.tried != {name} or server.code_watch.failed:
    raise SystemExit("code that does not load ended the session")
server.code_watch.tried.clear()
new.host_argv = current
launching.adopt(config.ClaudeConfig(command=" ".join(fake("turn", "--refuse", "no login")["claude"])))
if not poll() or board.running(name) is not None or not server.code_watch.failed:
    raise SystemExit("a start that failed was not noticed")
# A message and Open both reopen the session in the mode it had before the failed start.
settings.set_prompts("off")
launching.adopt(config.ClaudeConfig(command=" ".join(fake("turn")["claude"])))
for reopened in (lambda: pr_sessions.switch_view(WORK, name, "agent", engine, board), lambda: press("open", board=board)):
    board.end(name)
    reopened()
    args = started()[-1]["argv"]
    if board.running(name) is None or flag(args, "--resume") != cid or flag(args, "--permission-mode") != "plan":
        raise SystemExit("after the failed start the session reopened with " + repr(args))
# So does the start of a parked task card.
card = todos.add("Rename the flag to --fast.")
_, work = working.todo_action(WORK, {"action": "start", "id": card["id"]}, drivers=board)
working.todo_action(WORK, {"action": "park", "id": card["id"]}, drivers=board)
ran = workflow.claude_id(card["id"], "work")
launching._conversation_path(WORK, ran).write_text(json.dumps({"cwd": str(WORK)}) + "\n")
agent_driver.save_meta(work, {**agent_driver.load_meta(work), "mode": {"permission_mode": "plan"}})
working.todo_action(WORK, {"action": "start", "id": card["id"]}, drivers=board)
if [e["type"] for e in agent_driver.read_events(agent_driver.log_path(work))].count("queued") != 1:
    raise SystemExit("a resumed task card shows its first prompt as waiting again")
args = started()[-1]["argv"]
if flag(args, "--resume") != ran or flag(args, "--permission-mode") != "plan":
    raise SystemExit("the parked task card reopened with " + repr(args))
# A model set on the card since wins over the one its unanswered session started on.
settings.set_personal("repo", {"job_work": "sonnet"})
for model, want in ((None, "opus"), ("haiku", "haiku")):
    board.end(work)
    agent_driver.save_meta(work, {**agent_driver.load_meta(work), "model": "opus"})
    todos.edit(card["id"], card["prompt"], False, model)
    working.todo_action(WORK, {"action": "start", "id": card["id"]}, drivers=board)
    if flag(started()[-1]["argv"], "--model") != want:
        raise SystemExit("a card on " + repr(model) + " reopened with " + repr(started()[-1]["argv"]))
settings.set_personal("repo", {"job_work": None})
board.end(work)
# Prompts turned on leave a running session in its mode, and hold for one that ended.
never = {"permission_mode": "bypassPermissions"}
settings.set_prompts("on")
for ended, want in ((False, "bypassPermissions"), (True, None)):
    if ended:
        board.end(name)
    agent_driver.save_meta(name, {**agent_driver.load_meta(name), "mode": never})
    pr_sessions.switch_view(WORK, name, "agent", engine, board, force=True, restart=True)
    args = started()[-1]["argv"]
    if flag(args, "--resume") != cid or flag(args, "--permission-mode") != want:
        raise SystemExit(f"with prompts on and ended={ended}, the session resumed with " + repr(args))
board.end(name)
print("ok")'

probe "questions start separate conversations, search their replies and delete only their own history" "$LAUNCH"'
from pullman.actions import questions
from pullman import providers, server
# Add a model change after the recorded answer.
change = (CLAUDE / "interrupt.ndjson").read_text().splitlines(keepends=True)[2:4]
(home / "chat.ndjson").write_text((CLAUDE / "resume.ndjson").read_text() + "".join(change))
launching.adopt(config.ClaudeConfig(command=" ".join(fake(str(home / "chat"))["claude"])))
board = Drivers({"claude": {"timeout": 5}})
class Context:
    issues = None
    def snapshot(self):
        return {"project":{"name":"rocket","actions":"private"}, "pulls":[{"number":8,"checks":"failed","body":"private"}],
                "panels":{"lanes":{"data":{"slots":[{"n":1,"occupied":True,"alive":True,"held":True,"pid":"private"},
                                              {"n":2,"occupied":True,"alive":False,"held":True,"pid":"private"}]}}}}
def ask(action, **kw):
    return questions.ask_action(WORK, board, dict(action=action, **kw), Context())
def refused(fn):
    try:
        fn()
    except ActionError:
        return
    raise SystemExit("an invalid operation was accepted")

settings.set_prompts("off")
upload = state.store_drop("screen.png", [b"contents"])
refused(lambda: ask("send", text=str(RECORD), files=[str(RECORD)]))
refused(lambda: ask("send", text="no files", files=[str(upload)]))
picker = agent_driver.skills_path("claude")
picker.write_text("""[{"name":"existing"}]""")
first = ask("send", text="Unique first question " + str(upload), model="sonnet", files=[str(upload)])["session"]
args = started()[-1]["argv"]
if not {"--restricted", "--disable-slash-commands", "--strict-mcp-config", "--tools"} <= set(args):
    raise SystemExit("an unrestricted question " + repr(args))
if flag(args, "--tools") != "Read,Glob,Grep,WebSearch":
    raise SystemExit("unexpected chat tools")
if flag(args, "--allowedTools") != "WebSearch":
    raise SystemExit("unexpected pre-approved chat tools")
directory = pathlib.Path(flag(args, "--add-dir"))
relative = upload.relative_to(todos.state_dir())
if directory.name != first or (directory / relative).read_bytes() != b"contents":
    raise SystemExit("missing scoped attachment")
context = json.loads((directory / "board.json").read_text())
if "private" in str(context) or context["pulls"][0]["checks"] != "failed" or context["lanes"] != [
        {"n":1,"occupied":True,"alive":True,"held":True}, {"n":2,"occupied":True,"alive":False,"held":True}]:
    raise SystemExit("wrong board context")
if flag(args, "--permission-mode") != "dontAsk" or "--allow-dangerously-skip-permissions" in args:
    raise SystemExit("a question inherited the board permission mode")
if pathlib.Path(flag(args, "--append-system-prompt-file")).read_text() != launching.brief_file(launching.ASK_BRIEF).read_text():
    raise SystemExit("a question started without its brief")
settings.set_prompts("on")
one = board.running(first)
wait_for(one, "the reply", lambda e: e["type"]=="turn.end")
settled(one, "idle")
second = ask("send", text="Unique second question", model="opus")["session"]
if (pathlib.Path(flag(started()[-1]["argv"], "--add-dir")) / relative).exists():
    raise SystemExit("another chat could see the attachment")
two = board.running(second)
wait_for(two, "the reply", lambda e: e["type"]=="turn.end")
settled(two, "idle")
k1, k2 = sessions.parse_name(first), sessions.parse_name(second)
cid = workflow.claude_id(*k1)
if first == second or not cid or cid == workflow.claude_id(*k2):
    raise SystemExit("two questions shared a session or conversation")
if {row["session"] for row in ask("list", query="unique FIRST")["questions"]} != {first}:
    raise SystemExit("search included another session")
if board.describe(first)["model"] != "sonnet" or board.describe(second)["model"] != "opus":
    raise SystemExit("wrong model")
for name in ("rocket-pr-7", "other-ask-abcdef012345", "rocket-work-abcd", "../rocket-ask"):
    refused(lambda: ask("delete", session=name))
    refused(lambda: ask("send", session=name, text="follow up"))
refused(lambda: ask("send", session="rocket-ask", text="follow up"))
refused(lambda: ask("send", text="wrong model", model="invalid;"))
refused(lambda: pr_sessions.switch_view(WORK, first, "terminal", engine, board, force=True))
handler = object.__new__(server.BoardHandler)
for cmd in ("move", "set_mode", "send", "approve", "restart"):
    refused(lambda: handler._agent_command({"session":first,"command":cmd}))
if "existing" not in picker.read_text():
    raise SystemExit("Chat replaced the task skill picker")
ask("send", session=first, text="$example Follow up only here", model="haiku")
if board.running(first) is not one or "$example Follow up only here" not in said(3) or board.describe(first)["model"] != "haiku":
    raise SystemExit("a follow-up did not keep its session or set the model")
if board.running(second) is not two or board.describe(second)["model"] != "opus":
    raise SystemExit("a follow-up changed another session")
settled(one, "idle")
if questions.park_idle_chats(board, time.time()):
    raise SystemExit("parked an active chat")
board._last[first] = time.time() - questions.CHAT_IDLE_SECONDS - 1
if questions.park_idle_chats(board, time.time()) != [first]:
    raise SystemExit("idle Chat processes should be released")
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd":str(WORK)}) + "\n")
ask("send", session=first, text="After closing", model="sonnet")
wait_for(board.running(first), "the reopened session", lambda e: e["type"]=="turn.end")
if flag(started()[-1]["argv"], "--resume") != cid:
    raise SystemExit("reopened a different conversation")
record = workflow._record_path(k1[0])
kept = record.read_text()
record.write_text("{")
try:
    ask("delete", session=first)
    raise SystemExit("deleted a question whose record cannot be read")
except providers.UnreadableState:
    pass
if not directory.exists() or not agent_driver.meta_path(first).exists() or not agent_driver.log_path(first).exists():
    raise SystemExit("a refused deletion removed part of the conversation")
record.write_text(kept)
def failing(path):
    raise OSError("disk fault")
rmtree, questions.shutil.rmtree = questions.shutil.rmtree, failing
refused(lambda: ask("delete", session=first))
questions.shutil.rmtree = rmtree
if workflow.claude_id(*k1) != cid or not agent_driver.log_path(first).exists():
    raise SystemExit("a deletion that failed on a file lost the conversation id or the log")
ask("delete", session=first)
if directory.exists() or not upload.exists():
    raise SystemExit("deletion should remove only this chat link")
if board.running(first) or workflow.claude_id(*k1) or not saved.exists() or agent_driver.log_path(first).exists():
    raise SystemExit("deletion must remove the session and leave the provider transcript")
if not board.running(second) or not workflow.claude_id(*k2):
    raise SystemExit("deleted a different question")
refused(lambda: ask("send", session=first, text="gone"))
ask("delete", session=second)
if questions._summaries:
    raise SystemExit("a deleted question left its summary behind")
settings.set_personal("repo", {"job_chat-question": "haiku"})
for model in ("", "haiku"):
    name = ask("send", text="Which model?", model=model)["session"]
    wait_for(board.running(name), "the reply", lambda e: e["type"]=="turn.end")
    settled(board.running(name), "idle")
    if (flag(started()[-1]["argv"], "--model") == "haiku") != bool(model):
        raise SystemExit("a question sent with model " + repr(model) + " ran " + repr(started()[-1]["argv"]))
    ask("delete", session=name)
settings.set_personal("repo", {"job_chat-question": None})
# Listing again reads only the logs that changed, however many questions there are.
logs = [agent_driver.log_path(f"rocket-ask-{n:012x}") for n in range(300)]
def write(log, seq, text):
    with log.open("a") as out:
        out.write(json.dumps({"seq": seq, "at": seq, "session": log.stem, "type": "message", "role": "user", "text": text}) + "\n")
for log in logs:
    write(log, 1, "Question " + log.stem)
read, summary = [], questions._summary
questions._summary = lambda path: read.append(path) or summary(path)
if len(ask("list")["questions"]) != len(logs) or len(read) != len(logs):
    raise SystemExit("the first list read " + str(len(read)) + " logs")
read.clear()
ask("list")
if read:
    raise SystemExit("an unchanged list read " + str(len(read)) + " logs again")
write(logs[0], 2, "Later words")
if [row["session"] for row in ask("list", query="later words")["questions"]] != [logs[0].stem] or read != [logs[0]]:
    raise SystemExit("a changed log was not read again on its own")
logs[1].unlink()
ask("list")
if logs[1] in questions._summaries:
    raise SystemExit("a log removed from disk left its summary behind")
print("ok")'

probe "a Codex session moves both ways on its thread, with the board environment" "$LAUNCH$TERMINALS"'
from pullman import agents
thread = "0b9e6a52-3c1d-7e4f-9a2b-5c8d7e6f1a20"
day = agents._sessions_dir() / "2026" / "12" / "01"
day.mkdir(parents=True, exist_ok=True)
(day / f"rollout-2026-12-01T10-00-00-{thread}.jsonl").write_text(json.dumps({"type": "session_meta", "payload": {"id": thread, "cwd": str(WORK)}}) + "\n")
workflow.set_claude_id("7", "main", agents.CODEX_PREFIX + thread)
board = Drivers({"codex": argvs("resume")})
term = Term()
term.held["rocket-pr-7"] = WORK
pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, force=True)
driver = board.running("rocket-pr-7")
resumed = request("thread/resume")["params"]
if driver is None or resumed["threadId"] != thread or resumed["config"].get("shell_environment_policy.set.PULLMAN_BOARD") != "rocket":
    raise SystemExit("the agent view resumed " + repr(resumed))
if resumed.get("runtimeWorkspaceRoots") != [str(WORK), str(todos.state_dir().resolve() / "artifacts" / "rocket-pr-7")]:
    raise SystemExit("the resumed thread cannot write to its folder: " + repr(resumed))
if term.order != [("ended", "rocket-pr-7", 0)] or workflow.claude_id("7", "main") != agents.CODEX_PREFIX + thread:
    raise SystemExit("the terminal was not ended first: " + repr(term.order))
settings.set_prompts("off")
# Codex refuses `untrusted` on its command line, so a terminal asks on request instead.
for mode, want in (({"approval_policy": "on-request", "sandbox": "read-only"}, "--ask-for-approval on-request --sandbox read-only "),
                   ({"approval_policy": "untrusted", "sandbox": "workspace-write"}, "--ask-for-approval on-request --sandbox workspace-write "),
                   ({"approval_policy": "never", "sandbox": "danger-full-access"}, "--dangerously-bypass-approvals-and-sandbox ")):
    pr_sessions.switch_view(WORK, "rocket-pr-7", "agent", term, board, force=True)
    board.running("rocket-pr-7").set_mode(mode)
    pr_sessions.switch_view(WORK, "rocket-pr-7", "terminal", term, board, force=True)
    line = term.lines[-1]
    if board.running("rocket-pr-7") or " resume " not in f" {line} " or not line.endswith(thread) or "PULLMAN_BOARD=rocket" not in line:
        raise SystemExit("the terminal ran " + line)
    if want not in line or ("bypass" in line) != ("bypass" in want):
        raise SystemExit("in " + repr(mode) + " the terminal ran " + line)
from pullman import converge
name, cid = "rocket-pr-7-converge", agents.CODEX_PREFIX + thread
term.held = {name: WORK}
workflow.set_claude_id("7", "converge", cid)
# This session has no log yet, so Codex would be asked for older turns the script does not have.
script = home / "resume-whole.ndjson"
script.write_text((SCRIPTS / "resume.ndjson").read_text().replace("\"nextCursor\":\"older-turns\"", "\"nextCursor\":null"))
board = Drivers({"codex": argvs(script)})
pr_sessions.switch_view(WORK, name, "agent", term, board, force=True)
hosting = board.running(name)
record = converge.record_path(name)
record.parent.mkdir(parents=True, exist_ok=True)
for saved in (json.dumps({"conversation": cid}), "{damaged"):
    record.write_text(saved)
    try:
        pr_sessions.switch_view(WORK, name, "terminal", term, board, force=True)
        raise SystemExit("a hosted Converge moved to a terminal with the record " + saved)
    except ActionError as exc:
        if exc.status != 409 or hosting is None or board.running(name) is not hosting or name in term.held:
            raise SystemExit("the refused move left " + repr((str(exc), board.running(name), term.held)))
record.unlink()
pr_sessions.switch_view(WORK, name, "terminal", term, board, force=True)
if board.running(name) or name not in term.held:
    raise SystemExit("a Converge the board never hosted stayed in the agent view")
print("ok")'

probe "a running session stays in its view, and a new one follows Settings" "$LAUNCH"'
import types
class Live(Engine):
    def __init__(self, live): super().__init__(); self.held = live
    def exists(self, name): return name in self.held
board = Drivers()
running = Live({"rocket-pr-7"})
if pr_sessions.opens_in_driver("rocket-pr-7", False, running, board) or not pr_sessions.opens_in_driver("rocket-pr-7", True, running, board):
    raise SystemExit("a running terminal did not keep its view, or a replacement ignored Settings")
settings.set_session_view("terminal")
board.add("rocket-pr-7-converge", types.SimpleNamespace(state=lambda: "idle", agent="claude"))
if not pr_sessions.opens_in_driver("rocket-pr-7-converge", False, Engine(), board) or pr_sessions.opens_in_driver("rocket-pr-7-converge", True, Engine(), board):
    raise SystemExit("a running driver session did not keep its view, or a replacement ignored Settings")
if pr_sessions.opens_in_driver("rocket-pr-7", False, Engine(), None):
    raise SystemExit("a board without drivers chose one")
print("ok")'

probe "a button starts, ends and types nothing for a session the board has yet to rejoin, or beside one, in either view" "$LAUNCH"'
import types
from pullman import backlog
# A state directory of its own, since the other probes leave sessions of #7 behind.
state.adopt(home / "rejoining")
def refused(label, pressed):
    try:
        pressed()
    except ActionError as exc:
        if exc.status != 409 or exc.retry or "restarting" not in str(exc):
            raise SystemExit(f"{label} was refused as " + repr((exc.status, exc.retry, str(exc))))
        return
    raise SystemExit(f"{label} went ahead")

class Shell(Engine):
    """Holds a bare shell under the name of the session yet to be rejoined."""
    def __init__(self): super().__init__(); self.typed = []
    def live(self): return [sessions.Session("rocket-pr-7", "7", "main", 0.0)]
    def send_prompt(self, name, text): self.typed.append(text); return True

engine = Shell()
options = {"claude": fake("turn")}
agent_driver.save_meta("rocket-pr-7", {"agent": "claude", "conversation": SID, "cwd": str(WORK)})
board = Drivers(options)
board.expect_saved()
for action in ("converge", "rebase", "merge"):
    refused(f"{action} beside a session yet to be rejoined", lambda: press(action, board=board))
backlog.add("pr-7", "Rename the flag to --fast.")
refused("park", lambda: pr_sessions.park_sessions(engine, lambda s: s.pr == "7", board))
refused("remove", lambda: pr_sessions.dismiss_sessions(engine, "7", "Feature x", "feat/x", drivers=board))
refused("a forced queued prompt", lambda: working.backlog_action({"action": "run", "subject": "pr-7", "force": True}, board))
if engine.typed or len(backlog.load("pr-7")["items"]) != 1 or workflow.recently_dismissed():
    raise SystemExit("a refused press typed, dropped or filed something: " + repr((engine.typed, workflow.recently_dismissed())))
converged = "5e55a0d1-0002-4abc-8def-000000000002"
workflow.set_claude_id("7", "converge", converged)
saved = launching._conversation_path(WORK, converged)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
board.add("rocket-pr-7-converge", types.SimpleNamespace(state=lambda: "idle", agent="claude"))
refused("moving a joined session", lambda: pr_sessions.switch_view(WORK, "rocket-pr-7-converge", "terminal", engine, board))

card = todos.add("Rename the flag to --fast.")
work = sessions.session_name(card["id"], "work")
begun = todos.add("Rename the flag to --quick.")
earlier = sessions.session_name(begun["id"], "work")
todos.mark_started(begun["id"], earlier)
# Its transcript is gone, which must not be reported before the board has tried to rejoin it.
workflow.set_claude_id(begun["id"], "work", "5e55a0d1-0003-4abc-8def-000000000003")
names = ("rocket-pr-7", "rocket-pr-7-converge", work, earlier)
for name in names:
    agent_driver.save_meta(name, {"agent": "claude", "conversation": SID, "cwd": str(WORK)})
board = Drivers(options)
board.expect_saved()
buttons = {
    "open": lambda: press("open", board=board),
    "converge": lambda: press("converge", board=board),
    "work card": lambda: working.todo_action(WORK, {"action": "start", "id": card["id"]}, drivers=board),
    "work card without a transcript": lambda: working.todo_action(WORK, {"action": "start", "id": begun["id"]}, drivers=board),
    "park card": lambda: working.todo_action(WORK, {"action": "park", "id": begun["id"]}, drivers=board),
}
for view in settings.SESSION_VIEWS:
    settings.set_session_view(view)
    for label, pressed in buttons.items():
        refused(f"{label} in the {view} view", pressed)
if started() or engine.killed or any(board.get(name) for name in names):
    raise SystemExit("a refused button started or ended something: " + repr((started(), engine.killed)))
print("ok")'

probe "open starts a session on a first message, with the model, effort and mode picked for it, and can start a new conversation" "$LAUNCH"'
launching.adopt(config.ClaudeConfig(command=" ".join(fake("skills")["claude"])))
settings.set_model("haiku")
settings.set_prompts("off")
pulls.append({"number": 21, "branch": "feat/z", "base": "dev", "state": "OPEN"})
def start(board, action="open", **picks):
    return pr_sessions.session_action(WORK, {"pr": "21", "action": action, **picks}, cwd=WORK, engine=engine, pulls=pulls, actions=toolbox, drivers=board)
def refused(status, **picks):
    try:
        start(board, **picks)
    except ActionError as exc:
        if exc.status == status:
            return str(exc)
        raise SystemExit("refused " + repr(picks) + " with " + str(exc.status) + " " + str(exc))
    raise SystemExit("took " + repr(picks))
turns = []
class Listening(Drivers):
    def _heard(self, session, event):
        if event.get("type") == "turn.end": turns.append(event)
        super()._heard(session, event)
def ended(count):
    """Waits for the driver to hear `count` turns end. The log runs ahead of what it heard."""
    end = time.time() + 5
    while len(turns) < count and time.time() < end:
        time.sleep(0.02)
    if len(turns) != count or settled(board.running("rocket-pr-21"), "idle") != "idle":
        raise SystemExit(str(len(turns)) + " of " + str(count) + " turns ended")
board = Listening({"claude": {"timeout": 5}})
refused(400, action="rebase", text="hello")
refused(400, action="reopen-converge", new=True)
refused(400, model="x; rm -rf /")
refused(400, mode={"permission_mode": "yolo"})
refused(400, mode={"sandbox": "read-only"})
refused(400, mode="plan")
efforts.remember_claude([], {"opus": ["low", "high"], "claude-sonnet-5-5": ["low", "high"], "haiku": []})
refused(400, effort="higher")
refused(400, action="rebase", effort="")
if started() or workflow.claude_id("21", "main"):
    raise SystemExit("a refused start left something behind")
res = start(board, text="$check the diff ", model="opus", effort="high", mode={"permission_mode": "plan"})
argv = started()[0]["argv"]
if (flag(argv, "--model"), flag(argv, "--effort"), flag(argv, "--permission-mode")) != ("opus", "high", "plan") or said(1) != ["/check the diff"]:
    raise SystemExit("started with " + repr(argv) + " and said " + repr(said()))
first = workflow.claude_id("21", "main")
ended(1)
start(board, text="and the tests", model="haiku")
if said(2)[-1] != "and the tests" or len(started()) != 1:
    raise SystemExit("a message to a running session started another: " + repr(said()))
ended(2)
start(board, text="from scratch", new=True)
if workflow.claude_id("21", "main") == first or first not in workflow.superseded_ids("21", "main") or said(3)[-1] != "from scratch":
    raise SystemExit("new went on with " + repr(workflow.claude_id("21", "main")))
board.end("rocket-pr-21")
cid = workflow.claude_id("21", "main")
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n" + json.dumps({"type": "assistant", "effort": "low", "message": {"id": "m", "model": "claude-sonnet-5-5", "content": []}}) + "\n")
refused(409, model="codex:gpt-6-luna")
start(board, text="go on")
argv = started()[-1]["argv"]
if flag(argv, "--resume") != cid or flag(argv, "--model") != "claude-sonnet-5-5" or flag(argv, "--effort") != "low" or said(4)[-1] != "go on":
    raise SystemExit("carried on with " + repr(argv) + " and said " + repr(said()))
board.end("rocket-pr-21")
start(board, text="faster", model="haiku")
if flag(started()[-1]["argv"], "--model") != "haiku" or "--effort" in started()[-1]["argv"]:
    raise SystemExit("a picked model did not win over the one it ran on, or kept a level it lacks: " + repr(started()[-1]["argv"]))
board.end("rocket-pr-21")
settings.set_effort("high")
start(board, text="think less", model="opus", effort="")
if "--effort" in started()[-1]["argv"]:
    raise SystemExit("a level put back to the agent default was kept, or became the board default: " + repr(started()[-1]["argv"]))
settings.set_effort(None)
board.end("rocket-pr-21")
def shown():
    saved = launching.saved_conversation("21", "main", WORK)
    return launching.opening_mode(pr_sessions.keep_settings(saved, board))["permission_mode"]
for picks, want in (({"mode": {"permission_mode": "plan"}}, "plan"), ({}, "plan"), ({"mode": {"permission_mode": "acceptEdits"}}, "acceptEdits"), ({}, "acceptEdits")):
    before = shown()
    start(board, text="again", **picks)
    ran = flag(started()[-1]["argv"], "--permission-mode")
    if ran != want or not picks and before != want:
        raise SystemExit("it showed " + before + " and came back in " + str(ran) + " on " + repr(picks))
    board.end("rocket-pr-21")
print("ok")'

probe "a terminal session starts on a first message too, which a running one gets pasted whole" "$LAUNCH"'
settings.set_session_view("terminal")
settings.set_prompts("off")
class Terminals(Engine):
    def __init__(self):
        super().__init__()
        self.lines, self.typed, self.pasted = [], [], []
        self.up, self.ended, self.lands = False, False, True
    def exists(self, name): return self.up
    def exited(self, name): return self.ended
    def ensure(self, pr, where, command, kind):
        started, self.up, self.ended = self.ended or not self.up, True, False
        if started: self.lines.append(command)
        return sessions.session_name(pr, kind), started
    def restart(self, pr, where, command, kind):
        self.lines.append(command)
        return sessions.session_name(pr, kind)
    def wait_until_ready(self, name, timeout): pass
    def send(self, name, text): self.typed.append(text)
    def send_prompt(self, name, text): self.pasted.append(text); return self.lands
    def screen(self, name): return "> "
def start(engine, **picks):
    return pr_sessions.session_action(WORK, {"pr": "22", "action": "open", **picks}, cwd=WORK, engine=engine, pulls=pulls, actions=toolbox, drivers=Drivers({}))
prompts = todos.state_dir() / launching.LAUNCH_PROMPTS_SUBDIR
engine = Terminals()
start(engine, text="/check 22", model="opus", mode={"permission_mode": "acceptEdits"})
line = engine.lines[0]
if "--model opus" not in line or "--permission-mode acceptEdits" not in line or "bypassPermissions" in line or engine.typed or engine.pasted:
    raise SystemExit("the line was " + line + " and typed " + repr(engine.typed))
if (prompts / "22-main.txt").read_text() != "/check 22" or "22-main.txt" not in line:
    raise SystemExit("the first message is not on the line " + line)
start(engine, text="$and now this\nand that")
if engine.pasted != ["/and now this\nand that"] or engine.typed or len(engine.lines) != 1:
    raise SystemExit("a running terminal was sent " + repr((engine.pasted, engine.typed)))
engine.lands = False
try:
    start(engine, text="lost")
    raise SystemExit("a message that did not arrive was taken as sent")
except ActionError as exc:
    if (exc.status, str(exc)) != (409, "the message did not reach the session"):
        raise SystemExit("a lost message was refused as " + repr((exc.status, str(exc))))
workflow.set_claude_id("22", "main", "5e55a0d1-0022-4abc-8def-000000000022")
engine = Terminals()
start(engine)
if "22-main.txt" in engine.lines[0] or engine.typed or engine.pasted:
    raise SystemExit("an empty start sent something: " + engine.lines[0])
# The resumed line stays in the shell history, so running it again must not send the message again.
launching.adopt(config.ClaudeConfig(command="python3 -c \"import json, sys; print(json.dumps(sys.argv[1:]))\""))
run = lambda line: json.loads(subprocess.run(["bash", "-c", line], capture_output=True, text=True, cwd=WORK).stdout)
cid = workflow.claude_id("22", "main")
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
engine = Terminals()
start(engine, text="go on\nwith the tests")
line = engine.lines[0]
held = list(prompts.glob("22-main-*.txt"))
ran, again = run(line), run(line)
if ran[-4:] != ["--resume", cid, "--", "go on\nwith the tests"] or len(held) != 1 or held[0].exists():
    raise SystemExit("the resumed line ran " + repr(ran) + " and left " + repr(held))
if again[-2:] != ["--resume", cid] or "--" in again:
    raise SystemExit("a replay of the resumed line ran " + repr(again))
engine.ended = True
start(engine, text="once more", model="haiku", mode={"permission_mode": "plan"})
ran = run(engine.lines[-1])
if (flag(ran, "--model"), flag(ran, "--permission-mode"), ran[-1]) != ("haiku", "plan", "once more") or engine.typed or engine.pasted:
    raise SystemExit("an ended session came back as " + repr(ran) + " and was sent " + repr((engine.pasted, engine.typed)))
engine = Terminals()
start(engine, text="/check 22", model="codex:gpt-6-luna", mode={"approval_policy": "never", "sandbox": "read-only"}, new=True)
line = engine.lines[0]
if "--ask-for-approval never --sandbox read-only" not in line or "-m gpt-6-luna" not in line or "--dangerously" in line:
    raise SystemExit("the Codex line was " + line)
if sorted(p.read_text() for p in prompts.glob("22-main-*.txt")) != ["$check 22"]:
    raise SystemExit("the Codex skill call was not written its way")
settings.set_session_view("agent")
print("ok")'

probe "a conversation nothing runs is read back in full without a process or a write" '
from pullman.saved_events import saved_events
cid = "5e55a0d1-0021-4abc-8def-000000000021"
said = lambda role, text, **more: {"type": role, "message": {"role": role, "content": text}, **more}
transcript(cid, [said("user", "Make it", uuid="u-1", promptId="p-1"),
    {"type": "assistant", "message": {"id": "msg_1", "model": "claude-haiku-4-5", "content": [{"type": "text", "text": "Made."}]}}])
ran = len(sent())
events = saved_events("rocket-pr-62", cid, WORK)
read = lambda events: [(e["type"], e.get("text") or e.get("status") or e.get("state")) for e in events]
if read(events) != [("message", "Make it"), ("message", "Made."), ("turn.end", "completed"), ("state", "exited")]:
    raise SystemExit("read back " + repr(read(events)))
path = agent_driver.log_path("rocket-pr-62")
if path.exists() or len(sent()) != ran:
    raise SystemExit("reading it back wrote a log or ran something")
log = agent_driver.EventLog(path)
log.append("rocket-pr-62", "message", {"turn": "p-1", "item": "u-1", "role": "user", "text": "Make it"})
log.append("rocket-pr-62", "state", {"state": "working"})
before = path.read_bytes()
events = saved_events("rocket-pr-62", cid, WORK)
if read(events)[:2] != [("message", "Make it"), ("state", "working")] or read(events)[-1] != ("state", "exited"):
    raise SystemExit("with a log: " + repr(read(events)))
if path.read_bytes() != before or [e["seq"] for e in events] != list(range(1, len(events) + 1)):
    raise SystemExit("the log was changed or the numbering broke")
long = log.append("rocket-pr-62", "tool.end", {"turn": "p-1", "item": "c-1", "kind": "command", "status": "completed", "output": "x" * 3000})
ended = next(e for e in saved_events("rocket-pr-62", cid, WORK) if e["type"] == "tool.end")
if (len(ended["output"]), ended.get("cut")) != (2000, 3000):
    raise SystemExit("a long logged output was read back as " + repr(ended)[:200])
if agent_driver.trimmed_history([long], logged=long["seq"] - 1) != [long]:
    raise SystemExit("an output the log cannot give whole was cut")
print("ok")'

probe "the last words of an exited agent wait for its stderr to be read to the end" '
import collections, threading
proc = agent_driver.start_child([sys.executable, "-c", "import sys; sys.stderr.write(\"no such conversation\\n\")"], None)
lines = collections.deque(maxlen=20)
# A busy machine schedules the reader late, well after the process has exited.
proc.wait()
threading.Timer(0.3, agent_driver.drain, args=(proc, lines)).start()
said = agent_driver.last_words(proc, lines, "it exited")
if said != "no such conversation":
    raise SystemExit("the last words were " + repr(said))
print("ok")'

NO_ZMX_PATH="$(path_without_zmx)"
export NO_ZMX_PATH
probe "without zmx the agent view opens, sends to, parks and moves driver sessions, and only a terminal launch refuses" "$LAUNCH"'
os.environ["PATH"] = os.environ["NO_ZMX_PATH"]
engine = working.backends.ZmxBackend()
working.backends.current = lambda: engine
if engine.available() or engine.live() or engine.exists("rocket-pr-7"):
    raise SystemExit("zmx is still on PATH, or a machine without it lists sessions")
launching.adopt(config.ClaudeConfig(command=" ".join(fake("turn")["claude"])))
board = Drivers({"claude": {"timeout": 5}, "codex": argvs("turn")})
pulls.append({"number": 12, "branch": "feat/y", "base": "dev", "state": "OPEN"})
def press(action, pr="12"):
    payload = {"pr": pr, "action": action}
    return pr_sessions.session_action(WORK, payload, cwd=WORK, engine=engine, pulls=pulls, actions=toolbox, drivers=board)
press("open")
press("rebase")
main = board.running("rocket-pr-12")
if main is None or said(1) != ["/rebase dev"]:
    raise SystemExit("the rebase sent " + repr(said()))
settings.set_model("codex:gpt-6-luna")
item = todos.add("Rename the flag to --fast.")
_, name = working.todo_action(WORK, {"action": "start", "id": item["id"]}, drivers=board)
if board.running(name) is None:
    raise SystemExit("the task card did not start")
working.todo_action(WORK, {"action": "park", "id": item["id"]}, drivers=board)
if board.running(name) is not None:
    raise SystemExit("park left the task session running")
settled(main, "idle")
try:
    pr_sessions.switch_view(WORK, "rocket-pr-12", "terminal", engine, board)
    raise SystemExit("a session moved to a terminal with no zmx to hold it")
except ActionError as exc:
    if str(exc) != "zmx is not installed, so the board cannot hold sessions" or board.running("rocket-pr-12") is not main:
        raise SystemExit("the move to a terminal was refused with " + str(exc))
cid = main.conversation
main.stop()
saved = launching._conversation_path(WORK, cid)
saved.parent.mkdir(parents=True, exist_ok=True)
saved.write_text(json.dumps({"cwd": str(WORK)}) + "\n")
pr_sessions.switch_view(WORK, "rocket-pr-12", "agent", engine, board)
back = board.running("rocket-pr-12")
if back is None or back.conversation != cid:
    raise SystemExit("the exited session did not resume in the agent view")
settings.set_session_view("terminal")
try:
    press("open", pr="8")
    raise SystemExit("a terminal launch went ahead without zmx")
except ActionError as exc:
    if str(exc) != "zmx is not installed, so the board cannot hold sessions":
        raise SystemExit("the terminal launch was refused with " + str(exc))
parked = pr_sessions.park_sessions(engine, lambda s: s.pr == "12" and s.kind != sessions.WORK_KIND, board)
if parked != ["rocket-pr-12"] or board.running("rocket-pr-12") is not None:
    raise SystemExit("the pull request park ended " + repr(parked))
pr_sessions.end_session(engine, "rocket-pr-12", board)
# Ending a conversation also ends a shell left under its name, which would show in its place.
import types
shell = Engine()
shell.exists = lambda name: True
board.add("rocket-pr-12", types.SimpleNamespace(state=lambda: "idle", stop=lambda hand_over: None, listener=None))
pr_sessions.end_session(shell, "rocket-pr-12", board)
if shell.killed != ["rocket-pr-12"]:
    raise SystemExit("ending the conversation left its old shell: " + repr(shell.killed))
print("ok")'

section "the recorded fixtures against the installed Codex's schema"

# Last, since it leaves the real codex on PATH for the rest of the run.
if use_real codex "the fixtures cannot be checked against its schema"; then
    schema="$PULLMAN_TEST_HOME/codex-schema"
    if ! out=$(codex app-server generate-json-schema --out "$schema" 2>&1); then
        fail "codex could not generate its schema (got: $out)"
    elif out=$(python3 "$FIXTURES/codex-schema-check.py" "$schema" "$FIXTURES"/codex-app-server/*.ndjson 2>&1) &&
        [ "$out" = ok ]; then
        pass "every fixture message is a method this Codex knows and matches its schema"
    else
        fail "the fixtures drifted from this Codex's schema: $out"
    fi

    probe "Codex lists the pr and converge checkout skills" '
root = pathlib.Path(os.environ["BOARD"]).resolve()
# An inline table, since `-c` splits a dotted key at every dot, also one inside quotes.
trust = f"projects={{{json.dumps(str(root))}={{trust_level=\"trusted\"}}}}"
driver = CodexDriver("rocket-repo-skills", home=str(ACCOUNT), timeout=10)
try:
    driver._spawn(["codex", "-c", trust, "app-server"], codex_driver.JsonLines, root)
    listed = driver._request("skills/list", {"cwds": [str(root)]})
    for name in ("pr", "converge"):
        skills = [s for entry in listed["data"] for s in entry["skills"] if s["name"] == name and s["enabled"]]
        if len(skills) != 1 or pathlib.Path(skills[0]["path"]) != root / ".agents/skills" / name / "SKILL.md":
            raise SystemExit(f"Codex did not list the checkout skill as {name}")
finally:
    driver._close()
print("ok")'
fi

finish
