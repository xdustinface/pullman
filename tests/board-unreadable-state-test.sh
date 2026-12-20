#!/usr/bin/env bash
# A state file that exists but cannot be read is unknown, never empty.
#
# The card file and the trash decide which task sessions the board may end and
# which backlogs it may delete. Read as empty, one bad byte in either ended every
# task session and deleted every card's queued prompts on the next maintenance
# pass, and the next save wrote an empty list over the cards themselves. A file
# that is simply missing still means "nothing saved yet", except that no card
# file at all spares every task session.
#
# Run standalone:
#
#   bash tests/board-unreadable-state-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d "$TMPDIR/unreadable.XXXXXX")
export WORK

# Runs a probe after a shared prelude. It prints `ok <what>`, `NOT OK <what>` or
# `skip <why>` per check, and anything else fails the section.
probe() {
    local out line
    out=$(PYTHONPATH="$BOARD" python3 -c "
import contextlib, io, json, os, pathlib, time, types
from pullman import backends, backlog, sessions, state, todos, workflow_poll
from pullman.providers import UnreadableState
sessions.adopt('rocket')
ROOT = pathlib.Path(os.environ['WORK'])

def check(ok, what, got=None):
    print(('ok ' if ok else 'NOT OK ') + what + ('' if ok or got is None else f' (got {got!r})'))

def unreadable(path, how):
    if how == 'invalid JSON':
        path.write_text('[{ not json')
    elif how == 'a JSON object':
        path.write_text('{\"id\": \"aaa1\", \"prompt\": \"not a list\"}')
    elif how == 'a JSON list':
        path.write_text('[]')
    else:
        path.chmod(0)

def shapes(kind='list'):
    yield 'invalid JSON'
    yield 'a JSON object' if kind == 'list' else 'a JSON list'
    if os.geteuid() == 0:
        print('skip root reads a mode 000 file, so that case cannot be made here')
    else:
        yield 'mode 000'

def contents(path):
    mode = path.stat().st_mode
    path.chmod(0o600)
    data = path.read_bytes()
    path.chmod(mode)
    return data

def refuses(call):
    try:
        call()
    except UnreadableState:
        return True
    return False
$1" 2>&1)
    while IFS= read -r line; do
        case "$line" in
            "ok "*) pass "${line#ok }" ;;
            "skip "*) skip "${line#skip }" ;;
            *) fail "${line#NOT OK }" ;;
        esac
    done <<<"$out"
}

section "an unreadable card file or trash ends no task session and prunes no backlog"

probe '
class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self, live):
        self._live, self.killed = live, []
    def live(self):
        return self._live
    def exists(self, name):
        return any(s.name == name for s in self._live)
    def kill(self, name):
        self.killed.append(name)

class Driven:
    def __init__(self, live):
        self._live, self.ended = live, []
    def live(self):
        return self._live
    def end(self, name):
        if all(s.name != name for s in self._live):
            return False
        self.ended.append(name)
        return True

def work(pr, touched):
    return sessions.Session(name=sessions.session_name(pr, "work"), pr=pr,
                            kind="work", touched=touched)

def board(name):
    root = ROOT / name
    state.adopt(root)
    (root / "todos.json").write_text(json.dumps([{"id": "aaa1", "prompt": "on the board"}]))
    (root / "todos-removed.json").write_text(json.dumps(
        [{"id": "bbb2", "prompt": "removed just now", "removed_at": time.time()}]))
    for card in ("aaa1", "bbb2", "ccc3"):
        backlog.add("work-" + card, "queued for " + card)
    return root

# `aaa1` is idle past the ttl and `ccc3` has no card, so a readable board ends
# both. The pull request sessions are idle too, and their rule never reads a card.
# The driver sessions follow the same rules: `ddd4` has no card either.
def maintain(*extra, driven=()):
    pool = Recorder([*extra, work("aaa1", 1.0), work("bbb2", time.time()),
                     work("ccc3", time.time()),
                     sessions.Session(name="rocket-pr-99", pr="99", kind="main", touched=1.0)])
    drivers = Driven([*driven, work("ddd4", time.time()),
                      sessions.Session(name="rocket-pr-98", pr="98", kind="main", touched=1.0)])
    backends.current = lambda: pool
    workflow_poll.SESSION_TTL = 60.0
    server = types.SimpleNamespace(last_maintenance=0.0, drivers=drivers,
                                   terminals=types.SimpleNamespace(sweep=lambda: []))
    log = io.StringIO()
    with contextlib.redirect_stdout(log):
        workflow_poll.maintain(server)
    kept = sorted(p.stem for p in backlog.directory().glob("*.json"))
    return sorted(pool.killed + drivers.ended), kept, log.getvalue()

PRS = ["rocket-pr-98", "rocket-pr-99"]

def name(card):
    return sessions.session_name(card, "work")

board("readable")
killed, kept, _ = maintain()
check(killed == sorted([name("aaa1"), name("ccc3"), name("ddd4"), *PRS])
      and kept == ["work-aaa1", "work-bbb2"],
      "a readable board still ends the idle and forgotten sessions, terminal or driven, "
      "and prunes the lost backlog")

chat = sessions.Session(name="rocket-ask", pr="ask", kind="ask", touched=time.time())
for where, extra, driven in (("a terminal", [chat], []), ("a driver", [], [chat])):
    killed, _, log = maintain(*extra, driven=driven)
    check(killed.count(chat.name) == 1 and chat.name in log,
          f"a shared Chat an earlier version left in {where} ends, since the page cannot use it", killed)

for target in ("todos.json", "todos-removed.json"):
    for how in shapes():
        root = board(f"{target}-{how}".replace(" ", "-"))
        path = root / target
        unreadable(path, how)
        before = contents(path)
        killed, kept, log = maintain()
        check(killed == PRS,
              f"{target} as {how}: only the pull request sessions end", killed)
        check(kept == ["work-aaa1", "work-bbb2", "work-ccc3"],
              f"{target} as {how}: every backlog survives", kept)
        check(log.count("ended no task session") == 1 and str(path) in log,
              f"{target} as {how}: the log says why once, naming the file", log)
        check(contents(path) == before, f"{target} as {how}: the file is left as it was")

root = board("missing-trash")
(root / "todos-removed.json").unlink()
killed, kept, log = maintain()
check(killed == sorted([name("aaa1"), name("bbb2"), name("ccc3"), name("ddd4"), *PRS])
      and kept == ["work-aaa1"] and "ended no task session" not in log,
      "a missing trash reads as empty, so every card-less session and backlog goes")

# A task session starts only from a saved card, so live ones beside no card file
# mean the board is reading the wrong state directory, as after a bad migration.
for trash in (True, False):
    root = board(f"missing-cards-{trash}")
    (root / "todos.json").unlink()
    if not trash:
        (root / "todos-removed.json").unlink()
    killed, kept, log = maintain()
    beside = "beside a trash" if trash else "and no trash"
    check(killed == PRS and "ended no task session" not in log,
          f"no card file {beside}: every task session is spared", killed)
'

section "a change to an unreadable card file or trash is refused, and the file kept"

probe '
def board(name):
    root = ROOT / name
    state.adopt(root)
    (root / "todos.json").write_text(json.dumps([{"id": "aaa1", "prompt": "on the board"}]))
    (root / "todos-removed.json").write_text(json.dumps(
        [{"id": "bbb2", "prompt": "removed earlier", "removed_at": time.time()}]))
    return root

for how in shapes():
    root = board("cards-" + how.replace(" ", "-"))
    path = root / "todos.json"
    unreadable(path, how)
    before = contents(path)
    writes = {
        "add": lambda: todos.add("a new card"),
        "rename": lambda: todos.rename("aaa1", "named"),
        "edit": lambda: todos.edit("aaa1", "new words", False, None),
        "auto title": lambda: todos.set_auto_title("aaa1", "on the board", "Named by Haiku"),
        "pin": lambda: todos.set_pinned("aaa1", True),
        "start": lambda: todos.mark_started("aaa1", "rocket-work-aaa1"),
        "remove": lambda: todos.remove("aaa1"),
        "restore": lambda: todos.restore("bbb2"),
    }
    refused = [w for w, call in writes.items() if refuses(call)]
    check(refused == list(writes), f"card file as {how}: every change is refused", refused)
    check(contents(path) == before, f"card file as {how}: the cards are not overwritten")

for how in shapes():
    root = board("trash-" + how.replace(" ", "-"))
    path = root / "todos-removed.json"
    unreadable(path, how)
    before = contents(path)
    check(refuses(lambda: todos.remove("aaa1")),
          f"trash as {how}: removing a card is refused")
    check([i["id"] for i in todos.load()] == ["aaa1"],
          f"trash as {how}: and the card stays on the board")
    check(contents(path) == before, f"trash as {how}: the trash is not overwritten")
    check(refuses(lambda: todos.restore("bbb2")) and refuses(lambda: todos.was_removed("x")),
          f"trash as {how}: restore and the repeat-remove check refuse too")
'

section "a change to an unreadable backlog is refused, and the file kept"

probe '
for how in shapes("dict"):
    root = ROOT / ("backlog-" + how.replace(" ", "-"))
    state.adopt(root)
    backlog.add("pr-5", "a readable neighbour")
    first = backlog.add("pr-9", "queued")
    backlog.mark_sent("pr-9", first["id"])
    backlog.add("pr-9", "queued again")
    path = backlog.directory() / "pr-9.json"
    unreadable(path, how)
    before = contents(path)
    writes = {
        "load": lambda: backlog.load("pr-9"),
        "add": lambda: backlog.add("pr-9", "more"),
        "edit": lambda: backlog.edit("pr-9", "x", "words"),
        "remove": lambda: backlog.remove("pr-9", "x"),
        "move": lambda: backlog.move("pr-9", "x", 1),
        "mark_sent": lambda: backlog.mark_sent("pr-9", first["id"]),
        "restore": lambda: backlog.restore_sent("pr-9", first["id"]),
    }
    refused = [w for w, call in writes.items() if refuses(call)]
    check(refused == list(writes), f"backlog as {how}: every read and change is refused", refused)
    check(contents(path) == before, f"backlog as {how}: the queue is not overwritten")
    check(backlog.counts() == {"pr-5": 1},
          f"backlog as {how}: the counts skip it and still count the others")

root = ROOT / "backlog-missing"
state.adopt(root)
check(backlog.load("pr-9") == {"items": [], "sent": [], "held": False}, "a backlog with no file reads as empty")
'

section "the page is told why, and still draws the rest of the board"

probe '
import threading, urllib.error, urllib.request
from pullman import features, server, snapshot

root = ROOT / "page"
state.adopt(root)
(root / "todos.json").write_text("[{ not json")
(root / "todos-removed.json").write_text("{}")
backlog.directory().mkdir(parents=True, exist_ok=True)
(backlog.directory() / "pr-9.json").write_text("[]")

board = types.SimpleNamespace(
    cfg=types.SimpleNamespace(name="page", repo_root=root, work=types.SimpleNamespace(prefix=None)),
    features={name: True for name in features.ROUTE_FEATURES.values()},
    forget_snapshot=lambda: None,
)
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{httpd.server_address[1]}"

def call(method, path, body=None):
    headers = {server.TOKEN_HEADER: "tok", "Content-Type": "application/json"}
    req = urllib.request.Request(base + path, data=body, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req) as res:
            return res.status, json.loads(res.read())
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read())

status, body = call("POST", "/api/todo", json.dumps({"action": "add", "prompt": "x"}).encode())
check(status == 409 and str(root / "todos.json") in body.get("error", ""),
      f"adding a card answers 409 naming the card file", (status, body))
status, body = call("GET", "/api/backlog?subject=pr-9")
check(status == 409 and "pr-9.json" in body.get("error", ""),
      f"opening a backlog answers 409 naming its file", (status, body))
httpd.shutdown()

view = types.SimpleNamespace(_sessions_live=lambda: [], _live_read_ok=True,
                             _work_cards=lambda: snapshot.Board._work_cards(view))
check(snapshot.Board._todos_view(view) == [], "the snapshot draws an unreadable card file as no cards")
check(snapshot.Board._trash_view(view) == [], "and an unreadable trash as nothing to restore")
'

section "a change to an unreadable pull request record or dismissal list is refused"

probe '
from pullman import workflow

for how in shapes("dict"):
    state.adopt(ROOT / ("record-" + how.replace(" ", "-")))
    workflow.set_claude_id("7", "main", "conv-1")
    workflow.set_pinned("7", True)
    path = workflow.directory() / "pr-7.json"
    unreadable(path, how)
    before = contents(path)
    calls = {
        "pin": lambda: workflow.set_pinned("7", False),
        "review": lambda: workflow.record_review("7", "READY TO MERGE", "abc"),
        "clear": lambda: workflow.clear_review("7"),
        "conversation": lambda: workflow.set_claude_id("7", "main", "conv-2"),
        "gate": lambda: workflow.record_gate("7", 1, "abc", "log", "exit"),
        "read id": lambda: workflow.claude_id("7", "main"),
        "read superseded": lambda: workflow.superseded_ids("7", "main"),
    }
    refused = [c for c, call in calls.items() if refuses(call)]
    check(refused == list(calls), f"record as {how}: every change and id read is refused", refused)
    check(contents(path) == before, f"record as {how}: the record is not overwritten")
    check(workflow.pinned("7") is False, f"record as {how}: the pin, display only, reads as off")

for how in shapes():
    state.adopt(ROOT / ("dismissed-" + how.replace(" ", "-")))
    workflow.remember_dismissed("7", "seven", ["main"])
    path = workflow.directory() / "dismissed.json"
    unreadable(path, how)
    before = contents(path)
    calls = {
        "dismiss": lambda: workflow.remember_dismissed("8", "eight", ["main"]),
        "forget": lambda: workflow.forget_dismissed("7"),
        "list": lambda: workflow.recently_dismissed(),
    }
    refused = [c for c, call in calls.items() if refuses(call)]
    check(refused == list(calls), f"dismissals as {how}: every change and read is refused", refused)
    check(contents(path) == before, f"dismissals as {how}: the list is not overwritten")

state.adopt(ROOT / "records-missing")
check(workflow.claude_id("7", "main") is None and workflow.recently_dismissed() == [],
      "missing files still read as empty")
workflow.set_claude_id("7", "main", "conv-1")
workflow.remember_dismissed("7", "seven", ["main"])
check(workflow.claude_id("7", "main") == "conv-1"
      and [e["pr"] for e in workflow.recently_dismissed()] == ["7"],
      "and are written as before")
'

section "an unreadable gate record means a gate may be running, so none starts"

probe '
from pullman import config, workflow
from pullman.actions.common import ActionError
from pullman.actions.gate import start_gate

for how in shapes("dict"):
    root = ROOT / ("gate-" + how.replace(" ", "-"))
    state.adopt(root)
    tree = root / "tree"
    tree.mkdir()
    marker = root / "ran"
    workflow.record_gate("7", os.getpid(), "abc", "log", str(root / "old.exit"))
    exit_file = workflow.directory() / "gate-7.exit"
    exit_file.write_text("0")
    path = workflow.directory() / "pr-7.json"
    unreadable(path, how)
    before = contents(path)
    gate = config.GateConfig(run=f"touch {marker}")
    try:
        start_gate({"pr": "7", "sha": "abc"}, tree, gate)
        why = None
    except ActionError as exc:
        why = (exc.status, str(exc))
    time.sleep(0.3)
    check(why is not None and why[0] == 409 and str(path) in why[1]
          and "may already be running" in why[1],
          f"gate record as {how}: the start is refused, naming the file", why)
    check(not marker.exists() and exit_file.exists() and contents(path) == before,
          f"gate record as {how}: nothing runs, and neither the exit file nor the record is touched")
'

section "the poll, the supervisors and a session start survive an unreadable record"

probe '
from pullman import account_mover, account_moves, conversations, coordinator, workflow
from pullman.actions.claude import _claude_command
from pullman.actions.common import ActionError

root = ROOT / "poll"
state.adopt(root)
workflow.set_claude_id("7", "main", "conv-7")
workflow.record_review("8", "READY TO MERGE", "head8")
workflow.set_claude_id(sessions.COORD_ID, sessions.COORD_KIND, "conv-coord")
path = workflow.directory() / "pr-7.json"
path.write_text("[{ not json")
coord = workflow.directory() / f"pr-{sessions.COORD_ID}.json"
coord.write_text("[]")

got = workflow.snapshot([{"number": 7, "head_sha": "h"}, {"number": 8, "head_sha": "head8"}], {})
check("7" not in got and got.get("8", {}).get("review") == "READY TO MERGE",
      "the workflow snapshot leaves the unreadable pull request out and draws the others", got)

conversations._scan = lambda: {}
live = [sessions.Session(name="rocket-pr-7", pr="7", kind="main", touched=1.0)]
check(conversations.follow(live) == {}, "following conversations skips the unreadable record")
work = sessions.Session(name="rocket-work-aaa1", pr="7", kind="work", touched=1.0)
check(workflow_poll.linked_prs(work.pr, {"7": {}}, {}) == [],
      "a task session with an unreadable record is attributed to nothing")
cfg = types.SimpleNamespace(fresh_above_tokens=1)
check(coordinator.context_full(cfg, 0.0, {}) is False, "an unreadable coordinator record is not full")

for fresh in (False, True):
    try:
        _claude_command("7", "main", root, fresh)
        why = None
    except ActionError as exc:
        why = (exc.status, str(exc))
    check(why is not None and why[0] == 409 and str(path) in why[1],
          f"starting a session (fresh={fresh}) is refused with the file named", why)
check(contents(path) == b"[{ not json", "and the record is not overwritten")

moved = []
account_mover.move_session = lambda *a: moved.append(a)
account_mover.owe_login_restarts = lambda *a: None
account_moves.process_table = lambda: [{"pid": 100, "ppid": 1, "command": "bash"},
                                       {"pid": 101, "ppid": 100, "command": "claude --resume x"}]
class Engine:
    def launched(self, name):
        return (root, 100)
from pullman import account_watch
from pullman.drivers import Drivers
server = types.SimpleNamespace(
    terminals=types.SimpleNamespace(get=lambda name: None),
    board=types.SimpleNamespace(cfg=types.SimpleNamespace(repo_root=root), accounts=None),
    move_waiting={},
    account_watch=account_watch.Watch(),
    drivers=Drivers(),
)
account_moves.begin("work", ["rocket-pr-7"])
got = account_mover.advance_account_move(server, Engine(), live, {"rocket-pr-7": (False, 0.0, "")},
                                         {"rocket-pr-7": 1.0})
check(str(path) in (got["waiting"].get("rocket-pr-7") or "") and not moved
      and account_moves.pending()["sessions"] == ["rocket-pr-7"],
      "an account move holds the session, says why, and keeps it owed", got)
'

section "the page is refused a pin or a dismissal on an unreadable file, and nothing is ended"

probe '
import threading, urllib.error, urllib.request
from pullman import features, server, snapshot, workflow

root = ROOT / "page-records"
state.adopt(root)
workflow.set_pinned("7", True)
(workflow.directory() / "pr-7.json").write_text("[]")
(workflow.directory() / "dismissed.json").write_text("{}")

class Recorder:
    killed = []
    def live(self):
        return [sessions.Session(name="rocket-pr-7", pr="7", kind="main", touched=1.0)]
    def kill(self, name):
        self.killed.append(name)
engine = Recorder()
backends.current = lambda: engine

board = types.SimpleNamespace(
    cfg=types.SimpleNamespace(name="page", repo_root=root),
    features={name: True for name in features.ROUTE_FEATURES.values()},
    forget_snapshot=lambda: None,
    pull=lambda number: None,
)
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{httpd.server_address[1]}"

def call(path, payload):
    headers = {server.TOKEN_HEADER: "tok", "Content-Type": "application/json"}
    req = urllib.request.Request(base + path, data=json.dumps(payload).encode(),
                                 method="POST", headers=headers)
    try:
        with urllib.request.urlopen(req) as res:
            return res.status, json.loads(res.read())
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read())

status, body = call("/api/pr/pin", {"pr": "7", "pinned": False})
check(status == 409 and "pr-7.json" in body.get("error", ""),
      "unpinning answers 409 naming the record", (status, body))
status, body = call("/api/pr/dismiss", {"pr": "7", "title": "seven"})
check(status == 409 and "dismissed.json" in body.get("error", "") and engine.killed == [],
      "dismissing answers 409 naming the list, and ends no session", (status, body, engine.killed))
httpd.shutdown()

view = types.SimpleNamespace(_sessions_live=lambda: [], _live_read_ok=True)
check(snapshot.Board._trash_view(view) == [], "the snapshot draws an unreadable dismissal list as empty")
'

finish
