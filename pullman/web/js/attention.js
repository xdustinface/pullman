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

/* A card's title when it has one, else its prompt, truncated. */
function cardName(t) {
  if (t.title) return t.title;
  return t.prompt.length > 90 ? t.prompt.slice(0, 90) + "…" : t.prompt;
}

/* Whether a pull request's card carries this one instead. Needs both the
   server's link to the pull request and that card being drawn. */
function foldsIntoCard(id) {
  const pr = WORK_FOLDED[id];
  return !!pr && FOLD_HOSTS.has(String(pr));
}

/* The state line for a work card whose worktree waits on the reader, or "". */
function workWaitNote(wait) {
  if (!wait) return "";
  if (wait.plan)
    return "<span style='color:var(--warn)'>plan waiting for your approval</span>, open it to approve the plan";
  if (!wait.verdict) return "";
  const word = esc(VERDICT_WORD[wait.verdict] || "gate failed");
  return `<span style='color:var(--bad)'>${word}</span>${wait.detail ? `, ${esc(wait.detail)}` : ""}`;
}

function renderWork() {
  const all = (STATE && STATE.todos) || [];
  // One search narrows both this panel and the pull request columns.
  const wscores = todoScores((el("mqq") || {}).value || "");
  const matched = wscores
    ? all.filter(t => wscores.has(t.id))
        .sort((a, b) => wscores.get(b.id) - wscores.get(a.id))
    : all;
  const todos = matched.filter(t => !foldsIntoCard(t.id));
  // Counted after the query, or it would claim cards the search hid.
  const folded = matched.length - todos.length;
  // Pinned first within each group, never across groups.
  const running = pinnedFirst(todos.filter(t => t.running));
  const started = pinnedFirst(todos.filter(t => !t.running && t.session));
  const saved = pinnedFirst(todos.filter(t => !t.session));
  // Counts this panel's cards only. A folded card counts on its pull request.
  el("work-chip").textContent = running.length
    ? `${running.length} running`
    : todos.length ? `${todos.length} saved` : "";

  const row = (t, tone, note) => {
    const stalled = WORK_ATTENTION[t.id] || null;
    note = workWaitNote(WORK_WAITS[t.id]) || note;
    return `
    <div class="att ${tone} ${stalled ? "waiting" : ""}" data-todo="opensession" data-id="${esc(t.id)}" style="cursor:pointer">
      <div class="rail"></div>
      <div><b>${esc(cardName(t))}</b>
        <div class="w">${note}</div>
        <div class="row">
          <span class="age">${t.started_at ? ageSpan(t.started_at) : ageSpan(t.created_at)}</span>
          ${stalled ? `<span class="chip accent" title="Its session has been sitting at its prompt this long. Opening it does not reset this — only firing a prompt, or the session starting work again, does.">waiting ${ageSpan(stalled, "waitchip", true)}</span>` : ""}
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
  };

  let html = "";
  // The configured work prefix, or "" when a prompt runs in a plain session.
  const lead = esc((((STATE && STATE.project) || {}).work_prefix || "").trim());
  html += running.map(t => row(t, "attention", t.plain || !lead
    ? "<span style='color:var(--ok)'>running</span> — open it to follow along"
    : `<span style='color:var(--ok)'>${lead} running</span> — open it to answer its questions`)).join("");
  html += started.map(t => row(t, "", "its session has ended — bring it back to resume that conversation")).join("");
  html += saved.map(t => row(t, "", "saved, not started")).join("");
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
