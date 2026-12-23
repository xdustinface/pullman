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

finish
