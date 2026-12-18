"use strict";

// ---------------------------------------------------------------------------
// Needs attention
// ---------------------------------------------------------------------------
/* Work in flight: a session that has no pull request yet stays reachable here. */
const PIN_GLYPH = "\u{1F4CC}";

/* Pinned entries first. A stable partition, so neither half is reordered. */
function isPinned(pr) {
  return PINS.has(String(pr.number));
}

function pinnedPRs(rows) {
  return [...rows.filter(isPinned), ...rows.filter(p => !isPinned(p))];
}

function pinnedCards(cards) {
  return [...cards.filter(([p]) => isPinned(p)), ...cards.filter(([p]) => !isPinned(p))];
}

// Merged rows lead the ready column, above the pins, since they are already decided.
function readyColumn(merged, rest) {
  return [...pinnedCards(merged), ...pinnedCards(rest)];
}

function pinnedFirst(rows) {
  return [...rows.filter(r => r.pinned), ...rows.filter(r => !r.pinned)];
}

/* A prompt without its pasted files, whose paths say nothing about the work. Any other path
   keeps its file name, and so does a pasted file when the prompt is nothing else. */
function promptWords(prompt) {
  let words = "", at = 0, name = "";
  for (const { start, end, path } of findPaths(prompt)) {
    name = path.slice(path.lastIndexOf("/") + 1);
    words += prompt.slice(at, start) + (path.includes("/drops/") ? "" : name);
    at = end;
  }
  return (words + prompt.slice(at)).replace(/\s+/g, " ").trim() || name || prompt;
}

// A pull request's title without its conventional prefix, such as `feat(web): `.
const bareTitle = title => title.replace(/^\w+(\([^)]*\))?!?: /, "");

/* The name the person typed, else the automatic title, else the prompt, truncated. */
function cardName(t) {
  if (t.title || t.auto_title) return t.title || t.auto_title;
  const words = promptWords(t.prompt);
  return words.length > 90 ? words.slice(0, 90) + "…" : words;
}

/* Whether a pull request in Needs you already asks for this card's session, so its row opens it.
   Only the first pull request hears about the session, and a merged one never asks. */
function askedOnPR(id) {
  const first = workPRs(id)[0];
  const pr = FOLD_HOSTS.has(first) && ((STATE && STATE.pulls) || [])
    .find(p => String(p.number) === first && (!p.state || p.state === "OPEN"));
  return !!pr && (prNeed(pr) || {}).todo === id;
}

/* The state line for a work card whose worktree's gate failed, or "". A plan waiting for
   approval is the card's ask, from `workNeed`, instead. */
function workWaitNote(wait) {
  if (!wait || !wait.verdict) return "";
  const word = esc(VERDICT_WORD[wait.verdict] || "gate failed");
  return `<span style='color:var(--bad)'>${word}</span>${wait.detail ? `, ${esc(wait.detail)}` : ""}`;
}

// ---------------------------------------------------------------------------
// Needs you
// ---------------------------------------------------------------------------
/* The groups of the column, in their fixed order: heading, glyph and tone. Merging comes first,
   since only the reader can do it and nothing else has to happen before it. */
const NEED_GROUPS = {
  merge: ["Ready to merge", "merged", "ok"],
  question: ["Questions to answer", "question", "warn"],
  plan: ["Plans to approve", "plan", "warn"],
  allow: ["Requests to allow", "terminal", "warn"],
  converge: ["Converge runs to decide", "loop", "warn"],
  error: ["Errors to fix", "alert", "bad"],
};

/* Each kind of ask: its group, and the words a work card in the Work tab leads with. */
const NEED_KINDS = {
  question: { group: "question", lead: "Asked you:" },
  approval: { group: "converge", lead: "Cycle budget spent." },
  contested: { group: "converge", lead: "Converge contested." },
  menu: { group: "question", lead: "Waiting on a choice." },
  command: { group: "allow", lead: "Approve a command:" },
  file_change: { group: "allow", lead: "Approve an edit:" },
  permissions: { group: "allow", lead: "Approve:" },
  error: { group: "error", lead: "Stopped on an error." },
  plan: { group: "plan", lead: "Plan to approve." },
  merge: { group: "merge", lead: "Ready to merge." },
};

const PLAN_ASK = "The plan is written and waits for your approval.";

/* What a session stopped on a choice asks, from the board's `asked`. A terminal's menu has no
   `kind`, since the board only knows that one is open. */
function choiceNeed(asked) {
  const { kind, at, text = "", titled, reason, more } = asked;
  if (kind === "question") return { kind, since: at, ask: agentAskSplit(text).ask, more };
  if (!NEED_KINDS[kind]) return { kind: "menu", since: at, ask: "Its session stopped on a menu, an approval or a question." };
  // Claude Code's own plan mode asks through its permission prompt.
  if (kind === "permissions" && /^ExitPlanMode\b/.test(text)) return { kind: "plan", since: at, ask: PLAN_ASK };
  const path = kind === "file_change" && text.includes("/");
  return { kind, since: at, ask: path ? shortPath(text) : text, path, raw: true,
    code: kind === "command" && titled, reason };
}

/* What an open pull request waits on the reader for, or null. A converge's own stop comes
   first, since it says what it asks. `session` is the session kind to open for it. A stacked
   pull request is never ready to merge, since merging it lands in its parent's branch. */
function prNeed(pr) {
  const wf = WFLOW[String(pr.number)] || {};
  const cv = wf.converge && !wf.converge.stale ? wf.converge : {};
  // The converge artifact's stamp dates only its own stop.
  const since = wf.attention || cv.at || null;
  // A session that is not asking is told to ask again when the row is clicked. One working
  // after the question closed is acting on the answer, so the row waits for its next stop.
  const asking = (wf.choosing || {}).session === "converge";
  if (cv.stop === "needs-input" && (asking || wf.converge_session !== "running")) {
    const asks = cv.questions || [];
    return { kind: "question", since, session: "converge", more: Math.max(0, asks.length - 1),
      ask: asks[0] || "The converge run stopped on a decision.", reask: !asking };
  }
  if (cv.stop === "needs-approval")
    return { kind: "approval", since, session: "converge", ask: "Approve more cycles, or take the branch over." };
  if (cv.stop === "not-converging")
    return { kind: "contested", since, session: "converge", ask: "Its fixes keep being undone. Decide it yourself rather than re-run it." };
  // A work session folded into this card is not one of the pull request's own sessions, so
  // its card is what opens it. The server files a work session under its first pull request only.
  const workAsking = (session, asks) => session === "work"
    && foldedTodos(pr.number).find(t => asks(t) && workPRs(t.id)[0] === String(pr.number));
  const err = wf.api_error;
  if (err && err.needs_you) {
    const work = workAsking(err.session, t => (WORK_ERRORS[t.id] || {}).needs_you);
    return { kind: "error", since: wf.attention || err.at, session: err.session || "", todo: work ? work.id : "",
      ask: err.text };
  }
  if (wf.choosing) {
    const { session } = wf.choosing, work = workAsking(session, t => WORK_CHOOSING[t.id]);
    return { ...choiceNeed(wf.choosing), session, todo: work ? work.id : "" };
  }
  const shown = wfDisplay(pr.number);
  if (shown && shown.rank === 0 && !isStacked(pr))
    return { kind: "merge", since: null, session: "", ask: "Reviewed and gated on the current head." };
  return null;
}

/* What a work card's session waits on the reader for, or null. */
function workAsk(t) {
  if (ENDING_WORK.has(t.id)) return null;
  if (WORK_CHOOSING[t.id]) return choiceNeed(WORK_CHOOSING[t.id]);
  const since = WORK_ATTENTION[t.id] || null;
  const err = WORK_ERRORS[t.id];
  if (err && err.needs_you) return { kind: "error", since: since || err.at, ask: err.text };
  if ((WORK_WAITS[t.id] || {}).plan)
    return { kind: "plan", since, ask: PLAN_ASK };
  return null;
}

/* The same for Needs you, where a pull request's row may already ask it. */
function workNeed(t) {
  const ask = workAsk(t);
  return ask && askedOnPR(t.id) ? null : ask;
}

// What is asked. A `raw` ask is a tool's own words rather than markdown.
function askWords(need) {
  return need.code ? `<code>${esc(need.ask)}</code>` : need.raw ? esc(need.ask) : mdInline(need.ask);
}

/* What still stands between a pull request and its merge, as its steps tell it. A review and a
   gate that passed are all `prNeed` looks at. */
function mergeHolds(pr) {
  return [pr.draft && "Still a draft", ...cardSteps(pr).filter(s => s.tone === "bad" || s.tone === "warn").map(s => s.detail)]
    .filter(Boolean).join(". ");
}

/* The line under a row's title: what it asks, its links as plain words since the row is a button.
   A plan or a terminal's menu always asks the same, so its line is what the session said last,
   unless that is only a plan's `Branch:` header. `work` is the work card whose session asks. */
function needLine(need, work, pr) {
  const { kind, since, reason, more } = need;
  const said = since && (kind === "plan" || kind === "menu") && workFacts({ id: work }).said;
  const words = kind === "merge" ? esc(mergeHolds(pr))
    : said && !/^\W*Branch:/.test(said) ? mdInline(said)
    : kind === "plan" ? ""
    : [need.ask && (need.path ? "Edit " : "") + askWords(need), reason && esc(reason)].filter(Boolean).join(" · ");
  return words && `<span class="ask"><span class="q${kind === "merge" ? " t-warn" : ""}">${words.replace(/<\/?a\b[^>]*>/g, "")}</span>${
    more ? `<span class="more">+${more} more</span>` : ""}</span>`;
}

/* The view another repo's page opens on for a row of its Needs you: the work card's session, or
   the pull request. */
function otherView(pr, work) {
  const card = work && ((STATE && STATE.todos) || []).find(t => t.id === work);
  return card && card.session ? `work=${card.session}` : `pr=${pr.number}`;
}

/* One row of Needs you. All of it is the button that opens the session that asks, or the pull
   request to merge. A row from another repo names that repo and opens it there. A converge
   question no session asks any more carries `data-reask`, so the click has it asked again. */
function needRow({ pr, todo, need, repo }) {
  const work = todo ? todo.id : need.todo;
  const reask = need.reask ? ` data-reask="${pr.number}"` : "";
  const opens = (repo ? `data-other-repo="${esc(repo)}" data-other-view="${esc(otherView(pr, work))}"`
    : work ? `data-todo="opensession" data-id="${esc(work)}"`
    : `data-need-pr="${pr.number}" data-need-session="${esc(need.session)}"`) + reask;
  // Only a plain word is capitalised, so a name like `iOS` keeps its own spelling.
  const title = pr ? `${esc(bareTitle(pr.title).replace(/^[a-z]+(?=[\s-])/, w => w[0].toUpperCase() + w.slice(1)))} <span class="num">#${pr.number}</span>` : esc(cardName(todo));
  const hint = [need.kind === "merge" ? mergeHolds(pr) || need.ask : need.ask, need.reason].filter(Boolean).join("\n");
  const from = repo ? `<span class="repo">${esc(repo)}</span>` : "";
  return `<button class="nyrow" ${opens} title="${esc(hint)}"><span class="tx"><span class="nm">${from}${title}</span>${needLine(need, work, pr)}</span>`
    + (need.since ? `<span class="age" title="How long it has waited for you">${ageSpan(need.since, "", true)}</span>` : "")
    + `<span class="chev" aria-hidden="true">›</span></button>`;
}

/* Has pull request `pr`'s converge session ask its run's question again, through the board
   whose API is at `api`. Kept alive past a page change, since another repo's row also leaves
   for that repo. */
async function askAgain(api, pr) {
  if (FIXTURE) return;
  try {
    const res = await fetch(`${api}pr/ask-again`, {
      method: "POST",
      keepalive: true,
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr }),
    });
    const body = await res.json().catch(() => ({}));
    if (!res.ok || !body.ok) toast(body.error || `the question could not be asked again (${res.status})`, null, true);
  } catch (err) {
    toast(`the question could not be asked again: ${err}`, null, true);
  }
}

/* What of `pulls` and the work cards `todos` waits on the reader: `{ pr }` or `{ todo }`, each
   with its `need`. */
function needItems(pulls, todos) {
  return [
    ...pulls.map(pr => ({ pr, need: prNeed(pr) })).filter(i => i.need),
    ...todos.map(todo => ({ todo, need: workNeed(todo) })).filter(i => i.need),
  ];
}

/* The Needs you column: every open pull request and work card waiting on the reader, in a group
   per kind of ask with the longest waiting first. An ask with no clock goes last. `items` are
   `{ pr }` or `{ todo }`, each with its `need`. */
function needsColumn(items) {
  if (!items.length) {
    return `<div class="empty"><b>Nothing needs you.</b><br>A question, a permission prompt,
      a plan to approve, an error the board cannot retry, or a pull request ready to land shows up here.</div>`;
  }
  const sorted = items.slice().sort((a, b) => (a.need.since || Infinity) - (b.need.since || Infinity) || 0);
  return Object.entries(NEED_GROUPS).map(([group, [heading, glyph, tone]]) => {
    const rows = sorted.filter(i => NEED_KINDS[i.need.kind].group === group);
    return rows.length ? `<section class="nygrp"><h4><span class="t-${tone}">${pvIcon(PV_GLYPH[glyph])}</span>${heading}<span class="c">${rows.length}</span></h4>`
      + `<div class="nyrows">${rows.map(i => i.html || needRow(i)).join("")}</div></section>` : "";
  }).join("");
}

const IDLE_NOTE = "Opening it does not reset this. Only a prompt, or the session starting work again, does.";

/* A quiet chip for a session at rest with nothing asked. Only an ask is urgent, and an ask
   moves its card to Needs you. `why` starts the chip's title. */
function idleChip(since, why) {
  return `<span class="chip idle mono" title="${esc(why)} ${IDLE_NOTE}">idle ${ageSpan(since, "", true)}</span>`;
}
