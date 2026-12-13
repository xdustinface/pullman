#!/usr/bin/env bash
# Guard the PR view's Conversation tab: one GraphQL read becomes a timeline with each
# review thread under its review, the route answers it or says why not, and the page
# draws every kind of entry and counts the comments.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

section "what is read from GitHub"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
from pullman.providers import github as gh

def who(login, bot=False):
    return {"__typename": "Bot" if bot else "User", "login": login}

def comment(login, at, review, bot=False, hunk="@@ -1,2 +1,2 @@\n a\n-b\n+c"):
    return {"author": who(login, bot), "body": "c by " + login, "createdAt": at,
            "diffHunk": hunk, "pullRequestReview": {"id": review}}

PULL = {
    "author": who("dev"), "createdAt": "2026-12-01T10:00:00Z",
    "labels": {"nodes": [{"name": "web"}, {}]},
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
        {"__typename": "PullRequestCommit", "commit": {"oid": "abc", "messageHeadline": "feat: a",
         "committedDate": "2026-12-01T10:05:00Z", "author": {"name": "Dev", "user": {"login": "dev"}},
         "statusCheckRollup": {"state": "FAILURE"}}},
        {"__typename": "ReviewRequestedEvent", "actor": who("dev"), "createdAt": "2026-12-01T10:10:00Z",
         "requestedReviewer": {"__typename": "Team", "name": "core"}},
        {"__typename": "IssueComment", "author": who("ci", True), "body": "hi", "createdAt": "2026-12-01T11:00:00Z"},
        {"__typename": "PullRequestReview", "id": "R3", "author": who("bot", True), "state": "COMMENTED",
         "body": "x", "submittedAt": "2026-12-01T12:00:00Z"},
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
        {"__typename": "SomethingNew"},
    ]},
}

calls = []
FAIL = False
def fake(argv, timeout=None):
    calls.append(argv)
    if FAIL:
        raise RuntimeError("gh is down")
    return json.dumps({"data": {"repository": {"pullRequest": PULL}}})
gh.run = fake

class Cfg:
    repo = "o/r"

g = gh.GitHubPRProvider(Cfg())
c = g.conversation("7", "h1")
print("asked", calls[-1][:3], [a for a in calls[-1] if a.split("=")[0] in ("owner", "name", "number")])
print("author", c["author"], c["bot"], c["labels"])
print("kinds", " ".join(e["kind"] + (":" + e["id"] if e["kind"] in ("thread", "review") else "") for e in c["timeline"]))
commit = c["timeline"][0]
print("commit", commit["sha"], commit["subject"], commit["author"], commit["checks"], commit["at"] is not None)
req = c["timeline"][1]
print("requested", req["author"], req["who"])
ci = next(e for e in c["timeline"] if e["kind"] == "comment")
print("comment", ci["author"], ci["bot"], ci["body"])
push = next(e for e in c["timeline"] if e["kind"] == "force_pushed")
print("pushed", push["author"], push["before"], push["after"])
t1 = next(e for e in c["timeline"] if e.get("id") == "T1")
print("thread", t1["path"], t1["line"], t1["side"], t1["resolved"], t1["outdated"], [x["author"] for x in t1["comments"]], t1["comments"][0]["bot"])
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

FAIL = True
g = gh.GitHubPRProvider(Cfg())
print("failed", g.conversation("7", "h1"), len(g._conversations))
FAIL = False
PULL = None
print("missing", g.conversation("8", ""), len(g._conversations))
PYSRC
)
echo "$out" | contains -x "asked \['gh', 'api', 'graphql'\] \['owner=o', 'name=r', 'number=7'\]" \
    && pass "it asks GraphQL for this repository's pull request by number" || fail "query: $out"
echo "$out" | contains -x "author dev False \['web'\]" \
    && pass "the author and labels come back, a nameless label left out" || fail "author: $out"
echo "$out" | contains -x "kinds commit review_requested thread:T3 comment review:R3 thread:T1 thread:T2 force_pushed draft ready closed reopened merged" \
    && pass "the timeline runs oldest first, threads under their review by time, a stray one by its own time, a pending review and its thread, a merge's own close and an unknown item left out" \
    || fail "kinds: $out"
echo "$out" | contains -x "commit abc feat: a dev failed True" \
    && pass "a commit carries its subject, author and checks in the page's words" || fail "commit: $out"
echo "$out" | contains -x "requested dev core" \
    && pass "a review request names a team by its name" || fail "request: $out"
echo "$out" | contains -x "comment ci True hi" \
    && pass "a bot's comment is marked as a bot's" || fail "comment: $out"
echo "$out" | contains -x "pushed ghost b0 a1" \
    && pass "a force push names both heads, and a deleted account reads as ghost" || fail "push: $out"
echo "$out" | contains -x "thread a.rs 12 LEFT True False \['bot', 'dev'\] True" \
    && pass "a thread keeps its path, line, side, state and every comment" || fail "thread: $out"
echo "$out" | contains -x "excerpt \[('ctx', 10, 10, 'ctx'), ('del', 11, None, 'old'), ('add', None, 11, 'new'), ('add', None, 12, 'more')\]" \
    && pass "the excerpt is the hunk's last lines with old and new numbers, the no-newline marker skipped" \
    || fail "excerpt: $out"
echo "$out" | contains -x "outdated 9 True 3" \
    && pass "an outdated thread falls back to its original line" || fail "outdated: $out"
echo "$out" | contains -x "reviewers \[('alice', False, 'APPROVED'), ('bot', True, 'COMMENTED'), ('bob', False, 'REQUESTED'), ('dana', False, 'APPROVED'), ('core', False, 'REQUESTED')\]" \
    && pass "a reviewer's approval outlasts a later comment, even one older than the reviews read, a new request wins, and the author is no reviewer" \
    || fail "reviewers: $out"
echo "$out" | contains -x "cached 1" \
    && pass "the same head read again soon comes from the cache" || fail "cache: $out"
echo "$out" | contains -x "moved 2" \
    && pass "a moved head reads again at once" || fail "moved: $out"
echo "$out" | contains -x "aged 3" \
    && pass "an old read is read again on the same head, since comments come without a push" || fail "aged: $out"
echo "$out" | contains -x "failed None 0" \
    && pass "a failed read answers nothing and caches nothing" || fail "failure: $out"
echo "$out" | contains -x "missing None 0" \
    && pass "a pull request GitHub does not know answers nothing" || fail "missing: $out"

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

def ask(gh, query):
    got = []
    board = types.SimpleNamespace(github=gh, pull=lambda n: {"head_sha": "h" + n} if n == "5" else None)
    h = types.SimpleNamespace(server=types.SimpleNamespace(board=board))
    h._json = lambda status, body: got.append((int(status), body))
    h._error = lambda status, msg: got.append((int(status), msg))
    try:
        server.BoardHandler._pr_conversation(h, query)
    except ActionError as exc:
        return ("refused", str(exc))
    return got[0]

gh = Gh({"timeline": []})
print("ok", ask(gh, {"number": ["5"]}), gh.asked)
print("unknown", ask(gh, {"number": ["6"]})[0], gh.asked[-1])
print("bad", ask(gh, {"number": ["5;rm"]}), len(gh.asked))
print("nogh", ask(None, {"number": ["5"]})[0])
print("down", ask(Gh(None), {"number": ["5"]}))
PYSRC
)
echo "$out" | contains -xF "ok (200, {'ok': True, 'timeline': []}) [('5', 'h5')]" \
    && pass "the conversation is answered, read at the board's head for that pull request" || fail "ok: $out"
echo "$out" | contains -xF "unknown 200 ('6', '')" \
    && pass "a pull request outside the board's read is asked with no head" || fail "unknown: $out"
echo "$out" | contains -xF "bad ('refused', 'pr must be a pull request number') 2" \
    && pass "anything but a number is refused before GitHub is asked" || fail "bad: $out"
echo "$out" | contains -x "nogh 409" \
    && pass "a board reading no repository says so" || fail "no provider: $out"
echo "$out" | contains -xF "down (502, 'GitHub did not answer')" \
    && pass "GitHub not answering is an error the page shows" || fail "down: $out"

section "the page"

expect() {
    if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

# A read left pending would hold `busy` and block every later one.
grep -q 'await fetchWithin(`/api/pr-conversation?' "$PAGE_SRC" &&
    ! grep -q 'await fetch(`/api/pr-conversation?' "$PAGE_SRC" \
    && pass "the conversation read gives up after a bound, so a later one goes out" \
    || fail "the conversation read can wait forever on a request the web view never settles"

if have node "the Conversation tab cannot be drawn"; then
    draw_conversation() {
        page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = FIXTURE_STATE = makeFixture(false);
PRVIEW = 412; el("pv-device").options = [];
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
  console.log("threads", count(/class="pvthread folded"/g), count(/>Resolved</g), count(/>Outdated</g), count(/class="pvexcerpt"/g));
  console.log("bots", count(/class="pvav bot"/g) > 0, count(/class="pvbot">bot</g) > 0);
  console.log("desc", /dev<\/b> opened this pull request/.test(el("pv-desc-h").innerHTML), el("pv-desc-av").textContent);
  const side = el("pv-reviewers").innerHTML;
  console.log("reviewers", (side.match(/class="nm">[^<]+/g) || []).map(s => s.slice(11)).join(","), /title="Approved"/.test(side), /title="Awaiting review"/.test(side));
  console.log("count", el("pv-count-conversation").textContent);
  el("pv-conv").onclick({ target: { closest: () => ({ dataset: { pvFold: "T1" } }) } });
  console.log("unfolded", (el("pv-timeline").innerHTML.match(/class="pvthread folded"/g) || []).length, /Hide conversation/.test(el("pv-timeline").innerHTML));
  console.log("merged", /merged commit .*c0ffee1/.test(pvTimelineItem({ kind: "merged", author: "dev", commit: "c0ffee1abc", at: 1 }, null)));
  const linked = { url: "https://github.com/o/r/pull/7" };
  const hrefs = (e) => (pvTimelineItem(e, linked).match(/href="[^"]+"/g) || []).join(" ");
  console.log("merge link", hrefs({ kind: "merged", author: "dev", commit: "m1", at: 1 }));
  console.log("push links", hrefs({ kind: "force_pushed", author: "dev", before: "b0", after: "a1", at: 1 }));
  const before = PR_CONV.get("412");
  renderPRView();
  console.log("no re-read", PR_CONV.get("412") === before);
  before.at -= PR_CONV_EVERY_MS;
  renderPRView();
  console.log("re-read after a minute", PR_CONV.get("412") !== before);
  PR_CONV.set("412", { head: before.head, at: Date.now(), busy: false, data: before.data,
    error: "The reviews and timeline could not be read: GitHub did not answer." });
  drawConversation("412");
  console.log("error", /could not be read: GitHub did not answer/.test(el("pv-timeline").innerHTML), /class="pvthread/.test(el("pv-timeline").innerHTML));
  prDetail = async () => { throw new Error("no answer"); };
  el("pv-conv").dataset.built = "";
  await renderConversation("412");
  el("pv-timeline").innerHTML = "";
  drawConversation("412");
  console.log("no description", /no answer/.test(el("pv-desc-body").innerHTML), /class="pvthread/.test(el("pv-timeline").innerHTML));
})();
JS
    }
    OUT=$(draw_conversation)
    expect "count before the tab 9" "the Conversation pill counts comments, review bodies and thread comments as soon as the view opens"
    expect "entries 2 3 2 2 2 1 1 1 1 1 1" "the timeline draws commits, threads, comments, reviews, requests, a force push and each event"
    expect "threads 1 1 1 2" "a resolved thread is folded, an outdated one says so, and each open thread shows its lines"
    expect "bots true true" "a bot gets a square avatar and a bot tag"
    expect "desc true D" "the description stays the first card, opened by its author"
    expect "reviewers alice,manki-review,carol true true" "the side column lists who reviewed and who is asked, with where each stands"
    expect "count 9" "and the pill still counts them once the tab is open"
    expect "unfolded 0 true" "Show conversation unfolds a resolved thread"
    expect "merged true" "a merge reads as merged with its commit"
    expect 'merge link href="https://github.com/o/r/commit/m1"' "a merge links to the repository's page for its commit"
    expect 'push links href="https://github.com/o/r/commit/b0" href="https://github.com/o/r/commit/a1"' "a force push links both heads there too"
    expect "no re-read true" "a poll with the same head and a fresh read reads nothing"
    expect "re-read after a minute true" "a poll on the open tab reads again once the last read is a minute old"
    expect "error true true" "a failed read says so in the pane and keeps what was drawn"
    expect "no description true true" "a failed description read leaves the timeline drawing"
fi

finish
