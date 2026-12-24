"use strict";

// ---------------------------------------------------------------------------
// Acting on issues: ticking them, putting them in Tasks, closing and reopening
// ---------------------------------------------------------------------------
// The ticked issues, by number, and the box ticked last, where a Shift-click starts from.
const ISSUE_PICKED = new Set();
let ISSUE_PICKED_LAST = null;
// What the dialog asks about, as `{kind, numbers, start, titles}`, or null while it is shut.
// `titles` are from when it opened, since an issue can leave the list meanwhile.
let ISSUE_ASK = null;
// The issues with a change on its way, by number. A second press would send it twice.
const ISSUE_BUSY = new Set();
const ISSUE_BUSY_TEXT = "Still sending the last change…";
// More cards at once would bury the Not started column, and starting them this machine.
const ISSUE_CARDS_MAX = 20;
// A close with a comment is two lookups and two writes, each with the server's 30 seconds.
const ISSUE_WRITE_TIMEOUT_MS = 130000;

// The labels and milestones an issue can get, or why they could not be read.
let ISSUE_OPTIONS = { labels: [], milestones: [], at: 0, error: null };
const ISSUE_OPTIONS_MS = 300000;
// More at once would make a report nobody reads.
const ISSUE_CHECK_MAX = 50;
// Issues with a comment on its way to GitHub, so a second press sends nothing.
const ISSUE_SAYING = new Set();

const manyIssues = n => `${n} issue${n === 1 ? "" : "s"}`;

/* The task card made from issue `number`, or null. */
function issueWork(number) {
  return ((STATE && STATE.todos) || []).find(t => (t.issues || []).includes(Number(number))) || null;
}

/* --- ticking ------------------------------------------------------------ */

function pickIssues(numbers, on) {
  for (const n of numbers) {
    if (on) ISSUE_PICKED.add(n);
    else ISSUE_PICKED.delete(n);
  }
  renderIssues();
}

/* Ticks one issue, or with Shift every one between it and the last. */
function pickIssue(number, range) {
  const on = !ISSUE_PICKED.has(number);
  const order = issuesShown().map(i => i.number);
  const from = order.indexOf(ISSUE_PICKED_LAST), to = order.indexOf(number);
  ISSUE_PICKED_LAST = number;
  pickIssues(range && from >= 0 && to >= 0 ? order.slice(Math.min(from, to), Math.max(from, to) + 1) : [number], on);
}

// The box in front of a row, a group or the whole list. `attrs` says which.
const issueBox = (attrs, on, name) =>
  `<label class="ibox"><input type="checkbox" ${attrs}${on ? " checked" : ""} aria-label="${esc(name)}"></label>`;
const allPicked = rows => rows.length > 0 && rows.every(i => ISSUE_PICKED.has(i.number));

/* The bar over the list while issues are ticked, in the filters' place. */
function issueBulkHTML() {
  const act = (kind, text, cls = "") => `<button class="rbtn tiny${cls}" data-issue-act="${kind}">${text}</button>`;
  return issueBox(`data-issue-boxes=""`, allPicked(issuesShown()), "Select every issue shown")
    + `<b>${ISSUE_PICKED.size} selected</b>`
    + (ISSUE_SHOW.state === "closed" ? act("reopen", "Reopen")
      : act("work", "Add to Tasks", " go") + act("start", "Start now") + act("check", "Check with Claude") + act("close", "Close…", " stop"))
    + `<span class="ibtns">${issueMenuButton("setlabel", "Label")}${issueMenuButton("setmilestone", "Milestone")}</span>`
    + `<span class="sp"></span><button class="pvlink" data-issue-act="copy">Copy as a list</button>`
    + `<button class="pvlink" data-issue-act="none">Clear selection <span class="mono">esc</span></button>`;
}

// What a click on one of the opened issue's buttons is read by.
const issueOneAttrs = (kind, i) => `data-issue-act="${kind}" data-issue-one="${i.number}"`;

// The other ways to hand on an issue nobody works on.
const ISSUE_HAND_ON = [["work", "Add to Tasks"], ["check", "Check with Claude"]];

/* The header's button for the opened issue: its next step. */
function issueActsHTML(i) {
  if (!issueOpenState(i)) return `<button class="rbtn" ${issueOneAttrs("reopen", i)}>Reopen</button>`;
  const card = issueWork(i.number);
  if (i.pull) return issuePull(i.pull, "rbtn go", `Open #${esc(i.pull.number)}`);
  if (card && card.session) return `<button class="rbtn go" data-issue-session="${esc(card.id)}">Open its session</button>`;
  return splitButton(issueOneAttrs("start", i), "Start task", card ? "" : "issue", { cls: "go" });
}

function issueMenuActs() {
  const i = issueData();
  return i ? ISSUE_HAND_ON.map(([kind, name]) => `<button role="menuitem" ${issueOneAttrs(kind, i)}>${name}</button>`).join("") : "";
}

/* The card that says who works on the opened issue, with what else can be done about it. */
function issueStandHTML(i) {
  if (!i || !issueOpenState(i)) return "";
  const button = (kind, name) => `<button class="rbtn" ${issueOneAttrs(kind, i)}>${name}</button>`;
  const card = issueWork(i.number);
  const word = i.pull ? "A pull request works on this" : !card ? "Nobody works on this yet" : card.session ? "A task works on this" : "Saved in Tasks, not started";
  return `<div class="pvstand s-idle"><b><span>${word}</span></b><div class="acts">`
    + `${i.pull || card ? "" : ISSUE_HAND_ON.map(([kind, name]) => button(kind, name)).join("")}${button("close", "Close…")}</div></div>`;
}

/* --- the dialog --------------------------------------------------------- */

const issueNames = numbers => `<div class="idlglist">${numbers.map(n => {
  const i = issueByNumber(n) || issueData();
  return `<div class="idlgrow"><span class="mono">#${n}</span><span>${esc(i.title)}</span>${issueStand(i) === "free" ? "" : `<span class="chip warn">${ISSUE_STANDS[issueStand(i)]}</span>`}</div>`;
}).join("")}</div>`;

const issueChoice = (name, value, title, text, { on = false, off = false } = {}) =>
  `<label${off ? ` class="t-faint"` : ""}><input type="radio" name="${name}" value="${value}"${on ? " checked" : ""}${off ? " disabled" : ""}> ${title} <span>${text}</span></label>`;

function openIssueAsk(ask, html) {
  ISSUE_ASK = ask;
  el("issue-form").innerHTML = html;
  el("issuedlg").hidden = false;
  const first = el("issue-form").querySelector("input[type=radio]:checked");
  if (first) first.focus();
}

function closeIssueAsk() {
  ISSUE_ASK = null;
  el("issuedlg").hidden = true;
  const field = el("issue-form").querySelector("prompt-field");
  if (field) field.release();
}

const issueAskActs = (note, ok, cls) => `<div class="composeacts"><span class="t-faint">${note}</span><span class="sp"></span>
  <button type="button" class="rbtn" data-issue-act="cancel">Cancel</button><button type="submit" class="rbtn ${cls}" id="issue-ask-ok">${ok}</button></div>`;

function askCloseIssues(numbers, comment = "") {
  const one = numbers.length === 1;
  const busy = numbers.filter(n => issueStand(issueByNumber(n) || issueData()) !== "free");
  openIssueAsk({ kind: "close", numbers }, `<div class="composehead">Close ${manyIssues(numbers.length)}?</div>${issueNames(numbers)}
    ${busy.length ? `<div class="composenote t-warn">${busy.length === 1 ? `#${busy[0]} already has` : `${busy.length} of these already have`} a task or a pull request. Closing the issue leaves that as it is.</div>` : ""}
    <div class="ireason">${issueChoice("reason", "completed", "Completed", "The work is done.", { on: true })}
      ${issueChoice("reason", "not_planned", "Not planned", "It will not be done, or no longer applies.")}</div>
    <textarea name="comment" placeholder="Add a comment to ${one ? "it" : "each"} (optional)">${esc(comment)}</textarea>
    ${issueAskActs(`This closes ${one ? "it" : "them"} on GitHub. You can reopen ${one ? "it" : "them"} later.`, `Close ${manyIssues(numbers.length)}`, "stop")}`);
}

const issueFullTitle = n => (issueByNumber(n) || issueData()).title;

/* The prompt of a card for `numbers`. `Closes` is what links the pull request to its issue. */
function issuePrompt(numbers, titleOf = issueFullTitle) {
  const title = n => titleOf(n).replace(/\s+/g, " ");
  if (numbers.length === 1) {
    return `Work on issue #${numbers[0]}: ${title(numbers[0])}\n\nRead it with its comments first (\`gh issue view ${numbers[0]} --comments\`). `
      + `The pull request that resolves it says \`Closes #${numbers[0]}\`.`;
  }
  return `Work on these issues together, in one pull request:\n${numbers.map(n => `- #${n} ${title(n)}`).join("\n")}\n\n`
    + "Read each with its comments first (`gh issue view <number> --comments`). "
    + "The pull request says `Closes #<number>` for each one it resolves.";
}

/* Puts issues in Tasks, at once for a single one, else after asking for one card or one each.
   With `start`, issues whose card has no session yet get that card started. */
function askWorkIssues(numbers, start) {
  const standing = stand => numbers.filter(n => issueStand(issueByNumber(n) || issueData()) === stand);
  const free = standing("free");
  const saved = start ? [...new Set(standing("work").map(issueWork))].filter(card => !card.session) : [];
  if (!free.length && !saved.length) { toast("Every selected issue already has a task or a pull request", null, true); return; }
  if (free.length <= 1) {
    const groups = [...free.map(n => [n]), ...saved.map(card => card.issues)];
    if (groups.length > ISSUE_CARDS_MAX) toast(`At most ${ISSUE_CARDS_MAX} sessions start at a time`, null, true);
    else makeIssueCards(groups, start);
    return;
  }
  const out = numbers.length - free.length, tooMany = free.length > ISSUE_CARDS_MAX;
  // Issues from different areas rarely belong in one pull request.
  const each = !tooMany && new Set(free.map(n => issueByNumber(n).areas[0] || "")).size > 1;
  const titles = new Map(free.map(n => [n, issueFullTitle(n)]));
  openIssueAsk({ kind: "work", numbers: free, start, titles }, `<div class="composehead">${start ? "Start now:" : "Add to Tasks:"} ${manyIssues(free.length)}</div>
    ${out ? `<div class="composenote">${out} of the ${numbers.length} selected already ${out === 1 ? "has" : "have"} a task or a pull request and ${out === 1 ? "is" : "are"} left out.</div>` : ""}
    ${issueNames(free)}
    <div class="ireason">${issueChoice("cards", "one", "One card for all of them", "One session, one pull request. Good for a batch of follow-ups.", { on: !each })}
      ${issueChoice("cards", "each", "One card each", tooMany ? `At most ${ISSUE_CARDS_MAX} at a time.` : `${free.length} sessions, ${free.length} pull requests.`, { on: each, off: tooMany })}</div>
    <div class="composefield"><prompt-field placeholder="The card's prompt">${esc(issuePrompt(free))}</prompt-field></div>
    ${issueAskActs("", "", "go")}`);
  issueAskChanged(each);
}

/* Follows the pick between one card and one each. The prompt to edit belongs to one card. */
function issueAskChanged(each) {
  const { numbers, start } = ISSUE_ASK;
  const field = el("issue-form").querySelector("prompt-field");
  field.release();
  field.parentNode.hidden = each;
  el("issue-ask-ok").textContent = start ? (each ? `Start ${numbers.length} sessions` : "Start one session")
    : (each ? `Add ${numbers.length} cards` : "Add one card");
}

function sendIssueAsk() {
  const { kind, numbers, start, titles } = ISSUE_ASK;
  const form = el("issue-form");
  const picked = form.querySelector("input[type=radio]:checked").value;
  const field = form.querySelector("prompt-field, textarea"), one = kind === "work" && picked === "one";
  if (one && field.holdFor(el("issue-ask-ok"), sendIssueAsk)) return;
  const text = field.value;
  if (one && !text.trim()) { toast("write the prompt first", null, true); return; }
  closeIssueAsk();
  if (kind === "close") setIssuesState(numbers, "closed", picked, text);
  else if (picked === "each") makeIssueCards(numbers.map(n => [n]), start, null, n => titles.get(n));
  else makeIssueCards([numbers], start, text);
}

/* --- writing ------------------------------------------------------------ */

/* Sends one change to the board and returns its answer, or throws with the reason. */
async function issueSend(route, payload) {
  if (FIXTURE) return fixtureIssueSend(route, payload);
  let res;
  try {
    res = await fetchWithin(route, { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify(payload) }, ISSUE_WRITE_TIMEOUT_MS);
  } catch (err) {
    throw new Error(err.name === "AbortError" ? "no answer in time" : "the board did not answer");
  }
  const body = await res.json().catch(() => ({}));
  if (!res.ok || !body.ok) throw new Error(body.error || body.message || `the board refused this (${res.status})`);
  return body;
}

/* Runs `send` for each item in turn, since GitHub limits writes made at once. Returns the
   answers as `[item, answer]`, and a line for each failure. */
async function issueEach(items, doing, send) {
  const done = [], failed = [];
  for (const [at, item] of items.entries()) {
    if (items.length > 1) toast(`${doing} ${at + 1} of ${items.length}…`);
    try { done.push([item, await send(item)]); }
    catch (err) { failed.push(String(err.message || err)); }
  }
  return { done, failed };
}

function holdIssues(numbers, on) {
  for (const n of numbers) {
    if (on) ISSUE_BUSY.add(n);
    else ISSUE_BUSY.delete(n);
  }
}

/* Closes or reopens issues on GitHub. One that failed stays ticked. */
async function setIssuesState(numbers, state, reason, comment) {
  const closing = state === "closed";
  holdIssues(numbers, true);
  const { done, failed } = await issueEach(numbers, closing ? "Closing" : "Reopening",
    number => issueSend(`${API}issue/state`, { number: String(number), state, reason, comment }))
    .finally(() => holdIssues(numbers, false));
  const changed = done.map(([number]) => number);
  // What was written under the issue went out with the close.
  for (const [n, body] of done) if (!body.warning && comment && comment === reviewDraft(`new:${n}`)) keepReviewDraft(`new:${n}`, "");
  const held = closing ? ISSUES : ISSUES_CLOSED;
  held.rows = held.rows.filter(i => !changed.includes(i.number));
  // Read again when next shown, with the issues just closed at the top.
  if (closing) ISSUES_CLOSED = { rows: [], next: null, state: "idle", error: null, seq: ISSUES_CLOSED.seq + 1 };
  if (closing && ISSUE_SHOW.state === "closed") loadClosedIssues(true);
  pickIssues(changed, false);
  loadIssues();
  issuesWritten(changed);
  const said = changed.length ? `${closing ? "Closed" : "Reopened"} ${changed.length === 1 ? `#${changed[0]}` : manyIssues(changed.length)}` : "";
  const trouble = failed.concat(done.map(([, body]) => body.warning).filter(Boolean));
  toast([said, trouble.length > 1 ? `${trouble.length} problems, the first: ${trouble[0]}` : trouble[0]].filter(Boolean).join(". "),
    closing && changed.length ? () => setIssuesState(changed, "open") : null, trouble.length > 0);
}

/* Saves a task card for each group of issues, and starts it with `start`. A group that has
   a card already only gets it started. `prompt` is the text to use for a single card. */
async function makeIssueCards(groups, start, prompt, titleOf = issueFullTitle) {
  // Built before the first is sent, since an issue can leave the list during a long run.
  const sends = new Map(groups.map(numbers => {
    const card = start && issueWork(numbers[0]);
    return [numbers, card ? { action: "start", id: card.id } : {
      action: "add", start, issues: numbers, prompt: prompt || issuePrompt(numbers, titleOf),
      // Several issues have no title of their own, so the card gets an automatic one.
      title: numbers.length === 1 ? titleOf(numbers[0]) : null,
    }];
  }));
  holdIssues(groups.flat(), true);
  const { done, failed } = await issueEach(groups, start ? "Starting" : "Adding",
    numbers => issueSend(`${API}todo`, sends.get(numbers)));
  pickIssues(done.flatMap(([numbers]) => numbers), false);
  ETAG = null;
  // Held until the new cards are known, which is what then stops another one.
  await poll().finally(() => holdIssues(groups.flat(), false));
  render(true);
  issueWorkChanged();
  const bodies = done.map(([, body]) => body), n = bodies.length;
  for (const body of bodies) if (body.session) noteSessionView(body.session, body);
  const said = n ? (start ? `Started ${n === 1 ? "one session" : `${n} sessions`}` : `Added ${n === 1 ? "one card" : `${n} cards`} to Tasks`) : "";
  // The board saves a card before it starts it, so a failed start can leave one behind.
  const left = start && failed.length ? groups.map(([number]) => issueWork(number)).filter(card => card && !card.session).length : 0;
  const text = [said, failed[0], left && `${left === 1 ? "Its card is" : `${left} cards are`} saved in Tasks`].filter(Boolean).join(". ");
  if (start) toast(text, n === 1 ? () => openWorkSession(bodies[0].session) : null, failed.length > 0, "Open it");
  else toast(text, n ? () => removeIssueCards(bodies.map(b => b.added)) : null, failed.length > 0);
}

async function removeIssueCards(ids) {
  const { failed } = await issueEach(ids, "Removing", id => issueSend(`${API}todo`, { action: "remove", id }));
  ETAG = null;
  await poll();
  render(true);
  issueWorkChanged();
  toast(failed[0] || "Taken out of Tasks", null, failed.length > 0);
}

/* What the board would answer, on the fixture's own data. */
function fixtureIssueSend(route, payload) {
  const f = FIXTURE_STATE.issues, id = `made-${FIXTURE_STATE.todos.length}`;
  if (route === `${API}issue/state`) {
    const [from, to] = payload.state === "closed" ? ["issues", "closed_issues"] : ["closed_issues", "issues"];
    const row = f[from].find(i => String(i.number) === payload.number);
    f[from] = f[from].filter(i => i !== row);
    if (row) f[to] = [{ ...row, state: payload.state === "open" ? "issue_open" : payload.reason === "completed" ? "issue_completed" : "issue_skipped", closed: now() }, ...f[to]];
    Object.assign(f, { total: f.issues.length, closed: f.closed_issues.length });
  } else if (route === `${API}issue/edit`) {
    const row = f.issues.concat(f.closed_issues).find(i => String(i.number) === payload.number);
    if ("label" in payload) row.labels = row.labels.filter(l => l.name !== payload.label).concat(payload.on ? FIXTURE_STATE.issue_options.labels.filter(l => l.name === payload.label) : []);
    else row.milestone = payload.milestone;
  } else if (route === `${API}issue/comment`) {
    const details = FIXTURE_STATE.issue_details, held = details[payload.number] || {};
    details[payload.number] = { ...held, timeline: (held.timeline || []).concat({ kind: "comment", ...myComment(payload.body) }) };
  } else if (payload.action === "remove") STATE.todos = STATE.todos.filter(t => t.id !== payload.id);
  else if (payload.action === "start") {
    const session = `rocket-pr-${payload.id}-work`;
    Object.assign(STATE.todos.find(t => t.id === payload.id), { started_at: now(), session, running: true });
    return { ok: true, session };
  } else {
    STATE.todos.unshift({ id, prompt: payload.prompt, title: null, auto_title: payload.title, issues: payload.issues, created_at: now(),
      started_at: payload.start ? now() : null, session: payload.start ? `rocket-pr-${id}-work` : null, running: payload.start });
    return { ok: true, [payload.start ? "session" : "added"]: payload.start ? `rocket-pr-${id}-work` : id };
  }
  return { ok: true };
}

/* --- labels and milestones ---------------------------------------------- */

/* Reads the repo's labels and milestones into `ISSUE_OPTIONS` unless a recent read holds them. Whether it read them. */
async function loadIssueOptions() {
  if (ISSUE_OPTIONS.at && !ISSUE_OPTIONS.error && Date.now() - ISSUE_OPTIONS.at < ISSUE_OPTIONS_MS) return false;
  try {
    let body = FIXTURE && FIXTURE_STATE.issue_options;
    if (!body) {
      const res = await fetchWithin(`${API}issue/options`, { cache: "no-store" }, ISSUE_WRITE_TIMEOUT_MS);
      body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `status ${res.status}`);
    }
    ISSUE_OPTIONS = { labels: body.labels, milestones: body.milestones, at: Date.now(), error: null };
  } catch (err) {
    ISSUE_OPTIONS = { ...ISSUE_OPTIONS, at: Date.now(), error: String(err.message || err) };
  }
  return true;
}

/* Reads what the open menu offers, then draws it again under `button`. */
async function readIssueOptions(button) {
  const menu = ISSUE_MENU;
  if (!await loadIssueOptions() || ISSUE_MENU !== menu) return;
  // The issue view may have been redrawn meanwhile, with a new button in place of this one.
  const now = button.isConnected ? button
    : [...document.querySelectorAll(`[data-issue-menu="${menu}"]`)].find(b => b.dataset.issueOne === button.dataset.issueOne);
  if (now) showIssueMenu(now);
  else el("issue-menu").innerHTML = issueMenuHTML(menu);
}

const issuesFor = numbers => numbers.map(n => issueByNumber(n) || (String(n) === ISSUE_OPEN && issueData())).filter(Boolean);
const hasLabel = (i, name) => i.labels.some(l => l.name === name);

/* The menu that changes the issues in `ISSUE_MENU_FOR`. A tick means all of them have it. */
function issueSetMenuHTML(menu, item) {
  const { labels, milestones, at, error } = ISSUE_OPTIONS;
  const list = issuesFor(ISSUE_MENU_FOR);
  if (!at) return `<div class="empty">${waitLine("Reading from GitHub")}</div>`;
  if (error) return `<div class="empty">${esc(error)}</div>`;
  if (menu === "setlabel") {
    return labels.map(l => item(l.name, issueLabel(l), null, list.every(i => hasLabel(i, l.name)))).join("")
      || `<div class="empty">This repo has no labels.</div>`;
  }
  return milestones.map(m => item(m, esc(m), null, list.every(i => i.milestone === m))).join("")
    + (list.some(i => i.milestone) ? item("", "No milestone", null, false) : milestones.length ? "" : `<div class="empty">This repo has no open milestones.</div>`);
}

/* Applies a pick from that menu. A label all of them have comes off, else it goes on the rest. */
function pickIssueSet(menu, value, numbers) {
  const list = issuesFor(numbers);
  if (menu === "setlabel") {
    const on = !list.every(i => hasLabel(i, value));
    editIssues(list.filter(i => hasLabel(i, value) !== on).map(i => ({ number: i.number, label: value, on })), true);
    return;
  }
  editIssues(list.filter(i => (i.milestone || "") !== value).map(i => ({ number: i.number, milestone: value || null })), true);
}

/* Makes each change on GitHub and shows it at once. `undoable` offers to put things back. */
async function editIssues(edits, undoable) {
  if (!edits.length) return;
  const numbers = edits.map(e => e.number);
  if (numbers.some(n => ISSUE_BUSY.has(n))) { toast(ISSUE_BUSY_TEXT); return; }
  // Only for a pick, since an issue can be in no loaded list by the time of an Undo.
  const back = undoable && new Map(edits.map(e => [e, "label" in e ? { ...e, on: !e.on } : { ...e, milestone: issuesFor([e.number])[0].milestone || null }]));
  holdIssues(numbers, true);
  const { done, failed } = await issueEach(edits, "Changing", e => issueSend(`${API}issue/edit`, { ...e, number: String(e.number) }))
    .finally(() => holdIssues(numbers, false));
  for (const [e] of done) {
    const row = issueByNumber(e.number);
    if (row && "label" in e) {
      const color = (ISSUE_OPTIONS.labels.find(l => l.name === e.label) || {}).color || "";
      row.labels = row.labels.filter(l => l.name !== e.label).concat(e.on ? [{ name: e.label, color }] : []);
    } else if (row) row.milestone = e.milestone;
  }
  renderIssues();
  loadIssues();
  issuesWritten(done.map(([e]) => e.number));
  const what = done.length === 1 ? `#${done[0][0].number}` : manyIssues(done.length);
  const first = done.length && done[0][0];
  const said = !first ? "" : "label" in first ? (first.on ? `Labelled ${what} ${first.label}` : `Took ${first.label} off ${what}`)
    : first.milestone ? `Put ${what} in ${first.milestone}` : `Took ${what} out of the milestone`;
  toast([said, failed[0]].filter(Boolean).join(". "), undoable && first ? () => editIssues(done.map(([e]) => back.get(e)), false) : null, failed.length > 0);
}

/* --- comments and task boxes -------------------------------------------- */

/* The box under the opened issue. Drawn once per issue and state, so a read of the issue
   never takes the caret out of it. */
function drawIssueSay(i) {
  const host = el("iv-say"), key = i ? `${ISSUE_OPEN} ${issueOpenState(i)}` : "";
  if (host.dataset.drawn !== key) {
    host.dataset.drawn = key;
    host.innerHTML = i ? reviewCommentBox(ISSUE_OPEN, (issueOpenState(i)
      ? `<button class="rbtn" data-issue-act="closewith" data-issue-one="${ISSUE_OPEN}">Close with comment…</button>` : "")
      + `<button class="rbtn go" data-issue-act="comment">Comment</button>`) : "";
  }
  const box = host.querySelector("textarea");
  if (box) box.disabled = ISSUE_SAYING.has(ISSUE_OPEN);
}

async function postIssueComment(number) {
  const key = `new:${number}`, body = draftText(key);
  if (body == null || ISSUE_SAYING.has(number)) return;
  ISSUE_SAYING.add(number);
  drawIssueSay(issueData());
  let failed = null;
  try { await issueSend(`${API}issue/comment`, { number, body }); }
  catch (err) { failed = String(err.message || err); }
  ISSUE_SAYING.delete(number);
  if (!failed) {
    keepReviewDraft(key, "");
    const box = ISSUE_OPEN === number && el("iv-say").querySelector("textarea");
    if (box) box.value = "";
    const data = (ISSUE_READS.get(number) || {}).data;
    if (data && !FIXTURE) data.timeline.push({ kind: "comment", ...myComment(body) });
    if (ISSUE_OPEN === number) drawIssue();
  }
  if (ISSUE_OPEN) drawIssueSay(issueData());
  if (failed) toast(failed, null, true);
  // After a failure too, since a write that timed out may have landed.
  rereadIssue(number);
}

/* Where a task box of the open issue is read, written and drawn. */
function issueTaskHome() {
  const number = ISSUE_OPEN;
  return {
    route: `${API}issue/task`,
    texts: `${API}issue/text`,
    name: { number },
    data: () => (ISSUE_READS.get(number) || {}).data,
    draw() {
      if (ISSUE_OPEN === number) drawIssue();
    },
    done(failed) {
      this.draw();
      if (failed || (ISSUE_READS.get(number) || {}).busy) rereadIssue(number);
    },
  };
}

/* --- checking with Claude ----------------------------------------------- */

/* Starts a session that says which issues still apply. It changes nothing itself. */
async function checkIssues(numbers) {
  if (numbers.length > ISSUE_CHECK_MAX) { toast(`Claude can check at most ${ISSUE_CHECK_MAX} at a time`, null, true); return; }
  const list = issuesFor(numbers), one = list.length === 1;
  const prompt = `Check whether ${one ? "this issue still applies" : "these issues still apply"} to the code on \`${STATE.project.trunk || "main"}\`:\n`
    + `${list.map(i => `- #${i.number} ${i.title.replace(/\s+/g, " ")}`).join("\n")}\n\n`
    + "This is a check only. Change no code, and do not close, label or comment on anything.\n\n"
    + "Read each one with its comments (`gh issue view <number> --comments`), then look at the code and the merged pull requests. "
    + "Say for each whether it still applies, is done already or no longer makes sense, with the file, commit or pull request that shows it. "
    + "Say so when you cannot tell.\n\n"
    + "End with two lines of numbers to close, one for completed and one for not planned, such as `#12 #34`. "
    + "Pasted into the search of the board's Issues tab, such a line finds those issues.";
  toast(`Starting a check of ${manyIssues(list.length)}…`);
  holdIssues(numbers, true);
  try {
    const body = await issueSend(`${API}todo`, { action: "add", start: true, plain: true, prompt,
      title: one ? `Check #${list[0].number}: ${list[0].text}` : `Check ${manyIssues(list.length)}` });
    noteSessionView(body.session, body);
    pickIssues(numbers, false);
    ETAG = null;
    await poll();
    render(true);
    toast(`Claude is checking ${one ? `#${list[0].number}` : manyIssues(list.length)}`, () => openWorkSession(body.session), false, "Open it");
  } catch (err) { toast(String(err.message || err), null, true); }
  finally { holdIssues(numbers, false); }
}

/* Copies issues as a Markdown list of links. */
function copyIssues(numbers) {
  const list = numbers.map(issueByNumber).filter(Boolean);
  copySelection(list.map(i => `- [#${i.number} ${i.title.replace(/([[\]\\])/g, "\\$1")}](${i.url})`).join("\n"), `${manyIssues(list.length)} as a list`);
}

// Which issues are in Tasks as last drawn, so a change there redraws the list.
let ISSUE_WORK_DRAWN = "";
function issueWorkChanged() {
  const at = JSON.stringify(((STATE && STATE.todos) || []).filter(t => (t.issues || []).length).map(t => [t.id, t.issues, t.session, t.running]));
  if (at === ISSUE_WORK_DRAWN) return;
  ISSUE_WORK_DRAWN = at;
  renderIssues();
  if (ISSUE_OPEN) drawIssue();
}

/* Handles a click on a box or an action. Whether it was one. */
function issueActClick(ev) {
  const hit = name => ev.target.closest(`[data-${name}]`);
  const box = hit("issue-box"), boxes = hit("issue-boxes"), act = hit("issue-act"), session = hit("issue-session");
  if (box) pickIssue(Number(box.dataset.issueBox), ev.shiftKey);
  else if (boxes) {
    const name = boxes.dataset.issueBoxes;
    const rows = name ? (issueGroups().find(([g]) => g === name) || ["", []])[1] : issuesShown();
    pickIssues(rows.map(i => i.number), !allPicked(rows));
  } else if (session) todoAction("opensession", session.dataset.issueSession);
  else if (act) {
    const { issueAct: kind, issueOne: one } = act.dataset;
    const numbers = one ? [Number(one)] : [...ISSUE_PICKED];
    if (kind === "cancel") closeIssueAsk();
    else if (kind === "none") pickIssues(numbers, false);
    else if (kind === "copy") copyIssues(numbers);
    // A comment and a close with comment send the same text, so each waits for the other.
    else if (kind === "comment" && ISSUE_BUSY.has(Number(ISSUE_OPEN))) toast(ISSUE_BUSY_TEXT);
    else if (kind === "comment") postIssueComment(ISSUE_OPEN);
    else if (numbers.some(n => ISSUE_BUSY.has(n)) || (kind === "closewith" && ISSUE_SAYING.has(one))) toast(ISSUE_BUSY_TEXT);
    else if (kind === "check") checkIssues(numbers);
    else if (kind === "closewith") askCloseIssues(numbers, reviewDraft(`new:${one}`));
    else if (kind === "close") askCloseIssues(numbers);
    else if (kind === "reopen") setIssuesState(numbers, "open");
    else askWorkIssues(numbers, kind === "start");
  } else return false;
  return true;
}

el("iv-body").addEventListener("input", reviewInput);
el("iv-body").addEventListener("change", ev => taskChange(ev, issueTaskHome()));
el("issue-form").addEventListener("submit", ev => { ev.preventDefault(); sendIssueAsk(); });
el("issue-form").addEventListener("change", ev => {
  if (ev.target.name === "cards") issueAskChanged(ev.target.value === "each");
});
