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

/* The name the person typed, else the automatic title, else the prompt, truncated. */
function cardName(t) {
  if (t.title || t.auto_title) return t.title || t.auto_title;
  const words = promptWords(t.prompt);
  return words.length > 90 ? words.slice(0, 90) + "…" : words;
}

/* Whether a pull request's card carries this one instead. Needs both the
   server's link to the pull request and that card being drawn. A pinned card
   keeps its place in Work as well. */
function foldsIntoCard(t) {
  return !t.pinned && workPRs(t.id).some(n => FOLD_HOSTS.has(n));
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
  plan: { tier: "blocked", lead: "Plan to approve.", verb: "Review plan" },
  merge: { tier: "ready", lead: "Ready to merge.", verb: "Merge…" },
};

/* What an open pull request waits on the reader for, or null. A converge's own stop comes
   first, since it says what it asks. `session` is the session kind to open for it. A stacked
   pull request is never ready to merge, since merging it lands in its parent's branch. */
function prNeed(pr) {
  const wf = WFLOW[String(pr.number)] || {};
  const cv = wf.converge && !wf.converge.stale ? wf.converge : {};
  // The converge artifact's stamp dates only its own stop. A menu has no clock unless every session waits.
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
  if (wf.choosing)
    return { kind: "menu", since: wf.attention || null, session: wf.choosing, ask: "A session stopped on a menu, an approval or a question." };
  const shown = wfDisplay(pr.number);
  if (shown && shown.rank === 0 && !isStacked(pr))
    return { kind: "merge", since: null, session: "", ask: "Reviewed and gated on the current head." };
  return null;
}

/* Whether the Needs you column is on the page. It needs the queue, and review-only mode hides it. */
function needsDrawn() {
  return panel("github").present && !(REVIEW_ONLY && feature("to_review"));
}

/* What a work card waits on the reader for that no pull request's card asks, or null. */
function workNeed(t) {
  if (ENDING_WORK.has(t.id)) return null;
  const since = WORK_ATTENTION[t.id] || null;
  if (WORK_CHOOSING.has(t.id) && !askedOnPR(t.id))
    return { kind: "menu", since, ask: "Its session stopped on a menu, an approval or a question." };
  if ((WORK_WAITS[t.id] || {}).plan)
    return { kind: "plan", since, ask: "The plan is written and waits for your approval." };
  return null;
}

// Blocked before ready, then the longest waiting first. An ask with no clock goes last.
function needOrder(a, b) {
  const tier = n => (NEED_KINDS[n.kind].tier === "blocked" ? 0 : 1);
  return tier(a.need) - tier(b.need) || (a.need.since || Infinity) - (b.need.since || Infinity);
}

// The line a Needs you card leads with: what is asked, and for how long.
function needAsk(need) {
  return `<div class="nyask"><span class="q"><b>${esc(NEED_KINDS[need.kind].lead)}</b> ${mdInline(need.ask)}</span>${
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
      a plan to approve or a pull request ready to land shows up here.</div>`;
  }
  const card = ({ pr, todo, need }) => {
    const tier = NEED_KINDS[need.kind].tier === "ready" ? "nyr" : "nyb";
    if (pr) {
      return prCard(pr, `needcard ${tier}`, "", { lead: needAsk(need),
        act: needAct(need, `data-need-pr="${pr.number}" data-need-session="${esc(need.session)}"`) });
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

/* A quiet chip for a session at rest with nothing asked. Only an ask is urgent, and an ask
   moves its card to Needs you. `why` starts the chip's title. */
function idleChip(since, why) {
  return `<span class="chip idle mono" title="${esc(why)} Opening it does not reset this. Only a prompt, or the session starting work again, does.">idle ${ageSpan(since, "", true)}</span>`;
}

/* One work card's row. `cls` adds classes, and `own` keeps `note` over the worktree's wait. */
function workRow(t, tone, note, { cls = "", own = false } = {}) {
  const stalled = WORK_ATTENTION[t.id] || null;
  if (!own) note = workWaitNote(WORK_WAITS[t.id]) || note;
  return `
    <div class="att ${tone} ${cls}" data-todo="opensession" data-id="${esc(t.id)}" style="cursor:pointer">
    <div class="rail"></div>
    <div><b>${esc(cardName(t))}</b>
      ${stageBar(t)}
      <div class="w">${note}</div>
      ${workPRList(t)}
      <div class="row">
        <span class="age">${t.started_at ? ageSpan(t.started_at) : ageSpan(t.created_at)}</span>
        ${stalled ? idleChip(stalled, "Its session has sat at its prompt this long.") : ""}
        ${t.session_unknown
          ? `<span class="chip" title="The board has not been able to read the session list yet, so it cannot say whether this one is running. It is not a claim that the session has ended.">checking…</span>`
          : t.session && !t.running
          ? `<span class="chip closed" title="The session is closed — parked, or reclaimed. Open resumes the conversation where it stopped.">closed</span>`
          : ""}
        ${/* Only when the card overrides the board's model. */
          t.model
          ? `<span class="chip" title="This card was written for ${esc(modelName(t.model))}, overriding the board's default.">${esc(modelName(t.model))}</span>`
          : ""}
        <span class="acts">
          <button class="rbtn tiny${t.pinned ? " on" : ""}" data-todo="pin" data-id="${esc(t.id)}"
            title="${t.pinned ? "Let it fall back into order" : "Hold it at the top of this column"}">${PIN_GLYPH}</button>
          <button class="rbtn tiny" data-todo="rename" data-id="${esc(t.id)}"
            title="Give this card a name of its own. The prompt is unchanged.">Name</button>
          <button class="rbtn tiny" data-todo="edit" data-id="${esc(t.id)}"
            title="Change the prompt and the settings it starts with.">Edit</button>
          ${t.session
            ? `<button class="rbtn tiny" data-todo="opensession" data-id="${esc(t.id)}">Open</button>`
            : `<button class="rbtn tiny" data-todo="start" data-id="${esc(t.id)}">Start</button>`}
          ${/* Only while there is a process to close. */
            t.session && t.running && !t.session_unknown
            ? `<button class="rbtn tiny" data-todo="park" data-id="${esc(t.id)}"
                title="Close this session and free its memory. The card stays and Open resumes the conversation.">Park</button>`
            : ""}
          <button class="rbtn tiny" data-todo="remove" data-id="${esc(t.id)}">Remove</button>
        </span>
      </div></div></div>`;
}

function renderWork() {
  const all = (STATE && STATE.todos) || [];
  // One search narrows both this panel and the pull request columns.
  const wscores = todoScores((el("mqq") || {}).value || "");
  const matched = wscores
    ? all.filter(t => wscores.has(t.id))
        .sort((a, b) => wscores.get(b.id) - wscores.get(a.id))
    : all;
  // A card whose session goes with its removed pull request card is off the board.
  const kept = matched.filter(t => !ENDING_WORK.has(t.id));
  const todos = kept.filter(t => !foldsIntoCard(t));
  // Counted after the query, or it would claim cards the search hid.
  const folded = kept.length - todos.length;
  // Pinned first within each group, never across groups.
  const running = pinnedFirst(todos.filter(t => t.running));
  const started = pinnedFirst(todos.filter(t => !t.running && t.session));
  const saved = pinnedFirst(todos.filter(t => !t.session));
  // Counts this panel's cards only. A folded card counts on its pull request.
  el("work-chip").textContent = running.length
    ? `${running.length} running`
    : todos.length ? `${todos.length} saved` : "";

  let html = "";
  // The configured work prefix, or "" when a prompt runs in a plain session.
  const lead = esc((((STATE && STATE.project) || {}).work_prefix || "").trim());
  // A card waiting on the reader points at Needs you, or says its ask itself when that column is not drawn.
  const noted = t => {
    const need = workNeed(t);
    if (!need) return null;
    return needsDrawn()
      ? workRow(t, "", "<span class='t-mut'>Waiting on you, shown under Needs you</span>", { cls: "nydim", own: true })
      : workRow(t, "attention", `<span style='color:var(--warn)'>${esc(NEED_KINDS[need.kind].lead)}</span> ${esc(need.ask)}`,
        { own: true });
  };
  html += running.map(t => noted(t) || workRow(t, "attention", t.plain || !lead
    ? "<span style='color:var(--ok)'>running</span> — open it to follow along"
    : `<span style='color:var(--ok)'>${lead} running</span> — open it to answer its questions`)).join("");
  html += started.map(t => noted(t) || workRow(t, "", "its session has ended — bring it back to resume that conversation")).join("");
  html += saved.map(t => workRow(t, "", "saved, not started")).join("");
  if (!todos.length && wscores) {
    /* Filtered rather than empty, so it must not read as nothing saved. */
    html += `<div class="empty">No work card matches that.
       <br>Clear the search to see ${all.length === 1 ? "the one card" : `all ${all.length} cards`}.</div>`;
  } else if (!todos.length && folded) {
    /* Every card is shown on its pull request, which is not "no work in flight". */
    const runs = lead ? `${lead} run` : "session";
    html += `<div class="empty">${folded === 1 ? `The one ${runs} in flight is` : `All ${folded} ${runs}s in flight are`}
       shown on the pull request${folded === 1 ? " it" : "s they"} opened.
       <br>Press <b>New…</b> to write another prompt.</div>`;
  } else if (!todos.length) {
    /* An empty state directory is named, since a board pointed at the wrong
       one looks exactly like an empty board. */
    const st = (STATE && STATE.state) || {};
    html += st.empty
      ? `<div class="empty">Nothing is saved in this board's state directory yet.
         <br><span class="mono">${esc(st.dir || "unknown")}</span>
         <br>If saved prompts and sessions were expected here, this board is pointed
         <br>somewhere else — set <span class="mono">[state] dir</span> in
         <span class="mono">.pullman.toml</span>, or pass <span class="mono">--state-dir</span>.</div>`
      : `<div class="empty">No work in flight.<br>Press <b>New…</b> to write a prompt${
        lead ? `<br>and start it as a <span class="mono">${lead}</span>` : ""}.</div>`;
  }
  el("work").innerHTML = html;
  tickAges();
}
