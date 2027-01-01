// A background workflow in the agent view: one card between the turns, right after the turn that
// started it. A converge run also shows its cycles and findings, which the driver reads for it.
// The newest converge run's card is pinned below the conversation, and a line marks where each earlier run started.

// How a converge run that ended says so, as `[headline, tone]`.
const FLOW_OUTCOMES = {
  ready: ["Ready to merge", "done"],
  "needs-input": ["Waiting for your decision", "ask"],
  "needs-approval": ["Waiting for your approval", "ask"],
  "decision-unapplied": ["A decision was not applied", "ask"],
  "gate-failed": ["The gate did not finish", "bad"],
  "gate-blocked": ["The gate could not run", "bad"],
  "base-broken": ["The base branch fails its own gate", "bad"],
  "base-conflict": ["The branch conflicts with its base", "bad"],
  "fix-failed": ["A fix did not finish", "bad"],
  "verdict-failed": ["The verdict did not finish", "bad"],
  "not-converging": ["The same problems came back after a fix", "bad"],
  "bot-held": ["The review bot holds its approval", "bad"],
  "bot-pending": ["Review items or replies need attention", "bad"],
  "bot-silent": ["The review bot did not answer", "bad"],
};
const FLOW_FINDING_WORD = { ask: "needs you", put: "put to you", fixing: "being fixed", checking: "being checked", open: "to fix", fixed: "fixed", settled: "settled by you", later: "left for later", rejected: "rejected" };
// Findings in the order the reader needs them.
const FLOW_FINDING_ORDER = Object.keys(FLOW_FINDING_WORD);
const FLOW_WAIT_WORD = { Review: "up next", Verify: "if something is found", Fix: "if something is found", Verdict: "once a review is clean", Gate: "after the verdict" };
// A run of more phases than this lists them in rows, since a strip of them would be unreadable.
const FLOW_STRIP_MAX = 6;
// The fold that lists the earlier converge runs under the pinned card.
const FLOW_HISTORY = "flow:history";

// Carry on sends the agent a closing instruction along with the reader's request.
const FLOW_RESUME_TEXT = "Resume the stopped Converge after checking for conflicts.";
const FLOW_RESUME = FLOW_RESUME_TEXT + " End your turn with this exact line:\nPULLMAN_CONVERGE {}";
const flowPrompt = text => (text === FLOW_RESUME ? FLOW_RESUME_TEXT : text);
// Claude resumes its own workflow run, so its request names the run and needs no closing instruction.
const flowResumeRun = run => `Resume the workflow run \`${run}\` from where it stopped, with the same script and arguments.`;
const flowIsResume = text => text === FLOW_RESUME || text === flowResumeRun(String(text).split("`")[1]);

/* The hosted workflow starts from the last line of the agent's reply (converge.closing_line).
   Once the host accepts or refuses the handoff, keep only the words above it in the conversation. */
function flowHandoff(t) {
  const said = t.items.findLast(it => it.t === "msg");
  if (!said || said.handoff || !said.text.includes("PULLMAN_CONVERGE ")) return;
  const whole = said.text.trimEnd();
  const lines = whole.replace(/`+$/, "").trimEnd().split("\n");
  const marker = lines.pop().trim();
  if (!/^`*PULLMAN_CONVERGE +\{.*\}`*$/.test(marker)) return;
  const above = lines.join("\n").trimEnd();
  // A fence closed after the marker was opened above it, unless the marker's own line opens it.
  const fenced = whole.endsWith("```") && !marker.startsWith("```");
  // Further notices about the run must not strip an example above the closing line.
  said.handoff = true;
  said.text = fenced ? above.replace(/(^|\n)[ \t]*```.*$/, "").trimEnd() : above;
}

// ---------------------------------------------------------------------------
// The run
// ---------------------------------------------------------------------------
/* Takes a `workflow` event into `m.runs`, in the order the runs started. A resumed run keeps its
   id, so its card moves below the turn that resumed it. */
function flowFold(m, ev, t) {
  const i = m.runs.findIndex(r => r.run === ev.run);
  const before = i >= 0 ? m.runs[i] : null;
  const run = Object.assign({}, ev, { after: t ? t.id : null, doing: before && before.item === ev.item ? before.doing : "" });
  // The last command belongs to the step it ran in.
  const on = r => { const s = flowStep(r); return s ? `${s.cycle}:${s.phase}` : ""; };
  if (before && on(before) !== on(run)) run.doing = "";
  if (before && before.item === ev.item) m.runs[i] = run;
  else {
    // A hosted run follows the completed turn. Claude starts its workflow with a tool.
    if (ev.name === "converge" && ev.turn != null && t.status === "completed"
        && !t.items.some(it => it.t === "tool" && it.id === ev.item)) flowHandoff(t);
    if (before) m.runs.splice(i, 1);
    m.runs.push(run);
  }
}

/* Ends the runs of a process that is gone, which logs no end for them. */
function flowsLost(m, at) {
  m.runs = m.runs.map(r => (r.status !== "running" ? r : Object.assign({}, r, { status: "lost", ended: at,
    steps: r.steps.map(s => (s.state === "running" ? Object.assign({}, s, { state: "stopped" }) : s)),
    findings: r.findings && r.findings.map(f => (f.state === "fixing" || f.state === "checking" ? Object.assign({}, f, { state: "open" }) : f)) })));
}

/* The step a run is on: the running one, else the last. */
function flowStep(r) {
  return [...r.steps].reverse().find(s => s.state === "running") || r.steps[r.steps.length - 1] || null;
}
const flowIsConverge = r => Array.isArray(r.findings);
const flowCycle = r => Math.max(1, ...r.steps.map(s => s.cycle));
const flowFindings = (r, ...states) => (r.findings || []).filter(f => states.includes(f.state));
const flowName = r => agentCap(String(r.name || "workflow").replace(/[-_]+/g, " "));
/* Whether a later run of the same workflow took over from `r`. */
const flowReplaced = (r, m) => m.runs.slice(m.runs.indexOf(r) + 1).some(x => x.name === r.name);
/* Whether turn `t` took a Later prompt the reader last saved, edited, put back or sent before `since`. */
function flowOldLater(t, since) {
  const row = upnextFrom(t);
  return !!row && (row.touched_at || row.created_at) < since;
}
/* Whether the reader replied to run `r`, and no question asked since is still open. Replies count from
   Pullman's report of the run, or from the run's end when there is none.
   Another session's message, a task's or Pullman's own is no reply. Neither is a message written
   before that point that the agent took later, nor a Later prompt the reader last touched before it. */
function flowReplied(r, m) {
  if (r.status !== "completed") return false;
  const reports = m.turns.flatMap(t => [t.prompt, ...t.items]).filter(i => i && i.report);
  const since = Math.max(r.ended, ...reports.map(i => i.at));
  const asked = m.order.map(id => m.reqs[id]).filter(q => q.kind === "question" && q.at >= since);
  return asked.every(q => q.decision !== undefined)
    && (asked.some(q => q.decision === "accept" || q.decision === "accept_session")
      || m.turns.some(t => agentMine(t).some(i => (i.wrote ?? i.at) >= since && !(i === t.prompt && flowOldLater(t, since)))));
}
/* The state finding `f` shows. What a run asked needs the reader only until they reply or a later run takes over. */
const flowFindingState = (r, m, f) => (f.state === "ask" && (flowReplaced(r, m) || flowReplied(r, m)) ? "put" : f.state);
/* The newest run still going, or undefined. */
const flowLive = m => [...m.runs].reverse().find(r => r.status === "running");
/* Whether the view pins run `r`. A converge run's first event names no phases yet, and it is pinned too. */
const flowPins = r => flowIsConverge(r) || (r.name === "converge" && !r.phases.length);
/* The converge run pinned below the conversation: the newest one still going, else the newest, or undefined. */
const flowPinned = m => m.runs.findLast(r => flowPins(r) && r.status === "running") || m.runs.findLast(flowPins);
/* How far a run got in cycles, or "" for a run that counts none. */
function flowCount(r) {
  if (!flowIsConverge(r) || !r.steps.length) return "";
  const cycle = flowCycle(r);
  return r.status === "running" ? `cycle ${cycle} of ${Math.max(cycle, r.budget)}` : agentCount(cycle, "1 cycle", "# cycles");
}
/* How long a run took, counting on while it goes. */
const flowTook = r => (r.status === "running" ? ageSpan(r.started - r.earlier, "", true) : esc(fmtShort(r.ended - r.started + r.earlier)));

/* How a run is going, as `[headline, tone]`. The tones are `run`, `done`, `ask`, `bad` and `stopped`. */
function flowHead(r, m) {
  if (r.status === "lost") return ["Stopped when the session ended", "stopped"];
  if (r.status === "stopped") return [r.outcome === "user" ? "Stopped by you" : "Stopped", "stopped"];
  if (r.status === "failed") return ["Failed", "bad"];
  if (r.status === "completed") {
    const [words, tone] = (flowIsConverge(r) && FLOW_OUTCOMES[r.outcome]) || ["Finished", "done"];
    if (tone === "ask" && flowReplaced(r, m)) return ["Stopped for your decision", "stopped"];
    return tone === "ask" && flowReplied(r, m) ? ["Stopped, you replied", "stopped"] : [words, tone];
  }
  const s = flowStep(r);
  if (!s) return ["Starting", "run"];
  if (!flowIsConverge(r)) return [s.phase || "Running", "run"];
  const checking = flowFindings(r, "checking").length, fixing = flowFindings(r, "fixing").length;
  return [{
    Review: r.bot ? "Waiting for the review bot" : s.cycle > 2 ? "Reading for critical problems"
      : s.agents > 1 ? `${s.agents === 2 ? "Two" : s.agents} reviewers are reading the change` : "Reading the change",
    Verify: checking ? `Checking ${agentCount(checking, "1 finding", "# findings")}` : "Checking what was found",
    Fix: fixing ? `Fixing ${agentCount(fixing, "1 finding", "# findings")}`
      : r.steps.some(x => x.cycle === s.cycle && x.phase === "Gate") ? "Fixing what the gate found" : r.bot ? "Replying to the review" : "Fixing",
    Verdict: "Taking the verdict",
    Gate: "Running the gate",
  }[s.phase] || s.phase, "run"];
}

/* Every phase of cycle `c`, as `{phase, s, words, hold}` with `s` one of done, run, stop, bad, wait and skip. */
function flowPhases(r, c) {
  const mine = r.steps.filter(s => s.cycle === c), converge = flowIsConverge(r);
  const cur = c === flowCycle(r) ? flowStep(r) : null, live = r.status === "running" && !!cur;
  const at = p => r.phases.indexOf(p);
  const last = Math.max(-1, ...mine.map(s => at(s.phase)));
  return r.phases.map(phase => {
    const s = mine.find(x => x.phase === phase);
    if (s) {
      const kind = { done: "done", running: "run", stopped: "stop", failed: "bad" }[s.state];
      const words = kind === "done" ? s.result || (converge ? "done" : agentCount(s.agents, "1 agent", "# agents"))
        : kind === "run" ? s.models.join(" + ") : kind === "stop" ? "stopped" : "failed";
      return { phase, s: kind, words, hold: s.hold, step: s };
    }
    const waits = live ? at(phase) > at(cur.phase) : !mine.length && r.status === "running";
    if (waits) return { phase, s: "wait", words: (converge && FLOW_WAIT_WORD[phase]) || "not started" };
    // A cycle that ended early never got to its last phases. One it passed over had nothing to do.
    return { phase, s: "skip", words: at(phase) > last ? "not reached" : "not needed" };
  });
}

// ---------------------------------------------------------------------------
// The card
// ---------------------------------------------------------------------------
const flowMark = (c, word) => `<span class="flowq ${c}" role="img" aria-label="${word}">${c === "ask" ? "?" : "!"}</span>`;
const flowRing = (c, word) => `<span class="flowring ${c}" role="img" aria-label="${word}"></span>`;
function flowPhaseGlyph(p) {
  if (p.s === "done") return p.hold ? flowMark("hold", "needs a fix") : checkGlyph("passed");
  if (p.s === "run") return checkGlyph("running");
  if (p.s === "wait") return flowRing("", "waiting");
  return p.s === "skip" ? flowRing("skip", p.words) : checkGlyph("failed");
}
const flowHeadGlyph = tone => ({ run: checkGlyph("running"), done: checkGlyph("passed"), ask: flowMark("ask", "needs you"),
  bad: checkGlyph("failed"), stopped: checkGlyph("skipped") })[tone];
const flowFindingGlyph = state => ({ fixed: checkGlyph("passed"), settled: checkGlyph("passed"), fixing: checkGlyph("running"),
  checking: checkGlyph("running"), ask: flowMark("ask", "needs you"), put: flowRing("", "put to you"), open: flowRing("bad", "to fix"), later: flowRing("", "left for later"),
  rejected: checkGlyph("skipped") })[state] || "";

/* A row that folds what is under it. `agentAct` opens and closes it by `key`. */
function flowFoldRow(key, words, meta = "") {
  const open = agentOpen(key, false);
  return `<button class="flowfold" data-agact="fold" data-key="${esc(key)}" data-open="${open ? 1 : 0}" aria-expanded="${open}">`
    + `${words}${meta ? `<span class="m">${meta}</span>` : ""}<span class="chev">›</span></button>`;
}

function flowTally(r, m) {
  const states = (r.findings || []).map(f => flowFindingState(r, m, f));
  const said = [["ask", "needs you", "need you"], ["put", "put to you"], ["fixing", "being fixed"], ["checking", "being checked"], ["open", r.status === "running" ? "to fix" : "still open"],
    ["fixed", "fixed"], ["settled", "settled by you"], ["later", "left for later"], ["rejected", "rejected"]];
  return said.map(([state, one, many]) => [states.filter(s => s === state).length, one, many || one])
    .filter(x => x[0]).map(([n, one, many]) => `${n} ${n === 1 ? one : many}`).join(" · ");
}

/* One finding. Opened, it says why it matters, what became of it and who found it. */
function flowFindingHTML(r, m, f) {
  const state = flowFindingState(r, m, f);
  const key = `${r.run}:f${f.id}`, open = agentOpen(key, false);
  const pr = viewPull(PRVIEW);
  const name = String(f.file || "").split("/").pop();
  const place = name ? `${name}${f.line ? `:${f.line}` : ""}` : "";
  const side = f.state === "fixed" && f.commit ? pvSha(f.commit, pr)
    : esc(f.state === "open" && r.status !== "running" ? "still open" : FLOW_FINDING_WORD[state] || state);
  const label = { rejected: "Why it was rejected", later: "Why it waits", ask: "The question", settled: "The question" }[f.state] || "The check";
  const ruled = f.ruled || (f.state === "later" ? "It does not hold the branch, so it is left as a follow-up." : "");
  const body = open ? `<div class="flowfb">${f.why ? `<p>${agentInline(f.why)}</p>` : ""}`
    + `${ruled ? `<p><b>${label}:</b> ${agentInline(ruled)}</p>` : ""}`
    + `<div class="flowfa">${pr && f.file ? `<button class="rbtn tiny" data-agact="flowfile" data-path="${esc(f.file)}">Show in Files changed</button>` : ""}`
    + `<span>Found by ${esc((f.by || []).join(" and "))} in cycle ${f.cycle}</span></div></div>` : "";
  return `<div class="flowf ${esc(state)}${open ? " open" : ""}"><div class="flowfh">`
    + `<button data-agact="fold" data-key="${esc(key)}" data-open="${open ? 1 : 0}" aria-expanded="${open}">${flowFindingGlyph(state)}`
    + `<span class="t">${mdInline(f.title, false)}</span><span class="w">${esc(place)}</span></button><span class="s">${side}</span></div>${body}</div>`;
}

/* Why a step did not pass, or "". Logs written before steps carried `why` have none. */
function flowWhyHTML(step) {
  const why = (step && step.why) || [];
  return why.length ? `<div class="flowwhy am">${why.map(w => linkPaths(mdBlocks(w))).join("")}</div>` : "";
}

/* A finished step as one line under its cycle, with why it did not pass below it. */
function flowStepHTML(p) {
  const s = p.step, took = s.seconds != null ? fmtShort(s.seconds) : "";
  return `<div class="flowst">${flowPhaseGlyph(p)}<b>${esc(p.phase)}</b><span class="r">${esc(p.words)}</span>`
    + `<span class="m">${esc([s.models.join(" + "), took].filter(Boolean).join(" · "))}</span></div>${flowWhyHTML(s)}`;
}

/* What a finished cycle came to, in a few words. */
function flowCycleWords(r, c) {
  const step = phase => r.steps.find(s => s.cycle === c && s.phase === phase && s.state === "done");
  const fix = step("Fix"), gate = step("Gate"), verdict = step("Verdict");
  return [verdict && !verdict.hold && "verdict ready", gate && `gate ${gate.result.toLowerCase()}`, fix && fix.result.toLowerCase()]
    .filter(Boolean).join(", ") || "nothing to fix";
}

function flowCycleHTML(r, c) {
  const key = `${r.run}:c${c}`, steps = r.steps.filter(s => s.cycle === c);
  const took = steps.every(s => s.seconds != null) ? fmtShort(steps.reduce((n, s) => n + s.seconds, 0)) : "";
  return flowFoldRow(key, `<b>Cycle ${c}</b><span class="r">${esc(flowCycleWords(r, c))}</span>`, took)
    + (agentOpen(key, false) ? `<div class="flowsts">${flowPhases(r, c).filter(p => p.step).map(flowStepHTML).join("")}</div>` : "");
}

// What stopping the run now costs.
const flowStopCost = r => (r.final_stop ? "Stopping now ends this run for good" : "The step in progress is lost");

/* The button that stops the run, asking once, or resumes one that stopped. */
function flowButtons(r, v) {
  if (r.status === "running") {
    if (!agentHostTakes(v, "stop_workflow")) return "";
    const id = `data-item="${esc(r.item)}"`;
    return v.stopping === r.item
      ? `<span class="flowsure">${flowStopCost(r)}.</span><button class="rbtn tiny stop" data-agact="flowstop" data-sure="1" ${id}>Stop it</button>`
        + `<button class="rbtn tiny" data-agact="flowkeep">Keep going</button>`
      : `<button class="rbtn tiny stop" data-agact="flowstop" ${id}>Stop</button>`;
  }
  // The board refuses to resume an interrupted run, since that could repeat finished work.
  const again = r.status === "stopped" || r.status === "lost" || (r.status === "failed" && v.agent !== "claude");
  return again && r.outcome !== "interrupted" && !flowReplaced(r, v.m)
    ? `<button class="rbtn tiny" data-agact="flowagain" data-run="${esc(r.run)}" title="Resume this run where it stopped">Carry on</button>` : "";
}

/* A run's head: how it is going, how far it got and how long it took. `mid` follows the
   headline and `acts` ends the line. */
function flowHeadHTML(r, m, mid, acts) {
  const [head, tone] = flowHead(r, m), count = flowCount(r);
  return `<div class="flowh">${flowHeadGlyph(tone)}<b>${esc(flowName(r))}</b><span class="flowhd">${esc(head)}</span>${mid}<span class="sp"></span>`
    + `${count ? `<span class="flowm">${count}</span>` : ""}<span class="flowm">${flowTook(r)}</span>${acts}</div>`;
}

/* What a run's card holds under its head: the steps of the cycle in hand, the command
   running now, then the findings and the earlier cycles as folded rows. */
function flowBodyHTML(r, v) {
  const converge = flowIsConverge(r), live = r.status === "running";
  const cycle = flowCycle(r), step = flowStep(r), settled = flowHead(r, v.m)[1] === "done";
  const strip = !settled && r.phases.length && r.phases.length <= FLOW_STRIP_MAX
    ? `<div class="flowstrip">${flowPhases(r, cycle).map(p => `<div class="flowp ${p.s}">${flowPhaseGlyph(p)}<span><b>${esc(p.phase)}</b><i title="${esc(p.words)}">${esc(p.words)}</i></span></div>`).join("")}</div>` : "";
  const why = strip ? r.steps.filter(s => s.cycle === cycle).map(flowWhyHTML).join("") : "";
  const who = live && step && step.models.length ? step.models.join(" and ") : "";
  const now = who ? `<div class="flownow"><span class="who">${esc(who)}</span><code>${esc(agentBareCommand(r.doing) || "starting")}</code></div>` : "";
  const rows = [];
  if (converge && r.findings.length) {
    const key = `${r.run}:finds`;
    rows.push(flowFoldRow(key, `<b>${agentCount(r.findings.length, "1 finding", "# findings")}</b><span class="r">${flowTally(r, v.m)}</span>`));
    if (agentOpen(key, false)) {
      const sorted = [...r.findings].sort((a, b) => FLOW_FINDING_ORDER.indexOf(a.state) - FLOW_FINDING_ORDER.indexOf(b.state));
      rows.push(`<div class="flowfs">${sorted.map(f => flowFindingHTML(r, v.m, f)).join("")}</div>`);
    }
  }
  // The strip shows the cycle in hand, so the list holds it only once the strip is gone.
  const past = converge ? [...new Set(r.steps.map(s => s.cycle))].filter(c => settled || c < cycle) : [];
  if (past.length) {
    const key = `${r.run}:past`, open = agentOpen(key, false);
    const name = past.length === 1 ? `Cycle ${past[0]}` : settled ? `All ${past.length} cycles` : `Cycles ${past[0]} to ${past[past.length - 1]}`;
    rows.push(flowFoldRow(key, `<b>${name}</b><span class="r">${past.length === 1 ? esc(flowCycleWords(r, past[0])) : "what each one found and did"}</span>`));
    if (open) {
      rows.push(`<div class="flowcs">${past.length === 1
        ? `<div class="flowsts">${flowPhases(r, past[0]).filter(p => p.step).map(flowStepHTML).join("")}</div>`
        : past.map(c => flowCycleHTML(r, c)).join("")}</div>`);
    }
  }
  if (!converge && r.steps.length && !strip) {
    const key = `${r.run}:steps`;
    rows.push(flowFoldRow(key, `<b>${agentCount(r.steps.length, "1 phase", "# phases")}</b><span class="r">${agentCount(r.steps.reduce((n, s) => n + s.agents, 0), "1 agent", "# agents")}</span>`));
    if (agentOpen(key, false)) rows.push(`<div class="flowsts">${flowPhases(r, 1).filter(p => p.step).map(flowStepHTML).join("")}</div>`);
  }
  return `${strip}${why}${now}${rows.length ? `<div class="flowrows">${rows.join("")}</div>` : ""}`;
}

/* The card of one run. */
function flowCardHTML(r, v) {
  return `<div class="flowcard ${flowHead(r, v.m)[1]}">${flowHeadHTML(r, v.m, "", flowButtons(r, v))}${flowBodyHTML(r, v)}</div>`;
}

/* An earlier converge run as one row. Opened, it shows what the run's card held, and the
   buttons of a run that still goes or can carry on. */
function flowPastHTML(r, v) {
  const key = `${r.run}:run`, [head, tone] = flowHead(r, v.m), tally = flowTally(r, v.m), acts = flowButtons(r, v);
  const t = v.m.turns.find(x => x.id === r.after);
  const when = `${t ? `Turn ${t.n} · ` : ""}${fmtClock(r.started)}`;
  return flowFoldRow(key, `${flowHeadGlyph(tone)}<b>${esc(when)}</b><span class="r">${esc(head)}${tally ? ` · ${tally}` : ""}</span>`,
    [flowCount(r), flowTook(r)].filter(Boolean).join(" · "))
    + (agentOpen(key, false) ? `<div class="flowold">${acts ? `<div class="flowacts">${acts}</div>` : ""}${flowBodyHTML(r, v)}</div>` : "");
}

/* The pinned card: the converge run `flowPinned` picks, with the other converge runs behind
   History. It starts folded to one line, with the steps and the findings on its head. "" for
   a session without a converge run. */
function flowPinHTML(v) {
  const r = flowPinned(v.m);
  if (!r) return "";
  const key = `${r.run}:pin`, open = agentOpen(key, false), tally = flowTally(r, v.m);
  const past = v.m.runs.filter(x => x !== r && flowPins(x)).reverse();
  const listed = past.length > 0 && agentOpen(FLOW_HISTORY, false);
  const fold = (k, on, more, words) => `<button ${more} data-agact="fold" data-key="${esc(k)}" data-open="${on ? 1 : 0}" aria-expanded="${on}">${words}</button>`;
  const marks = `<span class="flowmarks">${flowPhases(r, flowCycle(r)).map(p =>
    `<span class="${p.s}" title="${esc(p.words)}">${flowPhaseGlyph(p)}${esc(p.phase)}</span>`).join("")}</span>`;
  const mid = open ? "" : `${marks}${tally ? `<span class="flowtally">${tally}</span>` : ""}`;
  const acts = (past.length ? fold(FLOW_HISTORY, listed, `class="rbtn tiny${listed ? " on" : ""}" title="The earlier converge runs of this session"`, `History <i>${past.length}</i>`) : "")
    + flowButtons(r, v) + fold(key, open, `class="flowchev" aria-label="${open ? "Fold the card to one line" : "Show the whole card"}"`, `<span class="chev">›</span>`);
  return `<div class="agcol"><div class="flowcard ${flowHead(r, v.m)[1]}">${flowHeadHTML(r, v.m, mid, acts)}${open ? flowBodyHTML(r, v) : ""}`
    + `${listed ? `<div class="flowrows flowhist"><div class="flowhh">Earlier runs</div>${past.map(x => flowPastHTML(x, v)).join("")}</div>` : ""}</div></div>`;
}

/* The line an earlier converge run leaves in the conversation where it started. It opens the
   run under History. */
function flowMarkHTML(r, v) {
  const [head, tone] = flowHead(r, v.m), live = r.status === "running";
  return `<button class="flowmark" data-agact="flowpast" data-run="${esc(r.run)}">${flowHeadGlyph(tone)}<b>${esc(flowName(r))}</b><span>${[esc(head), live ? "" : flowCount(r), live ? "" : flowTook(r)].filter(Boolean).join(" · ")}</span>`
    + `<span class="to">show below</span></button>`;
}

/* What the runs turn `t` started leave under it: nothing for the pinned run, a line for an earlier converge run, else the card. */
const flowsAfter = (t, v) => v.m.runs.filter(r => r.after === t.id && r !== flowPinned(v.m)).map(r => (flowPins(r) ? flowMarkHTML(r, v) : flowCardHTML(r, v))).join("");

/* What the session's status line says while a run goes on and no turn does, or "". The
   pinned card sits right over the message box and already says how its run is going. */
function flowNote(m, spec) {
  const r = m.state === "idle" ? flowLive(m) : null;
  if (!r) return "";
  const word = flowIsConverge(r) ? "converging" : `running ${String(r.name || "a workflow")}`;
  return `<span class="chip accent">${esc(word)}</span><span>${flowPins(r) ? "" : `${esc(flowHead(r, m)[0])}. `}A message reaches ${esc(spec.name)} now and leaves the run going.</span>`;
}

/* Runs one of the card's actions, and returns whether `act` is one. */
function flowAct(act, data, v) {
  if (act === "flowstop") {
    if (data.sure) agentCommand({ command: "stop_workflow", item: data.item });
    v.stopping = data.sure ? null : data.item;
  } else if (act === "flowkeep") v.stopping = null;
  else if (act === "flowagain") {
    agentSubmit(v.agent !== "claude" ? FLOW_RESUME : flowResumeRun(data.run));
    return true;
  } else if (act === "flowpast") {
    for (const key of [FLOW_HISTORY, `${data.run}:run`]) {
      v.open.delete(`-${key}`);
      v.open.add(key);
    }
    agentRender(true);
    const row = [...el("agv-flow").querySelectorAll(".flowfold")].find(b => b.dataset.key === `${data.run}:run`);
    if (row) row.scrollIntoView({ block: "start" });
    return true;
  } else if (act === "flowfile") {
    showPRTab("files");
    scrollToFile(data.path);
    return true;
  } else return false;
  agentRender(true);
  return true;
}
