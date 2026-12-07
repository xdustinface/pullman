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

let html = cardChecks(pr);
ok(html.includes("1 failing") && html.includes("4/5"), "the strip says how many fail and how many have finished");
ok(html.includes('title="1 failing, 1 in progress, 2 passed, 1 skipped"'), "and its title sums the states as GitHub words them");
ok(html.indexOf('<i class="failed"') < html.indexOf('<i class="running"')
  && html.indexOf('<i class="running"') < html.indexOf('<i class="passed"'), "the ticks put failures first and passes last");
ok(!html.includes("cklist"), "the list starts folded");

CHECKS_OPEN.add(checksKey(7, false));
html = cardChecks(pr);
ok(html.includes("cklist") && html.includes('aria-expanded="true"'), "an open strip shows its list");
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

const hostile = { number: 11, check_list: [c("<img src=x>", "failed", { workflow: "<b>" })] };
CHECKS_OPEN.add(checksKey(11, false));
html = cardChecks(hostile);
ok(!html.includes("<img") && !html.includes("<b>"), "check and workflow names are escaped");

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
JS

if page_js "$WORK/test.js"; then
    pass "the page draws the check strip and its list"
else
    fail "the page does not draw the check strip as specified"
fi

grep -qF '${cardChecks(pr)}' "$PKG/web/js/queue.js" || fail "the deck card draws no check strip"
grep -qF 'renderPRChecks(' "$PKG/web/js/prview.js" || fail "the PR view draws no check strip"

finish
