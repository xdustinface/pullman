// Drives the Issues tab over stubbed `/api/issues` and `/api/issue` replies.
let fails = 0;
function check(name, ok, detail) {
  if (ok) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name + (detail === undefined ? "" : ": " + detail));
}

const DAY = 86400, at = Date.now() / 1000;
const row = (number, title, more = {}) => ({ number, title, url: `https://github.com/acme/rocket/issues/${number}`,
  state: "issue_open", author: "ana", bot: false, created: at - 9 * DAY, updated: at - number * 60, closed: null,
  labels: [], milestone: null, comments: 0, parent: null, parts: null, pull: null, ...more });
const ROWS = [
  row(11, "feat(api): page the search", { labels: [{ name: "priority: high", color: "ff0000" }], comments: 4 }),
  row(12, "fix(web, api): keep the filter", { pull: { number: 90, title: "p", url: "https://github.com/acme/rocket/pull/90", state: "open" } }),
  row(13, "Desktop: <img src=x> flickers", { labels: [{ name: "bug", color: "red;x:y" }], updated: at - 90 * DAY }),
  row(14, "fix(web): date picker", { milestone: "v2", parent: { number: 11, title: "page" } }),
];
const asked = [];
let reply = () => ({});
fetch = async url => {
  asked.push(url);
  const body = reply(url);
  return { ok: !body.error, status: body.error ? 502 : 200, json: async () => body };
};
const settle = () => new Promise(r => setTimeout(r, 0));
const list = () => el("issue-list").innerHTML;
const shown = () => [...list().matchAll(/data-issue="(\d+)"/g)].map(m => m[1]).join(" ");
// A click on an element that only has the given data attribute.
const click = (name, value, more = {}) => issueClick({ target: { closest: sel => (sel === `[data-${name}]`
  ? { dataset: { [name.replace(/-(\w)/g, (_, c) => c.toUpperCase())]: value, ...more }, getBoundingClientRect: () => ({ bottom: 0, left: 0 }) } : null) } });
const press = (key, target = { tagName: "BODY" }) => issueKey({ key, target });
const pick = (menu, value) => { click("issue-menu", menu); click("issue-pick", value); closeIssueMenu(); };

history.replaceState = (_state, _title, url) => { location.href = String(url); };

(async () => {
  FETCHED_AT = at;
  STATE = { now: at, features: { github: true }, project: { repo: "acme/rocket" } };
  FRONT_VIEWS.forEach(([, id]) => { el(id).hidden = true; });
  el("iq").value = "";
  el("issue-menu").getBoundingClientRect = () => ({ width: 0, height: 0 });
  reply = () => ({ issues: ROWS.slice(0, 2), version: "1", reading: true, complete: false, total: 4, closed: 7, error: null });

  click("issues", "show");
  check("the tab takes the merge queue's place", el("panel-mq").hidden && !el("panel-issues").hidden);
  await settle();
  check("a page that has landed shows while the rest is read",
    shown() === "11 12" && el("issue-sum").textContent === "reading 2 of 4", `${shown()} / ${el("issue-sum").textContent}`);
  reply = () => ({ issues: ROWS, version: "2", reading: false, complete: true, total: 4, closed: 7, error: null });
  await loadIssues();
  check("the next read names the version held", asked[1] === "/api/issues?have=1", asked[1]);
  check("the list shows the latest changed first", shown() === "11 12 14 13" || shown() === "11 12 13 14", shown());
  check("a title is drawn as text", !list().includes("<img"));
  check("a label colour that is not one is left out", !list().includes("red;x:y") && list().includes("background:#ff0000"));
  reply = () => ({ version: "2", reading: false, complete: true, total: 4, closed: 7, error: null });
  await loadIssues();
  check("an unchanged answer keeps the rows", shown().split(" ").length === 4);
  reply = () => ({ error: "gh is down" });
  await loadIssues();
  check("a failed read keeps the rows and offers to try again",
    shown().split(" ").length === 4 && list().includes("gh is down") && list().includes("Try again"));
  reply = () => ({ version: "2", reading: false, complete: true, total: 4, closed: 7, error: null });
  await loadIssues();

  const parsed = [issueTitle("fix(web, api): a"), issueTitle("Desktop: a"), issueTitle("No prefix here")];
  check("a title's prefix gives the type and the areas", JSON.stringify(parsed.map(p => [p.type, p.areas]))
    === JSON.stringify([["fix", ["web", "api"]], ["", ["desktop"]], ["", []]]), JSON.stringify(parsed));

  const filters = [["area", "web", "12 14"], ["area", "", ""], ["type", "feat", "11"], ["type", "", "13"], ["prio", "high", "11"],
    ["label", "bug", "13"], ["milestone", "v2", "14"], ["stand", "pull", "12"], ["age", "quiet", "13"], ["age", "today", ""]];
  for (const [dim, value, want] of filters) {
    pick(dim, value);
    check(`${dim} "${value}" shows "${want}"`, shown() === want, shown());
    click("issue-drop", dim, { value });
    check(`taking ${dim} off shows everything`, shown().split(" ").length === 4, shown());
  }
  pick("area", "web"); pick("area", "api"); pick("type", "fix");
  check("values of one filter widen, filters narrow", shown() === "12 14", shown());
  check("a menu counts past its own filter", JSON.stringify(issueCounts("type")) === JSON.stringify([["fix", 2], ["feat", 1]]), JSON.stringify(issueCounts("type")));
  el("iq").value = "#14 date"; renderIssues();
  check("the search takes every word, number included", shown() === "14", shown());
  el("iq").value = "nothing like it"; renderIssues();
  check("no match offers to clear", list().includes('data-issues="clear"'));
  click("issues", "clear");
  check("clear takes the filters and the search off", shown().split(" ").length === 4 && el("iq").value === "");

  pick("sort", "oldest");
  check("the oldest can come first", shown() === "11 12 13 14", shown());
  pick("sort", "priority");
  check("a high priority comes first", shown().startsWith("11"), shown());
  pick("sort", "oldest"); pick("group", "type");
  check("groups come largest first, without a type last", shown() === "12 14 11 13", shown());
  click("issue-fold", "fix");
  check("a folded group hides its rows and keeps its head", shown() === "11 13" && list().includes('data-issue-fold="fix"'), shown());
  check("the keyboard skips a folded group", issuesShown().map(i => i.number).join(" ") === "11 13");
  click("issue-fold", "fix"); pick("group", "");

  press("j"); press("j");
  check("j moves down the list", String(ISSUE_AT) === "12", ISSUE_AT);
  check("a letter typed in a box is not a key", !press("j", { tagName: "INPUT" }) && String(ISSUE_AT) === "12");
  const account = { tagName: "DIV", closest: sel => (sel.split(", ").includes("[tabindex]") ? account : null) };
  check("Enter on a focused control is left to it", !press("Enter", account) && ISSUE_OPEN === null, ISSUE_OPEN);
  pick("type", "feat");
  check("Enter leaves a row the filters hide", !press("Enter") && ISSUE_OPEN === null, ISSUE_OPEN);
  click("issue-drop", "type", { value: "feat" });
  const full = { ...ROWS[1], description: { id: "I", html: "<p>Body</p>", digest: "d" }, parent: null, avatars: {},
    children: [], pulls: [ROWS[1].pull], timeline: [
      { kind: "labels", author: "ana", at, added: [{ name: "web", color: "ff0000" }], removed: [] },
      { kind: "closed", author: "ana", at, reason: "not_planned", ref: null },
      { kind: "comment", author: "ben", at, id: "C", html: "<p>Said</p>", digest: "d" }] };
  reply = () => full;
  press("Enter");
  check("Enter opens the issue over the list", !el("issueview").hidden && ISSUE_OPEN === "12" && location.hash === "#issue=12", location.hash);
  await settle();
  const body = el("iv-body").innerHTML;
  check("the view draws the description and the timeline",
    ["Body", "Said", "closed this as not planned", "added"].every(t => body.includes(t)), body);
  check("the bar offers the pull request", el("iv-acts").innerHTML.includes("Open #90"));
  check("other issues of the same type and area are named", body.includes("Looks related") && body.includes("date picker"));
  const reads = asked.length;
  readIssue("12");
  check("an issue just read is not read again", asked.length === reads);
  reply = () => ({ error: "GitHub did not return issue #13" });
  press("j"); await settle();
  check("j steps to the next issue", ISSUE_OPEN === "13", ISSUE_OPEN);
  check("an issue that cannot be read says so", el("iv-body").innerHTML.includes("GitHub did not return issue #13"));
  closeInnermostView();
  check("closing lands back on the list", el("issueview").hidden && location.hash === "#issues", location.hash);

  click("issue-menu", "type"); closeIssue();
  check("another view opening over the list closes its menu", el("issue-menu").hidden);

  check("a held issue's mention opens here, an unknown number does not", isIssue("14") && !isIssue("77"));

  reply = () => ({ issues: [row(5, "fix: old", { state: "issue_completed", closed: at - DAY })], next: "CUR", total: 7 });
  click("issue-state", "closed"); await settle();
  check("closed issues are read when asked for", asked[asked.length - 1] === "/api/issues?state=closed" && shown() === "5", shown());
  reply = () => ({ issues: [row(5, "fix: old", { state: "issue_completed" }), row(4, "fix: older", { state: "issue_skipped" })], next: null });
  click("issues", "more"); await settle();
  check("Load more passes the cursor and draws a moved row once",
    asked[asked.length - 1] === "/api/issues?state=closed&after=CUR" && shown().split(" ").sort().join(" ") === "4 5", shown());
  check("the last page drops Load more", !list().includes('data-issues="more"'));
  reply = () => ({ issues: [row(6, "fix: just closed", { state: "issue_completed" })], next: null });
  click("issue-state", "open"); click("issue-state", "closed"); await settle();
  check("coming back to Closed reads it again",
    asked[asked.length - 1] === "/api/issues?state=closed" && shown() === "6", shown());
  click("issue-state", "open"); pick("stand", "pull"); pick("group", "stand");
  click("issue-state", "closed"); await settle();
  check("where an issue stands neither filters nor splits the closed ones",
    shown() === "6" && !list().includes("data-issue-fold") && el("issue-active").hidden && !issueMenuHTML("group").includes('"stand"'), list());
  click("issue-state", "open");
  check("the open ones keep that filter and group", shown() === "12" && list().includes('data-issue-fold="Has a pull request"'), list());

  click("issues", "queue");
  check("the merge queue comes back", !el("panel-mq").hidden && el("panel-issues").hidden && !ISSUES_ON);
  reply = () => ({ version: "3", reading: false, complete: true, total: 4, closed: 7, error: null });
  loadIssues(); loadIssues(true); await settle(); await settle();
  check("Refresh during a read is asked for after it", asked[asked.length - 1].endsWith("&fresh=1") && !ISSUES.again, asked[asked.length - 1]);
  const polled = () => { const n = asked.length; ISSUES.at = Date.now() - 2000; refreshIssues(); return asked.length - n; };
  ISSUES.reading = true;
  check("a read under way is followed behind the merge queue", polled() === 1);
  await settle();
  check("the count is then left alone for a while", polled() === 0);
  process.exit(fails ? 1 : 0);
})().catch(err => { console.log("  FAIL threw: " + err.stack); process.exit(1); });
