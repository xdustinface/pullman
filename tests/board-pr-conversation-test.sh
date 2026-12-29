#!/usr/bin/env bash
# Guard the PR view's Conversation tab: two GraphQL reads become a timeline with each
# review thread under its review, the description comes ahead of it, a ticked task rewrites its text on GitHub, the routes
# answer or say why not, and the page draws every kind of entry and counts the comments.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

section "what is read from GitHub"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import datetime as dt
import json
import threading
import time
from pullman.providers import CommandFailed
from pullman.providers import github as gh

def who(login, bot=False):
    return {"__typename": "Bot" if bot else "User", "login": login,
            "avatarUrl": "https://avatars.githubusercontent.com/" + login}

def comment(login, at, review, bot=False, hunk="@@ -1,2 +1,2 @@\n a\n-b\n+c"):
    return {"author": who(login, bot), "body": "c by " + login, "bodyHTML": "<p>c by " + login + "</p>", "createdAt": at,
            "diffHunk": hunk, "pullRequestReview": {"id": review}}

PULL = {
    "author": who("dev"), "createdAt": "2026-12-01T10:00:00Z",
    "id": "PR1", "body": "- [ ] a", "viewerCanUpdate": True,
    "bodyHTML": '<ul><li><input type="checkbox" class="task-list-item-checkbox"> a</li></ul><script>x</script>',
    "reviewRequests": {"nodes": [{"requestedReviewer": {"__typename": "Team", "name": "core"}},
                                 {"requestedReviewer": who("bob")}]},
    "reviews": {"nodes": [
        {"id": "R1", "author": who("alice"), "state": "APPROVED", "body": "", "submittedAt": "2026-12-01T11:00:00Z"},
        {"id": "R2", "author": who("alice"), "state": "COMMENTED", "body": "", "submittedAt": "2026-12-01T12:00:00Z"},
        {"id": "R3", "author": who("bot", True), "state": "COMMENTED", "body": "x", "submittedAt": "2026-12-01T12:00:00Z"},
        {"id": "R4", "author": who("dev"), "state": "COMMENTED", "body": "", "submittedAt": "2026-12-01T12:30:00Z"},
        {"id": "R5", "author": who("bob"), "state": "CHANGES_REQUESTED", "body": "", "submittedAt": "2026-12-01T13:00:00Z"},
        {"id": "R6", "author": who("zed"), "state": "PENDING", "body": "", "submittedAt": None},
        {"id": "R7", "author": who("dana"), "state": "COMMENTED", "body": "", "submittedAt": "2026-12-01T13:30:00Z"},
    ]},
    "latestOpinionatedReviews": {"nodes": [
        {"author": who("dana"), "state": "APPROVED"},
        {"author": who("alice"), "state": "APPROVED"},
    ]},
    "closingIssuesReferences": {"nodes": [{"number": 3, "url": "https://github.com/o/r/issues/3", "title": "broken"}]},
    "reviewThreads": {"nodes": [
        {"id": "T2", "isResolved": False, "isOutdated": True, "path": "b.rs", "line": None, "originalLine": 9,
         "diffSide": "RIGHT", "comments": {"nodes": [comment("bot", "2026-12-01T11:59:00Z", "R3", True)]}},
        {"id": "T1", "isResolved": True, "isOutdated": False, "path": "a.rs", "line": 12, "originalLine": 12,
         "diffSide": "LEFT", "comments": {"nodes": [
             comment("bot", "2026-12-01T11:58:00Z", "R3", True,
                     "@@ -10,3 +10,4 @@ fn x\n ctx\n-old\n+new\n\\ No newline at end of file\n+more"),
             comment("dev", "2026-12-01T12:30:00Z", "R4")]}},
        {"id": "T3", "isResolved": False, "isOutdated": False, "path": "c.rs", "line": 3, "originalLine": 3,
         "diffSide": "RIGHT", "comments": {"nodes": [comment("carol", "2026-12-01T10:30:00Z", "GONE")]}},
        {"id": "T4", "comments": {"nodes": []}},
        {"id": "T5", "path": "d.rs", "line": 1, "diffSide": "RIGHT", "comments": {"nodes": [
            {**comment("zed", "2026-12-01T12:05:00Z", "R6"), "state": "PENDING"}]}},
    ]},
    "timelineItems": {"nodes": [
        {"__typename": "PullRequestCommit", "commit": {"id": "N1", "oid": "abc", "messageHeadline": "feat: a",
         "committedDate": "2026-12-01T10:05:00Z", "author": {"name": "Dev", "user": {"login": "dev"}, "avatarUrl": "https://evil.test/a"}}},
        {"__typename": "ReviewRequestedEvent", "actor": who("dev"), "createdAt": "2026-12-01T10:10:00Z",
         "requestedReviewer": {"__typename": "Team", "name": "core"}},
        {"__typename": "IssueComment", "id": "C1", "author": who("ci", True), "body": "hi", "bodyHTML": "<p>hi</p>", "createdAt": "2026-12-01T11:00:00Z"},
        {"__typename": "PullRequestReview", "id": "R3", "author": who("bot", True), "state": "COMMENTED",
         "body": "x", "bodyHTML": "<p>x</p>", "submittedAt": "2026-12-01T12:00:00Z"},
        {"__typename": "PullRequestReview", "id": "R6", "author": who("zed"), "state": "PENDING",
         "body": "", "submittedAt": None},
        {"__typename": "HeadRefForcePushedEvent", "actor": None, "createdAt": "2026-12-01T12:10:00Z",
         "beforeCommit": {"oid": "b0"}, "afterCommit": {"oid": "a1"}},
        {"__typename": "ConvertToDraftEvent", "actor": who("dev"), "createdAt": "2026-12-01T12:20:00Z"},
        {"__typename": "ReadyForReviewEvent", "actor": who("dev"), "createdAt": "2026-12-01T12:21:00Z"},
        {"__typename": "ClosedEvent", "actor": who("dev"), "createdAt": "2026-12-01T12:22:00Z"},
        {"__typename": "ReopenedEvent", "actor": who("dev"), "createdAt": "2026-12-01T12:23:00Z"},
        {"__typename": "MergedEvent", "actor": who("dev"), "createdAt": "2026-12-01T14:00:00Z", "commit": {"oid": "m1"}},
        {"__typename": "ClosedEvent", "actor": who("dev"), "createdAt": "2026-12-01T14:00:01Z"},
        {"__typename": "ReviewDismissedEvent", "previousReviewState": "APPROVED", "review": {"id": "R3"}},
        {"__typename": "ReviewDismissedEvent", "previousReviewState": "APPROVED", "review": None},
        {"__typename": "SomethingNew"},
        {"__typename": "PullRequestCommit", "commit": {"id": "N2", "oid": "def", "messageHeadline": "fix: b",
         "committedDate": "2026-12-01T14:00:02Z",
         "author": {"name": "dev", "user": None, "avatarUrl": "https://avatars.githubusercontent.com/u/e"}}},
    ]},
}

calls = []
# What each query fails with, by the connection it reads, one per try.
FAIL = {}
def part(argv):
    query = next((a for a in argv if a.startswith("query=")), "")
    return next((name for name in ("reviewThreads", "timelineItems") if name in query), "opening")
def fake(argv, timeout=None, stdin=None):
    calls.append(argv)
    name = part(argv)
    if FAIL.get(name):
        raise FAIL[name].pop(0)
    # Only what the query asks for, so a field read by neither is missed.
    pull = PULL and {k: v for k, v in PULL.items() if k == name or (
        name != "reviewThreads" and k not in ("reviewThreads", "timelineItems"))}
    return json.dumps({"data": {"repository": {"pullRequest": pull}}})
gh.run = fake

class Cfg:
    repo = "o/r"

g = gh.GitHubPRProvider(Cfg())
c = g.conversation("7", "h1")
print("asked", calls[-1][:3], [a for a in calls[-1] if a.split("=")[0] in ("owner", "name", "number")])
print("author", c["author"], c["bot"])
print("description", c["description"]["id"], c["description"]["html"], len(c["description"]["digest"]))
print("avatars", c["avatars"]["dev"], c["avatars"]["ci[bot]"], "ci" in c["avatars"], "Dev" in c["avatars"])
print("kinds", " ".join(e["kind"] + (":" + e["id"] if e["kind"] in ("thread", "review") else "") for e in c["timeline"]))
print("was", [(e["id"], e.get("was")) for e in c["timeline"] if e["kind"] == "review"], "previousReviewState" in gh.TIMELINE_QUERY)
commit = c["timeline"][0]
print("commit", commit["sha"], commit["subject"], commit["author"], commit["at"] is not None, "statusCheckRollup" in gh.TIMELINE_QUERY)
req = c["timeline"][1]
print("requested", req["author"], req["who"])
ci = next(e for e in c["timeline"] if e["kind"] == "comment")
print("comment", ci["author"], ci["bot"], ci["id"], ci["html"], "body" in ci)
push = next(e for e in c["timeline"] if e["kind"] == "force_pushed")
print("pushed", push["author"], push["before"], push["after"])
t1 = next(e for e in c["timeline"] if e.get("id") == "T1")
print("thread", t1["path"], t1["line"], t1["side"], t1["resolved"], t1["outdated"], [x["author"] for x in t1["comments"]], t1["comments"][0]["bot"], t1["comments"][1]["html"])
print("excerpt", [(r["kind"], r["old"], r["new"], r["text"]) for r in t1["excerpt"]])
t2 = next(e for e in c["timeline"] if e.get("id") == "T2")
print("outdated", t2["line"], t2["outdated"], len(t2["excerpt"]))
print("reviewers", [(r["author"], r["bot"], r["state"]) for r in c["reviewers"]])

g.conversation("7", "h1")
print("cached", len(calls))
g.conversation("7", "h2")
print("moved", len(calls))
g._conversations["7"] = ("h2", 0.0, c)
g.conversation("7", "h2")
print("aged", len(calls))

# Once held a while, GitHub is asked for free whether it changed before it is read in full.
rest, conditions, limits = {}, [], set()
def rest_or_graphql(argv, timeout=None, stdin=None, check=True):
    if argv[2] != "-i":
        return fake(argv)
    conditions.append(argv[-1])
    limits.add(timeout)
    tag, body = rest[next(end for end in rest if argv[-1].split("?")[0].endswith(end))]
    if body is None:
        return "HTTP/2.0 500 Oops\n\n"
    if f"If-None-Match: {tag}" in argv:
        return f"HTTP/2.0 304 Not Modified\nEtag: {tag}\n\n"
    return f"HTTP/2.0 200 OK\nETag: {tag}\n\n{json.dumps(body)}"
gh.run = rest_or_graphql
def look(read_ago=gh.CONVERSATION_TTL_SECONDS - 1, asked_ago=None, provider=g):
    """Ages the held conversation, reads it, and returns the full reads and the checks made."""
    head, _, held = provider._conversations["7"]
    now = time.time()
    provider._conversations["7"] = (head, now - read_ago, held)
    provider._watch._asked["7"] = 0.0 if asked_ago is None else now - asked_ago
    calls.clear()
    conditions.clear()
    got = provider.conversation("7", "h2")
    return got and len(calls), len(conditions)
quiet = {"updated_at": "2026-12-01T10:00:00Z", "comments": 0}
rest.update({"issues/7": ('"a"', quiet), "issues/7/comments": ('"b"', []), "pulls/7/comments": ('"c"', [])})
print("just read", *look(read_ago=1))
print("just asked", *look(asked_ago=1))
print("unchanged", *look(), conditions)
print("unchanged again", *look())
print("check limits", limits)
for end, body in (("issues/7", {**quiet, "comments": 250}), ("issues/7/comments", [{"id": 1}]), ("pulls/7/comments", [{"id": 2}])):
    rest[end] = (f'"{end}"', body)
    print("changed", end, *look(), *look())
print("last page", conditions[1].split("?")[1])
# The first answer fails the second, which must not lose the change the first one saw.
rest["issues/7"], rest["pulls/7/comments"] = ('"d"', {**quiet, "comments": 251}), ('"e"', None)
print("cannot ask", *look())
rest["pulls/7/comments"] = ('"c2"', [{"id": 2}])
print("can ask again", *look())
rest["issues/7"] = ('"f"', {**quiet, "comments": 252})
FAIL["timelineItems"] = [RuntimeError("gh is down")]
print("failed read", *look())
calls.clear()
print("held after it", g.opening("7", True) == c, len(calls))
print("failed read again", g.conversation("7", "h2") is not None, len(calls))
new = gh.GitHubPRProvider(Cfg())
new._conversations["7"] = ("h2", 0.0, c)
rest["issues/7"] = ('"g"', {"updated_at": dt.datetime.now(dt.UTC).strftime("%Y-%m-%dT%H:%M:%SZ"), "comments": 0})
print("changed since the read", *look(provider=new), *look(provider=new))
gh.run = fake

def failing(name, *errors):
    FAIL[name] = list(errors)
    g = gh.GitHubPRProvider(Cfg())
    calls.clear()
    got = g.conversation("7", "h1")
    left = len(FAIL.pop(name))
    return got == c, len(g._conversations), sum(part(a) == name for a in calls), left
CUT = CommandFailed("gh api graphql: gh: HTTP 502")
SLOW = CommandFailed("gh api graphql: gh: Something went wrong while executing your query. This may be the result of a timeout, or it could be a GitHub bug.")
for name in ("reviewThreads", "timelineItems"):
    print("failed", name, *failing(name, RuntimeError("gh is down")))
    print("refused", name, *failing(name, CommandFailed("gh api graphql: gh: Bad credentials (HTTP 401)")))
    print("cut", name, *failing(name, CUT))
    print("slow", name, *failing(name, SLOW))
    print("cut twice", name, *failing(name, CUT, CUT))

# Each read waits for the other, so one after the other would break the barrier.
both = threading.Barrier(2, timeout=5)
def together(argv, timeout=None):
    both.wait()
    return fake(argv)
gh.run = together
print("parallel", gh.GitHubPRProvider(Cfg()).conversation("7", "h1") == c)
gh.run = fake

# The checks of the commits are read apart from the timeline, in batches side by side.
g = gh.GitHubPRProvider(Cfg())
print("checks unread", g.commit_checks("7"))
g.conversation("7", "h1")
g.comment("7", "hi")
gh.COMMIT_CHECKS_BATCH = 1
ROLLUPS = {"N1": ("abc", {"state": "FAILURE"}), "N2": ("def", None)}
batches, down = threading.Barrier(2, timeout=5), set()
def rollups(argv, timeout=None, stdin=None):
    batches.wait()
    ids = json.loads(stdin)["variables"]["ids"]
    if down & set(ids):
        raise CUT
    return json.dumps({"data": {"nodes": [{"oid": ROLLUPS[i][0], "statusCheckRollup": ROLLUPS[i][1]} for i in ids]}})
gh.run = rollups
print("checks", g.commit_checks("7"))
ROLLUPS["N1"] = ("abc", {"state": "SUCCESS"})
print("checks run again", g.commit_checks("7"))
down = {"N2"}
print("checks partly", g.commit_checks("7"))
down = {"N1", "N2"}
print("checks down", g.commit_checks("7"))
gh.COMMIT_CHECKS_BATCH = 2
def one_failed(node, *path):
    nodes = [{"oid": "abc", "statusCheckRollup": {"state": "SUCCESS"}}, node]
    answer = {"data": {"nodes": nodes}, "errors": [{"message": "no", "path": ["nodes", 1, *path]}]}
    def refuse(argv, timeout=None, stdin=None):
        raise CommandFailed("gh api graphql: gh: no", json.dumps(answer))
    gh.run = refuse
    return g.commit_checks("7")
print("commit unread", one_failed(None))
print("state unread", one_failed({"oid": "def", "statusCheckRollup": None}, "statusCheckRollup"))
gh.run = fake
full, PULL = PULL, {**PULL, "timelineItems": {"nodes": []}}
g.conversation("9", "h1")
PULL = full
calls.clear()
print("checks of none", g.commit_checks("9"), len(calls))

g = gh.GitHubPRProvider(Cfg())
calls.clear()
early = g.opening("7")
print("opening", [part(a) for a in calls], len(g._conversations), "timeline" in early,
      all(early[k] == c[k] for k in ("author", "bot", "created", "description", "reviewers", "issues")))
print("issues", early["issues"])
calls.clear()
print("nothing held", "timeline" in g.opening("7", True), len(calls))
g.conversation("7", "h1")
calls.clear()
print("held", g.opening("7", True) == c, len(calls), "asked", "timeline" in g.opening("7"), len(calls))
g.comment("7", "hi")
print("written", "timeline" in g.opening("7", True))
FAIL["opening"] = [RuntimeError("gh is down")]
print("no opening", g.opening("7"))

# GitHub answers what it can beside its errors, and `gh` then exits 1.
LINKED = ["repository", "pullRequest", "closingIssuesReferences"]
def partly(found, *paths, only="timelineItems"):
    pull = {**{k: v for k, v in PULL.items() if k != "reviewThreads"}, "closingIssuesReferences": found}
    answer = {"data": {"repository": {"pullRequest": pull}}, "errors": [{"message": "no", "path": p} for p in paths]}
    FAIL[only] = [CommandFailed("gh api graphql: gh: no", json.dumps(answer))]
    g = gh.GitHubPRProvider(Cfg())
    got = g.conversation("7", "h1")
    return got and (got["issues"], got["timeline"] == c["timeline"], len(g._conversations))
print("one issue unread", partly({"nodes": [None, PULL["closingIssuesReferences"]["nodes"][0]]}, [*LINKED, "nodes", 0]))
print("issues unread", partly(None, LINKED))
print("more unread", partly(None, LINKED, ["repository", "pullRequest", "timelineItems"]))
PULL = None
print("missing", g.conversation("8", ""), g.opening("8"), len(g._conversations))
PYSRC
)
echo "$out" | contains -x "asked \['gh', 'api', 'graphql'\] \['owner=o', 'name=r', 'number=7'\]" \
    && pass "it asks GraphQL for this repository's pull request by number" || fail "query: $out"
echo "$out" | contains -x "author dev False" \
    && pass "the author comes back" || fail "author: $out"
echo "$out" | contains -xF 'description PR1 <ul><li><input type="checkbox" aria-label="Task" data-ghtask="0"> a</li></ul> 16' \
    && pass "the description comes as GitHub rendered it, made safe, with its task clickable" || fail "description: $out"
echo "$out" | contains -xF "avatars https://avatars.githubusercontent.com/dev https://avatars.githubusercontent.com/ci False False" \
    && pass "everyone's avatar comes by name, a bot's apart from a person's, a login's over a git name's and none from another host" || fail "avatars: $out"
echo "$out" | contains -xF "was [('R3', 'APPROVED')] True" \
    && pass "a dismissed review keeps the verdict it had" || fail "was: $out"
echo "$out" | contains -x "kinds commit review_requested thread:T3 comment review:R3 thread:T1 thread:T2 force_pushed draft ready closed reopened merged commit" \
    && pass "the timeline runs oldest first, threads under their review by time, a stray one by its own time, a pending review and its thread, a merge's own close and an unknown item left out" \
    || fail "kinds: $out"
echo "$out" | contains -x "commit abc feat: a dev True False" \
    && pass "a commit carries its subject and author, without waiting for its checks" || fail "commit: $out"
echo "$out" | contains -x "requested dev core" \
    && pass "a review request names a team by its name" || fail "request: $out"
echo "$out" | contains -xF "comment ci True C1 <p>hi</p> False" \
    && pass "a bot's comment is marked as a bot's, and comes rendered, without its markdown" || fail "comment: $out"
echo "$out" | contains -x "pushed ghost b0 a1" \
    && pass "a force push names both heads, and a deleted account reads as ghost" || fail "push: $out"
echo "$out" | contains -x "thread a.rs 12 LEFT True False \['bot', 'dev'\] True <p>c by dev</p>" \
    && pass "a thread keeps its path, line, side, state and every comment" || fail "thread: $out"
echo "$out" | contains -x "excerpt \[('ctx', 10, 10, 'ctx'), ('del', 11, None, 'old'), ('add', None, 11, 'new'), ('add', None, 12, 'more')\]" \
    && pass "the excerpt is the hunk's last lines with old and new numbers, the no-newline marker skipped" \
    || fail "excerpt: $out"
echo "$out" | contains -x "outdated 9 True 3" \
    && pass "an outdated thread falls back to its original line" || fail "outdated: $out"
echo "$out" | contains -x "reviewers \[('alice', False, 'APPROVED'), ('bot', True, 'COMMENTED'), ('bob', False, 'REQUESTED'), ('dana', False, 'APPROVED'), ('core', False, 'REQUESTED')\]" \
    && pass "a reviewer's approval outlasts a later comment, even one older than the reviews read, a new request wins, and the author is no reviewer" \
    || fail "reviewers: $out"
echo "$out" | contains -x "cached 2" \
    && pass "the same head read again soon comes from the cache" || fail "cache: $out"
echo "$out" | contains -x "moved 4" \
    && pass "a moved head reads again at once" || fail "moved: $out"
echo "$out" | contains -x "aged 6" \
    && pass "an old read is read again on the same head, since comments come without a push" || fail "aged: $out"
for want in "just read 0 0|one read moments ago stands without asking GitHub" \
    "just asked 0 0|and so does one just asked about" \
    "unchanged 0 3 ['repos/o/r/issues/7', 'repos/o/r/issues/7/comments?per_page=100&page=1', 'repos/o/r/pulls/7/comments?sort=updated&direction=desc&per_page=100']|a held one is checked with three free reads, and stands" \
    "unchanged again 0 3|for as long as nothing changes" \
    "check limits {3}|each check gives up early enough for the full read to finish in time" \
    "changed issues/7 2 3 0 3|a change to the pull request has it read in full once" \
    "changed issues/7/comments 2 3 0 3|so does one to a comment, such as a reaction" \
    "changed pulls/7/comments 2 3 0 3|and one to a comment on a line" \
    "last page per_page=100&page=3|the newest comments are checked on a long one" \
    "cannot ask 0 3|it stands while GitHub cannot be asked" \
    "can ask again 2 3|and a change seen before that failure is not lost" \
    "failed read None 3|a full read that fails answers nothing" \
    "held after it True 0|but the last whole one is still held for the opening" \
    "failed read again True 2|and is tried again, though the change was reported once" \
    "changed since the read 2 3 0 3|the first check finds a change made since the read"; do
    echo "$out" | contains -xF "${want%%|*}" && pass "${want#*|}" || fail "${want%%|*}: $out"
done
for name in reviewThreads timelineItems; do
    echo "$out" | contains -x "failed $name False 0 1 0" \
        && pass "a failed read of $name answers nothing and caches nothing" || fail "failure: $out"
    echo "$out" | contains -x "refused $name False 0 1 0" \
        && pass "and one GitHub refused is not asked again" || fail "refused: $out"
    echo "$out" | contains -x "cut $name True 1 2 0" && echo "$out" | contains -x "slow $name True 1 2 0" \
        && pass "one GitHub cut off is asked again, and then answers in full" || fail "cut: $out"
    echo "$out" | contains -x "cut twice $name False 0 2 0" \
        && pass "but only once" || fail "cut twice: $out"
done
echo "$out" | contains -x "parallel True" \
    && pass "the threads and the rest are read at the same time" || fail "parallel: $out"
for want in "checks unread None|no checks are read before a timeline named the commits" \
    "checks {'abc': 'failed', 'def': None}|the checks come in the page's words, in batches read at the same time, also after a write" \
    "checks run again {'abc': 'passed', 'def': None}|and are read anew each time, since a finished check can run again" \
    "checks partly {'abc': 'passed'}|a batch that fails leaves its commits out and keeps the others" \
    "checks down None|with no batch answered there is no answer" \
    "commit unread {'abc': 'passed'}|a commit GitHub cannot read leaves out no other of its batch" \
    "state unread {'abc': 'passed'}|nor does one whose checks alone failed, which is not shown as having none" \
    "checks of none {} 0|a timeline without commits needs no request"; do
    echo "$out" | contains -xF "${want%%|*}" && pass "${want#*|}" || fail "${want%%|*}: $out"
done
echo "$out" | contains -xF "opening ['opening'] 0 False True" \
    && pass "the opening is the description, reviewers and linked issues alone, the same as in the whole read, and is not cached" || fail "opening: $out"
echo "$out" | contains -xF "issues [{'number': '3', 'url': 'https://github.com/o/r/issues/3', 'title': 'broken'}]" \
    && pass "the linked issues come in that one request, with their titles" || fail "issues: $out"
echo "$out" | contains -xF "nothing held False 1" \
    && pass "with nothing held, the opening is asked for" || fail "nothing held: $out"
echo "$out" | contains -xF "held True 0 asked False 1" \
    && pass "a held conversation answers without a request, but only when asked for" || fail "held: $out"
echo "$out" | contains -xF "written False" \
    && pass "and never once something was written since" || fail "written: $out"
echo "$out" | contains -xF "one issue unread ([{'number': '', 'url': '', 'title': ''}, {'number': '3', 'url': 'https://github.com/o/r/issues/3', 'title': 'broken'}], True, 1)" \
    && pass "a linked issue that cannot be read leaves the others and the timeline" || fail "one issue: $out"
echo "$out" | contains -xF "issues unread (None, True, 1)" \
    && pass "so do all of them, without reading as no linked issues" || fail "issues unread: $out"
echo "$out" | contains -xF "more unread None" \
    && pass "anything else that fails still fails the read" || fail "more unread: $out"
echo "$out" | contains -x "no opening None" \
    && pass "a failed read of the opening answers nothing" || fail "no opening: $out"
echo "$out" | contains -x "missing None None 0" \
    && pass "a pull request GitHub does not know answers nothing" || fail "missing: $out"

section "ticking a task"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
from pullman.providers import github as gh

BODY = "Run:\r\n- [ ] one\r\n- [x] two"
def rendered(body):
    return "".join('<input type="checkbox" class="task-list-item-checkbox"%s>' % (" checked" if "[x]" in l else "")
                   for l in body.split("\n") if "[" in l)
def node(kind, **over):
    out = {"__typename": kind, "id": "N1", "body": BODY, "bodyHTML": rendered(BODY), "viewerCanUpdate": True,
           "repository": {"nameWithOwner": "O/r"}, "pullRequest": {"number": 7}}
    if kind == "PullRequest":
        out["number"] = out.pop("pullRequest")["number"]
    return {**out, **over}

HELD, sent, FAIL = None, [], ""
def fake(argv, timeout=None, stdin=None):
    ask = json.loads(stdin)
    sent.append((argv, ask))
    if "mutation" not in ask["query"]:
        return json.dumps({"data": {"node": HELD}})
    if FAIL:
        raise RuntimeError(FAIL)
    body = ask["variables"]["body"]
    return json.dumps({"data": {"done": {"node": {"id": "N1", "body": body, "bodyHTML": rendered(body), "viewerCanUpdate": True}}}})
gh.run = fake

class Cfg:
    repo = "o/r"
g = gh.GitHubPRProvider(Cfg())
digest = gh.written(node("IssueComment"), "")["digest"]
def tick(number="7", index=0, checked=True, at=digest):
    sent.clear()
    try:
        got = g.set_task(number, "N1", index, checked, at)
    except RuntimeError as exc:
        return f"refused: {exc}", len(sent)
    return got, len(sent)

for kind in ("IssueComment", "PullRequest", "PullRequestReview", "PullRequestReviewComment"):
    HELD = node(kind)
    g._conversations["7"] = ("h", 0.0, {})
    got, calls = tick()
    argv, ask = sent[-1]
    name = ask["query"].split("done: ")[1].split(":")[0]
    print("wrote", name, argv[-2:], ask["variables"] == {"id": "N1", "body": BODY.replace("[ ]", "[x]")},
          got["html"].count(" checked"), got["digest"] != digest, "7" in g._conversations)
HELD = node("IssueComment")
got, _ = tick(index=1, checked=False)
print("cleared", sent[-1][1]["variables"]["body"] == BODY.replace("[x]", "[ ]"))
second, _ = tick(at="0" * 16)
print("changed", second, len(sent))
HELD = node("IssueComment", viewerCanUpdate=False)
print("locked", *tick())
HELD = node("IssueComment", pullRequest={"number": 8})
print("elsewhere", *tick())
HELD = node("IssueComment", repository={"nameWithOwner": "o/other"})
print("foreign", *tick())
for HELD in (None, {"__typename": "Issue"}, node("IssueComment", pullRequest=None)):
    print("unknown", *tick())
HELD = node("IssueComment")
print("missing", *tick(index=5))
FAIL = "gh is down"
g._conversations["7"] = ("h", 0.0, {})
print("down", *tick(), "7" in g._conversations)

# A conversation read that a tick overtook is answered but not kept.
def overtaken(argv, timeout=None):
    g._wrote["7"] = float("inf")
    return json.dumps({"data": {"repository": {"pullRequest": {"author": None}}}})
gh.run = overtaken
print("overtaken", g.conversation("7", "h") is not None, "7" in g._conversations)
PYSRC
)
for name in updateIssueComment updatePullRequest updatePullRequestReview updatePullRequestReviewComment; do
    echo "$out" | contains -xF "wrote $name(input ['--input', '-'] True 2 True False" \
        && pass "a tick goes through $name, and the next read is fresh" || fail "$name: $out"
done
echo "$out" | contains -x "cleared True" && pass "a ticked task can be cleared" || fail "clear: $out"
echo "$out" | contains -x "changed None 1" \
    && pass "a text that changed since it was drawn is left alone" || fail "changed: $out"
echo "$out" | contains -x "locked refused: you may not edit it 1" \
    && pass "so is one the viewer may not edit" || fail "locked: $out"
[ "$(echo "$out" | grep -cxE "(elsewhere|foreign) refused: it is not part of #7 1")" = 2 ] \
    && pass "and one of another pull request or repository" || fail "elsewhere: $out"
[ "$(echo "$out" | grep -cxE "(unknown|missing) refused: GitHub's answer holds no such task 1")" = 4 ] \
    && pass "a node or box that is not there is refused before anything is written" || fail "unknown: $out"
echo "$out" | contains -x "down refused: gh is down 2 False" \
    && pass "a failed write says why and drops the cached read, since it may have landed" || fail "down: $out"
echo "$out" | contains -x "overtaken True False" \
    && pass "a read that a tick overtook is not cached" || fail "overtaken: $out"

section "changing a text"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
import types
from pullman import server
from pullman.actions.common import ActionError
from pullman.providers import github as gh
from pullman.providers import issues

def node(kind, **over):
    out = {"__typename": kind, "id": "N1", "url": "https://github.com/o/r/pull/7#c", "body": "old", "bodyHTML": "<p>old</p>",
           "viewerCanUpdate": True, "repository": {"nameWithOwner": "O/r"}, "pullRequest": {"number": 7}}
    if kind == "PullRequest":
        out["number"] = out.pop("pullRequest")["number"]
    return {**out, **over}

# What the page is given of each text.
mine = gh.written(node("IssueComment", viewerCanDelete=True, viewerCanMinimize=True), "")
print("mine", mine["url"], mine["can"], mine["hidden"], mine["body"])
theirs = gh.written(node("IssueComment", viewerCanUpdate=False, isMinimized=True, minimizedReason="OFF_TOPIC",
                         viewerCanUnminimize=True), "")
print("theirs", theirs["can"], theirs["hidden"], "body" in theirs)
print("hidden", gh.written(node("IssueComment", isMinimized=True), "")["hidden"])
def group(content, count, mine=False, who=()):
    return {"content": content, "viewerHasReacted": mine,
            "reactors": {"totalCount": count, "nodes": [{"login": login} for login in who]}}
liked = gh.written(node("IssueComment", viewerCanUpdate=False, viewerCanReact=True,
                        reactionGroups=[group("THUMBS_UP", 2, True), group("LAUGH", 0), group("EYES", 1)]), "")
print("liked", liked["can"], json.dumps(liked["reactions"]))
print("unliked", mine["reactions"], gh.written(node("IssueComment", reactionGroups=None), "")["reactions"])
# An edit's answer is drawn in place of the text, so it must hold them too.
asks = {"opening": gh.OPENING_QUERY, "timeline": gh.TIMELINE_QUERY, "threads": gh.THREADS_QUERY,
        "issue": issues.ISSUE_QUERY, "written": gh.WRITTEN_QUERY, "edits": "".join(gh.REWRITE_MUTATIONS.values())}
print("reaction fields", *(f"{name}={q.count('reactionGroups')}" for name, q in asks.items()))
print("fields", all(f in q for q in (gh.THREADS_QUERY, gh.TIMELINE_QUERY) for f in ("isMinimized", "viewerCanDelete", "url")))

HELD, sent, FAIL = None, [], ""
def fake(argv, timeout=None, stdin=None):
    ask = json.loads(stdin)
    sent.append(ask)
    if "mutation" not in ask["query"]:
        return json.dumps({"data": {"node": HELD}})
    if FAIL:
        raise RuntimeError(FAIL)
    if "content" in ask["variables"]:
        named = ["ana", "dev"] if "login" in ask["query"] else []
        return json.dumps({"data": {"done": {"reactionGroups": [group(ask["variables"]["content"], 3, True, named)]}}})
    body = ask["variables"].get("body", "")
    return json.dumps({"data": {"done": {"node": {"id": "N1", "url": "u", "body": body, "bodyHTML": f"<p>{body}</p>", "viewerCanUpdate": True}}}})
gh.run = fake
g = gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r"))
digest = gh.written(node("IssueComment"), "")["digest"]

def change(act, number="7", at=digest, body="", reason=""):
    sent.clear()
    g._conversations["7"] = ("h", 0.0, {})
    try:
        got = g.set_text(number, "N1", act, at, body, reason)
    except RuntimeError as exc:
        return f"refused: {exc}", len(sent)
    return got, [a["query"].split("(input")[0].split()[-1] for a in sent[1:]], sent[-1]["variables"], "7" in g._conversations

for kind in ("IssueComment", "PullRequestReview", "PullRequestReviewComment"):
    HELD = node(kind)
    print("delete", kind, *change("delete"))
    print("hide", kind, *change("hide", reason="SPAM"))
    print("unhide", kind, *change("unhide"))
HELD = node("IssueComment")
got, names, variables, cached = change("edit", body="new")
print("edit", got["html"], got["body"], got["can"], names, variables, cached)
print("edit changed", change("edit", at="0" * 16, body="new"))
HELD = node("IssueComment")
def edited(argv, timeout=None, stdin=None):
    ask = json.loads(stdin)
    if "ids" in ask["variables"]:
        return json.dumps({"data": {"nodes": [{"id": "N1", "reactionGroups": [group("EYES", 1, False, ["ana"])]}]}})
    text = {**HELD, "reactionGroups": [group("EYES", 1)]}
    return json.dumps({"data": {"done": {"node": text}} if "mutation" in ask["query"] else {"node": text}})
gh.run = edited
print("edit reacted", g.set_text("7", "N1", "edit", digest, "new", "")["reactions"][0]["who"])
gh.run = fake
HELD = node("PullRequest")
print("edit description", change("edit", body="new")[1])
print("delete description", *change("delete"))
print("hide description", *change("hide", reason="SPAM"))
for kind in ("PullRequest", "IssueComment", "PullRequestReview", "PullRequestReviewComment"):
    HELD = node(kind, viewerCanReact=True)
    for act in ("react", "unreact"):
        # A digest only guards an edit, so one that changed meanwhile can still be reacted to.
        print(act, kind, *change(act, at="0" * 16, reason="EYES"))
HELD = node("IssueComment", viewerCanReact=False)
print("locked", *change("react", reason="EYES"))
HELD = node("IssueComment", pullRequest={"number": 8})
print("elsewhere", *change("delete"))
HELD = None
print("unknown", *change("hide", reason="SPAM"))
HELD = node("IssueComment")
FAIL = "gh is down"
print("down", *change("delete"))
FAIL = ""

# Who reacted is asked for apart, and only for the texts someone reacted to.
def reacted(kind, id, *groups, **more):
    return {"__typename": kind, "id": id, "reactionGroups": list(groups), **more}
def read(count=0, broken=False):
    """Reads a conversation with a reaction on each kind of text and on `count` more comments."""
    asked = []
    pull = {"author": {"login": "dev"}, **reacted("PullRequest", "PR", group("HEART", 1)),
            "timelineItems": {"nodes": [
                reacted("IssueComment", "C", group("EYES", 12), group("LAUGH", 0)), reacted("IssueComment", "PLAIN"),
                reacted("PullRequestReview", "R", group("ROCKET", 1)), {"__typename": "ClosedEvent"},
                *(reacted("IssueComment", f"M{n}", group("EYES", 1)) for n in range(count))]},
            "reviewThreads": {"nodes": [{"id": "T", "comments": {"nodes": [reacted("PullRequestReviewComment", "L", group("EYES", 1))]}}]}}
    def answer(argv, timeout=None, stdin=None):
        if stdin is None:
            return json.dumps({"data": {"repository": {"pullRequest": pull}}})
        ids = json.loads(stdin)["variables"]["ids"]
        asked.append(ids)
        if broken:
            raise RuntimeError("gh is down")
        # A text deleted meanwhile comes back as nothing.
        return json.dumps({"data": {"nodes": [None if i == "R" else {"id": i, "reactionGroups": [
            group("EYES", 12, False, ["ana"]), {**group("HEART", 1), "reactors": {"totalCount": 1, "nodes": [{"login": None}]}}]} for i in ids]}})
    gh.run = answer
    got = gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r")).conversation("7")
    return got, asked
got, asked = read()
who = {t["id"]: [(r["content"], r["count"], r["who"]) for r in t["reactions"]] for t in gh.conversation_texts(got)}
print("reactors asked", asked)
print("reactors", who["PR"], who["C"] == who["L"] == who["PR"], who["R"], who["PLAIN"])
print("reactors pages", [len(ids) for ids in read(count=150)[1]])
got, asked = read(broken=True)
print("reactors down", len(asked), got["description"]["reactions"])
gh.run = fake

class Texts:
    def __init__(self, answer):
        self.answer, self.asked = answer, []
    def set_text(self, *args):
        self.asked.append(args)
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer

def post(texts, route=server.BoardHandler._pr_text, **over):
    got = []
    board = types.SimpleNamespace(github=texts, issues=texts)
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=board))
    h._json = lambda status, body: got.append((int(status), body))
    try:
        route(h, {"pr": "5", "number": "6", "id": "N1", "act": "hide", "reason": "OUTDATED", "digest": "d", **over})
    except ActionError as exc:
        return exc.status, str(exc)
    return got[0]

texts = Texts({})
print("route ok", post(texts), texts.asked[-1])
print("route edit", post(texts, act="edit", body="new"), texts.asked[-1])
print("route issue", post(texts, server.BoardHandler._issue_text, act="delete"), texts.asked[-1])
print("route react", post(texts, act="react", reason="EYES")[0], texts.asked[-1])
print("route unreact", post(texts, server.BoardHandler._issue_text, act="unreact", reason="HEART")[0], texts.asked[-1])
asked = len(texts.asked)
for bad in ({"act": "react", "reason": "SPAM"}, {"act": "unreact", "reason": None}, {"reason": "EYES"}, {"act": "pin"}, {"id": "N1;rm"}, {"id": ""}, {"reason": "RUDE"}, {"reason": None},
            {"act": "edit", "body": "  "}, {"pr": "x"}):
    print("route bad", post(texts, **bad))
print("route asked", len(texts.asked) == asked)
print("route changed", post(Texts(None), act="edit", body="new"))
print("route down", post(Texts(RuntimeError("no")), act="unhide"))
print("route nogh", post(None)[0])
PYSRC
)
echo "$out" | contains -xF "mine https://github.com/o/r/pull/7#c ['edit', 'delete', 'hide'] None old" \
    && pass "a text comes with its link, what the viewer may do to it, and its markdown when they may edit it" || fail "mine: $out"
echo "$out" | contains -xF "theirs ['hide'] off-topic False" \
    && pass "a hidden text says why, and one the viewer may not edit keeps its markdown back" || fail "theirs: $out"
echo "$out" | contains -xF "hidden hidden" && pass "a hidden text with no reason is still hidden" || fail "hidden: $out"
echo "$out" | contains -xF "liked ['react'] [{\"content\": \"THUMBS_UP\", \"count\": 2, \"mine\": true, \"who\": []}, {\"content\": \"EYES\", \"count\": 1, \"mine\": false, \"who\": []}]" \
    && pass "a text comes with the reactions it has, their counts and the viewer's own" || fail "liked: $out"
echo "$out" | contains -xF "unliked [] []" && pass "and with none when GitHub names none" || fail "unliked: $out"
echo "$out" | contains -xF "reaction fields opening=1 timeline=3 threads=1 issue=2 written=5 edits=5" \
    && pass "every read of a text asks for its reactions, and so does an edit's answer" || fail "reaction fields: $out"
echo "$out" | contains -xF "reactors asked [['PR', 'C', 'R', 'L']]" \
    && pass "who reacted is asked for once, only for the texts with a reaction" || fail "reactors asked: $out"
echo "$out" | contains -xF "reactors [('EYES', 12, ['ana']), ('HEART', 1, ['ghost'])] True [('ROCKET', 1, [])] []" \
    && pass "a description, comment and line comment name who reacted, and a text deleted meanwhile keeps its counts" || fail "reactors: $out"
echo "$out" | contains -xF "reactors pages [100, 54]" \
    && pass "a long conversation asks in pages GitHub takes" || fail "reactors pages: $out"
echo "$out" | contains -xF "reactors down 1 [{'content': 'HEART', 'count': 1, 'mine': False, 'who': []}]" \
    && pass "a conversation is shown without the names when they cannot be read" || fail "reactors down: $out"
echo "$out" | contains -xF "fields True" && pass "both conversation reads ask for them" || fail "fields: $out"
for kind in IssueComment PullRequestReview PullRequestReviewComment; do
    del=$(echo "$out" | grep -E "^delete $kind ")
    case "$kind" in
        IssueComment) want="deleteIssueComment" ;;
        PullRequestReview) want="deletePullRequestReview" ;;
        *) want="deletePullRequestReviewComment" ;;
    esac
    [ "$del" = "delete $kind {} ['$want'] {'id': 'N1'} False" ] \
        && pass "$kind is deleted through $want, and the next read is fresh" || fail "delete $kind: $del"
    echo "$out" | contains -xF "hide $kind {} ['minimizeComment'] {'id': 'N1', 'reason': 'SPAM'} False" \
        && pass "$kind is hidden with its reason" || fail "hide $kind: $out"
    echo "$out" | contains -xF "unhide $kind {} ['unminimizeComment'] {'id': 'N1'} False" \
        && pass "and shown again" || fail "unhide $kind: $out"
done
for kind in PullRequest IssueComment PullRequestReview PullRequestReviewComment; do
    for act in react:addReaction unreact:removeReaction; do
        echo "$out" | contains -xF "${act%:*} $kind {'reactions': [{'content': 'EYES', 'count': 3, 'mine': True, 'who': ['ana', 'dev']}]} ['${act#*:}'] {'id': 'N1', 'content': 'EYES'} False" \
            && pass "$kind takes ${act#*:} and answers with its reactions and who gave them" || fail "${act%:*} $kind: $out"
    done
done
echo "$out" | contains -xF "locked refused: you may not react to it 1" \
    && pass "a text the viewer may not react to is left alone" || fail "locked: $out"
echo "$out" | contains -xF "edit <p>new</p> new ['edit'] ['updateIssueComment'] {'id': 'N1', 'body': 'new'} False" \
    && pass "an edit rewrites the text and answers with it" || fail "edit: $out"
echo "$out" | contains -xF "edit reacted ['ana']" \
    && pass "and still names who reacted to it" || fail "edit reacted: $out"
echo "$out" | contains -xF "edit changed (None, [], {'id': 'N1'}, False)" \
    && pass "a text that changed since it was drawn is not overwritten" || fail "edit changed: $out"
echo "$out" | contains -xF "edit description ['updatePullRequest']" \
    && pass "the description can be edited" || fail "edit description: $out"
echo "$out" | contains -xF "delete description refused: GitHub cannot delete it 1" \
    && pass "but not deleted" || fail "delete description: $out"
echo "$out" | contains -xF "hide description refused: GitHub cannot hide it 1" \
    && pass "nor hidden" || fail "hide description: $out"
echo "$out" | contains -xF "elsewhere refused: it is not part of #7 1" \
    && pass "a text of another pull request is refused before anything is written" || fail "elsewhere: $out"
echo "$out" | contains -xF "unknown refused: GitHub's answer holds no such text 1" \
    && pass "and so is one GitHub does not know" || fail "unknown: $out"
echo "$out" | contains -xF "down refused: gh is down 2" \
    && pass "a failed write says why" || fail "down: $out"
echo "$out" | contains -xF "route ok (200, {'ok': True, 'text': {}}) ('5', 'N1', 'hide', 'd', '', 'OUTDATED')" \
    && pass "the route passes a hide on with its reason" || fail "route ok: $out"
echo "$out" | contains -xF "route edit (200, {'ok': True, 'text': {}}) ('5', 'N1', 'edit', 'd', 'new', '')" \
    && pass "and an edit with its text" || fail "route edit: $out"
echo "$out" | contains -xF "route issue (200, {'ok': True, 'text': {}}) ('6', 'N1', 'delete', 'd', '', '')" \
    && pass "the issue view has its own route, keyed by the issue" || fail "route issue: $out"
echo "$out" | contains -xF "route react 200 ('5', 'N1', 'react', 'd', '', 'EYES')" \
    && echo "$out" | contains -xF "route unreact 200 ('6', 'N1', 'unreact', 'd', '', 'HEART')" \
    && pass "both routes pass a reaction on" || fail "route react: $out"
[ "$(echo "$out" | grep -c "^route bad (400, ")" = 10 ] && echo "$out" | contains -xF "route asked True" \
    && pass "a wrong change, id, reason, empty edit or number is refused before GitHub is asked" || fail "route bad: $out"
echo "$out" | contains -xF "route changed (409, 'the text changed on GitHub since it was drawn, so try again')" \
    && pass "a text that changed meanwhile is a conflict" || fail "route changed: $out"
echo "$out" | contains -xF "route down (502, 'GitHub did not show it: no')" \
    && pass "GitHub refusing says why" || fail "route down: $out"
echo "$out" | contains -xF "route nogh 409" && pass "a board reading no repository changes nothing" || fail "route nogh: $out"

section "the route"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import types
from pullman import server
from pullman.actions.common import ActionError

class Gh:
    def __init__(self, conv):
        self.conv, self.asked = conv, []
    def conversation(self, number, head):
        self.asked.append((number, head))
        return self.conv
    def opening(self, number, held=False):
        self.asked.append(number)
        return self.conv
    def commit_checks(self, number):
        self.asked.append(number)
        return self.conv

def ask(gh, query, route=server.BoardHandler._pr_conversation):
    got = []
    board = types.SimpleNamespace(github=gh, held_detail=lambda n: {"head_sha": "outside"} if n == "8" else None, pull=lambda n: {"head_sha": "h" + n} if n == "5" else None)
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=board))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    try:
        route(h, query)
    except ActionError as exc:
        return ("refused", str(exc))
    return got[0]

gh = Gh({"timeline": []})
print("ok", ask(gh, {"number": ["5"]}), gh.asked)
print("unknown", ask(gh, {"number": ["6"]})[0], gh.asked[-1])
print("bad", ask(gh, {"number": ["5;rm"]}), len(gh.asked))
print("outside", ask(gh, {"number": ["8"]})[0], gh.asked[-1])
print("nogh", ask(None, {"number": ["5"]})[0])
print("down", ask(Gh(None), {"number": ["5"]}))
opening = server.BoardHandler._pr_opening
gh = Gh({"author": "dev"})
print("opening", ask(gh, {"number": ["5"]}, opening), ask(gh, {"number": ["5;rm"]}, opening)[0], gh.asked,
      ask(Gh(None), {"number": ["5"]}, opening)[0], ask(None, {"number": ["5"]}, opening)[0])
checks = server.BoardHandler._pr_commit_checks
gh = Gh({"abc": None})
print("commit checks", ask(gh, {"number": ["5"]}, checks), ask(gh, {"number": ["5;rm"]}, checks)[0], gh.asked,
      ask(Gh(None), {"number": ["5"]}, checks)[0], ask(None, {"number": ["5"]}, checks)[0])

class Tasks:
    def __init__(self, answer):
        self.answer, self.asked = answer, []
    def set_task(self, *args):
        self.asked.append(args)
        if isinstance(self.answer, Exception):
            raise self.answer
        return self.answer

def post(gh, **over):
    got = []
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=types.SimpleNamespace(github=gh)))
    h._json = lambda status, body: got.append((int(status), body))
    try:
        server.BoardHandler._pr_task(h, {"pr": "5", "id": "N1", "index": 0, "checked": True, "digest": "d", **over})
    except ActionError as exc:
        return exc.status, str(exc)
    return got[0]

tasks = Tasks({"id": "N1"})
print("task ok", post(tasks), tasks.asked)
print("task bad", [post(tasks, **bad)[0] for bad in (
    {"pr": "x"}, {"index": -1}, {"index": True}, {"index": "0"}, {"index": None}, {"checked": "yes"}, {"checked": None})], len(tasks.asked))
print("task changed", post(Tasks(None)))
print("task down", post(Tasks(RuntimeError("gh is down"))))
print("task nogh", post(None)[0])
PYSRC
)
echo "$out" | contains -xF "ok (200, {'ok': True, 'timeline': []}) [('5', 'h5')]" \
    && pass "the conversation is answered, read at the board's head for that pull request" || fail "ok: $out"
echo "$out" | contains -xF "outside 200 ('8', 'outside')" \
    && pass "the conversation follows an unlisted PR's pushed head" || fail "outside: $out"
echo "$out" | contains -xF "unknown 200 ('6', '')" \
    && pass "a pull request outside the board's read is asked with no head" || fail "unknown: $out"
echo "$out" | contains -xF "bad ('refused', 'pr must be a pull request number') 2" \
    && pass "anything but a number is refused before GitHub is asked" || fail "bad: $out"
echo "$out" | contains -x "nogh 409" \
    && pass "a board reading no repository says so" || fail "no provider: $out"
echo "$out" | contains -xF "down (502, 'GitHub did not answer')" \
    && pass "GitHub not answering is an error the page shows" || fail "down: $out"
echo "$out" | contains -xF "opening (200, {'ok': True, 'author': 'dev'}) refused ['5'] 502 502" \
    && pass "the opening has its own route, with the same checks" || fail "opening: $out"
echo "$out" | contains -xF "commit checks (200, {'ok': True, 'checks': {'abc': None}}) refused ['5'] 502 502" \
    && pass "so do the checks of the commits" || fail "commit checks: $out"

echo "$out" | contains -xF "task ok (200, {'ok': True, 'text': {'id': 'N1'}}) [('5', 'N1', 0, True, 'd')]" \
    && pass "a tick is passed on and answers with the text as rewritten" || fail "task: $out"
echo "$out" | contains -xF "task bad [400, 400, 400, 400, 400, 400, 400] 1" \
    && pass "a tick without a real index and state is refused before GitHub is asked" || fail "task bad: $out"
echo "$out" | contains -xF "task changed (409, 'the text changed on GitHub since it was drawn, so try again')" \
    && pass "a text that changed meanwhile is a conflict" || fail "task changed: $out"
echo "$out" | contains -xF "task down (502, 'GitHub did not change the task: gh is down')" \
    && pass "and GitHub refusing says why" || fail "task down: $out"
echo "$out" | contains -xF "task nogh 409" \
    && pass "a board reading no repository ticks nothing" || fail "task nogh: $out"

section "the page"

grep -qE '^\.pvtlnote \{ position: relative; background: var\(--bg\);' "$PAGE_SRC" \
    && pass "the note on a timeline being read covers the rail behind it" \
    || fail "the rail runs through the note on a timeline being read"

expect() {
    if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

# A read left pending would hold `busy` and block every later one.
grep -q 'await fetchWithin(`${API}pr-conversation?' "$PAGE_SRC" &&
    ! grep -q 'await fetch(`${API}pr-conversation?' "$PAGE_SRC" \
    && pass "the conversation read gives up after a bound, so a later one goes out" \
    || fail "the conversation read can wait forever on a request the web view never settles"

if have node "the Conversation tab cannot be drawn"; then
    draw_conversation() {
        page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = FIXTURE_STATE = makeFixture(false);
PRVIEW = 412;
renderPRView();
(async () => {
  await new Promise(r => setTimeout(r, 0));
  console.log("count before the tab", el("pv-count-conversation").textContent);
  showPRTab("conversation");
  await new Promise(r => setTimeout(r, 0));
  const tl = el("pv-timeline").innerHTML;
  const count = (re) => (tl.match(re) || []).length;
  console.log("entries", count(/class="pvev commit"/g), count(/class="pvthread/g), count(/ commented /g),
    count(/ left a review /g), count(/requested a review from/g), count(/force-pushed the branch/g),
    count(/closed this/g), count(/reopened this/g), count(/as draft/g), count(/ready for review/g), count(/approved these changes/g));
  console.log("icons", count(/<svg/g) > 0, count(/undefined/g));
  console.log("threads", count(/class="pvthread folded"/g), count(/>Resolved</g), count(/>Outdated</g), count(/class="pvexcerpt"/g));
  console.log("bots", count(/class="pvav bot"/g) > 0, count(/class="pvbot">bot</g) > 0);
  console.log("desc", /dev<\/b> opened this pull request/.test(el("pv-desc-h").innerHTML), el("pv-desc-av").innerHTML, /Pages the search endpoint/.test(el("pv-desc-body").innerHTML));
  const side = el("pv-reviewers").innerHTML;
  console.log("reviewers", (side.match(/class="nm">[^<]+/g) || []).map(s => s.slice(11)).join(","), /title="Approved"/.test(side), /title="Awaiting review"/.test(side));
  console.log("count", el("pv-count-conversation").textContent);
  el("pv-conv").onclick({ target: { closest: () => ({ dataset: { pvFold: "T1" } }) } });
  console.log("unfolded", (el("pv-timeline").innerHTML.match(/class="pvthread folded"/g) || []).length, /Hide conversation/.test(el("pv-timeline").innerHTML));
  console.log("merged", /merged commit .*c0ffee1/.test(pvTimelineItem({ kind: "merged", author: "dev", commit: "c0ffee1abc", at: 1 }, null)));
  // Each avatar's place and size, against the names on the line and card.
  const faces = html => [...html.matchAll(/class="(pv(?:ev|it|ev-t))">(?=<span class="pvav( xs)?)/g)].map(([, at, xs]) => at + (xs || "")).join(" ")
    + ` ${(html.match(/<b>ann<\/b>/g) || []).length}`;
  const ann = { author: "ann", bot: false, at: 1 };
  console.log("event faces", [...["merged", "closed", "reopened", "ready", "draft", "force_pushed", "review_requested"].map(kind => pvTimelineItem({ ...ann, kind }, null)),
    issueTimelineItem({ ...ann, kind: "renamed", before: "a", after: "b" })].map(faces).join(", "));
  console.log("review faces", ["", "said"].map(body => faces(pvTimelineItem({ ...ann, kind: "review", id: "R", state: "APPROVED", body }, null))).join(", "));
  const linked = { url: "https://github.com/o/r/pull/7" };
  const hrefs = (e) => (pvTimelineItem(e, linked).match(/href="[^"]+"/g) || []).join(" ");
  console.log("merge link", hrefs({ kind: "merged", author: "dev", commit: "m1", at: 1 }));
  console.log("push links", hrefs({ kind: "force_pushed", author: "dev", before: "b0", after: "a1", at: 1 }));
  const before = PR_CONV.get("412");
  renderPRView();
  console.log("no re-read", PR_CONV.get("412") === before);
  before.at -= PR_CONV_EVERY_MS;
  renderPRView();
  console.log("re-read after a while", PR_CONV.get("412") !== before);
  const due = (over, hidden = false) => {
    const entry = { head: before.head, at: Date.now() - PR_CONV_EVERY_MS, busy: false, data: before.data, error: null, ...over };
    PR_CONV.set("412", entry);
    document.hidden = hidden;
    renderPRView();
    document.hidden = false;
    return PR_CONV.get("412") !== entry;
  };
  console.log("due", due({}), due({}, true), due({ error: "no" }), due({ error: "no", at: Date.now() - PR_CONV_RETRY_MS }));
  PR_CONV.set("412", { head: before.head, at: Date.now(), busy: false, data: before.data,
    error: "The reviews and timeline could not be read: GitHub did not answer." });
  drawConversation("412");
  console.log("error", /could not be read: GitHub did not answer/.test(el("pv-timeline").innerHTML), /class="pvthread/.test(el("pv-timeline").innerHTML));
  for (const description of [{ body: "", html: "" }, undefined]) {
    PR_CONV.set("412", { head: before.head, at: Date.now(), busy: false, data: { ...before.data, description }, error: null });
    drawConversation("412");
    console.log("description", description ? "empty" : "not sent", el("pv-desc-body").innerHTML.replace(/<[^>]+>/g, ""));
  }
  PR_AVATARS.set("bot[bot]", "https://avatars.githubusercontent.com/in/1");
  console.log("avatar", pvAvatar("bot", true), pvAvatar("bot", false).includes("<img"));
  console.log("bodies", pvBody({ id: "C9", html: "<p>as rendered</p>", body: "no" }), pvBody({ body: "**md**" }));
  const one = { number: "398", url: "https://github.com/mintkite/rocket/issues/398", title: "Search" };
  for (const issues of [[one], [one, { number: "", url: "", title: "" }], [], null]) {
    PR_CONV.set("412", { head: before.head, at: Date.now(), busy: false, data: { ...before.data, issues }, error: null });
    drawConversation("412");
    console.log("issues", issues && issues.length, el("pv-issues").innerHTML.replace(/<[^>]+>/g, "").trim(), /class="pvthread/.test(el("pv-timeline").innerHTML));
  }
  const gh = STATE.panels.github, pulls = STATE.pulls;
  const labels = (over, list) => {
    STATE.panels.github = { ...gh, ...over };
    STATE.pulls = list;
    renderPRView();
    return el("pv-labels").innerHTML.replace(/<[^>]+>/g, "");
  };
  const commits = [];
  Object.defineProperty(el("pv-commits"), "innerHTML", { get: () => commits.at(-1) || "", set: html => commits.push(html) });
  resetCommits();
  PR_TAB = "commits";
  el("pv-conv").innerHTML = "a comment being typed";
  const unread = { ts: null, error: null, data: { ...gh.data, loading: true } };
  console.log("labels", [labels(unread, []), labels({ ...unread, error: "gh is down" }, []),
    labels({}, pulls.map(p => ({ ...p, labels: ["perf"] })))].join(" | "));
  console.log("pane kept", el("pv-conv").innerHTML === "a comment being typed");
  console.log("commits", commits.slice(0, 3).map(html => /class="ghwait"/.test(html) ? "wait" : html.includes(NO_PULL) ? "none" : "list").join(" "));
})();
JS
    }
    OUT=$(draw_conversation)
    expect "count before the tab 10" "the Conversation pill counts comments, review bodies and thread comments as soon as the view opens"
    expect "icons true 0" "and each has its icon"
    expect "entries 2 3 3 2 2 1 1 1 1 1 1" "the timeline draws commits, threads, comments, reviews, requests, a force push and each event"
    expect "threads 1 1 1 2" "a resolved thread is folded, an outdated one says so, and each open thread shows its lines"
    expect "bots true true" "a bot gets a square avatar and a bot tag"
    expect "event faces $(printf 'pvev-t xs 1, %.0s' 1 2 3 4 5 6 7)pvev-t xs 1" "each one-line event has the avatar of who did it before the name"
    expect "review faces pvev 1, pvev 2" "a review has it beside its line, and the card under it does not repeat it"
    expect "desc true D true" "the description stays the first card, opened by its author"
    expect "reviewers alice,kestrel-review,carol true true" "the side column lists who reviewed and who is asked, with where each stands"
    expect "count 10" "and the pill still counts them once the tab is open"
    expect "unfolded 0 true" "Show conversation unfolds a resolved thread"
    expect "merged true" "a merge reads as merged with its commit"
    expect 'merge link href="https://github.com/o/r/commit/m1"' "a merge links to the repository's page for its commit"
    expect 'push links href="https://github.com/o/r/commit/b0" href="https://github.com/o/r/commit/a1"' "a force push links both heads there too"
    expect "no re-read true" "a poll with the same head and a fresh read reads nothing"
    expect "re-read after a while true" "a poll on the open tab reads again once the last read is a few seconds old"
    expect "due true false false true" "but not in a hidden window, and a failed read waits longer"
    expect "error true true" "a failed read says so in the pane and keeps what was drawn"
    expect "description empty This pull request has no description." "a pull request without a description says so"
    expect "description not sent The running board is older than this page and sent no description. Restart the board to read it." \
        "a board too old to send the description is not read as a pull request without one"
    expect 'avatar <span class="pvav bot" title="bot">B<img src="https://avatars.githubusercontent.com/in/1" alt=""></span> false' \
        "an avatar lies over the initial, and a person does not get the bot's of the same name"
    expect 'bodies <div class="md gh" data-body="C9"><p>as rendered</p></div> <div class="md gh"><p><strong>md</strong></p></div>' \
        "a text is drawn as GitHub rendered it, and from markdown only without that"
    expect "issues 1 rocket#398 SearchCloses when this merges. true" "the linked issues show with their titles"
    expect "issues 2 rocket#398 SearchOne issue could not be read.Closes when this merges. true" "one that could not be read is said beside the others"
    expect "issues 0 No linked issues. true" "a pull request without any says so"
    expect "issues null The linked issues could not be read. true" "and failing to read them is not the same, with the timeline still drawn"
    expect "labels Reading | This pull request is not in the board's current read. | perf" "the labels stop waiting once the board's read fails, and fill in when a later one succeeds"
    expect "pane kept true" "filling them in leaves a comment being typed alone"
    expect "commits wait none wait" "the Commits tab waits again once a later read brings the pull request"

    fold_rounds() {
        page_js - --search '?fixture=1' 2>&1 <<'JS'
let at = 0;
const bot = { author: "rev", bot: true }, ann = { author: "ann", bot: false };
const review = (id, over = {}) => ({ kind: "review", id, ...bot, state: "COMMENTED", html: `<p>says ${id}</p>`, at: ++at, ...over });
const thread = (id, of, resolved, over = {}) => ({ kind: "thread", id, review: of, path: "src/a.rs", line: 1, resolved, outdated: false, at: ++at,
  comments: [{ ...bot, at, html: `<p>⚠️ <strong>Warning</strong> · Testing</p><p><strong>title ${id}</strong></p>` }], ...over });
const commit = sha => ({ kind: "commit", sha, subject: sha, author: "dev", at: ++at });
const said = (who, text) => ({ kind: "comment", id: text, ...who, html: `<p>${text}</p>`, at: ++at });
const push = () => ({ kind: "force_pushed", author: "dev", before: "b", after: "a", at: ++at });
const shape = list => convRounds(list).map(p => (p.round ? `[${p.round.items.map(e => e.id || e.sha || e.kind).join(" ")}]` : p.entry.id || p.entry.sha || p.entry.kind)).join(" ");
console.log("rounds", shape([commit("c1"), said(bot, "status"), review("A"), thread("t1", "A"), said(bot, "done"), said(ann, "hi"),
  push(), commit("c2"), review("B"), thread("t2", "B"), review("C", { author: "other" })]));
console.log("wordless", shape([review("A"), thread("t1", "A"), review("A2", { html: "", state: "APPROVED" }), thread("t2", "A2"),
  review("O", { html: "", state: "APPROVED", author: "other" })]));
console.log("alone", shape([review("A"), thread("gone", "X"), thread("t3", "P", false, { comments: [ann] }), said(bot, "late"), { kind: "merged", at: 1 }, said(bot, "after")]));
console.log("tail", shape([review("A"), said(bot, "late"), commit("c1"), said(bot, "ci"), commit("c2")]));
console.log("no bot", shape([commit("c1"), review("A", ann), thread("t1", "A"), review("B", { ...ann, html: "" }), push()]));
console.log("replies", [[review("A"), thread("t1", "A"), review("P", { ...ann, html: "" }), review("R", { html: "" })],
  [review("A"), thread("t1", "A"), review("R", { html: "", author: "other" }), thread("t2", "A")],
  [review("A"), commit("c1"), review("R", { html: "" }), review("B")]].map(shape).join(" | "));
const verdict = list => (roundLine(convRounds(list)[0].round, false).match(/class="pvdot[^"]*" title="([^"]*)".*class="said">([^<]*)</) || []).slice(1).join(": ");
const asked = review("A", { state: "CHANGES_REQUESTED" });
console.log("verdict", [[asked, review("A2", { html: "" }), thread("t1", "A2")], [asked, review("A2", { html: "", state: "APPROVED" })], [review("A")]].map(verdict).join(", "));

const first = html => JSON.stringify(plainLines({ html })[0] || null);
console.log("line fold", first("<details><summary>a</summary><details><p>b</p></details><p>c</p></details><h3>head</h3><p>d <code>e</code>.</p>"));
console.log("line skips", first('<p><img src="x"></p><ul><li class="gh-task-list-item"><input> tick</li><li>point</li></ul>'));
console.log("line escaped", first("<p>✅ <strong>it&#x27;s</strong> &lt;b&gt;</p>"), first(""));
console.log("title", ...["<p><em>Minor</em> | quick</p><p><b>Bold one</b></p>", "<p>Only text</p>", "<p><b>Lead</b></p><p>more</p>", ""]
  .map(html => JSON.stringify(threadSays({ comments: [{ html }] }))));

renderPRTabs = renderPRFiles = () => {};
frontView = () => "prview";
el("askdim").hidden = el("pairdim").hidden = true;
PRVIEW = "7"; PR_TAB = "conversation"; el("pv-conv").dataset.conv = "7";
const old = [review("A", { state: "DISMISSED", was: "CHANGES_REQUESTED" }),
  thread("open", "A", false), thread("done", "A", true)];
old[2].comments.push({ ...ann, at, html: "<p>fixed</p>" });
const list = [...old, said(ann, "a person"), commit("c9"), review("B"), thread("late", "B", false)];
const draw = timeline => {
  PR_CONV.set("7", { data: { author: "dev", description: { html: "" }, timeline } });
  drawConversation("7");
  return el("pv-timeline").innerHTML;
};
// Each line with whether it is unfolded, and each thread drawn in full.
const state = html => [...html.matchAll(/class="pvfoldline[^"]*" data-pv-fold="([^"]+)" aria-expanded="(\w+)"|data-thread="([^"]+)"/g)]
  .map(m => (m[3] ? `#${m[3]}` : m[1] + (m[2] === "true" ? "+" : "-"))).join(" ");
const press = id => reviewClick({ target: { closest: sel => (sel === "[data-pv-fold]" ? { dataset: { pvFold: id } } : null) } });
let html = draw(list);
console.log("drawn", state(html), /a person/.test(html), />c9</.test(html));
console.log("facts", (html.match(/class="facts">([^]*?)<\/span>/) || [])[1].replace(/<[^>]+>/g, ""), /pvdot bad past" title="Changes requested, since dismissed"/.test(html));
press("A"); press("B"); press("open");
console.log("pressed", state(draw(list)));
const moved = [commit("c0"), ...list, review("N")];
console.log("newer round", state(draw(moved)));
press("A");
PR_CONV_OPEN.delete("open");
reviewClick({ target: { closest: sel => (sel === "[data-pvr]" ? { dataset: { pvr: "reply", id: "done" } } : null) } });
const replyBox = () => el("pv-timeline").innerHTML.includes('data-pvr-draft="reply:done"');
console.log("replying", state(draw(moved)), replyBox());
press("done");
console.log("reply folded", state(draw(moved)), replyBox());
REVIEW_REPLYING.clear();

const key = (k, over = {}) => threadKey({ key: k, target: null, ...over });
const bar = () => `${PR_THREAD_AT} "${el("pv-step-n").textContent}"`;
draw(list);
console.log("bar", el("pv-step").hidden, bar());
console.log("steps", ["n", "n", "n", "p"].map(k => key(k) && bar()).join(", "));
console.log("unfolds", PR_CONV_OPEN.has("open"));
PR_THREAD_AT = null;
key("p");
console.log("back first", bar());
PR_THREAD_AT = "open";
draw([review("Z"), thread("zero", "Z", false), ...list.map(e => (e.id === "open" ? { ...e, resolved: true } : e))]);
key("n");
console.log("after resolving", bar());
PR_THREAD_AT = null;
const ignored = [key("n", { metaKey: true }), key("n", { target: { tagName: "TEXTAREA" } }), key("x")];
PR_TAB = "files"; ignored.push(key("n")); PR_TAB = "conversation";
frontView = () => "palette"; ignored.push(key("n")); frontView = () => "prview";
el("askdim").hidden = false; ignored.push(key("n")); el("askdim").hidden = true;
console.log("ignored", ignored.join(), PR_THREAD_AT);
draw([said(ann, "only")]);
console.log("none open", el("pv-step").hidden, key("n"), PR_THREAD_AT);

(async () => {
  const answered = [...list, thread("typing", "B", false)];
  draw(answered);
  PR_CONV_OPEN.delete("open");
  key("n");
  for (const id of ["late", "typing"]) REVIEW_ACTIONS.reply({ dataset: { id } }, "7");
  keepReviewDraft("reply:late", "thanks");
  await postReply("7", "late");
  const unfolded = () => ["open", "late", "typing"].filter(id => PR_CONV_OPEN.has(id)).join();
  const before = unfolded();
  FIXTURE_STATE = { pr_conversation: { 7: { ...PR_CONV.get("7").data,
    timeline: answered.map(e => (e.kind === "thread" ? { ...e, resolved: true } : e)) } } };
  await refreshConversation("7", null, true);
  console.log("resolved on GitHub", before, "then", unfolded());
})();
JS
    }
    follow_thread_links() {
        page_js - 2>&1 <<'JS'
// Stands in for the drawn threads, which the stand-in DOM does not parse.
let log = [], asked = [];
document.querySelectorAll = sel => (sel !== "#pv-timeline [data-thread]" ? []
  : [...el("pv-timeline").innerHTML.matchAll(/data-thread="([^"]+)"/g)].map(([, id]) => ({ dataset: { thread: id },
    classList: { add: c => log.push(`${c} ${id}`) }, scrollIntoView: () => log.push(`scroll ${id}`) })));
fetchWithin = url => new Promise(land => asked.push({ opening: url.includes("opening"), land }));
renderPRTabs = renderPRFiles = () => {};
showPRTab = tab => { PR_TAB = tab; };
frontView = () => "prview";
toast = (text, act, bad, label) => log.push(`toast ${label}`);
const turn = () => new Promise(r => setTimeout(r, 0));
const answer = async (body, ok = true) => {
  asked.splice(asked.findIndex(a => !a.opening), 1)[0].land({ ok, status: ok ? 200 : 502, json: async () => body });
  await turn();
};
const waiting = () => asked.filter(a => !a.opening).length;
const said = (what) => { console.log(what, log.join(", ") || "nothing"); log = []; };
const bot = { author: "rev", bot: true };
const url = n => `https://github.com/o/r/pull/7#discussion_r${n}`;
const thread = (id, review, comments, over = {}) => ({ kind: "thread", id, review, path: "a.rs", line: 1, resolved: true, outdated: true, at: 2,
  comments: comments.map(n => ({ ...bot, id: `c${n}`, at: 2, html: `<p>words ${n}</p>`, url: url(n) })), ...over });
const hidden = thread("hid", "A", [4]);
hidden.comments[0].hidden = "resolved";
const conv = { author: "dev", description: { html: "" }, timeline: [
  { kind: "review", id: "A", ...bot, state: "COMMENTED", html: "<p>first</p>", at: 1 }, thread("done", "A", [1, 12]), hidden,
  { kind: "comment", id: "C", author: "ann", at: 3, html: "<p>hi</p>" }, thread("alone", "gone", [3]),
  { kind: "review", id: "B", ...bot, state: "APPROVED", html: "<p>second</p>", at: 4 }, thread("open", "B", [5], { resolved: false })] };
const start = data => {
  asked = []; log = [];
  PR_CONV.clear(); PR_CONV_OPEN.clear(); PR_ROUND_LAST.clear();
  PR_THREAD_AT = PR_THREAD_LINK = null;
  PRVIEW = "7"; PR_TAB = "session"; el("pv-conv").dataset.conv = "7";
  if (data) PR_CONV.set("7", { head: "", at: Date.now(), data });
  else refreshConversation("7", null);
};
(async () => {
  start(conv);
  openThreadLink("7", url(1));
  console.log("tab", PR_TAB, "round", PR_CONV_OPEN.has("A"));
  said("resolved");
  drawConversation("7");
  said("redrawn");
  PR_CONV_OPEN.delete("done");
  drawConversation("7");
  said("folded again");
  stepThread(1);
  said("next from there");
  start(conv);
  openThreadLink("7", url(12));
  said("reply");
  openThreadLink("7", url(3));
  said("no round");
  openThreadLink("7", url(4));
  said("hidden");
  console.log("hidden text", el("pv-timeline").innerHTML.includes("words 4"));

  start();
  openThreadLink("7", url(1));
  asked.find(a => a.opening).land({ ok: true, json: async () => ({ ...conv, timeline: undefined }) });
  await turn();
  said("reading");
  await answer(conv);
  said("read");
  refreshConversation("7", null, true);
  await answer({ ...conv, reviewers: [{ author: "ann", state: "APPROVED" }] });
  said("later read");

  start({ ...conv, timeline: [] });
  openThreadLink("7", url(1));
  said("not held");
  await answer(conv);
  said("new thread");

  for (const [name, ok] of [["missing", true], ["failed", false]]) {
    start(conv);
    openThreadLink("7", url(99));
    await answer(ok ? conv : { error: "no" }, ok);
    console.log(name, "reads left", waiting(), log.join(", "));
  }

  for (const [name, leave] of [["other tab", () => { PR_TAB = "files"; }], ["other pull request", () => { PRVIEW = "8"; }],
    ["settings", () => { frontView = () => "settings"; }]]) {
    start();
    openThreadLink("7", url(1));
    leave();
    await answer(conv);
    console.log(name, log.filter(l => /scroll|toast/.test(l)).length, PR_THREAD_LINK);
  }
})();
JS
    }
    OUT=$(follow_thread_links)
    expect "tab conversation round true" "a link to a thread opens Conversation and unfolds its round"
    expect "resolved at done, scroll done" "a resolved thread is unfolded, marked and scrolled to"
    expect "redrawn at done" "a redraw keeps the mark and does not scroll again"
    expect "folded again nothing" "folding the thread drops the mark"
    expect "next from there at open, scroll open" "n goes on from the linked thread"
    expect "reply at done, scroll done" "a link to a reply finds its thread"
    expect "no round at alone, scroll alone" "a thread outside any round is found too"
    expect "hidden at hid, scroll hid" "so is one whose comment is hidden"
    expect "hidden text true" "and the hidden comment is shown"
    expect "reading nothing" "a conversation still being read keeps the link waiting"
    expect "read at done, scroll done" "and the read shows the thread"
    expect "later read at done" "a later read does not scroll again"
    expect "not held nothing" "a thread newer than the last read is read for"
    expect "new thread at done, scroll done" "and then shown"
    expect "missing reads left 0 toast Open on GitHub" "a thread no read brings is asked for once, then offered on GitHub"
    expect "failed reads left 0 toast Open on GitHub" "so is one whose read failed"
    for away in "other tab" "other pull request" "settings"; do
        expect "$away 0 null" "a reader who left for the $away is not brought back"
    done
    OUT=$(fold_rounds)
    expect "rounds [c1 status A t1 done] hi [force_pushed c2 B t2] [C]" "a round is a bot's review with its threads and what led to it, and a person's words end it"
    expect "wordless [A t1 A2 t2] [O]" "a bot's review without words joins its round before, never another bot's"
    expect "replies [A t1] P R | [A t1 R t2] | [A] [c1 R B]" "a bot's reply in a thread starts no round, and stays in order"
    expect "verdict Changes requested: says A, Approved: Approved, Commented: says A" "a round's verdict stands over a later comment, and a later verdict over it, each with its own words"
    expect "alone [A] gone t3 late merged after" "a thread of no drawn review, a person's thread and a merge stand alone"
    expect "tail [A late] c1 ci c2" "a bot's comment right after a round joins it, and what no review followed is drawn as it is"
    expect "no bot c1 A t1 B force_pushed" "a timeline no bot reviewed has no round"
    expect 'line fold {"text":"d e.","bold":false}' "a line skips folds, nested ones too, and headings"
    expect 'line skips {"text":"point","bold":false}' "and an image and a task box"
    expect "line escaped {\"text\":\"it's <b>\",\"bold\":false} null" "it is plain text, without the emoji in front"
    expect 'title {"kind":"Minor","text":"Bold one"} {"kind":"","text":"Only text"} {"kind":"","text":"Lead"} {"kind":"","text":"Comment"}' \
        "a thread reads as its bold title, with the word above it, or as its first line"
    expect "drawn A- open- B+ #late true true" "an earlier round is one line with its open thread under it, and the newest round and a person's words are in full"
    expect "facts 2 threads, 1 open · 1 reply true" "the line counts threads, open ones and people's replies, and keeps the verdict of a dismissed review"
    expect "pressed A+ #open #done B- late-" "a press unfolds a round and folds the newest"
    expect "newer round A+ #open #done B- late- N+" "folds hold when entries move, and only a newer round opens by itself"
    expect "replying A- open- done+ #done B- late- N+ true" "a resolved thread being replied to stays in sight with its reply box under its folded round"
    expect "reply folded A- open- done- B- late- N+ false" "and its line still folds"
    expect 'bar false null "2"' "the bar counts the open threads"
    expect 'steps open "1 of 2", late "2 of 2", open "1 of 2", late "2 of 2"' "n and p step through them, round the ends"
    expect "unfolds true" "and unfold the thread they land on"
    expect 'back first late "2 of 2"' "p starts at the last one"
    expect 'after resolving late "2 of 2"' "a step after resolving goes on from that thread's place"
    expect "ignored false,false,false,false,false,false null" "a key with a modifier, in a text box, on another tab or under a dialog is not one"
    expect "none open true true null" "without an open thread there is no bar and nowhere to step"
    expect "resolved on GitHub open,late,typing then typing" "a thread stepped or replied to folds once a read finds it resolved, unless a reply to it is being written"

    # The stand-in DOM parses no HTML, so the texts, folds and boxes are stand-ins too.
    tick_tasks() {
        page_js - 2>&1 <<'JS'
const boxes = [0, 1].map(i => ({ dataset: { ghtask: String(i) }, checked: false, disabled: false }));
const fold = { open: false };
const text = { dataset: { body: "C1" }, querySelectorAll: sel => (sel === "details" ? [fold] : boxes) };
boxes.forEach(b => { b.closest = () => text; });
const state = () => boxes.map(b => (b.checked ? "x" : "_") + (b.disabled ? "held" : "")).join(" ");
el("pv-timeline").querySelectorAll = () => [text];
// Writing the HTML builds the boxes and the fold anew, as a browser does.
let draws = 0, html = "";
Object.defineProperty(el("pv-timeline"), "innerHTML", { get: () => html, set(v) {
  html = v; draws++;
  fold.open = false;
  boxes.forEach((b, i) => { b.checked = v.includes(`tick${i}`); b.disabled = false; });
} });
const conv = (ticks, digest, jwt = "a") => ({ author: "dev", avatars: { dev: "https://avatars.githubusercontent.com/" + jwt.length },
  timeline: [{ kind: "comment", id: "C1", author: "ci", at: 1, digest, html: ticks + `<img src="https://x.test/i?jwt=${jwt}">` }] });
let answer = conv("", "d0"), gate = null, reads = 0, posts = [], reply, toasts = [];
toast = said => { toasts.push(said); };
fetchWithin = async (url, init) => {
  if (url === "/api/pr/task") { posts.push(JSON.parse(init.body)); return reply(); }
  if (url.startsWith("/api/pr-opening")) return { ok: false };
  reads++;
  const read = answer;
  await gate;
  // A copy, since a tick rewrites the conversation the page holds.
  return { ok: true, json: async () => JSON.parse(JSON.stringify(read)) };
};
renderPRTabs = () => {};
PRVIEW = "412"; PR_TAB = "conversation"; el("pv-conv").dataset.conv = "412";
const ok = (ticks, digest) => () => ({ ok: true, json: async () => ({ text: { id: "C1", html: ticks, digest } }) });
(async () => {
  await refreshConversation("412", null);
  console.log("avatars read", PR_AVATARS.get("dev"));
  fold.open = true;
  drawConversation("412");
  console.log("fold", fold.open);
  let was = draws;
  // What the last read drew: an expired image, one still loading, one that loaded, and a link.
  const signed = [["src", true, 0], ["src", false, 0], ["src", true, 40], ["href"]].map(([attr, complete, naturalWidth]) => {
    const node = Object.assign(document.createElement(attr === "src" ? "img" : "a"), { complete, naturalWidth });
    node.setAttribute(attr, "https://x.test/i?jwt=a");
    return node;
  });
  document.querySelectorAll = sel => signed.filter(n => ["src", "href"].some(a => sel === `[data-body] [${a}*="jwt="]` && n.hasAttribute(a)));
  answer = conv("", "d0", "b");
  await refreshConversation("412", null, true);
  console.log("same read", draws - was);
  console.log("signatures", signed.map(n => (n.getAttribute("src") || n.getAttribute("href")).split("jwt=")[1]).join(" "));
  // The same text drawn in the other tab.
  const twin = { dataset: { ghtask: "0" }, checked: false, disabled: false };
  const twinText = { dataset: { body: "C1" }, querySelectorAll: () => [twin] };
  document.querySelectorAll = sel => (sel === "#prviewbody [data-body]" ? [twinText] : []);
  answer = conv("", "d0 ");
  await refreshConversation("412", null, true);
  console.log("other read", draws - was);

  answer = conv("", "d0");
  await refreshConversation("412", null, true);
  let land;
  reply = () => new Promise(r => { land = () => r(ok("tick0", "d1")()); });
  boxes[0].checked = true;
  let done = setTask(boxes[0]);
  console.log("held", state(), twin.checked, twin.disabled);
  drawConversation("412");
  console.log("redrawn", state());
  land(); await done;
  console.log("ticked", state(), reads);
  reply = ok("tick0 tick1", "d2");
  boxes[1].checked = true;
  await setTask(boxes[1]);
  console.log("second", state(), posts.map(p => [p.pr, p.id, p.digest, p.index, p.checked].join("/")).join(" "));

  // A read under way when the tick lands may not hold it, so another follows.
  const digest = () => PR_CONV.get("412").data.timeline[0].digest;
  for (const [name, view] of [["asks again", "412"], ["asks again closed", "9"]]) {
    answer = conv("tick0 tick1", "d2");
    await refreshConversation("412", null, true);
    let landOld, landNew;
    gate = new Promise(r => { landOld = r; });
    const busy = refreshConversation("412", null, true);
    was = reads;
    reply = ok("tick0", "d3");
    boxes[1].checked = false;
    await setTask(boxes[1]);
    answer = conv("tick0", "d3 read");
    gate = new Promise(r => { landNew = r; });
    PRVIEW = view;
    landOld();
    await busy;
    PRVIEW = "412";
    drawConversation("412");
    console.log(name, reads - was, state(), digest());
    landNew(); gate = null;
    await new Promise(r => setTimeout(r, 5));
    console.log(name, "then", reads - was, state(), digest());
  }

  answer = conv("", "d4");
  await refreshConversation("412", null, true);
  reply = () => ({ ok: false, status: 409, json: async () => ({ error: "the text changed" }) });
  was = reads;
  boxes[0].checked = true;
  await setTask(boxes[0]);
  await new Promise(r => setTimeout(r, 5));
  console.log("refused", state(), toasts.join("|"), reads - was);

  reply = ok("tick0", "d5");
  boxes[0].checked = true;
  done = setTask(boxes[0]);
  PRVIEW = "9";
  was = draws;
  await done;
  console.log("closed", draws - was, PR_CONV.get("412").data.timeline[0].digest, PR_TASKS.size);
})();
JS
    }
    OUT=$(tick_tasks)
    expect "avatars read https://avatars.githubusercontent.com/1" "a conversation read brings the avatars"
    expect "fold true" "a redraw keeps an open fold open"
    expect "same read 0" "a read that changed only an image's signature redraws nothing"
    expect "signatures b b a b" "but an image that has not loaded and a link get the new signature"
    expect "other read 1" "and one that changed a text does"
    expect "held xheld _held true true" "a tick holds every box of its text, in both tabs, until GitHub answers"
    expect "redrawn xheld _held" "also over a redraw"
    expect "ticked x _ 4" "once it lands the text is drawn as rewritten, without another read"
    expect "second x x 412/C1/d0/0/true 412/C1/d1/1/true" "a second tick of the same text names the rewritten one"
    expect "asks again 1 x _ d3" "a read under way when a tick lands is followed by another and does not undo the tick"
    expect "asks again then 1 x _ d3 read" "and the one that follows replaces the text"
    expect "asks again closed 1 x _ d3" "the same holds when the view closed meanwhile"
    expect "asks again closed then 1 x _ d3 read" "where the one that follows is still read"
    expect "refused _ _ the text changed 1" "a refused tick goes back, says why and reads again"
    expect "closed 0 d5 0" "a tick that lands after the view closed is kept and draws nothing"

    # Each request is answered by hand, so every order of the two reads can be drawn.
    draw_opening() {
        page_js - 2>&1 <<'JS'
let asked = [];
fetchWithin = url => new Promise(land => asked.push({ url, kind: url.match(/pr-([\w-]+)\?|pr\/(task)/).slice(1).find(Boolean), land }));
renderPRTabs = renderPRFiles = () => {};
toast = () => {};
const turn = () => new Promise(r => setTimeout(r, 0));
const answer = async (kind, body, ok = true) => {
  const i = asked.findIndex(a => a.kind === kind);
  asked.splice(i, 1)[0].land({ ok, status: ok ? 200 : 502, json: async () => body });
  await turn();
};
const opening = { author: "dev", bot: false, created: 1, reviewers: [{ author: "ann", state: "APPROVED" }],
  description: { id: "PR1", html: "early", digest: "d0" } };
const whole = { ...opening, description: { id: "PR1", html: "whole", digest: "d0" },
  timeline: [{ kind: "comment", id: "C1", author: "bob", at: 1, html: "said" }] };
const plain = id => el(id).innerHTML.replace(/<[^>]+>/g, "").trim();
const drawn = () => [plain("pv-desc-body"), /ann/.test(el("pv-reviewers").innerHTML) ? "ann" : plain("pv-reviewers"),
  /said/.test(el("pv-timeline").innerHTML) ? "timeline" : plain("pv-timeline")].join(" | ");
const open = () => {
  asked = [];
  PR_CONV.clear();
  PRVIEW = "412"; PR_TAB = "conversation"; el("pv-conv").dataset.conv = "412";
  refreshConversation("412", null);
  drawConversation("412");
};
(async () => {
  open();
  console.log("asked", asked.map(a => a.kind).join(" "));
  await answer("opening", opening);
  console.log("early", drawn(), PR_CONV.get("412").data);
  await answer("conversation", whole);
  console.log("then", drawn());
  refreshConversation("412", null, true);
  console.log("again", asked.map(a => a.kind).join(" "));

  open();
  await answer("conversation", whole);
  await answer("opening", opening);
  console.log("late", drawn());

  open();
  await answer("opening", {}, false);
  console.log("no opening", drawn());
  await answer("conversation", whole);
  console.log("no opening then", drawn());

  open();
  await answer("opening", opening);
  await answer("conversation", { error: "GitHub did not answer" }, false);
  console.log("cut off", drawn());
  refreshConversation("412", null, true);
  console.log("cut off then", asked.map(a => a.kind).join(" "), drawn());
  await answer("opening", { ...opening, description: { id: "PR1", html: "edited", digest: "d1" } });
  console.log("edited", plain("pv-desc-body"));

  open();
  PRVIEW = "9"; el("pv-conv").dataset.conv = "9"; el("pv-desc-body").innerHTML = el("pv-timeline").innerHTML = "other";
  await answer("opening", opening);
  console.log("left", plain("pv-desc-body"));
  await answer("conversation", whole);
  console.log("left whole", plain("pv-desc-body"), plain("pv-timeline"));
  PRVIEW = "412"; el("pv-conv").dataset.conv = "412";
  refreshConversation("412", null);
  drawConversation("412");
  console.log("back", drawn(), asked.length);

  // The board read it before, so it answers with that whole read at once.
  const held = { ...whole, description: { id: "PR1", html: "held", digest: "d0" } };
  const waits = () => plain("pv-tlwait") || "settled";
  open();
  console.log("held asked", asked.map(a => a.url.replace(/.*\/api\//, "")).join(" "));
  await answer("opening", held);
  console.log("held", drawn(), "|", waits());
  await answer("conversation", whole);
  console.log("held then", drawn(), "|", waits());
  for (const [name, body, ok] of [["same", held, true], ["failed", { error: "GitHub did not answer" }, false]]) {
    open();
    await answer("opening", held);
    el("pv-desc-body").innerHTML = "as drawn";
    await answer("conversation", structuredClone(body), ok);
    console.log("held", name, plain("pv-desc-body"), /could not be read: GitHub/.test(el("pv-timeline").innerHTML), waits());
  }

  // Opened again on a page that read it long ago.
  PR_CONV.set("412", { head: "", at: Date.now() - PR_CONV_STALE_MS, data: held, error: null });
  asked = [];
  refreshConversation("412", null);
  drawConversation("412");
  console.log("reopened", asked.map(a => a.kind).join(" "), drawn(), "|", waits());
  await answer("conversation", whole);
  console.log("reopened then", drawn(), "|", waits());

  // The timer's own read of the open pull request.
  const tick = ({ view = "412", age = PR_CONV_EVERY_MS, hidden = false } = {}) => {
    PR_CONV.clear();
    PR_CONV.set("412", { head: "", at: Date.now() - age, busy: false, data: whole, error: null });
    asked = [];
    PRVIEW = view;
    document.hidden = hidden;
    refreshOpenConversation();
    document.hidden = false;
    return asked.map(a => a.kind).join(" ") || "nothing";
  };
  console.log("timer", [tick(), tick({ hidden: true }), tick({ age: 0 }), tick({ view: "work:x" })].join(", "), PR_CONV.has("work:x"));

  // The marks beside the commits come after the timeline.
  const commits = [{ kind: "commit", sha: "aaa", subject: "one", at: 1 }, { kind: "commit", sha: "bbb", subject: "two", at: 2 }];
  const long = { ...whole, timeline: [...whole.timeline, ...commits] };
  const spans = commits.map(c => ({ dataset: { commitChecks: c.sha }, innerHTML: "" }));
  el("pv-timeline").querySelectorAll = sel => (sel === "[data-commit-checks]" ? spans : []);
  const word = html => (html.match(/Checks \w+|Checks/) || html.match(/--(ok|bad|warn)/) || ["none"])[0];
  const marks = () => spans.map(s => word(s.innerHTML)).join(" ");
  const inTimeline = () => { drawConversation("412"); return [...el("pv-timeline").innerHTML.matchAll(/data-commit-checks="\w+">(.*?)<\/span><span/g)].map(m => word(m[1])).join(" "); };
  const later = () => { COMMIT_CHECKS_READ.get("412").at -= COMMIT_CHECKS_EVERY_MS; };
  const waiting = () => asked.map(a => a.kind).join(" ") || "nothing";
  open();
  await answer("opening", opening);
  await answer("conversation", long);
  console.log("marks waited for", drawn(), "|", inTimeline(), "|", waiting());
  el("pv-timeline").innerHTML = "as drawn";
  await answer("commit-checks", { checks: { aaa: "failed" } });
  console.log("marks", marks(), "|", el("pv-timeline").innerHTML, "|", inTimeline());
  refreshCommitChecks("412");
  console.log("marks soon", waiting());
  later(); PR_TAB = "files";
  refreshCommitChecks("412");
  console.log("marks unseen", waiting());
  PR_TAB = "commits";
  refreshCommitChecks("412"); refreshCommitChecks("412");
  console.log("marks later", waiting());
  await answer("commit-checks", { checks: { aaa: "running", bbb: "passed" } });
  console.log("marks run again", marks());
  later(); refreshCommitChecks("412");
  await answer("commit-checks", { error: "GitHub did not answer" }, false);
  console.log("marks failed", marks(), PR_CONV.get("412").error, waiting());
  long.timeline.push({ kind: "commit", sha: "ccc", subject: "three", at: 3 });
  refreshCommitChecks("412");
  console.log("marks pushed", waiting());
  PRVIEW = "9";
  await answer("commit-checks", { checks: { aaa: null, bbb: null, ccc: "passed" } });
  console.log("marks left", marks(), COMMIT_CHECKS.get("ccc"));
  PRVIEW = "412"; PR_TAB = "conversation";
  console.log("marks back", inTimeline());

  // Read ahead while the pointer rests on a card or row.
  const timers = new Map();
  const real = { setTimeout, clearTimeout };
  setTimeout = (fn, ms, ...args) => (ms === PR_AHEAD_MS ? timers.set(timers.size + 1, () => fn(...args)).size : real.setTimeout(fn, ms, ...args));
  clearTimeout = id => { if (!timers.delete(id)) real.clearTimeout(id); };
  const rest = dataset => {
    document.listeners.mouseover.forEach(f => f({ target: { closest: sel => (dataset && sel.includes("[data-pr-open]") ? { dataset } : null) } }));
    return timers.size;
  };
  const fire = () => { for (const [id, fn] of [...timers]) { timers.delete(id); fn(); } };
  const kinds = () => asked.map(a => a.kind).join(" ") || "nothing";
  STATE = { pulls: [{ number: 412, head_sha: "h1" }, { number: 9, head_sha: "h9" }] };
  PRVIEW = null; asked = []; PR_CONV.clear();
  console.log("crossed", rest({ prOpen: "412" }), rest(null), kinds());
  rest({ prOpen: "412" });
  console.log("moved inside", rest({ prOpen: "412" }));
  fire();
  console.log("rested", kinds());
  await answer("opening", opening);
  await answer("conversation", whole);
  rest(null); rest({ needPr: "412" }); fire();
  console.log("rested again", kinds());
  rest({ pullRow: "77" }); fire();
  console.log("not the board's", kinds());
  rest({ reviewOpen: "9" }); fire();
  await answer("opening", {}, false);
  await answer("conversation", { error: "GitHub did not answer" }, false);
  console.log("failed ahead", PR_CONV.has("9"));
  Object.assign(globalThis, real);

  // A task ticked before the timeline is there.
  open();
  await answer("opening", opening);
  const text = { dataset: { body: "PR1" }, querySelectorAll: () => [] };
  setTask({ dataset: { ghtask: "0" }, checked: true, closest: () => text });
  await answer("task", { text: { id: "PR1", html: "ticked", digest: "d1" } });
  console.log("ticked", drawn());
  await answer("conversation", whole);
  console.log("overtaken", drawn(), asked.map(a => a.kind).join(" "));
  setTask({ dataset: { ghtask: "0" }, checked: false, closest: () => text });
  await answer("task", { text: { id: "PR1", html: "cleared", digest: "d2" } });
  await answer("opening", { ...opening, description: { id: "PR1", html: "ticked", digest: "d1" } });
  console.log("overtaken opening", plain("pv-desc-body"));
})();
JS
    }
    OUT=$(draw_opening)
    expect "asked opening conversation" "a first read asks for the opening beside the whole conversation"
    expect "early early | ann | Reading the reviews and timeline null" "the description and reviewers show while the timeline is read"
    expect "then whole | ann | timeline" "and the whole read replaces them"
    expect "again conversation" "a read after a whole one asks for no opening"
    expect "late whole | ann | timeline" "an opening that lands after the whole read is dropped"
    expect "no opening Reading the description | Reading | Reading the reviews and timeline" "an opening that cannot be read says nothing"
    expect "no opening then whole | ann | timeline" "and the whole read draws as ever"
    expect "cut off early | ann | The reviews and timeline could not be read: GitHub did not answer." "a timeline that cannot be read leaves the description"
    expect "cut off then opening conversation early | ann | The reviews and timeline could not be read: GitHub did not answer." "also over the next try, which reads the opening again"
    expect "edited edited" "and the newer opening replaces the held one"
    expect "left other" "an opening that lands after another pull request was opened draws nothing there"
    expect "left whole other other" "nor does the whole read"
    expect "back whole | ann | timeline 0" "but it is kept, so going back draws it without a request"
    expect "held asked pr-opening?number=412&held=1 pr-conversation?number=412" "the page takes what the board holds while it asks for a new read"
    expect "held held | ann | timeline | Reading what is new" "a conversation the board holds is drawn at once, and says a newer one is on its way"
    expect "held then whole | ann | timeline | settled" "and the new read replaces it"
    expect "held same as drawn false settled" "a new read that changes nothing redraws nothing, so focus and scroll stay"
    expect "held failed held true settled" "one that fails says so over what was held"
    expect "reopened conversation held | ann | timeline | Reading what is new" "a page that read it long ago draws that at once, and says so too"
    expect "reopened then whole | ann | timeline | settled" "until the new read lands"
    expect "timer conversation, nothing, nothing, nothing false" "the timer reads the open pull request once it is due, but not in a hidden window, just after a read or for a task session"
    expect "marks waited for whole | ann | timeline | none none | commit-checks" "the timeline shows while the checks of its commits are still read"
    expect "marks --bad none | as drawn | --bad none" "their marks are then filled in without drawing the timeline again, and later redraws keep them"
    expect "marks soon nothing" "they are not asked for again right away, even when one is missing"
    expect "marks unseen nothing" "nor in a tab that shows none"
    expect "marks later commit-checks" "but once a minute is over, one read at a time"
    expect "marks run again --warn --ok" "a check that runs again changes its mark"
    expect "marks failed --warn --ok null nothing" "a failed read keeps the marks and says nothing"
    expect "marks pushed commit-checks" "a new commit is asked about at once"
    expect "marks left none none passed" "an answer after another pull request was opened still updates the commits both list"
    expect "marks back none none --ok" "and is kept, so a commit whose checks are gone stays without a mark"
    expect "crossed 1 0 nothing" "a pointer that only crosses a card reads nothing"
    expect "moved inside 1" "moving inside it does not start the wait again"
    expect "rested opening conversation" "one that rests on it reads the conversation before the click"
    expect "rested again nothing" "and only once per head, whichever row it rests on next"
    expect "not the board's nothing" "a row of a pull request the board does not hold reads nothing"
    expect "failed ahead false" "a failed read ahead is forgotten, so opening asks again"
    expect "ticked ticked | ann | Reading the reviews and timeline" "a task of the description can be ticked before the timeline is there"
    expect "overtaken ticked | ann | Reading the reviews and timeline opening conversation" "and a read that began before the tick does not undo it"
    expect "overtaken opening cleared" "nor does an opening that began before it"
fi

finish
