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

/* Whether an open pull request's card asks for what this card's session waits on. Only the
   first pull request hears about the session, and a merged card never asks. */
function askedOnPR(id) {
  const first = workPRs(id)[0];
  return FOLD_HOSTS.has(first) && ((STATE && STATE.pulls) || [])
    .some(p => String(p.number) === first && (!p.state || p.state === "OPEN"));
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
/* Each kind of ask: the words its card leads with, its button, and its tier. A `blocked`
   ask stops an agent until the reader acts. A `ready` one is work only the reader can land. */
const NEED_KINDS = {
  question: { tier: "blocked", lead: "Asked you:", verb: "Answer" },
  approval: { tier: "blocked", lead: "Cycle budget spent.", verb: "Approve more" },
  contested: { tier: "blocked", lead: "Converge contested.", verb: "Take over" },
  menu: { tier: "blocked", lead: "Waiting on a choice.", verb: "Choose" },
  command: { tier: "blocked", lead: "Approve a command:", verb: "Choose" },
  file_change: { tier: "blocked", lead: "Approve an edit:", verb: "Choose" },
  permissions: { tier: "blocked", lead: "Approve:", verb: "Choose" },
  error: { tier: "blocked", lead: "Stopped on an error.", verb: "Open" },
  plan: { tier: "blocked", lead: "Plan to approve.", verb: "Review plan" },
  merge: { tier: "ready", lead: "Ready to merge.", verb: "Merge…" },
};

/* What a session stopped on a choice asks, from the board's `asked`. A terminal's menu has no
   `kind`, since the board only knows that one is open. */
function choiceNeed(asked) {
  const { kind, at, text, titled, reason, more } = asked;
  if (kind === "question") return { kind, since: at, ask: agentAskSplit(text).ask, more };
  if (!NEED_KINDS[kind]) return { kind: "menu", since: at, ask: "Its session stopped on a menu, an approval or a question." };
  return { kind, since: at, ask: kind === "file_change" ? shortPath(text) : text, raw: true,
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
  if (cv.stop === "needs-input") {
    const asks = cv.questions || [];
    return { kind: "question", since, session: "converge", more: Math.max(0, asks.length - 1),
      ask: asks[0] || "The converge run stopped on a decision." };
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
    return { kind: "plan", since, ask: "The plan is written and waits for your approval." };
  return null;
}

/* The same for Needs you, where a pull request's card may already ask it. */
function workNeed(t) {
  const ask = workAsk(t);
  return ask && ask.kind !== "plan" && askedOnPR(t.id) ? null : ask;
}

// Blocked before ready, then the longest waiting first. An ask with no clock goes last.
function needOrder(a, b) {
  const tier = n => (NEED_KINDS[n.kind].tier === "blocked" ? 0 : 1);
  return tier(a.need) - tier(b.need) || (a.need.since || Infinity) - (b.need.since || Infinity);
}

// What is asked. A `raw` ask is a tool's own words rather than markdown.
function askWords(need) {
  return need.code ? `<code>${esc(need.ask)}</code>` : need.raw ? esc(need.ask) : mdInline(need.ask);
}

// The line a Needs you card leads with: what is asked, why, and for how long.
function needAsk(need) {
  const why = need.reason ? `<span class="why">${esc(need.reason)}</span>` : "";
  return `<div class="nyask"><span class="q"><b>${esc(NEED_KINDS[need.kind].lead)}</b> ${askWords(need)}${why}</span>${
    need.since ? `<span class="age">${ageSpan(need.since, "", true)}</span>` : ""}</div>`;
}

/* The card's one action and where it happens. `attrs` say what the button opens. */
function needAct(need, attrs) {
  const where = need.kind === "merge" ? "in the pull request's view"
    : need.session ? `in its ${need.session} session` : "in its session";
  const more = need.more ? `, and ${need.more} more question${need.more === 1 ? "" : "s"}` : "";
  return `<div class="nyact"><button class="rbtn tiny go" ${attrs}>${esc(NEED_KINDS[need.kind].verb)}</button>`
    + `<span class="where">${esc(where + more)}</span></div>`;
}

/* The Needs you column: every open pull request and work card waiting on the reader. `items`
   are `{ pr }` or `{ todo }`, each with its `need`. */
function needsColumn(items) {
  if (!items.length) {
    return `<div class="empty"><b>Nothing needs you.</b><br>A question, a permission prompt,
      a plan to approve, an error the board cannot retry, or a pull request ready to land shows up here.</div>`;
  }
  const card = ({ pr, todo, need }) => {
    const tier = NEED_KINDS[need.kind].tier === "ready" ? "nyr" : "nyb";
    if (pr) {
      return prCard(pr, `needcard ${tier}`, "", { lead: needAsk(need),
        act: needAct(need, need.todo ? `data-todo="opensession" data-id="${esc(need.todo)}"`
          : `data-need-pr="${pr.number}" data-need-session="${esc(need.session)}"`) });
    }
    return `<div class="card needcard ${tier}" data-todo="opensession" data-id="${esc(todo.id)}" style="cursor:pointer">
      ${needAsk(need)}
      <div class="n"><span class="prnum">Work</span> · started ${ageSpan(todo.started_at || todo.created_at, "", true)}${workPRs(todo.id).length ? "" : " · no pull request yet"}</div>
      <h5>${esc(cardName(todo))}</h5>
      ${needAct(need, `data-todo="opensession" data-id="${esc(todo.id)}"`)}</div>`;
  };
  const group = (label, list) => list.length
    ? `<div class="nygrp"><span>${label}</span><span class="c">${list.length}</span></div>` + list.map(card).join("")
    : "";
  const sorted = items.slice().sort(needOrder);
  return `<div class="nynote">Sessions stopped until you act, and pull requests only you can land.
      Longest waiting first. An idle session stays in its own column.</div>`
    + group("Stopped on you", sorted.filter(i => NEED_KINDS[i.need.kind].tier === "blocked"))
    + group("Ready for you", sorted.filter(i => NEED_KINDS[i.need.kind].tier === "ready"));
}

const IDLE_NOTE = "Opening it does not reset this. Only a prompt, or the session starting work again, does.";

/* A quiet chip for a session at rest with nothing asked. Only an ask is urgent, and an ask
   moves its card to Needs you. `why` starts the chip's title. */
function idleChip(since, why) {
  return `<span class="chip idle mono" title="${esc(why)} ${IDLE_NOTE}">idle ${ageSpan(since, "", true)}</span>`;
}
