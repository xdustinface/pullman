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
            "updated_at": "2026-12-06T10:00:00Z", "closed_at": None, "comments": 3,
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
            "reviewDecision": "APPROVED", "additions": 5, "deletions": 2, "mergeable": "CONFLICTING",
            "headRefName": "fix/web", "baseRefName": "main",
            "author": {"__typename": "User", "login": "a", "avatarUrl": "https://avatars.githubusercontent.com/u/1"},
            "latestOpinionatedReviews": {"nodes": [{"author": {"__typename": "User", "login": "b"}, "state": "APPROVED"}]},
            "reviewRequests": {"nodes": [{"requestedReviewer": {"__typename": "User", "login": "c"}}]},
            "commits": {"nodes": [{"commit": {"statusCheckRollup": {"state": "FAILURE", "contexts": {
                "checkRunCountsByState": [{"state": "SUCCESS", "count": 4}, {"state": "SKIPPED", "count": 1},
                    {"state": "CANCELLED", "count": 2}, {"state": "IN_PROGRESS", "count": 1},
                    {"state": "STARTUP_FAILURE", "count": 1}, {"state": "STALE", "count": 1}],
                "statusContextCountsByState": [{"state": "EXPECTED", "count": 1}, {"state": "SUCCESS", "count": 1}]}}}}]}}}}})
    return json.dumps({"total_count": 1234, "items": [
        item(1), item(2, state="closed", closed_at="2026-12-05T09:00:00Z", draft=True,
                      user={"login": "bot[bot]", "type": "Bot"},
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
print("stands", r1["conflict"], r1["head"], r1["base"], r1["check_counts"], [(w["author"], w["state"]) for w in r1["reviewers"]],
      "|", r2["conflict"], r2["head"], r2["check_counts"], r2["reviewers"])
print("faces", page["avatars"])
print("merged", r2["state"], r2["closed"], r2["draft"], r2["bot"], r2["author"])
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
expect "merged merged 2026-12-05T08:00:00Z True True bot" "a merged pull request is dated by its merge, and a bot is marked rather than named one"
expect "stands True fix/web main {'passed': 6, 'failed': 3, 'running': 2} [('b', 'APPROVED'), ('c', 'REQUESTED')] | False  {'passed': 0, 'failed': 0, 'running': 0} []" "a row says whether it conflicts, its branches, how its checks stand and who reviews it"
expect "faces {'a': 'https://avatars.githubusercontent.com/u/1'}" "a page brings the pictures of the people on it"
expect "one read 2" "a page costs one search and one read for its facts"
expect "cached 2" "the same page asked again comes from the cache"
expect "bounded True" "the cache is emptied once it holds its most searches"
expect "failed None 0" "a failed read answers nothing and caches nothing"

echo
echo "== the sidebar's counts =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
import re
from pullman.providers import github as gh

def user(login, kind="User"):
    return {"__typename": kind, "login": login, "avatarUrl": "https://avatars.githubusercontent.com/" + login}

def pull(author, *labels):
    return {"author": author, "labels": {"nodes": [{"name": n, "color": "ff0000"} for n in labels]}}

asked, states = [], []
FAIL = False
def fake(argv, timeout=None, check=True, stdin=None):
    sent = json.loads(stdin)
    if FAIL:
        raise RuntimeError("gh is down")
    if "$states" in sent["query"]:
        states.append(sent["variables"]["states"])
        return json.dumps({"data": {"viewer": user("me"), "repository": {"pullRequests": {"nodes": [
            pull(user("me"), "web"), pull(user("ana_corp"), 'say "hi"', "api"), pull(user("ben"), "web"), pull(user("ben")),
            pull(user("dependabot", "Bot")), pull(None)]}}}})
    found = dict(re.findall(r'(q\d+): search\(type: ISSUE, first: 0, query: ("(?:[^"\\]|\\.)*")\)', sent["query"]))
    asked.append([json.loads(q) for q in found.values()])
    return json.dumps({"data": {q: {"issueCount": i} for i, q in enumerate(found)}})
gh.run = fake

class Cfg:
    repo = "o/r"

g = gh.GitHubPRProvider(Cfg())
got = g.pull_counts({"state": "merged", "review": "approved", "q": "fix", "label": "old"})
print("people", got["viewer"], got["people"], "|", states)
print("labels", [(x["name"], x["color"]) for x in got["labels"]])
print("faces", sorted(got["avatars"]))
first = asked[0]
print("state", first[0])
print("review", first[4])
print("author", first[[*got["counts"]["state"], *got["counts"]["review"], *got["counts"]["checks"],
                       *got["counts"]["draft"], *got["counts"]["author"]].index("dependabot[bot]")])
print("number", got["counts"]["state"], len(first) == sum(len(c) for c in got["counts"].values()))
g.pull_counts({"state": "merged", "review": "approved", "q": "fix", "label": "old"})
g.pull_counts({"state": "merged", "author": "zoe"})
print("reads", len(asked), len(states))
print("picked", "zoe" in [p["value"] for p in g.pull_counts({"state": "merged", "author": "zoe"})["people"]],
      [p["value"] for p in g.pull_counts({"state": "merged", "author": "-@me"})["people"]])
FAIL = True
print("failed", gh.GitHubPRProvider(Cfg()).pull_counts({}))
PYSRC
)
expect "people me [{'value': 'ben', 'bot': False}, {'value': 'ana_corp', 'bot': False}, {'value': 'dependabot[bot]', 'bot': True}] | [['MERGED']]" "the people are those behind the latest pull requests in the wanted state, the busiest first, without the reader"
expect "labels [('web', 'ff0000'), ('api', 'ff0000'), ('old', '')]" "so are the labels, without one the search cannot name, and a picked one is there even when none of those has it"
expect "faces ['ana_corp', 'ben', 'dependabot[bot]', 'me']" "everyone comes with a picture"
expect 'state repo:o/r is:pr is:open review:approved sort:updated-desc label:"old" fix' "a value is counted with the other filters left on"
expect 'review repo:o/r is:pr is:merged review:approved sort:updated-desc label:"old" fix' "and in place of its own filter's value"
expect 'author repo:o/r is:pr is:merged review:approved sort:updated-desc author:dependabot[bot] label:"old" fix' "a bot is counted by the login the search knows"
expect "number {'open': 0, 'merged': 1, 'closed': 2} True" "each count lands on its own value"
expect "reads 2 1" "the same filters are counted once, and the people of a state are read once"
expect "picked True ['ben', 'ana_corp', 'dependabot[bot]']" "a picked author is offered, and everyone but the reader is no person"
expect "failed None" "a failed read answers nothing"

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
    def pull_counts(self, filters):
        pull_query("o/r", filters)
        return self.page

def ask(gh, query, route="_pulls"):
    got = []
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=types.SimpleNamespace(github=gh)))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    getattr(server.BoardHandler, route)(h, query)
    return got[0]

gh = Gh({"total": 0, "page": 2, "pages": 1, "results": []})
print("ok", ask(gh, {"state": ["merged"], "author": ["-@me"], "page": ["2"]})[0], gh.asked)
print("default", ask(gh, {})[0], gh.asked[-1])
print("bad", ask(gh, {"state": ["all"]}), len(gh.asked))
print("page", ask(gh, {"page": ["0"]})[0], ask(gh, {"page": ["41"]})[0], ask(gh, {"page": ["x"]})[0], ask(gh, {"page": ["²"]})[0])
print("nogh", ask(None, {})[0])
print("down", ask(Gh(None), {})[0])
counts = [ask(gh, {}, "_pull_counts")[0], ask(gh, {"state": ["all"]}, "_pull_counts")[0]]
print("counts", *counts, ask(None, {}, "_pull_counts")[0], ask(Gh(None), {}, "_pull_counts")[0])
PYSRC
)
expect "ok 200 [('merged', '-@me', 2)]" "a page is answered for the filters and page asked"
expect "default 200 ('', '', 1)" "with nothing asked, the first page"
expect "bad (400, 'no such state: all')" "an unknown filter is refused with what was wrong"
expect "page 400 400 400 400" "a page outside GitHub's 1000 results, or not a number, is refused"
expect "nogh 409" "a board reading no repository says so"
expect "down 502" "GitHub not answering is an error, not an empty list"
expect "counts 200 400 409 502" "the sidebar's counts are answered, refused and fail the same way"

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
