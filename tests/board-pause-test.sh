#!/usr/bin/env bash
# Run the real controller with a driver whose confirmations arrive on demand.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

if out=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
from types import SimpleNamespace
from unittest.mock import Mock, patch
from pullman import pause, state
from pullman.codex_driver import AgentError, CodexDriver
from pullman.drivers import Drivers
import threading
from pullman.actions.common import ActionError

class Agent:
    def __init__(self):
        self.status = "working"
        self.turn = "a"
        self.end = ""
        self.error = ""
        self.calls = []

    def state(self):
        return self.status

    def interrupt(self):
        self.calls.append("interrupt")

    def send(self, text):
        self.calls.append("continue")

def make(name, agents):
    state.adopt(state.default_dir(name))
    drivers = Mock()
    drivers.unjoined.return_value = []
    drivers.rejoining.return_value = False
    drivers.main_working.return_value = False
    drivers.interrupt_children.return_value = False
    drivers.stop_commands.return_value = False
    drivers.facts.side_effect = lambda now: {n:(d.status,0) for n,d in agents.items()}
    drivers.running.side_effect = agents.get
    drivers.pause_facts.side_effect = lambda n: (agents[n].turn, agents[n].end, set())
    drivers.turn_error.side_effect = lambda n: agents[n].error
    server = Mock()
    server.board.cache.busy.return_value = False
    server.board.issues.busy.return_value = False
    server.drivers = drivers
    server.autosend.suspend.return_value = set()
    server.autosend.cancelled.return_value = set()
    server.autosend.sending.return_value = False
    return pause.Controller(server)

with patch.object(pause.titles.haiku, "installed", return_value=True), \
     patch.object(threading, "Thread") as worker:
    pause.titles.backfill()
    pause.titles.backfill()
    worker.return_value.start.assert_called_once()
    worker.return_value.is_alive.return_value = False
    pause.titles.backfill()
    assert worker.return_value.start.call_count == 2

from pullman.actions import common
runs = state.default_dir("runs")
runs.mkdir(parents=True)
# The status file of each app run: its pid, its phase, and the phase after the stop.
files = {52:(52,"running","stopped"), 53:(53,"building","stopped"), 54:(9,"running","running"), 55:(55,"failed","failed")}
for pid, (owner, phase, _) in files.items():
    (runs/f"run-{pid}").write_text("\n".join([str(owner),*[""]*7,phase,"step"])+"\n")
tracked = {50:common.Build(gate_exit=state.default_dir("absent")/"gate.exit"), 51:common.Build(),
           **{pid:common.Build(run_status=runs/f"run-{pid}") for pid in (56,*files)}}
builds = {Mock(pid=pid,poll=Mock(return_value=None)):build for pid, build in tracked.items()}
with patch.object(common, "_detached", builds), patch.object(common.os, "killpg") as stop:
    assert common.stop_builds() and common.stop_builds()
    assert all(build["signalled"] for build in common.running_builds())
    assert [c.args[0] for c in stop.call_args_list] == list(tracked)
for pid, (owner, _, phase) in files.items():
    lines = (runs/f"run-{pid}").read_text().splitlines()
    assert (lines[0],lines[8]) == (str(owner),phase), (pid,lines)

# A run that Stop already signalled gets no second signal, and holds the pause until it exits.
from pullman.actions.runs import stop_run
(runs/"run-ios").write_text("\n".join(["57",*[""]*7,"running","step"])+"\n")
proc = Mock(pid=57,poll=Mock(return_value=None))
with patch.object(common, "_detached", {proc:common.Build(run_status=runs/"run-ios")}), \
     patch.object(common.os, "getpgid", return_value=57), patch.object(common.os, "killpg") as stop:
    stop_run(runs, ("ios",), {"platform":"ios"})
    assert common.stop_builds() and common.stop_builds()
    stop.assert_called_once_with(57, common.signal.SIGTERM)
    proc.poll.return_value = 0
    assert not common.stop_builds()

child = CodexDriver.__new__(CodexDriver)
child._meta_lock = threading.Lock()
child._running = {"active":{}, "finished":{}, "waiting":{}}
child._pending = {"1-1":(1,"item/commandExecution/requestApproval",{"threadId":"waiting"})}
child._idle_children = set()
child._commandless = set()
child._finished = {}
child._children = {"finished":("call", "parent-turn")}
finished = {"id":"turn", "status":"completed"}
child._latest_turn = Mock(side_effect=lambda c, items: finished if c=="finished" else {"id":"turn", "status":"inProgress"})
child._request = Mock()
stopping = set()
assert child.interrupt_children(stopping) and child.interrupt_children(stopping)
child._request.assert_called_once_with("turn/interrupt", {"threadId":"active", "turnId":"turn"})
del child._running["active"]
assert not child.interrupt_children(stopping)
child._request.assert_called_once()

# An ended subagent is read once, and again only after something is heard from it.
reads = lambda: [c.args[0] for c in child._latest_turn.call_args_list].count("finished")
assert reads() == 1
finished = {"id":"next", "status":"inProgress"}
child._on_notification("turn/started", {"threadId":"finished", "turn":finished})
assert child.interrupt_children(stopping) and reads() == 2
child._request.assert_called_with("turn/interrupt", {"threadId":"finished", "turnId":"next"})

# One subagent that fails does not keep the ones after it running, and a gone one is dropped.
def latest_turn(c, items):
    if c in errors:
        raise AgentError(errors[c])
    return {"id":"turn", "status":"inProgress"}
errors = {"failing":"timed out", "gone":"thread not loaded: gone"}
child._save = Mock()
child._latest_turn = latest_turn
child._running = {"failing":{}, "gone":{}, "active":{}}
child._request.reset_mock()
try:
    child.interrupt_children(set())
except AgentError as exc:
    assert str(exc) == "timed out"
else:
    raise AssertionError("the failing subagent went unreported")
child._request.assert_called_once_with("turn/interrupt", {"threadId":"active", "turnId":"turn"})
assert list(child._running) == ["failing", "active"]
child._running = {"gone":{}}
assert not child.interrupt_children(set()) and not child._running

# Commands left running are cleaned once per pause, and an empty list is not read again until
# Codex reports something from the thread.
child.thread = "main"
child._children, child._running = {"sub":("call","turn")}, {"gone":{}}
left = {"main":1, "sub":1}
refusals = {}
def terminals(method, params):
    calls.append((method.rpartition("/")[2],params["threadId"]))
    if calls[-1][0] in refusals:
        raise AgentError(refusals[calls[-1][0]])
    if params["threadId"] == "gone":
        raise AgentError("thread not found: gone")
    return {"data":[{}] * left[params["threadId"]]}
child._request = terminals
stopping, calls = set(), []
assert child.stop_commands(stopping) and child.stop_commands(stopping)
assert calls == [("list","main"),("clean","main"),("list","sub"),("clean","sub"),("list","gone"),
                 ("list","main"),("list","sub")], calls
left.update(main=0,sub=0)
calls.clear()
assert not child.stop_commands(stopping) and not child.stop_commands(stopping)
assert calls == [("list","main"),("list","sub")] and not stopping, calls
left["main"] = 1
child._on_notification("thread/name/updated", {"threadId":"main"})
calls.clear()
assert child.stop_commands(stopping) and calls == [("list","main"),("clean","main")], calls
# A subagent that got a message is checked again, even when its own thread reports nothing.
left["sub"] = 1
child._remember("sub", "turn", {})
calls.clear()
assert child.stop_commands(stopping) and calls == [("list","main"),("list","sub"),("clean","sub")], calls
# A failed read is reported and tried again. A Codex without a request does not hold the pause.
refusals["list"] = "timed out"
for _ in range(2):
    try:
        child.stop_commands(stopping)
    except AgentError as exc:
        assert str(exc) == "timed out"
    else:
        raise AssertionError("the failed read went unreported")
for method in ("list","clean"):
    refusals = {method:"Invalid request: unknown variant"}
    child._commandless.discard("main")
    assert not child.stop_commands(set())

a, b = Agent(), Agent()
b.status = "waiting_approval"
with patch.object(pause.backends, "current") as engine:
    engine.return_value.live.return_value = []
    one = make("one", {"agent":a,"question":b})
    two = make("two", {})
    one.started -= 30
    one.set("repo", True)
    assert one.report()["phase"] == "pausing" and not two.blocked()
    assert not one.report()["delayed"]
    one.tick()
    one.tick()
    assert a.calls == ["interrupt"] and not b.calls
    assert one.report()["phase"] == "pausing"
    a.status, a.end = "idle", "interrupted"
    one.tick()
    assert one.report()["phase"] == "paused"
    two.set("all", True)
    two.tick()
    assert two.report()["phase"] == "paused"
    assert make("three",{}).blocked()
    two.set("all", False)
    assert two.report()["resuming_all"]
    two.tick()
    assert not two.blocked() and one.blocked()
    one = make("one", {"agent":a,"question":b})
    one.tick()
    one.set("repo", False)
    one.tick()
    one.tick()
    assert a.calls == ["interrupt","continue"] and not b.calls
    assert one.report()["phase"] == "resuming" and one.blocked()
    from pullman.actions.work import BacklogAutosend
    auto = one.server.autosend = BacklogAutosend(one.server.drivers)
    auto.blocked = one.blocked
    auto.arm = Mock()
    auto._waits["pr-7"] = (0,threading.current_thread())
    auto._fire("pr-7")
    one.saved["queues"] = ["pr-8"]
    a.turn, a.status, a.end = "b", "working", ""
    with patch.object(pause.titles, "backfill") as backfill:
        one.tick()
        one.tick()
        backfill.assert_called_once_with()
    assert sorted(c.args[0] for c in auto.arm.call_args_list) == ["pr-7","pr-8"]
    assert not auto.suspend()
    assert one.report()["phase"] == "running" and not one.blocked()
    # The issue list is read on a thread of its own, which the pause waits for.
    reading = make("reading",{})
    reading.server.board.issues.busy.return_value = True
    reading.set("repo",True)
    reading.tick()
    assert (reading.report()["phase"],reading.report()["detail"]) == ("pausing","finishing requests")
    reading.server.board.issues.busy.return_value = False
    reading.tick()
    assert reading.report()["phase"] == "paused"
    # A turn the driver has not adopted yet is interrupted once it has.
    late = Agent()
    late.turn = None
    unadopted = make("unadopted",{"agent":late})
    unadopted.server.drivers.pause_facts.side_effect = lambda n: ("a",late.end,set())
    unadopted.set("repo",True)
    unadopted.tick()
    assert not unadopted.stopping and unadopted.report()["phase"] == "pausing"
    late.turn, late.calls = "a", []
    unadopted.tick()
    unadopted.tick()
    assert late.calls == ["interrupt"] and unadopted.stopping == {("agent","a")}
    # An idle session's commands hold the pause until they ended, and an error is shown.
    quiet = Agent()
    quiet.status = "idle"
    leftover = make("leftover",{"agent":quiet})
    leftover.server.drivers.stop_commands.side_effect = [True,AgentError("timed out"),False]
    leftover.set("repo",True)
    for phase, detail in (("pausing","agent background task"),("pausing","agent: timed out"),("paused","")):
        leftover.tick()
        assert (leftover.report()["phase"],leftover.report()["detail"]) == (phase,detail)
    # A main turn that works while its subagent waits for an answer is interrupted, and its
    # commands are left alone until it ended.
    child._task_publication = threading.Lock()
    child._channel, child._state, child._main_state = object(), "idle", "idle"
    child._publish, child._deliver = Mock(), Mock()
    child._child_states = {"sub":"waiting_approval"}
    child._settle("working")
    child._publish.assert_called_once_with("state",state="waiting_approval")
    parent = Agent()
    parent.status = "waiting_approval"
    split = make("split",{"agent":parent})
    codex = SimpleNamespace(running=lambda name: child)
    split.server.drivers.main_working.side_effect = lambda name: Drivers.main_working(codex,name)
    split.set("repo",True)
    for _ in range(2):
        split.tick()
        assert split.report()["phase"] == "pausing"
    assert parent.calls == ["interrupt"] and split.saved["turns"] == {"agent":"a"}
    split.server.drivers.stop_commands.assert_not_called()
    # A main thread that itself waits for an answer is left alone.
    child._settle("waiting_input")
    parent.end = "interrupted"
    split.tick()
    assert parent.calls == ["interrupt"] and split.report()["phase"] == "paused"
    split.server.drivers.stop_commands.assert_called_once()
    # A subagent that still waits for an answer does not keep the main turn from continuing.
    main = Agent()
    child._publish.side_effect = lambda kind, state: setattr(main,"status",state)
    child._settle("working")
    assert main.status == "waiting_approval"
    halted = make("halted",{"agent":main})
    halted.server.drivers.main_working.side_effect = lambda name: Drivers.main_working(codex,name)
    halted.server.drivers.stop_commands.return_value = False
    halted.set("repo",True)
    halted.tick()
    main.end = "interrupted"
    child._on_notification("thread/status/changed",{"threadId":"main","status":{"type":"idle"}})
    assert child._child_states == {"sub":"waiting_approval"} and main.status == "idle"
    halted.tick()
    assert halted.report()["phase"] == "paused"
    halted.set("repo",False)
    halted.tick()
    assert main.calls == ["interrupt","continue"]
    # A running turn the log lacks is looked up, then interrupted and continued like any other.
    lost = Agent()
    lost.turn, lost.end = "before", "completed"
    unlogged = make("unlogged",{"agent":lost})
    def adopt_turn(name):
        lost.turn, lost.end = "a", ""
    unlogged.server.drivers.adopt_turn.side_effect = adopt_turn
    unlogged.set("repo",True)
    unlogged.tick()
    assert not lost.calls and unlogged.report()["phase"] == "pausing"
    unlogged.tick()
    assert lost.calls == ["interrupt"] and unlogged.saved["turns"] == {"agent":"a"}
    # A turn that starts and fails after its countdown was saved leaves the queue alone.
    from pullman.actions import work
    work.sessions.adopt("rocket")
    agent_name = work.backlog_session("pr-9")
    turn = [{"type":"turn.start"},{"type":"turn.end","status":"failed"}]
    completed = {"type":"turn.end","status":"completed"}
    with patch.object(work.backlog,"load",return_value={"held":False,"items":["next"]}):
        for during in ("paused","resuming"):
            queued = make(f"queued-{during}",{})
            auto = queued.server.autosend = BacklogAutosend(queued.server.drivers,delay=60)
            auto.heard(agent_name,completed)
            queued.set("repo",True)
            queued.tick()
            assert queued.saved["queues"] == ["pr-9"] and auto.due("pr-9") is None
            for event in turn if during == "paused" else ():
                auto.heard(agent_name,event)
            queued.tick()
            saved = pause.read_state(queued.path,dict)["queues"]
            assert saved == ([] if during == "paused" else ["pr-9"]), saved
            queued.set("repo",False)
            for event in turn if during == "resuming" else ():
                auto.heard(agent_name,event)
            queued.tick()
            assert queued.report()["phase"] == "running" and auto.due("pr-9") is None
            auto.heard(agent_name,completed)
            assert auto.due("pr-9")
            auto.cancel("pr-9")
        # One cancelled while a session still resumes stays cancelled after a board restart.
        slow = Agent()
        queued = make("queued-restart",{"agent":slow})
        auto = queued.server.autosend = BacklogAutosend(queued.server.drivers,delay=60)
        auto.heard(agent_name,completed)
        queued.set("repo",True)
        queued.tick()
        slow.status, slow.end = "idle", "interrupted"
        queued.tick()
        queued.set("repo",False)
        queued.tick()
        assert queued.report()["phase"] == "resuming" and queued.saved["queues"] == ["pr-9"]
        auto.heard(agent_name,turn[0])
        queued.tick()
        restarted = make("queued-restart",{"agent":slow})
        restarted.tick()
        assert restarted.report()["phase"] == "resuming" and restarted.saved["queues"] == []
    one.set("repo",True)
    one.tick()
    a.status, a.end = "idle", "interrupted"
    one.tick()
    one.started -= 30
    one.set("repo",False)
    fresh = one.report()
    assert one.saved["turns"] and fresh["phase"] == "resuming"
    assert not fresh["manual"] and not fresh["delayed"]
    try:
        one.finish_manually()
    except ActionError as exc:
        assert exc.status == 409
    else:
        raise AssertionError("manual recovery accepted before the resume started")
    one.tick()
    one.started -= 30
    assert one.report()["manual"] and one.blocked()
    one.finish_manually()
    one.tick()
    assert not one.blocked()
    # A continuation that failed keeps its reason, and is not sent again.
    c = Agent()
    c.status, c.end = "idle", "interrupted"
    c.send = Mock(side_effect=AgentError("timed out"))
    unsent = make("unsent",{"agent":c})
    unsent.phase = "resuming"
    unsent.saved = {"turns":{"agent":"a"},"terminals":{},"queues":[]}
    with patch("builtins.print") as log:
        unsent.tick()
        unsent.tick()
    assert unsent.report()["detail"] == "agent: timed out"
    c.send.assert_called_once_with(pause.RESUMED_PROMPT)
    log.assert_called_once()
    # One that was sent and whose turn then failed shows why, and is not sent again either.
    d = Agent()
    d.status, d.end = "idle", "interrupted"
    broken = make("broken",{"agent":d})
    broken.phase = "resuming"
    broken.saved = {"turns":{"agent":"a"},"terminals":{},"queues":[]}
    broken.tick()
    assert broken.report()["detail"] == "agent"
    d.turn, d.end = "b", "failed"
    for d.error, detail in (("","agent: its turn failed"),("no credit","agent: no credit")):
        broken.tick()
        assert broken.report()["detail"] == detail
    assert d.calls == ["continue"] and broken.blocked()
    recovery = make("ended",{})
    recovery.saved = {"terminals":{"30":["live","start"],"31":["ended","old"],"32":["gone","old"]}}
    backend = engine.return_value
    backend.live.return_value = [SimpleNamespace(name=n) for n in ("live","ended","gone","other")]
    backend.exited.side_effect = lambda name: name == "ended"
    backend.launched.side_effect = lambda name: (None,{"live":30,"gone":32}[name])
    with patch.object(pause.subprocess, "run") as ps:
        ps.return_value.stdout = "bad row\n? 1 T invalid\n"
        assert pause.process_tree() is None
        ps.return_value.stdout += "30 1 T Mon Dec 21 13:00:00 2026\n"
        assert list(pause.process_tree()) == [30]
        assert ps.call_args.kwargs["env"]["TZ"] == "UTC0"
        # On Linux the start is field 22 of the process's `stat` file, after a name in parentheses.
        stat = "30 (a) b (c d) T 1 " + " ".join(str(n) for n in range(5,25))
        with patch.object(pause.Path, "read_text", return_value=stat):
            assert pause.process_tree()[30]["start"] == "22"
        with patch.object(pause.Path, "read_text", side_effect=ProcessLookupError):
            assert pause.process_tree()[30]["start"] == "Mon Dec 21 13:00:00 2026"
    with patch.object(pause.subprocess, "run", side_effect=OSError):
        pending = []
        recovery.wake_terminals(pending)
        assert pending == ["cannot read terminal processes"]
    rows = {30:dict(pid=30,ppid=1,start="start",stopped=True,dead=False)}
    with patch.object(pause,"process_tree",return_value=rows), patch.object(pause.os,"kill") as kill:
        pending = []
        recovery.wake_terminals(pending)
        assert pending == ["live"]
        kill.assert_called_once_with(30,pause.signal.SIGCONT)
        # The last signal reaches a process that no longer reads as stopped, and only once.
        rows[30]["stopped"] = False
        kill.reset_mock()
        kill.side_effect = PermissionError
        recovery.wake_terminals(pending := [])
        assert not pending and recovery.saved["terminals"] == {"30":["live","start"]}
        kill.side_effect = None
        kill.reset_mock()
        for _ in range(2):
            recovery.wake_terminals(pending)
        assert not pending and not recovery.saved["terminals"]
        kill.assert_called_once_with(30,pause.signal.SIGCONT)
    # A saved process is woken without zmx, and one whose shell is gone without that shell.
    backend.live.return_value = []
    orphans = {30:dict(rows[30],stopped=True), 34:dict(pid=34,ppid=1,start="job",stopped=True,dead=False)}
    recovery.saved["terminals"] = {"30":["live","start"],"34":["ended","job"]}
    with patch.object(pause,"process_tree",return_value=orphans), patch.object(pause.os,"kill") as kill:
        pending = []
        recovery.wake_terminals(pending)
        assert pending == ["live","ended"]
        assert [c.args for c in kill.call_args_list] == [(30,pause.signal.SIGCONT),(34,pause.signal.SIGCONT)]
    # The scheduler may delay each signal past another tick. Do not advance on send.
    backend.live.return_value = [SimpleNamespace(name="live")]
    rows[33] = dict(pid=33,ppid=30,start="job",stopped=False,dead=False)
    recovery.saved = {"terminals":{}}
    with patch.object(pause,"process_tree",return_value=rows), patch.object(pause.os,"kill") as kill:
        for resume, pid in [(False,30),(False,33),(True,33),(True,30)]:
            for _ in range(2):
                pending = []
                (recovery.wake_terminals if resume else recovery.terminals)(pending)
                assert pending == ["live"]
                kill.assert_called_once_with(pid,pause.signal.SIGCONT if resume else pause.signal.SIGSTOP)
                kill.reset_mock()
            rows[pid]["stopped"] = not resume
    # A pause cancelled before its stop took effect still sends the signal that discards the stop.
    early = make("early",{})
    early.set("repo",True)
    with patch.object(pause,"process_tree",return_value=rows), patch.object(pause.os,"kill") as kill:
        early.tick()
        assert not rows[30]["stopped"] and early.saved["terminals"] == {"30":["live","start"]}
        early.set("repo",False)
        early.tick()
        assert [c.args for c in kill.call_args_list] == [(30,pause.signal.SIGSTOP),(30,pause.signal.SIGCONT)]
        assert early.report()["phase"] == "running" and not early.path.exists()
    # A process the board may not signal does not keep the next session running.
    backend.live.return_value = [SimpleNamespace(name=n) for n in ("live","gone")]
    rows[32] = dict(pid=32,ppid=1,start="next",stopped=False,dead=False)
    recovery.saved = {"terminals":{}}
    def refuse(pid, sig):
        if pid == 30:
            raise PermissionError
    with patch.object(pause,"process_tree",return_value=rows), \
         patch.object(pause.os,"kill",side_effect=refuse) as kill:
        pending = []
        recovery.terminals(pending)
        assert pending == ["live","live: cannot signal process 30","gone"], pending
        assert [c.args[0] for c in kill.call_args_list] == [30,32]
        assert recovery.saved["terminals"] == {"32":["gone","next"]}
    # A request or an account move can still be typing, so its terminal stops only after it.
    typing = make("typing",{})
    typing.set("repo",True)
    backend.live.return_value = [SimpleNamespace(name="gone")]
    with patch.object(pause,"process_tree",return_value=rows), patch.object(pause.os,"kill") as kill:
        typing.active = 1
        typing.tick()
        typing.active = 0
        assert pause.account_moves.claim("gone")
        typing.tick()
        kill.assert_not_called()
        assert typing.report()["detail"] == "finishing requests"
        pause.account_moves.release("gone")
        typing.tick()
        kill.assert_called_once_with(32,pause.signal.SIGSTOP)
    # A failure that repeats is logged once, and again after a tick that worked.
    failing = make("failing",{})
    failing.wake = Mock()
    failing.server.closed.is_set.side_effect = [False]*4 + [True]
    failing.tick = Mock(side_effect=[OSError("full"),OSError("full"),None,OSError("full")])
    with patch("builtins.print") as log:
        failing.watch()
    assert [c.args[0] for c in log.call_args_list] == ["board: pause failed: OSError: full"]*2
    for scope,value in (("repo",1),("all","false"),("other",True)):
        try:
            one.set(scope,value)
        except ActionError:
            continue
        raise AssertionError("invalid pause accepted")
PY
); then
    pass "each scope persists and waits for interruption and continuation acknowledgements"
else
    fail "pause controller: $out"
fi

restarted=$(mktemp)
cat >"$restarted" <<'PY'
import os, subprocess, sys, time
from pullman import config, restart, state, workflow
from pullman.actions import common
from pullman.actions.gate import start_gate

root = state.default_dir("restarted")
state.adopt(root)
if len(sys.argv) == 1:
    app = subprocess.Popen(["sleep","30"],start_new_session=True)
    status = root / "run-app"
    status.write_text("\n".join([str(app.pid),*[""]*7,"running","step"])+"\n")
    common._detach(app,run_status=status)
    # The gate's command cleans up for a moment after SIGTERM.
    command = """bash -c 'trap "sleep .5; touch cleaned; exit" TERM; touch ready; sleep 30 & wait'; touch after"""
    start_gate({"pr":8}, root, config.GateConfig(run=command))
    for _ in range(200):
        if (root / "ready").exists():
            break
        time.sleep(.05)
    else:
        raise AssertionError("the gate's command never started")
    other = subprocess.Popen(["sleep","30"],start_new_session=True)
    os.execve(sys.executable, [sys.executable,__file__,str(app.pid),str(other.pid)], restart.environment("token"))
restart.adopt()
app, other = map(int, sys.argv[1:])
gate = workflow._load("8")["gate"]
try:
    assert restart.BUILDS_ENV not in os.environ
    assert {b["pid"] for b in common.running_builds()} == {app,gate["pid"]}
    assert workflow._gate_state(gate) == "running"
    # The signalled gate still cleans up, so no second one may start beside it.
    assert common.stop_builds() and workflow._gate_state(gate) == "running"
    for _ in range(100):
        if not common.stop_builds():
            break
        time.sleep(.05)
    else:
        raise AssertionError("the builds still run")
    assert (root / "cleaned").exists() and not (root / "after").exists()
    # Its result no longer depends on the pid, which another process can take over.
    assert workflow._gate_state({**gate,"pid":os.getpid()}) == "stopped"
    assert (root / "run-app").read_text().splitlines()[8] == "stopped"
    for pid in (app,gate["pid"]):
        try:
            os.kill(pid,0)
        except ProcessLookupError:
            continue
        raise AssertionError(f"{pid} was not reaped")
    os.kill(other,0)
finally:
    os.kill(other,9)
print("ok")
PY
out=$(PYTHONPATH="$BOARD" python3 "$restarted" 2>&1)
if [ "$out" = "ok" ]; then
    pass "a board that restarted in place still stops the builds it started before"
else
    fail "builds after a restart: $out"
fi

if out=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import http.client, json, os, threading, time, urllib.request, urllib.error
from unittest.mock import Mock, patch
from urllib.parse import urlencode
from pullman import config, server, state
from pullman.snapshot import Board
from pullman.agent_driver import EventLog, log_path
from pullman.drivers import Drivers, lost_path
from pullman import labels, opened_prs, sessions, work_stage

root = state.default_dir("test")
state.adopt(root)
cfg = root / "board.toml"
cfg.write_text(f'name = "test"\n[[pools]]\nkind = "slots"\nname = "lanes"\ndir = "{root / "slots"}"\ntotal = 1\n')
board = Board(config.load(str(cfg)))
httpd = server.serve(board, 0)
threading.Thread(target=httpd.serve_forever,daemon=True).start()

def call(route="pause", data=None, code=200):
    req = urllib.request.Request(httpd.url.split("?")[0]+"api/"+route,
        headers={"X-Board-Token":httpd.token,"Content-Type":"application/json"},
        data=None if data is None else json.dumps(data).encode())
    try:
        with urllib.request.urlopen(req,timeout=5) as reply:
            assert reply.status == code
            return json.load(reply)
    except urllib.error.HTTPError as e:
        assert e.code == code, (e.code, e.read())

def pr_file():
    """Returns the reply for a pull request's video, and the activity while it was read and sent."""
    seen, send = [], server.BoardHandler._send_file
    def blob(*_args):
        seen.append(("read",httpd.pause.active))
        return b"clip"
    def sending(handler, *args):
        seen.append(("sent",httpd.pause.active))
        send(handler,*args)
    with patch.object(board,"github",Mock(blob=blob)), patch.dict(board.features,{"github":True}), \
         patch.object(server.BoardHandler,"_send_file",sending):
        kept = http.client.HTTPConnection("127.0.0.1",httpd.server_address[1],timeout=5)
        kept.request("GET","/api/pr-file?number=2&path=clip.mp4&blob=b1",headers={"X-Board-Token":httpd.token})
        reply = kept.getresponse()
        body = reply.read()
        kept.close()
    return reply.status, body, seen

def wait(phase):
    for _ in range(60):
        seen = call()
        if seen["phase"] == phase:
            return
        time.sleep(.1)
    raise AssertionError(seen)

try:
    import subprocess, sys
    from pullman.actions.common import _detach
    build = subprocess.Popen([sys.executable,"-c","import time;time.sleep(30)"],start_new_session=True)
    _detach(build)
    from pullman import workflow
    from pullman.actions.gate import start_gate
    start_gate({"pr": 7}, root, config.GateConfig(run="sleep 30"))
    gate = workflow._load("7")["gate"]
    call(data={"scope":"repo","paused":"yes"},code=400)
    # Only the GitHub read holds up a pause, since a video left open is never sent to its end.
    assert pr_file() == (200,b"clip",[("read",1),("sent",0)])
    with httpd.pause.activity() as admitted:
        assert admitted
        call(data={"scope":"all","paused":True})
        assert call()["phase"] == "pausing"
        call("todo",{"action":"add","prompt":"must never run"},409)
    wait("paused")
    from pullman.actions import haiku, whats_left
    with patch.object(haiku, "installed", return_value=True):
        try:
            whats_left._ask("paused", "haiku")
        except haiku.Paused as exc:
            assert exc.status == 409
        else:
            raise AssertionError("paused request reported as a Claude reply")
    from pullman.actions import categories
    card = dict(id="one",prompt="test",title="",auto_title="",placed=False,category=None)
    choices = [dict(id="x",name="Testing",note="")]
    with patch.object(categories.settings,"categories",return_value=choices), \
         patch.object(haiku,"installed",return_value=True):
        categories._file([card])
    assert (root / categories.DEFERRED).exists()
    assert build.poll() is not None
    assert workflow._gate_state(gate) == "stopped"
    def stream(handler, query):
        handler._json(200, {"active":httpd.pause.active})
    with patch.dict(server.BoardHandler.GET_ROUTES, {"/api/term":stream}):
        assert call("term") == {"active":0}
    call("term/input",{},409)
    status, _, seen = pr_file()
    assert (status,seen) == (409,[]), (status,seen)
    with patch.dict(server.BoardHandler.POST_ROUTES, {"/api/restart":stream}):
        assert call("restart",{}) == {"active":0}
    # Neither starts work, and the terminal stays readable.
    for route in ("term/resize","clipboard"):
        with patch.dict(server.BoardHandler.POST_ROUTES, {"/api/"+route:stream}):
            assert call(route,{}) == {"active":0}
    assert call("state")["project"]["name"] == "test"
    held = call("state")
    assert held["pause"]["phase"] == "paused"
    with patch.object(httpd,"last_state",{**httpd.last_state,"now":5.0}):
        later = call("state")
    assert abs(later["now"] - time.time()) < 60 and later["panels"] == held["panels"]
    # New task attaches files on the open board even when another repo will run the task.
    with patch("pullman.platforms.read_clipboard",return_value=([],(b"picture","png"))):
        shot, = call("clipboard/files",{"store":False})["paths"]
    assert state.stored_drop(shot).read_bytes() == b"picture"
    # A browser upload can be larger than a JSON request. Read it all on the kept connection.
    kept = http.client.HTTPConnection("127.0.0.1",httpd.server_address[1],timeout=5)
    token = {"X-Board-Token":httpd.token}
    data = b"x"*200000
    kept.request("POST","/api/drop?name=a.png",data,{**token,"Content-Type":"application/octet-stream"})
    reply = kept.getresponse()
    assert reply.status == 200 and not reply.will_close, reply.read()
    path = json.load(reply)["path"]
    kept.request("GET","/api/drop?"+urlencode({"path":path}),headers=token)
    reply = kept.getresponse()
    assert (reply.status,reply.read()) == (200,data)
    kept.close()
    assert call()["phase"] == "paused"
    call("todo",{"action":"add","prompt":shot},409)
    call("term/paste",{"text":shot},409)
    name = sessions.session_name(2)
    session = sessions.Session(name=name,pr="2",kind="main",touched=0)
    # The session has no log yet, so the route itself answers that the output is gone.
    call(f"agent/output?session={name}&seq=1",code=404)
    with patch("pullman.workflow_poll.poll", side_effect=AssertionError), \
         patch.object(httpd.drivers, "unjoined", return_value=[session]):
        cold = call("workflow")
        assert cold["agent_sessions"][name]["view"] == "agent"
        assert cold["pr_sessions"]["2"] == ["main"]
        # A failed read of the terminals is an error, never an answer without their sessions.
        with patch("pullman.workflow_poll.backends") as engine:
            engine.current.return_value.live.side_effect = sessions.SessionError("no answer")
            call("workflow",code=409)
    # The snapshot a paused restart keeps can predate the rejoin of its sessions.
    from pullman import snapshot
    card_session = sessions.Session(name=sessions.session_name("card9","work"),pr="card9",kind="work",touched=0)
    # It can also predate a card that a request admitted before the pause added.
    assert not httpd.last_state["todos"] and not httpd.last_state["trash"]
    with patch.object(board,"work_cards",side_effect=lambda: [{"id":"card9","session":card_session.name}]), \
         patch.object(snapshot.todos,"recently_removed",side_effect=lambda: [{"id":"old","session":card_session.name}]), \
         patch.object(snapshot,"SESSIONS_LIVE_SECONDS",0):
        for joining, live, running, unknown in (([card_session],[],False,True),
                                                ([],[card_session],True,False),([],[],False,False)):
            with patch.object(httpd.drivers,"unjoined",return_value=joining), \
                 patch.object(httpd.drivers,"live",return_value=live):
                seen = call("state")
            assert [i["id"] for i in seen["todos"] + seen["trash"]] == ["card9","old"], seen
            for item in seen["todos"] + seen["trash"]:
                assert (item["running"],item["session_unknown"]) == (running,unknown), seen["todos"]
    task, lost = sessions.session_name("card1","work"), sessions.session_name("card2","work")
    review = sessions.session_name(4,"review")
    ask = {"kind":"command","at":5,"text":"Run it?"}
    workflow.set_claude_id("card1","work","conv")
    lost_path().write_text(json.dumps({lost:"gone",name:"gone",task:"gone"}))
    cards = [{"id":"card1","session":task}]
    saved = {"pulls":[{"number":3,"title":"Three"}]}
    held = {task:("waiting_approval",90.0),review:("waiting_approval",90.0)}
    with patch("pullman.workflow_poll.poll", side_effect=AssertionError), \
         patch.object(httpd,"last_state",saved), \
         patch.object(board,"work_cards",return_value=cards), \
         patch.object(labels,"pull_requests",return_value=["3"]), \
         patch.object(httpd.drivers,"unjoined",return_value=[session]), \
         patch.object(httpd.drivers,"asked",return_value=ask), \
         patch.object(httpd.drivers,"facts",return_value=held):
        cold = call("workflow")
    assert cold["work_folded"] == {"card1":["3"]}, cold
    assert cold["work_attention"].keys() == {"card1"}, cold
    assert cold["work_choosing"] == {"card1":ask}, cold
    assert cold["work_lost"] == {"card2":"gone"}, cold
    assert json.loads(lost_path().read_text()).keys() == {lost,name}
    assert cold["work_cards"]["card1"]["prs"][0]["number"] == 3, cold
    for pr, kind in (("3","work"),("4","review")):
        assert cold["workflow"][pr]["choosing"] == {**ask,"session":kind}, cold
        assert cold["workflow"][pr]["attention"], cold
    answered = sessions.session_name("card3","work")
    plan = {"phase":"awaiting-approval","owner_pid":os.getpid(),"at":10}
    for card_id in ("card1","card3"):
        stamp = work_stage.stamp_path(workflow.directory(),card_id)
        stamp.parent.mkdir(parents=True,exist_ok=True)
        stamp.write_text(json.dumps(plan))
    cards.append({"id":"card3","session":answered})
    held = {n:("waiting_input",90.0) for n in (task,answered)}
    with patch("pullman.workflow_poll.poll", side_effect=AssertionError), \
         patch.object(httpd,"last_state",{}), \
         patch.object(board,"work_cards",return_value=cards), \
         patch.object(opened_prs,"counts",return_value={"card3":{"answered_at":20}}), \
         patch.object(httpd.drivers,"facts",return_value=held):
        cold = call("workflow")
    assert cold["work_waits"] == {"card1":{"plan":True}}, cold
    # A session the pause interrupted reads as waiting only when it also asks something, and a
    # finished pull request stays on its card.
    merged = {"8":{"number":8,"title":"Eight","state":"MERGED"}}
    for turns, status, waits in ((set(),"idle",True),({task,name},"idle",False),({task,name},"waiting_input",True)):
        with patch("pullman.workflow_poll.poll", side_effect=AssertionError), \
             patch.object(httpd,"last_state",{}), \
             patch.object(httpd,"last_workflow",{}), \
             patch.object(httpd.pause,"interrupted",return_value=turns), \
             patch.object(board,"work_cards",return_value=cards), \
             patch.object(board,"finished_prs",return_value=merged) as finished, \
             patch.object(labels,"pull_requests",return_value=["8"]), \
             patch.object(httpd.drivers,"facts",return_value={n:(status,90.0) for n in (task,name)}):
            cold = call("workflow")
        assert ("card1" in cold["work_attention"]) == ("card1" in cold["work_waits"]) == waits, (status,cold)
        assert bool((cold["workflow"].get("2") or {}).get("attention")) == waits, (status,cold)
        assert finished.call_args.args[0] == {"8"}, finished.call_args
        assert cold["work_cards"]["card1"]["prs"] == [{"number":8,"title":"Eight","state":"merged"}], cold
    # A board restarted while paused reads what its cards opened from the last scan on disk.
    held = {"opened-prs":{"card1":{"3":[[10,20]]}},"work-facts":{"card1":{"said":"Done."}}}
    for key, value in held.items():
        board.cache._save_disk(key,value,1)
        board.cache._entries.pop(key,None)
    with patch("pullman.workflow_poll.poll", side_effect=AssertionError), \
         patch.object(httpd,"last_state",{"pulls":[{"number":3,"title":"Three","created_ts":15}]}), \
         patch.object(httpd,"last_workflow",{}), \
         patch.object(board,"work_cards",return_value=cards), \
         patch.object(httpd.drivers,"facts",return_value={task:("idle",90.0)}):
        cold = call("workflow")
    assert cold["work_folded"] == {"card1":["3"]}, cold
    assert cold["work_cards"]["card1"]["stage"] == "review", cold
    assert cold["work_cards"]["card1"]["facts"] == {"said":"Done."}, cold
    with patch("pullman.workflow_poll.maintain", side_effect=AssertionError), \
         patch.object(httpd.drivers,"live",return_value=[session]), \
         patch.object(httpd.drivers,"facts",return_value={name:("idle",0.0)}), \
         patch.object(httpd.drivers,"describe",return_value={"view":"agent","agent":"claude"}):
        assert call("workflow")["agent_sessions"][name]["agent"] == "claude"
        assert [s["name"] for s in call("sessions?pr=2")["sessions"]] == [name]
        assert "resumable" in call("resumable?pr=2")
        assert call("artifacts?pr=2") == {"files":[]}
        listed = root.resolve() / "artifacts" / name / "notes.md"
        listed.parent.mkdir(parents=True)
        listed.write_bytes(b"listed")
        assert [f["path"] for f in call("artifacts?pr=2")["files"]] == [str(listed)]
        for shown, body in ((listed,b"listed"),(state.store_drop("a.txt",[b"upload"]),b"upload")):
            kept = http.client.HTTPConnection("127.0.0.1",httpd.server_address[1],timeout=5)
            kept.request("GET","/api/artifact?"+urlencode({"pr":2,"path":shown}),headers=token)
            reply = kept.getresponse()
            assert (reply.status,reply.read()) == (200,body), shown
            kept.close()
        assert call("history")["events"] == []
        # A session and a card whose start finished after the last poll show over its answer.
        kept = {"attention":4.0,"choosing":{"at":4},"work_session":"running"}
        cached = {"pins":["9"],"workflow":{"2":{"gate":"passed"},"7":{"gate":"running","gate_stale":True,**kept}},"agent_sessions":{},"pr_sessions":{},
                  "work_cards":{"card1":{"stage":"kept"}},"work_waits":{"card1":{"verdict":"failed"}},
                  "work_background":["card1"],"work_attention":{},"work_choosing":{}}
        httpd.last_workflow = json.loads(json.dumps(cached))
        with patch.object(board,"work_cards",return_value=cards), \
             patch.object(httpd,"last_state",{**httpd.last_state,"pulls":[{"number":7,"title":"Seven"}]}):
            seen = call("workflow")
            # An agent that stopped for the pause does not change what the cards wait on.
            with patch.object(httpd.drivers,"facts",return_value={task:("waiting_approval",90.0)}), \
                 patch.object(httpd.attention,"waiting_since",return_value=5.0):
                waits = call("workflow")
        assert waits["work_attention"] == waits["work_choosing"] == {}, waits
        assert seen["agent_sessions"][name]["agent"] == "claude", seen
        assert seen["pr_sessions"] == {"2":["main"]}, seen
        assert seen["work_cards"]["card1"] == {"stage":"kept"} and "card3" in seen["work_cards"], seen
        assert seen["work_waits"] == {"card1":{"verdict":"failed"}}, seen
        assert seen["workflow"]["2"] == {"gate":"passed"} and "9" in seen["pins"], seen
        # The gate the pause stopped reads so, and the rest of its entry stays.
        stopped = {"gate":"stopped","gate_sha":gate.get("sha"),"gate_log":gate["log"]}
        assert seen["workflow"]["7"] == {**kept,**stopped}, seen
        assert seen["work_background"] == ["card1"] and httpd.last_workflow == cached, seen
    assert not board.cache.get("network",0,lambda: 42).value
    filed = threading.Event()
    with patch.object(server.titles,"backfill"), \
         patch.object(categories.settings,"categories",return_value=choices), \
         patch.object(categories.todos,"load",return_value=[dict(card,id="other"),card]), \
         patch.object(categories.todos,"file_unsorted",side_effect=lambda *args: filed.set()) as store, \
         patch.object(haiku,"installed",return_value=True), \
         patch.object(haiku,"ask",return_value="1: Testing") as ask:
        call(data={"scope":"all","paused":False})
        wait("running")
        assert filed.wait(3)
        with categories._filing:
            assert not (root / categories.DEFERRED).exists()
        store.assert_called_once_with("one","x",categories.unsorted)
        assert ask.call_count == 1
    assert board.cache.get("network",0,lambda: 42).value == 42
    drivers = Drivers()
    log = EventLog(log_path(name))
    log.append(name,"turn.start",{"turn":"a"})
    from pullman.claude_driver import ClaudeSession
    agent = ClaudeSession.__new__(ClaudeSession)
    agent._runs, agent._task_items = {}, {}
    agent._listed = [{"task_id":"bg"}]
    agent._control = Mock()
    log.append(name,"tasks",{"tasks":[{"item":None,"task_id":"bg"}]})
    target, = drivers.pause_facts(name)[2]
    agent.stop_task(target)
    agent._control.assert_called_once_with({"subtype":"stop_task","task_id":"bg"})
    log.append(name,"tasks",{"tasks":[{"item":"i","task_id":"bg"}]})
    assert drivers.pause_facts(name)[2] == {target}
    log.append(name,"tasks",{"tasks":[{"item":"i"}]})
    log.append(name,"workflow",{"status":"running","run":"r","item":"w"})
    assert drivers.pause_facts(name) == ("a","",{"i","w"})
    log.append(name,"turn.end",{"turn":"a","status":"interrupted"})
    log.append(name,"tasks",{"tasks":[]})
    log.append(name,"workflow",{"status":"completed","run":"r","item":"w"})
    assert drivers.pause_facts(name) == ("a","interrupted",set())
    # The commands of a Codex conversation are ended by `stop_commands`, not one by one.
    from pullman.codex_driver import CodexDriver
    log.append(name,"tasks",{"tasks":[{"item":"i"}]})
    with patch.dict(drivers._drivers,{name:CodexDriver.__new__(CodexDriver)}):
        assert drivers.pause_facts(name)[2] == set()
    assert drivers.pause_facts(name)[2] == {"i"}
    log.append(name,"tasks",{"tasks":[]})
    # A restart of the agent's process keeps the turn, even one that never logged its end.
    for turn in ("a","b"):
        for event in ("exited","starting","idle"):
            log.append(name,"state",{"state":event})
        assert drivers.pause_facts(name) == (turn,"interrupted",set())
        log.append(name,"turn.start",{"turn":"b"})
        assert drivers.pause_facts(name) == ("b","",set())
    log.append(name,"turn.end",{"turn":"b","status":"failed","error":"no credit"})
    assert drivers.turn_error(name) == "no credit"
    log.append(name,"turn.start",{"turn":"c"})
    assert drivers.turn_error(name) == ""
    # A turn cut off by a lost connection can continue once the pause ends.
    log.append(name,"turn.end",{"turn":"c","status":"failed","error":"gone","lost":True})
    assert drivers.pause_facts(name)[:2] == ("c","interrupted") and not drivers.turn_error(name)
finally:
    if build.poll() is None:
        build.terminate()
        build.wait()
    httpd.shutdown()
    httpd.server_close()
    board.close()
PY
); then
    pass "the server drains requests, refuses new work, keeps cached views and tracks background activity"
else
    fail "pause API: $out"
fi

if out=$(page_js - --search 'b/rocket/?x=1' 2>&1 <<'JS'
(async () => {
  const check = (ok, msg) => { if (!ok) throw new Error(msg); };
  HOST_BOARDS = [{ name: "rocket", running: true }, { name:"web", running:true, hidden:true }];
  const records = {rocket:{repo:false,all:true,phase:"paused"}, web:{repo:true,all:true,phase:"pausing",detail:"agent"}};
  fetchWithin = async url => ({ok:true, json:async () => records[url.split("/")[2]]});
  schedulePauses = () => {};
  drawPauses = () => {};
  await readPauses();
  check(pauseButton("rocket",true).includes("Pausing…"),"hidden board outstanding");
  records.web.phase = "paused";
  await readPauses();
  check(pauseButton("rocket",true).includes("Resume all"),"paused");
  records.rocket = {repo:false,all:false,phase:"resuming",resuming_all:true};
  records.web.all = false;
  await readPauses();
  check(pauseButton("rocket",true).includes("Resuming…"),"resume waits");
  check(!pauseButton("rocket").includes("<button"),"no pause during resume");
  records.rocket.phase = "running";
  records.rocket.resuming_all = false;
  await readPauses();
  check(pauseButton("rocket",true).includes("Pause all"),"running");
  check(pauseButton("web").includes("Resume web"),"still held");
  PAUSE_GROUP = "resuming";
  records.web = {repo:true,all:false,phase:"pausing",delayed:true};
  await readPauses();
  check(pauseButton("web").includes("Cancel pause"),"individual pause can be cancelled");
  PAUSE_GROUP = "resuming";
  records.web = null;
  await readPauses();
  check(pauseButton("rocket",true).includes("Pause all"),"missing board cannot trap resume");
  check(pauseButton("rocket").includes("Pause rocket"),"repo controls available");
  needCount = () => ({n:0, stopped:false, working:1});
  const web = {name:"web", running:true};
  const dotted = () => [segment({board:web}, new Set()), repoMarks(web)].map(html => html.includes("sdot run")).join();
  PAUSES.delete("web");
  await readPauses();
  check(PAUSES.get("web").missing && dotted() === "true,true","a board that never answered keeps its dot on its tab and in the lists");
  records.web = {repo:true,all:false,phase:"paused"};
  await readPauses();
  check(dotted() === "false,false","a paused board has no dot on its tab or in the lists");
})().catch(e => { throw e; });
JS
); then
    pass "the master control waits for hidden boards and keeps individual holds"
else
    fail "pause controls: $out"
fi

if out=$(page_js "$FIXTURES/page-nodes.js" - 2>&1 <<'JS'
const check = (ok, msg) => { if (!ok) throw new Error(msg); };
const box = document.byId.set("pause-controls", new Node("DIV")).get("pause-controls");
const buttons = () => box.querySelectorAll("button").map(b => b.dataset.scope).join(" ");
drawPauses();
check(!box.firstChild, "no control leaves the box empty");
PAUSES.set("", { repo: true, phase: "pausing", delayed: true });
drawPauses();
check(buttons() === "repo all", "a delayed pause can be cancelled");
const cancel = box.querySelectorAll("button")[0];
PAUSES.set("", { repo: true, phase: "paused" });
drawPauses();
check(buttons() === "repo all", "a paused repo can be resumed");
check(cancel.dataset.scope === "repo", "Cancel pause never becomes the button for every repo");
JS
); then
    pass "a control that goes away never turns into the one beside it"
else
    fail "pause control redraw: $out"
fi

if out=$(page_js "$FIXTURES/page-nodes.js" - --search 'b/rocket/?x=1' 2>&1 <<'JS'
const check = (ok, msg) => { if (!ok) throw new Error(msg); };
const segs = document.byId.set("repo-segs", new Node("DIV")).get("repo-segs");
HOST_BOARDS = [{ name: "rocket", running: true }, { name: "web", running: true }];
const reads = (phase, detail = "") => {
  for (const name of ["rocket", "web"]) PAUSES.set(name, { repo: phase !== "running", phase, detail, delayed: true });
  drawSysbar();
};
const press = i => segs.children[i].querySelectorAll("button").find(b => b.dataset.pause).focus();
const focused = () => document.activeElement;
for (const [i, name] of ["rocket", "web"].entries()) {
  reads("running");
  press(i);
  const before = focused();
  TAB_CARD.dismissed = name;
  reads("paused");
  check(focused() && focused() !== before && focused().dataset.pause === name, `${name} keeps the focus on its pause button`);
  reads("pausing", "agent");
  check(focused() && focused().dataset.scope === "repo", `${name} keeps it while the control remains`);
  for (const p of PAUSES.values()) p.delayed = false;
  drawSysbar();
  check(focused() === segs.children[i], `${name} takes the focus once its control is gone`);
  check(TAB_CARD.dismissed === name, "its dismissed card stays shut");
}
document.activeElement = null;
reads("running");
check(!focused(), "a redraw never takes a focus the tabs did not have");
JS
); then
    pass "a redraw of the tabs keeps the focus on the control that had it, or on its tab"
else
    fail "tab focus: $out"
fi

if use_real zmx "terminal pause needs a private session"; then
    if out=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import shlex, time
from unittest.mock import Mock
from pullman import backends, pause, sessions, state

root = state.default_dir("terminal")
state.adopt(root)
sessions.adopt("terminal")
engine = backends.current()
name = sessions.session_name(7)
other = "other-pr-7"
s = Mock()
ctrl = pause.Controller(s)
ctrl.saved = {"terminals":{}}

def start(session):
    path = root / session
    engine.create(session,root, "echo $$ > "+shlex.quote(str(path))+"; exec sleep 90")
    for _ in range(80):
        if path.exists() and path.read_text().strip():
            return int(path.read_text())
        time.sleep(.1)
    raise AssertionError(session)

try:
    pid, outside = start(name), start(other)
    for resume in [False,True]:
        for _ in range(20):
            pending = []
            (ctrl.wake_terminals if resume else ctrl.terminals)(pending)
            if not pending:
                break
            time.sleep(.1)
        rows = pause.process_tree()
        assert not pending and rows[pid]["stopped"] != resume, (pid,rows.get(pid),pending)
        assert not rows[outside]["stopped"]
        assert not backends.current().exited(name), (resume,pid,rows[pid])
finally:
    ctrl.wake_terminals([])
    engine.kill(name)
    engine.kill(other)
PY
    ); then
        pass "a real terminal stops and continues without touching another board"
    else
        fail "terminal pause: $out"
    fi
fi
finish
