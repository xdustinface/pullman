#!/usr/bin/env bash
# A state file that exists but cannot be read is unknown, never empty.
#
# The card file and the trash decide which work sessions the board may end and
# which backlogs it may delete. Read as empty, one bad byte in either ended every
# work session and deleted every card's queued prompts on the next maintenance
# pass, and the next save wrote an empty list over the cards themselves. A file
# that is simply missing still means "nothing saved yet".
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
import backends, backlog, sessions, state, todos, workflow_poll
from providers import UnreadableState
sessions.adopt('rocket')
ROOT = pathlib.Path(os.environ['WORK'])

def check(ok, what, got=None):
    print(('ok ' if ok else 'NOT OK ') + what + ('' if ok or got is None else f' (got {got!r})'))

def unreadable(path, how):
    if how == 'invalid JSON':
        path.write_text('[{ not json')
    elif how == 'a JSON object':
        path.write_text('{\"id\": \"aaa1\", \"prompt\": \"not a list\"}')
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

section "an unreadable card file or trash ends no work session and prunes no backlog"

probe '
class Recorder(backends.PoolPolicy):
    kind = "recorder"
    def __init__(self, live):
        self._live, self.killed = live, []
    def live(self):
        return self._live
    def kill(self, name):
        self.killed.append(name)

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
# both. The pull request session is idle too, and its rule never reads a card.
def maintain():
    pool = Recorder([work("aaa1", 1.0), work("bbb2", time.time()),
                     work("ccc3", time.time()),
                     sessions.Session(name="rocket-pr-99", pr="99", kind="main", touched=1.0)])
    backends.current = lambda: pool
    workflow_poll.SESSION_TTL = 60.0
    server = types.SimpleNamespace(last_maintenance=0.0,
                                   terminals=types.SimpleNamespace(sweep=lambda: []))
    log = io.StringIO()
    with contextlib.redirect_stdout(log):
        workflow_poll.maintain(server)
    kept = sorted(p.stem for p in backlog.directory().glob("*.json"))
    return sorted(pool.killed), kept, log.getvalue()

def name(card):
    return sessions.session_name(card, "work")

board("readable")
killed, kept, _ = maintain()
check(killed == sorted([name("aaa1"), name("ccc3"), "rocket-pr-99"])
      and kept == ["work-aaa1", "work-bbb2"],
      "a readable board still ends the idle and forgotten sessions and prunes the lost backlog")

for target in ("todos.json", "todos-removed.json"):
    for how in shapes():
        root = board(f"{target}-{how}".replace(" ", "-"))
        path = root / target
        unreadable(path, how)
        before = contents(path)
        killed, kept, log = maintain()
        check(killed == ["rocket-pr-99"],
              f"{target} as {how}: only the pull request session ends", killed)
        check(kept == ["work-aaa1", "work-bbb2", "work-ccc3"],
              f"{target} as {how}: every backlog survives", kept)
        check(log.count("ended no work session") == 1 and str(path) in log,
              f"{target} as {how}: the log says why once, naming the file", log)
        check(contents(path) == before, f"{target} as {how}: the file is left as it was")

root = board("missing")
(root / "todos.json").unlink()
(root / "todos-removed.json").unlink()
killed, kept, log = maintain()
check(killed == sorted([name("aaa1"), name("bbb2"), name("ccc3"), "rocket-pr-99"])
      and kept == [] and "ended no work session" not in log,
      "missing files still read as empty, so every card-less session and backlog goes")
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
    backlog.pop_top("pr-9")
    backlog.add("pr-9", "queued again")
    path = backlog.directory() / "pr-9.json"
    if how == "a JSON list":
        path.write_text("[]")
    else:
        unreadable(path, how)
    before = contents(path)
    writes = {
        "load": lambda: backlog.load("pr-9"),
        "add": lambda: backlog.add("pr-9", "more"),
        "edit": lambda: backlog.edit("pr-9", "x", "words"),
        "remove": lambda: backlog.remove("pr-9", "x"),
        "move": lambda: backlog.move("pr-9", "x", 1),
        "pop": lambda: backlog.pop_top("pr-9"),
        "restore": lambda: backlog.restore_sent("pr-9", first["id"]),
    }
    refused = [w for w, call in writes.items() if refuses(call)]
    check(refused == list(writes), f"backlog as {how}: every read and change is refused", refused)
    check(contents(path) == before, f"backlog as {how}: the queue is not overwritten")
    check(backlog.counts() == {"pr-5": 1},
          f"backlog as {how}: the counts skip it and still count the others")

root = ROOT / "backlog-missing"
state.adopt(root)
check(backlog.load("pr-9") == {"items": [], "sent": []}, "a backlog with no file reads as empty")
'

section "the page is told why, and still draws the rest of the board"

probe '
import threading, urllib.error, urllib.request
import features, server, snapshot

root = ROOT / "page"
state.adopt(root)
(root / "todos.json").write_text("[{ not json")
(root / "todos-removed.json").write_text("{}")
backlog.directory().mkdir(parents=True, exist_ok=True)
(backlog.directory() / "pr-9.json").write_text("[]")

board = types.SimpleNamespace(
    cfg=types.SimpleNamespace(name="page", repo_root=root, work=types.SimpleNamespace(prefix=None)),
    features={name: True for name in features.ROUTE_FEATURES.values()},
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

view = types.SimpleNamespace(_sessions_live=lambda: [], _live_read_ok=True)
check(snapshot.Board._todos_view(view) == [], "the snapshot draws an unreadable card file as no cards")
check(snapshot.Board._trash_view(view) == [], "and an unreadable trash as nothing to restore")
'

finish
