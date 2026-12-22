#!/usr/bin/env bash
# Guard writing to GitHub from the PR view: what each write asks of `gh`, what a route
# refuses before it asks, review threads under their lines, the review in progress kept
# in the browser, and typed text that outlives a refusal.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

expect() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

section "what is asked of GitHub"

OUT=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC' 2>&1
import json
from pullman import providers
from pullman.providers import github as gh

print("stdin", providers.run(["cat"], stdin="typed"))
print("bytes", providers.run_bytes(["printf", r"\377\r\n"]))
try:
    providers.run(["sh", "-c", "echo said; echo refused >&2; exit 1"])
except providers.CommandFailed as exc:
    print("stdout kept", isinstance(exc, RuntimeError), exc.stdout.strip(), "refused" in str(exc))

calls = []
fails = None
def fake(argv, timeout=None, stdin=None):
    calls.append((argv, stdin))
    if fails:
        raise fails
    return "{}"
gh.run = fake

class Cfg:
    repo = "o/r"

g = gh.GitHubPRProvider(Cfg())
def fields():
    argv = calls[-1][0]
    return [a for i, a in enumerate(argv) if argv[i - 1] in ("-f", "-F") and not a.startswith("query=")]
def query():
    return next(a for a in calls[-1][0] if a.startswith("query="))
g._conversations["7"] = ("h", 0.0, {})
g.comment("7", "@hi\nthere")
print("comment", calls[-1][0][2:5], fields(), "7" in g._conversations)
g.reply("7", "T1", "ok")
print("reply", "addPullRequestReviewThreadReply" in query(), fields())
g.resolve("7", "T1", True)
print("resolve", " resolveReviewThread" in query(), fields())
g.resolve("7", "T1", False)
print("unresolve", "unresolveReviewThread" in query(), fields())
g.line_comment("7", "abc1234", "a b.rs", 9, "LEFT", "why")
print("line", calls[-1][0][4], fields(), calls[-1][0][calls[-1][0].index("line=9") - 1])
g.submit_review("7", "abc1234", "COMMENT", "", [{"path": "a", "line": 3, "side": "RIGHT", "body": "x"}])
print("review", calls[-1][0][4:], calls[-1][1])
g.submit_review("7", "", "APPROVE", "", [])
print("approve", calls[-1][1])

def refused(stdout):
    global fails
    fails = providers.CommandFailed("gh api x: gh: Unprocessable Entity (HTTP 422)", stdout)
    try:
        g.comment("7", "x")
    except RuntimeError as exc:
        return str(exc)
print("own", refused('{"message":"Unprocessable Entity","errors":["Can not approve your own pull request"]}'))
print("graphql", refused('{"data":null,"errors":[{"message":"Could not resolve"}, 5]}'))
print("bare", refused('{"message":"Validation Failed","errors":[{"code":"missing"}]}'))
print("silent", refused(""))

fails = None
g.rerun(51)
print("rerun job", calls[-1][0][2:], g._rerun_jobs)
g.rerun(52, 5)
print("rerun run", calls[-1][0][2:])
def rerun_fails(exc):
    global fails
    fails = exc
    try:
        g.rerun(53)
    except RuntimeError as err:
        return str(err), 53 in g._rerun_jobs
print("rerun refused", *rerun_fails(providers.CommandFailed("gh: HTTP 403", '{"message":"This workflow is already running"}')))
print("rerun timed out", *rerun_fails(RuntimeError("gh api timed out")))

# A read that was under way while a write landed may not hold it, so it is not cached.
fails = None
PULL = {"author": {"login": "dev"}}
def reads(argv, timeout=None, stdin=None):
    if stdin is None and any("timelineItems" in a for a in argv):
        g.comment("9", "meanwhile")
        return json.dumps({"data": {"repository": {"pullRequest": PULL}}})
    return json.dumps({"data": {"repository": {"pullRequest": {}}}})
gh.run = reads
print("raced", g.conversation("9", "h")["timeline"], "9" in g._conversations)
PYSRC
)
expect "stdin typed" "a command can be fed text"
expect "bytes b'\\xff\\r\\n'" "a command's output can be read as the bytes it is"
expect "stdout kept True said True" "a failed command keeps what it printed"
expect "comment ['--method', 'POST', 'repos/o/r/issues/7/comments'] ['body=@hi\nthere'] False" "a comment posts its text as typed, and the cached conversation goes"
expect "reply True ['id=T1', 'body=ok']" "a reply names its thread"
expect "resolve True ['id=T1']" "a thread is resolved"
expect "unresolve True ['id=T1']" "and opened again"
expect "line repos/o/r/pulls/7/comments ['body=why', 'commit_id=abc1234', 'path=a b.rs', 'line=9', 'side=LEFT'] -F" \
    "a line comment anchors to the commit, with its line as a number"
expect 'review ['"'repos/o/r/pulls/7/reviews', '--input', '-'"'] {"event": "COMMENT", "commit_id": "abc1234", "comments": [{"path": "a", "line": 3, "side": "RIGHT", "body": "x"}]}' \
    "a review goes as one request with its comments, an empty summary left out"
expect 'approve {"event": "APPROVE"}' "a bare approval sends nothing but itself"
expect "own Can not approve your own pull request" "a refusal says what GitHub said"
expect "graphql Could not resolve" "a GraphQL refusal too"
expect "bare Validation Failed" "errors without words fall back to the message"
expect "silent gh api x: gh: Unprocessable Entity (HTTP 422)" "and a gh that printed no answer to its own error"
expect "rerun job ['--method', 'POST', 'repos/o/r/actions/jobs/51/rerun'] {51}" "one job is run again by its id, and waited for"
expect "rerun run ['--method', 'POST', 'repos/o/r/actions/runs/5/rerun-failed-jobs']" "a workflow's failed jobs by their run's"
expect "rerun refused This workflow is already running False" "a refused re-run says why and is not waited for"
expect "rerun timed out gh api timed out True" "one that timed out may have landed, so it is"
expect "raced [] False" "a read a write overtook is not cached"

section "what a route refuses"

OUT=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC' 2>&1
import types
from pullman import server
from pullman.actions.common import ActionError

class Gh:
    def __init__(self):
        self.asked, self.down = [], False
    def __getattr__(self, name):
        def call(*args):
            if self.down:
                raise RuntimeError("Can not approve your own pull request")
            self.asked.append((name, *args))
        return call

gh, expired = Gh(), []
def check(run, rerun):
    return {"run": run, "rerun": rerun}
PULLS = {"7": {"check_list": [check(None, None), check(5, None), check(5, 51), check(5, 52), check(6, 61), check(8, None)]}}
def post(route, github=gh, **payload):
    sent = []
    board = types.SimpleNamespace(github=github, cache=types.SimpleNamespace(expire=expired.append),
                                  pull=lambda number: PULLS.get(number))
    h = server.BoardHandler.__new__(server.BoardHandler)
    h.server = types.SimpleNamespace(board=board)
    h._json = lambda status, body: sent.append(int(status))
    before = len(gh.asked)
    try:
        server.BoardHandler.POST_ROUTES[route](h, {"pr": "7", **payload})
    except ActionError as exc:
        return f"{exc.status} {exc}" + (" (asked)" if len(gh.asked) > before else "")
    return sent[0], gh.asked[-1]

line = {"path": "a.rs", "line": 3, "side": "RIGHT", "body": "x"}
print("comment", post("/api/pr/comment", body="hi"))
print("reply", post("/api/pr/reply", thread="PRRT_a-1=", body="hi"))
print("resolve", post("/api/pr/resolve", thread="T", resolved=True), post("/api/pr/resolve", thread="T")[1])
print("line", post("/api/pr/line-comment", head="abc1234", **line))
print("review", post("/api/pr/review", head="abc1234", event="COMMENT", comments=[line | {"id": "p1"}]), expired)
print("approve", post("/api/pr/review", event="APPROVE"))
print("number", post("/api/pr/comment", pr="7;x", body="hi"))
print("empty", post("/api/pr/comment", body=" \n"))
print("thread", post("/api/pr/reply", thread="a b", body="hi"))
print("no head", post("/api/pr/line-comment", **line))
print("bad head", post("/api/pr/review", head="main", event="APPROVE"))
print("bad line", post("/api/pr/line-comment", head="abc1234", **line | {"line": True}))
print("bad side", post("/api/pr/line-comment", head="abc1234", **line | {"side": "BOTH"}))
print("no path", post("/api/pr/line-comment", head="abc1234", **line | {"path": ""}))
print("bad event", post("/api/pr/review", event="MERGE", body="x"))
print("no words", post("/api/pr/review", event="REQUEST_CHANGES", body=""))
print("headless", post("/api/pr/review", event="COMMENT", comments=[line]))
print("no repo", post("/api/pr/comment", github=None, body="hi"))
expired.clear()
print("rerun job", post("/api/pr/rerun", run=5, job=52), expired)
print("rerun run", post("/api/pr/rerun", run=5))
print("rerun words", post("/api/pr/rerun", run="5"), "|", post("/api/pr/rerun", run=True), "|", post("/api/pr/rerun", run=5, job="52"))
for name, payload in {"other run's job": {"run": 5, "job": 61}, "passed run": {"run": 8}, "unlisted run": {"run": 9},
                      "unlisted job": {"run": 5, "job": 99}, "no job": {"run": 5, "job": 0}, "other pull": {"pr": "9", "run": 5}}.items():
    print("rerun", name, post("/api/pr/rerun", **payload))
print("rerun no repo", post("/api/pr/rerun", github=None, run=5))
gh.down = True
print("refused", post("/api/pr/review", event="APPROVE"))
expired.clear()
print("rerun refused", post("/api/pr/rerun", run=5).split(":")[0], expired)
PYSRC
)
expect "comment (200, ('comment', '7', 'hi'))" "a comment reaches GitHub"
expect "reply (200, ('reply', '7', 'PRRT_a-1=', 'hi'))" "a reply reaches its thread"
expect "resolve (200, ('resolve', '7', 'T', True)) ('resolve', '7', 'T', False)" "resolving says which way"
expect "line (200, ('line_comment', '7', 'abc1234', 'a.rs', 3, 'RIGHT', 'x'))" "a line comment carries its place"
expect "review (200, ('submit_review', '7', 'abc1234', 'COMMENT', '', [{'path': 'a.rs', 'line': 3, 'side': 'RIGHT', 'body': 'x'}])) ['github']" \
    "a review needs no summary once it has comments, and the board reads its pull requests again"
expect "approve (200, ('submit_review', '7', '', 'APPROVE', '', []))" "an approval needs no words"
expect "number 400 pr must be a pull request number" "a number is a number"
expect "empty 400 the comment is empty" "blank text is refused"
expect "thread 400 thread must be a review thread id" "a thread id is an id"
expect "no head 400 head must be a commit sha" "a line comment needs its commit"
expect "bad head 400 head must be a commit sha" "a branch is no commit"
expect "bad line 400 line must be a line number" "a line is a number"
expect "bad side 400 side must be LEFT or RIGHT" "a side is one of two"
expect "no path 400 no file was named" "a line comment needs its file"
expect "bad event 400 event must be COMMENT, APPROVE or REQUEST_CHANGES" "an event is one of three"
expect "no words 400 the comment is empty" "requested changes need words"
expect "headless 400 head must be a commit sha" "a review with comments needs their commit"
expect "no repo 409 this board reads no GitHub repository" "a board without a repository says so"
expect "rerun job (200, ('rerun', 52, None)) ['github', 'review']" "a failed job runs again, and the board reads its pull requests again"
expect "rerun run (200, ('rerun', 51, 5))" "without a job, every failed one of the run does"
words="400 a re-run needs its workflow run, and may name one job of it"
expect "rerun words $words | $words | $words" "a run and a job are numbers"
expect "rerun other run's job 409 #7 no longer shows that check as failed" "a job of another run is refused before GitHub is asked"
expect "rerun passed run 409 #7 no longer shows that check as failed" "so is a run with no failed job"
expect "rerun unlisted run 409 #7 no longer shows that check as failed" "a run that is not the pull request's"
expect "rerun unlisted job 409 #7 no longer shows that check as failed" "a job that is not"
expect "rerun no job 409 #7 no longer shows that check as failed" "a job of zero, which is no job rather than all of them"
expect "rerun other pull 409 #9 no longer shows that check as failed" "and a pull request the board does not list"
expect "rerun no repo 409 this board reads no GitHub repository" "a board without a repository cannot run one again"
expect "rerun refused 502 GitHub did not re-run it ['github', 'review']" "a failed re-run still reads again, since it may have landed"
expect "refused 502 GitHub did not submit the review: Can not approve your own pull request" "GitHub's reason reaches the page"

section "the page"

if have node "the page cannot be drawn"; then
    draw_review() {
        page_js - 2>&1 <<'JS'
STATE = makeFixture(false);
STATE.project.viewer = "me";
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
const toasts = [], posts = [];
toast = (text, undo, bad) => toasts.push(`${bad ? "bad: " : ""}${text}`);
const say = at => ({ author: "ann", bot: false, body: at, at: 1 });
const thread = (id, path, line, side, more) => ({ kind: "thread", id, path, line, side, resolved: false, outdated: false, excerpt: [], at: 1, comments: [say(`on ${id}`)], ...more });
const github = { author: "dev", bot: false, reviewers: [], timeline: [
  thread("OLD", "a.rs", 2, "LEFT"), thread("NEW", "a.rs", 2, "RIGHT"), thread("DONE", "a.rs", 3, "RIGHT", { resolved: true }),
  thread("GONE", "a.rs", 1, "RIGHT", { outdated: true })] };
let head = "aaaaaaa1", reply = null, files = ["a.rs", "b.rs"], held = null, rewritten;
fetch = async (url, opts) => {
  const answer = (status, body) => ({ ok: status < 400, status, json: async () => body });
  if (url.startsWith("/api/pr-files")) return answer(200, { head, files: files.map(path => ({ path, status: "modified",
    additions: 1, deletions: 1, viewed: false, ...(path.endsWith(".png") && { before: null, after: { path, blob: "p1", size: 9 } }),
    patch: path.endsWith(".png") ? null : "@@ -1,3 +1,3 @@\n one\n-two\n+TWO\n three" })) });
  if (url.startsWith("/api/pr-conversation")) return answer(200, structuredClone(github));
  if (opts && opts.method === "POST") {
    posts.push([url, JSON.parse(opts.body)]);
    if (held) await held;
    return reply ? answer(502, { error: reply }) : answer(200, { ok: true, text: rewritten });
  }
  return answer(404, {});
};
const settle = () => new Promise(done => setTimeout(done, 10));
const pane = el("pv-files");
const text = () => pane.innerHTML;
const IN_POP = ["pop", "event", "submit"];
const press = (data, value) => {
  const closest = sel => (sel === "[data-pvr]" || (sel.includes(".pvpop") && IN_POP.includes(data.pvr)) ? { dataset: data, value } : null);
  reviewClick({ target: { closest } });
  return settle();
};
const type = (key, value) => reviewInput({ target: { dataset: { pvrDraft: key }, value } });
const last = () => JSON.stringify(posts[posts.length - 1]);
// The line, as `old/new`, that the row holding `mark` is drawn under.
const under = mark => {
  const rows = text().split("<tr class=").slice(1);
  let line = "";
  for (const r of rows) {
    const n = [...r.matchAll(/<td class="pvn[^>]*>(\d*)<\/td>/g)].map(m => m[1]);
    if (r.startsWith('"pvline"')) line = n.join("/");
    if (r.includes(mark)) return line;
  }
  return "none";
};
(async () => {
  PRVIEW = "412";
  el("pv-device").options = [];
  const pr = prByNumber("412");
  pr.head_sha = head;
  renderPRView();
  showPRTab("files");
  await settle();
  console.log("threads", under('data-thread="OLD"'), under('data-thread="NEW"'), under('data-thread="DONE"'), under('data-thread="GONE"'));
  console.log("folded", !text().includes("on DONE"), /Resolved conversation · 1 comment from ann/.test(text()));
  FILES_UI.mode = "split";
  renderPRFiles(true);
  console.log("split", under('data-thread="OLD"'), under('data-thread="NEW"'));
  console.log("plus", /data-pvr="compose" data-path="a.rs" data-line="2"\s+data-side="LEFT"/.test(text()), /data-pvr="compose" data-path="a.rs" data-line="2"\s+data-side="RIGHT"/.test(text()));
  FILES_UI.mode = "unified";

  const line = { path: "a.rs", line: "3", side: "RIGHT" }, box = "line:412:a.rs:RIGHT:3";
  await press({ pvr: "compose", ...line });
  console.log("box", under("Start a review"), under("Add single comment"));
  await press({ pvr: "pend" });
  type(box, "mind this <b>");
  await press({ pvr: "pend" });
  console.log("pending", under("mind this"), />Pending</.test(text()), text().includes('title="Pending comments">1<'), posts.length, toasts.join());
  // What a reload finds is what the browser stores.
  const stored = JSON.parse(localStorage.getItem("board.pendingreviews"));
  console.log("stored", Object.keys(stored).join(), stored["mintkite/rocket#412"].head, stored["mintkite/rocket#412"].comments[0].body);
  await press({ pvr: "compose", ...line });
  console.log("review on", text().includes(">Add review comment<"));

  type(box, "single");
  reply = "GitHub did not post the comment: gh is down";
  await press({ pvr: "single" });
  console.log("single", last());
  console.log("refused", toasts.pop(), /<textarea[^>]*>single<\/textarea>/.test(text()));
  console.log("draft", localStorage.getItem("board.reviewdrafts"));
  reply = null;
  let answer;
  held = new Promise(done => { answer = done; });
  press({ pvr: "single" });
  press({ pvr: "single" });
  console.log("once", posts.length, text().includes("Commenting…"));
  answer();
  held = null;
  await settle();
  console.log("posted", text().includes("Comment on line"), REVIEW_DRAFTS.size, localStorage.getItem("board.reviewdrafts"));

  // A push while a comment waits and a box is open leaves both on the push they were written on.
  await press({ pvr: "compose", ...line });
  type(box, "late");
  head = pr.head_sha = "bbbbbbb2";
  files = ["b.rs", "a.rs"];
  renderPRView();
  await settle();
  console.log("old push", text().includes("Written on line R3 of aaaaaaa, an older push."), text().includes("</b> of aaaaaaa, an older push"));
  await press({ pvr: "single" });
  console.log("old single", last());
  await press({ pvr: "compose", path: "b.rs", line: "1", side: "RIGHT" });
  type("line:412:b.rs:RIGHT:1", "new push");
  await press({ pvr: "pend" });
  console.log("mixed", toasts.pop(), pendingReview("412").comments.length, reviewDraft("line:412:b.rs:RIGHT:1"));
  await press({ pvr: "compose-cancel" });
  files = ["b.rs"];
  head = pr.head_sha = "ccccccc3";
  renderPRView();
  await settle();
  console.log("stray", /class="pvstray"[\s\S]*No longer in this diff[\s\S]*mind this/.test(text()));

  await press({ pvr: "pop" });
  type("review:412", "summary");
  await press({ pvr: "event" }, "REQUEST_CHANGES");
  console.log("pop", el("pv-reviewpop").innerHTML.includes("1 pending comment goes with it."), el("pv-reviewpop").innerHTML.includes("aaaaaaa, an older push"));
  await press({ pvr: "pop" });
  console.log("cancel", el("pv-reviewpop").innerHTML === "", pendingReview("412").comments.length, reviewDraft("review:412"), REVIEW_POP.event);
  await press({ pvr: "pop" });
  reply = "GitHub did not submit the review: no";
  await press({ pvr: "submit" });
  console.log("kept", toasts.pop(), pendingReview("412").comments.length, reviewDraft("review:412"), REVIEW_POP.open);
  reply = null;
  await press({ pvr: "submit" });
  console.log("submitted", last());
  console.log("cleared", pendingReview("412").comments.length, reviewDraft("review:412") === "", REVIEW_POP.open, REVIEW_POP.event, toasts.pop());
  const sent = posts.length;
  await press({ pvr: "pop" });
  await press({ pvr: "submit" });
  console.log("nothing to say", posts.length === sent, toasts.pop());
  console.log("escape", reviewEscape(), REVIEW_POP.open, reviewEscape());
  pr.author = "me";
  await press({ pvr: "pop" });
  console.log("own", (el("pv-reviewpop").innerHTML.match(/type="radio"[^>]* disabled/g) || []).length);

  showPRTab("conversation");
  await settle();
  const timeline = () => el("pv-timeline").innerHTML;
  console.log("end", /data-pvr-draft="new:412" placeholder="Leave a comment"/.test(el("pv-conv").innerHTML), (timeline().match(/data-pvr="reply"/g) || []).length);
  // A handler property that returns false cancels the click, so a link, a fold or a task box does nothing.
  console.log("click kept", el("pv-conv").onclick({ target: { closest: () => null } }) !== false);
  type("new:412", "hello");
  await press({ pvr: "comment" });
  console.log("comment", last());
  // A comment that lands after the view closed, while an older read is under way.
  const reading = PR_CONV.get("412");
  reading.busy = true;
  held = new Promise(done => { answer = done; });
  type("new:412", "bye");
  press({ pvr: "comment" });
  PRVIEW = "9";
  answer();
  held = null;
  await settle();
  console.log("closed", reading.again);
  PRVIEW = "412";
  Object.assign(reading, { busy: false, again: false });
  await press({ pvr: "reply", id: "OLD" });
  type("reply:OLD", "agreed");
  reply = "GitHub did not post the reply: no";
  await press({ pvr: "reply-send", id: "OLD" });
  console.log("reply kept", last(), /<textarea[^>]*>agreed<\/textarea>/.test(timeline()), toasts.pop());
  reply = null;
  github.timeline[0].comments.push(say("agreed"));
  await press({ pvr: "reply-send", id: "OLD" });
  console.log("replied", timeline().includes("agreed"), timeline().includes('data-pvr-draft="reply:OLD"'));
  github.timeline[0].resolved = true;
  await press({ pvr: "resolve", id: "OLD", resolved: "true" });
  console.log("resolved", last(), (timeline().match(/class="pvthread folded"/g) || []).length);
  FILES_UI.filter = "a.rs";
  await press({ pvr: "goto", id: "NEW", path: "b.rs" });
  console.log("goto", PR_TAB, /data-file="b.rs">/.test(text()));

  // A thread's text is GitHub's own, and its task boxes work here as in Conversation.
  files = ["a.rs", "c.png"];
  head = pr.head_sha = "ddddddd4";
  github.timeline.push(thread("PIC", "c.png", null, "RIGHT"));
  github.timeline[1].comments = [{ ...say(""), id: "N1", digest: "d1", html: "<i>to do</i>" }];
  renderPRView();
  await settle();
  console.log("rendered", under("<i>to do</i>"));
  console.log("picture", /data-file="c.png"[\s\S]*<img src="[^"]*blob=p1"[\s\S]*data-thread="PIC"/.test(text()), text().includes('class="pvstray"'));
  rewritten = { id: "N1", digest: "d2", html: "<i>done</i>" };
  const tickBox = { dataset: { ghtask: "0" }, checked: true, closest: sel => ({ "[data-ghtask]": tickBox,
    "[data-body]": { dataset: { body: "N1" }, querySelectorAll: () => [] } })[sel] || null };
  pane.dispatchEvent({ type: "change", target: tickBox });
  await settle();
  console.log("task", last(), under("<i>done</i>"));

  await press({ pvr: "pop" });
  const opened = REVIEW_POP.open;
  closePRView();
  await openPRView("412");
  console.log("reopened", opened, frontView(), reviewEscape());
})();
JS
    }
    OUT=$(draw_review)
    expect "threads 2/ /2 3/3 none" "a thread sits under its line on its side, an outdated one only in Conversation"
    expect "folded true true" "a resolved thread is folded"
    expect "split 2/2 2/2" "the split view puts both sides' threads under the pair"
    expect "plus true true" "each side of a line can be commented on"
    expect "box 3/3 3/3" "the + opens a box under its line"
    expect "pending 3/3 true true 0 bad: Write the comment first." "a review comment waits under its line and posts nothing, and an empty one is refused"
    expect "stored mintkite/rocket#412 aaaaaaa1 mind this <b>" "the review in progress is stored per repo and pull request with its push"
    expect "review on true" "a second comment joins the review"
    expect 'single ["/api/pr/line-comment",{"pr":"412","head":"aaaaaaa1","path":"a.rs","line":3,"side":"RIGHT","body":"single"}]' "a single comment posts at once"
    expect "refused bad: GitHub did not post the comment: gh is down true" "a refusal says why and keeps the text in its box"
    expect 'draft {"mintkite/rocket#line:412:a.rs:RIGHT:3":"single"}' "unsent text is stored per repo, so a reload keeps it"
    expect "once 2 true" "a second press while it posts sends nothing"
    expect "posted false 0 {}" "the box closes once GitHub took it, and its text is forgotten"
    expect "old push true true" "after a push, a pending comment and an open box name the push they were written on"
    expect 'old single ["/api/pr/line-comment",{"pr":"412","head":"aaaaaaa1","path":"a.rs","line":3,"side":"RIGHT","body":"late"}]' "and the box still posts on that push"
    expect "mixed bad: Your pending comments are on another push, aaaaaaa. Submit or delete them first, or add this one as a single comment. 1 new push" \
        "a review never mixes pushes"
    expect "stray true" "a pending comment on a file the diff lost still shows"
    expect "pop true true" "the popover counts the comments and says they are on an older push"
    expect "cancel true 1 summary REQUEST_CHANGES" "Cancel discards nothing"
    expect "kept bad: GitHub did not submit the review: no 1 summary true" "a refused review keeps its comments and summary"
    expect 'submitted ["/api/pr/review",{"pr":"412","head":"aaaaaaa1","event":"REQUEST_CHANGES","body":"summary","comments":[{"path":"a.rs","line":3,"side":"RIGHT","body":"mind this <b>"}]}]' \
        "a review submits with its comments on their push"
    expect "cleared 0 true false COMMENT Review submitted on #412" "and leaves nothing behind"
    expect "nothing to say true bad: Write a comment, or add one on a line first." "an empty review is not sent"
    expect "escape true false false" "Escape closes the popover first"
    expect "own 2" "your own pull request can only be commented on"
    expect "end true 3" "Conversation ends in a comment box, and an open thread can be replied to"
    expect "click kept true" "a click there on a link, a fold or a task box is not cancelled"
    expect 'comment ["/api/pr/comment",{"pr":"412","body":"hello"}]' "a comment posts from there"
    expect "closed true" "one that lands after the view closed has a read under way followed by another"
    expect 'reply kept ["/api/pr/reply",{"pr":"412","thread":"OLD","body":"agreed"}] true bad: GitHub did not post the reply: no' "a refused reply keeps its text"
    expect "replied true false" "a reply shows, and its box closes"
    expect 'resolved ["/api/pr/resolve",{"pr":"412","thread":"OLD","resolved":true}] 2' "a resolved thread folds"
    expect "goto files true" "a thread's path opens Files changed, past a filter that hides its file"
    expect "rendered /2" "a thread in Files changed shows its text as GitHub rendered it"
    expect "picture true false" "a thread on a picture sits under it in its card"
    expect 'task ["/api/pr/task",{"pr":"412","id":"N1","digest":"d1","index":0,"checked":true}] /2' \
        "and a task ticked there is written to GitHub and redrawn"
    expect "reopened true prview false" "a popover left open when the view closed takes no Escape after it reopens"
fi

section "the menu on a comment"

if have node "the page cannot be drawn"; then
    draw_menu() {
        page_js - 2>&1 <<'JS'
STATE = makeFixture(false);
STATE.project.viewer = "me";
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
const toasts = [], posts = [], copied = [], asked = [];
toast = (text, undo, bad) => toasts.push(`${bad ? "bad: " : ""}${text}`);
copySelection = (text, name) => copied.push(`${name} ${text}`);
let confirmed = false;
askConfirm = async text => { asked.push(text); return confirmed; };
let picked = null;
askChoice = async text => { asked.push(text); return picked; };
const mine = { kind: "comment", author: "me", bot: false, at: 1, id: "C1", url: "https://github.com/mintkite/rocket/pull/412#issuecomment-1",
  digest: "d1", html: "<p>first try</p>", body: "first try", can: ["edit", "delete", "hide"], hidden: null };
const spam = { kind: "comment", author: "bot", bot: true, at: 2, id: "C2", url: "u2", digest: "d2", html: "<p>buy now</p>", can: ["hide"], hidden: "spam" };
const theirs = { author: "ann", bot: false, at: 3, id: "N1", url: "u3", digest: "d3", html: "<p>on a line</p>", can: [], hidden: null };
const github = { author: "dev", bot: false, reviewers: [], description: { id: "PR1", url: "u0", digest: "d0", html: "<p>desc</p>", can: [] },
  timeline: [mine, spam, { kind: "thread", id: "T1", path: "a.rs", line: 2, side: "RIGHT", resolved: false, outdated: false, excerpt: [], at: 3, comments: [theirs] },
    { kind: "comment", author: "dev", bot: false, at: 4, body: "not on GitHub yet" }] };
let reply = null, rewritten = null;
fetch = async (url, opts) => {
  const answer = (status, body) => ({ ok: status < 400, status, json: async () => body });
  if (url.startsWith("/api/pr-conversation")) return answer(200, structuredClone(github));
  if (url.startsWith("/api/pr-files")) return answer(200, { head: "aaaaaaa1", files: [] });
  if (opts && opts.method === "POST") {
    posts.push([url, JSON.parse(opts.body)]);
    return reply ? answer(502, { error: reply }) : answer(200, { ok: true, text: rewritten || {} });
  }
  return answer(404, {});
};
const settle = () => new Promise(done => setTimeout(done, 10));
const timeline = () => el("pv-timeline").innerHTML;
const menu = () => el("text-menu").innerHTML;
const button = data => ({ dataset: data, closest: sel => (sel === "#text-menu" ? (data.inMenu ? {} : null) : null),
  getBoundingClientRect: () => ({ top: 0, left: 0, right: 0, bottom: 0, width: 0, height: 0 }) });
const click = data => {
  const b = button(data);
  const hit = data.textMenu ? "[data-text-menu]" : "[data-text-act]";
  textClick({ target: { closest: sel => (sel === hit ? b : null) } });
  return settle();
};
const open = id => click({ textMenu: id });
const pick = (act, id, more = {}) => click({ textAct: act, id, inMenu: true, ...more });
const last = () => JSON.stringify(posts[posts.length - 1]);
(async () => {
  PRVIEW = "412";
  el("pv-device").options = [];
  renderPRView();
  showPRTab("conversation");
  await settle();
  console.log("buttons", (timeline().match(/data-text-menu=/g) || []).length, el("pv-desc-h").innerHTML.includes('data-text-menu="PR1"'));
  await open("C1");
  console.log("mine", !el("text-menu").hidden, [...menu().matchAll(/data-text-act="(\w+)"/g)].map(m => m[1]).join(), menu().includes('class="bad"'));
  await open("C1");
  console.log("toggle", el("text-menu").hidden);
  await open("N1");
  console.log("theirs", [...menu().matchAll(/data-text-act="(\w+)"/g)].map(m => m[1]).join());
  await pick("copy", "N1");
  console.log("copied", copied.pop(), el("text-menu").hidden);

  console.log("folded", timeline().includes("This comment was marked as spam."), timeline().includes("buy now"));
  await click({ textAct: "show", id: "C2" });
  console.log("shown", timeline().includes("buy now"), timeline().includes(">Hide comment<"));
  await open("C2");
  console.log("spam menu", [...menu().matchAll(/data-text-act="(\w+)"/g)].map(m => m[1]).join());
  await pick("unhide", "C2");
  console.log("unhidden", last(), timeline().includes("This comment was marked"), timeline().includes("buy now"));

  await open("C1");
  await pick("reasons", "C1");
  console.log("reasons", !el("text-menu").hidden, (menu().match(/data-reason=/g) || []).length, menu().includes("Hide as"));
  await pick("hide", "C1", { reason: "OUTDATED" });
  console.log("hidden", last(), timeline().includes("This comment was marked as outdated."), timeline().includes("first try"));
  await click({ textAct: "show", id: "C1" });

  await open("C1");
  await pick("edit", "C1");
  console.log("editing", /<textarea[^>]*data-pvr-draft="edit:C1"[^>]*>first try<\/textarea>/.test(timeline()), timeline().includes("Update comment"));
  reviewInput({ target: { dataset: { pvrDraft: "edit:C1" }, value: "" } });
  await click({ textAct: "save", id: "C1" });
  console.log("empty", toasts.pop(), posts.length);
  reviewInput({ target: { dataset: { pvrDraft: "edit:C1" }, value: "second try" } });
  reply = "GitHub did not edit it: no";
  await click({ textAct: "save", id: "C1" });
  console.log("refused", toasts.pop(), /<textarea[^>]*>second try<\/textarea>/.test(timeline()));
  reply = null;
  rewritten = { id: "C1", digest: "d9", html: "<p>second try</p>", body: "second try" };
  await click({ textAct: "save", id: "C1" });
  console.log("edited", last(), timeline().includes("edit:C1"), timeline().includes("<p>second try</p>"), reviewDraft("edit:C1") === "");
  await open("C1");
  await pick("edit", "C1");
  reviewInput({ target: { dataset: { pvrDraft: "edit:C1" }, value: "dropped" } });
  await click({ textAct: "cancel", id: "C1" });
  console.log("cancelled", timeline().includes("edit:C1"), reviewDraft("edit:C1") === "", posts.length);
  await open("C1");
  await pick("edit", "C1");
  reviewInput({ target: { dataset: { pvrDraft: "edit:C1" }, value: "half an edit" } });
  // What a reload leaves: the draft, and no editor open.
  TEXT_EDITING.clear();
  await open("C1");
  await pick("edit", "C1");
  console.log("interrupted", /<textarea[^>]*>half an edit<\/textarea>/.test(timeline()));
  await click({ textAct: "cancel", id: "C1" });
  const written = async body => {
    Object.assign(mine, { body, digest: "d9", html: `<p>${body}</p>` });
    await refreshConversation("412", null, true);
  };
  const editAgain = async () => {
    TEXT_EDITING.clear();
    redrawReview("412");
    await open("C1");
    await pick("edit", "C1");
    return `${(/<textarea[^>]*data-pvr-draft="edit:C1"[^>]*>([^<]*)</.exec(timeline()) || [])[1]}, asked ${asked.length}`;
  };
  const type = value => reviewInput({ target: { dataset: { pvrDraft: "edit:C1" }, value } });
  await written("second try");
  await editAgain();
  await written("third try");
  console.log("untouched", await editAgain());
  type("my words");
  await written("fourth try");
  console.log("dismissed", await editAgain(), TEXT_EDITING.size, reviewDraft("edit:C1"), "/", reviewDraft("editbase:C1"));
  picked = "over";
  console.log("start over", await editAgain());
  type("my words");
  await written("fifth try");
  picked = "go";
  console.log("go on", await editAgain());
  console.log("asked once", await editAgain());
  await click({ textAct: "cancel", id: "C1" });
  console.log("base gone", reviewDraft("editbase:C1") === "");
  await editAgain();
  type("my words");
  await written("sixth try");
  const unsent = posts.length;
  await click({ textAct: "save", id: "C1" });
  console.log("not replaced", asked.length, posts.length - unsent, TEXT_EDITING.has("C1"), reviewDraft("edit:C1"), "/", reviewDraft("editbase:C1"));
  confirmed = true;
  // A further change while the question is open.
  const answerNow = askConfirm;
  askConfirm = async text => {
    mine.digest = "d10";
    await refreshConversation("412", null, true);
    return answerNow(text);
  };
  rewritten = { id: "C1", digest: "d9", html: "<p>my words</p>", body: "my words" };
  await click({ textAct: "save", id: "C1" });
  askConfirm = answerNow;
  console.log("replaced", asked.length, posts.length - unsent, last(), TEXT_EDITING.has("C1"));
  confirmed = false;
  await written("second try");

  const before = posts.length;
  await open("C1");
  await pick("delete", "C1");
  console.log("kept", asked.pop(), posts.length === before, timeline().includes("second try"));
  confirmed = true;
  await open("C1");
  await pick("delete", "C1");
  console.log("deleted", last(), timeline().includes("second try"));
  // Reactions, on a text the viewer may react to.
  Object.assign(theirs, { can: ["react"], reactions: [{ content: "THUMBS_UP", count: 2, mine: false }] });
  Object.assign(spam, { reactions: [{ content: "HEART", count: 5, mine: false }] });
  github.description = { id: "PR1", url: "u0", digest: "d0", html: "", can: ["react"], reactions: [] };
  await refreshConversation("412", null, true);
  const pills = html => [...html.matchAll(/data-text-act="react" data-id="(\w+)" data-reaction="(\w+)" aria-pressed="(\w+)"\s+aria-label="[^"]*, (\d+)"[^>]*?( disabled)?>/g)]
    .map(m => m.slice(1, 5).join(":") + (m[5] || "")).join();
  const smiles = html => [...html.matchAll(/data-text-act="smile" data-id="(\w+)"/g)].map(m => m[1]).join();
  TEXT_SHOWN.delete("C2");
  redrawReview("412");
  console.log("reactions", pills(timeline()), smiles(timeline()), smiles(el("pv-desc-body").innerHTML));
  await click({ textAct: "show", id: "C2" });
  console.log("cannot react", pills(timeline()).split(",")[0]);
  TEXT_EDITING.add("N1");
  redrawReview("412");
  console.log("while edited", pills(timeline()).includes("N1"));
  TEXT_EDITING.delete("N1");
  await click({ textAct: "smile", id: "N1" });
  console.log("picker", !el("text-menu").hidden, (menu().match(/data-reaction=/g) || []).length, menu().includes('aria-checked="true"'));
  await click({ textAct: "smile", id: "N1" });
  console.log("picker again", el("text-menu").hidden);
  await click({ textAct: "smile", id: "N1" });
  await open("N1");
  console.log("picker to menu", !el("text-menu").hidden, menu().includes("Copy link"), menu().includes("data-reaction"));
  await click({ textAct: "smile", id: "N1" });
  rewritten = { reactions: [{ content: "THUMBS_UP", count: 2, mine: false }, { content: "EYES", count: 1, mine: true }] };
  await pick("react", "N1", { reaction: "EYES" });
  console.log("reacted", last(), pills(timeline()).replace(/^C2[^,]*,/, ""), el("text-menu").hidden);
  reply = "GitHub did not take the reaction off it: no";
  // The read after a failure fails too, so what is drawn is what the failure left.
  const answers = fetch;
  fetch = (url, opts) => (opts && opts.method === "POST" ? answers(url, opts) : Promise.reject(new Error("offline")));
  await click({ textAct: "react", id: "N1", reaction: "EYES" });
  fetch = answers;
  console.log("reaction refused", toasts.pop(), JSON.parse(last())[1].act, pills(timeline()).includes("N1:EYES:true:1"));
  reply = null;
  rewritten = { reactions: [] };
  const sentSoFar = posts.length;
  click({ textAct: "react", id: "N1", reaction: "EYES" });
  const during = pills(timeline());
  await click({ textAct: "react", id: "N1", reaction: "EYES" });
  console.log("double", posts.length - sentSoFar, during.includes("N1:EYES:true:1 disabled"), pills(timeline()).includes("N1"));
  await open("N1");
  textClick({ target: { closest: () => null } });
  console.log("outside", el("text-menu").hidden);
  await open("N1");
  console.log("escape", textKey({ key: "Escape" }), el("text-menu").hidden, textKey({ key: "Escape" }));
})();
JS
    }
    OUT=$(draw_menu)
    expect "buttons 3 true" "each text GitHub gave a link has a menu, and one not on GitHub yet has none"
    expect "mine true copy,edit,reasons,delete true" "your own comment can be copied, edited, hidden and deleted, and Delete is red"
    expect "toggle true" "a second press closes the menu"
    expect "theirs copy" "a text you may not change only offers its link"
    expect "copied link u3 true" "Copy link copies the comment's link and closes the menu"
    expect "folded true false" "a hidden comment is folded, with its reason"
    expect "shown true true" "and can be unfolded"
    expect "spam menu copy,unhide" "a hidden comment offers Unhide"
    expect 'unhidden ["/api/pr/text",{"pr":"412","id":"C2","act":"unhide","digest":"d2"}] false true' "Unhide shows the comment again"
    expect "reasons true 7 true" "Hide asks why, with GitHub's reasons"
    expect 'hidden ["/api/pr/text",{"pr":"412","id":"C1","act":"hide","digest":"d1","reason":"OUTDATED"}] true false' "a hidden comment folds at once"
    expect "editing true true" "Edit opens the markdown in a box in place of the text"
    expect "empty bad: Write the comment first. 2" "an empty edit is not sent"
    expect "refused bad: GitHub did not edit it: no true" "a refused edit says why and keeps the text"
    expect 'edited ["/api/pr/text",{"pr":"412","id":"C1","act":"edit","digest":"d1","body":"second try"}] false true true' "an edit sends its text, then shows GitHub's and closes the box"
    expect "cancelled false true 4" "Cancel closes the box and forgets the text"
    expect "interrupted true" "an edit a reload interrupted comes back when Edit is pressed again"
    expect "untouched third try, asked 0" "an edit nothing was typed in starts from the comment as it is now"
    expect "dismissed undefined, asked 1 0 my words / third try" "a typed one asks once the comment changed, and backing out keeps the edit unopened"
    expect "start over fourth try, asked 2" "Start over starts from the comment"
    expect "go on my words, asked 3" "and Continue my edit keeps the typed text"
    expect "asked once my words, asked 3" "which is not asked about again"
    expect "base gone true" "and Cancel forgets what the edit started from"
    expect "not replaced 4 0 true my words / fifth try" "Update comment asks when the comment changed while its editor was open, and a no keeps the edit"
    expect 'replaced 5 1 ["/api/pr/text",{"pr":"412","id":"C1","act":"edit","digest":"d9","body":"my words"}] false' "and a yes sends the edit against the text asked about"
    expect "kept Delete this comment? This cannot be undone. true true" "Delete asks first, and a no deletes nothing"
    expect 'deleted ["/api/pr/text",{"pr":"412","id":"C1","act":"delete","digest":"d9"}] false' "a deleted comment goes at once"
    expect "reactions N1:THUMBS_UP:false:2 N1 PR1" "reactions show under a text, an empty description can get one, and a folded comment shows none"
    expect "cannot react C2:HEART:false:5 disabled" "reactions on a text you may not react to show, but cannot be pressed"
    expect "while edited false" "a text being edited shows none"
    expect "picker true 8 false" "the smiley lists GitHub's eight reactions"
    expect "picker again true" "and a second press closes the list"
    expect "picker to menu true true false" "the ⋯ button takes the place of an open list"
    expect 'reacted ["/api/pr/text",{"pr":"412","id":"N1","act":"react","digest":"d3","reason":"EYES"}] N1:THUMBS_UP:false:2,N1:EYES:true:1 true' "a pick adds your reaction and shows GitHub's counts"
    expect "reaction refused bad: GitHub did not take the reaction off it: no unreact true" "a refused one says why and stays as it was"
    expect "double 1 true false" "pressing your own takes it off, and a second press meanwhile sends nothing"
    expect "outside true" "a click elsewhere closes the menu"
    expect "escape true true false" "and so does Escape"
fi

section "who can be mentioned"

OUT=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC' 2>&1
import json
import types
from pullman import features, server
from pullman.providers import github as gh

sent, says = [], None
def fake(argv, timeout=None, stdin=None):
    sent.append(json.loads(stdin)["variables"])
    if isinstance(says, Exception):
        raise says
    return says
gh.run = fake
g = gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r"))
def answer(*nodes, more=False):
    return json.dumps({"data": {"repository": {"mentionableUsers": {"pageInfo": {"hasNextPage": more}, "nodes": nodes}}}})

says = answer({"login": "ann", "name": None, "avatarUrl": "https://avatars.githubusercontent.com/u/1"},
              {"login": "bo_corp", "name": "Bo", "avatarUrl": "https://elsewhere.example/x"}, more=True)
print("people", g.mentionable("b"), sent[-1])
for name, says in (("down", RuntimeError("no")), ("not json", "oops"), ("no repo", '{"data":{"repository":null}}')):
    print(name, g.mentionable(""))

def get(q, github=g):
    out = []
    h = server.BoardHandler.__new__(server.BoardHandler)
    h.server = types.SimpleNamespace(board=types.SimpleNamespace(github=github))
    h._json = lambda status, body: out.append((int(status), body))
    h._error = lambda status, text: out.append((int(status), text))
    server.BoardHandler.GET_ROUTES["/api/mentionable"](h, q)
    return out[0]
says = answer()
print("route", get({}), sent[-1]["typed"] == "")
before = len(sent)
print("odd", get({"q": ["a b"]}), get({"q": ["a" * 40]})[0], len(sent) == before)
says = RuntimeError("no")
print("route down", get({"q": ["a"]}), get({}, None)[0])
print("gated", features.ROUTE_FEATURES["/api/mentionable"])
PYSRC
)
expect "people {'people': [{'login': 'ann', 'name': '', 'avatar': 'https://avatars.githubusercontent.com/u/1'}, {'login': 'bo_corp', 'name': 'Bo', 'avatar': ''}], 'more': True} {'owner': 'o', 'name': 'r', 'typed': 'b'}" \
    "GitHub is asked for the typed part, and a picture from another host is dropped"
for failure in "down" "not json" "no repo"; do expect "$failure None" "no list when GitHub's answer is: $failure"; done
expect "route (200, {'ok': True, 'people': [], 'more': False}) True" "nothing typed asks for everyone"
expect "odd (400, 'q must be part of a GitHub login') 400 True" "what cannot be in a login is refused before GitHub is asked"
expect "route down (502, 'GitHub did not answer') 502" "a failure says so"
expect "gated github" "the route needs a repository"

section "completing a name"

if have node "the page cannot be drawn"; then
    draw_people() {
        page_js - 2>&1 <<'JS'
STATE = makeFixture(false);
STATE.project.viewer = "me";
const settle = (ms = 5) => new Promise(done => setTimeout(done, ms));
const fire = (type, ev) => document.listeners[type].forEach(f => f(ev));
let asked = [], answers = {};
fetch = async url => {
  const q = new URL(url, "http://x").searchParams.get("q");
  asked.push(q);
  const people = answers[q];
  return { ok: !!people, status: people ? 200 : 502, json: async () => people };
};
const person = (login, name = "") => ({ login, name, avatar: "" });
let box;
const open = key => {
  box = document.createElement("textarea");
  box.matches = sel => sel === "textarea.pvta";
  box.dataset.pvrDraft = key;
  document.activeElement = box;
};
// Types `text`, with the caret at `|` or at the end.
const type = text => {
  const at = text.indexOf("|");
  box.value = text.replace("|", "");
  box.setSelectionRange(at < 0 ? box.value.length : at, at < 0 ? box.value.length : at);
  fire("input", { target: box });
  return settle();
};
const press = (key, more = {}) => {
  let took = 0;
  // The other listeners run after this captured one, and not at all once it takes the key.
  peopleKey({ key, target: box, preventDefault() { took += 1; }, stopPropagation() { took += 1; }, ...more });
  return took === 2;
};
const rows = () => (el("people").hidden ? "closed" : [...el("people").innerHTML.matchAll(/data-login="([^"]*)" aria-selected="(\w+)"/g)]
  .map(m => (m[2] === "true" ? "*" : "") + m[1]).join(" "));
const reset = (all, conv = null) => {
  hidePeople();
  PEOPLE_FOUND.clear();
  Object.assign(PEOPLE_READ, { failed: 0 });
  asked = [];
  answers = { "": { more: false, people: all } };
  PR_CONV.set("7", { data: conv });
};
const said = (author, bot = false) => ({ kind: "comment", author, bot });
(async () => {
  PRVIEW = "7";
  open("new:7");
  reset([person("ann"), person("bob")]);
  for (const text of ["@", "hi @", "hi\n@", "(@", "@|nn", "@an", "@AN", "a@", "a.b/@", "@an ", "@ann/", "`@", "```\n@", "```\n```\n@", "@x"]) {
    await type(text);
    console.log("typed", JSON.stringify(text), rows());
  }
  box.value = "@an";
  box.setSelectionRange(0, 3);
  settlePeople();
  console.log("selected", rows(), asked.length);

  const comments = [{ author: "Cy", bot: false }, { author: "ghost", bot: false }];
  reset([person("me", "Cyd Me"), person("zed", "Ann Cyr"), person("macy"), person("cy", "Cy Low"), person("cyan"), person("dé", "Renée <b>")],
    { author: "dev", bot: false, reviewers: [{ author: "cy team" }], timeline: [said("cybot", true), said("copilot-cy", true),
      { kind: "commit", author: "cy git" }, { kind: "thread", comments }] });
  await type("@");
  console.log("all", rows());
  await type("@cy");
  console.log("order", rows());
  await type("@renee");
  console.log("accents", rows(), el("people").innerHTML.includes("Renée &lt;b&gt;"));

  reset([person("ann"), person("anton"), person("andy")]);
  await type("@an");
  const steps = ["ArrowDown", "ArrowDown", "ArrowDown", "ArrowUp"].map(k => press(k) && rows());
  console.log("steps", steps.join(", "));
  console.log("left alone", press("Enter", { isComposing: true }), press("Enter", { keyCode: 229 }), press("Enter", { metaKey: true }), press("a"), rows());
  await type("@and");
  console.log("typed on", rows());
  for (const [text, key] of [["(@an| now", "Enter"], ["@a|nx!", "Tab"]]) {
    await type(text);
    console.log("took", press(key), JSON.stringify(box.value), box.selectionStart, rows(), REVIEW_DRAFTS.get("mintkite/rocket#new:7") === box.value);
  }
  await type("@an");
  el("people").dispatchEvent({ type: "mousedown", button: 0, preventDefault() {}, target: { closest: () => ({ dataset: { login: "andy" } }) } });
  console.log("clicked", JSON.stringify(box.value));
  console.log("closed keys", press("Enter"), press("Escape"));

  await type("@a");
  REVIEW_POP.number = "7"; REVIEW_POP.open = true;
  console.log("escape", press("Escape"), rows(), REVIEW_POP.open);
  await type("@an");
  console.log("stays closed", rows());
  await type("");
  await type("@an");
  console.log("again", rows());

  // A redraw puts another box under the caret.
  const old = box;
  open("new:7");
  Object.assign(box, { value: old.value });
  box.setSelectionRange(3, 3);
  fire("focusout", {});
  await settle();
  console.log("redrawn", rows());
  document.activeElement = null;
  fire("focusout", {});
  await settle();
  console.log("left", rows());
  for (const key of ["reply:T", "line:7:a:RIGHT:1", "review:7"]) { open(key); await type("@an"); console.log("box", key, rows()); }
  closePRView();
  console.log("view closed", rows());

  // A cut list asks again for what is typed, once it rests, and once for each text.
  PRVIEW = "7";
  open("new:7");
  reset([person("ann")], { author: "dev", timeline: [] });
  answers[""].more = true;
  answers.zoe = { more: false, people: [person("zoe"), person("zoey")] };
  for (const text of ["@", "@z", "@zo", "@zoe"]) await type(text);
  await settle(PEOPLE_WAIT_MS + 50);
  console.log("cut", asked.join(), rows());
  await type("@zoey");
  await settle(PEOPLE_WAIT_MS + 50);
  console.log("known", asked.length, rows());

  reset([], { author: "dev", timeline: [] });
  answers = {};
  await type("@");
  await type("@d");
  console.log("down", asked.length, rows());
})();
JS
    }
    OUT=$(draw_people)
    for text in '"@" *ann bob' '"hi @" *ann bob' '"hi\n@" *ann bob' '"(@" *ann bob' '"@|nn" *ann bob' '"@an" *ann' '"@AN" *ann' '"```\n```\n@" *ann bob'; do
        expect "typed $text" "the list opens on $text"
    done
    for text in '"a@"' '"a.b/@"' '"@an "' '"@ann/"' '"`@"' '"```\n@"' '"@x"'; do
        expect "typed $text closed" "and not on $text"
    done
    expect "selected closed 1" "a selection closes it, and a small repository is read once"
    expect "all *dev cy cybot zed macy" "nothing typed lists five, the conversation's people first"
    expect "order *cy cybot cyan zed me" "a login comes before a name, you come last among equals, and git names, teams and ghost are left out"
    expect "accents *dé true" "a name matches without its accents and is escaped"
    expect "steps ann *anton andy, ann anton *andy, *ann anton andy, ann anton *andy" "the arrows move and wrap"
    expect "left alone false false false false ann anton *andy" "other keys and an IME go to the text"
    expect "typed on *andy" "typing on picks the best match again"
    expect 'took true "(@ann  now" 6 closed true' "Enter completes inside a text and the draft is kept"
    expect 'took true "@ann !" 5 closed true' "Tab replaces the whole word"
    expect 'clicked "@andy "' "a click completes"
    expect "closed keys false false" "a closed list takes no key"
    expect "escape true closed true" "Escape closes the list and not the popover under it"
    expect "stays closed closed" "and typing on leaves it closed"
    expect "again *ann anton andy" "until the next @"
    expect "redrawn *ann anton andy" "a redraw keeps it open"
    expect "left closed" "leaving the box closes it"
    for box in "reply:T" "line:7:a:RIGHT:1" "review:7"; do expect "box $box *ann anton andy" "it works in $box"; done
    expect "view closed closed" "closing the view closes it"
    expect "cut ,zoe *zoe zoey" "a large repository is asked once typing rests"
    expect "known 2 *zoey" "and not again for what a full answer holds"
    expect "down 1 *dev" "without GitHub the conversation's people are still offered"
fi

finish
