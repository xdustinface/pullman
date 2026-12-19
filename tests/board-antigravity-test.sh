#!/usr/bin/env bash
# Google sessions exercise the driver's real pipe with a scripted agent in a private home.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "$0")/lib.sh"

if PYTHONPATH="$BOARD" python3 - <<'PY'
import os, sys, time
from pathlib import Path
from pullman import state
from pullman.drivers import Drivers
from pullman.agent_driver import log_path, EventLog
from pullman.agent_driver import AgentDriver, AgentError
from pullman.antigravity_driver import AntigravityDriver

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

for case, reason in [("missing", "Neon"), ("refused", "Neon"), ("auth", "sign in")]:
    d = make(case)
    try:
        d.open(home)
        raise AssertionError("should have failed")
    except AgentError as exc:
        assert reason in str(exc) and "private detail" not in str(exc), exc
    finally:
        d.stop()

for case in ("allow", "deny", "cancel", "exit", "invalid"):
    d = make(case)
    try:
        cid = d.open(home)
        assert cid == "antigravity:conv-17"
        d.send("test")
        if case in ("exit", "invalid"):
            wait(d, "exited")
            end = next(e for e in d.history() if e["type"] == "turn.end")
            assert end["status"] == "failed" and end["error"] == "Antigravity disconnected", end
            continue
        wait(d, "waiting_approval")
        ask = next(e for e in d.history() if e["type"] == "approval.request")
        assert set(ask["choices"]) == {"accept", "decline", "cancel"}
        try:
            d.approve(ask["request"], "accept_session")
            raise AssertionError("permanent grants cannot mean allow for this session")
        except AgentError:
            pass
        if case == "cancel":
            d.interrupt()
        else:
            d.approve(ask["request"], "accept" if case == "allow" else "decline")
        wait(d, "idle")
        events = d.history()
        assert [e["text"] for e in events if e["type"] == "message"] == ["test", "Hello there"]
        assert sum(e["type"] == "approval.resolved" for e in events) == 1
        status = next(e["status"] for e in events if e["type"] == "turn.end")
        assert status == ("interrupted" if case == "cancel" else "completed")
        assert not any("error" in e for e in events)
        if case != "cancel":
            assert any(e["type"] == "tool.end" and e["title"] == "ls" for e in events)
    finally:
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
finally:
    d.stop()

for case in ("change", "unknown"):
    board = Drivers({"antigravity": options(case)})
    d = board.launch(case, "antigravity", home, model="antigravity:neon").started()
    try:
        board.command(case, {"command":"send", "text":"test"})
        wait(d, "idle")
        assert not any(e["type"] == "approval.request" for e in d.history())
        if case == "unknown":
            board.command(case, {"command":"send", "text":"again"})
            wait(d, "idle")
            ends = [e["status"] for e in d.history() if e["type"] == "turn.end"]
            assert ends == ["completed", "completed"], ends
        if case == "change":
            assert not d.models()
            try:
                d.send("wrong model")
                raise AssertionError("model changed")
            except AgentError:
                pass
    finally:
        board.end(case)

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
finish
