#!/usr/bin/env bash
# Guard the search that runs when the board's own search finds nothing: what it
# asks GitHub, and how the answer is drawn.
#
# Three things fail silently here if they regress:
#
#   1. The fallback must only ever fire when *nothing* on the board matched. Ask
#      the question per column and a pull request sitting in Stale sends the
#      reader to GitHub for something they already have.
#   2. A body is somebody else's text arriving in a page that builds HTML by
#      concatenation. It has to come out as words.
#   3. An answer that lands after the reader has typed something else must be
#      dropped, not drawn under the new query.
#
# Run standalone:
#
#   bash scripts/tests/board-ghsearch-test.sh
set -uo pipefail

cd "$(git rev-parse --show-toplevel)"
ROOT=$PWD
HTML="scripts/board/web/index.html"
PROVIDER="scripts/board/providers/github.py"
SERVER="scripts/board/server.py"

FAILURES=0
fail() { printf '  NOT OK  %s\n' "$1" >&2; FAILURES=$((FAILURES + 1)); }
pass() { printf '  ok  %s\n' "$1"; }

for f in "$HTML" "$PROVIDER" "$SERVER"; do
    [ -f "$f" ] || { fail "$f is missing"; exit 1; }
done

echo "== the fallback fires only when the board has nothing =="

# The score map covers every column, so it is the only honest reading of
# "nothing here matches". Asked of one column's list instead, a hit sitting in
# Stale or In progress would still be answered with a trip to GitHub.
grep -qF 'scores && scores.size === 0 && query' "$HTML" ||
    fail "the fallback no longer keys on the whole score map, so a match in another column can still trigger it"
pass "it asks GitHub only when no column matched"

grep -qF 'GH_SEARCH = { query: "", state: "idle", results: [], open: null }' "$HTML" ||
    fail "nothing resets the fallback, so its results outlive the search that asked for them"
pass "the results are dropped once the search stops being the empty one"

# Per keystroke this is a round trip per letter, none of which anybody asked.
grep -qF 'GH_SEARCH_DEBOUNCE_MS' "$HTML" || fail "the search is no longer debounced"
grep -qE 'if \(GH_SEARCH\.query !== wanted\) return' "$HTML" ||
    fail "a reply is no longer checked against the query that asked for it"
pass "it is debounced, and a late reply is dropped rather than drawn"

echo
echo "== what is asked of GitHub =="

grep -qF 'SEARCH_TTL_SECONDS' "$PROVIDER" || fail "the search is no longer cached, so every poll re-asks"
grep -qF 'SEARCH_BODY_MAX' "$PROVIDER" || fail "the body is no longer bounded"
grep -qF 'SEARCH_QUERY_MIN' "$PROVIDER" || fail "a one-letter query is no longer refused before the round trip"
pass "cached briefly, bounded body, and a floor on the query"

# Driven through the provider with `run` replaced, rather than read off the
# source. The failure that matters now is half of one: a list with no pull
# requests in it reads as "there are none" rather than "that half did not
# answer", so caching it would hide every pull request for the whole TTL.
out=$(PYTHONPATH="$ROOT/scripts/board" python3 - <<'PYSRC'
import json
import providers.github as gh

def row(n, pull, updated, state="open"):
    return {"number": n, "title": "t%d" % n, "state": state, "isPullRequest": pull,
            "author": {"login": "a"}, "labels": [], "updatedAt": updated,
            "commentsCount": 0, "url": "u", "body": ""}

asked = []
FAIL = None
def fake(argv, timeout=None):
    kind = argv[2]
    asked.append(kind)
    if FAIL in (kind, "both"):
        raise RuntimeError("gh is down")
    if kind == "issues":
        return json.dumps([row(i, False, "2026-01-%02d" % i) for i in range(1, 13)])
    return json.dumps([row(100 + i, True, "2026-02-%02d" % i, "merged" if i % 2 else "closed")
                       for i in range(1, 13)])
gh.run = fake

class Cfg:
    repo = "o/r"

g = gh.GitHubPRProvider(Cfg())
got = g.search("backup restore")
print("asked", sorted(set(asked)))
print("kinds", sum(r["pull"] for r in got), sum(not r["pull"] for r in got))
print("states", sorted({r["state"] for r in got if r["pull"]}))
print("newest-first", [r["updated"] for r in got] == sorted((r["updated"] for r in got), reverse=True))

FAIL = "prs"
g = gh.GitHubPRProvider(Cfg())
half = g.search("backup restore")
print("half", len(half), all(not r["pull"] for r in half), "backup restore" in g._searches)

FAIL = "both"
g = gh.GitHubPRProvider(Cfg())
print("none", g.search("backup restore"), "backup restore" in g._searches)
PYSRC
)
echo "$out" | grep -q "^asked \['issues', 'prs'\]" \
    && pass "both kinds are asked, each on its own" || fail "a kind is not asked: $out"
echo "$out" | grep -q "^kinds 6 6" \
    && pass "neither kind crowds the other out of the screen" || fail "unbalanced: $out"
echo "$out" | grep -q "^states \['closed', 'merged'\]" \
    && pass "merged and closed pull requests come back, not only open ones" || fail "states: $out"
echo "$out" | grep -q "^newest-first True" \
    && pass "and the merged list is newest first regardless of kind" || fail "order: $out"
echo "$out" | grep -q "^half 12 True False" \
    && pass "a kind that fails still leaves the other's answer, and caches nothing" \
    || fail "a failed half is cached or drops the other: $out"
echo "$out" | grep -q "^none \[\] False" \
    && pass "and a search that fails outright caches nothing, so retyping retries it" \
    || fail "total failure: $out"

# The balance itself, as a function, where the edges are cheap to reach.
out=$(PYTHONPATH="$ROOT/scripts/board" python3 - <<'PYSRC'
from providers.github import balance_search, SEARCH_LIMIT
def rows(n, pull):
    return [{"pull": pull, "updated": "%02d" % i} for i in range(n)]
for i, p in ((12, 12), (2, 12), (12, 1), (0, 5), (0, 0)):
    got = balance_search(rows(i, False), rows(p, True))
    print(i, p, sum(not r["pull"] for r in got), sum(r["pull"] for r in got), len(got) <= SEARCH_LIMIT)
PYSRC
)
[ "$(echo "$out" | sed -n 1p)" = "12 12 6 6 True" ] \
    && pass "with plenty of both, each kind gets half" || fail "even: $out"
[ "$(echo "$out" | sed -n 2p)" = "2 12 2 10 True" ] \
    && pass "a kind with few matches leaves its room to the other" || fail "backfill: $out"
[ "$(echo "$out" | sed -n 3p)" = "12 1 11 1 True" ] \
    && pass "in either direction" || fail "backfill reverse: $out"
[ "$(echo "$out" | sed -n 4p)" = "0 5 0 5 True" ] \
    && pass "a query matching only pull requests still fills the list with them" \
    || fail "prs only: $out"
[ "$(echo "$out" | sed -n 5p)" = "0 0 0 0 True" ] \
    && pass "and nothing matching is an empty list" || fail "empty: $out"

echo
echo "== the answer is drawn, and never trusted =="

if ! command -v node >/dev/null 2>&1; then
    echo "  --  skipped: node is not installed, so the rendering cannot be driven"
else
    GJS=$(mktemp -t board-ghsearch-XXXXXX.js)
    if python3 - "$ROOT" "$GJS" <<'EXTRACT'
import pathlib, sys
root, out = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
page = (root / "scripts/board/web/index.html").read_text()
chunks = [
    "const esc = s => String(s == null ? '' : s).replace(/[&<>\"]/g,"
    " c => ({'&':'&amp;','<':'&lt;','>':'&gt;','\"':'&quot;'}[c]));",
    "const ageSpan = (since) => '<span>' + since + '</span>';",
    "let GH_SEARCH = { query: '', state: 'idle', results: [], open: null };",
]
start = page.index("const LINK_ENTITIES = {")
chunks.append(page[start : page.index("\n}\n", page.index("function safeHref(url) {")) + 3])
for name in ("function ghBody(text) {", "function ghRowHTML(r) {",
             "function ghOverviewHTML(r) {", "function ghResultsHTML(query) {"):
    start = page.index(name)
    chunks.append(page[start : page.index("\n}\n", start) + 3])
harness = (root / "scripts/tests/fixtures/board-ghsearch-harness.js").read_text()
out.write_text("\n".join(chunks) + "\n" + harness)
EXTRACT
    then
        if OUT=$(node "$GJS" 2>&1); then
            echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
        else
            fail "rendering: $(echo "$OUT" | grep -A1 FAIL | head -8 | tr '\n' ' ')"
        fi
    else
        fail "could not extract the search rendering from the page — renamed?"
    fi
    rm -f "$GJS"
fi

echo
if [ "$FAILURES" -eq 0 ]; then
    echo "board-ghsearch-test: all checks passed"
    exit 0
fi
echo "board-ghsearch-test: $FAILURES check(s) failed" >&2
exit 1
