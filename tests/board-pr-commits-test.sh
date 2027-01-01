#!/usr/bin/env bash
# Guard the PR view's Commits tab: the list of the branch's commits, the picked commit's
# message, files and diffs beside it, the filter and the keys that step through it.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# The sample data's clock stands at 14:32 in UTC+10. Days and times are drawn in the local zone.
export TZ=Australia/Brisbane

expect() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

section "the list and the picked commit"

draw_list() {
    page_js - --search '?fixture=1' 2>&1 <<'JS'
STATE = FIXTURE_STATE = makeFixture(false);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
PRVIEW = "412";
el("askdim").hidden = el("pairdim").hidden = true;
const text = html => html.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
const rows = () => [...el("cm-rows").innerHTML.matchAll(/<button class="(cmit[^"]*)"[^>]*data-sha="(\w{7})[^]*?<\/button>/g)];
const picked = () => rows().filter(m => / on\b/.test(m[1])).map(m => m[2]).join(" ");
const click = dataset => el("pv-commits").dispatchEvent({ type: "click", target: { closest: () => ({ dataset }) } });
const sha = at => PR_COMMITS.commits[at].sha;
let writes = 0;
(async () => {
  renderPRView();
  await new Promise(r => setTimeout(r, 0));
  console.log("before the tab", el("pv-count-commits").textContent, JSON.stringify(el("pv-commits").innerHTML), COMMIT_FILES.size);
  showPRTab("commits");
  await new Promise(r => setTimeout(r, 0));
  const list = el("cm-rows").innerHTML;
  console.log("listed", rows().length, [...list.matchAll(/class="cmday"><b>([^<]*)<\/b><span>([^<]*)/g)].map(m => `${m[1]}: ${m[2]}`).join(", "), el("cm-count").textContent);
  console.log("picked", picked(), text(el("cm-card").innerHTML).includes("Describe the cursor"));
  const row = at => text(rows()[at][0]);
  console.log("row", row(1));
  console.log("unpushed row", row(0));
  console.log("merge row", row(3));
  console.log("checks", /class="cmck" title="Checks passed"/.test(rows()[2][0]), /class="cmck"/.test(rows()[1][0]));
  console.log("day sums", [...list.matchAll(/class="cmday">[^]*?title="([^"]*)"/g)].map(m => m[1]).join(" | "));
  // The unpushed commit has no page on GitHub, and its checks are not known.
  console.log("unpushed card", /not pushed/.test(el("cm-card").innerHTML), /href=/.test(el("cm-card").innerHTML), /disabled title="Newer/.test(el("cm-card").innerHTML));
  console.log("first diff", (el("cm-diffs").innerHTML.match(/class="pvfile"/g) || []).length, /class="pvplus"|pvtrow/.test(el("cm-diffs").innerHTML),
    text(el("cm-diffs").innerHTML).includes("Older commit Reject a cursor from another query"));

  click({ cm: "pick", sha: sha(4) });
  const card = el("cm-card").innerHTML;
  console.log("card", text(card.match(/<div class="cmbar">[^]*?<\/h2>/)[0]));
  console.log("byline", text(card.match(/<div class="cmbyl">[^]*?<\/button>/)[0]), /chip ok[^>]*>[^]*checks passed/.test(card));
  console.log("prose", (card.match(/<p>/g) || []).length, /Android client/.test(card));
  console.log("index", text(card.match(/<div class="cmsum">[^]*?<span class="sp">/)[0]), (card.match(/data-cm="jump"/g) || []).length);
  console.log("files", [...el("cm-diffs").innerHTML.matchAll(/data-cm-file="(\d)"[^]*?class="pvfpath" title="([^"]*)"/g)].map(m => `${m[1]}=${m[2].split("/").pop()}`).join(" "));
  console.log("file kinds", (el("cm-diffs").innerHTML.match(/new file/g) || []).length, /binary or too large/.test(el("cm-diffs").innerHTML));
  console.log("seen", rows().filter(m => /seen/.test(m[1]) && !/ on\b/.test(m[1])).map(m => m[2]).join(" "));

  click({ cm: "pick", sha: sha(3) });
  console.log("merge", text(el("cm-card").innerHTML.match(/<span class="cmkind">[^]*?<\/h2>/)[0]), "|", text(el("cm-card").innerHTML.match(/<div class="cmprose">[^]*$/)[0]), "|",
    /data-cm="mode"/.test(el("cm-card").innerHTML), /class="pvfile/.test(el("cm-diffs").innerHTML));
  click({ cm: "pick", sha: sha(5) });
  console.log("renamed", /Renamed from src\/index\/hit.rs/.test(el("cm-diffs").innerHTML), /Renamed without changes\./.test(el("cm-diffs").innerHTML));
  click({ cm: "pick", sha: sha(6) });
  console.log("last", text(el("cm-card").innerHTML).includes("7 of 7"), /data-by="1" disabled/.test(el("cm-card").innerHTML),
    /This commit has only a title\./.test(el("cm-card").innerHTML), /class="cmkind">chore</.test(el("cm-card").innerHTML),
    text(el("cm-diffs").innerHTML).endsWith("The first commit of this branch."));

  // The same control steps, folds and switches the diff, and none of it rebuilds the filter box.
  Object.defineProperty(el("pv-commits"), "innerHTML", { configurable: true, get: () => "", set: () => { writes++; } });
  click({ cm: "step", by: "1" });
  const end = picked();
  click({ cm: "step", by: "-1" }); click({ cm: "step", by: "-1" });
  console.log("stepped", end, picked());
  const diffs = () => el("cm-diffs").innerHTML;
  click({ cm: "fold", path: "src/api/search.rs" });
  const folded = /class="pvfile folded" data-cm-file="0"/.test(diffs()) && !/query\.limit/.test(diffs());
  click({ cm: "fold", path: "src/api/search.rs" });
  console.log("fold", folded, /query\.limit/.test(diffs()));
  click({ cm: "mode", mode: "split" });
  console.log("split", /class="pvdiff split"/.test(diffs()), FILES_UI.mode, /data-mode="split" aria-pressed="true"/.test(el("cm-card").innerHTML));
  click({ cm: "mode", mode: "unified" });
  // A folded file opens when the index jumps to it.
  click({ cm: "fold", path: "src/api/cursor.rs" });
  click({ cm: "jump", i: "1" });
  console.log("jump", [...COMMITS_UI.fold].length);

  const type = q => { el("cm-q").value = q; el("pv-commits").dispatchEvent({ type: "input", target: el("cm-q") }); };
  const found = q => { type(q); return `${rows().map(m => m[2]).join(",")} ${el("cm-count").textContent} ${picked()}`; };
  console.log("filter", [found("ANDROID client"), found("search_pages.rs"), found("3f7b1d9"), found("alice")].join(" | "));
  type("cursor");
  click({ cm: "step", by: "1" }); click({ cm: "step", by: "1" }); click({ cm: "step", by: "1" });
  console.log("filter steps", picked(), text(el("cm-card").innerHTML).includes("3 of 3"), text(diffs()).endsWith("The oldest commit the filter shows."));
  type("nothing has this");
  console.log("no match", text(el("cm-rows").innerHTML), JSON.stringify(el("cm-card").innerHTML + diffs()), el("cm-count").textContent);
  type("");
  console.log("cleared", rows().length, picked(), writes);
  // Every author's name holds an "e", so this filter hides no commit.
  click({ cm: "pick", sha: sha(6) });
  type("e");
  const filtered = text(diffs()).endsWith("The oldest commit the filter shows.");
  type("");
  console.log("filter keeps all", filtered, text(diffs()).endsWith("The first commit of this branch."));

  const key = (k, over = {}) => commitsKey({ key: k, target: null, ...over });
  let focused = 0, blurred = 0;
  el("cm-q").focus = () => { focused++; };
  el("cm-q").blur = () => { blurred++; };
  click({ cm: "pick", sha: sha(0) });
  const walk = [key("ArrowDown"), key("j"), key("k"), key("ArrowUp"), key("ArrowUp")];
  console.log("keys", walk.join(" "), picked(), key("j") && key("j") && picked());
  console.log("slash", key("/"), focused);
  // In the filter a letter is text, the arrows still step and Escape clears it.
  type("cursor");
  const typing = { target: el("cm-q") };
  console.log("in filter", key("j", typing), key("/", typing), key("ArrowDown", typing), picked(), key("Escape", typing), el("cm-q").value === "", blurred, rows().length);
  console.log("not mine", key("ArrowDown", { metaKey: true }), key("ArrowDown", { shiftKey: true }), key("j", { target: { tagName: "TEXTAREA" } }),
    key("Escape"), key("x"));
  el("askdim").hidden = false;
  const dialog = key("j");
  el("askdim").hidden = true;
  showPRTab("files");
  const other = key("j");
  showPRTab("commits");
  console.log("elsewhere", dialog, other, key("j"));
})().catch(err => console.log("ERR", err.stack));
JS
}
OUT=$(draw_list)
expect 'before the tab 7 "" 0' "the tab's pill counts the commits as soon as the view opens, and nothing is drawn or read behind it"
expect "listed 7 Today: 5 commits, Yesterday: 2 commits 7" "the list holds every commit under its day"
expect "picked 9e1c5a7 true" "and the newest one is open beside it"
expect "row Reject a cursor from another query A alice · 13:32 1d4f6a8 api 2 files +14 −3" \
    "a row says what changed, who made it, when, its hash, the part of the code and its size"
expect "unpushed row Describe the cursor D dev · 14:07 not pushed 9e1c5a7 docs 1 file +6 −1" "a commit that is not pushed says so"
expect "merge row Merge branch &#39;main&#39; into feat/api-search-pagination D dev · 10:32 c4a8e2f 6 commits from main" \
    "a merge says how many commits it brought in from the base, and counts no lines of its own"
expect "checks true false" "a commit GitHub ran checks on shows how they stand"
expect "day sums 58 lines added, 7 removed | 3 lines added, 3 removed" "each day sums its commits' lines"
expect "unpushed card true false true" "an unpushed commit links to no GitHub page"
expect "first diff 1 false true" "its diff is read-only, and the next older commit follows it"
expect "card feat · api 5 of 7 GitHub ↗ Paginate the search endpoint" "the card shows the kind and scope apart from the title, and where the commit stands in the list"
expect "byline D dev committed 5h ago Today 08:52 5a2c8e4 true" "then who committed it and when, its hash and its checks"
expect "prose 2 true" "the message's paragraphs follow"
expect "index 5 files +24 −3 api android assets 5" "the index sums the commit and lists each file as a jump"
expect "files 0=search.rs 1=cursor.rs 2=SearchResultsViewModel.kt 3=PageSize.kt 4=search-empty.png" "every file has its diff below"
expect "file kinds 3 true" "a new file and one without a diff say so"
expect "seen 9e1c5a7" "a commit already read is marked in the list"
expect "merge Merge 4 of 7 GitHub ↗ Merge branch &#39;main&#39; into feat/api-search-pagination | Brings in 6 commits from main. 1 file was settled by hand in it. Settled by hand src/api/ search.rs | false false" \
    "a merge names what it brought in and the files settled by hand, without diffs"
expect "renamed true true" "a renamed file names its old path"
expect "last true true true true true" "the oldest commit ends the list, and one without a message says so"
expect "stepped 8c2e6a0 5a2c8e4" "stepping stops at the list's end and moves back"
expect "fold true true" "a file's diff folds and unfolds"
expect "split true split true" "the diff switches to side by side, a choice the Files changed tab shares"
expect "jump 0" "jumping to a folded file opens it"
expect "filter 5a2c8e4 1 of 7 5a2c8e4 | 7b3d9f1 1 of 7 7b3d9f1 | 3f7b1d9 1 of 7 3f7b1d9 | 1d4f6a8,3f7b1d9 2 of 7 3f7b1d9" \
    "the filter finds a commit by its message, a file, its hash or its author, and opens the first match once the open commit is filtered out"
expect "filter steps 5a2c8e4 true true" "stepping stays within the matches"
expect 'no match No commit matches. "" 0 of 7' "a filter without a match says so and shows no commit"
expect "cleared 7 5a2c8e4 0" "clearing it brings the list back, and the filter box was never rebuilt"
expect "filter keeps all true true" "a filter that matches every commit still changes the line that ends the list"
expect "keys true true true true true 9e1c5a7 7b3d9f1" "the arrows and j and k step through the list"
expect "slash true 1" "a slash goes to the filter"
expect "in filter false false true 1d4f6a8 true true 1 7" "in the filter a letter is typed, the arrows still step and Escape clears it"
expect "not mine false false false false false" "a key with a modifier, one typed elsewhere and any other key are left alone"
expect "elsewhere false false true" "the keys do nothing under a dialog or on another tab"

section "what is asked of the board"

read_commits() {
    page_js - 2>&1 <<'JS'
STATE = makeFixture(false);
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
PRVIEW = "412";
const A = "a".repeat(40), B = "b".repeat(40), C = "c".repeat(40);
const commit = (sha, over = {}) => ({ sha, subject: `fix: ${sha[0]}`, body: "", author: "Ada Lovelace", ts: STATE.now - 60, unpushed: false, merge: false,
  brought: 0, from_base: false, files: 1, additions: 1, deletions: 1, areas: ["api"], paths: ["src/x.rs"], ...over });
const patch = "@@ -1,2 +1,2 @@\n-a\n+b\n c";
const urls = [];
let commits = [commit(A), commit(B), commit(C)];
let listStatus = 502, listDown = false, listError = "", filesDown = false, held = null, timeline = [{ kind: "commit", sha: A, subject: "", author: "octo", at: 1 }];
let landChecks;
fetch = async url => {
  urls.push(url);
  const json = body => ({ ok: true, status: 200, json: async () => body });
  if (url.startsWith("/api/pr-commits?")) return listDown ? { ok: false, status: listStatus, json: async () => (listError ? { error: listError } : {}) } : json({ commits, limit: 100 });
  if (url.startsWith("/api/pr-commit?")) {
    if (held) await held;
    return filesDown ? { ok: false, status: 404, json: async () => ({ error: "that commit is not one of this pull request's" }) }
      : json({ ok: true, files: [{ path: `src/${url.slice(-1)}.rs`, previous: null, status: "modified", additions: 1, deletions: 1, patch }] });
  }
  if (url.startsWith("/api/pr-conversation?")) return json({ author: "dev", bot: false, description: { body: "" }, reviewers: [], issues: [], timeline,
    avatars: { octo: "https://avatars.githubusercontent.com/u/1" } });
  if (url.startsWith("/api/pr-commit-checks?")) {
    if (!landChecks) await new Promise(land => { landChecks = land; });
    return json({ checks: { [A]: "failed" } });
  }
  return { ok: false, status: 404, json: async () => ({}) };
};
const asked = what => urls.filter(u => u.startsWith(`/api/${what}?`)).map(u => u.replace(/^[^?]*\?number=412&?/, "").replace(/sha=(\w)\w+/, "$1")).join(",");
const settle = () => new Promise(done => setTimeout(done, 10));
const text = html => html.replace(/<[^>]*>/g, " ").replace(/\s+/g, " ").trim();
const click = dataset => el("pv-commits").dispatchEvent({ type: "click", target: { closest: () => ({ dataset }) } });
const pane = () => text(el("pv-commits").innerHTML);
(async () => {
  const pr = prByNumber("412");
  pr.local_head = pr.remote_head = { sha: A };
  pr.url = "https://github.com/mintkite/rocket/pull/412";
  renderPRView();
  await settle();
  renderPRView();
  console.log("list asked", asked("pr-commits") === "", urls.filter(u => u.startsWith("/api/pr-commits?")).length, asked("pr-commit") === "", el("pv-count-commits").textContent);
  showPRTab("commits");
  console.log("waiting", /Reading the commit's files/.test(el("cm-diffs").innerHTML));
  await settle();
  console.log("files asked", asked("pr-commit"), /src\/a\.rs/.test(el("cm-diffs").innerHTML));
  console.log("unmarked", /title="octo"/.test(el("cm-rows").innerHTML), /Checks failing/.test(el("cm-rows").innerHTML));
  // The timeline is only built once the Conversation tab was opened.
  const element = document.getElementById;
  document.getElementById = id => (id === "pv-timeline" ? null : element(id));
  landChecks();
  await settle();
  // GitHub's login, picture and checks replace the name git holds, for a commit it knows.
  const row = el("cm-rows").innerHTML;
  console.log("joined", /title="octo">O<img src="https:\/\/avatars\.githubusercontent\.com\/u\/1"/.test(row), /Checks failing/.test(row),
    (row.match(/Ada Lovelace/g) || []).length, /chip bad[^>]*>[^]*checks failing/.test(el("cm-card").innerHTML));
  console.log("link", (el("cm-card").innerHTML.match(/href=\x22([^\x22]*)/) || [])[1]);
  const found = q => {
    el("cm-q").value = q;
    el("pv-commits").dispatchEvent({ type: "input", target: el("cm-q") });
    return (el("cm-rows").innerHTML.match(/data-sha="\w/g) || []).map(m => m.slice(-1)).join("");
  };
  console.log("by author", ["octo", "ada lovelace", ""].map(found).join(" "));
  click({ cm: "pick", sha: B });
  await settle();
  click({ cm: "pick", sha: A });
  await settle();
  console.log("read once", asked("pr-commit"));

  // An answer for a commit the reader has left is kept, but not drawn over the open one.
  let release;
  held = new Promise(done => { release = done; });
  click({ cm: "pick", sha: C });
  click({ cm: "pick", sha: B });
  held = null;
  release();
  await settle();
  console.log("late answer", /src\/b\.rs/.test(el("cm-diffs").innerHTML), /src\/c\.rs/.test(el("cm-diffs").innerHTML), COMMIT_FILES.get(C).files.length);

  // A pushed commit: the list is read again, and the open commit stays open.
  commits = [commit("d".repeat(40)), ...commits];
  pr.local_head = pr.remote_head = { sha: "d".repeat(40) };
  renderPRView();
  console.log("held", COMMITS_UI.built, el("cm-count").textContent, el("pv-count-commits").textContent);
  await settle();
  console.log("head moved", urls.filter(u => u.startsWith("/api/pr-commits?")).length, el("pv-count-commits").textContent, COMMITS_UI.sel === B, asked("pr-commit"));
  // A rebase replaced it: the newest is opened instead.
  commits = [commit("e".repeat(40))];
  pr.base = "release";
  renderPRView();
  await settle();
  console.log("rebased", urls.filter(u => u.startsWith("/api/pr-commits?")).length, COMMITS_UI.sel === "e".repeat(40), el("cm-count").textContent);

  filesDown = true;
  commits = [commit("f".repeat(40))];
  pr.local_head = { sha: "f".repeat(40) };
  renderPRView();
  await settle();
  console.log("files failed", text(el("cm-diffs").innerHTML));
  filesDown = false;
  click({ cm: "retry" });
  await settle();
  console.log("tried again", /src\/f\.rs/.test(el("cm-diffs").innerHTML), /not pushed/.test(el("cm-rows").innerHTML));

  // A failed read takes the old list and count down, so the error shows, also during the retry.
  listDown = true;
  pr.local_head = { sha: "0".repeat(40) };
  let before = urls.length;
  renderPRView();
  await settle();
  const cleared = !COMMITS_UI.built && !el("pv-count-commits").textContent && pane().includes("(502)");
  renderPRView();
  console.log("retrying", pane().includes("(502)"));
  await settle();
  console.log("list failed", cleared, urls.slice(before).filter(u => u.startsWith("/api/pr-commits?")).length);
  // Without a list to keep, the failure is said.
  resetCommits();
  renderPRView();
  await settle();
  console.log("unread", pane());
  listError = "git did not answer";
  resetCommits();
  renderPRView();
  await settle();
  console.log("board's reason", pane());
  listStatus = 413;
  listError = "history too large";
  resetCommits();
  before = urls.length;
  renderPRView();
  await settle();
  renderPRView();
  await settle();
  console.log("oversize", pane(), urls.slice(before).filter(u => u.startsWith("/api/pr-commits?")).length);
  // A poll that changes nothing writes nothing, not even the wait block again.
  let written = 0;
  const real = Object.getOwnPropertyDescriptor(el("pv-commits"), "innerHTML");
  Object.defineProperty(el("pv-commits"), "innerHTML", { configurable: true, get: () => "", set: () => { written++; } });
  PR_COMMITS = { key: "held", number: "412", error: null };
  COMMITS_UI.drawn = "";
  drawCommits();
  await new Promise(done => setTimeout(done, 3));
  drawCommits();
  Object.defineProperty(el("pv-commits"), "innerHTML", real);
  console.log("waits", written);
  listDown = false;
  for (const answer of [null, []]) {
    commits = answer;
    resetCommits();
    renderPRView();
    await settle();
    console.log("none", pane(), JSON.stringify(el("pv-count-commits").textContent));
  }
  commits = null;
  resetCommits();
  renderPRView();
  await settle();
  commits = [commit("a".repeat(40))];
  const beforeRetry = Date.now();
  Date.now = () => beforeRetry + 31000;
  renderPRView();
  console.log("asking again", pane());
  await settle();
  console.log("fetched", el("pv-count-commits").textContent);
  // The newest hundred are all the board lists.
  commits = Array.from({ length: 100 }, (_, i) => commit(String(i).padStart(40, "0")));
  resetCommits();
  renderPRView();
  await settle();
  console.log("capped", el("pv-count-commits").textContent, text(el("cm-rows").innerHTML).endsWith("The newest 100 commits are listed."));
  // Expanding a commit's diff reads the file as that commit left it.
  const gapSha = "9".repeat(40), answer = fetch;
  let textDown = true;
  fetch = async url => {
    if (url.startsWith("/api/pr-commit?")) return { ok: true, status: 200, json: async () => ({ files: [
      { path: "src/gap.rs", previous: null, status: "modified", additions: 1, deletions: 0, patch: "@@ -30,6 +30,7 @@\n l30\n l31\n l32\n+l33\n l34\n l35\n l36" }] }) };
    if (!url.startsWith("/api/pr-commit-file?")) return answer(url);
    urls.push(url);
    return textDown ? { ok: false, status: 404, json: async () => ({ error: "no such file" }) }
      : { ok: true, status: 200, text: async () => Array.from({ length: 36 }, (_, i) => `l${i + 1}\n`).join("") };
  };
  const told = [];
  toast = (said, undo, bad) => told.push(said, !!bad);
  commits = [commit(gapSha)];
  resetCommits();
  renderPRView();
  await settle();
  const drawnGap = () => [(el("cm-diffs").innerHTML.match(/class="pvline"/g) || []).length, [...el("cm-diffs").innerHTML.matchAll(/data-expand="(\w+)"/g)].map(m => m[1]).join()].join(":");
  console.log("gap", drawnGap());
  click({ expand: "up", path: "src/gap.rs", at: "0" });
  await settle();
  console.log("gap refused", drawnGap(), told.join());
  textDown = false;
  click({ expand: "up", path: "src/gap.rs", at: "0" });
  await settle();
  console.log("gap opened", drawnGap(), urls[urls.length - 1].replace(gapSha, "SHA"));
  // Another pull request starts from nothing.
  PRVIEW = "409";
  renderPRView();
  console.log("other", PR_COMMITS === null || PR_COMMITS.number === "409", COMMIT_FILES.size, COMMITS_UI.sel);
})().catch(err => console.log("ERR", err.stack));
JS
}
OUT=$(read_commits)
expect "list asked true 1 true 3" "the commits are read once per head, without the files of any"
expect "waiting true" "opening the tab waits for the newest commit's files"
expect "files asked a true" "and reads those alone"
expect "unmarked true false" "a commit GitHub knows shows its author while its checks are still read"
expect "joined true true 4 true" "a commit GitHub knows shows its author's login and picture and its checks"
expect "by author a abc abc" "the filter finds a commit by that login and by the name git holds"
expect "link https://github.com/mintkite/rocket/commit/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" "the link opens the commit's own page"
expect "read once a,b" "a commit's files are read once"
expect "late answer true false 1" "an answer that arrives for a commit the reader left is not drawn over the open one"
expect "held true 3 3" "the old list and its count stay while the new one is read"
expect "head moved 2 4 true a,b,c" "a moved head reads the list again and keeps the open commit"
expect "rebased 3 true 1" "a changed base reads it again too, and a commit that is gone gives way to the newest"
expect "files failed that commit is not one of this pull request&#39;s Try again The first commit of this branch." "a failed read of the files says why and offers another try"
expect "tried again true false" "which reads them"
expect "retrying true" "a failure stays on screen while the list is read again"
expect "list failed true 2" "a failed read clears the old range, shows the error and retries on the next poll"
expect "unread the commits could not be read (502)" "with no list to keep, the failure is said"
expect "board's reason git did not answer" "in the board's own words when it gave any"
expect "waits 1" "a redraw while the commits are still being read leaves the wait block alone"
expect 'none This branch'"'"'s commits are not in this repository yet. ""' "a head this repository lacks is said, and not counted"
expect 'none No commits on this branch beyond release. "0"' "a branch without commits of its own says so"
expect "oversize history too large 1" "a rejected history range is not retried on the next poll"
expect "asking again This branch's commits are not in this repository yet." "and that is still said while they are read"
expect "fetched 1" "missing commits are read again after a fetch without reopening the view"
expect "capped 100+ true" "a list cut at the limit says so in the pill and under the list"
expect "gap 7:up,down" "a commit's diff offers its hidden lines too"
expect "gap refused 7:up,down no such file,true" "a file that cannot be read says why, and the buttons stay"
expect "gap opened 27:up /api/pr-commit-file?number=412&sha=SHA&path=src%2Fgap.rs" "the lines come from the file as that commit left it"
expect "other true 0 null" "another pull request starts from nothing"

section "a commit's words and files"

draw_words() {
    page_js - 2>&1 <<'JS'
const title = s => { const t = commitTitle(s); return `${t.kind}|${t.scope}|${t.title}`; };
console.log("titles", ["fix(api): cap the page", "feat!: drop v1", "refactor: let `diffTable` draw", "fix: iOS build", "fix: `run` hangs", "Merge branch 'main'", "wip"].map(title).join(" ; "));
console.log("prose", commitProse("A wrapped\nparagraph with `code`.\n\n- one\n- two\n  still two\n\nSigned-off-by: A\nCo-authored-by: B\n\n    indented\n    code"));
console.log("escaped", commitProse("<img src=x onerror=1> `<b>`"), commitInline("a <script> `b`"));
console.log("no body", JSON.stringify(commitProse("") + commitProse(null) + commitProse("\n\n")));

STATE = makeFixture(false);
FETCHED_AT = Date.now() / 1000;
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
PRVIEW = "412"; PR_TAB = "commits";
const sha = "a".repeat(40);
const nasty = '"><img src=x onerror=1>';
const c = { sha, subject: `fix(${nasty}): ${nasty}`, body: nasty, author: nasty, ts: STATE.now - 90000, unpushed: false, merge: false, brought: 0, from_base: false,
  files: 12, additions: 500, deletions: 2, areas: [nasty, "", "b", "c", "d"], paths: [nasty] };
const big = `@@ -0,0 +1,401 @@\n${"+x\n".repeat(401)}`;
const files = Array.from({ length: 12 }, (_, i) => ({ path: i ? `src/f${i}.rs` : nasty, previous: i ? null : nasty, status: i === 1 ? "removed" : "modified",
  additions: 1, deletions: 0, patch: i === 2 ? big : "@@ -1 +1 @@\n+x" })).map(f => ({ ...f, rows: parsePatch(f.patch) }));
PR_COMMITS = { key: "k", number: "412", commits: [c, { ...c, sha: "b".repeat(40), merge: true, brought: 2, files: 0, paths: [] }, { ...c, sha: "c".repeat(40), merge: true, files: 0, paths: [] }], limit: 100 };
COMMIT_FILES.set(sha, { files });
drawCommits();
const all = el("cm-rows").innerHTML + el("cm-card").innerHTML + el("cm-diffs").innerHTML;
console.log("safe", !all.includes("<img src=x"), all.includes("&lt;img src=x onerror=1&gt;"));
console.log("areas", (el("cm-rows").innerHTML.match(/class="cmarea"/g) || []).length, /\+1</.test(el("cm-rows").innerHTML), (el("cm-card").innerHTML.match(/class="cmarea"/g) || []).length);
console.log("day", /class="cmday"><b>Yesterday</.test(el("cm-rows").innerHTML), /class="t-faint">Yesterday \d\d:\d\d</.test(el("cm-card").innerHTML));
const jumps = () => (el("cm-card").innerHTML.match(/data-cm="jump"/g) || []).length;
const more = () => (el("cm-card").innerHTML.match(/class="pvlink cmmore"[^>]*>([^<]*)/) || [])[1];
const first = `${jumps()} ${more()}`;
commitAct({ cm: "all" });
console.log("index", first, "|", jumps(), more());
const diffs = () => el("cm-diffs").innerHTML;
console.log("large", /A large diff of 402 lines/.test(diffs()), (diffs().match(/class="pvdiff /g) || []).length, /class="chip bad">deleted/.test(diffs()));
commitAct({ cm: "show", path: "src/f2.rs" });
console.log("shown", (diffs().match(/class="pvdiff /g) || []).length);
console.log("cut list", [12, 40].map(n => commitDiffs({ ...c, files: n }, null, new Map()).match(/class="cmend">([^<]*)/)[1]).join(" | "));
// A redraw that changes nothing leaves the diffs as they are, so a selection in them survives.
let wrote = 0, last = "";
Object.defineProperty(el("cm-diffs"), "innerHTML", { configurable: true, get: () => "", set: html => { wrote++; last = html; } });
drawCommits();
const known = timeline => {
  PR_CONV.set("412", { head: "", at: Date.now(), busy: false, data: { timeline } });
  drawCommits();
};
const fact = { kind: "commit", sha, author: "octo", checks: "running" };
known([fact]);
console.log("quiet", wrote, /Checks in progress/.test(el("cm-rows").innerHTML));
known([fact, { ...fact, sha: "b".repeat(40) }]);
console.log("older author", wrote, /class="cmnext"[^]*octo/.test(last));
commitAct({ cm: "pick", sha: "b".repeat(40) });
const merged = el("cm-rows").innerHTML.replace(/<[^>]*>/g, " ");
console.log("merges", wrote, /2 commits merged in/.test(merged), /a merge/.test(merged), /Brings in 2 commits merged in\./.test(el("cm-card").innerHTML), /Settled by hand/.test(el("cm-card").innerHTML));
const copied = [];
copySelection = (...args) => copied.push(args.join(" as "));
commitAct({ cm: "copy", sha });
console.log("copied", copied.join(), copied[0].length);
JS
}
OUT=$(draw_words)
expect "titles fix|api|Cap the page ; feat||Drop v1 ; refactor||Let \`diffTable\` draw ; fix||iOS build ; fix||\`run\` hangs ; ||Merge branch 'main' ; ||Wip" \
    "a subject is split at its kind and scope, and only a plain first word gets a capital"
expect 'prose <p>A wrapped paragraph with <code>code</code>.</p><ul><li>one</li><li>two still two</li></ul><p>Signed-off-by: A<br>Co-authored-by: B</p><pre>    indented
    code</pre>' "a hard-wrapped paragraph flows again, while list items, trailers and indented code keep their lines"
expect "escaped <p>&lt;img src=x onerror=1&gt; <code>&lt;b&gt;</code></p> a &lt;script&gt; <code>b</code>" "a message's markup is shown as text"
expect 'no body ""' "a commit without a body has no paragraphs"
expect "safe true true" "a subject, message, author, part of the code and path are all shown as text"
expect "areas 3 true 4" "a row names three parts of the code and counts the rest, and the card names them all"
expect "day true true" "a commit of the day before reads Yesterday"
expect "index 8 4 more files | 12 Show fewer" "a long index lists eight files and offers the rest"
expect "large true 11 true" "a large diff waits to be asked for, and a deleted file says so"
expect "shown 12" "and shows when asked"
expect "cut list The first commit of this branch. | The first 12 of 40 files are listed." "a commit with more files than are listed says so after them"
expect "quiet 0 true" "a redraw leaves unchanged diffs alone, while the list takes on new checks"
expect "older author 1 true" "and the button to the older commit takes on its author's login"
expect "merges 2 true true true false" "a merge from another branch says how many commits it merged in, and one that settled nothing lists no files"
expect "copied aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa as aaaaaaa 51" "the hash button copies the whole hash"

section "where the tab is wired"

if grep -qF 'threadKey(ev) || commitsKey(ev)' "$PAGE_SRC"; then pass "the page's key handler offers each key to the tab"; else fail "the key handler never calls commitsKey"; fi
if grep -qF 'where: "Commits tab"' "$PAGE_SRC"; then pass "and the shortcut list names its keys"; else fail "the shortcut list does not name the Commits tab's keys"; fi

finish
