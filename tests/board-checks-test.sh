#!/usr/bin/env bash
# Tests a pull request's check list: what the GitHub provider keeps of each check
# (`list_checks`), and the strip and list the page draws from it (web/js/checks.js).
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK="$(mktemp -d)"

expect() {
    if printf '%s\n' "$OUT" | contains -xF -- "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

OUT=$(PYTHONPATH="$BOARD" python3 - <<'PY'
from pullman.providers.github import check_state, list_checks

def run(name, conclusion=None, status="COMPLETED", seconds=600, **kw):
    return {"__typename": "CheckRun", "name": name, "conclusion": conclusion, "status": status,
            "startedAt": "2026-07-20T00:00:00Z",
            "completedAt": None if conclusion is None else f"2026-07-20T00:{seconds // 60:02d}:{seconds % 60:02d}Z",
            **kw}

rollup = [
    run("unit", "FAILURE", workflowName="CI", detailsUrl="https://example.invalid/unit"),
    run("lint", None, "IN_PROGRESS"),
    run("docs", None, "QUEUED"),
    run("fuzz", "SKIPPED"),
    run("audit", "NEUTRAL"),
    run("fmt", "SUCCESS"),
    run("cancelled fast", "CANCELLED", seconds=3),
    run("stale", "STALE"),
    {"__typename": "StatusContext", "context": "ci/legacy", "state": "PENDING",
     "targetUrl": "https://example.invalid/legacy"},
]
for c in list_checks(rollup, 10, ("unit", "deploy")):
    print(c["name"], c["state"], c["workflow"], c["url"], c["started"] is not None, c["completed"] is not None)
print("coarse", [check_state(c) for c in rollup])
print("not a list", list_checks(None, 10))

def linked(name, conclusion, url, workflow="CI", **kw):
    return run(name, conclusion, workflowName=workflow, detailsUrl=url, **kw)

RUNS = "https://github.com/a/b/actions/runs"
for c in list_checks([
    linked("failed", "FAILURE", f"{RUNS}/5/job/51"),
    linked("slow", "TIMED_OUT", f"{RUNS}/5/job/52"),
    linked("stopped", "CANCELLED", f"{RUNS}/5/job/53"),
    linked("approval", "ACTION_REQUIRED", f"{RUNS}/5/job/54"),
    linked("passed", "SUCCESS", f"{RUNS}/5/job/55"),
    linked("going", None, f"{RUNS}/5/job/56", status="IN_PROGRESS"),
    linked("bot", "FAILURE", f"{RUNS}/6", workflow=""),
    linked("bot job", "FAILURE", f"{RUNS}/6/job/61", workflow=""),
    linked("elsewhere", "FAILURE", "https://ci.invalid/actions/runs/7/job/71"),
    {"__typename": "StatusContext", "context": "legacy", "state": "FAILURE", "targetUrl": f"{RUNS}/5/job/57"},
], 10, ("deploy",)):
    print("rerun", c["name"], c["run"], c["rerun"])

from pullman.config import GitHubConfig
from pullman.providers.github import to_pull_request

def job(name, conclusion, workflow, run_id, minute, job_id=1):
    return run(name, conclusion, workflowName=workflow, startedAt=f"2026-07-20T00:{minute:02d}:00Z",
               completedAt=f"2026-07-20T00:{minute + 1:02d}:00Z",
               detailsUrl=f"https://example.invalid/actions/runs/{run_id}/job/{job_id}")

reruns = [
    job("reconcile", "FAILURE", "Hygiene", 101, 0),
    job("reconcile", "SUCCESS", "Hygiene", 103, 20),
    job("reconcile", "SUCCESS", "Hygiene", 102, 10),
    job("Ubuntu", "SKIPPED", "CI", 201, 0),
    job("Ubuntu / spv", "SUCCESS", "CI", 202, 10),
    job("unit", "FAILURE", "Tests", 301, 0, job_id=1),
    job("unit", "SUCCESS", "Tests", 301, 10, job_id=2),
    job("Draft Gate", "SUCCESS", "CI", 202, 10),
    job("Draft Gate", "FAILURE", "Pre-commit", 401, 10),
    run("codecov", "FAILURE", startedAt="2026-07-20T00:00:00Z"),
    run("codecov", "SUCCESS", startedAt="2026-07-20T00:30:00Z"),
]
pr = to_pull_request({"number": 1, "statusCheckRollup": reruns}, GitHubConfig(repo="a/b"))
for c in pr.check_list:
    print("latest", c["workflow"], c["name"], c["state"], c["url"])
print("latest count", len(pr.check_list))
print("latest verdict", pr.checks, pr.checks_failing)
PY
)
expect "unit failed CI https://example.invalid/unit True True" "a failed check keeps its workflow, its log link and its times"
expect "lint running None None True False" "a check in progress is running, with a start and no end"
expect "docs queued None None True False" "a queued check is queued"
expect "fuzz skipped None None True True" "a skipped check is skipped, not passed"
expect "audit passed None None True True" "a neutral check passed"
expect "ci/legacy pending None https://example.invalid/legacy False False" "a pending commit status is pending, with its target as the log"
expect "deploy pending None None False False" "a required check not reported yet is listed as pending"
if grep -q "^cancelled fast" <<<"$OUT"; then fail "a failure dropped as noise is still listed"; else pass "a failure dropped as noise is left out, as the verdict leaves it out"; fi
if grep -q "^stale" <<<"$OUT"; then fail "a check in an unknown state is listed"; else pass "a check in an unknown state is left out"; fi
if [[ $(grep -c "^unit " <<<"$OUT") == 1 ]]; then pass "a reported required check is listed once"; else fail "a required check that reported is listed twice"; fi
expect "coarse ['failed', 'running', 'running', 'passed', 'passed', 'passed', 'failed', None, 'running']" \
    "the verdict's coarse states are unchanged"
expect "not a list ()" "a missing rollup lists nothing"
expect "rerun failed 5 51" "a failed Actions job can be run again"
expect "rerun slow 5 52" "so can one that timed out"
expect "rerun stopped 5 53" "and one that was cancelled"
expect "rerun approval 5 None" "one that needs approval cannot"
expect "rerun passed 5 None" "nor can one that passed"
expect "rerun going 5 None" "an unfinished job names its run, which cannot run again before it ends"
expect "rerun bot None None" "another app's check that links to a run is no job of that run"
expect "rerun bot job None None" "even when it links to a job"
expect "rerun elsewhere None None" "a job on another host is not GitHub's to run"
expect "rerun legacy None None" "a commit status is no job"
expect "rerun deploy None None" "a check not reported yet has nothing to run"
expect "latest Hygiene reconcile passed https://example.invalid/actions/runs/103/job/1" \
    "a workflow run again on the same commit lists only its newest run"
expect "latest CI Ubuntu / spv passed https://example.invalid/actions/runs/202/job/1" \
    "the newest run's jobs are listed"
if grep -q "^latest CI Ubuntu skipped" <<<"$OUT"; then fail "a job only an older run of its workflow had is still listed"; else pass "a job only an older run of its workflow had is left out"; fi
expect "latest Tests unit passed https://example.invalid/actions/runs/301/job/2" \
    "a job rerun within one run lists only its later attempt"
expect "latest None codecov passed None" "a check reported twice outside Actions lists only its later report"
expect "latest Pre-commit Draft Gate failed https://example.invalid/actions/runs/401/job/1" \
    "a check of the same name in another workflow is kept apart"
expect "latest count 6" "nothing else is listed"
expect "latest verdict failed ('Draft Gate',)" "a failure in an older run no longer counts toward the verdict"

have node "the page's own functions cannot be run" || finish

cat >"$WORK/test.js" <<'JS'
const failures = [];
const ok = (cond, name) => { if (cond) console.log(`  ok  ${name}`); else failures.push(name); };

const c = (name, state, extra) => Object.assign(
  { name, workflow: "CI", state, started: now() - 300, completed: state === "passed" || state === "failed" ? now() - 60 : null, url: null }, extra);
const pr = { number: 7, check_list: [
  c("unit", "failed", { url: "https://example.invalid/unit" }), c("lint", "running"),
  c("fmt", "passed"), c("docs", "passed", { url: "javascript:alert(1)" }), c("fuzz", "skipped"),
] };

ok(cardChecks({ number: 8, check_list: [] }) === "", "a pull request with no checks draws no strip");
ok(cardChecks({ number: 8 }) === "", "nor does one whose check list is missing");

let html = checksStrip(pr.check_list, checksKey(7, false));
ok(html.includes("1 failing") && html.includes("4/5"), "the strip says how many fail and how many have finished");
ok(html.includes('title="1 failing, 1 in progress, 2 passed, 1 skipped"'), "and its title sums the states as GitHub words them");
ok(html.indexOf('<i class="failed"') < html.indexOf('<i class="running"')
  && html.indexOf('<i class="running"') < html.indexOf('<i class="passed"'), "the ticks put failures first and passes last");
ok(cardChecks(pr) === "", "a card's list starts folded");
ok(checksStep(pr).word === "1 failing" && checksStep(pr).tone === "bad", "the card's Checks step says how many fail");
ok(checksStep(pr).detail.endsWith("Failing: CI / unit"), "and names the failing check on hover");
ok(stepsRow(pr).includes(`data-checks="${checksKey(7, false)}" aria-expanded="false"`), "and is the toggle for the card's list");

CHECKS_OPEN.add(checksKey(7, false));
html = cardChecks(pr);
ok(html.includes("cklist") && stepsRow(pr).includes('aria-expanded="true"'), "an open Checks step shows its list");
ok(html.includes("3 passed or skipped") && !html.includes(">fmt<"), "passes fold into one row while a problem is listed");
ok(html.includes('href="https://example.invalid/unit"'), "a check links to its log");
ok(!html.includes("javascript:"), "a log link the page refuses is never drawn");
ok(!cardChecks(Object.assign({}, pr, { number: 9 })).includes("cklist"), "opening one card leaves another folded");
ok(checksKey(7, true) !== checksKey(7, false), "the PR view's strip opens apart from the card's");

CHECKS_ALL.add(checksKey(7, false));
html = cardChecks(pr);
ok(html.includes(">fmt<") && !html.includes("passed or skipped"), "unfolding the passes lists each one");

const green = { number: 10, check_list: [c("fmt", "passed"), c("unit", "passed")] };
CHECKS_OPEN.add(checksKey(10, false));
html = cardChecks(green);
ok(html.includes(">fmt<") && !html.includes("passed or skipped"), "with nothing else to list, the passes are listed");
ok(checksStep(green).word === "2/2" && checksStep(green).tone === "ok", "and the step counts them finished");
ok(checksStep({ number: 12, check_list: [c("unit", "running")] }).tone === "run", "a check still going keeps the step running");
ok(checksStep({ number: 13 }).word === "none" && !stepsRow({ number: 13 }).includes(`data-checks="13"`), "with no checks the step is no toggle");
ok(reviewStep({ number: 18, review: "CHANGES_REQUESTED", approvals_error: "offline" }).word === "changes",
  "keep changes requested visible during a review outage");
const skipped = mergeStep({ number: 19, merge_blockers: ["build: SKIPPED"] });
ok(skipped.word === "held" && skipped.detail === "build: SKIPPED", "a skipped required job holds Merge without labelling the job failed");
const unknown = reviewStep({ number: 17, review: "APPROVED", approvals_error: "could not read approvals" });
ok(unknown.tone === "warn" && unknown.detail === "could not read approvals", "an unreadable approval is not a missing one");
const held = reviewStep({ number: 16, review: "APPROVED", missing_approvers: ["reviewer[bot]"] });
ok(held.tone === "warn" && held.detail.includes("reviewer[bot]"), "name the missing approver despite another approval");
const waiting = { number: 14, verdict: "checks_self_review", verdict_detail: "PR Hygiene waits on the author's self-review",
  check_list: [c("unit", "passed")] };
ok(checksStep(waiting).word === "self-review" && checksStep(waiting).tone === "warn"
  && checksStep(waiting).detail === waiting.verdict_detail, "a pull request waiting on its held-out self-review check says so");
ok(checksStep(waiting, true).word === "1/1", "unless a step of the repo's own already reads that check");
ok(checksStep({ number: 15, verdict: "checks_running" }).tone === "run", "a held-out check still to come keeps an empty step running");

const hostile = { number: 11, check_list: [c("<img src=x>", "failed", { workflow: "<b>" })] };
CHECKS_OPEN.add(checksKey(11, false));
html = cardChecks(hostile);
ok(!html.includes("<img") && !html.includes("<b>"), "check and workflow names are escaped");

// The Checks tab, with one workflow that has finished and one that has not.
const jobs = { number: 20, check_list: [
  c("unit", "failed", { run: 5, rerun: 51 }), c("bot", "failed", { workflow: null, run: null, rerun: null }), c("fmt", "passed", { run: 5 }),
  c("e2e", "failed", { workflow: "Slow", run: 6, rerun: 61 }), c("soak", "running", { workflow: "Slow", run: 6 }),
] };
CHECKS_OPEN.add(checksKey(20, false));
ok(!cardChecks(jobs).includes("data-rerun"), "a card's list offers no re-run");
const buttons = () => [...el("pv-checks-list").innerHTML.matchAll(/data-rerun="(\d+)"(?: data-job="(\d+)")?( disabled)?/g)]
  .map(b => `${b[1]}${b[2] ? "/" + b[2] : ""}${b[3] || ""}`).sort().join(", ");
const draw = () => renderPRChecks(jobs.check_list);
PRVIEW = 20;
PR_TAB = "checks";
draw();
ok(buttons() === "5, 5/51, 6 disabled, 6/61 disabled", `each workflow and failed job has a button, held while its run is going (${buttons()})`);

const posts = [], toasts = [];
let answer = { ok: true, status: 200, json: async () => ({ ok: true }) };
fetch = async (url, opts) => { posts.push(`${url} ${opts.body}`); return answer; };
toast = (text, undo, bad) => toasts.push(`${bad ? "bad: " : ""}${text}`);
setTimeout = () => 0;
poll = () => {};
renderMergeQueue = () => {};
renderPRView = draw;
const rerunning = (async () => {
  const first = rerunChecks(20, "5", "51");
  ok(buttons() === "5 disabled, 5/51 disabled, 6 disabled, 6/61 disabled", "a press holds every button of its run at once");
  await rerunChecks(20, "5");
  await first;
  ok(posts.join() === '/api/pr/rerun {"pr":"20","run":5,"job":51}', `a second press asks nothing (${posts.join()})`);
  ok(buttons().startsWith("5 disabled"), "the buttons stay held after the answer, until the board shows the run going");
  jobs.check_list[0].state = "queued";
  draw();
  ok(!RERUN_PENDING.size, "the press is settled once it does");
  jobs.check_list[0].state = "failed";
  draw();
  ok(buttons().startsWith("5, 5/51"), "a job that fails again can be run again");
  answer = { ok: false, status: 502, json: async () => ({ error: "GitHub did not re-run it: too old" }) };
  await rerunChecks(20, "5");
  ok(posts[1] === '/api/pr/rerun {"pr":"20","run":5}', "the workflow's button names no job");
  ok(buttons().startsWith("5, 5/51") && toasts.at(-1) === "bad: GitHub did not re-run it: too old", "a refusal says why and frees the buttons");
  fetch = (url, opts) => new Promise((_, refuse) => opts.signal.addEventListener("abort", () => refuse(opts.signal.reason)));
  setTimeout = fn => { queueMicrotask(fn); return 0; };
  await rerunChecks(20, "5");
  ok(buttons().startsWith("5, 5/51") && toasts.at(-1).startsWith("bad: GitHub did not answer in time"), "a request that never answers gives up and frees the buttons");
})();

rerunning.then(() => {
let drawn = 0;
renderMergeQueue = () => { drawn += 1; };
renderPRView = () => { drawn += 1; };
toggleChecks(CHECKS_OPEN, "12");
ok(CHECKS_OPEN.has("12") && drawn === 2, "a toggle opens the strip and redraws the queue and the PR view");
toggleChecks(CHECKS_OPEN, "12");
ok(!CHECKS_OPEN.has("12"), "and a second toggle folds it again");

if (failures.length) {
  for (const line of failures) console.error(`FAIL: ${line}`);
  process.exit(1);
}
}).catch(err => { console.error(err); process.exit(1); });
JS

if page_js "$WORK/test.js"; then
    pass "the page draws the check strip and its list"
else
    fail "the page does not draw the check strip as specified"
fi

grep -qF '${cardChecks(pr)}' "$PKG/web/js/queue.js" || fail "the deck card draws no check list"
grep -qF 'renderPRChecks(' "$PKG/web/js/prview.js" || fail "the PR view draws no check strip"

finish
