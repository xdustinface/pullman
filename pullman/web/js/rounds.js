"use strict";

// ---------------------------------------------------------------------------
// The Conversation tab's review rounds, and the bar that steps through open threads
// ---------------------------------------------------------------------------
// The newest round of each pull request when it was last drawn, by its review's id.
const PR_ROUND_LAST = new Map();
// The thread the reader last stepped to or followed a link to.
let PR_THREAD_AT = null;
// The followed link to a thread not shown yet: its pull request, its URL, and whether a read
// that can find the thread was `asked` for.
let PR_THREAD_LINK = null;

/* Splits a timeline into rounds and single entries. A round is a bot's review with its
   threads, and the commits, pushes, bot comments and bot replies that led to it. Everything else
   stands alone, so a timeline no bot reviewed has no round. */
function convRounds(timeline) {
  const out = [];
  const opened = new Set(timeline.filter(e => e.kind === "thread").map(e => e.review));
  // GitHub records each reply in a thread as a review of its own, without words or threads.
  const isReply = e => e.state === "COMMENTED" && !pvSaid(e) && !opened.has(e.id);
  let round = null, before = [];
  const settle = () => {
    // A bot's comment straight after a round reports on it.
    while (round && before.length && before[0].kind === "comment") round.items.push(before.shift());
    out.push(...before.map(entry => ({ entry })));
    round = null;
    before = [];
  };
  for (const e of timeline) {
    if (e.kind === "review" && e.bot && isReply(e)) (round && !before.length ? round.items : before).push(e);
    else if (e.kind === "review" && e.bot) {
      // A bot can approve in a second review without words, which settles the first one.
      if (round && !before.length && !pvSaid(e) && round.reviews[0].author === e.author) {
        round.reviews.push(e);
        round.items.push(e);
      } else {
        round = { id: e.id, reviews: [e], items: [...before, e] };
        before = [];
        out.push({ round });
      }
    } else if (e.kind === "thread" && round && round.reviews.some(r => r.id === e.review)) round.items.push(e);
    else if (["commit", "force_pushed"].includes(e.kind) || (e.kind === "comment" && e.bot)) before.push(e);
    else {
      settle();
      out.push({ entry: e });
    }
  }
  settle();
  return out;
}

/* The paragraphs and list items of a text as plain words, without what it folds away, its
   alerts and its task boxes. `bold` says the whole of one is bold. A hidden text has none. */
function plainLines(c) {
  if (c.hidden) return [];
  let html = c.html == null ? prMarkdown(c.body || "") : c.html;
  for (let was = ""; was !== html;) {
    was = html;
    html = html.replace(/<details\b(?:(?!<details\b)[\s\S])*?<\/details>/g, "");
  }
  html = html.replace(/<div class="gh-markdown-alert[\s\S]*?<\/div>|<li class="gh-task-list-item[\s\S]*?<\/li>|<sub>[\s\S]*?<\/sub>/g, "");
  return [...html.matchAll(/<(p|li)\b[^>]*>([\s\S]*?)<\/\1>/g)].map(([, , inner]) => ({
    text: unesc(inner.replace(/<[^>]+>/g, " ").replace(/&#x27;/g, "'")).replace(/\s+/g, " ").replace(/ (?=[.,:;!?)])/g, "")
      .replace(/^[\p{Extended_Pictographic}️\s]+/u, "").trim(),
    bold: /^\s*<(strong|b)>(?:(?!<\/\1>)[\s\S])*<\/\1>\s*$/.test(inner),
  })).filter(line => line.text);
}

/* What a thread says in one line: its bold title, or else its first line. `kind` is the
   first word or two of a line above the title, such as a bot's "Warning". */
function threadSays(t) {
  const lines = plainLines(t.comments[0]);
  const title = lines.find(l => l.bold) || lines[0];
  const kind = title && title !== lines[0] ? lines[0].text.split(/[,·|]/)[0].trim() : "";
  return { kind: kind.length <= 24 ? kind : "", text: title ? title.text : "Comment" };
}

const threadReplies = t => t.comments.slice(1);
const foldChev = open => `<span class="chev${open ? " open" : ""}">›</span>`;

function roundLine(round, open) {
  const verdict = r => (r.state === "DISMISSED" && r.was) || r.state;
  // An approval or change request stands over a later comment.
  const review = [...round.reviews].reverse().find(r => ["APPROVED", "CHANGES_REQUESTED"].includes(verdict(r)))
    || round.reviews[round.reviews.length - 1];
  const state = verdict(review);
  const threads = round.items.filter(e => e.kind === "thread" && e.comments.length);
  const left = threads.filter(t => !t.resolved).length;
  const replies = threads.flatMap(threadReplies).filter(c => !c.bot).length;
  const commits = round.items.filter(e => e.kind === "commit").length;
  const [, chip] = (PV_REVIEW[state] || PV_REVIEW.COMMENTED).chip;
  const tone = { APPROVED: "ok", CHANGES_REQUESTED: "bad" }[state] || (left ? "warn" : "");
  // An approval without words must not show the words of the change request it settles.
  const said = round.reviews.filter(r => verdict(r) === state).flatMap(r => (pvSaid(r) ? plainLines(r) : []))[0];
  const facts = [
    threads.length ? esc(agentCount(threads.length, "1 thread", "# threads")) + (left ? `, <b class="t-warn">${left} open</b>` : "") : "",
    replies ? agentCount(replies, "1 reply", "# replies") : "",
    // A force push lists the whole branch again, so its commits are no measure of what is new.
    round.items.some(e => e.kind === "force_pushed") ? "force-pushed" : commits ? agentCount(commits, "1 commit", "# commits") : "",
  ].filter(Boolean).join(" · ");
  return `<button class="pvfoldline" data-pv-fold="${esc(round.id)}" aria-expanded="${open}">${foldChev(open)}${pvAvatar(review.author, true, "xs")}`
    + `<i class="pvdot ${tone}${review.state === "DISMISSED" ? " past" : ""}" title="${chip}${review.state === "DISMISSED" ? ", since dismissed" : ""}"></i>`
    + `<b>${esc(review.author)}</b><span class="said">${esc(said ? said.text : chip)}</span>`
    + `<span class="sp"></span><span class="facts">${facts}</span>${pvAgo(review.at)}</button>`;
}

/* An open thread of a folded round, as a line that unfolds in place. */
function threadLine(t) {
  const open = PR_CONV_OPEN.has(t.id);
  const { kind, text } = threadSays(t);
  const tone = /^(blocker|critical|major)/i.test(kind) ? "t-bad" : /^warning/i.test(kind) ? "t-warn" : "";
  const replies = threadReplies(t);
  const facts = [t.path.split("/").pop(), replies.length
    ? `${agentCount(replies.length, "1 reply", "# replies")}, last by ${replies[replies.length - 1].author}` : ""].filter(Boolean).join(" · ");
  return `<button class="pvfoldline in" data-pv-fold="${esc(t.id)}" aria-expanded="${open}">${foldChev(open)}${pvAvatar(t.comments[0].author, t.comments[0].bot, "xs")}`
    + `${kind ? `<b class="kind ${tone}">${esc(kind)}</b>` : ""}<span class="said ink">${esc(text)}</span>`
    + `<span class="sp"></span><span class="facts" title="${esc(t.path)}">${esc(facts)}</span>${pvAgo(t.at)}</button>`
    + (open ? `<div class="pvunder">${pvThread(t)}</div>` : "");
}

/* The timeline with each round as a line. The newest round starts open, and one the reader
   has open stays open when a newer one lands. A folded round keeps its open threads in sight. */
function roundsHTML(number, conv, pr) {
  const parts = convRounds(conv.timeline || []);
  const last = parts.filter(p => p.round).pop();
  if (last && PR_ROUND_LAST.get(number) !== last.round.id) {
    PR_ROUND_LAST.set(number, last.round.id);
    PR_CONV_OPEN.add(last.round.id);
  }
  let html = "", lines = [];
  const flush = () => {
    if (lines.length) html += `<div class="pvfoldlines">${lines.join("")}</div>`;
    lines = [];
  };
  for (const { entry, round } of parts) {
    if (entry) {
      flush();
      html += pvTimelineItem(entry, pr);
      continue;
    }
    const open = PR_CONV_OPEN.has(round.id);
    lines.push(roundLine(round, open));
    if (open) {
      flush();
      html += round.items.map(e => pvTimelineItem(e, pr)).join("");
    } else {
      lines.push(...round.items.filter(e => e.kind === "thread" && e.comments.length && (!e.resolved || REVIEW_REPLYING.has(e.id))).map(threadLine));
    }
  }
  flush();
  return html;
}

const threadBar = () => `<div class="pvstep" id="pv-step" hidden><div><b>Open threads</b>
  <button class="rbtn tiny" data-pvr="step" data-step="-1" title="Previous open thread">↑</button>
  <button class="rbtn tiny" data-pvr="step" data-step="1" title="Next open thread">↓</button>
  <span class="mono" id="pv-step-n"></span><span class="sp"></span><span class="t-faint"><span class="kbd">n</span> next <span class="kbd">p</span> previous</span></div></div>`;

const drawnThreads = conv => ((conv && conv.timeline) || []).filter(e => e.kind === "thread" && e.comments.length);

/* Folds each thread that was resolved since `before` was read. One with a reply being written
   stays unfolded, since folding would hide the reply box. */
function foldResolved(before, conv) {
  const open = new Set(drawnThreads(before).filter(t => !t.resolved).map(t => t.id));
  for (const t of drawnThreads(conv)) {
    if (t.resolved && open.has(t.id) && !REVIEW_REPLYING.has(t.id)) PR_CONV_OPEN.delete(t.id);
  }
}

/* Says how many threads are open and which one the reader is at, and marks that one. A resolved
   one is marked while it is unfolded. */
function drawThreadBar(conv) {
  const open = drawnThreads(conv).filter(t => !t.resolved);
  const at = open.findIndex(t => t.id === PR_THREAD_AT);
  el("pv-step").hidden = !open.length;
  el("pv-step-n").textContent = at < 0 ? String(open.length) : `${at + 1} of ${open.length}`;
  const card = threadCard(PR_THREAD_AT);
  if (card && (at >= 0 || PR_CONV_OPEN.has(PR_THREAD_AT))) card.classList.add("at");
}

// Files changed draws the same threads, so only this tab's are looked through.
const threadCard = id => [...document.querySelectorAll("#pv-timeline [data-thread]")].find(c => c.dataset.thread === id);

/* Shows the next open thread, or with a `step` of -1 the one before, round the ends. It counts
   from the last one shown even after that one was resolved. */
function stepThread(step) {
  const number = String(PRVIEW);
  const threads = drawnThreads((PR_CONV.get(number) || {}).data);
  const n = threads.length;
  const from = threads.findIndex(t => t.id === PR_THREAD_AT);
  const start = from < 0 && step < 0 ? n : from;
  const next = threads.map((_, i) => threads[(((start + step * (i + 1)) % n) + n) % n]).find(t => !t.resolved);
  if (next) showThread(number, next.id);
}

/* Unfolds a thread in the Conversation tab, marks it and scrolls to it. */
function showThread(number, id) {
  PR_THREAD_AT = id;
  PR_CONV_OPEN.add(id);
  drawConversation(number);
  const card = threadCard(id);
  if (card) card.scrollIntoView({ block: "start" });
}

/* Shows the thread that holds the comment at `url`, once the conversation is read. */
function openThreadLink(number, url) {
  showPRTab("conversation");
  PR_THREAD_LINK = { number, url, asked: false };
  showLinkedThread(number);
}

/* Shows the thread of the followed link, or waits for a read that may bring it. A reader who
   left the tab meanwhile is not brought back. */
function showLinkedThread(number) {
  const link = PR_THREAD_LINK;
  if (!link || link.number !== number) return;
  const here = String(PRVIEW) === number && PR_TAB === "conversation" && frontView() === "prview";
  const { data, busy } = PR_CONV.get(number) || {};
  const id = link.url.split("#")[1];
  const isLinked = c => String(c.url || "").split("#")[1] === id;
  const thread = drawnThreads(data).find(t => t.comments.some(isLinked));
  if (here && !thread && (busy || !link.asked)) {
    link.asked = true;
    if (!busy) refreshConversation(number, prByNumber(number), true);
    return;
  }
  PR_THREAD_LINK = null;
  if (!here) return;
  if (!thread) {
    toast("The board could not find that thread.", () => openTranscriptLink(link.url), true, "Open on GitHub");
    return;
  }
  const part = convRounds(data.timeline).find(p => p.round && p.round.items.includes(thread));
  if (part) PR_CONV_OPEN.add(part.round.id);
  const comment = thread.comments.find(isLinked);
  if (comment.hidden) TEXT_SHOWN.add(comment.id);
  showThread(number, thread.id);
}

/* Handles `n` and `p` in the Conversation tab. Whether it was one. */
function threadKey(ev) {
  const step = { n: 1, p: -1 }[ev.key];
  if (!step || ev.metaKey || ev.ctrlKey || ev.altKey || isTyping(ev.target) || (ev.target && ev.target.tagName === "SELECT")
    || frontView() !== "prview" || PR_TAB !== "conversation" || !el("askdim").hidden || !el("pairdim").hidden) return false;
  stepThread(step);
  return true;
}
