// Drives the page's `wfDisplay()`, loaded by load-page.js, over the
// workflow records the board actually builds. The hazard is that the artifact
// it reads covers a whole `/pr` run — plan, implement, converge, publish — and
// naming any of them "converge" sends the reader to a session never started.
reviewScopeSuffix = () => "";
// The page reads the clock; the checks below need to know what it will say, so
// ages are written relative to this rather than to whenever the suite runs. The
// live board's clock is the snapshot's `now` plus the time since it was fetched.
const NOW = 1_000_000;
Date.now = () => NOW * 1000;
FETCHED_AT = NOW;
// The trunk-red panel as the page reads it. Unreadable unless a check sets it.
let TRUNKRED = { present: false };
STATE = { now: NOW, project: { trunk: "dev" }, features: { gate: true },
  panels: { get trunk_red() { return TRUNKRED; } } };
const trunkRedOpen = ids => ({ present: true, ok: true, data: { trunk: "dev", claims: ids.map(id => ({ id })) } });
let fails = 0;
function run(name, wf, expect) {
  WFLOW = { "1": wf };
  const d = wfDisplay(1);
  const got = d ? d.label : null;
  if (got === expect) { console.log("  ok  " + name); return; }
  fails++;
  console.log("  FAIL " + name);
  console.log("      expected: " + JSON.stringify(expect));
  console.log("      got:      " + JSON.stringify(got));
}

// The reported fault: a `/pr` run that planned and published, carrying no
// verdict at all, was reported as a stale converge result on a pull request
// where converge had never been started.
run("a finished /pr run with no verdict raises nothing",
  { converge: { stage: "publish", stop: "done", stale: true, verdict: null } },
  null);

// And it must not mask what the Review button did record.
run("and it does not hide a stale review verdict underneath it",
  { converge: { stage: "publish", stop: "done", stale: true, verdict: null },
    review: "address", review_stale: true },
  "review is from an older commit — re-review?");

// A verdict is what staleness is actually about, and the stage is named from
// the artifact rather than assumed.
run("a stale verdict warns, and names its own stage",
  { converge: { stage: "converge", stop: "ready", stale: true, verdict: "ready",
                stale_reason: "3 commits since" } },
  "converge judged an older tree — 3 commits since");

run("a stale verdict from a plan stage says plan, not converge",
  { converge: { stage: "plan", stop: "done", stale: true, verdict: "ready",
                stale_reason: "re-run it" } },
  "plan judged an older tree — re-run it");

// The sibling branch that already had this right must stay right.
run("a died run names its stage too",
  { converge: { stage: "implement", dead: true } },
  "implement died mid-run — worktree state unknown");

// Converge-specific stop reasons are still converge, because only converge
// produces them.
run("a contested converge is still named converge",
  { converge: { stage: "converge", stop: "not-converging", stale: false } },
  "converge contested — do not re-run");

// Nothing recorded at all is neutral, not a warning.
run("a pull request with nothing recorded raises nothing",
  { },
  null);

// --- the card versus the session it is describing --------------------------
//
// The complaint these answer: "the data shown in the cards hardly ever matches
// whats happening inside the session". A `/pr` run is keyed by a todo id, so
// before the server resolved it to a number no card could see one at all.

run("a live /pr run reaches the card that its run opened",
  { work_session: "running" },
  "a /pr run is working on this…");

run("and it names the stage the artifact is in",
  { work_session: "running", converge: { running: true, phase: "implementing" } },
  "/pr run — implementing…");

// The artifact is stamped at phase boundaries and nowhere between them, so the
// phase is a claim about when it was written. Saying so is the difference
// between a stale card and an honest one.
run("a stage the run stamped a while ago says how long ago",
  { work_session: "running",
    converge: { running: true, phase: "implementing", at: NOW - 2400 } },
  "/pr run — implementing… · 40m ago");

run("and a stamp from a moment ago adds nothing",
  { work_session: "running",
    converge: { running: true, phase: "implementing", at: NOW - 5 } },
  "/pr run — implementing…");

run("converge reports its own age the same way",
  { converge_session: "running",
    converge: { running: true, cycle: 2, budget: 5, phase: "reviewing", at: NOW - 600 } },
  "converge — cycle 2/5 · reviewing… · 10m ago");

// Converge is the more specific claim while both are alive.
run("a converge session outranks the /pr run that started it",
  { work_session: "running", converge_session: "running",
    converge: { running: true, phase: "reviewing" } },
  "converge — reviewing…");

// board-converge.sh refuses a second session beside the pull request's main
// one and sends the reader into it instead, so a converge can run with no
// session of its own. Observed once: the artifact said cycle 2/5, review,
// running, and the card showed nothing.
run("a converge hosted in the pull request's main session still shows",
  { converge: { stage: "converge", running: true, cycle: 2, budget: 5, phase: "review" } },
  "converge — cycle 2/5 · review…");

run("and it outranks the /pr session hosting it",
  { work_session: "running",
    converge: { stage: "converge", running: true, cycle: 2, budget: 5, phase: "review" } },
  "converge — cycle 2/5 · review…");

run("a live artifact from a stage other than converge is not called converge",
  { work_session: "running", converge: { stage: "implement", running: true, phase: "implementing" } },
  "/pr run — implementing…");

// "Died" is inferred from an absent stop beside an owner_pid that no longer
// answers, and a live session is proof that inference is wrong. Observed on a
// run whose work had completed and pushed, reported as work lost in an unknown
// worktree.
run("a live /pr session contradicts an artifact claiming the run died",
  { work_session: "running", converge: { stage: "implement", dead: true } },
  "a /pr run is working on this…");

run("and so does one merely parked at its prompt",
  { work_session: "idle", converge: { stage: "implement", dead: true } },
  "/pr session open, not running");

// A session whose Claude exited is not a contradiction — that is what dying
// looks like from the outside.
run("an ended session leaves the died warning standing",
  { work_session: "ended", converge: { stage: "implement", dead: true } },
  "implement died mid-run — worktree state unknown");

// A parked run is not news beside a verdict that has already been reached.
run("a parked /pr session never hides a settled review",
  { work_session: "idle", review: "ready" },
  "review ✓ — run the gate?");
// A board with no Run gate does not ask for one.
STATE.features.gate = false;
run("a settled review on a board with no gate asks for nothing more",
  { review: "ready" },
  "review ✓");
STATE.features.gate = true;

// --- a session that outlives the run it belonged to ------------------------
//
// Converge leaves its session open so the findings can be read, and that
// session goes on printing long after the verdict is in. In one measured case
// the run finished READY and its session printed again 105 minutes later,
// while the card read "converge running…" throughout and the pull request sat
// in review instead of Ready. The artifact says whether the run is over; the
// session only says whether anyone is still looking at it.

run("a finished converge is not running just because its session is",
  { converge_session: "running",
    converge: { running: false, stop: "ready", verdict: "READY", stale: false,
                cycle: 1, budget: 5, phase: "done" } },
  "converge ✓ ready · session open");

run("nor when that session is merely parked",
  { converge_session: "idle",
    converge: { running: false, stop: "ready", verdict: "READY", stale: false } },
  "converge ✓ ready · session open");

// The rank is what actually moved the card out of Ready, so it is checked
// rather than inferred from the wording.
(function () {
  WFLOW = { "1": { converge_session: "idle",
                   converge: { running: false, stop: "ready", verdict: "READY",
                               stale: false } } };
  const rank = wfDisplay(1).rank;
  if (rank <= 1) { console.log("  ok  a finished READY converge counts as settled"); }
  else { fails++; console.log("  FAIL a finished READY converge counts as settled");
         console.log("      expected: rank <= 1"); console.log("      got:      " + rank); }
})();

// And the opposite verdict must not be swept into Ready with it.
run("findings nobody has addressed are not ready",
  { converge_session: "idle",
    converge: { running: false, stop: "address-first", verdict: "ADDRESS_FIRST",
                stale: false } },
  "converge: address the findings · session open");

(function () {
  WFLOW = { "1": { converge_session: "idle",
                   converge: { running: false, stop: "address-first",
                               verdict: "ADDRESS_FIRST", stale: false } } };
  const rank = wfDisplay(1).rank;
  if (rank > 1) { console.log("  ok  a settled ADDRESS_FIRST stays out of Ready"); }
  else { fails++; console.log("  FAIL a settled ADDRESS_FIRST stays out of Ready");
         console.log("      expected: rank > 1"); console.log("      got:      " + rank); }
})();

// A run genuinely still going is untouched: the artifact agrees it is live.
run("a converge that really is running still says so",
  { converge_session: "running",
    converge: { running: true, cycle: 2, budget: 5, phase: "gate" } },
  "converge — cycle 2/5 · gate…");

// A live run whose agents have written nothing for an hour. The server calls it
// stalled; the strip must name where it stopped and how long ago, never "not
// running", which reads as a run that ended cleanly.
run("a stalled run says it stopped moving, and where",
  { converge_session: "stalled",
    converge: { stage: "converge", running: true, phase: "verdict", stop: null,
                stale: false, at: NOW - 15 * 3600 } },
  "converge at verdict has stopped moving · 15h ago");

(function () {
  WFLOW = { "1": { converge_session: "stalled",
                   converge: { running: true, phase: "verdict", at: NOW - 15 * 3600 } } };
  const d = wfDisplay(1);
  if (d.tone === "warn" && d.rank === 2) { console.log("  ok  a stalled run asks for attention"); }
  else { fails++; console.log("  FAIL a stalled run asks for attention");
         console.log("      expected: warn, rank 2"); console.log("      got:      " + d.tone + ", " + d.rank); }
})();

// A stale artifact judged a tree that no longer exists, so it is not evidence
// the run finished on this one. It must never reach the settled case above and
// call the branch ready — it keeps the existing wording, which promises
// nothing about the verdict.
run("a stale verdict beside an open session never reads as ready",
  { converge_session: "idle",
    converge: { stage: "converge", running: false, stop: "ready", verdict: "READY",
                stale: true, stale_reason: "2 commits since" } },
  "converge session open, not running");

// A converge that stopped because dev itself is broken is waiting on the board's
// trunk-red lead, not on the reader. Its session sits idle at its prompt and its
// tree may have moved, and neither may turn it into "open, not running".
run("a base-broken stop reads as waiting on dev, naming its claims",
  { converge_session: "idle",
    converge: { stage: "converge", running: false, stop: "base-broken", stale: false,
                trunk_red_claims: ["ios-a", "hooks-ktlint"] } },
  "waiting on dev (ios-a, hooks-ktlint), restarts once it is fixed");

run("and still does once the tree has moved under it",
  { converge_session: "idle",
    converge: { stage: "converge", running: false, stop: "base-broken", stale: true,
                stale_reason: "the tree has moved since this run finished", trunk_red_claims: [] } },
  "waiting on dev, restarts once it is fixed");

// The stop records every claim open at the time. Once some are fixed, the card
// names only the ones still open, or it lists claims nobody is working on.
TRUNKRED = trunkRedOpen(["hooks-ktlint", "android-b"]);
run("a base-broken stop names only the claims still open",
  { converge: { stage: "converge", running: false, stop: "base-broken", stale: false,
                trunk_red_claims: ["ios-a", "hooks-ktlint"] } },
  "waiting on dev (hooks-ktlint), restarts once it is fixed");

run("a stop that named no claim waits on every open one",
  { converge: { stage: "converge", running: false, stop: "base-broken", stale: false,
                trunk_red_claims: [] } },
  "waiting on dev (hooks-ktlint, android-b), restarts once it is fixed");

TRUNKRED = trunkRedOpen(["android-b"]);
run("once every named claim is fixed it reads as restarting, not waiting",
  { converge: { stage: "converge", running: false, stop: "base-broken", stale: false,
                trunk_red_claims: ["ios-a", "hooks-ktlint"] } },
  "dev is fixed, converge restarts shortly");
TRUNKRED = { present: false };

console.log(fails ? "\n" + fails + " failed" : "\nall workflow-strip checks passed");
process.exit(fails ? 1 : 0);
