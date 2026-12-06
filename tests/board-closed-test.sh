#!/usr/bin/env bash
# Guard the closed pull requests dialog: GitHub is asked a page at a time with the
# right filter, a failure caches nothing, and the page appends and drops replies.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "== what is asked of GitHub =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
from pullman.providers import github as gh

def node(n, merged=True):
    return {"number": n, "title": "t%d" % n, "state": "MERGED" if merged else "CLOSED",
            "url": "u%d" % n, "updatedAt": "2026-12-06T10:00:00Z",
            "closedAt": "2026-12-05T09:00:00Z",
            "mergedAt": "2026-12-05T08:00:00Z" if merged else None,
            "body": None, "author": {"login": "a"},
            "labels": {"nodes": [{"name": "web"}]}, "comments": {"totalCount": 3}}

calls = []
FAIL = False
NEXT = True
def fake(argv, timeout=None):
    calls.append(argv)
    if FAIL:
        raise RuntimeError("gh is down")
    return json.dumps({"data": {"search": {
        "pageInfo": {"hasNextPage": NEXT, "endCursor": "CUR"},
        "nodes": [node(1), node(2, merged=False), {}]}}})
gh.run = fake

class Cfg:
    repo = "o/r"
    author = None

def q(argv):
    return next(a[2:] for a in argv if a.startswith("q="))

g = gh.GitHubPRProvider(Cfg())
page = g.closed("all", None)
print("query", q(calls[-1]))
print("no-after", not any(a.startswith("after=") for a in calls[-1]))
print("next", page["next"])
r1, r2 = page["results"]
print("row", r1["number"], r1["state"], r1["pull"], r1["labels"], r1["comments"], r1["body"] == "")
print("dated", r1["closed"], r2["closed"], r2["state"])

g.closed("all", None)
print("cached", len(calls))

g.closed("merged", "CUR")
print("merged", q(calls[-1]), "after=CUR" in calls[-1])
g.closed("closed", None)
print("unmerged", q(calls[-1]))

Cfg.author = "@me"
g = gh.GitHubPRProvider(Cfg())
g.closed("all", None)
print("author", q(calls[-1]))

NEXT = False
g = gh.GitHubPRProvider(Cfg())
print("last", g.closed("all", None)["next"])

FAIL = True
g = gh.GitHubPRProvider(Cfg())
print("failed", g.closed("all", None), len(g._searches))
PYSRC
)
echo "$out" | contains "^query repo:o/r is:pr is:closed sort:updated-desc$" \
    && pass "it asks for this repo's closed pull requests, latest touched first" || fail "query: $out"
echo "$out" | contains "^no-after True" \
    && pass "the first page sends no cursor" || fail "first page: $out"
echo "$out" | contains "^next CUR" \
    && pass "a page with more after it hands back the cursor" || fail "cursor: $out"
echo "$out" | contains "^row 1 merged True \['web'\] 3 True" \
    && pass "a row has the search row's shape, and an empty node is skipped" || fail "row: $out"
echo "$out" | contains "^dated 2026-12-05T08:00:00Z 2026-12-05T09:00:00Z closed" \
    && pass "a merged row is dated by its merge, a closed one by its closing" || fail "dates: $out"
echo "$out" | contains "^cached 1" \
    && pass "the same page asked again comes from the cache" || fail "cache: $out"
echo "$out" | contains "^merged repo:o/r is:pr is:closed sort:updated-desc is:merged True" \
    && pass "the merged filter narrows the query and Load more passes the cursor" \
    || fail "merged: $out"
echo "$out" | contains "^unmerged .* is:unmerged$" \
    && pass "the closed filter keeps only the unmerged" || fail "unmerged: $out"
echo "$out" | contains "^author .* author:@me$" \
    && pass "the board's author filter applies here too" || fail "author: $out"
echo "$out" | contains "^last None" \
    && pass "the last page hands back no cursor" || fail "last: $out"
echo "$out" | contains "^failed None 0" \
    && pass "a failed read answers nothing and caches nothing" || fail "failure: $out"

echo
echo "== the route =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import types
from pullman import server

class Gh:
    def __init__(self, page):
        self.page, self.asked = page, []
    def closed(self, which, after):
        self.asked.append((which, after))
        return self.page

def ask(gh, query):
    got = []
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=types.SimpleNamespace(github=gh)))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    server.BoardHandler._closed(h, query)
    return got[0]

gh = Gh({"results": [], "next": "CUR"})
print("ok", ask(gh, {"state": ["merged"], "after": ["CUR"]}), gh.asked)
print("default", ask(gh, {})[0], gh.asked[-1])
print("bad", ask(gh, {"state": ["open"]})[0], len(gh.asked))
print("nogh", ask(None, {})[0])
print("down", ask(Gh(None), {})[0])
PYSRC
)
echo "$out" | contains "^ok (200, {'ok': True, 'results': \[\], 'next': 'CUR'}) \[('merged', 'CUR')\]" \
    && pass "a page is answered with its cursor, for the filter and cursor asked" || fail "ok: $out"
echo "$out" | contains "^default 200 ('all', None)" \
    && pass "with nothing asked, it lists the first page of both kinds" || fail "default: $out"
echo "$out" | contains "^bad 400 2" \
    && pass "an unknown filter is refused before GitHub is asked" || fail "bad filter: $out"
echo "$out" | contains "^nogh 409" \
    && pass "a board reading no repository says so" || fail "no provider: $out"
echo "$out" | contains "^down 502" \
    && pass "GitHub not answering is an error, not an empty list" || fail "down: $out"

echo
echo "== the dialog =="

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the dialog cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-closed-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
    else
        fail "dialog: $(echo "$OUT" | grep -A1 FAIL | head -8 | tr '\n' ' ')"
    fi
fi

finish
