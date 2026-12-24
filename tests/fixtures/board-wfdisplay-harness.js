// Drives the page's `wfDisplay()` over the workflow records the board builds.
// A work run's record covers every stage, so each label names its own stage.
reviewScopeSuffix = () => "";
// A fixed clock, so ages in the labels are predictable.
const NOW = 1_000_000;
Date.now = () => NOW * 1000;
FETCHED_AT = NOW;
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

run("a finished work run with no verdict raises nothing",
  { converge: { stage: "publish", stop: "done", stale: true, verdict: null } },
  null);

run("a stale verdict warns, and names its own stage",
  { converge: { stage: "converge", stop: "ready", stale: true, verdict: "ready",
                stale_reason: "3 commits since" } },
  "converge judged an older tree — 3 commits since");

run("a stale verdict from a plan stage says plan, not converge",
  { converge: { stage: "plan", stop: "done", stale: true, verdict: "ready",
                stale_reason: "re-run it" } },
  "plan judged an older tree — re-run it");

run("a died run names its stage too",
  { converge: { stage: "implement", dead: true } },
  "implement died mid-run — worktree state unknown");

run("a contested converge is still named converge",
  { converge: { stage: "converge", stop: "not-converging", stale: false } },
  "converge contested — do not re-run");

for (const [stop, label] of [
  ["base-conflict", "converge stopped: conflicts with its base, rebase it"],
  ["fix-failed", "converge stopped: fixer died, check the worktree"],
  ["gate-failed", "converge stopped: gate agent died, check the worktree"],
  ["verdict-failed", "converge stopped: verdict agent died, check the worktree"],
  ["bot-held", "converge waits for the review bot: run it again once the bot has answered"],
  ["bot-silent", "converge found no bot review to act on: check its session for the reason, then run it again"],
])
  run(`a ${stop} stop says what the reader does`,
    { converge: { stage: "converge", stop, stale: false, moved: false } }, label);

run("a gate-failed stop on a CI gate names CI",
  { converge: { stage: "converge", stop: "gate-failed", gate_kind: "ci", stale: false, moved: false } },
  "converge stopped: CI agent died, check the worktree");

run("and a CI gate leaves the other stops as they are",
  { converge: { stage: "converge", stop: "fix-failed", gate_kind: "ci", stale: false, moved: false } },
  "converge stopped: fixer died, check the worktree");

run("and keeps saying it over the dirty tree a dead agent leaves",
  { converge: { stage: "converge", stop: "fix-failed", stale: true, moved: false,
                stale_reason: "the worktree has uncommitted changes" } },
  "converge stopped: fixer died, check the worktree");

run("until the branch is committed past the stopped run",
  { converge: { stage: "converge", stop: "fix-failed", stale: true, moved: true,
                stale_reason: "the tree has moved since this run finished" } },
  null);

run("a pull request with nothing recorded raises nothing",
  { },
  null);

// --- the card versus the session it is describing --------------------------

run("a live task session reaches the card that its run opened",
  { work_session: "running" },
  "a task is working on this…");

run("and it names the stage the artifact is in",
  { work_session: "running", converge: { running: true, phase: "implementing" } },
  "task — implementing…");

// The record is stamped only at phase boundaries, so the label shows its age.
run("a stage the run stamped a while ago says how long ago",
  { work_session: "running",
    converge: { running: true, phase: "implementing", at: NOW - 2400 } },
  "task — implementing… · 40m ago");

run("and a stamp from a moment ago adds nothing",
  { work_session: "running",
    converge: { running: true, phase: "implementing", at: NOW - 5 } },
  "task — implementing…");

run("converge reports its own age the same way",
  { converge_session: "running",
    converge: { running: true, cycle: 2, budget: 5, phase: "reviewing", at: NOW - 600 } },
  "converge — cycle 2/5 · reviewing… · 10m ago");

run("a converge session outranks the task session that started it",
  { work_session: "running", converge_session: "running",
    converge: { running: true, phase: "reviewing" } },
  "converge — reviewing…");

// A converge can run inside the pull request's main session, with no session of its own.
run("a converge hosted in the pull request's main session still shows",
  { converge: { stage: "converge", running: true, cycle: 2, budget: 5, phase: "review" } },
  "converge — cycle 2/5 · review…");

run("and it outranks the task session hosting it",
  { work_session: "running",
    converge: { stage: "converge", running: true, cycle: 2, budget: 5, phase: "review" } },
  "converge — cycle 2/5 · review…");

run("a live artifact from a stage other than converge is not called converge",
  { work_session: "running", converge: { stage: "implement", running: true, phase: "implementing" } },
  "task — implementing…");

// "Died" is inferred from a dead owner pid, and a live session overrules it.
run("a live task session contradicts an artifact claiming the run died",
  { work_session: "running", converge: { stage: "implement", dead: true } },
  "a task is working on this…");

run("and so does one merely parked at its prompt",
  { work_session: "idle", converge: { stage: "implement", dead: true } },
  "task open, not running");

run("an ended session leaves the died warning standing",
  { work_session: "ended", converge: { stage: "implement", dead: true } },
  "implement died mid-run — worktree state unknown");

run("a parked task session never hides a settled review",
  { work_session: "idle", review: "ready" },
  "review ✓ — run the gate?");
STATE.features.gate = false;
run("a settled review on a board with no gate asks for nothing more",
  { review: "ready" },
  "review ✓");
STATE.features.gate = true;

// --- a session that outlives the run it belonged to ------------------------
//
// The record says whether the run is over. Its session stays open and may
// still print after the verdict.

run("a finished converge is not running just because its session is",
  { converge_session: "running",
    converge: { running: false, stop: "ready", verdict: "READY", stale: false,
                cycle: 1, budget: 5, phase: "done" } },
  "converge ✓ ready · session open");

run("nor when that session is merely parked",
  { converge_session: "idle",
    converge: { running: false, stop: "ready", verdict: "READY", stale: false } },
  "converge ✓ ready · session open");

for (const [stop, more, label] of [
  ["base-conflict", {}, "converge stopped: conflicts with its base, rebase it"],
  ["fix-failed", {}, "converge stopped: fixer died, check the worktree"],
  ["bot-silent", {}, BOT_WAITS["bot-silent"].label],
  ["ready", { verdict: "READY", stale: true, stale_reason: "2 commits since" }, "converge judged an older tree — 2 commits since"],
]) run(`nor is one that ended with ${stop}${more.stale ? " on an older tree" : ""}`,
  { converge_session: "running", converge: { stage: "converge", running: false, stop, stale: false, ...more } }, label);

run("but one that goes on after its question was answered is",
  { converge_session: "running",
    converge: { stage: "converge", running: false, stop: "needs-input", stale: true } },
  "converge running…");

// The rank decides the card's column, so it is checked directly.
(function () {
  WFLOW = { "1": { converge_session: "idle",
                   converge: { running: false, stop: "ready", verdict: "READY",
                               stale: false } } };
  const rank = wfDisplay(1).rank;
  if (rank <= 1) { console.log("  ok  a finished READY converge counts as settled"); }
  else { fails++; console.log("  FAIL a finished READY converge counts as settled");
         console.log("      expected: rank <= 1"); console.log("      got:      " + rank); }
})();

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

run("a converge that really is running still says so",
  { converge_session: "running",
    converge: { running: true, cycle: 2, budget: 5, phase: "gate", gate_kind: "local" } },
  "converge — cycle 2/5 · gate…");

// A gate on the pull request's CI waits on GitHub, so it never reads as a local build.
run("a converge gating on CI says CI",
  { converge_session: "running",
    converge: { running: true, cycle: 2, budget: 5, phase: "gate", gate_kind: "ci" } },
  "converge — cycle 2/5 · CI…");

run("and so does a task session's label",
  { work_session: "running", converge: { running: true, phase: "gate", gate_kind: "ci" } },
  "task — CI…");

run("and a CI-gated run in another phase names that phase",
  { converge_session: "running",
    converge: { running: true, cycle: 2, budget: 5, phase: "fix", gate_kind: "ci" } },
  "converge — cycle 2/5 · fix…");

run("a stalled CI gate says CI",
  { converge_session: "stalled",
    converge: { stage: "converge", running: true, phase: "gate", gate_kind: "ci", at: NOW - 15 * 3600 } },
  "converge at CI has stopped moving · 15h ago");

// A stalled run names where it stopped, never "not running", which reads as a clean end.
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

// A session an API error stopped. The board retries it, so it waits on nobody until no retry can
// clear it, and the card never says "needs you" for a session with nothing to answer.
(function () {
  const offline = "API Error: Can't reach the API server (ENOTFOUND)";
  const stuck = { stage: "converge", running: true, phase: "fix", at: NOW - 15 * 3600 };
  const check = (name, ok, got) => {
    if (ok) { console.log("  ok  " + name); return; }
    fails++; console.log("  FAIL " + name); console.log("      got:      " + JSON.stringify(got));
  };
  run("a session an API error stopped says so, and when the board prompts it next",
    { converge_session: "stalled", converge: stuck,
      api_error: { text: offline, at: NOW - 120, tries: 1, retry_at: NOW + 180, needs_you: false } },
    "stopped on an API error, retrying in 3m, tried 1 time");
  run("and once prompted, that it was told to carry on",
    { converge_session: "stalled", converge: stuck,
      api_error: { text: offline, at: NOW - 120, tries: 2, retry_at: null, needs_you: false } },
    "stopped on an API error, told to carry on, tried 2 times");
  run("one no retry clears names the error",
    { converge_session: "stalled", converge: stuck,
      api_error: { text: "Not logged in · Please run /login", at: NOW - 120, tries: 0, retry_at: null, needs_you: true } },
    "stopped on an API error: Not logged in · Please run /login");
  WFLOW = { "1": { converge_session: "stalled", converge: stuck,
                   api_error: { text: offline, at: NOW - 120, tries: 3, retry_at: null, needs_you: true } } };
  check("and its strip escapes the error text once",
    wfStrip(1) === `<div class="wfstrip t-bad">stopped on an API error: API Error: Can&#39;t reach the API server (ENOTFOUND)</div>`,
    wfStrip(1));
  const pr = { number: 1, state: "OPEN" };
  STATE.pulls = [{ ...pr, missing_approvers: ["reviewer[bot]"] }];
  run("a local pass still waits for the named approver", { review: "ready", gate: "passed" },
    "waiting for approval from reviewer[bot]");
  check("a missing approval keeps Merge out of Needs you", prNeed(STATE.pulls[0]) === null, prNeed(STATE.pulls[0]));
  STATE.pulls = [];
  WFLOW = { "1": { converge_session: "stalled", converge: stuck,
                   api_error: { text: offline, at: NOW - 120, tries: 1, retry_at: NOW + 180, needs_you: false } } };
  let step = reviewStep(pr);
  check("its Review step reads retrying, not needs you", step.word === "retrying" && step.tone === "warn", step);
  check("and it stays out of Needs you", prNeed(pr) === null, prNeed(pr));
  WFLOW = { "1": { converge_session: "stalled", converge: stuck, attention: NOW - 600, api_error: {
    text: "Not logged in · Please run /login", at: NOW - 120, tries: 0, retry_at: null, needs_you: true, session: "converge" } } };
  const need = prNeed(pr);
  check("an error no retry clears goes to Needs you with its text, opening the session it stopped",
    need && need.kind === "error" && need.ask === "Not logged in · Please run /login"
      && need.session === "converge" && need.since === NOW - 600, need);
  step = reviewStep(pr);
  check("and its Review step reads stopped", step.word === "stopped" && step.tone === "bad", step);
  WFLOW = { "1": { converge_session: "stalled", converge: stuck } };
  step = reviewStep(pr);
  check("a run gone quiet with no error reads stalled, not needs you", step.word === "stalled", step);
  WORK_ERRORS = { t1: { text: "Not logged in", at: NOW - 120, needs_you: true } };
  const work = workAsk({ id: "t1" });
  check("a task card's session stopped on such an error asks too",
    work && work.kind === "error" && work.ask === "Not logged in" && work.since === NOW - 120, work);
  WORK_ERRORS = { t1: { text: offline, at: NOW - 120, needs_you: false } };
  check("but not while the board still retries it", workAsk({ id: "t1" }) === null, workAsk({ id: "t1" }));
  WORK_ERRORS = {};
})();

// A run queued for a device holds no build lane, so the card names the wait.
(function () {
  STATE.pulls = [{ number: 1, worktree: "/repo/wt/one" }];
  const ticket = (worktree, alive) => ({ pid: 7, alive, worktree, arrival: NOW - 3300 });
  const pools = waiters => ({ present: true, data: [{ title: "simulators", data: { waiters } }] });
  STATE.panels.pools = pools([ticket("/repo/wt/one", true)]);
  run("a gate queued for a simulator says so, and for how long",
    { converge_session: "running",
      converge: { running: true, cycle: 2, budget: 5, phase: "gate", gate_kind: "local" } },
    "converge — cycle 2/5 · gate · waiting for simulators 55m…");
  run("a quiet run that is queued for a device has not stopped moving",
    { converge_session: "stalled",
      converge: { stage: "converge", running: true, cycle: 2, budget: 5, phase: "gate", gate_kind: "local" } },
    "converge — cycle 2/5 · gate · waiting for simulators 55m…");
  STATE.panels.pools = pools([ticket("/repo/wt/other", true), ticket("/repo/wt/one", false)]);
  run("another worktree's ticket, or one whose waiter is gone, is not this card's wait",
    { converge_session: "running",
      converge: { running: true, cycle: 2, budget: 5, phase: "gate", gate_kind: "local" } },
    "converge — cycle 2/5 · gate…");
  delete STATE.pulls;
  delete STATE.panels.pools;
})();

for (const [gate, bare] of [["blocked", "gate could not run, see its log"], ["superseded", "gate replaced by a newer run"]]) {
  run(`a ${gate} gate with no artifact says only that`, { gate }, bare);
  const own = { label: "test", verdict: gate, detail: "the `test` gate said why" };
  const failed = { label: "lint", verdict: "failed", detail: "the `lint` gate exited 1" };
  for (const [name, pull] of [
    ["with one it gives the artifact's reason", { verdict: gate, gates: [own] }],
    ["even when the verdict comes from the checks", { verdict: "checks_passed", gates: [own] }],
    ["or from another label with a worse result", { verdict: "failed", verdict_detail: failed.detail, gates: [failed, own] }],
    ["and when the label keeps an older result", { verdict: "failed", gates: [{ ...failed, since: own.detail }] }],
  ]) {
    STATE.pulls = [{ number: 1, ...pull }];
    run(`a ${gate} gate, ${name}`, { gate }, own.detail);
  }
  STATE.pulls = [{ number: 1, verdict: "failed", verdict_detail: failed.detail, gates: [failed] }];
  run(`a ${gate} gate no label recorded falls back to saying only that`, { gate }, bare);
  delete STATE.pulls;
}

// A stale record judged another tree, so it never reads as ready.
run("a stale verdict beside an open session never reads as ready",
  { converge_session: "idle",
    converge: { stage: "converge", running: false, stop: "ready", verdict: "READY",
                stale: true, stale_reason: "2 commits since" } },
  "converge session open, not running");

// A converge stopped on a red trunk waits on the trunk-red lead, not the reader.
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

// The card names only the stop's claims that are still open.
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

for (const [pr, end, label] of [
  ["1", "", "dev is fixed, but converge could not restart yet: #1's converge session is busy. The board tries again shortly"],
  ["1", ".", "dev is fixed, but converge could not restart yet: #1's converge session is busy. The board tries again shortly"],
  ["2", "", "dev is fixed, converge restarts shortly"],
]) {
  TRUNKRED = trunkRedOpen([]);
  TRUNKRED.data.supervisor = { cards: { refused: { [pr]: `#${pr}'s converge session is busy${end}` } } };
  run(`a restart the board refused on #${pr} is told on its own card only`,
    { converge: { stage: "converge", running: false, stop: "base-broken", stale: false,
                  trunk_red_claims: ["ios-a"] } },
    label);
}
for (const [name, wf, refused, strip] of [
  ["a refusal's reason", { stop: "base-broken" }, "stacked on <b>x</b> & y",
    "t-idle\">dev is fixed, but converge could not restart yet: stacked on &lt;b&gt;x&lt;/b&gt; &amp; y. The board tries again shortly"],
  ["a stage's name", { stage: "a <b> & c", dead: true }, "", "t-bad\">a &lt;b&gt; &amp; c died mid-run — worktree state unknown"],
]) {
  TRUNKRED.data.supervisor = { cards: { refused: { 1: refused } } };
  WFLOW = { "1": { converge: { running: false, stale: false, ...wf } } };
  const got = wfStrip(1);
  if (got === `<div class="wfstrip ${strip}</div>`) console.log(`  ok  ${name} is escaped once on the strip`);
  else { fails++; console.log(`  FAIL ${name} is escaped once on the strip`); console.log("      got:      " + got); }
}
TRUNKRED = { present: false };

console.log(fails ? "\n" + fails + " failed" : "\nall workflow-strip checks passed");
process.exit(fails ? 1 : 0);
