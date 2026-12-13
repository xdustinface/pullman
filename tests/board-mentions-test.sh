#!/usr/bin/env bash
# Guard the status of pull request and issue mentions: one read answers many, a missing
# reference hides only itself, an outage is never cached, and the page draws what it gets.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

expect() {
    if printf '%s\n' "$out" | contains -xF "$1"; then
        pass "$2"
    else
        fail "$2 (wanted '$1'): $out"
    fi
}

echo "== what is asked of GitHub =="

# A real `gh` on PATH, since the exit status of a partly failed read is the point.
BIN="$(mktemp -d)"
cat > "$BIN/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$GH_SAW"
echo asked >> "$GH_SAW.count"
cat "$GH_SAYS"
exit 1
SH
chmod +x "$BIN/gh"

out=$(PATH="$BIN:$PATH" GH_SAW="$BIN/saw" GH_SAYS="$BIN/says" PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
import os
from pathlib import Path
from pullman.providers import github as gh

SAW, SAYS = Path(os.environ["GH_SAW"]), Path(os.environ["GH_SAYS"])
COUNT = Path(f"{SAW}.count")

class Cfg:
    repo = "acme/rocket"
    author = None

def says(data, errors=()):
    SAYS.write_text(json.dumps({"data": data, "errors": list(errors)}))

def pr(state, draft=False):
    return {"issueOrPullRequest": {"__typename": "PullRequest", "state": state, "isDraft": draft}}

def issue(state, reason=None):
    return {"issueOrPullRequest": {"__typename": "Issue", "state": state, "stateReason": reason}}

def asks():
    return len(COUNT.read_text().splitlines()) if COUNT.exists() else 0

for name, node, want in [
    ("open", pr("OPEN"), "open"), ("draft", pr("OPEN", True), "draft"),
    ("merged", pr("MERGED", True), "merged"), ("closed", pr("CLOSED", True), "closed"),
    ("issue", issue("OPEN", "REOPENED"), "issue_open"), ("done", issue("CLOSED", "COMPLETED"), "issue_completed"),
    ("no reason", issue("CLOSED"), "issue_completed"), ("not planned", issue("CLOSED", "NOT_PLANNED"), "issue_skipped"),
    ("duplicate", issue("CLOSED", "DUPLICATE"), "issue_skipped"),
]:
    got = gh.ref_state(node["issueOrPullRequest"])
    print("state", name, "right" if got == want else got)

g = gh.GitHubPRProvider(Cfg())
before = asks()
says({"q0": pr("MERGED"), "q1": {"issueOrPullRequest": None}, "q2": None, "q3": None},
     [{"type": "NOT_FOUND", "path": ["q1", "issueOrPullRequest"]}, {"type": "NOT_FOUND", "path": ["q2"]},
      {"type": "SOMETHING", "path": ["q3"]}])
wanted = ["Acme/a#1", "acme/b#2", "acme/c#3", "acme/d#4", "acme/a#1"]
print("partial", g.refs(wanted))
sent = SAW.read_text()
print("one read", asks() - before, "o0=acme" in sent, "r3=d" in sent, "number: 4)" in sent, "acme/" in sent)

before = asks()
says({"q0": pr("OPEN")})
print("again", g.refs(["ACME/d#4", "acme/a#1", "acme/b#2"]), asks() - before)
g._refs = {key: (at - gh.REFS_TTL_SECONDS, state) for key, (at, state) in g._refs.items()}
says({"q0": issue("OPEN"), "q1": pr("CLOSED")})
print("aged", g.refs(["acme/a#1", "acme/b#2", "acme/d#4"]), asks() - before)

for name, raw in [("limit", {"data": None, "errors": [{"type": "RATE_LIMITED"}]}),
                  ("login", {"message": "Bad credentials", "status": "401"}), ("list", [])]:
    g = gh.GitHubPRProvider(Cfg())
    SAYS.write_text(json.dumps(raw))
    print(name, g.refs(["acme/a#1"]), g._refs)
SAYS.write_text("")
print("silent", g.refs(["acme/a#1"]), g._refs)

g._refs = {f"a/b#{n}": (0.0, "open") for n in range(1, gh.REFS_HELD_MAX + 2)}
says({"q0": pr("OPEN")})
g.refs(["acme/a#1"])
print("bounded", len(g._refs))
PYSRC
)
for name in open draft merged closed issue "done" "no reason" "not planned" duplicate; do
    expect "state $name right" "GitHub's answer for '$name' becomes the status the page draws"
done
expect "partial {'Acme/a#1': 'merged', 'acme/b#2': None, 'acme/c#3': None, 'acme/a#1': 'merged'}" \
    "a missing number or repo hides only itself, and an unexplained one is left out"
expect "one read 1 True True True False" "every reference goes into one query, its names as variables"
expect "again {'ACME/d#4': 'open', 'acme/a#1': 'merged', 'acme/b#2': None} 1" \
    "a held answer is not asked for again, whatever the case of its name"
expect "aged {'acme/a#1': 'merged', 'acme/b#2': 'issue_open', 'acme/d#4': 'closed'} 2" \
    "an old one is, except a merge"
for name in limit login list silent; do
    expect "$name {} {}" "no usable answer ($name) caches nothing"
done
expect "bounded 1" "the cache is emptied once it is full"
rm -rf "$BIN"

echo
echo "== the route =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import types
from pullman import server

class Gh:
    def __init__(self, states):
        self.states, self.asked = states, []
    def refs(self, wanted):
        self.asked.append(wanted)
        return self.states

def ask(gh, *refs):
    got = []
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=types.SimpleNamespace(github=gh)))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    server.BoardHandler._refs(h, {"ref": list(refs)} if refs else {})
    return got[0]

gh = Gh({"a/b#1": None})
print("ok", *ask(gh, "a/b#1"), gh.asked)
print("none", ask(Gh({}))[0])
print("down", ask(Gh({}), "a/b#1")[0])
bad = ["a/b#1\n", "a/b#0", "a/b#01", "a/b", "#1", "a/b/c#1", "@f/b#1", "-a/b#1", "a/b c#1", 'a/b"#1', "a/b#١"]
print("bad", {ask(gh, "a/b#1", ref)[0] for ref in bad}, len(gh.asked))
print("many", ask(gh, *["a/b#1"] * 51)[0], len(gh.asked))
PYSRC
)
expect "ok 200 {'ok': True, 'states': {'a/b#1': None}} [['a/b#1']]" "a hidden reference is an answer"
expect "none 200" "asking for nothing is not an error"
expect "down 502" "GitHub not answering is an error"
expect "bad {400} 1" "a name that is not exactly owner/repo#number is refused before GitHub is asked"
expect "many 400 1" "so are more than one batch"

echo
echo "== the page =="

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the page cannot be driven"
elif OUT=$(page_js "$FIXTURES/board-mentions-harness.js" 2>&1); then
    echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
else
    fail "page: $(echo "$OUT" | grep -v '^  ok' | head -12 | tr '\n' ' ')"
fi

finish
