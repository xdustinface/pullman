#!/usr/bin/env bash
# The server's route table: every route it lists is reached by its own method
# and path, nothing else is, and a path it does not list is answered the way the
# board always answered one.
#
# The one server started is bound to an ephemeral loopback port with a stand-in
# board, and every table entry is swapped for a recorder, so no handler runs.
# Run standalone:
#
#   bash tests/board-routes-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

out=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import json, threading, types, urllib.error, urllib.request
from pullman import features, server, state

H = server.BoardHandler
TABLES = ("GET_ROUTES", "POST_ROUTES", "RAW_POST_ROUTES")

# Every route the board answers, so a dropped one fails here.
WANT = {
    "GET_ROUTES": {
        "/", "/project.css", "/board-theme.js", "/api/sessions", "/api/workflow", "/api/artifacts", "/api/artifact", "/api/review", "/api/saved", "/api/backlog",
        "/api/pr-detail", "/api/pr-commits", "/api/pr-commit", "/api/pr-opening", "/api/pr-conversation", "/api/pr-files", "/api/pr-file", "/api/devices", "/api/adb-pair", "/api/term",
        "/api/term/history", "/api/state", "/api/pause", "/api/history", "/api/refs", "/api/ref", "/api/search", "/api/pulls", "/api/pulls/counts",
        "/api/issues", "/api/issue", "/api/issue/options",
        "/api/mentionable", "/api/clipboard/files", "/api/drop", "/api/drop/look", "/api/healthz", "/api/agent", "/api/agent/output", "/api/coordinator/log",
    },
    "POST_ROUTES": {
        "/api/pause", "/api/reprioritize", "/api/run", "/api/run/stop", "/api/pr/dismiss", "/api/pr/pin", "/api/pr/hand",
        "/api/pr/restore", "/api/pr/park", "/api/pr/ask-again", "/api/backlog", "/api/todo", "/api/categories", "/api/whats-left", "/api/account", "/api/account/moved",
        "/api/adb-pair", "/api/settings", "/api/session", "/api/ask", "/api/coordinator",
        "/api/coordinator/message",
        "/api/term/input", "/api/term/note", "/api/term/resize", "/api/term/paste",
        "/api/gate", "/api/refresh", "/api/clipboard", "/api/clipboard/files", "/api/reveal", "/api/pr/open-editor",
        "/api/pr/self-review", "/api/pr/ready", "/api/pr/run", "/api/pr/viewed", "/api/issue/state", "/api/issue/edit", "/api/issue/comment", "/api/issue/task", "/api/issue/text", "/api/pr/task", "/api/pr/text", "/api/pr/rerun", "/api/pr/comment", "/api/pr/reply",
        "/api/pr/resolve", "/api/pr/line-comment", "/api/pr/review", "/api/agent", "/api/restart",
    },
    "RAW_POST_ROUTES": {"/api/drop"},
}
for table in TABLES:
    got = set(getattr(H, table))
    print(table, "routes", "same" if got == WANT[table] else sorted(got ^ WANT[table]))
    strays = [r for r, fn in getattr(H, table).items() if getattr(H, fn.__name__, None) is not fn]
    print(table, "handlers", strays or "all on the handler")


def recorder(table, route):
    def answer(handler, arg):
        handler._json(200, {"table": table, "route": route, "arg": arg})
    return answer


for table in TABLES:
    setattr(H, table, {r: recorder(table, r) for r in getattr(H, table)})

forgot = []
ALL_ON = {name: True for name in features.ROUTE_FEATURES.values()}
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="routes"), features=ALL_ON,
                              forget_snapshot=lambda: forgot.append(True))
state.adopt(state.default_dir("routes"))
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
base = f"http://127.0.0.1:{httpd.server_address[1]}"


def call(method, path, body=None, kind="application/json", token="tok"):
    headers = {"Content-Type": kind} if body is not None else {}
    if token:
        headers[server.TOKEN_HEADER] = token
    req = urllib.request.Request(base + path, data=body, method=method, headers=headers)
    try:
        with urllib.request.urlopen(req) as res:
            status, raw = res.status, res.read()
    except urllib.error.HTTPError as exc:
        status, raw = exc.code, exc.read()
    try:
        return status, json.loads(raw)
    except ValueError:
        return status, raw[:20]


missed = []
# The routes whose reply left the last snapshot in place.
kept = {"GET": [], "POST": []}
for table, method in (("GET_ROUTES", "GET"), ("POST_ROUTES", "POST")):
    for route in WANT[table]:
        forgot.clear()
        if method == "GET":
            status, got = call("GET", route + "?q=1")
            want_arg = {"q": ["1"]}
        else:
            status, got = call("POST", route, b'{"x": 1}')
            want_arg = {"x": 1}
        if status != 200 or got != {"table": table, "route": route, "arg": want_arg}:
            missed.append((method, route, status, got))
        if not forgot:
            kept[method].append(route)
forgot.clear()
status, got = call("POST", "/api/drop?name=a.png", b"\x89PNG", "application/octet-stream")
if got != {"table": "RAW_POST_ROUTES", "route": "/api/drop", "arg": {"name": ["a.png"]}}:
    missed.append(("POST", "/api/drop", status, got))
print("reached", missed or "every route")
print("reads keep the snapshot", len(kept["GET"]) == len(WANT["GET_ROUTES"]))
print("writes keep it", sorted(kept["POST"]), "upload", not forgot)

print("slash", call("GET", "/api/state/")[1]["route"])
print("get unknown", *call("GET", "/api/nope"))
print("post unknown", *call("POST", "/api/nope", b"{}"))
print("post unknown bad body", call("POST", "/api/nope", b"not json")[0])
print("post to a get route", *call("POST", "/api/state", b"{}"))
print("get a post route", *call("GET", "/api/run"))
print("octet elsewhere", *call("POST", "/api/run", b"{}", "application/octet-stream"))
print("form", call("POST", "/api/run", b"a=1", "application/x-www-form-urlencoded")[0])
print("no token", call("GET", "/api/state", token="")[0], call("POST", "/api/run", b"{}", token="")[0])
print("missing asset", *call("GET", "/js/nope.js"))
print("asset", call("GET", "/board.css")[0])

# Every feature off: each route that needs one answers 404 and its handler never
# runs, while a core route still answers.
board.features = {}
ran = []
for route, wanted in sorted(features.ROUTE_FEATURES.items()):
    for table, method in (("GET_ROUTES", "GET"), ("POST_ROUTES", "POST")):
        if route not in WANT[table]:
            continue
        status, got = call(method, route, None if method == "GET" else b"{}")
        if status != 404 or wanted not in str(got.get("error")):
            ran.append((method, route, status, got))
print("feature off", ran or "every gated route refused")
print("core still", call("GET", "/api/state")[0])
httpd.shutdown()
PY
)

expect() {
    if printf '%s\n' "$out" | contains -xF "$1"; then
        pass "$2"
    else
        fail "$2 (wanted '$1'): $out"
    fi
}

for table in GET_ROUTES POST_ROUTES RAW_POST_ROUTES; do
    expect "$table routes same" "$table lists every route the board answers, and no other"
    expect "$table handlers all on the handler" "and each $table entry is a method of the handler"
done
expect "reached every route" "each route reaches its own entry with its query or body"
expect "reads keep the snapshot True" "a read leaves the last snapshot in place"
expect "writes keep it ['/api/term/input', '/api/term/note', '/api/term/paste', '/api/term/resize'] upload False" \
    "every write but a terminal's keys drops it before the reply, so the next poll shows the write"
expect "slash /api/state" "a trailing slash names the same route"
expect 'get unknown 404 {'"'"'error'"'"': '"'"'no such endpoint'"'"'}' "an unknown GET is a 404"
expect 'post unknown 404 {'"'"'error'"'"': '"'"'no such endpoint'"'"'}' "an unknown POST is a 404"
expect "post unknown bad body 400" "and its body is read first, so a broken one is refused as before"
expect 'post to a get route 404 {'"'"'error'"'"': '"'"'no such endpoint'"'"'}' "a GET route does not answer a POST"
expect 'get a post route 404 {'"'"'error'"'"': '"'"'no such endpoint'"'"'}' "a POST route does not answer a GET"
expect 'octet elsewhere 403 {'"'"'error'"'"': '"'"'a POST to this board must be application/json'"'"'}' \
    "only a raw route accepts a body that is not JSON"
expect "form 403" "a form post is refused before any route"
expect "no token 401 401" "and so is a request without the token"
expect 'missing asset 404 {'"'"'error'"'"': '"'"'no such asset'"'"'}' "a script path is served as an asset, not an endpoint"
expect "asset 200" "and a real one is served"
expect "feature off every gated route refused" "a route whose feature is off answers 404 and never reaches its handler"
expect "core still 200" "while a core route answers on the same board"

section "the page learns of updated code, and what a restart would cut off"

out=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import pathlib, threading, time, types
from pullman import account_moves, adbpair, drivers, restart, server, state as board_state
from pullman.actions import categories
from pullman.antigravity_driver import AntigravityDriver
from pullman.codex_driver import CodexDriver

board_state.adopt(board_state.default_dir("routes"))
signing = [False]
accounts = types.SimpleNamespace(sign_ins=types.SimpleNamespace(waiting=lambda: signing[0]))
board = types.SimpleNamespace(cfg=types.SimpleNamespace(name="routes"), features={}, accounts=accounts, forget_snapshot=lambda: None)
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)

page = ["1"]
server.page_version = lambda: page[0]
print("same code", httpd.update(), httpd.matching_page_version())
page[0] = "2"
print("page alone", httpd.update(), httpd.matching_page_version())
httpd.code_watch.code = {**httpd.code_watch.code, server.__file__: "older"}
page[0] = "3"
print("new code", httpd.update(), httpd.matching_page_version())
restart._launch_home = pathlib.Path("/elsewhere")
print("on a worktree", httpd.update()["home"] == str(restart.home()))
restart._launch_home = None

cut = {}
def holds(what):
    cut[what] = httpd.update()["cuts"]
# Codex is asked in a thread, so its answer shows on a later update.
drivers.LEFT_RUNNING_SECONDS = 0
def answered(named):
    deadline = time.monotonic() + 10
    while bool(cuts := httpd.update()["cuts"]) != named and time.monotonic() < deadline:
        time.sleep(0.01)
    return cuts
account_moves.claim("routes-pr-1")
holds("being moved, restarted")
account_moves.release("routes-pr-1")
signing[0] = True
holds("sign-in")
signing[0] = False
paired = threading.Event()
adbpair._run, adbpair.qr_svg = lambda pairing: paired.wait(10), lambda payload: ""
pairing = adbpair.start()
holds("phone")
adbpair.cancel(pairing.id)
paired.set()
with categories._filing:
    holds("filing")
httpd.autosend._waits["w"] = (0.0, None)
holds("queued prompt")
httpd.autosend._waits.clear()
httpd.autosend._deferred.add("w")
holds("about to be sent")
httpd.autosend._deferred.clear()

state = ["starting"]
class Agy(AntigravityDriver):
    def state(self):
        return state[0]
commands = {}
answers, asked = threading.Event(), []
class Codex(CodexDriver):
    def state(self):
        return state[0]
    def background_commands(self, thread=None):
        asked.append(thread)
        answers.wait(10)
        return commands.get(thread, 0)
httpd.drivers.add("routes-pr-2", Agy("routes-pr-2"))
holds("agent that is starting")
state[0] = "working"
holds("runs inside the board")
codex = Codex("routes-pr-2", proxy_argv=["x"], stdio_argv=["x"])
httpd.drivers.add("routes-pr-2", codex)
codex.transport, codex.thread = "stdio", "main"
holds("inside the board")
state[0] = "idle"
began = time.monotonic()
holds("starting or runs inside")
holds("an agent that is starting or")
print("silent Codex", time.monotonic() - began < 5, len(asked) <= 1)
answers.set()
print("idle inside", answered(False))
answers.clear()
httpd.drivers.touch("routes-pr-2")
holds("is starting or runs")
answers.set()
answered(False)
codex._remember("child", "turn", {"id": "call"})
holds("or runs inside the board")
codex._forget("child")
commands["main"] = 1
answered(True)
holds("starting or runs inside the board")
commands.clear()
print("command over", answered(False))
codex._children["ended"] = ("call", "turn")
commands["ended"] = 1
print("ended subagent", answered(True) == cut["starting or runs inside the board"])
state[0] = "exited"
print("exited inside", httpd.update()["cuts"])
state[0] = "working"
codex.transport = "proxy"
codex.converge = types.SimpleNamespace(proc=object())
holds("Converge run")
codex.converge = None
print("names each", all(len(said) == 1 and what in said[0] for what, said in cut.items()), cut)
print("free again", httpd.update()["cuts"])
httpd.server_close()
PY
)

expect "same code None 1" "a board on current code offers no restart"
expect "page alone None 2" "nor does a change to the page alone, which an open page takes at once"
expect "new code {'home': None, 'cuts': []} 2" "updated code is offered, and an open page waits for it"
expect "on a worktree True" "a board on a worktree picked by hand restarts on that worktree"
printf '%s' "$out" | contains "names each True" && pass "each thing a restart would cut off is named" || fail "cuts: $out"
expect "silent Codex True True" "a Codex that does not answer holds up no update, is asked once and is named"
expect "idle inside []" "an idle Codex session inside the board that left nothing running is not named"
expect "command over []" "nor once its command ended"
expect "ended subagent True" "a command that an ended subagent left running is named"
expect "exited inside []" "nor is one whose process is gone"
expect "free again []" "and none once those are over"

finish
