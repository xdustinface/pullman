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
print("text", q(q="  invoice   export  "), "|", q(q="fix(api): in"), "|", q(q="fix 24 is:merged"), "|", q(q="defaced"), "|", q(q="fix OR 24"), "|", q(q="fix -parser"))
print("number", q(q="1723"), "|", q(q="#1723 1722"), "|", q(q="1723 is:merged"), "|", q(q='label:"needs work" #1723'), "|", q(q="e1109ab"), "|", q(q="1723 OR 1722"), "|", q(q="(1723 OR 1722)"), "|", q(q="1723, 1722"), "|", q(q='"1723"'), "|", q(q="1723 (is:merged)"), "|", q(q='label:"needs work","help wanted" 1723'), "|", q(q="1723 -1722"), "|", q(q="1723 -parser"), "|", q(q="1723 NOT parser"), "|", q(q='1723 -"a phrase"'), "|", q(q="NOT is:merged 1723"))
print("where", q(q="ci in:body"), "|", q(q="IN:comments ci"), "|", q(q="login:in"), "|", q(q="fix in: parser"), "|", q(q="(in:body OR in:comments) ci"))
print("bad state", q(state="all"))
print("bad author", q(author="a b"))
print("bad label", q(label='x" is:merged'))
print("other repo", q(q="fix repo:x/y"), "|", q(q="Org:x"), "|", q(q="fix OR (repo:x/y)"), "|", q(q="fix -repo:x/y"))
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
open="repo:o/r is:pr is:open sort:updated-desc"
expect "text $open invoice export in:title | $open fix(api): in in:title | $open fix 24 is:merged in:title | $open defaced in:title | $open fix OR 24 in:title | $open fix -parser in:title" "words are looked for in titles, their spaces squeezed"
expect "number $open 1723 | $open #1723 1722 | $open 1723 is:merged | $open label:\"needs work\" #1723 | $open e1109ab | $open 1723 OR 1722 | $open (1723 OR 1722) | $open 1723, 1722 | $open \"1723\" | $open 1723 (is:merged) | $open label:\"needs work\",\"help wanted\" 1723 | $open 1723 -1722 | $open 1723 -parser | $open 1723 NOT parser | $open 1723 -\"a phrase\" | $open NOT is:merged 1723" "numbers and SHAs are not limited to titles, where GitHub would not find them"
expect "where $open ci in:body | $open IN:comments ci | $open login:in in:title | $open fix in: parser in:title | $open (in:body OR in:comments) ci" "text that says where to look keeps its own place"
expect "bad state refused: no such state: all" "an unknown value is refused"
expect "bad author refused: not a GitHub login: a b" "an author that is not a login is refused"
expect 'bad label refused: not a label: x" is:merged' "a label cannot close its quotes and add a qualifier"
expect "other repo refused: the search stays in o/r: fix repo:x/y | refused: the search stays in o/r: Org:x | refused: the search stays in o/r: fix OR (repo:x/y) | repo:o/r is:pr is:open sort:updated-desc fix -repo:x/y in:title" "search text cannot add another repository, only leave one out"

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

section "one pull request outside the board lists"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json, os, subprocess, tempfile, threading, urllib.request, urllib.error
from concurrent.futures import ThreadPoolExecutor
from types import SimpleNamespace
from pathlib import Path
from pullman import commits, config, server, snapshot, state

root = Path(tempfile.mkdtemp())
state.adopt(root / "state")
def git(*args):
    return subprocess.check_output(["git", "-C", root, *args], text=True).strip()
git("init", "-q")
git("config", "user.name", "Test")
git("config", "user.email", "test@example.org")
git("commit", "-qm", "base", "--allow-empty")
base = git("rev-parse", "HEAD")
(root / "changed").write_text("one\n")
git("add", "changed")
git("commit", "-qm", "topic")
head = git("rev-parse", "HEAD")
# The target now contains the head. Neither route should depend on that moving ref.
git("update-ref", "refs/remotes/origin/dev", head)
raw = {"number": 42, "title": "A fix", "author": {"login": "someone"},
       "isCrossRepository": True, "headRefName": "main", "headRefOid": head,
       "baseRefName": "dev", "baseRefOid": base, "state": "MERGED", "labels": [],
       "statusCheckRollup": [{"name": "lint", "status": "COMPLETED", "conclusion": "SUCCESS"},
           {"__typename": "CheckRun", "name": "build", "workflowName": "CI", "status": "COMPLETED", "conclusion": "FAILURE",
            "startedAt": "2026-12-01T10:00:00Z", "completedAt": "2026-12-01T10:09:00Z",
            "detailsUrl": "https://github.com/o/r/actions/runs/77/job/88"}]}
(root / "result").write_text(json.dumps(raw))
gh = root / "gh"
gh.write_text("""#!/bin/sh
echo "$3" >> "$HOME/seen"
case "$*" in
    "pr view 42 "*baseRefOid*) cat "$(dirname "$0")/result" ;;
    "pr view 404 "*) echo "Could not resolve to a PullRequest with the number of 404" >&2; exit 1 ;;
    *) echo "private provider output" >&2; exit 1 ;;
esac
""")
gh.chmod(0o755)
os.environ["PATH"] = f"{root}:" + os.environ["PATH"]
cfg = b'''name = "detail-test"
[github]
probe_seconds = 0
required_checks = ["unit"]
repo = "o/r"
author = "@me"
[[github.steps]]
name = "Sign-off"
check = "lint"
waiting_label = "waiting"
in_verdict = false
'''
board = snapshot.Board(config.parse(cfg, None, root, root))
cfg_github = board.cfg.github
board.github.read = lambda: {"repo": "o/r", "pulls": []}
board.github.merged = lambda since: []
board.snapshot(blocking=True)
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
def ask(route, n):
    url = f"http://127.0.0.1:{httpd.server_port}/api/pr-{route}?number={n}&sha={head}"
    req = urllib.request.Request(url, headers={server.TOKEN_HEADER: "tok"})
    try:
        with urllib.request.urlopen(req, timeout=10) as res:
            return res.status, json.load(res)
    except urllib.error.HTTPError as exc:
        return exc.code, json.load(exc)
def gh_page(*rows):
    return "\n".join(rows) + "\n"
def seen():
    return (Path.home() / "seen").read_text().splitlines()
with ThreadPoolExecutor(3) as pool:
    replies = list(pool.map(lambda route: ask(route, "00042"), ["detail", "commits", "commit"]))
status, body = replies[0]
pr = body["pull"]
print("detail", status, pr["author"], pr["fork"], pr["worktree"], pr["check_list"][0]["name"], board.pull("42"))
print("rerun", [c["rerun"] for key in ("check_list", "display_checks") for c in pr[key] or [] if c["name"] == "build"],
      [c["rerun"] is not None for c in snapshot.jsonable(snapshot.to_pull_request(raw, cfg_github))["display_checks"] if c["name"] == "build"])
print("history", [c["sha"] for c in replies[1][1]["commits"]] == [head],
      [f["path"] for f in replies[2][1]["files"]], seen())
git("update-ref", "-d", "refs/remotes/origin/dev")
print("pruned", ask("commits", "42")[1]["commits"][0]["sha"] == head)
slots = board._detail_requests
board._detail_requests = threading.Semaphore(0)
print("cached", ask("detail", "42")[0], ask("detail", "43")[0])
board._detail_requests = slots
while commits._HISTORY_SLOTS.acquire(blocking=False):
    pass
print("busy", ask("commits", "42")[0], ask("commit", "42")[0])
for _ in range(4):
    commits._HISTORY_SLOTS.release()
# A slot covers Git work alone, so it is free while a reply is written.
free, send = [], server.BoardHandler._json
def reply(self, *args):
    held = [commits._HISTORY_SLOTS.acquire(blocking=False) for _ in range(4)]
    free.append(all(held))
    commits._HISTORY_SLOTS.release(sum(held))
    send(self, *args)
server.BoardHandler._json = reply
ask("commits", "42"), ask("commit", "42")
server.BoardHandler._json = send
print("free", free)
budget = server.history_budget
server.history_budget = lambda: budget(0)
print("deadline", ask("commits", "42")[0], ask("commit", "42")[0])
server.history_budget = budget
# One command that outlives its own timer is a timeout too, not a missing commit.
real = subprocess.Popen
def slow(argv, **kw):
    return real(["sleep", "5"] if set(argv) & {"log", "--patch"} else argv, **kw)
read = commits._read_git
commits.subprocess.Popen = slow
commits._read_git = lambda root, args, limit, timeout: read(root, args, limit, 0.3 if set(args) & {"log", "--patch"} else timeout)
print("killed", ask("commits", "42")[0], ask("commit", "42")[0])
commits.subprocess.Popen, commits._read_git = real, read
limit = commits.HISTORY_READ_MAX
commits.HISTORY_READ_MAX = 8
print("limit", ask("commits", "42")[0], ask("commit", "42")[0])
commits.HISTORY_READ_MAX = limit
print("bad", ask("detail", "--help")[0], ask("detail", "1234567890")[0], seen())
for route in ("detail", "commits", "commit"):
    status, body = ask(route, "123456789")
    print(route, status, "GitHub unavailable" in body["error"] and "private" not in body["error"])
print("retries", seen().count("123456789"))
print("missing", [ask(route, "404")[0] for route in ("detail", "commits", "commit")])
board.forget_snapshot()
print("isolation", board.snapshot(blocking=True)["pulls"] == [], board.pull("42"))
# The same recorded range also applies to a retained card and a listed open PR.
board.github.merged = lambda since: [raw]
board.cache.expire("merged")
board.snapshot(blocking=True)
print("reported", [j["name"] for j in board.pull("42")["display_checks"]])
print("retained", board.pull("42")["state"], ask("commits", "42")[1]["commits"][0]["sha"] == head,
      ask("commit", "42")[0])
missing = "a" * 40
board.github.read = lambda: {"repo": "o/r", "pulls": [dict(raw, state="OPEN", baseRefOid=missing)]}
board.cache.expire("github")
board.snapshot(blocking=True)
compared = []
def shared(a, b):
    # GitHub is asked without a history slot, so a slow answer cannot hold up Git reads.
    held = [commits._HISTORY_SLOTS.acquire(blocking=False) for _ in range(4)]
    commits._HISTORY_SLOTS.release(sum(held))
    compared.append((a, b, all(held)))
    return [base]
board.github.shared_bases = shared
listed = board.pull("42")
print("filtered", listed["check_list"][0]["state"], [j["state"] for j in listed["display_checks"]])
print("unfetched", ask("commits", "42")[1]["commits"][0]["sha"] == head,
      ask("commit", "42")[0], compared == [(missing, head, True)])
# A local rebase can have a different branch point. Never apply the pushed range to it.
local = {**listed, "local_head": {"sha": base}}
worktree = SimpleNamespace(cfg=board.cfg, pull=lambda n: local, history_bases=board.history_bases)
try:
    server.history_pull(worktree, "42")
except server.ActionError as exc:
    print("local", exc.status, "Fetch" in str(exc))
# Commits made in the worktree and not pushed, against the target as last fetched. GitHub's
# base is newer and missing here, or older than the target the worktree was rebased onto.
def local_history(tip, **over):
    pull = {**listed, "local_head": {"sha": tip}, **over}
    board.pull, kept = (lambda n: pull), board.pull
    try:
        status, body = ask("commits", "42")
        return status, [c["subject"] for c in body.get("commits") or []], ask("commit", "42")[0]
    finally:
        board.pull = kept
def work(name, parent):
    return git("commit-tree", git("rev-parse", head + "^{tree}"), "-p", parent, "-m", name)
unpushed = work("unpushed", head)
git("update-ref", "refs/remotes/origin/dev", base)
print("behind", *local_history(unpushed))
target = work("target", base)
git("update-ref", "refs/remotes/origin/dev", target)
print("rebased", *local_history(work("rebased", target), base_sha=base)[:2])
git("update-ref", "refs/remotes/origin/dev", unpushed)
print("landed", *local_history(unpushed, base_sha=base, state="MERGED"))
git("update-ref", "-d", "refs/remotes/origin/dev")
# Two branches that merged each other share two best ancestors. Only the topic's own
# commits are listed, though the target itself was never fetched.
def commit(name, *parents):
    tree = git("rev-parse", base + "^{tree}")
    return git("commit-tree", tree, *(a for p in parents for a in ("-p", p)), "-m", name)
a, b = commit("a", base), commit("b", base)
ours, theirs = commit("ours", a, b), commit("theirs", b, a)
tip = commit("tip", ours)
rows = [f"{c} {git('rev-parse', c + '^@')}".replace("\n", " ") for c in (ours, tip)]
from pullman.providers import github
asked = []
github.run = lambda argv, timeout=None: asked.append(argv[-1]) or gh_page("2", rows[0], "2", rows[1])
bases = github.GitHubPRProvider.shared_bases(board.github, theirs, tip)
crossed = commits.branch_history(root, {"head_sha": tip, "history_bases": bases})
print("crossed", sorted(bases) == sorted([a, b]), [c["subject"] for c in crossed], [c["subject"] for c in
      commits.branch_history(root, {"head_sha": tip, "base_sha": b})], asked[0].endswith(f"{theirs}...{tip}?per_page=100"))
github.run = lambda argv, timeout=None: gh_page("3", rows[0])
try:
    github.GitHubPRProvider.shared_bases(board.github, theirs, tip)
except RuntimeError as exc:
    print("cut", exc)
github.run = lambda argv, timeout=None: gh_page("0")
print("contained", github.GitHubPRProvider.shared_bases(board.github, theirs, a) == [a])
httpd.shutdown()
httpd.server_close()
board.close()
board = snapshot.Board(config.parse(b'name = "no-github"', None, root, root))
httpd = server.BoardServer(("127.0.0.1", 0), board, "tok", False)
threading.Thread(target=httpd.serve_forever, daemon=True).start()
print("disabled", ask("detail", "42")[0])
httpd.shutdown()
httpd.server_close()
board.close()
PYSRC
)
expect "detail 200 someone True None lint None" "a fork shows its held-out check without a queue card or matching local branch"
expect "history True ['changed'] ['42']" "concurrent detail, history and diff requests share one lookup even after a merge"
expect "cached 200 503" "only a cache miss needs to join a shared read"
expect "busy 503 503" "both history routes refuse excess requests without waiting"
expect "free [True, True]" "neither route holds its slot while the reply is written"
expect "deadline 504 504" "an exhausted request budget stops both Git history routes"
expect "killed 504 504" "a Git command stopped by its own timer is a timeout, not missing history"
expect "crossed True ['tip', 'ours'] ['tip', 'ours', 'a'] True" "every shared root is excluded when the branches merged each other"
expect "cut GitHub did not list every commit of the comparison" "a comparison GitHub cut short is refused"
expect "contained True" "a head the target already holds has no commits of its own"
expect "rerun [None, None] [True]" "neither list of checks offers a rerun the board would refuse"
expect "limit 413 413" "history and single-commit metadata have a byte limit"
expect "pruned True" "history survives pruning the target ref"
expect "bad 400 400 ['42']" "invalid numbers stop before GitHub"
for route in detail commits commit; do
    expect "$route 502 True" "$route reports the GitHub failure for a nine-digit PR"
done
expect "retries 3" "a later request can recover immediately after a failure"
expect "missing [404, 404, 404]" "GitHub not finding the PR is distinct from a gateway outage"
expect "isolation True None" "the real queue stays empty after the detail lookup"
expect "reported ['lint', 'build']" "merged checks omit placeholders for jobs required only today"
expect "retained MERGED True 200" "a retained card reads the same history and diff after pruning"
expect "filtered failed ['passed', 'failed', 'pending']" "the view shows a held-out check once alongside a distinct missing required check"
expect "unfetched True 200 True" "a missing base uses one GitHub comparison pinned to both commits, without holding a slot"
expect "local 409 True" "a divergent worktree needs its target before its range can be verified"
expect "behind 200 ['unpushed', 'topic'] 200" "unpushed commits are listed though GitHub's newer base was never fetched"
expect "rebased 200 ['rebased']" "a worktree rebased onto a newer target lists none of the target's commits"
expect "landed 200 ['unpushed', 'topic'] 200" "a merged card keeps its commits once the target holds them"
expect "disabled 404" "the detail route requires GitHub"

have node "the PR view cannot be driven" || finish
out=$(page_js - 2>&1 <<'JS'
STATE = makeFixture(false);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
const pr = { number: 1645, state: "OPEN", title: "Another author", author: "bob", branch: "topic",
  base: "main", labels: ["web"], head_sha: "abc", check_list: [{ name: "lint", state: "passed" }] };
STATE.review_pulls = [pr];
const details = [], reads = [];
let holdHistory = false, finishHistory;
const json = body => ({ ok: true, json: async () => body });
fetch = async url => {
  reads.push(url);
  if (url.startsWith("/api/pr-detail?")) return new Promise(done => details.push(done));
  if (holdHistory && url.startsWith("/api/pr-commits?")) return new Promise(done => { finishHistory = done; });
  if (url.startsWith("/api/pr-commits?")) return json({ commits: [], limit: 100 });
  if (url.startsWith("/api/pr-files?")) return json({ files: [], head: "abc" });
  return json({ author: "bob", description: {}, reviewers: [], issues: [], timeline: [] });
};
const settle = () => new Promise(done => setTimeout(done, 0));
const checks = () => el("pv-checks-list").innerHTML;
(async () => {
  const preview = ghOverviewHTML({ pull: true, number: 1645, state: "open", url: "https://github.com/mintkite/rocket/pull/1645" });
  const reviewOpen = preview.match(/data-review-open="(\d+)"/)[1];
  const target = { closest: sel => sel === "[data-review-open]" ? { dataset: { reviewOpen } } : null };
  document.listeners.click.find(fn => String(fn).includes("openMention"))({ target, stopPropagation() {} });
  await settle();
  console.log("preview", PRVIEW, PR_TAB);
  showPRTab("conversation");
  console.log("review", details.length, el("pv-stack").innerHTML.includes("#1645"));
  STATE.review_pulls.push({ ...pr, number: 1800, base: "topic", branch: "child" });
  renderPRView();
  const child = () => el("pv-stack").innerHTML.includes("#1800");
  const appeared = child();
  STATE.review_pulls[1].base = "main";
  renderPRView();
  console.log("child", appeared, child());
  STATE.review_pulls = [];
  showPRTab("checks");
  renderPRView();
  console.log("asking", details.length, checks().includes("Reading the checks"), el("pv-title").textContent !== "#1645");
  details.shift()(json({ pull: { ...pr, title: "Updated", labels: ["new"] } }));
  await settle();
  console.log("found", el("pv-title").textContent, checks().includes("lint"), el("pv-count-checks").textContent,
    el("pv-labels").innerHTML.includes("new"), el("pv-acts").innerHTML === "", !prByNumber("1645"));
  const rebase = actionWords("rebase", viewPull(PRVIEW));
  const finding = { id: 1, file: "src/a.rs", state: "open", title: "x", why: "y" };
  agentOpen = () => true;
  console.log("fields", rebase.title.includes("Types /rebase main") && !rebase.title.includes("{base}"),
    flowFindingHTML({ run: "r", status: "done" }, { runs: [] }, finding).includes("Show in Files changed"));
  const side = id => el("pv-facts").innerHTML.includes(`id="pv-${id}"`);
  console.log("card actions", !side("park"), !side("editor"), !side("dismiss"));
  // The stand-in page draws the start card in use, which holds a new session back.
  el("start-cmd").hidden = true;
  mountTerminal = () => {};
  const parks = live => { takePRSessions({ 1645: live }, Infinity); return side("park"); };
  console.log("park", parks(["review"]), parks([]));
  PRVIEW = "1646";
  renderPRView();
  PRVIEW = "1647";
  renderPRView();
  showPRTab("checks");
  details.shift()(json({ pull: { ...pr, number: 1646 } }));
  details.shift()({ ok: false, status: 502, json: async () => ({ error: "unavailable" }) });
  await settle();
  console.log("failed", checks().includes("unavailable"), !checks().includes("No checks"), !checks().includes("lint"));
  showPRTab("files");
  console.log("independent", reads.some(url => url.startsWith("/api/pr-files?number=1647")), !el("pv-files").innerHTML.includes("unavailable"));
  openViewForHash("pr=001648/checks");
  console.log("hash", PRVIEW, PR_TAB);
  details.shift()(json({ pull: { ...pr, number: 1648, check_list: [] } }));
  await settle();
  console.log("empty", checks().includes("No checks"), ...["commits", "files"].map(path => reads.includes("/api/pr-" + path + "?number=1648")));
  STATE.pulls.push({ ...pr, number: 1648, title: "Listed" });
  renderPRView();
  console.log("listed", el("pv-title").textContent, checks().includes("lint"), details.length);
  STATE.pulls.at(-1).base = "release";
  renderPRView();
  await settle();
  console.log("retargeted", reads.includes("/api/pr-files?number=1648&fresh=1"));
  const merged = { ...pr, number: 1648, state: "MERGED", labels: [], check_list: [] };
  STATE.pulls = [merged];
  resetCommits();
  holdHistory = true;
  renderPRView();
  showPRTab("conversation");
  const labels = () => el("pv-labels").innerHTML;
  showPRTab("checks");
  STATE.pulls = [{ ...merged, labels_known: false, checks_known: false }];
  renderPRView();
  console.log("legacy", checks().includes("Checks unavailable"), labels().includes("Labels unavailable"));
  STATE.pulls = [{ ...merged, title: "After merge", check_list: pr.check_list }];
  renderPRView();
  holdHistory = false;
  finishHistory(json({ commits: [], limit: 100 }));
  await settle();
  console.log("retitled", el("pv-title").textContent);
  console.log("merged", checks().includes("lint"), el("pv-count-checks").textContent, details.length);
  STATE.pulls = [{ ...merged, state: "CLOSED" }];
  renderPRView();
  STATE.pulls = [{ ...merged, state: "CLOSED", check_list: pr.check_list }];
  renderPRView();
  console.log("closed", checks().includes("lint"), labels().includes("None yet"));
  STATE.pulls = [];
  renderPRView();
  console.log("pending", labels().includes("Reading"));
  details.shift()(json({ pull: { ...pr, number: 1648, title: "Reopened" } }));
  await settle();
  console.log("reopened", el("pv-title").textContent, checks().includes("lint"), !prByNumber(1648));
  // The conversation of a PR on neither list starts before its details name the head.
  const talks = [], plainFetch = fetch;
  fetch = url => url.startsWith("/api/pr-conversation?") ? new Promise(done => talks.push(done)) : plainFetch(url);
  const talk = (body = "words") => json({ author: "bob", description: { body }, reviewers: [], issues: [], timeline: [] });
  const body = n => PR_CONV.get(n)?.data?.description.body;
  openViewForHash("pr=1650/checks");
  details.shift()(json({ pull: { ...pr, number: 1650 } }));
  await settle();
  talks[0](talk());
  await settle();
  console.log("details first", talks.length, body("1650"));
  openViewForHash("pr=1651/checks");
  talks[1](talk());
  await settle();
  details.shift()(json({ pull: { ...pr, number: 1651 } }));
  await settle();
  console.log("details last", talks.length, body("1651"));
  STATE.pulls = [{ ...pr, number: 1651, head_sha: "def" }];
  renderPRView();
  STATE.pulls = [{ ...pr, number: 1651, head_sha: "123" }];
  renderPRView();
  console.log("pushed", talks.length, PR_CONV.get("1651").again);
  talks[2](talk());
  await settle();
  console.log("pushed twice", talks.length);
  talks[3](talk("latest"));
  await settle();
  console.log("refreshed", PR_CONV.get("1651").head, PR_CONV.get("1651").busy, body("1651"));
  fetch = plainFetch;
  const pendingHistory = [], pendingFiles = [], normalFetch = fetch;
  fetch = url => {
    if (url.startsWith("/api/pr-commits?number=1700")) return new Promise(done => pendingHistory.push(done));
    if (url.startsWith("/api/pr-files?number=1700")) return new Promise(done => pendingFiles.push(done));
    return normalFetch(url);
  };
  STATE.pulls = [1700, 1701].map(number => ({ ...pr, number }));
  for (const n of [1700, 1701, 1700]) openViewForHash("pr=" + n + "/checks");
  pendingHistory[1](json({ commits: [], limit: 100 }));
  pendingFiles[1](json({ files: [], head: "abc" }));
  await settle();
  pendingHistory[0](json({ commits: null, limit: 100 }));
  pendingFiles[0]({ ok: false, status: 502, json: async () => ({ error: "old response" }) });
  await settle();
  console.log("revisit", el("pv-count-commits").textContent, el("pv-count-files").textContent, !PR_FILES.error);
  openPRView = n => console.log("mention", n);
  knowRef("mintkite/rocket#800", "open");
  openMention({ target: { closest: () => ({ dataset: { ref: "mintkite/rocket#800", mention: "800" } }) }, preventDefault() {} });
})().catch(e => console.log("ERR", e.stack));
JS
)
expect "preview 1645 files" "the preview opens Files changed through the page click handler"
expect "independent true true" "Files changed can load when the detail request fails"
expect "retargeted true" "a new target refreshes the diff at the same head"
expect "legacy true true" "missing fields on an older retained card are unavailable rather than empty"
expect "retitled After merge" "a retained card shows its refreshed title"
expect "hash 1648 checks" "a saved Checks link opens the canonical pull request"
expect "review 0 true" "a PR awaiting review has a stack and needs no extra read"
expect "child true false" "a review request joins and leaves the open stack as it retargets"
expect "asking 1 true true" "leaving the review list starts one lookup without doubling the number or claiming zero checks"
expect "found Updated true 1/1 true true true" "the header, checks and labels follow the lookup without enabling Merge or joining the queue"
expect "details first 1 words" "details that name the head do not discard the conversation being read"
expect "details last 2 words" "nor read it again when they arrive after it"
expect "pushed 3 true" "a push still reads the conversation again"
expect "pushed twice 4" "also one that lands during that read"
expect "refreshed 123 false latest" "the last read finishes with the conversation for the newest head"
expect "fields true true" "button hints and converge findings know a PR opened by number"
expect "card actions true true true" "without a session, Park, Open in editor and Remove require a listed PR"
expect "park true false" "a PR on neither list can be parked while it has a session"
expect "failed true true true" "a failure is distinct from no checks and an earlier PR cannot overwrite it"
expect "empty true true true" "an empty check list is real and a direct visit also loads commits and files"
expect "listed Listed true 0" "the board takes precedence as soon as the PR is listed"
expect "pending true" "leaving the retained list starts a fresh read"
expect "reopened Reopened true true" "an outside PR that reopened is visible without a queue card"
expect "closed true true" "a retained closed card can gain checks after it closes"
expect "merged true 1/1 0" "a merged card supplies its own checks without a second lookup"
expect "revisit 0 0 true" "after returning to a PR its earlier history and diff replies are ignored"
expect "mention 800" "a reference GitHub identified as a PR opens in the board"

echo
echo "== the tab =="

if have node "the tab cannot be driven"; then
    if OUT=$(page_js "$FIXTURES/board-pulls-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
    else
        fail "tab: $(echo "$OUT" | grep -A1 FAIL | head -12 | tr '\n' ' ')"
    fi
fi

section "pull requests the sample board has no details of"

out=$(page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = FIXTURE_STATE = makeFixture(false);
const opened = [], said = [];
openPRView = n => opened.push(String(n));
openViewForHash = h => opened.push(h);
toast = text => said.push(text);
for (const key in FIXTURE_STATE.refs) knowRef(key, FIXTURE_STATE.refs[key]);
for (const n of [416, 366, 362]) knowRef(`mintkite/rocket#${n}`, "merged");
const mention = n => openMention({ target: { closest: () => ({ dataset: { ref: `mintkite/rocket#${n}`, mention: String(n) }, hash: "" }) }, preventDefault() {} });
console.log("mentions", ...[371, 355, 366, 362].map(mention), mention(416), opened.join());
for (const n of [371, 416]) openBoardLink(`http://${location.hostname}:${location.port}/#pr=${n}`);
console.log("links", opened.join(), said.join());
// Every pull request the sample data opens in the board has something to show.
const dead = Object.entries(FIXTURE_STATE.refs).filter(([key, state]) => key.startsWith("mintkite/rocket#") && !state.startsWith("issue"))
  .map(([key]) => key.split("#")[1]).filter(n => mention(n) && !prByNumber(n) && !FIXTURE_STATE.pr_detail[n]);
console.log("dead", dead.length);
JS
)
expect "mentions false false false false true 416" "a mention without details follows its link to GitHub, and one with them opens here"
expect "links 416,pr=416 Pull request #371 is not on this board." "so does a link to the board, which says when there is nothing to open"
expect "dead 0" "no sample mention opens an empty view"

finish
