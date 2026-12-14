"use strict";

// ---------------------------------------------------------------------------
// Acting on issues: ticking them, putting them in Work, closing and reopening
// ---------------------------------------------------------------------------
// The ticked issues, by number, and the box ticked last, where a Shift-click starts from.
const ISSUE_PICKED = new Set();
let ISSUE_PICKED_LAST = null;
// What the dialog asks about, as `{kind, numbers, start, titles}`, or null while it is shut.
// `titles` are from when it opened, since an issue can leave the list meanwhile.
let ISSUE_ASK = null;
// The issues with a change on its way, by number. A second press would send it twice.
const ISSUE_BUSY = new Set();
// More cards at once would bury the Work column, and starting them this machine.
const ISSUE_CARDS_MAX = 20;
// A close with a comment is two lookups and two writes, each with the server's 30 seconds.
const ISSUE_WRITE_TIMEOUT_MS = 130000;

const manyIssues = n => `${n} issue${n === 1 ? "" : "s"}`;

/* The work card made from issue `number`, or null. */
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
      : act("work", "Add to Work", " go") + act("start", "Start now") + act("close", "Close…", " stop"))
    + `<span class="sp"></span><button class="pvlink" data-issue-act="copy">Copy as a list</button>`
    + `<button class="pvlink" data-issue-act="none">Clear selection <span class="mono">esc</span></button>`;
}

/* The buttons of the opened issue. */
function issueActsHTML(i) {
  const act = (kind, text, cls = "") => `<button class="rbtn${cls}" data-issue-act="${kind}" data-issue-one="${i.number}">${text}</button>`;
  if (!issueOpenState(i)) return act("reopen", "Reopen");
  const card = issueWork(i.number);
  const lead = i.pull ? issuePull(i.pull, "rbtn go", `Open #${esc(i.pull.number)}`)
    : card && card.session ? `<button class="rbtn go" data-issue-session="${esc(card.id)}">Open its session</button>`
    : act("start", "Start work", " go") + (card ? "" : act("work", "Add to Work"));
  return lead + act("close", "Close…", " stop");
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
}

const issueAskActs = (note, ok, cls) => `<div class="composeacts"><span class="t-faint">${note}</span><span class="sp"></span>
  <button type="button" class="rbtn" data-issue-act="cancel">Cancel</button><button type="submit" class="rbtn ${cls}" id="issue-ask-ok">${ok}</button></div>`;

function askCloseIssues(numbers) {
  const one = numbers.length === 1;
  const busy = numbers.filter(n => issueStand(issueByNumber(n) || issueData()) !== "free");
  openIssueAsk({ kind: "close", numbers }, `<div class="composehead">Close ${manyIssues(numbers.length)}?</div>${issueNames(numbers)}
    ${busy.length ? `<div class="composenote t-warn">${busy.length === 1 ? `#${busy[0]} already has` : `${busy.length} of these already have`} a work card or a pull request. Closing the issue leaves that as it is.</div>` : ""}
    <div class="ireason">${issueChoice("reason", "completed", "Completed", "The work is done.", { on: true })}
      ${issueChoice("reason", "not_planned", "Not planned", "It will not be done, or no longer applies.")}</div>
    <textarea name="comment" placeholder="Add a comment to ${one ? "it" : "each"} (optional)"></textarea>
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

/* Puts issues in Work, at once for a single one, else after asking for one card or one each.
   With `start`, issues whose card has no session yet get that card started. */
function askWorkIssues(numbers, start) {
  const standing = stand => numbers.filter(n => issueStand(issueByNumber(n) || issueData()) === stand);
  const free = standing("free");
  const saved = start ? [...new Set(standing("work").map(issueWork))].filter(card => !card.session) : [];
  if (!free.length && !saved.length) { toast("Every selected issue already has a work card or a pull request", null, true); return; }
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
  openIssueAsk({ kind: "work", numbers: free, start, titles }, `<div class="composehead">${start ? "Start work on" : "Add to Work:"} ${manyIssues(free.length)}</div>
    ${out ? `<div class="composenote">${out} of the ${numbers.length} selected already ${out === 1 ? "has" : "have"} a work card or a pull request and ${out === 1 ? "is" : "are"} left out.</div>` : ""}
    ${issueNames(free)}
    <div class="ireason">${issueChoice("cards", "one", "One card for all of them", "One session, one pull request. Good for a batch of follow-ups.", { on: !each })}
      ${issueChoice("cards", "each", "One card each", tooMany ? `At most ${ISSUE_CARDS_MAX} at a time.` : `${free.length} sessions, ${free.length} pull requests.`, { on: each, off: tooMany })}</div>
    <textarea name="prompt" aria-label="The card's prompt">${esc(issuePrompt(free))}</textarea>
    ${issueAskActs("", "", "go")}`);
  issueAskChanged(each);
}

/* Follows the pick between one card and one each. The prompt to edit belongs to one card. */
function issueAskChanged(each) {
  const { numbers, start } = ISSUE_ASK;
  el("issue-form").querySelector("textarea").hidden = each;
  el("issue-ask-ok").textContent = start ? (each ? `Start ${numbers.length} sessions` : "Start one session")
    : (each ? `Add ${numbers.length} cards` : "Add one card");
}

function sendIssueAsk() {
  const { kind, numbers, start, titles } = ISSUE_ASK;
  const form = el("issue-form");
  const picked = form.querySelector("input[type=radio]:checked").value;
  const text = form.querySelector("textarea").value;
  if (kind === "work" && picked === "one" && !text.trim()) { toast("write the prompt first", null, true); return; }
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
    number => issueSend("/api/issue/state", { number: String(number), state, reason, comment }))
    .finally(() => holdIssues(numbers, false));
  const changed = done.map(([number]) => number);
  const held = closing ? ISSUES : ISSUES_CLOSED;
  held.rows = held.rows.filter(i => !changed.includes(i.number));
  // Read again when next shown, with the issues just closed at the top.
  if (closing) ISSUES_CLOSED = { rows: [], next: null, state: "idle", error: null, seq: ISSUES_CLOSED.seq + 1 };
  if (closing && ISSUE_SHOW.state === "closed") loadClosedIssues(true);
  pickIssues(changed, false);
  loadIssues();
  for (const number of changed) {
    const read = ISSUE_READS.get(String(number));
    // A read under way may predate the change, so it reads again after.
    if (read) Object.assign(read, { at: 0, again: read.busy });
  }
  if (ISSUE_OPEN && changed.includes(Number(ISSUE_OPEN))) readIssue(ISSUE_OPEN);
  const said = changed.length ? `${closing ? "Closed" : "Reopened"} ${changed.length === 1 ? `#${changed[0]}` : manyIssues(changed.length)}` : "";
  const trouble = failed.concat(done.map(([, body]) => body.warning).filter(Boolean));
  toast([said, trouble.length > 1 ? `${trouble.length} problems, the first: ${trouble[0]}` : trouble[0]].filter(Boolean).join(". "),
    closing && changed.length ? () => setIssuesState(changed, "open") : null, trouble.length > 0);
}

/* Saves a work card for each group of issues, and starts it with `start`. A group that has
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
    numbers => issueSend("/api/todo", sends.get(numbers)));
  pickIssues(done.flatMap(([numbers]) => numbers), false);
  ETAG = null;
  // Held until the new cards are known, which is what then stops another one.
  await poll().finally(() => holdIssues(groups.flat(), false));
  render(true);
  issueWorkChanged();
  const bodies = done.map(([, body]) => body), n = bodies.length;
  for (const body of bodies) if (body.session) noteSessionView(body.session, body);
  const said = n ? (start ? `Started ${n === 1 ? "one session" : `${n} sessions`}` : `Added ${n === 1 ? "one card" : `${n} cards`} to Work`) : "";
  // The board saves a card before it starts it, so a failed start can leave one behind.
  const left = start && failed.length ? groups.map(([number]) => issueWork(number)).filter(card => card && !card.session).length : 0;
  const text = [said, failed[0], left && `${left === 1 ? "Its card is" : `${left} cards are`} saved in Work`].filter(Boolean).join(". ");
  if (start) toast(text, n === 1 ? () => openWorkSession(bodies[0].session) : null, failed.length > 0, "Open it");
  else toast(text, n ? () => removeIssueCards(bodies.map(b => b.added)) : null, failed.length > 0);
}

async function removeIssueCards(ids) {
  const { failed } = await issueEach(ids, "Removing", id => issueSend("/api/todo", { action: "remove", id }));
  ETAG = null;
  await poll();
  render(true);
  issueWorkChanged();
  toast(failed[0] || "Taken out of Work", null, failed.length > 0);
}

/* What the board would answer, on the fixture's own data. */
function fixtureIssueSend(route, payload) {
  const f = FIXTURE_STATE.issues, id = `made-${FIXTURE_STATE.todos.length}`;
  if (route === "/api/issue/state") {
    const [from, to] = payload.state === "closed" ? ["issues", "closed_issues"] : ["closed_issues", "issues"];
    const row = f[from].find(i => String(i.number) === payload.number);
    f[from] = f[from].filter(i => i !== row);
    if (row) f[to] = [{ ...row, state: payload.state === "open" ? "issue_open" : payload.reason === "completed" ? "issue_completed" : "issue_skipped", closed: now() }, ...f[to]];
    Object.assign(f, { total: f.issues.length, closed: f.closed_issues.length });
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

/* Copies issues as a Markdown list of links. */
function copyIssues(numbers) {
  const list = numbers.map(issueByNumber).filter(Boolean);
  copySelection(list.map(i => `- [#${i.number} ${i.title.replace(/([[\]\\])/g, "\\$1")}](${i.url})`).join("\n"), `${manyIssues(list.length)} as a list`);
}

// Which issues are in Work as last drawn, so a change there redraws the list.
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
    else if (numbers.some(n => ISSUE_BUSY.has(n))) toast("Still sending the last change…");
    else if (kind === "close") askCloseIssues(numbers);
    else if (kind === "reopen") setIssuesState(numbers, "open");
    else askWorkIssues(numbers, kind === "start");
  } else return false;
  return true;
}

el("issue-form").addEventListener("submit", ev => { ev.preventDefault(); sendIssueAsk(); });
el("issue-form").addEventListener("change", ev => {
  if (ev.target.name === "cards") issueAskChanged(ev.target.value === "each");
});
