"use strict";

// ---------------------------------------------------------------------------
// Needs attention
// ---------------------------------------------------------------------------
/* Work in flight. A /pr session lives for hours
   with no pull request to hang off, so without this the only way back to one
   is remembering it exists — which is exactly how one got stranded. */
// The pin glyph, as one literal rather than a token: it is a character, and the
// board draws it in three places that must not drift apart.
const PIN_GLYPH = "\u{1F4CC}";

/* Pinned entries first, the rest in the order they came. A stable partition
   rather than a sort, so nothing inside either half is reordered — the columns
   already carry an order somebody chose, and a pin is not a licence to rewrite
   it. */
function isPinned(pr) {
  return PINS.has(String(pr.number));
}

function pinnedPRs(rows) {
  return [...rows.filter(isPinned), ...rows.filter(p => !isPinned(p))];
}

// The same rule over cards that carry their own styling, so a column assembled
// from several groups can still be pinned as one list.
function pinnedCards(cards) {
  return [...cards.filter(([p]) => isPinned(p)), ...cards.filter(([p]) => !isPinned(p))];
}

// The ready column: merged rows lead it, and everything under them is pinned as
// one list rather than group by group. Merged sits above the pins on purpose -
// those rows are the ones already gone, and a pin is for something still being
// decided, so lifting one over them would bury the answer under the question.
function readyColumn(merged, rest) {
  return [...pinnedCards(merged), ...pinnedCards(rest)];
}

function pinnedFirst(rows) {
  return [...rows.filter(r => r.pinned), ...rows.filter(r => !r.pinned)];
}

/* What a work card is called. The prompt is what the work *is* and is often a
   paragraph, which makes a poor card — so a title replaces it for display when
   there is one. Truncation stays on the prompt, since a title is short by
   construction and cutting one would only ever hide a name somebody chose. */
function cardName(t) {
  if (t.title) return t.title;
  return t.prompt.length > 90 ? t.prompt.slice(0, 90) + "…" : t.prompt;
}

/* Whether this card is being carried by a pull request's card instead.

   Both halves are required and neither is guessed at: the server says which
   pull request the run opened, and only where it could resolve one positively,
   while the queue says whether that pull request's card was drawn somewhere a
   reader can see it. Lose either and the card is back in this panel, which is
   where it was before any of this. */
function foldsIntoCard(id) {
  const pr = WORK_FOLDED[id];
  return !!pr && FOLD_HOSTS.has(String(pr));
}

function renderWork() {
  const all = (STATE && STATE.todos) || [];
  // A `/pr` run whose pull request is on screen is shown there, as a row on
  // that card, rather than twice. Folded, never dropped: the card comes back
  // here the instant the pull request stops carrying it.
  // Narrowed by the same query that narrows the pull request columns, so one
  // search covers the whole board rather than half of it.
  const wscores = todoScores((el("mqq") || {}).value || "");
  const matched = wscores
    ? all.filter(t => wscores.has(t.id))
        .sort((a, b) => wscores.get(b.id) - wscores.get(a.id))
    : all;
  const todos = matched.filter(t => !foldsIntoCard(t.id));
  // Counted against what the query left, not against the whole list, or the
  // "folded" line would claim cards the search has already put away.
  const folded = matched.length - todos.length;
  // Pinned first, and inside each group rather than across them: a pin holds a
  // card at the top of what it already belongs to, it does not change what the
  // card is. A running session sorted under a pinned saved prompt would be the
  // pin quietly reordering the board's meaning rather than its display.
  const running = pinnedFirst(todos.filter(t => t.running));
  const started = pinnedFirst(todos.filter(t => !t.running && t.session));
  const saved = pinnedFirst(todos.filter(t => !t.session));
  // What this panel is holding, never what the board is running: a folded card
  // is counted on the pull request carrying it, and counting it here too would
  // make the chip disagree with the cards under it.
  el("work-chip").textContent = running.length
    ? `${running.length} running`
    : todos.length ? `${todos.length} saved` : "";

  const row = (t, tone, note) => {
    const stalled = WORK_ATTENTION[t.id] || null;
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
          ${/* Only when the card overrides the board, because that is the only
                case worth a chip: a card following the default is what every
                card does, and labelling all of them would say nothing. */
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
            ${/* Only while there is a process to close. Park ends the session and
                  keeps everything else, so the card is left exactly as the one
                  above whose session was reclaimed — "closed", and Open resumes
                  it. Hidden rather than disabled on a card with nothing running,
                  which would be a button whose only outcome is a message. */
              t.session && t.running && !t.session_unknown
              ? `<button class="rbtn tiny" data-todo="park" data-id="${esc(t.id)}"
                  title="Close this session and free its memory. The card stays and Open resumes the conversation.">Park</button>`
              : ""}
            <button class="rbtn tiny" data-todo="remove" data-id="${esc(t.id)}">Remove</button>
          </span>
        </div></div></div>`;
  };

  let html = "";
  // The command a card's prompt is typed after, such as /pr, or "" on a board
  // whose config names none. A plain card, or any card on such a board, runs
  // its prompt in an ordinary session, so its label must not claim one drives it.
  const lead = esc((((STATE && STATE.project) || {}).work_prefix || "").trim());
  html += running.map(t => row(t, "attention", t.plain || !lead
    ? "<span style='color:var(--ok)'>running</span> — open it to follow along"
    : `<span style='color:var(--ok)'>${lead} running</span> — open it to answer its questions`)).join("");
  html += started.map(t => row(t, "", "its session has ended — bring it back to resume that conversation")).join("");
  html += saved.map(t => row(t, "", "saved, not started")).join("");
  if (!todos.length && wscores) {
    /* A query that matched no work card. Distinct from every emptiness below:
       the panel is not empty, it is filtered, and saying "nothing is saved" over
       a board full of cards would read as the state directory having been lost —
       which is exactly the misreading the branch below exists to prevent. */
    html += `<div class="empty">No work card matches that.
       <br>Clear the search to see ${all.length === 1 ? "the one card" : `all ${all.length} cards`}.</div>`;
  } else if (!todos.length && folded) {
    /* Empty because every card is being carried elsewhere, which is a different
       thing to say than no work in flight — and saying the second over a running
       `/pr` run is the panel calling live work absent. */
    const runs = lead ? `${lead} run` : "session";
    html += `<div class="empty">${folded === 1 ? `The one ${runs} in flight is` : `All ${folded} ${runs}s in flight are`}
       shown on the pull request${folded === 1 ? " it" : "s they"} opened.
       <br>Press <b>New…</b> to write another prompt.</div>`;
  } else if (!todos.length) {
    /* An empty board and a board pointed at the wrong directory look identical,
       and reading the second as the first is how a misresolved state directory
       read as data loss. So when the directory holds nothing at all — no
       prompts, no remembered conversations — say that and name it, instead of
       an empty panel that looks like an ordinary quiet day. */
    const st = (STATE && STATE.state) || {};
    html += st.empty
      ? `<div class="empty">Nothing is saved in this board's state directory yet.
         <br><span class="mono">${esc(st.dir || "unknown")}</span>
         <br>If saved prompts and sessions were expected here, this board is pointed
         <br>somewhere else — set <span class="mono">[state] dir</span> in
         <span class="mono">.board.toml</span>, or pass <span class="mono">--state-dir</span>.</div>`
      : `<div class="empty">No work in flight.<br>Press <b>New…</b> to write a prompt${
        lead ? `<br>and start it as a <span class="mono">${lead}</span>` : ""}.</div>`;
  }
  el("work").innerHTML = html;
  tickAges();
}
