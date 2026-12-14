"use strict";

// ---------------------------------------------------------------------------
// What a work card's session has done: its stage and its pull requests
// ---------------------------------------------------------------------------
/* Per started card: its stage, its branch and every pull request its sessions opened, from
   `/api/workflow`. */
let WORK_CARDS = {};
// The cards whose finished pull requests are listed rather than counted.
const WORK_UNFOLDED = new Set();

/* Each stage's name and its step on the bar, 0 for one that has no bar. */
const WORK_STAGES = {
  plan: ["Planning", 1],
  build: ["Building", 2],
  review: ["In review", 3],
  merged: ["Merged", 4],
  talk: ["Questions and research", 0],
  saved: ["Not started", 0],
};

/* The card's key in `WORK_STAGES`. A board server older than the page sends no stages. */
function workStage(t) {
  const stage = (WORK_CARDS[t.id] || {}).stage;
  return WORK_STAGES[stage] ? stage : t.session ? "talk" : "saved";
}

function stageBar(t) {
  const stage = workStage(t);
  const [word, at] = WORK_STAGES[stage];
  if (!at) return "";
  const steps = [1, 2, 3, 4].map(i =>
    `<i class="${i < at || stage === "merged" ? "on" : i === at ? "at" : ""}"></i>`).join("");
  const waits = stage === "plan" && (WORK_WAITS[t.id] || {}).plan;
  return `<div class="stg s-${stage}${waits ? " waits" : ""}" title="Plan, build, review, merge">`
    + `<span class="sb" aria-hidden="true">${steps}</span><span>${waits ? "Planning, waits for you" : word}</span></div>`;
}

const isOpenPR = p => p.state === "open" || p.state === "draft";

/* What an open pull request is up to, in a word or two, with its tone. */
function workPRWord(p) {
  if (p.state === "draft") return ["draft", "t-mut"];
  const pr = prByNumber(p.number) || {};
  if (pr.mergeable === "CONFLICTING") return ["conflicts", "t-bad"];
  if (pr.checks === "failed") return ["checks fail", "t-bad"];
  if (pr.checks === "running") return ["checks run", "t-warn"];
  if (pr.review === "CHANGES_REQUESTED") return ["changes asked", "t-warn"];
  if (pr.review === "APPROVED") return ["approved", "t-ok"];
  return ["to review", "t-mut"];
}

/* One pull request's line. `openMention` opens one on the board here, and GitHub has the rest. */
function workPRRow(p) {
  const [word, tone] = isOpenPR(p) ? workPRWord(p) : ["", ""];
  const url = (prByNumber(p.number) || {}).url || `https://github.com/${refBoardRepo()}/pull/${p.number}`;
  return `<a class="wpr" href="${esc(url)}" target="_blank" rel="noopener" data-mention="${p.number}" title="#${p.number} ${esc(p.title)}">`
    + `${refIcon(p.state)}<span class="mono">#${p.number}</span>`
    + `<span class="pt">${esc(p.title.replace(/^\w+(\([^)]*\))?!?: /, ""))}</span>`
    + (word ? `<span class="pw ${tone}">${word}</span>` : "") + "</a>";
}

/* Every pull request of a card: the open ones a line each, the finished ones counted until
   the count is clicked. A single finished one needs no count. */
function workPRList(t) {
  const prs = (WORK_CARDS[t.id] || {}).prs || [];
  if (!prs.length) return "";
  const done = prs.filter(p => !isOpenPR(p));
  const lines = prs.filter(isOpenPR).map(workPRRow);
  if (done.length === 1) lines.push(workPRRow(done[0]));
  else if (done.length) {
    const unfolded = WORK_UNFOLDED.has(t.id);
    const counts = ["merged", "closed"].map(state => [state, done.filter(p => p.state === state).length])
      .filter(([, n]) => n).map(([state, n]) => `<span>${refIcon(state)}${n} ${state}</span>`).join("");
    lines.push(`<button class="wsum" data-todo="workprs" data-id="${esc(t.id)}" aria-expanded="${unfolded}">`
      + `${counts}<span class="car">${unfolded ? "▴" : "▾"}</span></button>`);
    if (unfolded) lines.push(`<div class="wall">${done.map(workPRRow).join("")}</div>`);
  }
  return `<div class="wprs">${lines.join("")}</div>`;
}

function toggleWorkPRs(id) {
  if (!WORK_UNFOLDED.delete(id)) WORK_UNFOLDED.add(id);
  renderWork();
}
