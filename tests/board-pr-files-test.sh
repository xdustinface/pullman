#!/usr/bin/env bash
# Guard the PR view's Files changed tab: GitHub's files are read with their patches
# and Viewed state, cached per head and base, and a Viewed tick goes back when GitHub refuses it.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

expect() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

section "what is asked of GitHub"

out=$(PYTHONPATH="$BOARD" python3 - <<'PYSRC'
import json
from pullman.providers import github as gh

calls = []
FAIL = False
GONE = False
HEAD = "abc"
BASE = "old"
PUSHED = None
def fake(argv, timeout=None):
    global HEAD
    calls.append(argv)
    if FAIL:
        raise RuntimeError("gh is down")
    if "--paginate" in argv:
        HEAD = PUSHED or HEAD
        return "\n".join(json.dumps(r, ensure_ascii=False) for r in [
            {"filename": "src/a.rs", "previous_filename": None, "status": "modified",
             "additions": 2, "deletions": 1, "patch": "@@ -1 +1,2 @@\n-a\n+b\u0085\n+c"},
            {"filename": "logo.png", "previous_filename": "old.png", "status": "renamed",
             "additions": 0, "deletions": 0},
        ]) + "\n"
    query = next(a for a in argv if a.startswith("query="))
    if "mutation" in query:
        return json.dumps({"data": {}})
    if GONE:
        return json.dumps({"data": {"repository": {"pullRequest": None}}})
    after = any(a.startswith("after=") for a in argv)
    node = {"path": "logo.png", "viewerViewedState": "UNVIEWED"} if after else {"path": "src/a.rs", "viewerViewedState": "VIEWED"}
    return json.dumps({"data": {"repository": {"pullRequest": {"id": "PR_1", "headRefOid": HEAD, "baseRefOid": BASE,
        "files": {"pageInfo": {"hasNextPage": not after, "endCursor": "CUR"}, "nodes": [node]}}}}})
gh.run = fake

class Cfg:
    repo = "o/r"
    author = None

g = gh.GitHubPRProvider(Cfg())
got = g.files("7", "abc")
print("files", [(f["path"], f["status"], f["additions"], f["deletions"], f["viewed"], f["previous"]) for f in got["files"]])
print("patch", "\u0085" in got["files"][0]["patch"], got["files"][1]["patch"])
print("head", got["head"], got["id"])
asks = [c for c in calls if "graphql" in c]
print("paged", len(asks), "after=CUR" in asks[-1], "number=7" in asks[-1])
asked = len(calls)
g.files("7", "abc")
print("cached", len(calls) == asked)
g.files("7", "def")
print("moved", len(calls) > asked)

g.set_viewed("7", "logo.png", True)
m = calls[-1]
print("mark", "markFileAsViewed" in next(a for a in m if a.startswith("query=")), "id=PR_1" in m, "path=logo.png" in m)
print("cache", [f["viewed"] for f in g._files["7"]["files"]])
g.set_viewed("7", "src/a.rs", False)
print("unmark", "unmarkFileAsViewed" in next(a for a in calls[-1] if a.startswith("query=")), [f["viewed"] for f in g._files["7"]["files"]])

asked = len(calls)
got = g.files("7", "abc", fresh=True)
print("fresh", [f["viewed"] for f in got["files"]], not any("--paginate" in c for c in calls[asked:]), got is g._files["7"])
BASE = "main"
paginated = lambda: sum("--paginate" in c for c in calls)
asked = paginated()
g.files("7", "abc", fresh=True)
moved = paginated() - asked
g.files("7", "abc", fresh=True)
print("retargeted", moved, paginated() - asked)
FAIL = True
print("stale", g.files("7", "abc", fresh=True) is g._files["7"])
g = gh.GitHubPRProvider(Cfg())
print("failed", g.files("7", "abc"), len(g._files))
FAIL = False
PUSHED = "new"
print("pushed", g.files("7", "abc")["head"], g.files("7", "new")["head"])
g = gh.GitHubPRProvider(Cfg())
g.set_viewed("7", "src/a.rs", True)
print("unread", "id=PR_1" in calls[-1], "path=src/a.rs" in calls[-1], len(g._files))
GONE = True
try:
    g.set_viewed("8", "src/a.rs", True)
except RuntimeError as exc:
    print("gone", exc)
PYSRC
)
echo "$out" | contains "^files \[('src/a.rs', 'modified', 2, 1, True, None), ('logo.png', 'renamed', 0, 0, False, 'old.png')\]" \
    && pass "each file carries its status, counts, rename and GitHub's Viewed state" || fail "files: $out"
echo "$out" | contains "^patch True None" \
    && pass "a patch keeps a raw U+0085, and a file GitHub cannot diff has no patch" || fail "patch: $out"
echo "$out" | contains "^head abc PR_1" && echo "$out" | contains "^paged 2 True True" \
    && pass "the Viewed state is read a page at a time with the cursor" || fail "paged: $out"
echo "$out" | contains "^cached True" && echo "$out" | contains "^moved True" \
    && pass "the files are read again once the head moves" || fail "cache: $out"
echo "$out" | contains "^mark True True True" && echo "$out" | contains "^cache \[True, True\]" \
    && pass "a tick marks the file viewed on GitHub and in the cache" || fail "mark: $out"
echo "$out" | contains "^unmark True \[False, True\]" \
    && pass "an untick unmarks it" || fail "unmark: $out"
echo "$out" | contains "^fresh \[True, False\] True True" \
    && pass "a fresh read takes GitHub's Viewed state again and keeps the patches" || fail "fresh: $out"
echo "$out" | contains "^retargeted 1 1" \
    && pass "a fresh read takes the patches again once the base moves, and only once" || fail "retargeted: $out"
echo "$out" | contains "^stale True" \
    && pass "a fresh read GitHub does not answer keeps the cached ticks" || fail "stale: $out"
echo "$out" | contains "^failed None 0" \
    && pass "a failed read answers None and caches nothing" || fail "failed: $out"
echo "$out" | contains "^pushed abc new" \
    && pass "a push during the read leaves the files under the old head" || fail "pushed: $out"
echo "$out" | contains "^unread True True 0" \
    && pass "a Viewed tick after a board restart reads the pull request's id first" || fail "unread: $out"
echo "$out" | contains "^gone gh returned no pull request #8" \
    && pass "a tick on a pull request GitHub does not return is refused" || fail "gone: $out"

section "a patch GitHub's file list leaves out"

# `gh` answers with a raw diff made by git, so its headers and quoting are the real ones.
D="$PULLMAN_TEST_HOME/large-diff"
git init -q -b main "$D"
mkdir "$D/src"
printf 'one\ntwo\n' >"$D/src/big file.rs"
printf 'one\ntwo\nthree\nfour\n' >"$D/old.rs"
printf 'gone\n' >"$D/gone.rs"
printf 'a\n' >"$D/café.rs"
printf 'a\n' >"$D/latin.c"
printf 'a\n' >"$D/short.rs"
printf 'a\n' >"$D/huge.json"
git -C "$D" add -A
git -C "$D" commit -qm base
printf 'one\n-- 2\n++ 3\n' >"$D/src/big file.rs"
git -C "$D" mv old.rs new.rs
printf 'five\n' >>"$D/new.rs"
git -C "$D" rm -q gone.rs
printf 'b\n' >"$D/café.rs"
printf 'caf\351\rx\r\n' >"$D/latin.c"
printf 'b\n' >"$D/short.rs"
python3 -c 'print("x" * 1_000_001)' >"$D/huge.json"
printf '\0\1' >"$D/logo.png"
git -C "$D" add -A
git -C "$D" commit -qm head
out=$(PYTHONPATH="$BOARD" DIFF_REPO="$D" python3 - <<'PYSRC'
import json, os, types
from pullman.providers import github as gh, run

ROWS = [("src/big file.rs", 2, 1), ("new.rs", 1, 0), ("gone.rs", 0, 1), ("café.rs", 1, 1), ("latin.c", 1, 1),
        ("short.rs", 9, 1), ("huge.json", 1, 1), ("logo.png", 0, 0)]
GIVEN = {"filename": "given.rs", "status": "modified", "additions": 1, "deletions": 0, "patch": "@@ -0,0 +1 @@\n+x"}
asks = []
down = True
large = True
def fake(argv, timeout=None, exact=False):
    if "--paginate" in argv:
        asks.append("files")
        rows = [{"filename": p, "status": "modified", "additions": a, "deletions": d} for p, a, d in ROWS] if large else []
        return "\n".join(json.dumps(r) for r in [GIVEN, *rows])
    if "graphql" in argv:
        return json.dumps({"data": {"repository": {"pullRequest": {"id": "PR_1", "headRefOid": "h1", "baseRefOid": "b1",
            "files": {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": []}}}}})
    asks.append(argv[-1])
    if down:
        raise RuntimeError("gh is down")
    return run(["git", "-C", os.environ["DIFF_REPO"], "diff", "-M", "HEAD~", "HEAD"], timeout=timeout, exact=exact)
gh.run = fake

g = gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r"))
patches = lambda got: {f["path"]: f["patch"] for f in got["files"]}
got = patches(g.files("7", "h1"))
print("down", len(got), [p for p, patch in got.items() if patch])
down = False
g.files("7", "h1")
print("held", asks)
got = patches(g.files("7", "h1", fresh=True))
print("again", asks[2:])
g.files("7", "h1", fresh=True)
print("once", len(asks))
for path, patch in got.items():
    print("patch", path, json.dumps(patch, ensure_ascii=False))
large = False
asks.clear()
gh.GitHubPRProvider(types.SimpleNamespace(repo="o/r")).files("7", "h1")
print("small", asks)
PYSRC
)
OUT=$out
expect "down 9 ['given.rs']" "a failed second read still lists every file"
expect "held ['files', 'repos/o/r/compare/b1...h1']" "the cached files are not read again for it on a poll"
expect "again ['repos/o/r/compare/b1...h1']" "opening the tab again tries the missing patches alone"
expect "once 3" "and no more once GitHub has answered"
expect "small ['files']" "a pull request with every patch makes no second read"
expect 'patch given.rs "@@ -0,0 +1 @@\n+x"' "a patch GitHub gave is kept"
expect 'patch src/big file.rs "@@ -1,2 +1,3 @@\n one\n-two\n+-- 2\n+++ 3"' "a large file gets its patch, its name with a space and lines that look like headers too"
expect 'patch new.rs "@@ -2,3 +2,4 @@ one\n two\n three\n four\n+five"' "a renamed file shows its edit alone"
expect 'patch gone.rs "@@ -1 +0,0 @@\n-gone"' "a deleted file is found by its old path"
expect 'patch café.rs "@@ -1 +1 @@\n-a\n+b"' "a path git quotes is matched"
expect 'patch latin.c "@@ -1 +1 @@\n-a\n+caf�\rx\r"' "bytes that are not UTF-8 are replaced and carriage returns kept"
expect "patch short.rs null" "a patch that does not match GitHub's line counts is not shown"
expect "patch huge.json null" "a patch too long for the page stays on GitHub"
expect "patch logo.png null" "a binary file has none"

section "the tab"

# A read left pending would hold `PR_FILES.loading` and block every later one.
grep -q 'await fetchWithin(`${API}pr-files?' "$PAGE_SRC" &&
    ! grep -q 'await fetch(`${API}pr-files?' "$PAGE_SRC" \
    && pass "the files read gives up after a bound, so a later one goes out" \
    || fail "the files read can wait forever on a request the web view never settles"

if have node "the page cannot be drawn"; then
	OUT=$(page_js - 2>&1 <<'JS'
const rows = parsePatch("@@ -3,3 +3,3 @@ fn main() {\n ctx\n-old\n+new\n\\ No newline at end of file\n");
console.log("rows", rows.map(r => `${r.type}:${r.old ?? "-"}/${r.new ?? "-"}`).join(" "), rows[0].context);
console.log("pairs", splitPairs(parsePatch("@@ -1,3 +1,2 @@\n-a\n-b\n+c\n d")).map(p => [p.l, p.r].map(r => (r ? (r.type === "hunk" ? "hunk" : r.text) : "_")).join("|")).join(" "));
console.log("hl", highlightLine('let x = "<b>"; // done', "a.rs"));
console.log("hash", highlightLine("x = 1  # note", "a.py"));
console.log("deref", highlightLine("    *entry = Entry::new(now);", "a.rs"));
console.log("star", [" * Returns the entry.", " */", " *"].map(t => highlightLine(t, "a.c")).join(" | "));
console.log("life", highlightLine("fn f<'a>(x: &'a str) -> char { '\\'' }", "a.rs"));
// Each removed and added line with its marked stretches in brackets, as GitHub marked them.
const words = patch => parsePatch(`@@ -1 +1 @@\n${patch}`).slice(1)
  .map(r => (r.marks || []).reduceRight((t, [s, e]) => `${t.slice(0, s)}[${t.slice(s, e)}]${t.slice(e)}`, r.text)).join(" / ");
console.log("words", words("-asgiref >= 3.12.1\n+asgiref >= 3.14"));
console.log("short", words("-BOOST_CHECK(govman.GetOrphanVoteObjectHashes().empty());\n+BOOST_CHECK_EQUAL(StoredOrphanCount(govman), 0U);"));
console.log("kept", words('-i2c_bus = of_get_child_by_name(dev->of_node, "i2c");\n+fwnode = device_get_named_child_node(dev, "i2c");'));
console.log("split", words("-sessions on macOS and Windows offer\n+sessions on macOS, Windows, and Linux offer"));
console.log("spaces", words("-map_doc,       \t/* tp_doc */\n+map_new__doc__,\t/* tp_doc */"));
console.log("blocks", words("-a x\n-b x\n+a y\n+b y\n c\n-d x\n+d y\n+e y"));
const long = parsePatch(`@@ -1 +1 @@\n-x ${"a b ".repeat(300)}.\n+x ${"b a ".repeat(300)}.`);
console.log("long", long.slice(1).map(r => JSON.stringify(r.marks)).join(" "));
console.log("marked", highlightLine('let x = "<b>"; // done', "a.rs", [[9, 12], [15, 20]]));
console.log("mdmarked", highlightLine("# use `a b` here", "a.md", [[8, 13]]));
console.log("order", ["b.txt", "src/z.rs", "a/b/c.rs", "a/a.rs"].map(p => ({ path: p })).sort(fileTreeOrder).map(f => f.path).join(" "));
console.log("cased", ["foo/a", "Foo/b", "foo/c"].map(p => ({ path: p })).sort(fileTreeOrder).map(f => f.path).join(" "));
PR_FILES = { number: "0" };
const treeRows = (...paths) => [...fileTreeHTML(paths.map(path => ({ path, additions: 1, deletions: 0 })).sort(fileTreeOrder))
  .matchAll(/--d:(\d+)"[^]*?class="nm">([^]*?)<\/(?:div|button)>/g)].map(m => `${m[1]}:${m[2].replace(/<span class="pvtstat"[^]*/, "").replace(/<[^>]*>/g, "")}`).join(" ");
console.log("tree", treeRows("android/app/src/A.kt", "android/app/src/ui/B.kt", ".github/workflows/ci.yml", "docs/a/x.md", "docs/b/y.md", "top.txt"));
FILES_UI.filter = "b.kt";
console.log("filtered", treeRows("android/app/src/A.kt", "android/app/src/ui/B.kt"));
FILES_UI.filter = "";
const closedTree = ["android/app/src/A.kt", "android/app/src/ui/B.kt", "docs/a/x.md", "docs/b/y.md", "top.txt"];
FILES_UI.closed = new Set(["android/app/src", "docs/a"]);
console.log("shut", treeRows(...closedTree));
console.log("expanded", [...fileTreeHTML(closedTree.slice(0, 3).map(path => ({ path })))
  .matchAll(/data-path=\x22([^\x22]*)[^>]*aria-expanded=\x22(\w+)/g)].map(m => `${m[1]}=${m[2]}`).join(" "));
FILES_UI.filter = "x.md";
console.log("closedfiltered", treeRows(...closedTree));
FILES_UI.filter = "";
resetFilesUI("1");
console.log("reopened", FILES_UI.closed.size);
PR_FILES = { number: "1" };
FILES_UI.mode = "unified";
const card = (path, text) => fileCard({ path, status: "modified", additions: 1, deletions: 0, patch: text, rows: parsePatch(text) })
  .replace(/<header[^]*<\/header>/, "").replace(/<[^>]*>/g, "").trim();
console.log("big", card("a.rs", `@@ -0,0 +1,401 @@\n${"+x\n".repeat(401)}`), "|", card("a.json", `@@ -0,0 +1 @@\n+${"x".repeat(100001)}`), "|",
  card("b.rs", "@@ -0,0 +1 @@\n+x").includes("A large diff"));
console.log("tips", [...fileTreeHTML([{ path: 'a/<b>/"c"/x.md' }, { path: "a/d/y.md" }]).matchAll(/class="pvtr dir open"[^>]*? title="([^"]*)"/g)].map(m => m[1]).join(" "));

STATE = makeFixture(false);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
const toasts = [];
toast = (text, undo, bad) => toasts.push([text, !!bad]);
let viewedReply = { ok: false, status: 502, body: { error: "GitHub did not mark docs/a.md viewed: gh is down" } };
const replies = [];
const posts = [];
const urls = [];
let imgViewed = false;
let filesDown = false;
let held = null;
const patch = "@@ -1,2 +1,2 @@\n-a\n+b\n c";
fetch = async (url, opts) => {
  urls.push(url);
  if (url.startsWith("/api/pr-files") && filesDown) return { ok: false, status: 502, json: async () => ({ error: "gh is down" }) };
  if (url.startsWith("/api/pr-files")) return { ok: true, status: 200, json: async () => ({ ok: true, head: "h1", files: [
    { path: "src/x.rs", status: "modified", additions: 1, deletions: 1, viewed: false, patch },
    { path: "docs/a.md", status: "modified", additions: 1, deletions: 1, viewed: true, patch },
    { path: "img.png", status: "added", additions: 0, deletions: 0, viewed: imgViewed, patch: null },
  ] }) };
  if (url === "/api/pr/viewed") {
    posts.push(JSON.parse(opts.body));
    await held;
    const reply = replies.shift() || viewedReply;
    return { ok: reply.ok, status: reply.status, json: async () => reply.body };
  }
  return { ok: false, status: 404, json: async () => ({}) };
};
(async () => {
  PRVIEW = "412";
  el("pv-device").options = [];
  const pr = prByNumber("412");
  pr.head_sha = "h1";
  // Opening the view reads the files, so the count shows before the tab does.
  renderPRView();
  await new Promise(done => setTimeout(done, 10));
  console.log("read", PR_FILES.files.map(f => f.path).join(" "), [...FILES_UI.fold].join(" "), el("pv-count-files").textContent);
  // A file ticked on github.com since: opening the tab reads the ticks again.
  imgViewed = true;
  showPRTab("files");
  const html = el("pv-files").innerHTML;
  console.log("drawn", html.includes("1 of 3 files viewed"), html.includes("binary or too large"), (html.match(/class="pvfile folded"/g) || []).length);
  await new Promise(done => setTimeout(done, 10));
  console.log("fresh", urls.includes("/api/pr-files?number=412&fresh=1"), PR_FILES.files.find(f => f.path === "img.png").viewed, FILES_UI.fold.has("img.png"));
  await setFileViewed("docs/a.md", false);
  console.log("refused", JSON.stringify(posts[0]), PR_FILES.files.find(f => f.path === "docs/a.md").viewed, FILES_UI.fold.has("docs/a.md"), JSON.stringify(toasts));
  viewedReply = { ok: true, status: 200, body: { ok: true } };
  await setFileViewed("src/x.rs", true);
  console.log("ticked", PR_FILES.files.find(f => f.path === "src/x.rs").viewed, FILES_UI.fold.has("src/x.rs"));
  // GitHub answers the read with the ticks from before this one, then refuses this one.
  let release;
  held = new Promise(done => { release = done; });
  viewedReply = { ok: false, status: 502, body: { error: "gh is down" } };
  showPRTab("files");
  const late = setFileViewed("img.png", false);
  await new Promise(done => setTimeout(done, 10));
  const imgTick = () => PR_FILES.files.find(f => f.path === "img.png").viewed;
  console.log("raced", !!PR_FILES.loading, imgTick());
  release();
  await late;
  console.log("undone", imgTick(), FILES_UI.fold.has("img.png"));
  // The other order: the read starts while the tick is still being posted.
  held = new Promise(done => { release = done; });
  viewedReply = { ok: true, status: 200, body: { ok: true } };
  const early = setFileViewed("img.png", false);
  showPRTab("files");
  await new Promise(done => setTimeout(done, 10));
  console.log("posting", !!PR_FILES.loading, imgTick());
  release();
  await early;
  showPRTab("files");
  await new Promise(done => setTimeout(done, 10));
  console.log("settled", imgTick());
  // GitHub clears the tick, as it does when a push changes the file.
  imgViewed = false;
  showPRTab("files");
  await new Promise(done => setTimeout(done, 10));
  console.log("cleared", imgTick(), FILES_UI.fold.has("img.png"));
  // A read that fails after a good one, with a viewed file unfolded by hand.
  FILES_UI.fold.delete("docs/a.md");
  filesDown = true;
  await refreshPRFiles(pr, true);
  const shows = text => el("pv-files").innerHTML.includes(text);
  console.log("down", shows("1 of 3 files viewed"), shows("gh is down"), PR_FILES.head);
  filesDown = false;
  FETCHED_AT -= 61;
  await refreshPRFiles(pr);
  console.log("back", shows("gh is down"), FILES_UI.fold.has("docs/a.md"));
  // Ticked and unticked again before GitHub answered the first.
  const taken = { ok: true, status: 200, body: { ok: true } };
  const down = { ok: false, status: 502, body: { error: "gh is down" } };
  const tickTwice = async (...answers) => {
    replies.push(...answers);
    held = new Promise(done => { release = done; });
    const from = posts.length;
    const both = [setFileViewed("img.png", true), setFileViewed("img.png", false)];
    await new Promise(done => setTimeout(done, 10));
    const sent = posts.length - from;
    release();
    await Promise.all(both);
    return [sent, posts.length - from, imgTick()].join();
  };
  console.log("twice", await tickTwice(down, down), await tickTwice(down, taken), await tickTwice(taken, down));
  const before = PR_FILES;
  await refreshPRFiles(pr);
  console.log("kept", PR_FILES === before);
  // A commit made in the worktree while the tab shows: a poll says it is not in the diff.
  const pane = el("pv-files");
  const parts = { ".pvdiffs": document.createElement("div"), ".pvftop": document.createElement("div") };
  pane.querySelector = sel => parts[sel] || null;
  const notice = () => parts[".pvftop"].innerHTML.includes("is not pushed, so it is not in this diff");
  pr.local_head = pr.remote_head = { sha: "h1" };
  renderPRView();
  const quiet = !notice();
  const drawnDiffs = pane.innerHTML;
  pr.local_head = { sha: "h1local" };
  renderPRView();
  console.log("unpushed", quiet, notice(), pane.innerHTML === drawnDiffs);
  // A full redraw replaces both scrolling boxes, so their scroll has to be carried over.
  let boxes;
  const rebuild = () => {
    boxes = { ".pvdiffs": document.createElement("div"), ".pvtreelist": document.createElement("div") };
    // A folded card is 40px high and an open one 2000px, in a column that starts at 500px.
    let at = 500;
    const cards = PR_FILES.files.map(f => {
      const offsetHeight = FILES_UI.fold.has(f.path) ? 40 : 2000;
      at += offsetHeight;
      return { dataset: { file: f.path }, offsetTop: at - offsetHeight, offsetHeight };
    });
    Object.assign(boxes[".pvdiffs"], { offsetTop: 500, querySelectorAll: () => cards });
  };
  rebuild();
  pane.querySelector = sel => boxes[sel] || null;
  Object.defineProperty(pane, "innerHTML", { configurable: true, get: () => "", set: rebuild });
  boxes[".pvdiffs"].scrollTop = 30;
  boxes[".pvtreelist"].scrollTop = 70;
  renderPRFiles(true);
  console.log("scroll", boxes[".pvdiffs"].scrollTop, boxes[".pvtreelist"].scrollTop);
  // A folder click redraws the tree alone, so the diffs keep their scroll.
  const clickDir = path => pane.dispatchEvent({ type: "click", target: { closest: () => ({ dataset: { pvf: "dir", path } }) } });
  const diffsBox = boxes[".pvdiffs"];
  clickDir("docs");
  const shut = boxes[".pvtreelist"].innerHTML;
  clickDir("docs");
  // Under a filter every folder is open, so a click must not close one for later.
  FILES_UI.filter = "a";
  redrawTree(pane);
  clickDir("docs");
  const filtered = FILES_UI.closed.size === 0 && /data-path="docs"[^>]*disabled/.test(boxes[".pvtreelist"].innerHTML);
  FILES_UI.filter = "";
  redrawTree(pane);
  console.log("dirclick", !shut.includes("a.md"), boxes[".pvtreelist"].innerHTML.includes("a.md"), boxes[".pvdiffs"] === diffsBox, diffsBox.scrollTop, filtered);
  // src/x.rs starts at 40px, below the folded docs/a.md.
  const toggleFold = path => pane.dispatchEvent({ type: "click", target: { closest: () => ({ dataset: { pvf: "fold", path } }) } });
  const foldedFrom = async (scrollTop, fold) => {
    FILES_UI.fold = new Set(["docs/a.md", "img.png"]);
    renderPRFiles(true);
    boxes[".pvdiffs"].scrollTop = scrollTop;
    await fold();
    return boxes[".pvdiffs"].scrollTop;
  };
  console.log("folded", await foldedFrom(1900, () => toggleFold("src/x.rs")), await foldedFrom(1900, () => setFileViewed("src/x.rs", true)),
    await foldedFrom(10, () => toggleFold("src/x.rs")), await foldedFrom(2050, () => toggleFold("src/x.rs")));
  Object.defineProperty(pane, "innerHTML", { configurable: true, writable: true, value: "" });
  delete pane.querySelector;
  // A read that ends after the view closed still settles, so reopening it is not stuck.
  pr.head_sha = "h2";
  const reading = refreshPRFiles(pr);
  PRVIEW = null;
  await reading;
  console.log("closed", !!PR_FILES.loading, PR_FILES.files.length);
  // That read asked for h2 and GitHub answered h1, so a poll asks again only after a minute.
  const asks = urls.length;
  await refreshPRFiles(pr);
  const waited = urls.length === asks;
  FETCHED_AT -= 61;
  await refreshPRFiles(pr);
  const retried = urls.length === asks + 1;
  pr.head_sha = "h3";
  await refreshPRFiles(pr);
  console.log("ahead", waited, retried, urls.length === asks + 2);
  // A pull request the board has not read never shows the files of the one viewed before.
  PRVIEW = "999999";
  renderPRFiles(true);
  console.log("unknown", pane.innerHTML.includes("not in the board's current read"), pane.innerHTML.includes("docs/a.md"));
  STATE.panels.github.error = null;
  STATE.panels.github.data.loading = true;
  renderPRFiles(true);
  console.log("pending", /class="ghwait"/.test(pane.innerHTML), pane.innerHTML.includes("current read"));
  STATE.panels.github.error = "gh: not logged in";
  renderPRFiles(true);
  console.log("failed", /class="ghwait"/.test(pane.innerHTML), pane.innerHTML.includes("current read"));
})();
JS
)
	expect "rows hunk:-/- ctx:3/3 del:4/- add:-/4 fn main() {" "a patch parses to rows with both line numbers, the no-newline marker dropped"
	expect "pairs hunk|hunk a|c b|_ d|d" "the split view pairs removed lines with added ones"
	expect 'hl <span class="hl-kw">let</span> x = <span class="hl-str">&quot;&lt;b&gt;&quot;</span>; <span class="hl-com">// done</span>' \
		"a line is escaped, with its keywords, strings and comments coloured"
	expect 'hash x = <span class="hl-num">1</span>  <span class="hl-com"># note</span>' "a Python file's comments start with #"
	expect 'deref     *entry = <span class="hl-ty">Entry</span>::<span class="hl-kw">new</span>(now);' "a line opening with a dereference is code, not a comment"
	expect 'star <span class="hl-com"> * Returns the entry.</span> | <span class="hl-com"> */</span> | <span class="hl-com"> *</span>' \
		"the inner and closing lines of a block comment are comments"
	expect 'life <span class="hl-kw">fn</span> f&lt;&#39;a&gt;(x: &amp;&#39;a str) -&gt; char { <span class="hl-str">&#39;\&#39;&#39;</span> }' \
		"a Rust lifetime is code, and a char literal is still a string"
	expect "words asgiref >= 3.[12.1] / asgiref >= 3.[14]" "changed words are marked whole, never single characters of them"
	expect "short [BOOST_CHECK(govman.GetOrphanVoteObjectHashes().empty()]); / [BOOST_CHECK_EQUAL(StoredOrphanCount(govman), 0U]);" \
		"an unchanged stretch of two characters or less between changes is marked too"
	expect 'kept [i2c_bus] = [of_get_child_by_name](dev[->of_node], "i2c"); / [fwnode] = [device_get_named_child_node](dev, "i2c");' \
		"a longer unchanged stretch between changes stays unmarked"
	expect "split sessions on macOS[ ]and [Windows] offer / sessions on macOS[, Windows, ]and [Linux] offer" \
		"the marks follow GitHub's choice between equally short diffs"
	expect "spaces [map_doc,       ]	/* tp_doc */ / [map_new__doc__,]	/* tp_doc */" "each space is a token of its own"
	expect "blocks a [x] / b [x] / a [y] / b [y] / c / d x / d y / e y" \
		"lines pair in order where a change removes as many lines as it adds, and nowhere else"
	expect "long [[2,1201]] [[2,1201]]" "a pair too long to diff is marked between its common start and end"
	expect 'marked <span class="hl-kw">let</span> x = <span class="hl-str">&quot;<span class="pvword">&lt;b&gt;</span>&quot;</span>; <span class="hl-com"><span class="pvword">// do</span>ne</span>' \
		"marked stretches sit escaped inside the syntax colours"
	expect 'mdmarked <span class="hl-kw"># use <span class="hl-str">`a<span class="pvword"> b`</span></span><span class="pvword"> h</span>ere</span>' \
		"a markdown line takes the marks too, split where they cross a colour"
	expect "order a/b/c.rs a/a.rs src/z.rs b.txt" "files list in GitHub's tree order, folders first"
	expect "cased foo/a foo/c Foo/b" "folders that differ only in case keep their files together"
	expect "tree 0:.github/workflows 1:ci.yml 0:android/app/src 1:ui 2:B.kt 1:A.kt 0:docs 1:a 2:x.md 1:b 2:y.md 0:top.txt" "folders that hold only one other folder share a row"
	expect "filtered 0:android/app/src/ui 1:B.kt" "folder rows join again for the files a filter leaves"
	expect "shut 0:android/app/src 0:docs 1:a 1:b 2:y.md 0:top.txt" "a closed folder hides what it holds, a joined row closes as one"
	expect "expanded android/app/src=false docs/a=false" "a folder row says whether it is open"
	expect "closedfiltered 0:docs/a 1:x.md" "a filter opens the closed folders, so no match is hidden"
	expect "reopened 0" "another pull request opens with every folder open"
	expect "big A large diff of 402 lines. Show it | A large diff. Show it | false" "a diff with many lines or very long ones waits for a click"
	expect "tips a a/&lt;b&gt;/&quot;c&quot; a/d" "a folder row's tooltip is its full path, escaped"
	expect "read docs/a.md src/x.rs img.png docs/a.md 3" "a viewed file opens folded, and the tab counts the files"
	expect "drawn true true 1" "the tab shows the viewed count, folds the viewed file and says when GitHub has no diff"
	expect "fresh true true true" "opening the tab reads the ticks again, so one made on github.com shows and folds"
	expect 'refused {"pr":"412","path":"docs/a.md","viewed":false} true true [["GitHub did not mark docs/a.md viewed: gh is down",true]]' \
		"an untick GitHub refuses goes back, and says why"
	expect "ticked true true" "a tick GitHub takes folds the file"
	expect "raced false false" "a tick made during a read survives the older answer"
	expect "undone true true" "a refused tick goes back on the files a read replaced meanwhile"
	expect "posting false false" "a tick still being posted survives a read that starts meanwhile"
	expect "settled true" "a read that starts after the tick settled shows GitHub's state"
	expect "cleared false false" "a file whose tick GitHub cleared opens again"
	expect "down true true h1" "a read that fails keeps the diff already on screen and says why"
	expect "back false false" "the next good read drops the error and keeps a viewed file the reader unfolded open"
	expect "twice 1,2,false 1,2,false 1,2,true" "two quick ticks of a file are posted one by one, and a refusal goes back to what GitHub last accepted"
	expect "kept true" "the files are not read again while the head stays"
	expect "unpushed true true true" "a poll adds the unpushed commit's notice without redrawing the diffs"
	expect "scroll 30 70" "a full redraw keeps the scroll of the diffs and of the tree"
	expect "dirclick true true true 30 true" "a folder click closes and opens it, leaves the diffs and their scroll alone, and does nothing under a filter"
	expect "folded 40 40 10 2050" "folding a file while scrolled inside it goes to its header, and any other fold keeps the scroll"
	expect "closed false 3" "a read that ends after the view closed still settles"
	expect "ahead true true true" "files GitHub answered for another head are read again after a minute, or at once when the board's head moves"
	expect "unknown true false" "a pull request outside the board's read says so instead of showing another one's files"
	expect "pending true false" "before the board has read its pull requests, one it lacks is still awaited"
	expect "failed false true" "but no longer once that read has failed"
fi

section "the file tree's layout"

# An auto-sized column grows to the longest file name and scrolls the line counts out of sight.
if grep -E '^\.pvtreelist \{' "$PAGE_SRC" | contains -F 'grid-template-columns: minmax(0, 1fr);'; then
    pass "a long file name is cut short instead of widening the tree"
else
    fail "the file tree's column grows with its longest file name"
fi

section "the diff's own classes"

# An unscoped rule for one of these, written for another tab, restyles the diff too.
STRAY=$(grep -nE '(^|,) *\.(pvline|pvhunk|pvtrow|pvn|pvc|lhalf|add|del|ctx|split|unified)([.:][^ ,{]*)?( *[,{]|$)' "$PKG/web/board.css")
if [ -z "$STRAY" ]; then
    pass "no unscoped rule restyles the diff's rows or cells"
else
    fail "unscoped rules on the diff's classes: $(echo "$STRAY" | head -4 | cut -c1-60 | tr '\n' ' ')"
fi

finish
