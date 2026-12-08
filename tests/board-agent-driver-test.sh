#!/usr/bin/env bash
# The agent driver: the contract in docs/agent-driver.md, the per-session event log, the
# recorded Codex fixtures against the installed Codex's schema, and the Codex driver against a
# fake app-server that replays those fixtures.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "$HARNESS
$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

# Every probe shares one state directory, so a later probe is a board restarted on it.
HARNESS='
import json, os, pathlib, subprocess, sys, time
from pullman import agent_driver, agents, codex_driver, state
from pullman.agent_driver import AgentError, DECISIONS
from pullman.codex_driver import CodexDriver

home = pathlib.Path(os.environ["PULLMAN_TEST_HOME"])
state.adopt(home / "agent-state")
SCRIPTS = pathlib.Path(os.environ["FIXTURES"]) / "codex-app-server"
RECORD = home / "sent.ndjson"
TH = "0b9e6a52-3c1d-7e4f-9a2b-5c8d7e6f1a20"
T1, T3 = "0b9e6a52-4d2e-7f50-8b3c-6d9e8f7a2b31", "0b9e6a52-6f40-7172-8d5e-8f1a0b9c4d53"
CMD = "/bin/zsh -lc '"'"'just test'"'"'"

def argvs(script, refuse=False, then_exit=False):
    """Points both of the driver commands at the fake, replaying `script`."""
    RECORD.unlink(missing_ok=True)
    fake = [sys.executable, os.environ["FIXTURES"] + "/codex-app-server.py", str(SCRIPTS / (script + ".ndjson")), "--record", str(RECORD)]
    fake += ["--then-exit"] if then_exit else []
    return {"proxy_argv": fake + ["--ws"] + (["--refuse"] if refuse else []), "stdio_argv": fake, "timeout": 5}

def sent():
    return [json.loads(line) for line in RECORD.read_text().splitlines()] if RECORD.exists() else []

def request(method):
    return next(m for m in sent() if m.get("method") == method)

def answer(rpc_id):
    return next(m for m in sent() if m.get("id") == rpc_id and "method" not in m)

def wait_for(driver, what, test):
    end = time.time() + 5
    while time.time() < end:
        for event in driver.history():
            if test(event):
                return event
        time.sleep(0.02)
    raise SystemExit("never saw " + what + " in " + repr([e["type"] for e in driver.history()]))

def of(driver, kind, after=0):
    return [e for e in driver.history(after) if e["type"] == kind]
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
    {"command": "steer", "text": "faster"},
    {"command": "approve", "request": "0", "decision": "accept_session", "answers": {"q": "yes"}},
    {"command": "open", "cwd": "/work/rocket", "conversation": "codex:x"},
    {"command": "history", "after": 4},
    {"command": "set_model", "model": "codex"},
    {"command": "set_mode", "mode": {"sandbox": "read-only"}},
    {"command": "interrupt"}, {"command": "detach"}, {"command": "stop"},
):
    agent_driver.dispatch(stub, command)
want = [
    ("send", "fix it", "check"), ("steer", "faster"), ("approve", "0", "accept_session", {"q": "yes"}),
    ("open", pathlib.Path("/work/rocket"), "codex:x", None, None), ("history", 4), ("set_model", "codex"),
    ("set_mode", {"sandbox": "read-only"}), ("interrupt",), ("detach",), ("stop",),
]
if stub.calls != want:
    raise SystemExit(repr(stub.calls))
for bad in ({"command": "fly"}, {"command": "send"}, {"command": "approve", "request": "0", "decision": "maybe"}, {}):
    try:
        agent_driver.dispatch(stub, bad)
    except AgentError:
        continue
    raise SystemExit("accepted " + repr(bad))
if not isinstance(CodexDriver("rocket-pr-1"), agent_driver.AgentDriver):
    raise SystemExit("the Codex driver does not meet the AgentDriver protocol")
print("ok")'

probe "the event log numbers on across a restart, skips a torn line and refuses an unsafe name" '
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
for bad in ("../x", "", "a/b", ".hidden"):
    try:
        agent_driver.log_path(bad)
    except AgentError:
        continue
    raise SystemExit("took the session name " + repr(bad))
print("ok")'

section "the recorded fixtures against the installed Codex's schema"

if have codex "the fixtures cannot be checked against its schema"; then
    schema="$PULLMAN_TEST_HOME/codex-schema"
    if ! out=$(codex app-server generate-json-schema --out "$schema" 2>&1); then
        fail "codex could not generate its schema (got: $out)"
    elif out=$(python3 "$FIXTURES/codex-schema-check.py" "$schema" "$FIXTURES"/codex-app-server/*.ndjson 2>&1) &&
        [ "$out" = ok ]; then
        pass "every fixture message is a method this Codex knows and matches its schema"
    else
        fail "the fixtures drifted from this Codex's schema: $out"
    fi
fi

section "the Codex driver against a fake app-server"

probe "a turn through the shared daemon reports its events, an approval and the usage" '
driver = CodexDriver("rocket-pr-7", **argvs("turn"))
cid = driver.open(pathlib.Path("/work/rocket"), model="codex:gpt-6-luna", mode={"approval_policy": "on-request", "sandbox": "workspace-write"})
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
if "".join(e["text"] for e in of(driver, "message.delta")) != "I'"'"'ll run the test suite first.All 12 tests pass.":
    raise SystemExit("deltas " + repr(of(driver, "message.delta")))
start, end = of(driver, "tool.start")[0], of(driver, "tool.end")[0]
output = "".join(e["text"] for e in of(driver, "tool.output"))
if (start["kind"], start["title"]) != ("command", CMD) or (end["status"], end["exit_code"]) != ("completed", 0) or output != end["output"]:
    raise SystemExit("the tool reads " + repr((start, end, output)))
tokens, limits = of(driver, "usage")
if tokens["tokens"]["total"] != 16240 or tokens["context_window"] != 258400 or limits["limits"]["primary"]["used_percent"] != 8:
    raise SystemExit("usage " + repr((tokens, limits)))
if [(e["request"], e["decision"]) for e in of(driver, "approval.resolved")] != [(ask["request"], "accept")]:
    raise SystemExit("resolved " + repr(of(driver, "approval.resolved")))
if [e["status"] for e in of(driver, "turn.end")] != ["completed"] or driver.turn is not None:
    raise SystemExit("the turn did not end")
if [e["seq"] for e in driver.history()] != list(range(1, len(driver.history()) + 1)):
    raise SystemExit("the log is not numbered in order")
start_params, turn_params = request("thread/start")["params"], request("turn/start")["params"]
if start_params != {"cwd": "/work/rocket", "model": "gpt-6-luna", "approvalPolicy": "on-request", "sandbox": "workspace-write"}:
    raise SystemExit("thread/start " + repr(start_params))
if turn_params["input"][0]["text"] != "$check 7" or turn_params["sandboxPolicy"] != {"type": "workspaceWrite"}:
    raise SystemExit("turn/start " + repr(turn_params))
if answer(0) != {"id": 0, "result": {"decision": "accept"}} or {"pong": "are you there"} not in sent():
    raise SystemExit("sent " + repr(sent()))
proc = driver._proc
driver.detach()
if proc.poll() is None or driver.state() == "exited":
    raise SystemExit("a detach left the proxy running or ended the conversation")
meta = agent_driver.load_meta("rocket-pr-7")
if meta != {"agent": "codex", "conversation": cid, "cwd": "/work/rocket", "model": "codex:gpt-6-luna", "mode": {"approval_policy": "on-request", "sandbox": "workspace-write"}}:
    raise SystemExit("meta " + repr(meta))
print("ok")'

probe "a restarted board reattaches, logs what it missed once, and answers every kind of request" '
seen = agent_driver.EventLog(agent_driver.log_path("rocket-pr-7")).seq
driver = CodexDriver.reattach("rocket-pr-7", **argvs("resume"))
if request("thread/resume")["params"] != {"threadId": TH, "excludeTurns": True, "cwd": "/work/rocket", "model": "gpt-6-luna", "approvalPolicy": "on-request", "sandbox": "workspace-write"}:
    raise SystemExit("resumed with " + repr(request("thread/resume")))
if [m["method"] for m in sent() if m.get("method") == "thread/turns/list"] != ["thread/turns/list"]:
    raise SystemExit("read the history past the last turn the log saw end")
fresh = driver.history(after=seen)
if fresh[0]["seq"] != seen + 1:
    raise SystemExit("the log restarted its numbering")
# The reply and the turn end also arrive live while the history is on its way.
said = [(e["role"], e["text"], bool(e.get("backfill"))) for e in fresh if e["type"] == "message"]
if said != [("assistant", "The changelog has a line for the fix.", False), ("user", "Also update the changelog.", True)]:
    raise SystemExit("logged the missed messages as " + repr(said))
ends = [(e["turn"], e["status"], bool(e.get("backfill"))) for e in fresh if e["type"] == "turn.end"]
if ends != [("0b9e6a52-5e3f-7061-9c4d-7e0f9a8b3c42", "completed", False)]:
    raise SystemExit("logged the missed turn ends as " + repr(ends))
live_ends = lambda: [e for e in of(driver, "turn.end", seen) if not e.get("backfill")]
driver.send("Rename the flag to --fast.")
asks = lambda: of(driver, "approval.request", seen)
wait_for(driver, "the file approval", lambda e: e["type"] == "approval.request" and e["seq"] > seen)
change = asks()[0]
if (change["kind"], change["choices"]) != ("file_change", list(DECISIONS)) or "sandbox" not in change["reason"]:
    raise SystemExit("file change " + repr(change))
driver.approve(change["request"], "accept_session")
wait_for(driver, "the question", lambda e: e["type"] == "approval.request" and e.get("kind") == "question")
question = asks()[1]
if question["questions"][0]["options"] != ["Keep it", "Drop it"] or driver.state() != "waiting_input":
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
driver.interrupt()
wait_for(driver, "the interrupted turn", lambda e: e["type"] == "turn.end" and e["turn"] == T3)
elsewhere = asks()[3]
resolved = [(e["request"], e["decision"]) for e in of(driver, "approval.resolved", seen)]
if resolved != [(change["request"], "accept_session"), (question["request"], "accept"), (grant["request"], "accept"), (elsewhere["request"], None)]:
    raise SystemExit("resolved " + repr(resolved))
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
proc = driver._proc
driver.stop()
if driver.state() != "exited" or proc.poll() is None or of(driver, "state")[-1]["state"] != "exited":
    raise SystemExit("stop left " + driver.state())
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
for bad in (lambda: driver.set_model("opus"), lambda: driver.set_mode({"sandbox": "everywhere"}),
            lambda: driver.set_mode({"permission_mode": "plan"}), lambda: driver.open(pathlib.Path("/work/rocket"), "codex:not-an-id")):
    try:
        bad()
    except AgentError:
        continue
    raise SystemExit("accepted a bad setting")
try:
    driver.open(pathlib.Path("/work/rocket"), "codex:7f000000-0000-7000-8000-000000000000")
except AgentError as exc:
    if "no rollout found" not in str(exc):
        raise SystemExit("refused with " + str(exc))
else:
    raise SystemExit("resumed a conversation Codex does not have")
began = time.time()
try:
    driver.open(pathlib.Path("/work/rocket"))
except AgentError:
    pass
else:
    raise SystemExit("opened on an app-server that exited")
if time.time() - began > 3:
    raise SystemExit("an exited app-server was waited out instead of noticed")
print("ok")'

probe "a Codex that exits mid-conversation reads as exited, with its last words as a notice" '
driver = CodexDriver("rocket-pr-8", **argvs("turn", refuse=True, then_exit=True))
driver.open(pathlib.Path("/work/rocket"), model="codex:gpt-6-luna", mode={"approval_policy": "on-request", "sandbox": "workspace-write"})
driver.send("$check 7")
ask = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
driver.approve(ask["request"], "accept")
wait_for(driver, "the exit", lambda e: e["type"] == "state" and e["state"] == "exited")
if driver.state() != "exited" or not any(e["level"] == "error" for e in of(driver, "notice")):
    raise SystemExit("after the exit " + driver.state() + " " + repr(of(driver, "notice")))
if [e["status"] for e in of(driver, "turn.end")] != ["completed"]:
    raise SystemExit("the turn before the exit was lost")
print("ok")'

probe "a closed connection resolves its open approvals, and the next connection never reuses their keys" '
driver = CodexDriver("rocket-pr-6", **argvs("turn"))
driver.open(pathlib.Path("/work/rocket"))
driver.send("$check 7")
old = wait_for(driver, "the approval", lambda e: e["type"] == "approval.request")
driver.detach()
if [(e["request"], e["decision"]) for e in of(driver, "approval.resolved")] != [(old["request"], None)]:
    raise SystemExit("the detach left the approval open: " + repr(of(driver, "approval.resolved")))
driver = CodexDriver("rocket-pr-6", **argvs("turn"))
driver.open(pathlib.Path("/work/rocket"))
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

probe "the WebSocket handshake matches the RFC, and the reader takes every frame size, unmasks, answers a ping and stops at close" '
import types
from pullman.agent_driver import Pipe
from pullman.codex_driver import _WebSocket, ws_accept, ws_frame
if ws_accept("dGhlIHNhbXBsZSBub25jZQ==") != "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=":
    raise SystemExit("the handshake key differs from the example in RFC 6455")
server_r, client_w = os.pipe()
client_r, server_w = os.pipe()
proc = types.SimpleNamespace(stdin=os.fdopen(client_w, "wb", buffering=0), stdout=os.fdopen(client_r, "rb", buffering=0))
ws = _WebSocket(Pipe(proc))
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
print("ok")'

finish
