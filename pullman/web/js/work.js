"use strict";

// ---------------------------------------------------------------------------
// The Tasks tab: every task prompt in columns, with what its session has done
// ---------------------------------------------------------------------------
// Whether the Tasks tab shows in the merge queue's place.
let WORK_ON = false;
/* Per started card: its stage, its branch, every pull request its sessions opened and the
   facts of its conversation, from `${API}workflow`. */
let WORK_CARDS = {};
// The cards whose finished pull requests are listed rather than counted.
const WORK_UNFOLDED = new Set();
// The cards whose prompt shows whole rather than in two lines.
const WORK_PROMPTS_OPEN = new Set();

/* Each stage's name. */
const WORK_STAGES = {
  plan: "Planning",
  build: "Building",
  review: "In review",
  merged: "Merged",
  talk: "Questions and research",
  saved: "Not started",
};

/* The card's key in `WORK_STAGES`. A board server older than the page sends no stages. */
function workStage(t) {
  const stage = (WORK_CARDS[t.id] || {}).stage;
  return WORK_STAGES[stage] ? stage : t.session ? "talk" : "saved";
}

/* The card's session state as a tone and words, which may hold a live age. */
function workState(t) {
  const ask = workAsk(t);
  if (ask) return { tone: "warn", word: ask.kind === "plan" ? "Plan waits for you" : "Asks you", why: "" };
  if (readyFix(t)) return { tone: "warn", word: "Fix waits for you", why: "" };
  const fixing = trunkTaskState(t);
  if (fixing) return fixing;
  if (!t.session) return { tone: "ended", word: "Not started", why: "" };
  const state = foldedState(t);
  return state.tone === "ended" ? { ...state, word: "Not running" } : state;
}

/* The session's state, with the model it last answered with at the right. */
function workStateLine(t) {
  const { tone, word, why } = workState(t);
  return `<div class="wst"><span class="sdot ${tone}"${why ? ` title="${esc(why)}"` : ""}><i></i>${word}</span>`
    + `${workShows("model") ? workModel(t) : ""}</div>`;
}

const isOpenPR = p => p.state === "open" || p.state === "draft";

/* The one thing an open pull request waits on now, from the steps its card in the merge queue
   shows, as a tone and words: the first problem, else review, else the first step not done
   yet. "Ready to merge" needs every step done and `prStanding` to agree. A pull request the board has not read says only
   that it is open. */
function workPRStatus(p) {
  if (p.state === "draft") return ["idle", "Draft"];
  const pr = prByNumber(p.number);
  if (!pr) return ["idle", "Open"];
  const steps = cardSteps(pr), step = key => steps.find(s => s.key === key) || {};
  const review = step("review"), checks = step("checks"), gate = step("gate");
  const failing = checkCounts(pr.check_list || []).failed;
  if (step("merge").word === "rebase") return ["bad", "Conflicts, needs a rebase"];
  if (checks.tone === "bad") return ["bad", `${failing} check${failing === 1 ? "" : "s"} failing`];
  if (gate.tone === "bad") return ["bad", "Gate failed"];
  const failed = steps.find(s => s.tone === "bad" && !(s === review && s.word === "changes"));
  if (failed) return ["bad", `${failed.label}: ${failed.word}`];
  if (review.word === "changes") return ["warn", "Changes requested"];
  if (review.word === "asks you") return ["warn", "Review asks you"];
  if (checks.tone === "run") return ["run", "Checks running"];
  if (gate.word === "stale") return ["warn", "Gate is stale"];
  const open = steps.find(s => s.tone === "warn") || steps.find(s => s.tone === "run");
  if (open) return [open.tone, `${open.label}: ${open.word}`];
  if (review.tone === "idle") return ["idle", "Waiting for review"];
  // A repo without checks has none to wait on.
  const idle = steps.find(s => s.tone !== "ok" && !(s === checks && s.word === "none") && !s.heldOut);
  if (idle) return ["idle", `${idle.label}: ${idle.word}`];
  // `prStanding` also knows what no step shows, such as commits GitHub does not have.
  const { tone, word } = prStanding(pr);
  return [tone, word];
}

/* What resting on a pull request's line shows: the popup a mention has, or a plain tooltip on a
   board that does not read GitHub. */
function workPRHover(p) {
  if (!readsRefs()) return ` title="#${p.number} ${esc(p.title)}"`;
  const [owner, repo] = refBoardRepo().split("/");
  const key = refKey({ owner, repo, number: p.number });
  knowRef(key, p.state);
  return ` data-ref="${esc(key)}"`;
}

const workPRLink = p => `href="${esc((prByNumber(p.number) || {}).url || `https://github.com/${refBoardRepo()}/pull/${p.number}`)}"`
  + ` target="_blank" rel="noopener" data-mention="${p.number}"${workPRHover(p)}`;

/* A finished pull request's line. `openMention` opens one on the board here, and GitHub has the
   rest. */
function workPRRow(p) {
  return `<a class="wpr" ${workPRLink(p)}>${refIcon(p.state)}<span class="mono">#${p.number}</span>`
    + `<span class="pt">${esc(bareTitle(p.title))}</span></a>`;
}

/* An open pull request in a box: its number and title in two lines, then its status. Resting on
   the status lists every step it comes from. */
function workPRBox(p) {
  const [tone, words] = workPRStatus(p), pr = prByNumber(p.number);
  const steps = pr && p.state !== "draft" ? cardSteps(pr).map(s => `${s.label}: ${s.word}`).join(" · ") : "";
  return `<a class="wpr2" ${workPRLink(p)}><span class="ic">${refIcon(p.state)}</span>`
    + `<span class="tl"><b>#${p.number}</b>${esc(bareTitle(p.title))}</span>`
    + `<span class="ic s t-${tone}">${stepIcon(tone)}</span>`
    + `<span class="st t-${tone}"${steps ? ` title="${esc(steps)}"` : ""}>${esc(words)}</span></a>`;
}

// How many open pull requests a card lists before it counts the rest.
const WORK_PR_LINES = 3;
// Where an open pull request's status tone puts it in the list: the ones that need a fix first.
const WORK_PR_ORDER = { bad: 0, warn: 1, run: 2, ok: 3, idle: 3 };

/* Every pull request of a card: the first open ones a line each, those that need a fix first,
   and the rest counted until the count is clicked. A single finished one needs no count. */
function workPRList(t) {
  const prs = (WORK_CARDS[t.id] || {}).prs || [];
  if (!prs.length) return "";
  const rank = p => (p.state === "draft" ? 4 : WORK_PR_ORDER[workPRStatus(p)[0]]);
  const open = prs.filter(isOpenPR).sort((a, b) => rank(a) - rank(b));
  const done = prs.filter(p => !isOpenPR(p));
  const lines = open.slice(0, WORK_PR_LINES).map(workPRBox);
  const more = open.slice(WORK_PR_LINES);
  if (!more.length && done.length === 1) lines.push(workPRRow(done[0]));
  else if (more.length || done.length) {
    const unfolded = WORK_UNFOLDED.has(t.id);
    const counts = (more.length ? `<span>+${more.length} more open</span>` : "")
      + ["merged", "closed"].map(state => [state, done.filter(p => p.state === state).length])
        .filter(([, n]) => n).map(([state, n]) => `<span class="s-${state}">${refIcon(state)}${n} ${state}</span>`).join("");
    lines.push(`<button class="wsum" data-todo="workprs" data-id="${esc(t.id)}" aria-expanded="${unfolded}">`
      + `${counts}<span class="car">${unfolded ? "▴" : "▾"}</span></button>`);
    if (unfolded) lines.push(`<div class="wall">${more.map(workPRBox).join("")}${done.map(workPRRow).join("")}</div>`);
  }
  return `<div class="wprs">${lines.join("")}</div>`;
}

/* --- what a card shows --------------------------------------------------- */

const WORK_BYS = { category: "Category", stage: "Stage", time: "Last opened", created: "Created" };
/* What "Cards show" offers: its words, and whether it is on until the reader says otherwise. */
const WORK_PARTS = {
  prompt: ["Your prompt, under its title", true],
  prs: ["Pull requests", true],
  said: ["What the agent said last", true],
  branch: ["Its branch, while no pull request is open", true],
  model: ["Provider and model", true],
  gone: ["Conversation not found", true],
  context: ["Conversation size", false],
  turns: ["Your messages", false],
  subagents: ["Subagents used", false],
  files: ["Files it edited itself", false],
};
const workView = () => boardSetting("work_view") || { by: "stage", show: {} };
const workBy = () => (WORK_BYS[workView().by] ? workView().by : "stage");
const workShows = part => workView().show[part] ?? WORK_PARTS[part][1];
// Whether only the cards with an open pull request are shown.
let WORK_OPEN_ONLY = false;

const keepWorkView = change => setBoardSetting("work_view", { ...workView(), ...change }, renderWork, { quiet: true });

const workFacts = t => (WORK_CARDS[t.id] || {}).facts || {};
const workOpenPRs = t => ((WORK_CARDS[t.id] || {}).prs || []).filter(isOpenPR);
/* When a card was last opened or its conversation last written to, whichever is later. */
const workUsed = t => Math.max(workFacts(t).at || 0, t.started_at || 0) || t.created_at || 0;
/* The time a card's columns sort by and its age counts from: when it was made, or last used. */
const workAt = t => (workBy() === "created" ? t.created_at || 0 : workUsed(t));
const workCount = (n, word) => (n ? `<span>${n} ${word}${n === 1 ? "" : "s"}</span>` : "");

/* What the card's session asks or said last. A working session always says it, since the state
   line above only says that it works. */
function workSays(t) {
  const said = workFacts(t).said, ask = workAsk(t);
  if (ask) {
    const told = !["menu", "plan", "error"].includes(ask.kind);
    return `<b class="t-warn">${esc(NEED_KINDS[ask.kind].lead)}</b> ${said && !told ? mdInline(said) : askWords(ask)}`;
  }
  const working = t.running && !WORK_ATTENTION[t.id];
  return said && (working || workShows("said")) ? mdInline(said) : "";
}

/* The model and effort the card's conversation last answered with, after its provider's mark.
   Before the first reply, only a card that overrides the board's picks names them. */
function workModel(t) {
  const { agent, model, effort } = workFacts(t), asked = cardPick(t);
  if (model) {
    return `<span class="wm" title="${esc(`It last answered with ${model}${effort ? ` at ${effortLabel(effort)} effort` : ""}.`)}">`
      + `${providerLogo(agent || "claude", agent)}<span class="mn">${esc(withEffort(sessionModelName(agent, model), effort))}</span></span>`;
  }
  return asked ? `<span class="wm" title="This card was written for ${esc(asked)}, overriding the board's default.">`
    + `<span class="mn">${esc(asked)}</span></span>` : "";
}

/* The card's prompt, or "" when the card has no title or the prompt only repeats it. A leading
   command, case and closing punctuation do not count. */
function promptBesideTitle(t) {
  const name = t.title || t.auto_title, words = promptWords(t.prompt || "");
  const plain = text => text.toLowerCase().replace(/[\s.,!?]+$/, "");
  return !name || plain(words.replace(/^[/$]\S+\s*/, "")) === plain(name) ? "" : words;
}

/* The card's prompt under its title, in two lines until its button shows it all. */
function workPrompt(t) {
  const words = promptBesideTitle(t);
  if (!workShows("prompt") || !words) return "";
  const open = WORK_PROMPTS_OPEN.has(t.id);
  return `<div class="wq${open ? " open" : ""}"><span class="tx">${esc(words)}</span>`
    + `<button class="pvlink more" data-todo="workprompt" data-id="${esc(t.id)}" aria-expanded="${open}">`
    + `${open ? "Show less ▴" : "Show all ▾"}</button></div>`;
}

/* Marks each prompt longer than its two lines, so only those offer to show it all. */
function markLongPrompts(host) {
  host.querySelectorAll(".wq .tx").forEach(tx => {
    tx.parentElement.classList.toggle("long", tx.scrollHeight > 2 * parseFloat(getComputedStyle(tx).lineHeight) + 1);
  });
}

const WORK_QUEUED = "They wait behind this task. Its session lists them once it is started.";
const WORK_GONE = "Its saved conversation was not found on this machine, so it cannot be resumed.";

/* How many prompts wait behind a card that has not started, or "". A started one lists them in its
   session. */
function workQueued(t) {
  const n = t.session ? 0 : backlogCount(`work-${t.id}`);
  return n ? countWord(n, "queued prompt") : "";
}

function workFactLine(t) {
  const facts = workFacts(t), branch = (WORK_CARDS[t.id] || {}).branch;
  const queued = workQueued(t);
  return [
    queued && `<span title="${WORK_QUEUED}">${queued}</span>`,
    workShows("branch") && branch && !workOpenPRs(t).length && `<span class="mono br" title="The branch it worked on last">⎇ ${esc(branch)}</span>`,
    workShows("context") && facts.context && `<span title="How much the conversation holds. Every new message reads it again.">${Math.round(facts.context / 1000)}k tokens</span>`,
    workShows("turns") && workCount(facts.turns, "message"),
    workShows("subagents") && workCount(facts.subagents, "subagent"),
    workShows("files") && workCount(facts.files, "file"),
    workShows("gone") && facts.gone && !t.running && `<span title="${WORK_GONE}">conversation not found</span>`,
  ].filter(Boolean).join("");
}

const workOpener = t => (t.session ? "opensession" : "edit");
const workMore = id => `<button class="wmore" data-work-menu="card" data-id="${id}" aria-label="Park, pin, name, edit, move or remove this card" title="Park, pin, name, edit, move or remove">⋯</button>`;
const workAge = t => `<span class="age">${ageSpan(workAt(t), "", true)}</span>`;

/* What the card's session asks or said last. A question sits in a box with the button that
   answers it. */
function workSaysBox(t) {
  const says = workSays(t), ask = workAsk(t), fix = readyFix(t);
  if (fix) {
    const lead = mergeHolds(fix) ? "The fix waits for you." : "Ready to merge.";
    return `<div class="ws ask fix"><div class="tx"><b class="t-warn">${lead}</b> ${says || mdInline(workFacts(t).said || "")}</div>${fixButton(fix)}</div>`;
  }
  if (!says) return "";
  if (!ask) return `<div class="ws">${says}</div>`;
  return `<div class="ws ask"><div class="tx">${says}</div><button class="rbtn tiny" data-todo="opensession" data-id="${esc(t.id)}">`
    + `${ask.kind === "plan" ? "Review plan" : "Answer"}</button></div>`;
}

/* A card in one fixed order: title, state and model, prompt, what the session says, its pull
   requests, then any facts it is set to show and the button that starts it. Park is in its menu. */
function workCard(t) {
  const id = esc(t.id), failed = workWaitNote(WORK_WAITS[t.id]), facts = workFactLine(t), open = workOpener(t);
  const lost = !t.running && WORK_LOST[t.id];
  const act = !t.session ? `<button class="rbtn tiny" data-todo="start" data-id="${id}">Start</button>` : "";
  const fixing = fixesTrunk(t), error = fixing && !t.running && trunkTask(t).error;
  return `<div class="wc ${workAsk(t) || readyFix(t) ? "ask" : t.running ? "run" : ""}"${workBy() === "category" ? ' draggable="true"' : ""} data-todo="${open}" data-id="${id}">
    <div class="wt">${t.pinned ? `<span class="pp" title="Pinned">${PIN_GLYPH}</span>` : ""}
      <button class="wname" data-todo="${open}" data-id="${id}">${esc(cardName(t))}</button>${workAge(t)}${workMore(id)}</div>
    ${workStateLine(t)}${fixing ? "" : workPrompt(t)}${workSaysBox(t)}
    ${error ? `<div class="ws lost">It did not start: ${esc(error)}</div>` : ""}${lost ? `<div class="ws lost">${esc(lost)}</div>` : ""}${failed ? `<div class="ws">${failed}</div>` : ""}
    ${workShows("prs") ? workPRList(t) : ""}${facts || act ? `<div class="wf">${facts}<span class="sp"></span>${act}</div>` : ""}${fixing ? trunkCause(claimsOf(t)) : ""}
  </div>`;
}

/* Whether a card needs nothing now: nothing runs, asks or waits on it, the board did not lose its
   session, and no pull request of it is open. Such a card is a row at the foot of its column. A
   pinned one never is. */
const workQuiet = t => !t.pinned && !t.running && !t.session_unknown && !workAsk(t) && !WORK_WAITS[t.id] && !WORK_LOST[t.id] && !workOpenPRs(t).length;

// The groups of quiet rows, by key and in order.
const WORK_GROUPS = { part: "Stopped partway", saved: "Not started", done: "Finished" };
// The stages whose quiet cards are Stopped partway, and what their rows say.
const WORK_HALTED = { plan: "At planning", build: "While building" };
// Whether the reader opened or folded a group, by `view/column/group`.
const WORK_GROUPS_OPEN = new Map();

const workGroup = t => (WORK_HALTED[workStage(t)] ? "part" : t.session ? "done" : "saved");

/* How far a quiet card got, in the words its group's heading leaves open. */
function workGot(t) {
  const group = workGroup(t), prs = (WORK_CARDS[t.id] || {}).prs || [];
  if (group === "saved") return workQueued(t) && `<b title="${WORK_QUEUED}">${workQueued(t)}</b>`;
  if (group === "part") return `<b>${WORK_HALTED[workStage(t)]}</b>`;
  if (!prs.length) return "<b>Answered</b>";
  const state = prs.some(p => p.state === "merged") ? "merged" : "closed", those = prs.filter(p => p.state === state);
  const which = those.length === 1 ? `#${those[0].number}` : `${those.length} pull requests`;
  if (t.finished_at && state === "merged") return `<b class="s-merged">${refIcon(state)}Fixed ${esc(trunkRedName())}</b> with ${which}.`;
  return `<b class="s-${state}">${refIcon(state)}${which} ${state}</b>`;
}

/* A quiet card as a row: its name and age, then how far it got and what its session said last, or
   the prompt of one not started. One that is not finished has the button that goes on with it. */
function workRow(t) {
  const id = esc(t.id), open = workOpener(t), gone = t.session && workFacts(t).gone;
  const says = gone && workShows("gone") ? "Its conversation was not found on this machine."
    : t.session ? workSays(t) : workShows("prompt") ? esc(promptBesideTitle(t)) : "";
  const act = !t.session ? ["start", "Start"] : workGroup(t) === "part" && !gone ? ["opensession", "Resume"] : null;
  return `<div class="wrow"${workBy() === "category" ? ' draggable="true"' : ""} data-todo="${open}" data-id="${id}" title="${esc(labelPaths(t.prompt || ""))}">`
    + `<div class="wt"><button class="wname" data-todo="${open}" data-id="${id}">${esc(cardName(t))}</button>${workAge(t)}${workMore(id)}</div>`
    + `<div class="wrl"><div class="ws"${gone ? ` title="${WORK_GONE}"` : ""}>${[workGot(t), says].filter(Boolean).join(" ")}</div>`
    + `${act ? `<button class="rbtn tiny" data-todo="${act[0]}" data-id="${id}">${act[1]}</button>` : ""}</div></div>`;
}

/* A column's cards: the ones that need something in full, then the quiet ones as rows in a group
   each for what is left to do. Finished starts folded, unless the column holds nothing else. A
   search opens every group, so no match is hidden. */
function workColumnList(name, cards, category) {
  const full = cards.filter(t => !workQuiet(t)), quiet = cards.filter(workQuiet), searching = !!(el("wq").value || "").trim();
  return full.map(workCard).join("") + Object.entries(WORK_GROUPS).map(([group, title]) => {
    const rows = quiet.filter(t => workGroup(t) === group), key = `${workBy()}/${category || name}/${group}`;
    if (!rows.length) return "";
    const open = searching || (WORK_GROUPS_OPEN.get(key) ?? (group !== "done" || rows.length === cards.length));
    return `<button class="wgroup" data-work-group="${esc(key)}" data-open="${open}" aria-expanded="${open}"${searching ? " disabled" : ""}>`
      + `${CHEVRON_ICON}${title}<span class="n">${rows.length}</span></button>`
      + (open ? `<div class="wrows ${group}">${rows.map(workRow).join("")}</div>` : "");
  }).join("");
}

/* --- the columns --------------------------------------------------------- */

const WORK_DAYS = ["Today", "Yesterday", "This week", "This month", "Older"];

/* The column for a card's time. Under Last opened a running session is in use, so it is Now. */
function workWhen(t) {
  if (t.running && workBy() === "time") return "Now";
  const at = workAt(t), midnight = new Date(now() * 1000);
  midnight.setHours(0, 0, 0, 0);
  if (at >= midnight / 1000) return "Today";
  // Set by date, since a day is not 24 hours when the clocks change.
  midnight.setDate(midnight.getDate() - 1);
  if (at >= midnight / 1000) return "Yesterday";
  const days = (now() - at) / 86400;
  return days < 7 ? "This week" : days < 30 ? "This month" : "Older";
}

/* The columns as `[name, cards, category]`. Pinned cards lead a column, then those that ask,
   then running ones, then the last used. Under Created the rest go newest first, whatever
   they are doing. An empty column is left out, unless it is a category with `all` cards shown,
   which a card can be dropped on. */
function workColumns(cards, all) {
  const by = workBy();
  const [keys, of] = by === "time" ? [["Now", ...WORK_DAYS], workWhen] : by === "created" ? [WORK_DAYS, workWhen]
    : by === "category" ? [[...workCategories().map(c => c.id), ""], workCategory]
    : [Object.keys(WORK_STAGES), workStage];
  const name = key => (by === "time" || by === "created" ? key : by === "stage" ? WORK_STAGES[key]
    : key ? workCategories().find(c => c.id === key).name : "Unsorted");
  const rank = t => (t.pinned ? 0 : by === "created" ? 3 : workAsk(t) ? 1 : t.running ? 2 : 3);
  const sorted = cards.slice().sort((a, b) => rank(a) - rank(b) || workAt(b) - workAt(a));
  return keys.map(key => [name(key), sorted.filter(t => of(t) === key), by === "category" ? key : null])
    .filter(([, list, category]) => list.length || (category && all));
}

/* Whether the find box's words lead to this card: its name and prompt as the merge queue's
   search ranks them, or the agent's last words and its pull requests. */
function workFinder(query) {
  const words = query.toLowerCase().split(/\s+/).filter(Boolean);
  if (!words.length) return null;
  const scores = todoScores(query) || new Map();
  return t => {
    const prs = ((WORK_CARDS[t.id] || {}).prs || []).map(p => `#${p.number} ${p.title}`);
    const text = [cardName(t), t.prompt, workFacts(t).said, ...prs].join(" ").toLowerCase();
    return scores.has(t.id) || words.every(w => text.includes(w));
  };
}

// Whether Tasks is on the page: its tab is picked, or there is no merge queue to show instead.
const workShown = () => WORK_ON || !feature("github");

function workEmpty(all) {
  if (all.length) {
    return `<div class="empty">No task matches that.
      <br><button class="pvlink" data-work-clear>Show ${all.length === 1 ? "the one card" : `all ${all.length} cards`}</button></div>`;
  }
  // An empty state directory is named, since a board pointed at the wrong one looks just like this.
  const st = (STATE && STATE.state) || {};
  const lead = esc((((STATE && STATE.project) || {}).work_prefix || "").trim());
  return st.empty
    ? `<div class="empty">Nothing is saved in this board's state directory yet.
       <br><span class="mono">${esc(st.dir || "unknown")}</span>
       <br>If saved prompts and sessions were expected here, this board is pointed
       <br>somewhere else — set <span class="mono">[state] dir</span> in
       <span class="mono">.pullman.toml</span>, or pass <span class="mono">--state-dir</span>.</div>`
    : `<div class="empty">No tasks yet.<br>Press <b>New task</b> to write a prompt${
      lead ? `<br>and start it as a <span class="mono">${lead}</span>` : ""}.</div>`;
}

function renderWork() {
  // Drawing it again would take the dragged card off the page, which ends the drag.
  if (WORK_DRAGGED) return;
  // A card whose session goes with its removed pull request card is off the board.
  const all = ((STATE && STATE.todos) || []).filter(t => !ENDING_WORK.has(t.id));
  const running = all.filter(t => t.running).length;
  document.querySelectorAll("[data-work-count]").forEach(n => {
    issueWrite(n, all.length ? `${all.length}${running ? ` · <i>${running} running</i>` : ""}` : "");
  });
  if (!workShown()) return;
  issueWrite(el("work-by"), Object.entries(WORK_BYS).map(([by, name]) =>
    `<button data-work-by="${by}" aria-pressed="${workBy() === by}">${name}</button>`).join(""));
  const withOpen = all.filter(t => workOpenPRs(t).length).length;
  if (!withOpen) WORK_OPEN_ONLY = false;
  issueWrite(el("work-open"), withOpen ? `<button class="rbtn tiny${WORK_OPEN_ONLY ? " on" : ""}" data-work-open aria-pressed="${WORK_OPEN_ONLY}">`
    + `${refIcon("open")}${withOpen} with an open PR</button>` : "");
  const found = workFinder(el("wq").value || "");
  const shown = all.filter(t => (!found || found(t)) && (!WORK_OPEN_ONLY || workOpenPRs(t).length));
  const host = el("work");
  const at = host.scrollLeft, tops = new Map([...host.querySelectorAll(".wcol")].map(c => [c.dataset.col, c.lastElementChild.scrollTop]));
  renderWorkCategories(all);
  const bare = workBy() === "category" && !workCategories().length && all.length;
  const fixing = trunkColumn(shown, shown.length !== all.length), rest = shown.filter(t => !fixesTrunk(t));
  issueWrite(host, fixing + (!all.length ? (fixing ? "" : workEmpty(all)) : bare ? workNoCategories() : workColumns(rest, shown.length === all.length).map(([name, cards, category]) => {
    const open = cards.reduce((n, t) => n + workOpenPRs(t).length, 0);
    const head = category ? `<button class="cname" data-cat="edit" data-id="${esc(category)}" title="Rename, describe, move or remove this category">${esc(name)}</button>`
      : `<span>${esc(name)}</span>`;
    return `<section class="wcol" data-col="${esc(name)}"${category === null ? "" : ` data-drop="${esc(category)}"`}><h3>${head}${
      open ? `<span class="o" title="${open} open pull request${open === 1 ? "" : "s"}">${refIcon("open")}${open}</span>` : ""
    }<span class="c">${cards.length}</span></h3><div class="list">${workColumnList(name, cards, category)}</div></section>`;
  }).join("") || (fixing ? "" : workEmpty(all))));
  markLongPrompts(host);
  host.scrollLeft = at;
  host.querySelectorAll(".wcol").forEach(c => { c.lastElementChild.scrollTop = tops.get(c.dataset.col) || 0; });
  tickAges();
}

/* --- categories ---------------------------------------------------------- */

/* The user's own categories, in their order, each `{id, name, note}`. */
const workCategories = () => boardSetting("categories") || [];
// Cards moved here before the board's next answer, by id.
const WORK_PLACING = new Map();
// The id of the card being dragged, or null.
let WORK_DRAGGED = null;
// The category open in its dialog: its id, "" for a new one, or null when it is shut.
let CAT_OPEN = null;
// Whether Claude is asked for a first set of categories.
let CAT_SUGGESTING = false;

/* The id of the card's category, or "" when it has none or one since removed. */
function workCategory(t) {
  const id = WORK_PLACING.has(t.id) ? WORK_PLACING.get(t.id) : t.category;
  return workCategories().some(c => c.id === id) ? id : "";
}

/* Saves the categories, saying `said`, with Undo putting the last ones back. */
function keepCategories(next, said) {
  const before = workCategories();
  return setBoardSetting("categories", next, renderWork, { said,
    undo: () => setBoardSetting("categories", before, renderWork, { said: "Put back" }) });
}

async function placeWork(id, category) {
  const card = ((STATE && STATE.todos) || []).find(t => t.id === id);
  if (!card || workCategory(card) === category) return;
  WORK_PLACING.set(id, category);
  renderWork();
  try {
    if (FIXTURE) card.category = category;
    else {
      const { res, body } = await postTodo({ action: "place", id, category });
      if (!res.ok || !body.ok) throw new Error(body.error || `that did not work (${res.status})`);
      ETAG = null;
      await poll();
    }
  } catch (err) { toast(String(err.message || err), null, true); }
  // A later move of the same card is still on its way.
  if (WORK_PLACING.get(id) === category) WORK_PLACING.delete(id);
  renderWork();
}

/* Asks the board to have Claude `suggest` categories, `file` the unsorted cards or `review` where
   cards are, or to `apply` what was picked of a review, which `more` holds. Null when it failed. */
async function askCategories(action, more = {}) {
  if (FIXTURE) { toast("Fixture, so nothing ran."); return null; }
  try {
    const res = await fetch(`${API}categories`, { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ action, ...more }) });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) return body;
    toast(body.error || `that did not work (${res.status})`, null, true);
  } catch { toast("the board did not answer", null, true); }
  return null;
}

// The cards whose session Claude is reading for what it left.
const WHATS_LEFT = new Set();
const LEFT_KINDS = {
  decision: "Waits for your decision", unanswered: "You asked for it", promised: "The agent said it would",
  unverified: "Not checked yet", "open-pr": "Pull request", "open-issue": "Issue",
};

/* Whether there is a conversation to read, and no turn under way that would read as unfinished. */
const canAskWhatsLeft = t => !!t.session && workFacts(t).agent !== "antigravity"
  && !(t.running && !WORK_ATTENTION[t.id]) && !(workFacts(t).gone && !t.running);

/* Has Claude read a card's session for anything unfinished, and shows what it found. */
async function askWhatsLeft(id) {
  const t = ((STATE && STATE.todos) || []).find(c => c.id === id);
  if (!t || WHATS_LEFT.has(id)) return;
  if (FIXTURE) { toast("Fixture, so nothing ran."); return; }
  WHATS_LEFT.add(id);
  toast("Claude is reading the session…");
  try {
    const res = await fetch(`${API}whats-left`, { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ id }) });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) { toast(body.error || `that did not work (${res.status})`, null, true); return; }
    const name = `“${cardName(t)}”`;
    if (body.verdict === "done") { toast(`Nothing is left in ${name}`); return; }
    const first = body.items.filter(i => i.kind === "decision");
    const list = [...first, ...body.items.filter(i => i.kind !== "decision")].map(i => ({
      name: i.what, note: [LEFT_KINDS[i.kind], i.evidence && `“${i.evidence}”`].filter(Boolean).join(": ") }));
    if (await askConfirm(`Left in ${name}`, { ok: "Open session", cancel: "Close", list })) todoAction("opensession", id);
  } catch { toast("the board did not answer", null, true); }
  finally { WHATS_LEFT.delete(id); }
}

async function suggestCategories() {
  if (CAT_SUGGESTING) return;
  CAT_SUGGESTING = true;
  renderWork();
  const body = await askCategories("suggest");
  CAT_SUGGESTING = false;
  renderWork();
  if (!body) return;
  if (!await askConfirm("Start with these categories? You can rename, move and remove each one, and Claude files your cards into them.",
    { ok: "Use these", list: body.categories })) return;
  // The user may have added some of their own while Claude was reading.
  const taken = new Set(workCategories().map(c => c.name.toLowerCase()));
  const fresh = body.categories.filter(c => !taken.has(c.name.toLowerCase()));
  if (fresh.length) await keepCategories([...workCategories(), ...fresh], fresh.length === 1 ? "One category added" : `${fresh.length} categories added`);
  fileUnsorted();
}

async function fileUnsorted() {
  const body = await askCategories("file");
  if (body) toast(body.message);
}

/* --- reviewing the categories --- */

// Whether Claude is reading the cards to review the categories.
let CAT_REVIEWING = false;
// What Claude suggested, as `{was, columns, moves}`, until it is applied or dropped.
let REVIEW = null;
// The ids of the suggested column changes and cards that are ticked.
let REVIEW_PICKS = new Set();
// Whether the ticked changes are being saved.
let REVIEW_SAVING = false;
// How long the toast after a review stays, since checking what moved takes a while.
const REVIEW_TOAST = 20;

const reviewCard = id => ((STATE && STATE.todos) || []).find(t => t.id === id);
const reviewCount = (n, word) => `${n} ${word}${n === 1 ? "" : "s"}`;

async function reviewCategories() {
  if (CAT_REVIEWING) return;
  if (REVIEW) { showReview(); return; }
  CAT_REVIEWING = true;
  renderWork();
  const body = await askCategories("review");
  CAT_REVIEWING = false;
  // A card removed since has nothing left to move.
  const moves = body ? body.moves.filter(m => reviewCard(m.id)) : [];
  if (body && (body.columns.length || moves.length)) {
    REVIEW = { was: body.was, columns: body.columns, moves };
    REVIEW_PICKS = new Set([...REVIEW.columns, ...moves].map(c => c.id));
  }
  renderWork();
  if (!body) return;
  if (!REVIEW) { toast("Everything fits. Claude suggests no change"); return; }
  // Reading takes a while, so the reader may be in the middle of something else by now.
  if (!frontView() && el("askdim").hidden && workShown() && workBy() === "category") showReview();
  else toast("Claude reviewed the task columns", showReview, false, "Show", REVIEW_TOAST);
}

function showReview() {
  if (!REVIEW) return;
  // The board refuses a review of columns that are no longer the ones it read.
  if (JSON.stringify(REVIEW.was) !== JSON.stringify(workCategories())) {
    dropReview();
    toast("The columns changed since this review, so review them again", null, true);
    return;
  }
  renderReview();
  el("reviewdim").hidden = false;
  // The focus is not on Apply, since it can open while the reader is typing. A dialog over the sheet keeps it.
  if (frontView() === "review") el("review-card").focus();
}

/* Shuts the sheet and keeps its suggestions, which the bar's button opens again. */
function closeReview() {
  el("reviewdim").hidden = true;
}

function dropReview() {
  REVIEW = null;
  closeReview();
  renderWork();
}

/* What the ticked suggestions come to: the new `categories` and the `moves` between them. A card
   of a merged column goes along, unless it was placed by the reader or moves elsewhere itself. */
function reviewChanges() {
  const on = REVIEW.columns.filter(c => REVIEW_PICKS.has(c.id)), of = op => new Map(on.filter(c => c.op === op).map(c => [c.id, c]));
  const merged = of("merge"), removed = of("remove"), plain = ({ id, name, note }) => ({ id, name, note });
  const edited = of("edit");
  const categories = [...REVIEW.was.filter(c => !merged.has(c.id) && !removed.has(c.id)).map(c => edited.get(c.id) || c), ...of("add").values()].map(plain);
  // Filing can put a card into a column that ends here after the review read it, and it has to leave that column too.
  const ends = t => t && !t.placed && (merged.has(t.category) || removed.has(t.category));
  const moves = REVIEW.moves.filter(m => reviewCard(m.id) && REVIEW_PICKS.has(m.id) && categories.some(c => c.id === m.to))
    .map(({ id, from, to }) => { const t = reviewCard(id); return { id, from: ends(t) ? t.category : from, to }; });
  const moving = new Set(moves.map(m => m.id));
  for (const t of (STATE && STATE.todos) || []) {
    if (merged.has(t.category) && !t.placed && !moving.has(t.id)) moves.push({ id: t.id, from: t.category, to: merged.get(t.category).into });
  }
  return { categories, moves };
}

/* A suggested column change as what it does and, for one that says what belongs there, that note. */
function reviewColumn(c) {
  const name = id => `“${esc((REVIEW.was.find(w => w.id === id) || {}).name || "")}”`, was = REVIEW.was.find(w => w.id === c.id);
  const held = ((STATE && STATE.todos) || []).filter(t => t.category === c.id).length, holds = held ? `${reviewCount(held, "card")} in it` : "";
  if (c.op === "merge") return [`Merge ${name(c.id)} into ${name(c.into)}`, holds];
  if (c.op === "remove") return [`Remove ${name(c.id)}`, holds || "it is empty"];
  if (c.op === "add") return [`Add “${esc(c.name)}”`, "", c.note];
  return [c.name === was.name ? `Describe ${name(c.id)} better` : `Rename ${name(c.id)} to “${esc(c.name)}”`, "", c.note === was.note ? "" : c.note];
}

function reviewRow(id, name, why, side, note = "", off = false) {
  const on = REVIEW_PICKS.has(id) && !off;
  return `<label class="crrow${on ? "" : " off"}"><input type="checkbox" data-review="${esc(id)}"${on ? " checked" : ""}${off ? " disabled" : ""}>`
    + `<span class="n">${name}</span>${side ? `<span class="f">${side}</span>` : ""}${why ? `<span class="w">${esc(why)}</span>` : ""}`
    + `${note ? `<span class="w">Belongs here: ${esc(note)}</span>` : ""}</label>`;
}

function renderReview() {
  const { categories } = reviewChanges(), { was, columns, moves } = REVIEW;
  const named = id => (categories.find(c => c.id === id) || [...was, ...columns].find(c => c.id === id) || { name: "Unsorted" }).name;
  const before = id => (was.find(c => c.id === id) || { name: "Unsorted" }).name;
  const waits = to => !categories.some(c => c.id === to);
  const list = moves.filter(m => reviewCard(m.id));
  const ready = columns.filter(c => REVIEW_PICKS.has(c.id)).length + list.filter(m => REVIEW_PICKS.has(m.id) && !waits(m.to)).length;
  el("review-head").textContent = `Claude suggests ${[columns.length && reviewCount(columns.length, "column change"), list.length && reviewCount(list.length, "move")].filter(Boolean).join(" and ")}`;
  const section = (title, rows, aside = "") => `<h4>${title}${aside && `<small>${aside}</small>`}</h4><div class="crlist">${rows.join("")}</div>`;
  issueWrite(el("catreview-list"), (columns.length ? section("Columns", columns.map(c => { const [name, side, note] = reviewColumn(c); return reviewRow(c.id, name, c.why, side, note); })) : "")
    + [...new Set(list.map(m => m.to))].map(to => section(`To ${esc(named(to))}`, list.filter(m => m.to === to).map(m =>
      reviewRow(m.id, esc(cardName(reviewCard(m.id))), m.why, `from ${esc(before(m.from))}`, "", waits(to))), waits(to) ? "needs the new column" : "")).join(""));
  el("review-ok").textContent = REVIEW_SAVING ? "Applying…" : ready ? `Apply ${reviewCount(ready, "change")}` : "Apply";
  el("review-ok").disabled = REVIEW_SAVING || !ready;
}

document.addEventListener("change", ev => {
  const id = ev.target && ev.target.dataset && ev.target.dataset.review;
  if (!id || !REVIEW) return;
  if (ev.target.checked) REVIEW_PICKS.add(id); else REVIEW_PICKS.delete(id);
  renderReview();
  // Drawing the list again dropped the box that had the focus.
  const box = el("catreview-list").querySelector(`[data-review="${id}"]`);
  if (box) box.focus();
});

async function applyReview() {
  if (!REVIEW || REVIEW_SAVING) return;
  REVIEW_SAVING = true;
  renderReview();
  const body = await saveReview({ was: REVIEW.was, ...reviewChanges() });
  REVIEW_SAVING = false;
  if (!body) { if (REVIEW) renderReview(); return; }
  dropReview();
  toast(`Columns updated${body.skipped ? `. ${reviewCount(body.skipped, "card")} changed since and stayed` : ""}`, async () => {
    const back = await saveReview(body.undo);
    if (back) toast(back.skipped ? `Put back, except ${reviewCount(back.skipped, "card")} moved since` : "Put back");
  }, false, "Undo", REVIEW_TOAST);
}

/* Has the board save the changes and draws what it holds then. Null when it refused. */
async function saveReview(changes) {
  const body = await askCategories("apply", changes);
  if (body) { ETAG = null; await poll(); }
  return body;
}

function openCategory(id) {
  const category = workCategories().find(c => c.id === id), at = workCategories().indexOf(category);
  CAT_OPEN = category ? id : "";
  el("cat-head").textContent = category ? "Category" : "New category";
  el("cat-name").value = category ? category.name : "";
  el("cat-note").value = category ? category.note : "";
  el("cat-remove").hidden = el("cat-left").hidden = el("cat-right").hidden = !category;
  el("cat-left").disabled = at === 0;
  el("cat-right").disabled = at === workCategories().length - 1;
  el("catdim").hidden = false;
  el("cat-name").focus();
}

function closeCategory() {
  CAT_OPEN = null;
  el("catdim").hidden = true;
}

function saveCategory() {
  const name = el("cat-name").value.trim(), note = el("cat-note").value.trim(), list = workCategories();
  if (!name) { toast("give the category a name", null, true); return; }
  if (name.toLowerCase() === "none" || list.some(c => c.id !== CAT_OPEN && c.name.toLowerCase() === name.toLowerCase())) {
    toast(`“${name}” cannot be used, pick another name`, null, true);
    return;
  }
  const fresh = !CAT_OPEN;
  // The page names it, so a card can be dropped on it before the board has answered.
  const id = CAT_OPEN || Date.now().toString(36);
  const next = fresh ? [...list, { id, name, note }] : list.map(c => (c.id === id ? { id, name, note } : c));
  closeCategory();
  keepCategories(next, fresh ? `“${name}” added` : `“${name}” saved`);
}

function moveCategory(by) {
  const list = workCategories().slice(), at = list.findIndex(c => c.id === CAT_OPEN), to = at + by;
  if (at < 0 || to < 0 || to >= list.length) return;
  [list[at], list[to]] = [list[to], list[at]];
  keepCategories(list, `“${list[to].name}” moved`);
  el("cat-left").disabled = to === 0;
  el("cat-right").disabled = to === list.length - 1;
}

function removeCategory() {
  const gone = workCategories().find(c => c.id === CAT_OPEN);
  closeCategory();
  if (gone) keepCategories(workCategories().filter(c => c !== gone), `“${gone.name}” removed, its cards are under Unsorted`);
}

const CAT_ACTS = {
  add: () => openCategory(""), edit: openCategory, close: closeCategory, save: saveCategory, remove: removeCategory,
  left: () => moveCategory(-1), right: () => moveCategory(1), suggest: suggestCategories, file: fileUnsorted,
  review: reviewCategories, applyreview: applyReview, dropreview: dropReview,
  filing: () => setBoardSetting("filing", boardSetting("filing") === "off" ? "on" : "off", renderWork),
};

/* The bar's category buttons. */
function renderWorkCategories(all) {
  // Claude never files a card the reader placed, even when its category was removed since.
  const loose = all.filter(t => !workCategory(t) && !t.placed).length, on = boardSetting("filing") !== "off";
  const filer = esc(modelName(jobDefault("filing")[0]));
  const [picked, source] = jobDefault("filing"), reviewer = esc(modelName(source === "Built-in" ? "sonnet" : picked));
  const review = CAT_REVIEWING ? "Claude is reading your cards…" : REVIEW ? "Show suggestions" : "Review columns";
  issueWrite(el("work-cats"), workBy() !== "category" ? "" : (!workCategories().length || !all.length ? "" : `<button class="rbtn tiny${REVIEW ? " on" : ""}" data-cat="review"${CAT_REVIEWING ? " disabled" : ""} title="Has Claude ${reviewer} read what every card turned into and suggest which cards to move and which columns to add, rename, merge or remove">${review}</button>`)
    + `<button class="rbtn tiny" data-cat="add">Add column</button>`
    + (!workCategories().length ? "" : (loose ? `<button class="rbtn tiny" data-cat="file" title="Claude ${filer} puts each unsorted card into the category that fits and leaves the rest">File ${loose} unsorted</button>` : "")
      + `<button class="rbtn tiny${on ? " on" : ""}" data-cat="filing" aria-pressed="${on}" title="Claude ${filer} puts each new card into one of your categories. It never adds a category and never moves a card you placed.">Claude files new cards</button>`));
}

function workNoCategories() {
  return `<div class="empty"><b>No categories yet.</b><br>Make your own columns and drag cards between them.
    <br>Claude can put new cards into them, and never adds one itself.
    <br><br><button class="rbtn go" data-cat="add">Add a category</button>
    <button class="rbtn" data-cat="suggest"${CAT_SUGGESTING ? " disabled" : ""}>${CAT_SUGGESTING ? "Claude is reading your cards…" : "Suggest some from my cards"}</button></div>`;
}

/* The category a new or moved prompt goes in, from its repo's categories. Editing a card leaves its place alone. */
function renderTodoCategory() {
  const pick = el("todo-category"), list = composeSetting("categories") || [];
  el("todo-category-chip").hidden = !list.length || (!!TODO_EDITING && !TODO_MOVING);
  const wanted = [["", composeSetting("filing") === "off" ? "Unsorted" : "File it for me"], ...list.map(c => [c.id, c.name])]
    .map(([id, name]) => `<option value="${esc(id)}"${id === pick.value ? " selected" : ""}>${esc(name)}</option>`).join("");
  // Rebuilt only when it changed, so a poll never shuts the open list.
  if (pick.innerHTML !== wanted) issueWrite(pick, wanted);
}

document.addEventListener("dragstart", ev => {
  // A link inside the card drags as a link.
  if (!ev.target.matches || !ev.target.matches(".wc[draggable], .wrow[draggable]")) return;
  WORK_DRAGGED = ev.target.dataset.id;
  ev.dataTransfer.effectAllowed = "move";
  ev.dataTransfer.setData("application/x-pullman-card", WORK_DRAGGED);
});
const workDrop = ev => (WORK_DRAGGED && ev.target.closest && ev.target.closest(".wcol[data-drop]")) || null;
document.addEventListener("dragover", ev => {
  if (!WORK_DRAGGED) return;
  const column = workDrop(ev);
  markDropColumn(column);
  if (column) ev.preventDefault();
});
document.addEventListener("drop", ev => {
  const column = workDrop(ev), id = WORK_DRAGGED;
  if (!column) return;
  ev.preventDefault();
  endWorkDrag();
  placeWork(id, column.dataset.drop);
});
function endWorkDrag() {
  if (!WORK_DRAGGED) return;
  WORK_DRAGGED = null;
  markDropColumn(null);
  renderWork();
}
document.addEventListener("dragend", endWorkDrag);
// A drag whose end never arrived would hold the tab still.
document.addEventListener("pointerdown", endWorkDrag);

/* --- menus, clicks and keys ---------------------------------------------- */

// The open menu: "show" or "queue" for what the Tasks tab's or the merge queue's cards show, or
// the id of the card whose actions it lists.
let WORK_MENU = null;

function closeWorkMenu() {
  if (!WORK_MENU) return false;
  WORK_MENU = null;
  el("work-menu").hidden = true;
  return true;
}

/* A "Cards show" menu's rows. `attr` is what a click on one is read by. */
function showRows(parts, shows, attr) {
  return Object.entries(parts).map(([part, [name]]) => `<button role="menuitemcheckbox" aria-checked="${shows(part)}" ${attr}="${esc(part)}">`
    + `<span class="tick">${shows(part) ? "✓" : ""}</span><span>${esc(name)}</span></button>`).join("");
}

/* What Park does to a card. */
const parkHint = t => (fixesTrunk(t) ? "Close this session. The board leaves this breakage alone until you open the task again." : PARK_TASK_HINT);
const PARK_TASK_HINT = "Close this session and free its memory. The card stays and opening it resumes the conversation.";

function workMenuHTML() {
  if (WORK_MENU === "show") return showRows(WORK_PARTS, workShows, "data-work-show");
  if (WORK_MENU === "queue") {
    return Object.entries(QUEUE_PARTS).map(([group, parts]) =>
      `<div class="ipop-h">${group}</div>${showRows(parts, queueShows, "data-work-queue")}`).join("");
  }
  const t = ((STATE && STATE.todos) || []).find(c => c.id === WORK_MENU);
  if (!t) return "";
  const park = t.running && !t.session_unknown ? `<button role="menuitem" data-todo="park" data-id="${esc(t.id)}"`
    + ` title="${parkHint(t)}">`
    + `Park<span class="hint">frees its memory</span></button><hr>` : "";
  return park + [["pin", t.pinned ? "Unpin" : "Pin to the top"], ["rename", "Name…"], ["edit", "Edit the prompt…"],
    canAskWhatsLeft(t) && ["whatsleft", "What's left?"], canMoveCard(t) && ["move", "Move to repo…"], ["remove", "Remove"]].filter(Boolean)
    .map(([act, name]) => `<button role="menuitem" data-todo="${act}" data-id="${esc(t.id)}">${name}</button>`).join("")
    + (workCategories().length ? `<hr>${[...workCategories(), { id: "", name: "Unsorted" }].map(c =>
      `<button role="menuitemradio" aria-checked="${workCategory(t) === c.id}" data-work-place="${esc(c.id)}" data-id="${esc(t.id)}">`
      + `<span class="tick">${workCategory(t) === c.id ? "✓" : ""}</span><span>${esc(c.name)}</span></button>`).join("")}` : "");
}

function openWorkMenu(button) {
  const menu = button.dataset.workMenu === "card" ? button.dataset.id : button.dataset.workMenu;
  if (WORK_MENU === menu) { closeWorkMenu(); return; }
  WORK_MENU = menu;
  const pop = el("work-menu");
  pop.innerHTML = workMenuHTML();
  pop.hidden = false;
  placeMenu(pop, button);
}

/* Handles a click on the Tasks tab's bar, or on its or the merge queue's menus. Whether it was one.
   A card's own actions are `todoAction`'s. */
function workClick(ev) {
  const hit = name => ev.target.closest(`[data-work-${name}]`);
  const menu = hit("menu"), show = hit("show"), by = hit("by"), place = hit("place"), cat = ev.target.closest("[data-cat]");
  if (menu) { openWorkMenu(menu); return true; }
  if (show) {
    keepWorkView({ show: { ...workView().show, [show.dataset.workShow]: !workShows(show.dataset.workShow) } });
    el("work-menu").innerHTML = workMenuHTML();
    return true;
  }
  const part = hit("queue");
  if (part) {
    showInQueue(part.dataset.workQueue);
    el("work-menu").innerHTML = workMenuHTML();
    return true;
  }
  closeWorkMenu();
  if (cat) CAT_ACTS[cat.dataset.cat](cat.dataset.id);
  else if (place) placeWork(place.dataset.id, place.dataset.workPlace);
  else if (by) keepWorkView({ by: by.dataset.workBy });
  else if (hit("open")) { WORK_OPEN_ONLY = !WORK_OPEN_ONLY; renderWork(); }
  else if (hit("group")) { WORK_GROUPS_OPEN.set(hit("group").dataset.workGroup, hit("group").dataset.open !== "true"); renderWork(); }
  else if (hit("clear")) { WORK_OPEN_ONLY = false; el("wq").value = ""; renderWork(); }
  else return false;
  return true;
}

/* Handles a key pressed on the Tasks tab. Whether it was one. */
function workKey(ev) {
  if (ev.key === "Escape" && closeWorkMenu()) return true;
  // Enter that ends an IME composition only accepts its text. Safari marks it by the key code alone.
  if (ev.key === "Enter" && !ev.isComposing && ev.keyCode !== 229 && ev.target && /^cat-(name|note)$/.test(ev.target.id)) { saveCategory(); return true; }
  if (ev.key === "Escape" && ev.target && ev.target.id === "wq") {
    if (ev.target.value) { ev.target.value = ""; renderWork(); }
    else ev.target.blur();
    return true;
  }
  if (ev.key !== "/" || ev.metaKey || ev.ctrlKey || ev.altKey || isTyping(ev.target) || !workShown() || frontView()) return false;
  el("wq").focus();
  return true;
}

/* Opens or folds what `folds` holds for card `id`. */
function toggleWorkFold(folds, id) {
  if (!folds.delete(id)) folds.add(id);
  renderWork();
}
