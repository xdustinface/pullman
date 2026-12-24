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
const pick = (menu, value) => { click("issue-menu", menu); click("issue-pick", value); };
const filter = (dim, value) => click("issue-filter", dim, { value });
// The sidebar's buttons as "name count", with a * in front of a picked one.
const picks = () => [...el("issue-side").innerHTML.matchAll(/<button class="fpick[^>]*?(?:aria-pressed="(\w+)")?>.*?<span class="nm"[^>]*>(.*?)<\/span>(?:<span class="n">(.*?)<\/span>)?/gs)]
  .map(([, on, name, n]) => `${on === "true" ? "*" : ""}${name} ${n || ""}`.trim());

(async () => {
  FETCHED_AT = at;
  STATE = { now: at, features: { github: true }, project: { repo: "acme/rocket" } };
  FRONT_VIEWS.forEach(([, id]) => { el(id).hidden = true; });
  el("iq").value = "";
  el("issue-menu").getBoundingClientRect = () => ({ width: 0, height: 0 });
  reply = () => ({ issues: ROWS.slice(0, 2), version: "1", reading: true, complete: false, total: 4, closed: 7, error: null });

  showDeck("issues");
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
    ["label", "bug", "13"], ["milestone", "v2", "14"], ["stand", "pull", "12"], ["author", "ana", "11 12 14 13"], ["age", "quiet", "13"], ["age", "today", ""]];
  for (const [dim, value, want] of filters) {
    filter(dim, value);
    check(`${dim} "${value}" shows "${want}"`, shown() === want, shown());
    filter(dim, value);
    check(`taking ${dim} off shows everything`, shown().split(" ").length === 4, shown());
  }
  filter("area", "web"); filter("area", "api"); filter("type", "fix");
  check("values of one filter widen, filters narrow", shown() === "12 14", shown());
  check("a filter counts past itself, and keeps the values the others leave empty",
    JSON.stringify(issueCounts("type")) === JSON.stringify([["fix", 2], ["feat", 1], ["", 0]]), JSON.stringify(issueCounts("type")));
  check("the sidebar shows what is picked and each count",
    ["*Open 4", "Closed 7", "*web 2", "*api 1", "*fix 2", "feat 1", "ana 2"].every(p => picks().includes(p)), picks());
  check("the bar says how many match, and offers to clear", el("issue-sum").textContent === "2 of 4 issues" && !el("issue-clear").hidden, el("issue-sum").textContent);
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
  filter("type", "feat");
  check("Enter leaves a row the filters hide", !press("Enter") && ISSUE_OPEN === null, ISSUE_OPEN);
  check("and so does x", !press("x") && !ISSUE_PICKED.size, ISSUE_PICKED.size);
  filter("type", "feat");

  // Ticking, and what can be done with the ticked.
  const ticked = () => [...ISSUE_PICKED].sort().join(" ");
  const tick = (n, shiftKey = false) => issueClick({ shiftKey, target: { closest: sel => (sel === "[data-issue-box]" ? { dataset: { issueBox: String(n) } } : null) } });
  const form = {};
  el("issue-form").querySelector = sel => (sel.startsWith("prompt-field") ? (form.text = Object.assign({ parentNode: {}, holdFor: () => false, release() {} }, form.text)) : sel.startsWith("input") ? { value: form.pick, focus() {} } : null);
  const formHTML = () => el("issue-form").innerHTML;
  const posts = [];
  const realFetch = fetch;
  let answer = () => ({ ok: true });
  fetch = async (url, opts = {}) => {
    if (opts.method !== "POST") return realFetch(url);
    posts.push([url, JSON.parse(opts.body)]);
    const body = answer(url, posts[posts.length - 1][1]);
    return { ok: !body.error, status: body.error ? 502 : 200, json: async () => body };
  };
  poll = async () => {}; render = () => {};
  const drain = async () => { for (let i = 0; i < 20; i++) await settle(); };
  const toastText = () => el("toast-text").textContent;

  tick(11); tick(13, true);
  check("a Shift-click ticks everything between", ticked() === "11 12 13", ticked());
  check("the actions take the filters' place", el("issue-bar").hidden && !el("issue-bulk").hidden && el("issue-bulk").innerHTML.includes("3 selected"));
  click("issue-boxes", "");
  check("the top box ticks every issue shown", ticked() === "11 12 13 14", ticked());
  press("Escape");
  check("Escape clears the ticks", !ISSUE_PICKED.size && !el("issue-bar").hidden);
  press("x");
  check("x ticks the issue the keyboard is on", ticked() === "12", ticked());

  tick(13);
  click("issue-act", "close");
  check("closing asks first and names what has work already", posts.length === 0 && !el("issuedlg").hidden
    && formHTML().includes("Close 2 issues?") && formHTML().includes("#12 already has a task or a pull request") && !formHTML().includes("<img"), formHTML());
  closeInnermostView(true);
  check("Escape closes the question and nothing else", el("issuedlg").hidden && ticked() === "12 13" && posts.length === 0);
  click("issue-act", "close");
  form.pick = "not_planned"; form.text = { value: "Why" };
  answer = (url, sent) => (sent.number === "13" ? { error: "GitHub did not close #13: no" } : { ok: true, warning: null });
  reply = () => ({ issues: ROWS.filter(i => i.number !== 12), version: "3", reading: false, complete: true, total: 3, closed: 8, error: null });
  sendIssueAsk(); click("issue-act", "close");
  check("issues being closed are not asked about again", el("issuedlg").hidden);
  await drain();
  check("each issue is closed with the reason and the comment", JSON.stringify(posts.map(p => p[1]))
    === JSON.stringify(["12", "13"].map(number => ({ number, state: "closed", reason: "not_planned", comment: "Why" }))), JSON.stringify(posts));
  check("a closed issue leaves the list, one that failed stays ticked", shown() === "11 13 14" && ticked() === "13", `${shown()} / ${ticked()}`);
  check("the outcome names both", toastText() === "Closed #12. GitHub did not close #13: no", toastText());
  posts.length = 0; answer = () => ({ ok: true });
  reply = () => ({ issues: ROWS, version: "4", reading: false, complete: true, total: 4, closed: 7, error: null });
  undoFn(); await drain();
  check("Undo opens it again", posts.length === 1 && posts[0][1].state === "open" && posts[0][1].number === "12" && shown() === "11 12 13 14", JSON.stringify(posts));
  pickIssues([...ISSUE_PICKED], false);

  posts.length = 0;
  answer = (url, sent) => ({ ok: true, added: `c${sent.issues}` });
  tick(11); click("issue-act", "work"); await drain();
  check("one issue goes to Tasks at once", posts.length === 1 && posts[0][0] === "/api/todo" && posts[0][1].issues[0] === 11
    && posts[0][1].title === "feat(api): page the search" && posts[0][1].prompt.includes("Closes #11") && !posts[0][1].start, JSON.stringify(posts));
  posts.length = 0;
  answer = (url, sent) => ({ ok: true, session: `s${sent.issues}` });
  tick(11); click("issue-act", "start"); click("issue-act", "start"); await drain();
  check("a second press during a start is not sent", posts.length === 1 && toastText() === "Started one session", JSON.stringify(posts));
  posts.length = 0;
  answer = (url, sent) => ({ ok: true, added: `c${sent.issues}` });
  tick(11); tick(12); tick(14); click("issue-act", "work");
  check("several are asked about, without those that have work already", posts.length === 0 && formHTML().includes("1 of the 3 selected already has a task or a pull request"));
  let landed = null, released = 0;
  form.pick = "one"; form.text = { value: "", holdFor(button, go) { landed = button === el("issue-ask-ok") ? go : null; return true; }, release() { released++; } };
  sendIssueAsk(); await drain();
  check("one card waits for a file on its way", landed === sendIssueAsk && !posts.length && !el("issuedlg").hidden, JSON.stringify(posts));
  issueAskChanged(true); closeIssueAsk();
  check("picking one card each or closing the dialog calls the wait off", released === 2 && form.text.parentNode.hidden === true, released);
  click("issue-act", "work");
  form.text = { value: "Both" }; sendIssueAsk(); await drain();
  check("one card can hold them all", posts.length === 1 && posts[0][1].prompt === "Both" && posts[0][1].issues.join() === "11,14" && posts[0][1].title === null, JSON.stringify(posts));
  posts.length = 0;
  answer = (url, sent) => ({ ok: true, session: `s${sent.issues}` });
  tick(11); tick(14); click("issue-act", "start");
  form.pick = "each"; sendIssueAsk(); await drain();
  check("or each gets its own session", posts.map(p => p[1].issues.join()).join(" ") === "11 14" && posts.every(p => p[1].start)
    && toastText() === "Started 2 sessions", toastText());
  posts.length = 0;
  answer = (url, sent) => { ISSUES.rows = []; return { ok: true, added: `c${sent.issues}` }; };
  const title = issueByNumber(14).title;
  makeIssueCards([[11], [14]], false); await drain();
  check("an issue that leaves the list meanwhile keeps its title", posts.length === 2 && posts[1][1].title === title
    && posts[1][1].prompt.includes(title), JSON.stringify(posts));
  ISSUES.rows = ROWS.map(issueRow);
  posts.length = 0;
  answer = (url, sent) => ({ ok: true, added: `c${sent.issues}` });
  renderIssues(); tick(11); tick(14); click("issue-act", "work");
  ISSUES.rows = ISSUES.rows.filter(i => i.number !== 14);
  form.pick = "each"; sendIssueAsk(); await drain();
  check("so does one that leaves while the dialog is open", posts.length === 2 && posts[1][1].title === title
    && posts[1][1].prompt.includes(title) && !ISSUE_BUSY.size, JSON.stringify(posts));
  ISSUES.rows = ROWS.map(issueRow);
  ISSUES.rows = ISSUES.rows.concat(Array.from({ length: 21 }, (_, i) => issueRow(row(100 + i, "fix: many"))));
  askWorkIssues(Array.from({ length: 21 }, (_, i) => 100 + i), false);
  check("too many for one card each can only share one", /value="each" disabled/.test(formHTML()), formHTML().slice(-900));
  closeIssueAsk();
  ISSUES.rows = ROWS.map(issueRow);

  // Labels, milestones and the check.
  posts.length = 0; answer = () => ({ ok: true });
  reply = url => (url === "/api/issue/options" ? { ok: true, labels: [{ name: "bug", color: "d73a4a" }, { name: "web", color: "ff0000" }], milestones: ["v2"] }
    : { version: "4", reading: false, complete: true, total: 4, closed: 7, error: null });
  pickIssues([...ISSUE_PICKED], false);
  tick(11); tick(13); click("issue-menu", "setlabel");
  check("the label menu reads what the repo has", el("issue-menu").innerHTML.includes("Reading"));
  await drain();
  check("and offers it", el("issue-menu").innerHTML.includes('data-issue-pick="web"'));
  click("issue-pick", "bug"); await drain();
  check("a label goes only on the issues without it", JSON.stringify(posts.map(p => p[1])) === JSON.stringify([{ number: "11", label: "bug", on: true }])
    && hasLabel(issueByNumber(11), "bug"), JSON.stringify(posts));
  posts.length = 0; undoFn(); await drain();
  check("Undo takes it off just that one", posts.length === 1 && posts[0][1].number === "11" && posts[0][1].on === false && hasLabel(issueByNumber(13), "bug"));
  posts.length = 0; click("issue-menu", "setmilestone"); click("issue-pick", "v2");
  click("issue-menu", "setlabel"); click("issue-pick", "web");
  check("a change during another is refused", toastText() === ISSUE_BUSY_TEXT, toastText());
  await drain();
  check("a milestone is set on each", posts.map(p => p[1].milestone).join() === "v2,v2" && issueByNumber(13).milestone === "v2");
  posts.length = 0; undoFn(); await drain();
  check("and Undo restores what each had", posts.map(p => p[1].milestone).join() === "," && issueByNumber(13).milestone === null, JSON.stringify(posts));
  click("issue-menu", "setmilestone"); click("issue-pick", "v2"); await drain();
  posts.length = 0; ISSUES.rows = []; undoFn(); await drain();
  check("also once they left the list", posts.map(p => p[1].milestone).join() === ",", JSON.stringify(posts));
  ISSUES.rows = ROWS.map(issueRow); pickIssues([11, 13], true);
  STATE.project.trunk = "main"; posts.length = 0; answer = () => ({ ok: true, session: "s9" });
  click("issue-act", "check"); click("issue-act", "check"); await drain();
  check("a check starts one session that only reports, outside Tasks' issues", posts.length === 1 && !ISSUE_BUSY.size && posts[0][1].start && posts[0][1].plain
    && !posts[0][1].issues && posts[0][1].prompt.includes("- #13") && posts[0][1].prompt.includes("do not close"), JSON.stringify(posts));
  el("iq").value = "#11, #14"; renderIssues();
  check("a list of numbers in the search finds each", shown() === "11 14", shown());
  el("iq").value = ""; renderIssues();

  STATE.todos = [{ id: "c1", prompt: "p", title: "Date card", issues: [14], session: "s1", running: true }];
  issueWorkChanged();
  check("an issue with a card shows as having a task", issueStand(issueByNumber(14)) === "work" && list().includes('data-issue-session="c1"'));
  filter("stand", "work");
  check("and can be filtered by it", shown() === "14", shown());
  click("issues", "clear");
  check("its view opens the session instead of starting another",
    issueActsHTML(issueByNumber(14)).includes("Open its session") && !issueActsHTML(issueByNumber(14)).includes("Start task"));

  const saved = { id: "c2", prompt: "p", title: "Saved card", issues: [11, 14], session: null };
  STATE.todos = [];
  click("issue-act", "none");
  posts.length = 0;
  answer = () => { STATE.todos = [saved]; return { error: "no session" }; };
  tick(14); click("issue-act", "start"); await drain();
  check("a failed start says that its card was saved", ticked() === "14" && toastText() === "no session. Its card is saved in Tasks", toastText());
  check("a saved card can be started from the issue",
    issueActsHTML(issueByNumber(14)).includes("Start task") && !(issueActsHTML(issueByNumber(14)) + issueStandHTML(issueByNumber(14))).includes("Add to Tasks"));
  check("the card beside it says so", issueStandHTML(issueByNumber(14)).includes("Saved in Tasks, not started"), issueStandHTML(issueByNumber(14)));
  posts.length = 0;
  click("issue-act", "work"); await drain();
  check("but not be added a second time", posts.length === 0 && toastText().includes("already has a task"), toastText());
  answer = () => ({ ok: true, session: "s2" });
  tick(11); click("issue-act", "start"); await drain();
  check("starting its issues starts that card once", JSON.stringify(posts.map(p => p[1])) === JSON.stringify([{ action: "start", id: "c2" }])
    && !ticked() && toastText() === "Started one session", JSON.stringify(posts));
  STATE.todos = []; issueWorkChanged();
  ISSUE_OPEN = "14";
  const others = ["Add to Tasks", "Check with Claude"];
  check("an issue nobody works on fills Start task, with the other ways behind its arrow and in the card",
    issueActsHTML(issueByNumber(14)).includes('class="pvsplit go"') && others.every(t => viewMenuHTML("issue").includes(t)
      && issueStandHTML(issueByNumber(14)).includes(t)) && issueStandHTML(issueByNumber(14)).includes("Nobody works on this yet"), issueStandHTML(issueByNumber(14)));
  check("a closed one has no card", issueStandHTML({ ...issueByNumber(14), state: "closed" }) === "", null);
  ISSUE_OPEN = null;
  ISSUE_AT = 12;

  const full = { ...ROWS[1], description: { id: "I", html: "<p>Body</p>", digest: "d" }, parent: null, avatars: {},
    children: [], pulls: [ROWS[1].pull], timeline: [
      { kind: "labels", author: "ana", at, added: [{ name: "web", color: "ff0000" }], removed: [] },
      { kind: "closed", author: "ana", at, reason: "not_planned", ref: null },
      { kind: "comment", author: "ben", at, id: "C", html: "<p>Said</p>", digest: "d", url: "u", can: ["hide", "react"], reactions: [{ content: "EYES", count: 1, mine: true }] }] };
  reply = () => full;
  press("Enter");
  check("Enter opens the issue over the list", !el("issueview").hidden && ISSUE_OPEN === "12" && location.hash === "#issue=12", location.hash);
  await settle();
  const body = el("iv-tl").innerHTML + el("iv-side").innerHTML;
  check("the view draws the description and the timeline",
    ["Body", "Said", "closed this as not planned", "added"].every(t => body.includes(t)), body);
  check("the bar offers the pull request", el("iv-acts").innerHTML.includes("Open #90"));
  // A comment's menu writes through the issue's own route.
  const inIssue = data => ({ target: { closest: sel => (sel === "#issueview" ? {} : sel === "#text-menu" ? (data.textAct ? {} : null)
    : sel === (data.textMenu ? "[data-text-menu]" : "[data-text-act]") ? { dataset: data, closest: () => ({}), getBoundingClientRect: () => ({}) } : null) } });
  const reading = fetch, sent = [];
  fetch = async (url, opts = {}) => (opts.method === "POST" ? (sent.push([url, JSON.parse(opts.body)]), { ok: true, status: 200, json: async () => ({ ok: true, text: {} }) }) : reading(url));
  textClick(inIssue({ textMenu: "C" }));
  textClick(inIssue({ textAct: "reasons", id: "C" }));
  textClick(inIssue({ textAct: "hide", id: "C", reason: "SPAM" }));
  await settle();
  const hid = sent.splice(0);
  textClick(inIssue({ textAct: "react", id: "C", reaction: "EYES" }));
  await settle();
  check("a reaction on an issue goes through its route too",
    JSON.stringify(sent) === '[["/api/issue/text",{"number":"12","id":"C","act":"unreact","digest":"d","reason":"EYES"}]]', JSON.stringify(sent));
  fetch = reading;
  check("a comment's menu hides it through the issue's route",
    el("iv-tl").innerHTML.includes('data-text-menu="C"') && JSON.stringify(hid) === '[["/api/issue/text",{"number":"12","id":"C","act":"hide","digest":"d","reason":"SPAM"}]]'
    && el("iv-tl").innerHTML.includes("This comment was marked as spam."), JSON.stringify(hid));
  check("other issues of the same type and area are named", body.includes("Looks related") && body.includes("date picker"));
  const menuButton = (isConnected, left) => ({ isConnected, dataset: { issueMenu: "setlabel", issueOne: "12" },
    getBoundingClientRect() { return this.isConnected ? { bottom: 300, left } : { bottom: 0, left: 0 }; } });
  const menuLeft = async redrawn => {
    const button = menuButton(true, 400), { querySelectorAll } = document;
    ISSUE_OPTIONS.at = 0;
    openIssueMenu(button);
    button.isConnected = false;
    document.querySelectorAll = sel => (sel === '[data-issue-menu="setlabel"]' ? redrawn : querySelectorAll(sel));
    await drain();
    document.querySelectorAll = querySelectorAll;
    closeIssueMenu();
    return el("issue-menu").style.left;
  };
  reply = url => (url === "/api/issue/options" ? { ok: true, labels: [], milestones: [] } : full);
  const drawnAt = [await menuLeft([menuButton(true, 500)]), await menuLeft([])];
  check("a menu whose button was redrawn moves to the new one, or stays", drawnAt.join() === "500px,400px", drawnAt.join());
  // A comment, from the box under the issue.
  let sayBox = { value: "", disabled: false }, sayHTML = el("iv-say").innerHTML;
  el("iv-say").querySelector = () => sayBox;
  // Drawing the box replaces it with an enabled one that holds the draft.
  Object.defineProperty(el("iv-say"), "innerHTML", { get: () => sayHTML, set(html) {
    sayHTML = html;
    sayBox = { value: (/<textarea[^>]*>([^<]*)</.exec(html) || ["", ""])[1], disabled: false };
  } });
  posts.length = 0; answer = () => ({ error: "GitHub did not post the comment: no" });
  sayBox.value = "Hello"; reviewInput({ target: { dataset: { pvrDraft: "new:12" }, value: "Hello" } });
  await postIssueComment("12");
  check("a refused comment keeps its text", sayBox.value === "Hello" && reviewDraft("new:12") === "Hello" && !sayBox.disabled && toastText().includes("did not post"));
  answer = () => ({ ok: true });
  await drain(); await postIssueComment("12");
  check("a posted one shows at once and empties the box", posts.length === 2 && posts[1][0] === "/api/issue/comment" && posts[1][1].body === "Hello"
    && sayBox.value === "" && reviewDraft("new:12") === "" && el("iv-tl").innerHTML.includes("Hello"));
  await drain();
  const home = issueTaskHome();
  check("a task box is written through the issue's own route", home.route === "/api/issue/task" && home.name.number === "12" && convTexts(home.data()).some(t => t.id === "C"));
  const reads = asked.length;
  readIssue("12");
  check("an issue just read is not read again", asked.length === reads);
  const failed = ISSUE_READS.get("12");
  Object.assign(failed, { at: Date.now() - PR_CONV_EVERY_MS, error: "no" });
  readIssue("12");
  check("one that could not be read waits longer", asked.length === reads, asked.slice(reads).join());
  failed.at = Date.now() - PR_CONV_RETRY_MS;
  readIssue("12"); await drain();
  check("and is then read again", asked.slice(reads).join() === "/api/issue?number=12" && !ISSUE_READS.get("12").error, asked.slice(reads).join());
  reply = () => ({ error: "GitHub did not return issue #13" });
  press("j"); await settle();
  check("j steps to the next issue", ISSUE_OPEN === "13", ISSUE_OPEN);
  check("an issue that cannot be read says so", el("iv-tl").innerHTML.includes("GitHub did not return issue #13"));
  closeInnermostView();
  check("closing lands back on the list", el("issueview").hidden && location.hash === "#issues", location.hash);
  const alone = { ...full, ...ROWS[3], timeline: [], pulls: [] };
  const list14 = pull => ({ issues: [...ROWS.slice(0, 3), { ...ROWS[3], pull }], version: "4", reading: false, complete: true, total: 4, closed: 7, error: null });
  const says = (...words) => words.every(t => (el("iv-acts").innerHTML + el("iv-stand").innerHTML).includes(t));
  reply = () => alone;
  openIssue(14); await settle();
  check("an open issue nobody works on says so in the header and the card", says("Start task", "Nobody works on this yet"), el("iv-stand").innerHTML);
  reply = url => (url.startsWith("/api/issues") ? list14(ROWS[1].pull) : alone);
  await loadIssues();
  check("a pull request the list links to it changes both", says("Open #90", "A pull request works on this") && !says("Add to Tasks"),
    el("iv-acts").innerHTML + el("iv-stand").innerHTML);
  reply = url => (url.startsWith("/api/issues") ? list14(null) : alone);
  await loadIssues();
  closeInnermostView();
  const openPull = openPRView, pullsOpened = [];
  openPRView = number => { pullsOpened.push(number); enterView(`pr=${number}`); };
  reply = url => (url === "/api/issue?number=90" ? { ok: true, is_pull: true } : full);
  openIssue(12); openIssue(90); await settle();
  check("a pull request's number switches to the pull request", pullsOpened.join() === "90" && el("issueview").hidden
    && location.hash === "#pr=90" && !ISSUE_READS.has("90"), `${pullsOpened.join()} ${location.hash}`);
  check("which takes the issue view's place", viewsUnder().join() === "issue=12", viewsUnder().join());
  openPRView = openPull;
  leaveView("pr=90"); await settle();
  closeInnermostView();
  reply = url => (url === "/api/issue/state" ? { ok: true }
    : url.startsWith("/api/issues") ? { issues: ROWS, version: "5", reading: false, complete: true, total: 4, closed: 7, error: null }
    : { ...full, state: "issue_completed" });
  setIssuesState([12], "closed"); await drain();
  openIssue(12); await settle();
  check("an issue closed from the list is read again when opened", el("iv-acts").innerHTML.includes("Reopen"), el("iv-acts").innerHTML);
  closeInnermostView();
  await editIssues([{ number: 12, label: "web", on: true }], false); await drain();
  const read = asked.length;
  openIssue(12); await drain();
  check("and so is one labelled from the list", asked.slice(read).includes("/api/issue?number=12"), asked.slice(read).join());
  const say = text => reviewInput({ target: { dataset: { pvrDraft: "new:12" }, value: text } });
  posts.length = 0; say("Once");
  click("issue-act", "comment"); click("issue-act", "closewith", { issueOne: "12" });
  check("Close with comment waits for a comment being sent", !ISSUE_ASK && toastText() === ISSUE_BUSY_TEXT, toastText());
  await drain(); say("Later");
  editIssues([{ number: 12, label: "web", on: true }], false); click("issue-act", "comment"); await drain();
  check("and a comment for a change being sent", posts.map(p => p[0]).join() === "/api/issue/comment,/api/issue/edit"
    && reviewDraft("new:12") === "Later", JSON.stringify(posts));
  say("");
  closeInnermostView();
  const quick = fetch;
  let land;
  const slow = url => {
    const before = quick(url);
    return url.startsWith("/api/issue?") ? new Promise(r => { land = () => r(before); }) : before;
  };
  fetch = slow;
  ISSUE_READS.get("12").at = 0;
  openIssue(12); setIssuesState([12], "open"); await drain();
  fetch = quick;
  land(); await drain();
  const listed = reply;
  reply = url => (url.startsWith("/api/issue?") ? full : listed(url));
  refreshIssues(); await drain();
  check("an issue reopened while it is being read is read again", !el("iv-acts").innerHTML.includes("Reopen"), el("iv-acts").innerHTML);
  reply = url => (url.startsWith("/api/issue?") ? { ...full, timeline: [] } : listed(url));
  ISSUE_READS.get("12").at = 0;
  fetch = slow; readIssue("12"); fetch = quick;
  say("Meanwhile"); await postIssueComment("12");
  land(); await drain();
  check("a comment posted while the issue is being read stays", el("iv-tl").innerHTML.includes("Meanwhile"), el("iv-tl").innerHTML);
  closeInnermostView();
  for (const [what, said, kept] of [["refused", { error: "no" }, "Slow"], ["posted", { ok: true }, ""]]) {
    answer = () => said;
    say("Slow"); openIssue(12); click("issue-act", "comment");
    closeInnermostView(); openIssue(12);
    check(`a comment being sent keeps a reopened box disabled, before it is ${what}`, sayBox.disabled && sayBox.value === "Slow", JSON.stringify(sayBox));
    closeInnermostView(); await drain(); openIssue(12);
    check(`a comment ${what} while the view was closed leaves an enabled box`, !sayBox.disabled && sayBox.value === kept, JSON.stringify(sayBox));
    await drain(); closeInnermostView();
  }

  click("issue-menu", "sort"); closeIssue();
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
  click("issue-state", "open"); filter("stand", "pull"); pick("group", "stand");
  click("issue-state", "closed"); await settle();
  check("where an issue stands neither filters nor splits the closed ones",
    shown() === "6" && !list().includes("data-issue-fold") && el("issue-clear").hidden && !picks().includes("Has a pull request") && !issueMenuHTML("group").includes('"stand"'), list());
  click("issue-state", "open");
  check("the open ones keep that filter and group", shown() === "12" && list().includes('data-issue-fold="Has a pull request"'), list());

  showDeck("queue");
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
