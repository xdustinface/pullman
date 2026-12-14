"use strict";

/* --- a pull request's checks ---------------------------------------------
   One tick per check, with the list folded behind it. A card and the PR view
   draw the same strip, and each opens on its own. */

// The order the list reads in: what needs someone first, passes last.
const CHECK_ORDER = ["failed", "running", "pending", "queued", "passed", "skipped"];
const CHECK_WORD = {
  failed: "failing", running: "in progress", pending: "pending",
  queued: "queued", passed: "passed", skipped: "skipped",
};
// Workflow runs started again from here, by run id, until the board shows them going.
const RERUN_PENDING = new Map();
// The strips that are open, keyed by `checksKey`.
const CHECKS_OPEN = new Set();
// The open strips whose passed and skipped checks are unfolded too.
const CHECKS_ALL = new Set();

// A card's strip and the PR view's strip open separately.
const checksKey = (number, view) => `${view ? "pv:" : ""}${number}`;
const checkLabel = c => (c.workflow ? `${c.workflow} / ${c.name}` : c.name);
const checkDone = c => c.state === "failed" || c.state === "passed" || c.state === "skipped";

function sortedChecks(list) {
  return list.slice().sort((a, b) =>
    CHECK_ORDER.indexOf(a.state) - CHECK_ORDER.indexOf(b.state)
    || checkLabel(a).localeCompare(checkLabel(b)));
}

function checkCounts(list) {
  const counts = Object.fromEntries(CHECK_ORDER.map(s => [s, 0]));
  for (const c of list) if (c.state in counts) counts[c.state] += 1;
  return counts;
}

// "2 failing, 1 in progress, 11 passed", as GitHub words it.
function checkSummary(list) {
  const counts = checkCounts(list);
  return CHECK_ORDER.filter(s => counts[s]).map(s => `${counts[s]} ${CHECK_WORD[s]}`).join(", ");
}

// SVG, so every state draws the same on every platform.
function checkGlyph(state) {
  const tone = `var(--${{ failed: "bad", running: "warn", pending: "warn", passed: "ok" }[state] || "idle"})`;
  const shapes = {
    passed: `<circle cx="8" cy="8" r="7" fill="${tone}"/><path d="M4.8 8.3l2.1 2.1 4.3-4.6" stroke="var(--surf)" stroke-width="1.8" fill="none" stroke-linecap="round" stroke-linejoin="round"/>`,
    failed: `<circle cx="8" cy="8" r="7" fill="${tone}"/><path d="M5.5 5.5l5 5M10.5 5.5l-5 5" stroke="var(--surf)" stroke-width="1.8" stroke-linecap="round"/>`,
    running: `<circle cx="8" cy="8" r="6" fill="none" stroke="${tone}" stroke-opacity=".3" stroke-width="2.4"/><path class="ckspin" d="M8 2a6 6 0 0 1 6 6" stroke="${tone}" stroke-width="2.4" fill="none" stroke-linecap="round"/>`,
    pending: `<circle cx="8" cy="8" r="6" fill="none" stroke="${tone}" stroke-width="2" stroke-dasharray="2.5 2.2"/>`,
    queued: `<circle cx="8" cy="8" r="4" fill="${tone}"/>`,
    background: `<circle cx="8" cy="8" r="4" fill="${tone}"/>`,
    skipped: `<circle cx="8" cy="8" r="6.2" fill="none" stroke="${tone}" stroke-width="1.6"/><path d="M4.5 11.5l7-7" stroke="${tone}" stroke-width="1.6"/>`,
  };
  return `<svg class="ckglyph" viewBox="0 0 16 16" aria-label="${CHECK_WORD[state] || state}">${shapes[state] || ""}</svg>`;
}

function checkWhen(c) {
  const took = c.started != null && c.completed != null ? fmtAge(c.completed - c.started) : "";
  if (c.state === "running") return c.started != null ? `running ${ageSpan(c.started)}` : "running";
  if (c.state === "failed") return took ? `failed after ${took}` : "failed";
  if (c.state === "passed") return took ? `passed in ${took}` : "passed";
  if (c.state === "pending") return "waiting to be reported";
  return CHECK_WORD[c.state] || esc(c.state);
}

// The overview: a tick per check, problems first, and how many have finished.
function checksStrip(list, key) {
  if (!list.length) return "";
  const counts = checkCounts(list);
  const done = `${list.filter(checkDone).length}/${list.length}`;
  const label = counts.failed ? `<span class="t-bad">${counts.failed} failing</span> · ${done}` : done;
  return `<button class="ckstrip" data-checks="${esc(key)}" aria-expanded="${CHECKS_OPEN.has(key)}"
      title="${esc(checkSummary(list))}">
    <span class="ckticks">${sortedChecks(list).map(c =>
      `<i class="${esc(c.state)}" title="${esc(checkLabel(c))}: ${esc(CHECK_WORD[c.state] || c.state)}"></i>`).join("")}</span>
    <span class="lbl">${label}</span><span class="chev">›</span></button>`;
}

// The runs GitHub would refuse to run again, because a job of theirs has not finished.
const busyRuns = list => withPending(RERUN_PENDING,
  list.filter(c => c.run && !checkDone(c)).map(c => String(c.run)));

// A button that runs one failed job again, or without `job` every failed job of `run`.
function rerunButton(run, job, busy) {
  const held = busy.has(String(run));
  const title = RERUN_PENDING.has(String(run)) ? "Asked GitHub to run it again"
    : held ? "GitHub can run this again once every job of the workflow has finished"
    : job ? "Runs this job again on GitHub, with the jobs that depend on it"
    : "Runs every failed job of this workflow again on GitHub, with the jobs that depend on them";
  return `<button class="rbtn tiny" data-rerun="${esc(run)}"${job ? ` data-job="${esc(job)}"` : ""}${held ? " disabled" : ""}
    title="${title}">${job ? "Re-run" : "Re-run failed"}</button>`;
}

/* Asks GitHub to run a failed job again, or every failed job of a workflow run. The run's
   buttons stay disabled until the board shows it going, or PENDING_MS after the answer. */
async function rerunChecks(number, run, job) {
  const key = String(run);
  if (RERUN_PENDING.has(key)) return;
  const press = { want: true, at: Infinity };
  RERUN_PENDING.set(key, press);
  renderPRView();
  try {
    if (!FIXTURE) {
      const res = await fetchWithin("/api/pr/rerun", {
        method: "POST",
        headers: { "Content-Type": "application/json" },
        body: JSON.stringify({ pr: String(number), run: Number(run), job: job ? Number(job) : undefined }),
      }, REVIEW_TIMEOUT_MS);
      const body = await res.json().catch(() => ({}));
      if (!res.ok) throw new Error(body.error || `the board could not re-run it (${res.status})`);
    }
    toast(FIXTURE ? "Re-run asked for. Fixture, so nothing ran." : `Re-running on GitHub for #${number}`);
    press.at = Date.now();
    // An unchanged board is not drawn again, so the lapse draws itself.
    setTimeout(renderPRView, PENDING_MS + 50);
  } catch (err) {
    RERUN_PENDING.delete(key);
    toast(err.name === "AbortError" ? "GitHub did not answer in time. The re-run may still have started."
      : String(err.message || err), null, true);
  }
  renderPRView();
  ETAG = null;
  poll();
}

// The list behind the strip. Passed and skipped checks fold into one row while
// anything else is listed. With `busy`, from `busyRuns`, failed jobs can be run again.
function checksList(list, key, busy) {
  const row = c => `<div class="ckrow">${checkGlyph(c.state)}
    <span class="nm" title="${esc(checkLabel(c))}">${c.workflow ? `<span class="wf">${esc(c.workflow)} / </span>` : ""}${esc(c.name)}</span>
    <span class="w">${checkWhen(c)}</span>${busy && c.rerun ? rerunButton(c.run, c.rerun, busy) : ""}${extLink(c.url, `class="cklog"`, "log ↗", "")}</div>`;
  const sorted = sortedChecks(list);
  const loud = sorted.filter(c => c.state !== "passed" && c.state !== "skipped");
  const quiet = sorted.filter(c => c.state === "passed" || c.state === "skipped");
  const folded = loud.length && quiet.length && !CHECKS_ALL.has(key);
  return `<div class="cklist">${loud.map(row).join("")}${folded
    ? `<button class="ckrow more" data-checks-all="${esc(key)}">${checkGlyph("passed")}
        <span class="nm">${quiet.length} passed or skipped</span><span class="chev">›</span></button>`
    : quiet.map(row).join("")}</div>`;
}

// The strip on a card, with its list under it while open.
function cardChecks(pr) {
  const list = pr.check_list || [];
  const key = checksKey(pr.number, false);
  if (!list.length) return "";
  return `<div class="checks">${checksStrip(list, key)}${CHECKS_OPEN.has(key) ? checksList(list, key) : ""}</div>`;
}

function toggleChecks(set, key) {
  if (set.has(key)) set.delete(key);
  else set.add(key);
  renderMergeQueue();
  renderPRView();
}
