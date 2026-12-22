#!/usr/bin/env bash
# Tests for the board's session backends (backends.py). The pool half runs
# against a recording stand-in, and the zmx half needs zmx and says so when absent.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# Runs a Python probe as the fixture board `rocket`. It passes when it prints `ok`.
probe() {
    local what="$1" script="$2" out
    out=$(PYTHONPATH="$BOARD" python3 -c "from pullman import sessions; sessions.adopt('rocket')
$script" 2>&1)
    if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

section "the pool asks for a relaunch where it must, and hands over the directory"

probe "an exited session is relaunched, with the directory it belongs in" '
from pathlib import Path
from pullman import backends

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self):
        self.calls = []
        self.is_there = True
        self.is_exited = True
    def live(self):
        return []
    def exists(self, name):
        return self.is_there
    def exited(self, name):
        return self.is_exited
    def create(self, name, cwd, command, now=None):
        self.calls.append(("create", name, str(cwd), command))
    def relaunch(self, name, cwd, command):
        self.calls.append(("relaunch", name, str(cwd), command))
    def touch(self, name, now=None):
        pass

r = Recorder()
name, started = r.ensure(41, Path("/tmp/wt"), "claude --resume x")
if not started:
    raise SystemExit("a relaunched session was not reported as started")
if r.calls != [("relaunch", "rocket-pr-41", "/tmp/wt", "claude --resume x")]:
    raise SystemExit("wrong call: " + repr(r.calls))
print("ok")
'

probe "a session whose process is alive is left alone" '
from pathlib import Path
from pullman import backends

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self):
        self.calls = []
    def live(self):
        return []
    def exists(self, name):
        return True
    def exited(self, name):
        return False
    def create(self, name, cwd, command, now=None):
        self.calls.append("create")
    def relaunch(self, name, cwd, command):
        self.calls.append("relaunch")
    def touch(self, name, now=None):
        pass

r = Recorder()
name, started = r.ensure(41, Path("/tmp/wt"), "claude")
if started or r.calls:
    raise SystemExit("a live session was disturbed: " + repr((started, r.calls)))
print("ok")
'

probe "a session that is not there is created rather than relaunched" '
from pathlib import Path
from pullman import backends

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self):
        self.calls = []
    def live(self):
        return []
    def exists(self, name):
        return False
    def exited(self, name):
        raise SystemExit("exited was asked about a session that does not exist")
    def create(self, name, cwd, command, now=None):
        self.calls.append(("create", name, str(cwd), command))
    def relaunch(self, name, cwd, command):
        self.calls.append("relaunch")
    def touch(self, name, now=None):
        pass

r = Recorder()
name, started = r.ensure("a26aeb60a56e", Path("/tmp/wt"), "claude", kind="work")
if not started:
    raise SystemExit("a fresh session was not reported as started")
if r.calls != [("create", "rocket-work-a26aeb60a56e", "/tmp/wt", "claude")]:
    raise SystemExit("wrong call: " + repr(r.calls))
print("ok")
'

section "a terminal's scrollback comes from the session, not from replayed bytes"

# The session's history includes the live screen, which attaching replays, so
# the history drops that tail by comparing rendered text, never by an offset.
probe "the live screen is dropped from the history exactly once" '
from pullman import backends

class Fake(backends.PoolPolicy):
    kind = "fake"
    def __init__(self, history, screen):
        self._h, self._s = history, screen
    def text(self, name):
        return self._h
    def screen(self, name):
        return self._s

hist = "one\ntwo\nthree\nSCREEN-A\nSCREEN-B\n"
if Fake(hist, "SCREEN-A\nSCREEN-B\n").history_above_screen("x") != "one\ntwo\nthree":
    raise SystemExit("the repainted screen was not dropped from the history")

padded = "one\ntwo\n\nSCREEN-A\n\nSCREEN-B\n"
got = Fake(padded, "\n\nSCREEN-A\n\nSCREEN-B\n\n").history_above_screen("x")
if [l for l in got.split("\n") if l.strip()] != ["one", "two"]:
    raise SystemExit("blank rows shifted the cut: " + repr(got))

# An unmatched seam sends the whole history: a repeated screen beats a missing one.
if Fake(hist, "SOMETHING ELSE\n").history_above_screen("x") != hist:
    raise SystemExit("an unmatched seam must send the history rather than nothing")
if Fake(hist, "").history_above_screen("x") != hist:
    raise SystemExit("no screen means nothing to drop, not nothing to send")
if Fake("", "SCREEN-A\n").history_above_screen("x") != "":
    raise SystemExit("no history is empty, and the caller falls back from there")
if Fake("one\r\ntwo\r\nSCREEN-A\r\n", "SCREEN-A\r\n").history_above_screen("x") != "one\ntwo":
    raise SystemExit("carriage returns defeated the seam")
print("ok")
'

section "a window is raised only when the caller asked for one"

probe "attach defaults to off, so a caller that says nothing gets no window" '
import inspect
from pullman import server

src = inspect.getsource(server.BoardHandler._session)
if "payload.get(\"attach\", True)" in src:
    raise SystemExit("attach is opt-out, so any caller that forgets it raises a window")
if "payload.get(\"attach\", False)" not in src:
    raise SystemExit("the attach decision is no longer a defaulted read, so this guard cannot see it")
print("ok")'

section "opening a session never kills it"

# Opening only attaches. `ensure` relaunches only a pane whose Claude exited.
probe "no open or mount path can reach a kill, and the machinery is gone" '
import inspect
import pullman.actions.claude
import pullman.actions.pr_sessions
import pullman.actions.work
from pullman import actions, server

for name in ("_resume_in_place", "resume_work_for_mount", "resumable_in_place", "PANE_COMPLETE"):
    if hasattr(actions, name):
        raise SystemExit(name + " exists, but opening a session must never kill it")

src = inspect.getsource(actions.pr_sessions.session_action) + inspect.getsource(actions.work._todo_start)
if ".kill(" in src:
    raise SystemExit("an open path calls kill(), so opening can cost a session its process")
hist = inspect.getsource(server.BoardHandler._term_history)
if "resume_work" in hist or ".kill(" in hist:
    raise SystemExit("the history endpoint can still relaunch a session")

# The history of a launched session is empty, and its first stream reports the launch once.
import io, json, types
def serve(handler):
    me = types.SimpleNamespace(
        headers={}, wfile=io.BytesIO(), sent={}, send_response=lambda status: None, end_headers=lambda: None,
        _wanted_session=lambda name: name, _attached_terminal=lambda name, engine: term,
    )
    me.send_header = me.sent.__setitem__
    handler(me, {"session": ["rocket-pr-7"]})
    return me
term = types.SimpleNamespace(
    epoch="e", wants_mouse=False, alive=False, resume_cursor=lambda at: None,
    register_reader=lambda at: 1, drop_reader=lambda rid: None,
)
server.backends.current = lambda: types.SimpleNamespace(available=lambda: True)
def launched():
    said = serve(server.BoardHandler._term_stream).wfile.getvalue().decode()
    return json.loads(said.split("data: ")[1])["launched"]
if launched():
    raise SystemExit("a session nobody launched was reported as launched")
actions.claude.mark_fresh("rocket-pr-7")
if serve(server.BoardHandler._term_history).sent.get("Content-Length") != "0":
    raise SystemExit("a launched session was served a history beside its own reprint")
if not launched():
    raise SystemExit("a fresh launch was not reported")
if launched():
    raise SystemExit("fresh was reported twice for one launch")
actions.claude.mark_fresh("rocket-pr-7")
actions.claude.FRESH_REPLAY["rocket-pr-7"] -= actions.claude.FRESH_REPLAY_TTL + 1
if launched():
    raise SystemExit("a launch from long ago was still reported")

# A zmx daemon started from an agent shell passes CLAUDE_CODE_CHILD_SESSION on,
# under which Claude stops saving transcripts, so every launch scrubs it.
import pathlib, tempfile
from pullman import state
state.adopt(pathlib.Path(tempfile.mkdtemp()))
for fresh in (True, False):
    cmd, _ = actions.claude._claude_command("7", "main", pathlib.Path("/tmp"), fresh)
    launches = cmd.count(" claude ")
    account = f"sh {actions.claude.agents.SHELL_DIR}/claude-session.sh "
    if not launches or cmd.count(account) != launches:
        raise SystemExit("a board-launched Claude is missing the env scrub: " + cmd[:80])
import os, subprocess, sys
inherited = {**os.environ, **dict.fromkeys(actions.claude.SESSION_ENV_UNSET, "inherited"),
             **{name: "0" for name, _ in actions.claude.CLAUDE_ENV_SET}}
words = actions.claude.agents.account_words("claude", "claude-0a1b2c", "session")
ran = json.loads(subprocess.check_output(
    [*words, sys.executable, "-c", "import json, os; print(json.dumps(dict(os.environ)))"], env=inherited))
if not ran.get("CLAUDE_CONFIG_DIR", "").endswith("/claude-0a1b2c"):
    raise SystemExit("the session does not run on its account")
if [name for name in actions.claude.SESSION_ENV_UNSET if name in ran]:
    raise SystemExit("the script unsets other variables than SESSION_ENV_UNSET")
if [name for name, value in actions.claude.CLAUDE_ENV_SET if ran.get(name) != value]:
    raise SystemExit("the script sets other variables than CLAUDE_ENV_SET")
if "CLAUDE_CODE_CHILD_SESSION" not in actions.claude.SESSION_ENV_UNSET:
    raise SystemExit("a launch no longer strips the child marker")
if ran.get("CLAUDE_CODE_FORCE_SESSION_PERSISTENCE") != "1":
    raise SystemExit("a launch no longer forces transcript persistence")

# The fullscreen renderer keeps its own history. An inherited alt-screen
# disable switch beats the request, so a launch also unsets it.
if ran.get("CLAUDE_CODE_NO_FLICKER") != "1":
    raise SystemExit("a launch no longer asks for the fullscreen renderer")
if "CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN" not in actions.claude.SESSION_ENV_UNSET:
    raise SystemExit("the inherited alt-screen disable is kept, and it beats the request")
if ran.get("CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG") != "1":
    raise SystemExit("a session resumed after an account switch stops on the account dialog")
# A frame lost on the way to the browser is never corrected, so each one repaints all.
if ran.get("CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT") != "1":
    raise SystemExit("frames are incremental, so a dropped one leaves fragments on screen")
print("ok")
'

section "every session knows which board started it"

# Tools a session runs find the board through these two, so every kind carries
# them, on a first launch, a resume and an account-move relaunch alike.
probe "every launch line exports PULLMAN_BOARD and PULLMAN_STATE_DIR" '
import pathlib, subprocess, tempfile
import pullman.actions.accounts
import pullman.actions.claude
from pullman import actions, sessions, state
from pullman.config import ClaudeConfig

home = pathlib.Path(tempfile.mkdtemp())
state.adopt(home / "state")
want = "PULLMAN_BOARD=rocket\nPULLMAN_STATE_DIR=" + str((home / "state").resolve()) + "\n"
# The Claude command prints what it was handed, so the shell proves the values arrive.
actions.claude.adopt(ClaudeConfig(command="env | grep -e ^PULLMAN_BOARD= -e ^PULLMAN_STATE_DIR= | sort; :"),
                     (("SOME_LEAD_VAR", "1"),))
kinds = ("main", "review", "converge", sessions.WORK_KIND, sessions.ASK_KIND,
         sessions.COORD_KIND, sessions.TRUNK_RED_KIND)
lines = [actions.claude._claude_command("7777", kind, home, fresh)[0]
         for kind in kinds for fresh in (True, False)]
lines += [actions.claude._claude_launch(kind) for kind in kinds]
for line in lines:
    got = subprocess.run(["bash", "-c", line], capture_output=True, text=True, cwd=home).stdout
    if got != want:
        raise SystemExit("a launch line exports " + repr(got) + ", not " + repr(want) + ": " + line[:120])
print("ok")'

section "a first prompt goes in on the launch line"

# Typed into the screen, a prompt is lost or left unsubmitted when Claude starts slowly.
probe "Claude gets the first prompt as its argument, exactly as written, and a replay never resends it" '
import json, os, pathlib, re, shutil, subprocess, tempfile
import pullman.actions.claude
from pullman import actions, state
from pullman.config import ClaudeConfig

# A home as short as a real one, since every path below goes into the line.
home = pathlib.Path(tempfile.mkdtemp(dir="/tmp"))
state.adopt(home / "state")
pathlib.Path.home = lambda: home
os.environ["HOME"] = str(home)
from pullman.accounts import store
store.save(store.new_home("claude"))
actions.claude.adopt(ClaudeConfig(command="python3 -c \"import json, sys; print(json.dumps(sys.argv[1:]))\""))
prompt = "- fix \"it\" $(touch pwned) `touch pwned` it'"'"'s 100%\nsecond line"
tree = home / "tree"
tree.mkdir()
run = lambda line: json.loads(subprocess.run(["bash", "-c", line], capture_output=True, text=True, cwd=tree).stdout)

line, where = actions.claude._claude_command("a1b2c3d4e5f6", "work", tree, False, prompt="/pr " + prompt)
cid = re.search(r"--session-id ([0-9a-f-]+)", line).group(1)
if run(line)[-4:] != ["--session-id", cid, "--", "/pr " + prompt]:
    raise SystemExit("a new conversation did not start on the prompt: " + repr(run(line)))
folder = str((home / "state").resolve() / "artifacts" / actions.claude.sessions.session_name("a1b2c3d4e5f6", "work"))
granted = lambda args: args[args.index("--add-dir") + 1] == folder and args.count("--add-dir") == 1
if not granted(run(line)):
    raise SystemExit("a new conversation cannot write to its folder: " + repr(run(line)))
if "--add-dir" in actions.claude._claude_command(actions.claude.sessions.ASK_ID, "ask", tree, True)[0]:
    raise SystemExit("a session with no folder was granted one")
if (tree / "pwned").exists():
    raise SystemExit("the prompt was run by the shell")
bare, _ = actions.claude._claude_command("f6e5d4c3b2a1", "work", tree, False)
if "--" in run(bare):
    raise SystemExit("a launch with no prompt still passes one")

# Once the conversation is on disk, a replay of the same line resumes it without the prompt.
transcript = actions.claude._conversation_path(tree, cid)
transcript.parent.mkdir(parents=True)
transcript.write_text("x")
if run(line)[-2:] != ["--resume", cid] or "--" in run(line):
    raise SystemExit("a replay sent the first prompt again: " + repr(run(line)))
if not granted(run(actions.claude._claude_command("a1b2c3d4e5f6", "work", tree, False)[0])):
    raise SystemExit("a resumed conversation cannot write to its folder")
if len(line) > 1024:
    raise SystemExit("the prompt made the launch line too long to type")
shutil.rmtree(home)
print("ok")'

section "the first view of a session reads like every later one"

# A lookup finds no terminal on a first view, so the history and the stream
# both open it through one helper.
probe "the history and the stream open the same terminal, and opening still kills nothing" '
import inspect
from pullman import server

handler = server.BoardHandler
if not hasattr(handler, "_attached_terminal"):
    raise SystemExit("the shared open is gone, so the two paths can drift apart")

opener = inspect.getsource(handler._attached_terminal)
if ".kill(" in opener:
    raise SystemExit("the shared open calls kill(), so opening can cost a session its process")
if "terminals.open(" not in opener:
    raise SystemExit("the shared open no longer opens a terminal")

hist = inspect.getsource(handler._term_history)
if "_attached_terminal" not in hist:
    raise SystemExit("the history endpoint no longer opens the terminal it measures against")
if "term = self._attached_terminal" not in hist:
    raise SystemExit("the terminal the padding is measured against is no longer opened here")
if "term = self.server.terminals.get(" in hist:
    raise SystemExit("the history endpoint uses a lookup that returns nothing on a first view")

stream = inspect.getsource(handler._term_stream)
if "_attached_terminal" not in stream:
    raise SystemExit("the stream no longer shares the open, so the two can attach differently")

if "X-Board-Cursor" not in hist:
    raise SystemExit("the history endpoint no longer hands the stream a start position")

# A session on the alternate screen redraws its own history, so it is served
# no rebuilt record. The question is asked of the terminal just opened.
if "on_alternate_screen" not in hist:
    raise SystemExit("the history endpoint no longer stands aside for a full-screen session")
if hist.index("_attached_terminal") > hist.index("on_alternate_screen"):
    raise SystemExit("the alternate-screen question is asked before the terminal is opened")

from pullman import terminals
if "1049" not in inspect.getsource(terminals.Terminal.on_alternate_screen):
    raise SystemExit("the fullscreen answer no longer reads the alternate-screen mode")
class _Modes(terminals.Terminal):
    def __init__(self):
        self.modes = {}; self.mode_tail = b""
probe_term = _Modes()
probe_term._note_modes(b"\x1b[?1049;1000h")
if probe_term.modes.get(b"1049") != b"h":
    raise SystemExit("the alternate screen is no longer recorded, so the check above cannot fire")
probe_term._note_modes(b"\x1b[?1049l")
if probe_term.modes.get(b"1049") == b"h":
    raise SystemExit("leaving the alternate screen must hand the record back")
if "rows" not in hist:
    raise SystemExit("the history endpoint no longer pads under the transcript")

# A terminal size is (rows, cols).
import re
pad = re.search(r"rows = (.+)", hist)
if not pad or "size[0]" not in pad.group(1):
    raise SystemExit("the padding is not measured in rows: " + (pad.group(1) if pad else "gone"))
print("ok")
'

probe "a view waits out an account move recreating its session, and only that" '
import types
from pullman import account_moves, backends, server
from pullman.actions.common import ActionError

opened, asked = [], []
class Terms:
    def open(self, name, argv, size, strip_mouse):
        opened.append((name, len(asked)))
        return "term"
class Engine:
    def preferred_size(self): return (80, 24)
    def attach_argv(self, name): return ["zmx", "attach", name]
gone_for = [0]
class Fresh:
    def exists(self, name):
        asked.append(name)
        return len(asked) > gone_for[0]
class Drivers:
    def running(self, name): return None
    def rejoining(self, name): return False
backends.current = lambda: Fresh()
me = types.SimpleNamespace(server=types.SimpleNamespace(terminals=Terms(), drivers=Drivers()))
attach = lambda: server.BoardHandler._attached_terminal(me, "rocket-pr-1", Engine())

attach()
if opened[-1] != ("rocket-pr-1", 1):
    raise SystemExit("a session nobody is moving waited before attaching: " + repr(opened))

asked.clear(); gone_for[0] = 2
account_moves.claim("rocket-pr-1")
attach()
if len(opened) != 2 or opened[-1][1] < 3:
    raise SystemExit("a view attached before the moved session was there again: " + repr(opened))

asked.clear(); gone_for[0] = 10**6
server.MOVE_ATTACH_WAIT = 0.3
try:
    attach()
    raise SystemExit("a session that never came back was attached, which creates a bare shell")
except ActionError as exc:
    if exc.status != 409 or len(opened) != 2:
        raise SystemExit("the refusal was " + repr((exc.status, opened)))
account_moves.release("rocket-pr-1")
print("ok")'

probe "a view never attaches a terminal over a session the agent view runs" '
import types
from pullman import backends, server
from pullman.actions.common import ActionError

opened = []
class Terms:
    def open(self, name, argv, size, strip_mouse):
        opened.append(name)
        return "term"
held, driven = set(), {"rocket-work-abc"}
class Engine:
    def preferred_size(self): return (80, 24)
    def attach_argv(self, name): return ["zmx", "attach", name]
    def exists(self, name): return name in held
class Drivers:
    def running(self, name): return "driver" if name in driven else None
    def rejoining(self, name):
        # The board joins the session again on the second look.
        if name != "rocket-work-def" or name in driven:
            return False
        looks.append(name)
        if len(looks) > 1:
            driven.add(name)
        return True
looks = []
backends.current = lambda: Engine()
me = types.SimpleNamespace(server=types.SimpleNamespace(terminals=Terms(), drivers=Drivers()))
attach = lambda name: server.BoardHandler._attached_terminal(me, name, Engine())

def refused(name, why):
    try:
        attach(name)
    except ActionError as exc:
        if exc.status != 409 or why not in str(exc):
            raise SystemExit(f"{name} was refused with {exc.status} {exc}")
    if opened:
        raise SystemExit("an attach would have zmx create a bare shell: " + repr(opened))

refused("rocket-work-abc", "agent view")
# A page opened as the board starts asks before the session is joined again.
refused("rocket-work-def", "agent view")
refused("rocket-work-fff", "no terminal")
# A shell left under the name does not hide the conversation.
held.add("rocket-work-abc")
refused("rocket-work-abc", "agent view")
held.add("rocket-pr-2")
attach("rocket-pr-2")
if opened != ["rocket-pr-2"]:
    raise SystemExit("a session zmx holds no longer attaches: " + repr(opened))
print("ok")'

# A board restarted in place holds no pty until the page's stream is back.
probe "a key typed before any view attached reaches a live session, and only a live one" '
import base64, types
from pullman import account_moves, backends, server
from pullman.actions.common import ActionError

class Term:
    def __init__(self): self.wrote = []
    def live_edge(self): return 1
    def write(self, data): self.wrote.append(data)
class Terms:
    def __init__(self): self.live, self.opened = {}, []
    def get(self, name): return self.live.get(name)
    def open(self, name, argv, size, strip_mouse):
        self.opened.append(argv)
        self.live[name] = Term()
        return self.live[name]
class Engine:
    there, asked = True, 0
    def available(self): return True
    def exists(self, name):
        Engine.asked += 1
        return Engine.there
    def preferred_size(self): return (80, 24)
    def attach_argv(self, name): return ["zmx", "attach", name]
class Drivers:
    def running(self, name): return None
    def rejoining(self, name): return False
backends.current = lambda: Engine()
terms, said = Terms(), []
me = types.SimpleNamespace(server=types.SimpleNamespace(terminals=terms, drivers=Drivers()))
for name in ("_wanted_session", "_attached_terminal", "_input_terminal"):
    setattr(me, name, types.MethodType(getattr(server.BoardHandler, name), me))
me._json = lambda status, body: said.append(body)
def key(session, text):
    data = base64.b64encode(text.encode()).decode()
    server.BoardHandler._term_input(me, {"session": session, "data": data})
def refused(session):
    try:
        key(session, "x")
    except ActionError as exc:
        return exc.status == 409 and not terms.opened
    return False

Engine.there = False
if not refused("rocket-pr-1"):
    raise SystemExit("a session that is not there was attached, which creates a bare shell")
Engine.there = True
account_moves.claim("rocket-pr-1")
if not refused("rocket-pr-1"):
    raise SystemExit("a session being moved was attached under the move")
account_moves.release("rocket-pr-1")

key("rocket-pr-1", "a")
if terms.opened != [["zmx", "attach", "rocket-pr-1"]] or terms.live["rocket-pr-1"].wrote != [b"a"]:
    raise SystemExit("the key did not reach the session: " + repr((terms.opened, said)))
asked = Engine.asked
key("rocket-pr-1", "b")
if len(terms.opened) != 1 or Engine.asked != asked or terms.live["rocket-pr-1"].wrote != [b"a", b"b"]:
    raise SystemExit("an open terminal was looked up or attached again")
print("ok")'

section "a pinned card's session is never reclaimed, and no count ever kills"

# Both reap rules, closed pull request and TTL, spare a pinned card, and the
# number of sessions alone never kills one.
probe "the reap rules spare pinned cards, and a bare reap over any count kills nothing" '
import pathlib, tempfile
from pullman import backends, sessions, todos

todos.STATE_DIR = pathlib.Path(tempfile.mkdtemp())
kept = todos.add("the one that matters")
doomed = todos.add("the other one")
todos.set_pinned(kept["id"], True)

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self, live):
        self._live = live
        self.killed = []
    def live(self):
        return self._live
    def kill(self, name):
        self.killed.append(name)

def pool():
    return Recorder([
        sessions.Session(name=sessions.session_name(kept["id"], "work"),
                         pr=kept["id"], kind="work", touched=1.0),
        sessions.Session(name=sessions.session_name(doomed["id"], "work"),
                         pr=doomed["id"], kind="work", touched=1.0),
        sessions.Session(name="rocket-pr-99", pr="99", kind="main", touched=1.0),
    ])

pinned_name = sessions.session_name(kept["id"], "work")

r = Recorder([sessions.Session(name=f"rocket-pr-{n}", pr=str(n), kind="main", touched=1.0)
              for n in range(100, 160)])
r.reap()
if r.killed:
    raise SystemExit("a bare reap killed sessions by count: " + repr(r.killed[:3]))
if hasattr(r, "prune") or hasattr(r, "_evictable") or hasattr(r, "working"):
    raise SystemExit("a count bound exists")

r = pool()
r.reap(ttl=1.0, now=100000.0)
if pinned_name in r.killed:
    raise SystemExit("the ttl reclaimed a pinned session")
if sessions.session_name(doomed["id"], "work") not in r.killed:
    raise SystemExit("an unpinned abandoned session should still go")

r = pool()
r.reap(open_prs={"99"})
if pinned_name in r.killed:
    raise SystemExit("the closed-PR rule reclaimed a pinned session")
if "rocket-pr-99" in r.killed:
    raise SystemExit("an open pull request lost its session")
print("ok")
'

section "a session outlives its card exactly as long as the card can come back"

# A removed card keeps its session so an undo re-links it. Once the card can
# no longer be restored, its session is reclaimed.
probe "a card that can no longer be restored gives up its session, and no other does" '
import json, pathlib, tempfile, time
from pullman import todos, backends, sessions

state = pathlib.Path(tempfile.mkdtemp())
todos.STATE_DIR = state
(state / "todos.json").write_text(json.dumps([
    {"id": "live1", "prompt": "still on the board"},
    {"id": "pinned1", "prompt": "kept", "pinned": True},
]))
(state / "todos-removed.json").write_text(json.dumps([
    {"id": "trashed1", "prompt": "removed a moment ago", "removed_at": time.time()},
    {"id": "stale1", "prompt": "removed long ago",
     "removed_at": time.time() - todos.TRASH_UNDO_SECONDS - 60},
    {"id": "nostamp1", "prompt": "no stamp, so not ours to judge"},
]))

class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self, live):
        self._live, self.killed = live, []
    def live(self):
        return self._live
    def kill(self, name):
        self.killed.append(name)

def work(pr):
    return sessions.Session(name=sessions.session_name(pr, "work"), pr=pr,
                            kind="work", touched=time.time())

pool = Recorder([work("live1"), work("pinned1"), work("trashed1"), work("nostamp1"),
                 work("stale1"), work("forgotten1")])
killed = sorted(pool.reap())
want = sorted([sessions.session_name("stale1", "work"),
               sessions.session_name("forgotten1", "work")])
if killed != want:
    raise SystemExit("wrong sessions reclaimed: " + repr(killed))

# Only the session expires. The card stays restorable while the trash holds it.
if not todos.was_removed("stale1"):
    raise SystemExit("releasing the session also dropped the card the operator can restore")

# A task session is keyed by a todo id, never a pull request number, so the
# closed-PR rule must not apply to it.
pool = Recorder([work("live1"), work("trashed1")])
if pool.reap(open_prs={"3316"}) != []:
    raise SystemExit("task sessions were read as closed pull requests: " + repr(pool.killed))

closed = sessions.Session(name=sessions.session_name("999", "main"), pr="999",
                          kind="main", touched=time.time())
pool = Recorder([closed])
if pool.reap(open_prs={"3316"}) != [closed.name]:
    raise SystemExit("a closed pull request kept its session: " + repr(pool.killed))
print("ok")
'

section "a zmx session is born at the width it will be read at"

# Claude wraps to the pty's width, so a resize after creation writes a second,
# differently wrapped copy into the scrollback.
probe "the remembered size is what a session is created at, and an unchanged one writes nothing" '
import pathlib, tempfile
from pullman import todos, backends, sessions

todos.STATE_DIR = pathlib.Path(tempfile.mkdtemp())
b = backends.ZmxBackend()

if b.preferred_size() != sessions.FALLBACK_SIZE:
    raise SystemExit("with nothing remembered it must fall back")
if not b.remember_size(192, 42):
    raise SystemExit("a real size was not recorded")
if b.preferred_size() != (192, 42):
    raise SystemExit("a session would not be born at the remembered size: " + repr(b.preferred_size()))
if b.remember_size(192, 42):
    raise SystemExit("an unchanged size was written again, so every attach pays a resize")
if not b.remember_size(150, 40) or b.preferred_size() != (150, 40):
    raise SystemExit("a real resize was not carried")
if b.remember_size(0, 0) or b.remember_size(-5, 10):
    raise SystemExit("a nonsense size was accepted")
if b.preferred_size() != (150, 40):
    raise SystemExit("a refused size still moved the remembered one")
print("ok")
'

probe "no state directory degrades to the fallback rather than raising" '
from pullman import todos, backends, sessions

todos.STATE_DIR = None
b = backends.ZmxBackend()
if b.preferred_size() != sessions.FALLBACK_SIZE:
    raise SystemExit("expected the fallback, got " + repr(b.preferred_size()))
if b.remember_size(192, 42):
    raise SystemExit("claimed to record a size with nowhere to put it")
print("ok")
'

section "a zmx launch line a terminal would cut is refused"

# zmx types the command into a login shell whose terminal keeps only 1024
# bytes of the line, so a longer one loses its Enter.
probe "an over-long launch is refused before the session it replaces is killed" '
from pathlib import Path
from pullman import backends, sessions

class Recorder(backends.ZmxBackend):
    def __init__(self):
        super().__init__()
        self.calls = []
    def _run(self, *args, **kwargs):
        self.calls.append(args[0])
        return ""
    def exists(self, name):
        return False

b = Recorder()
for start in (lambda c: b.restart("1", Path("/tmp"), c, "main"),
              lambda c: b.relaunch("rocket-pr-1", Path("/tmp"), c),
              lambda c: b.create("rocket-pr-1", Path("/tmp"), c)):
    try:
        start("claude " + "x" * 1000)
    except sessions.SessionError:
        pass
    else:
        raise SystemExit("an over-long launch line was typed")
if b.calls:
    raise SystemExit("zmx was asked to act on a refused launch: " + repr(b.calls))
b.create("rocket-pr-1", Path("/tmp"), "claude " + "x" * 900)
if b.calls[0] != "run":
    raise SystemExit("a launch line that fits was refused: " + repr(b.calls))
print("ok")
'

section "zmx brings an ended session back for real"

# Runs the real zmx, only when lib.sh can give it a socket dir of its own.
if use_real zmx "the backend it belongs to cannot be exercised"; then
    # `zmx run` into an ended session can report success and stay ended, so the
    # proof is the session's own stamp afterwards. The probe's name never parses
    # as a board session, so no board can sweep it.
    probe "a session whose command exited comes back alive, with no ended stamp" '
import os, time
from pathlib import Path
from pullman import backends, sessions

name = "zmxprobe-" + str(os.getpid())
b = backends.ZmxBackend()
if not b.available():
    raise SystemExit("zmx reported itself unavailable")
if sessions.parse_name(name):
    raise SystemExit("the probe name parses as a board session, so a board could sweep it")

try:
    b.create(name, Path("/tmp"), "true")
    deadline = time.time() + 15
    while not b.exited(name) and time.time() < deadline:
        time.sleep(0.1)
    if not b.exited(name):
        raise SystemExit("the probe command never registered as ended, so nothing was proved")

    b.relaunch(name, Path("/tmp"), "sleep 300")
    time.sleep(1.0)
    if not b.exists(name):
        raise SystemExit("the session was gone after a relaunch")
    if b.exited(name):
        raise SystemExit("the relaunched session is still stamped ended")
    print("ok")
finally:
    b.kill(name)
'
fi

echo
echo "== a prompt somebody wrote reaches Claude whole, once =="
# The stand-in box folds a long typed burst into a placeholder and keeps a
# bracketed paste whole, as Claude's input box does.
out=$(PYTHONPATH="$BOARD" python3 -c "
from pullman import backends, sessions

FOLD = 200

class Box(backends.PoolPolicy):
    def __init__(self, lands=True, swallow_enter=0):
        self.buf, self.store, self.ran = '', {}, []
        self.lands, self.swallow_enter, self.pastes = lands, swallow_enter, 0
    def screen(self, name): return 'earlier output' + chr(10) + '❯ ' + self.buf.replace(chr(10), ' ')
    def _fold(self, text):
        n = len(self.store) + 1
        self.store[n] = text
        self.buf += '[Pasted text #%d]' % n
    def write(self, name, text):
        if len(text) > FOLD:
            self._fold(text[:FOLD]); self.buf += text[FOLD:]
        else:
            self.buf += text
    def paste(self, name, text):
        self.pastes += 1
        if not self.lands:
            return
        if len(text) > FOLD or chr(10) in text: self._fold(text)
        else: self.buf += text
    def submit(self, name):
        if self.swallow_enter:
            self.swallow_enter -= 1; return
        sent = self.buf
        for n, body in self.store.items():
            sent = sent.replace('[Pasted text #%d]' % n, body)
        self.ran.append(sent); self.buf, self.store = '', {}

prompt = 'we need to make few changes to the bulk tag edit tool..' + chr(10) * 2 + chr(10).join(
    '- point %d about the add/remove buttons and the tool selector layout' % i for i in range(14))
box = Box()
ok = box.send_prompt('s', prompt, '/pr ')
print('whole', ok, box.ran == ['/pr ' + prompt])
short = Box()
short.send_prompt('s', 'fix the tiny thing', '/pr ')
print('short', short.ran)
lost = Box(lands=False)
print('lost', lost.send_prompt('s', prompt, '/pr '), lost.ran, lost.pastes)
late = Box(swallow_enter=1)
late.send_prompt('s', prompt)
print('enter', late.ran == [prompt])
# Claude shows a short multi-line paste inline, only its first line on the caret row.
class Inline(Box):
    def screen(self, name): return 'earlier output' + chr(10) + '❯ ' + self.buf
    def paste(self, name, text):
        self.pastes += 1; self.buf += text
inline = Inline()
small = 'Fix the tab bar' + chr(10) * 2 + 'Also the rail'
print('inline', inline.send_prompt('s', small, '/pr '), inline.ran == ['/pr ' + small])
# Claude wraps an input at a word, so a long path starts the box's second row.
class Wrapped(Inline):
    def screen(self, name):
        rule = '─' * 40
        rows = ['earlier output', rule, '❯ ' + self.buf.replace(' /', chr(10) + '  /', 1), rule]
        return chr(10).join(rows + ['  Model: x | bypass permissions'])
wrapped = Wrapped()
path = 'wtf this didnt work /Users/someone/drops/1-ab/pasted.png'
print('wrapped', wrapped.send_prompt('s', path, '/pr '), wrapped.ran == ['/pr ' + path])
held = Wrapped()
held.write('s', '/pr ' + path)
print('box', repr(sessions.input_line(held.screen('s'))), repr(sessions.input_line(Wrapped().screen('s'))))
# A box too tall for its frame hides its first rows, the caret's included, and counts them in
# its top border. Rows after the first are indented.
class Scrolled(Inline):
    def screen(self, name):
        rows = ('❯ ' + self.buf).replace(chr(10), chr(10) + '  ').split(chr(10))
        hidden = max(0, len(rows) - 3)
        top = '─── ↑ %d more ' % hidden + '─' * 20 if hidden else '─' * 40
        return chr(10).join(['❯ an earlier prompt', 'its reply', top, *rows[hidden:], '─' * 40, '  Model: x'])
answer = chr(10).join(['Answer to your question on #7: How?', 'one', 'two', 'three', 'My answer: Cap time per pass'])
scrolled = Scrolled()
print('scrolled', scrolled.send_prompt('s', answer), scrolled.ran == [answer])
again = Scrolled(swallow_enter=1)
print('scrolled enter', again.send_prompt('s', answer), again.ran == [answer])
ruled = answer.replace('three', '────')
caret = answer + chr(10) + '❯ make test'
brief = chr(10).join(['Answers to your questions on #7:', '1. yes', '2. no', '3. yes'])
for label, text in (('rule', ruled), ('caret', caret), ('brief', brief)):
    box = Scrolled()
    print('scrolled', label, box.send_prompt('s', text), box.ran == [text])
listed = 'Try this:' + chr(10) + '❯ make test'
short = Scrolled()
print('unscrolled caret', short.send_prompt('s', listed), short.ran == [listed])
menu = ['─' * 40, '  Pick one', '❯ prompt', '  ❯ 1. Yes', '    2. No']
print('echo above menu', repr(sessions.input_line(chr(10).join(menu))))
# Codex draws no border around its box, and indents the rows after the first.
class Codex(Inline):
    def screen(self, name):
        return chr(10).join(['› an earlier prompt', '', '• its reply', '', '› ' + self.buf.replace(chr(10), chr(10) + '  ')])
codex = Codex()
print('codex caret', codex.send_prompt('s', listed), codex.ran == [listed])
spaced = 'Try this:' + chr(10) * 2 + '❯ make test'
codex = Codex()
print('codex blank row', codex.send_prompt('s', spaced), codex.ran == [spaced])
question = ['› prompt', '', '  Pick a colour', '', '  › 1. Red', '    2. Blue', '', '  tab to add notes | enter to submit']
print('echo above question', repr(sessions.input_line(chr(10).join(question))))
gone = Scrolled(lands=False)
gone.paste = lambda name, text: None
gone.write('s', answer.replace('Cap time per pass', 'Leave it'))
print('scrolled lost', gone.send_prompt('s', answer), gone.ran)
gone.buf = brief.replace('3. yes', '3. no')
print('scrolled brief lost', gone.send_prompt('s', brief), gone.ran)
split = ['─── ↑ 2 more ───', '  see /Users/someone/drops/1-ab/pas', '  ted.png', '─' * 40]
class Split(Scrolled):
    def screen(self, name): return chr(10).join(split) if self.buf else super().screen(name)
cut = Split()
path = 'look' + chr(10) + 'see /Users/someone/drops/1-ab/pasted.png'
print('scrolled split', cut.send_prompt('s', path), cut.ran == [path])
print('scrolled above', repr(sessions.input_line(chr(10).join([*split, '❯ ', '─' * 40]))))
" 2>&1)
expect_line() { echo "$out" | contains -xF -- "$1" && pass "$2" || fail "$2: $out"; }
expect_line "whole True True" "a long prompt arrives once, whole, line breaks and all, after its /pr"
expect_line "short ['/pr fix the tiny thing']" "a short one still arrives as typed"
expect_line "lost False [] 1" "a paste that never lands is reported, never submitted and never sent twice"
expect_line "enter True" "an Enter that did not take is pressed again, so the prompt still runs once"
expect_line "inline True True" "a short multi-line paste shown inline is seen to land by its first line, and runs once"
expect_line "wrapped True True" "a prompt that wraps before a long path is seen to land, and runs once"
expect_line "scrolled True True" "a prompt whose first line scrolled out of the box is seen to land, and runs once"
expect_line "scrolled enter True True" "and an Enter that did not take there is pressed again"
expect_line "scrolled rule True True" "a rule inside the message is not taken for the bottom of the box"
expect_line "scrolled caret True True" "nor a caret inside it for the caret of the box"
expect_line "scrolled brief True True" "a message whose visible rows are only a few characters is seen to land, and runs once"
expect_line "unscrolled caret True True" "nor is one inside a message short enough to show whole"
expect_line "echo above menu '❯ 1. Yes'" "a menu is read by its own caret, not by the prompt echoed above it"
expect_line "codex caret True True" "a caret inside a message is not taken for the caret of a Codex box, which has no border"
expect_line "codex blank row True True" "nor is one that follows a blank line in the message"
expect_line "echo above question '› 1. Red'" "a Codex question is read by its own caret, not by the prompt echoed above it"
expect_line "scrolled split True True" "a path the box wrapped mid-word is seen to land, and runs once"
expect_line "scrolled above '❯'" "a scrolled border above a newer caret is not read as the box"
expect_line "scrolled lost False []" "a paste that never lands is not mistaken for older text in a scrolled box"
expect_line "scrolled brief lost False []" "nor for other text of only a few characters there"
expect_line "box '❯ /pr wtf this didnt work /Users/someone/drops/1-ab/pasted.png' '❯'" "the input box is read across its wrapped rows, and never past its border"

finish
