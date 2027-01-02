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

/* The state line for a task card whose worktree's gate failed, or "". A plan waiting for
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
   since only the reader can do it and nothing else has to happen before it. A fix for a broken trunk
   leads, since other pull requests wait for it. */
const NEED_GROUPS = {
  fix: ["Fixes to merge", "merged", "warn"],
  merge: ["Ready to merge", "merged", "ok"],
  question: ["Questions to answer", "question", "warn"],
  plan: ["Plans to approve", "plan", "warn"],
  allow: ["Requests to allow", "terminal", "warn"],
  converge: ["Converge runs to decide", "loop", "warn"],
  error: ["Errors to fix", "alert", "bad"],
};

/* Each kind of ask: its group, the words a task card in the Tasks tab leads with, and those of
   `prStanding` where they differ. */
const NEED_KINDS = {
  question: { group: "question", lead: "Asked you:", word: "Waits for your answer" },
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
  const cv = wf.converge && !wf.converge.moved ? wf.converge : {};
  // The converge artifact's stamp dates only its own stop.
  const since = wf.attention || cv.at || null;
  // A session that is not asking is told to ask again, or to carry on with an answer already
  // given, when the row is clicked. One working after the question closed is acting on the
  // answer, so the row waits for its next stop.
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
  // A task session folded into this card is not one of the pull request's own sessions, so
  // its card is what opens it. The server files a task session under its first pull request only.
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
  const fix = fixOnPR(pr);
  if (fix)
    return { kind: "merge", group: "fix", trunk: trunkRedName(), since: WORK_ATTENTION[fix.id] || null, session: "",
      ask: workFacts(fix).said || "The fix is open and nothing more is left for its session." };
  const shown = wfDisplay(pr.number);
  if (shown && shown.rank === 0 && !isStacked(pr))
    return { kind: "merge", since: null, session: "", ask: "Reviewed and gated on the current head." };
  return null;
}

/* What a task card's session waits on the reader for, or null. */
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

// What is asked and why, its links as plain words.
function needWords(need) {
  return [need.ask && (need.path ? "Edit " : "") + askWords(need), need.reason && esc(need.reason)]
    .filter(Boolean).join(" · ").replace(/<\/?a\b[^>]*>/g, "");
}

/* What still stands between a pull request and its merge, as its steps tell it, else as the server
   does. A review and a gate that passed are all `prNeed` looks at. */
function mergeHolds(pr) {
  return [pr.draft && "Still a draft", ...cardSteps(pr).filter(s => s.tone === "bad" || s.tone === "warn").map(s => s.detail)]
    .filter(Boolean).join(". ") || capitalised(pr.hold || "");
}

// What a run does in each phase its record names. Any other phase is already such a word.
const PHASE_DOING = { review: "reviewing", verify: "checking its findings", fix: "fixing findings",
  verdict: "taking the verdict", gate: "running the gate", CI: "waiting for CI" };

const capitalised = words => words.charAt(0).toUpperCase() + words.slice(1);

/* What a live run is at: its `cycle` and what it is `doing` in it, each "" when its record names none. */
function runProgress(cv, number) {
  const phase = cv && wfPhase(cv), wait = deviceWait(number);
  return { cycle: cv && cv.cycle ? `cycle ${cv.cycle} of ${cv.budget || "?"}` : "",
    doing: wait ? `waiting for ${wait}` : PHASE_DOING[phase] || phase || "" };
}

/* An agent's work in flight on a pull request, as `prStanding` answers. */
function prWorking(pr) {
  const wf = WFLOW[String(pr.number)] || {}, cv = wf.converge && wf.converge.running ? wf.converge : null;
  const { cycle, doing } = runProgress(cv, pr.number);
  const detail = [cycle, doing].filter(Boolean).join(", ");
  const word = wf.converge_session === "running" || (cv && cv.stage === "converge") ? "Converge is working"
    : wf.gate === "running" ? "The gate is running" : "A session is working on it";
  return { tone: "run", word, detail: esc(capitalised(detail)), at: cv && cv.at };
}

// What a need asks, with how many more it holds, as HTML.
const needDetail = need => needWords(need) + (need.more ? ` +${need.more} more` : "");

// A plain workflow label as `[claim, what to do about it]`, the second as HTML.
function labelParts(label) {
  const [claim, ...rest] = label.split(/ — |: /);
  return [capitalised(claim), esc(capitalised(rest.join(", ")))];
}

/* Where an open pull request stands for the reader, as one answer: a short `word`, its `detail` in
   HTML, a step's `tone` and the time it dates from. What waits on the reader comes first, then work
   in flight, then the first problem in the way of merging it. */
function prStanding(pr) {
  const wf = WFLOW[String(pr.number)] || {}, cv = wf.converge || {};
  const need = prNeed(pr), shown = wfDisplay(pr.number), steps = cardSteps(pr);
  const [review, gate, checks, merge] = ["review", "gate", "checks", "merge"].map(key => steps.find(s => s.key === key));
  const own = steps.filter(s => s.key.startsWith("own-") && s.tone !== "ok");
  const says = (tone, word, detail = "", at = null) => ({ tone, word, detail, at });
  if (need && need.kind !== "merge") {
    const { group, lead, word } = NEED_KINDS[need.kind];
    return says(NEED_GROUPS[group][2], word || lead.replace(/[.:]$/, ""), needDetail(need), need.since);
  }
  if (shown && shown.rank === 3 && shown.tone === "idle")
    return says("idle", shown.restarts ? "Converge restart pending" : `Waits for ${trunkRedName()}`, esc(capitalised(shown.label)));
  // A converge session working after its question closed is acting on the answer, as `prNeed` says.
  const answered = cv.stop === "needs-input" && !cv.moved && wf.converge_session === "running";
  if ((shown && shown.rank === 3) || review.tone === "run" || answered) return prWorking(pr);
  if (merge.tone === "bad") {
    const stopped = cv.stop === "base-conflict" && !cv.moved;
    return says("bad", `Conflicts with ${pr.base || "its base"}`,
      `${stopped ? "Converge stopped. " : ""}It needs a rebase first.`, stopped ? cv.at : null);
  }
  if (checks.tone === "bad") {
    const failing = pr.check_list.filter(c => c.state === "failed").map(checkLabel);
    return says("bad", `${failing.length} check${failing.length === 1 ? "" : "s"} failing`, esc(failing.join(", ")));
  }
  if (shown && shown.rank === 2 && !shown.fromGate) {
    return shown.claim ? says(shown.tone, shown.claim, "", cv.at) : says(shown.tone, ...labelParts(shown.label), cv.at);
  }
  if (gate && gate.tone === "bad") return says("bad", "Gate failed", esc(gate.detail));
  if (handGateFailed(wf)) return says("bad", "Gate failed", "Its log says why.");
  if (review.tone === "bad") return says("warn", "Changes requested");
  const turn = [checks, ...own].find(s => s.tone === "bad" || s.tone === "warn");
  if (turn) return says(turn.tone, `${turn.label}: ${turn.word}`, esc(turn.detail));
  if (checks.tone === "run") return says("run", "Checks are running", esc(checks.detail));
  // A run also reads stale over uncommitted edits or an unread tree, where no commit arrived.
  if (review.word === "stale")
    return cv.moved ? says("warn", "Changed since its review", "Converge has to run again.", cv.at)
      : says("warn", "Review may be out of date", esc(capitalised(cv.stale_reason || "")), cv.at);
  if (review.tone === "warn") return says("warn", `${review.label}: ${review.word}`, esc(review.detail));
  if (review.tone === "idle")
    return says("idle", pr.draft ? "Still a draft" : "Not reviewed yet",
      shown ? esc(capitalised(shown.label.replace(" — ", ", "))) : "No converge has run on it.");
  const left = [gate, ...own].find(s => s && s.tone !== "ok" && !s.heldOut);
  if (left) return says(left.tone, `Reviewed, ${left.label.toLowerCase()} ${left.word}`, esc(left.detail), cv.at);
  if (wf.review === "ready" && headsDiffer(pr))
    return says("warn", "Reviewed, not in step with GitHub",
      "The commit Converge reviewed is not the newest one on GitHub. Push it, or pull what is there.", cv.at);
  if (pr.draft) return says("idle", "Reviewed, still a draft", "", cv.at);
  if (merge.tone !== "ok") return says(merge.tone, `Reviewed, ${merge.word}`, esc(merge.detail), cv.at);
  // A board without a Gate step has nothing else that waits for it.
  if (wf.gate === "running") return prWorking(pr);
  if (BOT_STOPS.includes(cv.stop) && !gateProven(wf, pr))
    return says("warn", "Reviewed, but no CI passed", "No check besides the review bot's passed on this commit. Run its CI, or the gate.", cv.at);
  // The server's own reason, such as a review GitHub still requires.
  if (pr.hold) return says("warn", "Reviewed, but held", esc(capitalised(pr.hold)), cv.at);
  return says("ok", "Ready to merge", `Reviewed${gate ? ", and the gate passed" : checks.tone === "ok" ? ", and the checks passed" : ""}`, cv.at);
}

/* The line under a row's title: what it asks, its links as plain words since the row is a button.
   A plan or a terminal's menu always asks the same, so its line is what the session said last,
   unless that is only a plan's `Branch:` header. `work` is the task card whose session asks. */
function needLine(need, work, pr) {
  const { kind, since, more } = need;
  const said = since && (kind === "plan" || kind === "menu") && workFacts({ id: work }).said;
  const words = kind === "merge" ? esc(mergeHolds(pr)) || (need.group === "fix" ? mdInline(need.ask) : "")
    : said && !/^\W*Branch:/.test(said) ? mdInline(said)
    : kind === "plan" ? ""
    : needWords(need);
  return words && `<span class="ask"><span class="q${kind === "merge" && mergeHolds(pr) ? " t-warn" : ""}">${words.replace(/<\/?a\b[^>]*>/g, "")}</span>${
    more ? `<span class="more">+${more} more</span>` : ""}</span>`;
}

/* The view another repo's page opens on for a row of its Needs you: the coordinator that asks,
   the task card's session, or the pull request. */
function otherView(pr, work, need) {
  if (need.coord) return `work=${sessionNames().coordinator}`;
  const card = work && ((STATE && STATE.todos) || []).find(t => t.id === work);
  return card && card.session ? `work=${card.session}` : `pr=${pr.number}`;
}

/* One row of Needs you. All of it is the button that opens the session that asks, or the pull
   request to merge. A coordinator's question opens on its page. A row from another repo opens it on that repo's page. A converge question
   no session asks any more carries `data-reask`, so the click has it asked again, or has the session
   carry on with an answer already given. */
function needRow({ pr, todo, need, repo }) {
  const work = todo ? todo.id : need.todo;
  const reask = need.reask ? ` data-reask="${pr.number}"` : "";
  const opens = (repo ? `data-other-repo="${esc(repo)}" data-other-view="${esc(otherView(pr, work, need))}"`
    : need.coord ? `data-need-coord="${esc(need.coord)}"`
    : work ? `data-todo="opensession" data-id="${esc(work)}"`
    : `data-need-pr="${pr.number}" data-need-session="${esc(need.session)}"`) + reask;
  // Only a plain word is capitalised, so a name like `iOS` keeps its own spelling.
  const title = pr ? `${esc(bareTitle(pr.title).replace(/^[a-z]+(?=[\s-])/, w => w[0].toUpperCase() + w.slice(1)))} <span class="num">#${pr.number}</span>` : todo ? esc(cardName(todo)) : "Coordinator";
  const hint = [need.kind === "merge" ? mergeHolds(pr) || need.ask : need.ask, need.reason].filter(Boolean).join("\n");
  if (need.group === "fix" && !repo) {
    return `<div class="nyrow fix"><button class="tx" data-need-pr="${pr.number}" data-need-session="" title="${esc(hint)}"><span class="nm">${title}</span>${needLine(need, work, pr)}</button>`
      + (need.since ? `<span class="age" title="How long it has waited for you">${ageSpan(need.since, "", true)}</span>` : "") + `${fixButton(pr)}</div>`;
  }
  return `<button class="nyrow" ${opens} title="${esc(hint)}"><span class="tx"><span class="nm">${title}</span>${needLine(need, work, pr)}</span>`
    + (need.since ? `<span class="age" title="How long it has waited for you">${ageSpan(need.since, "", true)}</span>` : "")
    + `<span class="chev" aria-hidden="true">›</span></button>`;
}

// When a busy session in the worktree refused `askAgain`, by its `api` and `pr`.
const ASK_AGAIN_ARMED = new Map();

/* Has pull request `pr`'s converge session ask its run's question again, or carry on with an
   answer already given, through the board whose API is at `api`. A second press within
   `VIEW_SWITCH_FORCE_MS` of a refusal forces it. Returns false when that press is needed, so
   the row to press again stays in view. */
async function askAgain(api, pr) {
  if (FIXTURE) return true;
  const key = `${api} ${pr}`;
  const force = performance.now() - (ASK_AGAIN_ARMED.get(key) ?? -Infinity) < VIEW_SWITCH_FORCE_MS;
  ASK_AGAIN_ARMED.delete(key);
  try {
    const res = await fetch(`${api}pr/ask-again`, {
      method: "POST",
      headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ pr, force }),
    });
    const body = await res.json().catch(() => ({}));
    if (res.ok && body.ok) return true;
    if (body.retry) ASK_AGAIN_ARMED.set(key, performance.now());
    toast(body.error || `the question could not be asked again (${res.status})`, null, true);
    return !body.retry;
  } catch (err) {
    toast(`the question could not be asked again: ${err}`, null, true);
    return true;
  }
}

const needGroup = need => need.group || NEED_KINDS[need.kind].group;

/* What of `pulls` and the task cards `todos` waits on the reader, then the coordinator's own
   questions `asks`: `{ pr }` or `{ todo }`, each with its `need`. A question about no pull request
   has neither. */
function needItems(pulls, todos, asks) {
  return [
    ...pulls.map(pr => ({ pr, need: prNeed(pr) })).filter(i => i.need),
    ...todos.map(todo => ({ todo, need: workNeed(todo) })).filter(i => i.need),
    ...asks,
  ];
}

/* The Needs you column: every open pull request, task card and coordinator's question waiting on
   the reader, in a group per kind of ask with the longest waiting first. An ask with no clock goes
   last. `items` come from `needItems`. */
function needsColumn(items) {
  if (!items.length) {
    return `<div class="empty"><b>Nothing needs you.</b><br>A question, a permission prompt,
      a plan to approve, an error the board cannot retry, or a pull request ready to land shows up here.</div>`;
  }
  const sorted = items.slice().sort((a, b) => (a.need.since || Infinity) - (b.need.since || Infinity) || 0);
  return Object.entries(NEED_GROUPS).map(([group, [name, glyph, tone]]) => {
    let heading = name;
    const rows = sorted.filter(i => needGroup(i.need) === group), trunks = new Set(rows.map(i => i.need.trunk));
    if (group === "fix" && trunks.size === 1) heading = `Fixes for ${esc([...trunks][0])} to merge`;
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
