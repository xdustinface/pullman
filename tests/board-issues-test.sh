#!/usr/bin/env bash
# Guard the Issues tab: the open list is read once and then only for changes, the routes
# answer as the page expects, and the page filters, groups, opens and steps through issues.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

echo "== what is asked of GitHub =="

if OUT=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PYSRC'
import json
import sys
import threading
import time

from pullman.providers import github as gh
from pullman.providers import issues as mod

failed = False


def check(name, ok, detail=""):
    global failed
    failed |= not ok
    print(("  ok  " if ok else "  FAIL ") + name + (f": {detail}" if not ok else ""))


def node(n, state="OPEN", updated="2026-12-06T10:00:00Z", **more):
    return {
        "number": n, "title": f"t{n}", "url": f"https://github.com/o/r/issues/{n}",
        "state": state, "stateReason": "NOT_PLANNED" if state == "CLOSED" else None,
        "__typename": "Issue", "createdAt": "2026-12-01T10:00:00Z", "updatedAt": updated,
        "closedAt": "2026-12-06T10:00:00Z" if state == "CLOSED" else None,
        "author": {"__typename": "User", "login": "a", "avatarUrl": "https://avatars.githubusercontent.com/u/1"},
        "labels": {"nodes": [{"name": "web", "color": "ff0000"}]},
        "milestone": {"title": "v1"}, "comments": {"totalCount": 3}, "parent": None,
        "subIssuesSummary": {"total": 0, "completed": 0}, **more,
    }


def connection(nodes, cursor=None):
    info = {"hasNextPage": bool(cursor), "endCursor": cursor}
    return {"totalCount": 3, "pageInfo": info, "nodes": nodes}


calls, pages, pulls, one = [], [], [], {}
refuse, is_issue = "", True
options, text = [], {}


def fake(argv, timeout=None, stdin=None):
    sent = stdin
    calls.append(sent)
    if sent.startswith('{"query": "\\nmutation') or sent.startswith('{"query": "mutation'):
        if refuse and refuse in sent:
            raise RuntimeError("gh: you may not")
        return json.dumps({"data": {}})
    if "$title" in sent:
        found = [{"id": "M3", "title": "v1.1"}, {"id": "M1", "title": "v1"}]
        return json.dumps({"data": {"repository": {"milestones": {"nodes": found}}}})
    if "milestones(" in sent:
        return json.dumps({"data": {"repository": {
            "labels": connection([{"id": "L1", "name": "web", "color": "ff0000"}], options.pop(0)),
            "milestones": {"nodes": [{"id": "M1", "title": "v1"}]}}}})
    if "nodes(ids: $ids)" in sent:
        reactors = {"totalCount": 2, "nodes": [{"login": "ana"}, {"login": "ben"}]}
        return json.dumps({"data": {"nodes": [
            {"id": i, "reactionGroups": [{"content": "EYES", "reactors": reactors}]} for i in json.loads(sent)["variables"]["ids"]]}})
    if "node(id: $id)" in sent:
        return json.dumps({"data": {"node": text}})
    if "{ id }" in sent:
        return json.dumps({"data": {"repository": {"issue": {"id": "I_1"} if is_issue else None}}})
    if "pullRequests(" in sent:
        repo = {"pullRequests": connection(pulls)}
    elif "timelineItems" in sent:
        repo = {"issue": one}
    else:
        page = pages.pop(0)
        if isinstance(page, Exception):
            raise page
        repo = {"issues": page, "closed": {"totalCount": 9}}
    return json.dumps({"data": {"repository": repo}})


gh.run = fake


def ended(p, **asked):
    """The list once no read is under way."""
    end = time.time() + 10
    while p._reading and time.time() < end:
        time.sleep(0.005)
    return p.listing(**{**asked, "fresh": False})


def read(p, **asked):
    """The list after the read this call starts has ended."""
    p._at = 0
    p.listing(**asked)
    return ended(p, **asked)


def numbers(got):
    return sorted(row["number"] for row in got["issues"])


pulls[:] = [
    {"number": 8, "title": "p", "url": "u8", "isDraft": True, "closingIssuesReferences": {"nodes": [
        {"number": 1, "url": "https://github.com/o/r/issues/1"},
        {"number": 2, "url": "https://github.com/other/r/issues/2"},
    ]}},
]
p = mod.IssueProvider("o/r")
pages[:] = [connection([node(1), node(2)], "CUR"), connection([node(2), node(3)])]
got = read(p)
check("every page of the open issues is read", numbers(got) == [1, 2, 3], numbers(got))
check("the second page is asked for by its cursor", any('"after": "CUR"' in c for c in calls), calls)
check("the answer says it is complete, with both totals",
      (got["complete"], got["reading"], got["total"], got["closed"], got["error"]) == (True, False, 3, 9, None), got)
rows = {row["number"]: row for row in got["issues"]}
check("a row carries what the list shows",
      (rows[1]["state"], rows[1]["author"], rows[1]["milestone"], rows[1]["comments"], rows[1]["parts"],
       rows[1]["labels"]) == ("issue_open", "a", "v1", 3, None, [{"name": "web", "color": "ff0000"}]), rows[1])
check("the list brings its authors' pictures", got["avatars"] == {"a": "https://avatars.githubusercontent.com/u/1"}, got.get("avatars"))
check("an issue shows the open pull request that closes it", (rows[1]["pull"] or {}).get("number") == 8, rows[1])
check("another repo's issue with the same number does not", rows[2]["pull"] is None, rows[2])
check("the page's own version leaves the rows out", "issues" not in p.listing(got["version"]))
count = len(calls)
p.listing()
check("a list just read is not read again", len(calls) == count)

calls.clear()
pages[:] = [connection([node(4, updated="2026-12-07T10:00:00Z"), node(2, "CLOSED")])]
newer = read(p)
check("the next read asks only for what changed", any('"since": "2026-12-06T10:00:00Z"' in c for c in calls), calls)
check("a closed issue leaves the list and a new one joins", numbers(newer) == [1, 3, 4], numbers(newer))
check("a changed list has a new version", newer["version"] != got["version"])

pages[:] = [connection([])]
check("a read that found nothing keeps the version", read(p)["version"] == newer["version"])

pages[:] = [RuntimeError("gh is down")]
down = read(p)
check("a failed read keeps the list and says why",
      numbers(down) == [1, 3, 4] and "gh is down" in (down["error"] or ""), down["error"])

pages[:] = [connection([node(1)])]
check("Refresh drops an issue that was deleted", numbers(read(p, fresh=True)) == [1])

gate = threading.Event()
gh.run = lambda *args, **more: gate.wait(10) and fake(*args, **more)
pages[:] = [connection([node(6)]), connection([node(1)])]
p._at = 0
p.listing()
p.listing(fresh=True)
gate.set()
check("Refresh during a read reads everything after it", numbers(ended(p)) == [1] and not pages, pages)
gh.run = fake

gate.clear()
gh.run = lambda *args, **more: gate.wait(10) and fake(*args, **more)
pages[:] = [connection([node(6)]), connection([node(1)])]
p._at = 0
p.listing()
p.listing(fresh=True)
p.blocked = lambda: True
check("a running read counts as busy", p.busy())
gate.set()
end = time.time() + 10
while p.busy() and time.time() < end:
    time.sleep(0.005)
check("a pause holds the Refresh asked for during a read", len(pages) == 1 and not p.busy(), pages)
gh.run = fake
p.blocked = lambda: False
p.listing()
check("and the first listing after it reads everything", numbers(ended(p)) == [1] and not pages, pages)

p._full_at = 0
pages[:] = [connection([node(1, subIssuesSummary={"total": 2, "completed": 1})])]
check("a full read now and then catches a closed part", read(p)["issues"][0]["parts"] == [1, 2])
calls.clear()
pages[:] = [connection([])]
read(p)
check("changes are still asked for from the newest seen",
      any('"since": "2026-12-07T10:00:00Z"' in c for c in calls), calls)

bare = mod.IssueProvider("o/r")
for _ in range(2):
    calls.clear()
    pages[:] = [connection([])]
    read(bare)
check("a repo without open issues never has its closed ones read", not any('"CLOSED"' in c for c in calls), calls)

pages[:] = [connection([node(5, "CLOSED")], "NEXT")]
page = p.closed(None)
check("closed issues come a page at a time",
      (page["next"], page["issues"][0]["state"], page["issues"][0]["closed"] is not None)
      == ("NEXT", "issue_skipped", True), page)
check("with their authors' pictures too", list(page["avatars"]) == ["a"], page)
pages[:] = [RuntimeError("down")]
check("a closed page that fails is no page", p.closed(None) is None)

who = {"actor": {"__typename": "User", "login": "a"}}


def at(second):
    return {**who, "createdAt": f"2026-12-02T10:00:{second:02}Z"}


pull = {"__typename": "PullRequest", "number": 8, "title": "p", "url": "u8", "state": "MERGED"}
given = [{"content": "EYES", "reactors": {"totalCount": 2}}]
one.update(node(1), id="I_1", body="- [ ] do it", viewerCanUpdate=True, reactionGroups=given,
           bodyHTML="<p>Hello <script>x()</script></p>", timelineItems={"nodes": [
    {"__typename": "LabeledEvent", **at(1), "label": {"name": "web", "color": "ff0000"}},
    {"__typename": "UnlabeledEvent", **at(2), "label": {"name": "api", "color": "00ff00"}},
    {"__typename": "MilestonedEvent", **at(3), "milestoneTitle": "v1"},
    {"__typename": "RenamedTitleEvent", **at(4), "previousTitle": "old", "currentTitle": "new"},
    {"__typename": "CrossReferencedEvent", **at(5), "willCloseTarget": True, "source": pull},
    {"__typename": "CrossReferencedEvent", **at(6), "willCloseTarget": False, "source": {}},
    {"__typename": "ClosedEvent", **at(7), "stateReason": "COMPLETED", "closer": pull},
    {"__typename": "ReopenedEvent", **at(8)},
    {"__typename": "IssueComment", "id": "C_1", **at(9), "reactionGroups": given},
]})
one.update(parent={**node(9), "stateReason": None}, subIssues={"nodes": [node(6, "CLOSED")]},
           closedByPullRequestsReferences={"nodes": [pull]})
issue = p.issue("1")
kinds = [e["kind"] for e in issue["timeline"]]
check("the timeline keeps its order and leaves out a source it cannot see",
      kinds == ["labels", "milestone", "renamed", "mentioned", "closed", "reopened", "comment"], kinds)
check("the description and a comment name who reacted",
      [t["reactions"][0]["who"] for t in (issue["description"], issue["timeline"][-1])] == [["ana", "ben"]] * 2, issue)
labels, closed = issue["timeline"][0], issue["timeline"][4]
check("label changes made together are one entry",
      ([x["name"] for x in labels["added"]], [x["name"] for x in labels["removed"]]) == (["web"], ["api"]), labels)
check("a closing says why and what closed it",
      (closed["reason"], closed["ref"]["number"], closed["ref"]["state"]) == ("completed", 8, "merged"), closed)
check("the issue comes with its parent, parts and pull requests",
      (issue["parent"]["number"], issue["children"][0]["state"], issue["pulls"][0]["state"])
      == (9, "issue_skipped", "merged"), issue)
check("the description is cleaned", "script" not in issue["description"]["html"], issue["description"])
count = len(calls)
p.issue("1")
check("an issue just read comes from the cache", len(calls) == count)
checked, tag = [], "a"


def rest_or_graphql(argv, timeout=None, stdin=None, check=True):
    if argv[2] != "-i":
        return fake(argv, timeout, stdin)
    checked.append(argv[-1])
    if f'If-None-Match: {tag}' in argv:
        return "HTTP/2.0 304 Not Modified\n\n"
    return f'HTTP/2.0 200 OK\nETag: {tag}\n\n{json.dumps({"comments": 1, "tag": tag})}'


gh.run = rest_or_graphql
for tag, reads in (("a", 0), ("b", 1)):
    p._issues["1"] = (time.time() - gh.CONVERSATION_CHECK_SECONDS, issue)
    p._watch._asked.clear()
    checked.clear()
    calls.clear()
    p.issue("1")
    full = sum("timelineItems" in call for call in calls)
    check(f"a held issue is read in full {reads} times after GitHub's free check", full == reads
          and checked == ["repos/o/r/issues/1", "repos/o/r/issues/1/comments?per_page=100&page=1"], (checked, full))
gh.run = fake

pages[:] = [connection([node(1), node(2)])]
read(p, fresh=True)
version = p.listing()["version"]
calls.clear()
p.set_state("1", "not_planned")
check("a close sends its reason on the issue's own id",
      "closeIssue" in calls[-1] and '"id": "I_1", "reason": "NOT_PLANNED"' in calls[-1], calls[-1])
check("the next look asks GitHub again", p._at == 0 and "1" not in p._issues)
pages[:] = [connection([node(2)])]
check("a closed issue leaves the list at once", list(p._rows) == [2] and p.listing(version).get("issues") is not None)
ended(p)
p.set_state("1", None)
check("an issue can be opened again", "reopenIssue" in calls[-1], calls[-1])
p.comment("1", "Said")
check("a comment is posted with its text", "addComment" in calls[-1] and '"body": "Said"' in calls[-1], calls[-1])


def written_meanwhile(argv, timeout=None, stdin=None):
    answer = fake(argv, timeout, stdin)
    if "timelineItems" in stdin:
        p.comment("1", "Meanwhile")
    return answer


gh.run = written_meanwhile
check("an issue read while a write landed is not kept", p.issue("1") is not None and "1" not in p._issues)
gh.run = fake


def refused(write):
    try:
        write()
    except RuntimeError as exc:
        return str(exc)
    return None



options[:] = ["MORE", None]
got = p.options()
check("labels are read to the last page", len(got["labels"]) == 2 and got["milestones"][0]["title"] == "v1", got)
p.set_label("1", "web", True)
check("a label is put on by its id", "addLabelsToLabelable" in calls[-1] and '"labels": ["L1", "L1"]' in calls[-1], calls[-1])
p.set_label("1", "web", False)
check("and taken off", "removeLabelsFromLabelable" in calls[-1], calls[-1])
p.set_milestone("1", "v1")
check("a milestone is set by its id", '"milestone": "M1"' in calls[-1], calls[-1])
check("and looked up among the closed ones too", "OPEN" not in calls[-3] and '"title": "v1"' in calls[-3], calls[-3])
p.set_milestone("1", None)
check("and cleared", '"milestone": null' in calls[-1], calls[-1])
count = len(calls)
check("a label or milestone the repo lacks is refused unsent",
      "no label" in (refused(lambda: p.set_label("1", "nope", True)) or "")
      and "no milestone" in (refused(lambda: p.set_milestone("1", "nope")) or "")
      and not any("mutation" in sent for sent in calls[count:]))

text.update(id="N1", body="- [ ] a", bodyHTML="", viewerCanUpdate=True, __typename="IssueComment",
            issue={"number": 1}, repository={"nameWithOwner": "o/r"})
digest = gh.written(text, "")["digest"]
refuse = "updateIssueComment"
check("a task box in a comment is ticked by rewriting it",
      "may not" in (refused(lambda: p.set_task("1", "N1", 0, True, digest)) or "") and '"body": "- [x] a"' in calls[-1], calls[-1])
text.update(__typename="Issue", number=1)
refuse = "updateIssue("
check("and one in the description",
      "may not" in (refused(lambda: p.set_task("1", "N1", 0, True, digest)) or "") and "updateIssue(" in calls[-1], calls[-1])
check("a text of another issue is refused", "not part of #2" in (refused(lambda: p.set_task("2", "N1", 0, True, digest)) or ""))
check("a text that changed is left alone", p.set_task("1", "N1", 0, True, "0" * 16) is None)
text.update(__typename="IssueComment")
refuse = ""
p._issues["1"] = (0.0, {})
check("a comment is hidden through the issue's provider, and the next read is fresh",
      p.set_text("1", "N1", "hide", "", "", "OUTDATED") == {} and "minimizeComment" in calls[-1] and "1" not in p._issues, calls[-1])
text.update(viewerCanReact=True)
refuse = "addReaction"
check("a comment is reacted to through the issue's provider",
      "may not" in (refused(lambda: p.set_text("1", "N1", "react", "", "", "EYES")) or "") and '"content": "EYES"' in calls[-1], calls[-1])
refuse = ""
check("and one of another issue is refused", "not part of #2" in (refused(lambda: p.set_text("2", "N1", "delete", "", "", "")) or ""))

refuse = "closeIssue"
check("a refused close says why and keeps the row",
      "may not" in (refused(lambda: p.set_state("2", "completed")) or "") and 2 in p._rows)
is_issue, refuse, count = False, "", len(calls)
check("a pull request's number is never closed",
      refused(lambda: p.set_state("2", "completed")) is not None and len(calls) == count + 1, calls[count:])
one.clear()
one["__typename"] = "PullRequest"
check("a pull request's number says it is one, and is not kept", p.issue("2") == {"is_pull": True} and "2" not in p._issues)
one.clear()
check("a number that is no issue answers nothing", p.issue("2") is None)
sys.exit(failed)
PYSRC
); then
    echo "$OUT" | grep '^  ok'
else
    fail "provider: $(echo "$OUT" | grep -v '^  ok' | tail -12 | tr '\n' ' ')"
fi

echo
echo "== the routes =="

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import types

from pullman import server


class Issues:
    def __init__(self, found):
        self.found, self.asked = found, []

    def listing(self, have, fresh):
        self.asked.append((have, fresh))
        return {"version": "7"}

    def closed(self, after):
        self.asked.append(after)
        return self.found

    def issue(self, number):
        self.asked.append(number)
        return self.found


def ask(route, issues, query):
    got = []
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=types.SimpleNamespace(issues=issues)))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    getattr(server.BoardHandler, route)(h, query)
    return got[0]


up, down = Issues({"issues": []}), Issues(None)
print("open", ask("_issues", up, {"have": ["7"], "fresh": ["1"]}), up.asked[-1])
print("closed", ask("_issues", up, {"state": ["closed"], "after": ["CUR"]})[0], up.asked[-1])
print("one", ask("_issue", up, {"number": ["12"]})[0], up.asked[-1])


class Writes:
    def __init__(self, fail=""):
        self.fail, self.did = fail, []

    def set_state(self, number, reason):
        self.did.append((number, reason))
        if self.fail == "state":
            raise RuntimeError("no")

    def comment(self, number, text):
        self.did.append((number, text))
        if self.fail == "comment":
            raise RuntimeError("no")


def write(issues, **payload):
    try:
        return ask("_issue_state", issues, {"number": "5", **payload}), issues.did
    except server.ActionError as exc:
        return exc.status, str(exc), issues.did


print("close", write(Writes(), state="closed", reason="completed", comment=" hi "))
print("reopen", write(Writes(), state="open", comment="ignored"))
print("badreason", write(Writes(), state="closed", reason="spam"))
print("badstate", write(Writes(), state="gone"))
print("refused", write(Writes("state"), state="closed", reason="completed", comment="hi"))
print("lost", write(Writes("comment"), state="closed", reason="completed", comment="hi"))


class Edits:
    def __init__(self):
        self.did = []

    def __getattr__(self, name):
        return lambda *args: self.did.append((name, *args))


def edit(route, **payload):
    issues = Edits()
    try:
        return ask(route, issues, {"number": "5", **payload})[0], issues.did
    except server.ActionError as exc:
        return exc.status, issues.did


print("label", edit("_issue_edit", label="web", on=False))
print("milestone", edit("_issue_edit", milestone="v1"), edit("_issue_edit", milestone=None))
print("badedit", edit("_issue_edit"), edit("_issue_edit", label="web"), edit("_issue_edit", milestone=3))
print("comment", edit("_issue_comment", body="hi"), edit("_issue_comment", body=" "))
print("down", ask("_issues", down, {"state": ["closed"]})[0], ask("_issue", down, {"number": ["12"]})[0])
PYSRC
)
echo "$out" | contains "^open (200, {'ok': True, 'version': '7'}) ('7', True)" &&
    pass "the open list is answered for the version the page holds" || fail "open: $out"
echo "$out" | contains "^closed 200 CUR" &&
    pass "closed issues are asked for by their cursor" || fail "closed: $out"
echo "$out" | contains "^one 200 12" &&
    pass "one issue is answered by its number" || fail "one: $out"
echo "$out" | contains "^down 502 502" &&
    pass "GitHub not answering is an error, not an empty answer" || fail "down: $out"

echo "$out" | contains "^close ((200, {'ok': True, 'warning': None}), \[('5', 'completed'), ('5', ' hi ')\])" &&
    pass "a close sends its reason and then its comment" || fail "close: $out"
echo "$out" | contains "^reopen ((200, .*\[('5', None)\])" &&
    pass "a reopen sends no comment" || fail "reopen: $out"
echo "$out" | contains "^badreason (400, .*, \[\])" && echo "$out" | contains "^badstate (400, .*, \[\])" &&
    pass "an unknown state or reason is refused before GitHub is asked" || fail "checks: $out"
echo "$out" | contains "^refused (502, 'GitHub did not close #5: no', \[('5', 'completed')\])" &&
    pass "a close that failed posts no comment" || fail "refused: $out"
echo "$out" | contains "^lost ((200, .*#5 is closed, but the comment was not posted: no" &&
    pass "a comment lost after the close is told" || fail "lost: $out"

echo "$out" | contains -xF "label (200, [('set_label', '5', 'web', False)])" &&
    pass "a label is changed by its name" || fail "label: $out"
echo "$out" | contains -xF "milestone (200, [('set_milestone', '5', 'v1')]) (200, [('set_milestone', '5', None)])" &&
    pass "a milestone is set or cleared" || fail "milestone: $out"
echo "$out" | contains -xF "badedit (400, []) (400, []) (400, [])" &&
    pass "an edit that names nothing to change is refused" || fail "badedit: $out"
echo "$out" | contains -xF "comment (200, [('comment', '5', 'hi')]) (400, [])" &&
    pass "a comment is posted, an empty one refused" || fail "comment: $out"

echo
echo "== the task card =="

out=$(PYTHONPATH="$BOARD" PULLMAN_T="$(mktemp -d)" python3 - <<'PYSRC'
import os
from pathlib import Path

from pullman import todos
from pullman.actions import titles, work

todos.STATE_DIR = Path(os.environ["PULLMAN_T"])
asked = []
titles.request = lambda item: asked.append(item["id"])


def add(**payload):
    result, _ = work.todo_action(Path("."), {"action": "add", "prompt": "p", **payload})
    return result.command[0]


one = add(issues=[5, "6", -1, True], title="fix: it")
two = add(issues=[7, 8])
cards = {t["id"]: t for t in todos.load()}
print("issues", cards[one]["issues"], cards[two]["issues"])
print("titles", cards[one]["auto_title"], cards[two]["auto_title"], asked == [two])
todos.remove(one)
print("trash", todos.recently_removed()[0]["issues"])
todos.restore(one)
todos.rename(one, "named")
print("kept", next(t for t in todos.load() if t["id"] == one)["issues"])
PYSRC
)
echo "$out" | contains "^issues \[5\] \[7, 8\]" &&
    pass "a card keeps the issues it was made from, and nothing that is no number" || fail "issues: $out"
echo "$out" | contains "^titles fix: it None True" &&
    pass "one issue's title names its card, several ask for an automatic one" || fail "titles: $out"
echo "$out" | contains "^trash \[5\]" && echo "$out" | contains "^kept \[5\]" &&
    pass "the issues survive a removal, a restore and a later change" || fail "kept: $out"

echo
echo "== the page =="

if ! command -v node >/dev/null 2>&1; then
    skip "node is not installed, so the Issues tab cannot be driven"
else
    if OUT=$(page_js "$FIXTURES/board-issues-harness.js" 2>&1); then
        echo "$OUT" | grep '^  ok' | sed 's/^  ok/  ok /'
    else
        fail "page: $(echo "$OUT" | grep -v '^  ok' | head -12 | tr '\n' ' ')"
    fi
fi

finish
