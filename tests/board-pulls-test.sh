#!/usr/bin/env bash
# Guard the Pull requests tab: each filter becomes part of GitHub's search, a page is read
# by its number with the facts the search lacks, and the tab draws and pages through it.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "== the search each filter makes =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
from pullman.providers.github import pull_query

def q(**f):
    try:
        return pull_query("o/r", f)
    except ValueError as exc:
        return f"refused: {exc}"

print("default", q())
print("merged", q(state="merged", sort="newest"))
print("closed", q(state="closed"))
print("mine", q(author="@me"))
print("not mine", q(author="-@me"))
print("login", q(author="dependabot[bot]"), "|", q(author="app/renovate"))
print("review", q(review="asks_you"), "|", q(review="changes"))
print("checks", q(checks="failed"), "|", q(draft="hide"), "|", q(draft="only"))
print("label", q(label="priority: high"))
print("text", q(q="  invoice   export  "))
print("bad state", q(state="all"))
print("bad author", q(author="a b"))
print("bad label", q(label='x" is:merged'))
print("other repo", q(q="fix repo:x/y"), "|", q(q="Org:x"), "|", q(q="fix -repo:x/y"))
PYSRC
)
expect() { echo "$out" | contains -F "$1" && pass "$2" || fail "$2: wanted '$1' in: $out"; }
expect "default repo:o/r is:pr is:open sort:updated-desc" "with nothing asked, the open pull requests of every author, latest touched first"
expect "merged repo:o/r is:pr is:merged sort:created-desc" "merged and a sort become their qualifiers"
expect "closed repo:o/r is:pr is:closed is:unmerged sort:updated-desc" "closed means closed without merging"
expect "mine repo:o/r is:pr is:open sort:updated-desc author:@me" "the author filter names the reader as @me"
expect "not mine repo:o/r is:pr is:open sort:updated-desc -author:@me" "and a leading minus means everyone else"
expect "login repo:o/r is:pr is:open sort:updated-desc author:dependabot[bot] | repo:o/r is:pr is:open sort:updated-desc author:app/renovate" "a bot or an app is a login too"
expect "review repo:o/r is:pr is:open review-requested:@me sort:updated-desc | repo:o/r is:pr is:open review:changes_requested sort:updated-desc" "the review filter asks GitHub for the review state"
expect "checks repo:o/r is:pr is:open status:failure sort:updated-desc | repo:o/r is:pr is:open draft:false sort:updated-desc | repo:o/r is:pr is:open draft:true sort:updated-desc" "checks and drafts become their qualifiers"
expect 'label repo:o/r is:pr is:open sort:updated-desc label:"priority: high"' "a label is quoted, so one with a space matches whole"
expect "text repo:o/r is:pr is:open sort:updated-desc invoice export" "free text is searched, its spaces squeezed"
expect "bad state refused: no such state: all" "an unknown value is refused"
expect "bad author refused: not a GitHub login: a b" "an author that is not a login is refused"
expect 'bad label refused: not a label: x" is:merged' "a label cannot close its quotes and add a qualifier"
expect "other repo refused: the search stays in o/r: fix repo:x/y | refused: the search stays in o/r: Org:x | repo:o/r is:pr is:open sort:updated-desc fix -repo:x/y" "search text cannot add another repository, only leave one out"

echo
echo "== a page read from GitHub =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
from pullman.providers import github as gh

def item(n, **over):
    return {"number": n, "title": "t%d" % n, "state": "open", "draft": False, "html_url": "u%d" % n,
            "updated_at": "2026-12-06T10:00:00Z", "closed_at": None, "comments": 3, "body": None,
            "user": {"login": "a", "type": "User"}, "labels": [{"name": "web", "color": "ff0000"}],
            "pull_request": {"merged_at": None}, **over}

calls = []
FAIL = False
def fake(argv, timeout=None, check=True):
    calls.append(argv)
    if FAIL:
        raise RuntimeError("gh is down")
    if "graphql" in argv:
        return json.dumps({"data": {"q0": {"issueOrPullRequest": {"__typename": "PullRequest",
            "reviewDecision": "APPROVED", "additions": 5, "deletions": 2,
            "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE"}}}]}}}}})
    return json.dumps({"total_count": 1234, "items": [
        item(1), item(2, state="closed", closed_at="2026-12-05T09:00:00Z", draft=True,
                      user={"login": "bot", "type": "Bot"},
                      pull_request={"merged_at": "2026-12-05T08:00:00Z"}), {}]})
gh.run = fake

class Cfg:
    repo = "o/r"
    author = "@me"

g = gh.GitHubPRProvider(Cfg())
page = g.pull_list({"state": "open"}, 3)
search = calls[0]
print("asked", "search/issues" in search, "q=repo:o/r is:pr is:open sort:updated-desc" in search,
      "per_page=25" in search, "page=3" in search)
print("pages", page["total"], page["page"], page["pages"], len(page["results"]))
r1, r2 = page["results"]
print("row", r1["number"], r1["state"], r1["author"], r1["labels"], r1["comments"], r1["url"], r1["draft"], r1["bot"])
print("facts", r1["review"], r1["checks"], r1["additions"], r1["deletions"], r2["review"], r2["additions"])
print("merged", r2["state"], r2["closed"], r2["draft"], r2["bot"])
print("one read", len(calls))
g.pull_list({"state": "open"}, 3)
print("cached", len(calls))
for n in range(gh.SEARCHES_HELD_MAX):
    g.pull_list({"q": f"text {n}"}, 1)
print("bounded", 0 < len(g._searches) <= gh.SEARCHES_HELD_MAX)
FAIL = True
g = gh.GitHubPRProvider(Cfg())
print("failed", g.pull_list({}, 1), len(g._searches))
PYSRC
)
expect "asked True True True True" "a page is asked of GitHub's search by its number, 25 to a page, without the board's own author filter"
expect "pages 1234 3 40 2" "the page count stops at the 1000 results GitHub's search answers, and an empty item is skipped"
expect "row 1 open a [{'name': 'web', 'color': 'ff0000'}] 3 u1 False False" "a row carries its labels' colours, comments, link and author"
expect "facts APPROVED failure 5 2  None" "the review state, checks and size come from one GraphQL read, and one it lacks shows none"
expect "merged merged 2026-12-05T08:00:00Z True True" "a merged pull request is dated by its merge, and a bot is marked"
expect "one read 2" "a page costs one search and one read for its facts"
expect "cached 2" "the same page asked again comes from the cache"
expect "bounded True" "the cache is emptied once it holds its most searches"
expect "failed None 0" "a failed read answers nothing and caches nothing"

echo
echo "== the route =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import types
from pullman import server
from pullman.providers.github import pull_query

class Gh:
    def __init__(self, page):
        self.page, self.asked = page, []
    def pull_list(self, filters, page):
        pull_query("o/r", filters)
        self.asked.append((filters["state"], filters["author"], page))
        return self.page

def ask(gh, query):
    got = []
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=types.SimpleNamespace(github=gh)))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    server.BoardHandler._pulls(h, query)
    return got[0]

gh = Gh({"total": 0, "page": 2, "pages": 1, "results": []})
print("ok", ask(gh, {"state": ["merged"], "author": ["-@me"], "page": ["2"]})[0], gh.asked)
print("default", ask(gh, {})[0], gh.asked[-1])
print("bad", ask(gh, {"state": ["all"]}), len(gh.asked))
print("page", ask(gh, {"page": ["0"]})[0], ask(gh, {"page": ["41"]})[0], ask(gh, {"page": ["x"]})[0], ask(gh, {"page": ["²"]})[0])
print("nogh", ask(None, {})[0])
print("down", ask(Gh(None), {})[0])
PYSRC
)
expect "ok 200 [('merged', '-@me', 2)]" "a page is answered for the filters and page asked"
expect "default 200 ('', '', 1)" "with nothing asked, the first page"
expect "bad (400, 'no such state: all')" "an unknown filter is refused with what was wrong"
expect "page 400 400 400 400" "a page outside GitHub's 1000 results, or not a number, is refused"
expect "nogh 409" "a board reading no repository says so"
expect "down 502" "GitHub not answering is an error, not an empty list"

echo
echo "== the tab =="

if have node "the tab cannot be driven"; then
    if OUT=$(page_js "$FIXTURES/board-pulls-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
    else
        fail "tab: $(echo "$OUT" | grep -A1 FAIL | head -12 | tr '\n' ' ')"
    fi
fi

finish
