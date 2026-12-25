#!/usr/bin/env bash
# The board's coordinator: each open pull request sorted into one line, the one
# session kept alive with backoff, and woken only when a line has changed or a
# heartbeat is due, with just the lines that did.
#
# The session backend is a fake and the snapshot hand-built.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK=$(mktemp -d)
add_test_account "$WORK/home"

expect() {
	if printf '%s\n' "$OUT" | contains -xF "$1"; then pass "$2"; else fail "$2 (wanted '$1' in: $(printf '%s' "$OUT" | tr '\n' '|'))"; fi
}

CHECKOUT="$WORK/checkout"
mkdir -p "$CHECKOUT"
git -C "$CHECKOUT" init -q

config() {
	printf 'name = "rocket"\nrepo_root = "%s"\n[github]\nrepo = "o/r"\ntrunk = "dev"\n%s\n' \
		"$CHECKOUT" "$1" >"$WORK/board.toml"
}

# As the fixture board `rocket`, which a snippet building a `Board` adopts again.
py() {
	{ echo "from pullman import sessions; sessions.adopt('rocket')"; cat; } |
		HOME="$WORK/home" PYTHONPATH="$BOARD" python3 - "$WORK" 2>&1
}

echo "== the config =="
config ''
OUT=$(py <<'PY'
import pathlib, sys
from pullman import config
work = pathlib.Path(sys.argv[1])
print("absent", config.load(str(work / "board.toml")).coordinator)
for extra, label in (("[coordinator]\nevery_minutes = 0", "zero"),
                     ("[coordinator]\nevery_minutes = 30\nheartbeat_minutes = 10", "inverted"),
                     ("[coordinator]\nmodel = 3", "model"),
                     ("[coordinator]\ndisk_alarm_gb = 0", "health"),
                     ("[coordinator]\nfresh_above_tokens = 0", "fresh"),
                     ("[coordinator]\nfresh_when_idle_tokens = 0", "idle"),
                     ("[coordinator]\nmerge = \"yes\"", "merge")):
    (work / "board.toml").write_text((work / "board.toml").read_text().split("[coordinator]")[0] + extra)
    try:
        config.load(str(work / "board.toml"))
        print(label, "accepted")
    except config.ConfigError:
        print(label, "refused")
for extra in ("[coordinator]\nenabled = true", "[coordinator]\nmerge = true"):
    (work / "board.toml").write_text((work / "board.toml").read_text().split("[coordinator]")[0] + extra)
    print("merge", config.load(str(work / "board.toml")).coordinator.merge)
held = config.load(str(work / "board.toml")).coordinator
print("limits", held.fresh_above_tokens, held.fresh_when_idle_tokens)
PY
)
expect "absent None" "a board whose config never asked has no coordinator"
expect "zero refused" "a cadence of nothing is refused"
expect "inverted refused" "and so is a heartbeat shorter than the cadence"
expect "model refused" "and a model that names nothing"
expect "health refused" "and a machine threshold of nothing"
expect "fresh refused" "and a context limit of nothing"
expect "idle refused" "for an idle conversation too"
expect "limits 100000.0 80000.0" "a conversation is replaced at 100k, or at 80k after an hour of silence"
expect "merge refused" "and a merge switch that is not true or false"
expect "merge False" "merging is off unless asked for"
expect "merge True" "and on when asked for"

echo "== one line per pull request =="
OUT=$(py <<'PY'
import os, pathlib, re, sys
from pullman import coordinator, state, workflow
state.adopt(pathlib.Path(sys.argv[1]) / "state-lines")
now = 10_000_000.0
def pull(n, **kw):
    base = {"number": n, "state": "OPEN", "draft": False, "base": "dev", "worktree": "/wt",
            "updated_ts": now - 60, "mergeable": "MERGEABLE", "head_sha": "abcdef1234567",
            "bucket": "active", "verdict": "unverified",
            "local_head": {"sha": "abcdef1234567"}, "remote_head": {"sha": "abcdef1234567"}}
    base.update(kw)
    return base
def line(**kw):
    return coordinator.classify(pull(1, **kw), "dev", now)
print("draft", line(draft=True), line(draft=True, handed=False))
print("handed", line(draft=True, handed=True), "|", line(updated_ts=now - 8 * 86400, handed=True), "|", line(worktree=None, handed=True))
print("taken", line(handed=False), line(handed=False, pr_run={"running": True}))
print("closed", line(state="MERGED"))
print("no-worktree", line(worktree=None))
print("dormant", line(updated_ts=now - 8 * 86400))
print("dormant-running", line(updated_ts=now - 8 * 86400, pr_run={"running": True, "phase": "review"}))
print("stacked", line(base="feat/parent"), line(base="feat/parent", handed=True), "|", line(base=None))
print("conflict", line(mergeable="CONFLICTING"))
print("died", line(pr_run={"dead": True}))
stopped = "API Error: Can't reach the API server (ENOTFOUND)"
print("erred", coordinator.classify(pull(1, pr_run={"running": True}), "dev", now, error=stopped))
print("erred-digest", coordinator.digest([pull(1), pull(2)], "dev", now, errors={"2": stopped}))
print("asks", line(pr_run={"stop": "needs-input", "questions": ["Widen it?"]}))
for stop in ("needs-input", "needs-approval", "not-converging"):
    current, stale = (line(pr_run={"stop": stop, "moved": flag}) for flag in (False, True))
    print("unasked", stop, coordinator.UNASKED in current, stale == current + coordinator.UNASKED)
print("red", line(pr_run={"stop": "base-broken"}))
print("blocked", line(pr_run={"stop": "gate-blocked", "verdict": "READY"}, verdict="blocked"))
print("blocked-ci", line(pr_run={"stop": "gate-blocked", "verdict": "READY", "gate_kind": "ci"}, verdict="unverified"))
print("regated", line(pr_run={"stop": "gate-blocked", "verdict": "READY"}, bucket="green"))
for checks in ("none", "passed"):
    print("no-verdict", checks, line(pr_run={"stop": "gate-blocked", "verdict": "READY"}, bucket="green", verdict="none", checks=checks, ci_passed=checks == "passed"))
def stopped_short(stop, **kw):
    return line(pr_run={"stop": stop, "verdict": "READY"}, bucket="green", **kw)
workflow.directory().mkdir(parents=True, exist_ok=True)
passed = workflow.directory() / "gate-1.exit"
passed.write_text("0")
for sha in ("0" * 13, "abcdef1234567"):
    workflow.record_gate("1", 0, sha, "log", str(passed))
    print("hand-gate", sha[:9], stopped_short("gate-blocked", verdict="none", checks="none"))
print("pending", stopped_short("bot-pending", bot_approved=True, ci_passed=True))
for stop in ("bot-held", "bot-silent"):
    print(stop, stopped_short(stop), "|", stopped_short(stop, bot_approved=True))
    approved = {"pr_run": {"stop": stop}, "bucket": "green", "bot_approved": True}
    print(stop, "alone", line(**approved), "|", line(**approved, verdict="none", head_sha="9" * 13))
for verdict in ("none", "checks_passed"):
    for stop in ("gate-blocked", "bot-held", "bot-silent"):
        print("bot-only", verdict, stop, [stopped_short(stop, bot_approved=True, verdict=verdict, checks="passed", ci_passed=ci, head_sha="9" * 13)
                                          for ci in (False, True)])
print("unsettled", [stop for stop in coordinator.UNSETTLED_STOPS if stopped_short(stop, bot_approved=True).endswith(coordinator.MERGE_READY)],
      stopped_short("decision-unapplied"))
print("ready", line(pr_run={"verdict": "READY"}, bucket="green"))
print("edited", line(pr_run={"stop": "ready", "verdict": "READY", "stale": True}, bucket="green"))
for code in ("1", ""):
    passed.write_text(code) if code else passed.unlink()
    workflow.record_gate("1", os.getpid(), "abcdef1234567", "log", str(passed))
    for verdict in ("checks_passed", "none"):
        print("hand", code, verdict, line(pr_run={"stop": "gate-blocked", "verdict": "READY"}, bucket="green", verdict=verdict, checks="passed", ci_passed=True))
    print("hand", code, "artifact", line(pr_run={"stop": "ready", "verdict": "READY"}, bucket="green", verdict="verified"))
passed.write_text("1")
hand_failed = line(pr_run={"verdict": "READY"}, bucket="green", verdict="checks_passed")
passed.write_text("0")
for cycle in (1, None):
    print("later", cycle, line(pr_run={"stop": "fix-failed", "cycle": cycle, "stale": True, "moved": True}))
later = {"stop": "ready", "verdict": "READY", "stale": True, "moved": True}
print("moved", line(pr_run=later, bucket="green"), coordinator.held_back([pull(1, pr_run=later, hold="it is behind")], {"1": ""}))
def held(why, **kw):
    return line(pr_run={"verdict": "READY"}, bucket="green", hold=why, **kw)
held_line = held("too far behind the trunk")
waiting = held("waiting for approval", missing_approvers=["reviewer[bot]"])
assert held("offline", approvals_error="offline") == held("computing", mergeable="UNKNOWN") == waiting
assert held("a review is still required", review="REVIEW_REQUIRED") == held_line
print("held-line", held_line, held_line.endswith(coordinator.MERGE_READY), coordinator.passive(held_line), coordinator.passive(waiting))
print("unpushed", line(pr_run={"verdict": "READY"}, bucket="green", local_head={"sha": "fff"}))
print("fresh", line())
print("behind", line(behind_trunk=1) == line(behind_trunk=40))
print("pushed", line(head_sha="1111111111") != line())
print("progress", line(pr_run={"running": True, "phase": "review"}, head_sha="1") == line(pr_run={"running": True, "phase": "fix"}, head_sha="2"))
print("passive", coordinator.passive(line(pr_run={"running": True})), coordinator.passive(line(pr_run={"stop": "base-broken"})),
      coordinator.passive(line(mergeable="CONFLICTING")), coordinator.passive(line(pr_run={"verdict": "READY"}, bucket="green")))
told = {"3": "#3 a", "2": "#2 b", "1": "#1 c"}
print("changes", coordinator.changes(told, {"3": "#3 a", "2": "#2 B", "4": "#4 d"}))

every = [held_line, waiting, line(mergeable="CONFLICTING"), line(pr_run={"dead": True}),
         line(pr_run={"running": True}), line(pr_run={"stop": "needs-input"}),
         line(pr_run={"stop": "base-broken"}), line(pr_run={"stop": "needs-approval"}),
         line(pr_run={"stop": "not-converging"}), line(pr_run={"stop": "scope-widened"}),
         line(pr_run={"stop": "gate-blocked", "verdict": "READY"}),
         line(pr_run={"stop": "gate-blocked", "verdict": "READY", "gate_kind": "ci"}),
         line(pr_run={"verdict": "READY"}), line(pr_run={"verdict": "READY"}, bucket="green"),
         line(pr_run={"verdict": "READY"}, bucket="green", local_head={"sha": "fff"}), line(pr_run=later), line(),
         hand_failed, line(pr_run={"verdict": "READY", "stale": True}),
         coordinator.classify(pull(1), "dev", now, error=stopped),
         *coordinator.changes({"9": "#9 gone"}, {})]
brief = (pathlib.Path(coordinator.__file__).parent / "prompts" / "coordinator.md").read_text()
section = brief.split("## What each line asks of you")[1].split("\n## ")[0]
named = re.findall(r"\*\*(.+?)\*\*", section)
print("unbriefed", [text for text in every if not any(name in text for name in named)])
print("stale", [name for name in named if not any(name in text for text in every)])
PY
)
expect "draft None None" "a draft is out of scope"
expect "handed #1 @abcdef123 not converged yet | #1 @abcdef123 not converged yet | None" "one handed over is worked on though it is a draft or dormant, but never without a worktree"
expect "taken None None" "and one taken back is left alone, even mid-converge"
expect "closed None" "and so is a pull request that left the open set"
expect "no-worktree None" "and one with no worktree to work in"
expect "dormant None" "and one that has not moved in a week"
expect "dormant-running #1 converging" "unless a converge is running on it"
expect "stacked None None | #1 @abcdef123 not converged yet" "a stacked pull request is out of scope even when handed over, and one whose base is unknown is not stacked"
expect "conflict #1 @abcdef123 conflicts with dev: rebase it" "a conflict asks for a rebase"
expect "died #1 @abcdef123 converge died mid-run: restart it" "a dead converge asks for a restart"
expect "erred #1 @abcdef123 its session stopped on an API error the board gave up retrying: API Error: Can't reach the API server (ENOTFOUND)" \
	"an API error the board gave up retrying is carried in its line, over the converge it stopped that still reads running"
expect "erred-digest {'1': '#1 @abcdef123 not converged yet', '2': \"#2 @abcdef123 its session stopped on an API error the board gave up retrying: API Error: Can't reach the API server (ENOTFOUND)\"}" \
	"and only the pull request whose session it stopped gets that line"
expect "asks #1 @abcdef123 converge asks: Widen it?" "a converge's question is carried in its line"
for stop in needs-input needs-approval not-converging; do
	expect "unasked $stop False True" "a $stop stop the branch moved past says the board no longer asks about it"
done
expect "red #1 @abcdef123 converge waits on a red dev: the board restarts it once fixed" "a converge waiting on dev is left to the board"
expect "blocked #1 @abcdef123 converge READY but its gate is blocked (blocked): re-gate it" "a blocked gate asks for a re-gate"
expect "blocked-ci #1 @abcdef123 converge READY but its CI could not run: re-run its CI" "a blocked CI gate asks for its CI, not a local re-gate"
expect "regated #1 @abcdef123 merge-ready" "and once the re-gate is green it reads merge-ready over the stale stop"
expect "no-verdict none #1 @abcdef123 converge READY but its gate is blocked (none): re-gate it" "without a verdict source, green alone does not clear a blocked gate"
expect "no-verdict passed #1 @abcdef123 merge-ready" "but passed checks do"
expect "hand-gate 000000000 #1 @abcdef123 converge READY but its gate is blocked (none): re-gate it" "a gate that passed on an older commit does not either"
expect "hand-gate abcdef123 #1 @abcdef123 merge-ready" "and one that passed on this commit does"
expect "bot-held #1 @abcdef123 converge stopped bot-held | #1 @abcdef123 merge-ready" "a review bot that has not approved holds it back until it does"
expect "pending #1 @abcdef123 converge stopped bot-pending" "a green check cannot clear outstanding review work"
expect "bot-silent #1 @abcdef123 converge stopped bot-silent | #1 @abcdef123 merge-ready" "and so does one that stayed silent"
for stop in bot-held bot-silent; do
	expect "$stop alone #1 @abcdef123 merge-ready | #1 @999999999 converge READY, gate none" "an approval after $stop stands in for the verdict, but not for a gate"
done
for verdict in none checks_passed; do
	for stop in bot-held bot-silent; do
		expect "bot-only $verdict $stop ['#1 @999999999 converge READY, gate none', '#1 @999999999 merge-ready']" "the review bot's own check proves no gate after $stop ($verdict)"
	done
	expect "bot-only $verdict gate-blocked ['#1 @999999999 converge READY but its gate is blocked ($verdict): re-gate it', '#1 @999999999 merge-ready']" "nor after a blocked gate ($verdict)"
done
expect "unsettled [] #1 @abcdef123 converge stopped decision-unapplied" "an older READY never clears a run that still waits on something"
expect "held-line #1 @abcdef123 converge READY but held False False True" "a missing approval cannot trigger a merge heartbeat"
expect "moved #1 @abcdef123 changed since its converge: start it again []" "commits after a READY are not reviewed, so it is neither ready nor held"
expect "ready #1 @abcdef123 merge-ready" "READY on a green, pushed head is merge-ready"
expect "edited #1 @abcdef123 converge READY but its worktree has other files: look for uncommitted edits" "and never over edits the review did not see"
for verdict in checks_passed none; do
	expect "hand 1 $verdict #1 @abcdef123 converge READY but its gate failed: read its log" "a gate started by hand that failed on this head outranks green CI ($verdict)"
	expect "hand  $verdict #1 @abcdef123 converge READY, gate running" "and one still running is waited for ($verdict)"
done
expect "hand 1 artifact #1 @abcdef123 merge-ready" "but a board with gate artifacts goes by those"
expect "later 1 #1 @abcdef123 changed since its converge: start it again" "commits after a converge that stopped without a verdict ask for another"
expect "later None #1 @abcdef123 converge stopped fix-failed" "but not after a run that was no converge"
expect "unpushed #1 @abcdef123 converge READY but differs from GitHub: have its session push or pull" "but never with other commits on the disk"
expect "fresh #1 @abcdef123 not converged yet" "a pull request with no run asks for one"
expect "behind True" "falling further behind dev changes nothing, so a merge to dev wakes nobody"
expect "pushed True" "a push is a change"
expect "progress True" "but a running converge's phases and fix commits are not"
expect "passive True True False False" "running or waiting on a red dev asks nothing, a conflict or a merge-ready does"
expect "changes ['#4 d', '#2 B', '#1 left scope: merged, closed, taken back, drafted, stacked or dormant']" "only what moved is told, and what left is named"
expect "unbriefed []" "the brief says what to do about every line the board can send"
expect "stale []" "and names no line the board never sends"

echo "== what is left alone, and what cannot merge =="
config $'trunk_patterns = ["v*-dev"]\n[coordinator]\nenabled = true'
OUT=$(py <<'PY'
import dataclasses, pathlib, sys
from pullman import config, coordinator, model, snapshot
cfg = config.load(str(pathlib.Path(sys.argv[1]) / "board.toml"))
now = 10_000_000.0
def hold(verdict="checks", **kw):
    fields = {"number": 1, "title": "t", "branch": "b", "base": "dev", "url": "", "draft": False,
              "bucket": "green", "mergeable": "MERGEABLE", "behind_trunk": 0}
    fields.update(kw)
    github = dataclasses.replace(cfg.github, verdict=verdict)
    return snapshot.ready_hold(model.PullRequest(**fields), dataclasses.replace(cfg, github=github))
print("clear", hold(), hold("artifacts"))
print("draft", hold(draft=True))
print("stacked", hold(base="feat/parent"))
print("unverified", hold(bucket="active", verdict_detail="no checks ran"))
print("sent-back", hold(bucket="active", review="CHANGES_REQUESTED"))
print("conflict", hold(mergeable="CONFLICTING"))
print("unknown", hold(mergeable="UNKNOWN"))
print("review", hold(review="REVIEW_REQUIRED"), hold("artifacts", review="REVIEW_REQUIRED"))
print("behind", hold("artifacts", behind_trunk=99), hold(behind_trunk=99))

def pull(n, **kw):
    base = {"number": n, "state": "OPEN", "base": "dev", "worktree": "/wt", "updated_ts": now}
    base.update(kw)
    return base
pulls = [pull(1, pr_run={"verdict": "READY"}, hold="no checks ran"), pull(2, hold="it conflicts with the trunk"),
         pull(3, pr_run={"verdict": "READY"}), pull(4, draft=True, pr_run={"verdict": "READY"}, hold="it is a draft"),
         pull(5, worktree=None), pull(6, updated_ts=now - 8 * 86400), pull(7, draft=True), pull(8, state="MERGED"),
         pull(9, handed=False, pr_run={"verdict": "READY"}, hold="no checks ran"),
         pull(10, base="feat/parent", handed=True, pr_run={"verdict": "READY"}, hold="it is stacked on feat/parent")]
lines = coordinator.digest(pulls, "dev", now)
print("alone", sorted(lines), coordinator.left_alone(pulls, "dev", now))
print("held", coordinator.held_back(pulls, lines))
PY
)
expect "clear None None" "a green pull request that merges cleanly is held by nothing"
expect "draft it is a draft" "a draft is held as one"
expect "stacked it is stacked on feat/parent" "and a stacked one by its parent"
expect "unverified no checks ran" "one whose verdict is not green is held by what the verdict says"
expect "sent-back changes were requested" "or by the review that sent it back"
expect "conflict it conflicts with the trunk" "a conflict holds it"
expect "unknown GitHub has not said whether it merges cleanly" "and so does GitHub not knowing yet"
expect "review a review is still required None" "a required review holds it under a GitHub verdict, never under artifacts"
expect "behind it is too far behind the trunk for its gate to count None" "and trunk distance only under artifacts"
expect "alone ['1', '2', '3'] {'draft': 2, 'no worktree': 1, 'dormant': 1, 'taken back': 1, 'stacked': 1}" "open pull requests out of scope are counted by reason, a closed one never"
expect "held [{'pr': 1, 'why': 'no checks ran'}]" "only an in-scope pull request found READY is named as unable to merge"

JS="$WORK/coord-line.js"
cat >"$JS" <<'PAGEJS'
fmtShort = s => Math.round(s) + "s";
const line = sup => coordLine({ supervisor: sup, report: { merge_ready: [9] } }, 1000);
const quiet = line({ in_scope: 3 });
console.log("plain", quiet.text, "|", quiet.title.split("\n").filter(l => /scope|cannot/.test(l)).join(" / "));
const busy = line({ in_scope: 17, left_alone: { draft: 8, dormant: 6, "no worktree": 6, stacked: 2 },
  held: [{ pr: 144, why: "no checks ran" }, { pr: 146, why: "no checks ran" }, { pr: 150, why: "a review is still required" }] });
console.log("busy", busy.text, "|", busy.title.split("\n").filter(l => /scope|cannot/.test(l)).join(" / "));
for (const coordinator of [{ report: { needs_you: [{ pr: 6, question: "Fix it?" }, { pr: null, question: "Start #12?" }] } },
  { supervisor: { machine: { problems: [{ text: "swap is full" }] } } },
  { supervisor: { state: "absent", error: "no claude", next_spawn_at: 1030 } }, {}]) {
  FETCHED_AT = Date.now() / 1000;
  STATE = { now: 1000, coordinator };
  renderCoordinator();
  console.log("tab", el("coord-count").textContent || "none", "|", el("coordbtn").title.split("\n").join(" / "));
}
PAGEJS
OUT=$(page_js "$JS" 2>&1)
expect "plain Coordinator · 1 ready | 3 in scope." "the button says how many pull requests the coordinator has in scope"
expect "busy Coordinator · 1 ready · 3 cannot merge | Reviewed but cannot merge: #144, #146. No checks ran. / Reviewed but cannot merge: #150. A review is still required. / 17 in scope. Left alone: 8 in draft, 6 dormant, 6 without a worktree, 2 stacked on another branch." "and names what cannot merge with each reason once, and what it leaves alone"
expect "tab 2 | Coordinator · 2 need you / #6: Fix it? / Start #12? / Click to open the coordinator." "the tab counts the questions and its tooltip carries the full line"
expect "tab ! | Coordinator · swap is full / Machine: swap is full. / Click to open the coordinator." "a machine problem without a question marks it"
expect "tab ! | Coordinator · restarts in 30s / Last start failed: no claude / Click to open the coordinator." "and so does a coordinator that is not running"
expect "tab none | Coordinator / Click to open the coordinator." "and a quiet coordinator shows no count"

echo "== its briefing =="
JS="$WORK/coord-view.js"
cat >"$JS" <<'PAGEJS'
fmtShort = s => Math.round(s) + "s";
STATE = { now: 1000, project: { repo: "acme/rocket" }, features: { merge: true, github: true }, coordinated: [7, 8, 4, 6],
  pulls: [{ number: 7, title: "Seven" }, { number: 8, title: "Eight" }, { number: 4, title: "Four", pr_run: { running: true } }, { number: 6, title: "Six" }] };
const text = html => html.replace(/<[^>]+>/g, " ").replace(/&quot;/g, '"').replace(/\s+/g, " ").replace(/ ([,.])/g, "$1").trim();
const c = {
  merge: true,
  supervisor: { state: "resting", passed_at: 900, heartbeat_at: 1600, held: [{ pr: 9, why: "a staging test is owed" }],
    machine: { problems: [{ text: "swap is full" }] } },
  report: { merge_ready: [7, 8], merge_order: [8, 3, 7], notes: { 7: "Second, after #8.", 5: "Converging." },
    summary: "#3 merged\n- #8 became ready.",
    needs_you: [{ pr: 6, question: "Fix it first? It breaks #8.", options: ["Yes", "No"] }, { pr: null, question: "Start #12?", options: [] }] },
};
console.log("ready", text(coordReady(c)));
console.log("off", text(coordReady({ ...c, merge: false })).includes("Merging is off, so these wait for you"));
console.log("none", JSON.stringify(coordReady({ merge: true, report: {} })));
console.log("way", text(coordUnderWay(c)), "|", [...coordUnderWay(c).matchAll(/cvdot (\w*)/g)].map(m => m[1] || "-").join(","));
console.log("news", text(coordNews(c)), "|", coordNews(c).includes("long"), JSON.stringify(coordNews({})));
const prose = coordNews({ report: { summary: "#3 was merged as you asked. Everything else that is still open waits on the red trunk and nothing can move." } });
console.log("prose", (prose.match(/cvnew"/g) || []).length, prose.includes("cvnews long"));
console.log("status", text(coordStatus(c, 1000)));
console.log("dead", text(coordStatus({ supervisor: { state: "ended", next_spawn_at: 1030, error: "no claude" } }, 1000)));
console.log("unread", text(coordStatus({ supervisor: { error: "gh failed" } }, 1000)));
console.log("facts", text(coordFacts(c)), "|", text(coordFacts({ merge: false })));
const q = t => { const a = coordQuestion(t); return `${a.ask} / ${a.ctx.join(" ")}`; };
console.log("split", q("Both change it. Rebase it? Recommended: yes."), "|", q("It asks three things. Cap it. Drop it."), "|", q("Start #12?"));
const needs = coordNeeds(c);
console.log("asks", (needs.match(/data-coact="tab"/g) || []).length, (needs.match(/data-coact="answer"/g) || []).length, (needs.match(/Recommended/g) || []).length, (needs.match(/data-coown/g) || []).length);
console.log("card", text(needs));
COORD_TAB = coordKey(c.report.needs_you[1]);
console.log("second", text(coordNeeds(c)).includes("Not about one pull request Start #12"));
COORD_TAB = null;
COORD_ANSWERED.set(coordKey(c.report.needs_you[0]), { text: "Yes", after: 0 });
console.log("next", text(coordNeeds(c)).startsWith("Needs you 1 ✓ #6 2 General Not about one pull request"));
COORD_TAB = coordKey(c.report.needs_you[0]);
console.log("answered", text(coordNeeds(c)).includes("✓ You answered: Yes"), coordNeeds(c).includes('data-coact="answer"'));
COORD_TAB = null;
const twin = { report: { needs_you: [{ pr: 7, question: c.report.needs_you[0].question, options: [] }, ...c.report.needs_you] } };
console.log("twin", text(coordNeeds(twin)).startsWith("Needs you 2 "));
c.report.needs_you = c.report.needs_you.slice(1);
console.log("alone", coordNeeds(c).includes('class="tabs"'));
console.log("elsewhere", text(coordNeeds({ report: { needs_you: [{ pr: 6, question: "Fix it?", options: ["Yes"], answered: "Yes" }] } })).endsWith("All answered #6 Six Fix it? ✓ You answered: Yes"));
console.log("answer", JSON.stringify(coordAnswerText({ pr: 8, question: "Fix it first?" }, "Yes", true)));
console.log("plain-answer", JSON.stringify(coordAnswerText({ pr: null, question: "Start #12?" }, "Leave it", false)));
console.log("titles", [{ kind: "pass", woke: ["#7 @abcdef123 conflicts"] }, { kind: "pass", woke: ["a", "b"] }, { kind: "heartbeat", woke: [] },
  { kind: "message", woke: ["hi\nthere"] }, { kind: "message", woke: [coordAnswerText({ pr: 8, question: "Which?\nNow?" }, "Yes", true)] },
  { kind: "start", woke: [] }, { kind: "log", woke: [] }].map(coordPassTitle).join(" | "));
const quiet = at => ({ at, kind: "heartbeat", woke: [], lines: [] });
COORD_LOG = [quiet(995), { at: 990, kind: "message", woke: ["Hold #7.\nUntil Monday."], lines: ["#7 held."] }, quiet(900), quiet(890), { at: 880, kind: "message", woke: ["ok"], lines: [] }];
const passes = coordPasses();
console.log("passes", (passes.match(/cvpass open/g) || []).length, text(passes).includes("Until Monday."), [...text(passes).matchAll(/(A pass|\d passes) with nothing to do/g)].map(m => m[1]).join(","), text(passes).includes("You ok"));
COORD_FOLD.set(990, false); COORD_FOLD.set(880, true);
console.log("folded", (coordPasses().match(/cvpass open/g) || []).length, text(coordPasses()).includes("Until Monday."));
COORD_LOG = [{ at: 800, kind: "start", woke: ["#7 conflicts with dev: rebase it"], lines: [] }];
console.log("fresh-start", text(coordPasses()).includes("#7 conflicts with dev: rebase it"));
COORD_LOG = [{ at: 700, kind: "message", woke: ["Why?"], lines: [], reply: "**Held** for #7.\n\n- one\n- <img src=x onerror=alert(1)>" },
  { at: 690, kind: "message", woke: ["ok"], lines: ["#7 held."] }];
COORD_FOLD.set(690, true);
const replied = coordPasses();
console.log("reply", /cvyou.*cvreply.*cvyou/s.test(replied), (replied.match(/cvreply/g) || []).length, replied.includes("<strong>Held</strong>"),
  replied.includes("<li>one</li>"), replied.includes("<img"), text(replied).includes("Held for #7."));
console.log("chat-refs", replied.includes("<strong>Held</strong> for #7."), coordRef(7).includes('data-mention="7"'));
console.log("scope", coordScopeLine({ in_scope: 4, left_alone: { draft: 2, stacked: 1 } }), "|", coordScopeLine({}) || "none");
console.log("short", text(coordMd("#7 and other/repo#7")));
PAGEJS
OUT=$(page_js "$JS" 2>&1)
expect "ready Ready to merge 2 It merges these itself, one at a time 1 #8 Eight Merge 2 #7 Seven Second, after #8. Merge" "ready pull requests show in the merge order, each with its note"
expect "off true" "with merging off it says they wait for the operator"
expect 'none ""' "and the section goes away when nothing is ready"
expect "way Still under way 4 #9 Cannot merge: a staging test is owed #5 Converging. #4 Four #6 Six Waits on your answer | warn,-,run,warn" "every other pull request it has shows with what it waits on, and a mark for one that runs or waits on the operator"
expect 'news Last pass #3 merged #8 became ready | false ""' "its last pass is one short item per line of its summary"
expect "prose 2 true" "and a summary written as prose shows a sentence each, one under the other"
expect "status resting Last pass 100s ago, next one in 600s or when something changes" "the line over the message box says it rests and when it wakes next"
expect "dead not running Last start failed: no claude. Starts again in 30s" "and when it is down, why and when it starts again"
expect "unread stuck Cannot read pull requests: gh failed" "and that it cannot read GitHub"
expect "facts Merges by itself Swap is full | You merge" "the row under the message box has the merging switch and any machine problem"
expect "split Rebase it? / Both change it. Recommended: yes. | It asks three things. / Cap it. Drop it. | Start #12? / " "a question leads with the sentence that asks, or with its first one when none does, and the rest is its background"
expect "asks 2 2 1 1" "several questions get a tab each, with only the open one's answers, the first marked recommended, and a field for own words"
expect "card Needs you 2 1 #6 2 General #6 Six Fix it first? It breaks #8. 1 Yes Recommended 2 No o ↩ send Keep as a standing ruling Your pick is sent at once" "the first waiting question is open, under the pull request it is about"
expect "second true" "a click on a tab opens its question"
expect "next true" "an answered question stops counting as waiting, and the next one opens"
expect "answered true false" "and its tab shows the answer it was given"
expect "twin true" "the same question about another pull request still waits"
expect "alone false" "a single question has no tabs"
expect "elsewhere true" "an answer sent from another page shows as given"
expect 'answer "Answer to your question on #8: \"Fix it first?\"\nMy answer: Yes\nKeep this as a standing ruling."' "an answer carries its question, and a kept one asks for a standing ruling"
expect 'plain-answer "Answer to your question: \"Start #12?\"\nMy answer: Leave it"' "and one about no pull request says so by naming none"
expect "titles #7 conflicts | 2 changes | Routine check | hi | Answered: Yes | Started | Logged" "each pass is titled by what started it, and an answer by the answer alone"
expect "passes 1 true A pass,2 passes true" "only the newest pass that did something starts open, and passes that did nothing in a row are one line"
expect "folded 1 false" "the reader can fold the newest and open an older one"
expect "fresh-start true" "a start that a change caused lists that change"
expect "reply true 1 true true false true" "a message shows what the coordinator replied under it, as markdown with its HTML escaped, also with no log line, and one without a reply shows none"
expect "chat-refs true true" "free-form replies leave numbers alone while a queue row still links locally"
expect "scope 4 in scope. Left alone: 2 in draft, 1 stacked on another branch. | none" "the tooltip says what it watches and what it leaves alone, and nothing before the first read"
expect "short #7 and other/repo#7" "the board's own pull requests are named by number alone, another repo's in full"

JS="$WORK/coord-act.js"
cat >"$JS" <<'PAGEJS'
const merged = [];
startMerge = () => merged.push(String(PRVIEW));
openPRView = async pr => { PRVIEW = String(pr); };
const c = { merge: true };
STATE = { coordinator: c };
renderCoordView = () => {};
toast = () => {};
postSetting = async () => ({ ok: true, message: "ok" });
(async () => {
  await mergeFromCoordinator("7");
  openPRView = async () => { PRVIEW = "9"; };
  await mergeFromCoordinator("8");
  console.log("merged", merged.join(","));
  await toggleCoordMerging();
  console.log("switched", c.merge);
  postSetting = async () => ({ ok: false, message: "no" });
  await toggleCoordMerging();
  console.log("refused", c.merge);
})();
PAGEJS
OUT=$(page_js "$JS" 2>&1)
expect "merged 7" "Merge merges the pull request it was pressed for, never one the reader opened meanwhile"
expect "switched false" "the merging switch shows the new state as soon as the board takes it"
expect "refused false" "and keeps the old one when the board refuses"

JS="$WORK/coord-keys.js"
cat >"$JS" <<'PAGEJS'
const q = [{ pr: 7, question: "Rebase it?", options: ["Yes", "No"] }, { pr: 8, question: "Rebase it?", options: [] }];
STATE = { coordinator: { report: { needs_you: q } } };
// A redraw put a new question first, so the box typed in moved down one card.
STATE.coordinator.report.needs_you = [{ pr: 9, question: "New?", options: [] }, ...q];
COORD_OWN.set(coordKey(q[1]), "after #7");
const field = i => Object.assign(document.createElement("prompt-field"), { dataset: { coown: String(i) } });
const needs = STATE.coordinator.report.needs_you;
const owns = needs.map((n, i) => field(i));
let sets = 0;
const kept = Object.defineProperty(field(2), "value", { get: () => "after #7", set() { sets++; } });
restoreCoordInputs({ querySelectorAll: () => [...owns, kept] });
console.log("restored", owns.map(o => o.value || "-").join(","), sets);
const drawn = coordNeeds(STATE.coordinator);
console.log("field", drawn.includes(`<prompt-field data-coown="0" data-keep="${esc(coordKey(needs[0]))}"`), !drawn.includes("<label"));
const shot = "/s/drops/1797500002-a1b2c3d4/pasted-2026-12-17-200135.png";
COORD_ANSWERED.set(coordKey(needs[0]), { text: `see ${shot}`, after: 0 });
COORD_TAB = coordKey(needs[0]);
COORD_LOG = [{ at: 1, kind: "message", woke: [`look at ${shot}`], lines: [] }];
console.log("chips", [coordNeeds(STATE.coordinator), coordPasses()].map(html => html.split(`data-file="${shot}"`).length - 1).join(" "));
COORD_ANSWERED.clear(); COORD_TAB = null; COORD_LOG = [];

// Only the board's own view is in front, with no dialog over it.
for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
el("askdim").hidden = true; el("pairdim").hidden = true;
const did = [];
let landed = null;
const waiting = value => ({ value, holdFor(button, go) { landed = go; return true; } });
tellCoordinator = async text => { did.push(`told ${text}`); return true; };
const message = Object.assign(el("cv-msg"), waiting(""));
sendCoordMessage();
const held = !!landed && !did.length;
message.holdFor = () => false;
message.value = "see it";
landed();
console.log("message-waits", held, did.join());

// While a file is on its way, a new report moves the question it belongs to, and then drops it.
renderCoordView = () => {};
const mine = Object.assign(document.createElement("prompt-field"), waiting("mine"), {
  dataset: { coown: "0", keep: coordKey(needs[0]) }, closest: sel => (sel === "#pv-coord" ? mine : null) });
document.querySelector = sel => (sel === "#pv-coord [data-coown]" ? mine : null);
const reported = asks => { did.length = 0; STATE.coordinator.report.needs_you = asks; };
reported(needs);
sendCoordOwn(mine);
landed();
console.log("failed-file", did.length);
reported([{ pr: 10, question: "Newer?", options: [] }, ...needs]);
document.listeners.input.forEach(fn => fn({ target: mine }));
console.log("saved", COORD_TAB === mine.dataset.keep, COORD_OWN.get(mine.dataset.keep), COORD_OWN.has("10|Newer?"));
openCoordAsk(2);
const openTab = landed;
sendCoordOwn(mine);
const sendOwn = landed;
mine.holdFor = () => false;
reported(needs);
openTab();
console.log("tab", COORD_TAB === coordKey(needs[1]));
reported(needs.slice(1));
sendOwn();
const dropped = did.length;
reported([...needs.slice(1), needs[0]]);
sendOwn();
console.log("moved", dropped, did.join().split("\n")[0]);
reported([needs[0], { pr: 11, question: "One\r\nor\rtwo?", options: [] }]);
console.log("line-break", coordAskIndex("11|One\nor\ntwo?"));
reported(needs);
answerCoordinator = (i, text) => did.push(`answer ${i} ${text}`);
const sendMessage = sendCoordMessage;
sendCoordMessage = () => did.push("message");
const opt = k => ({ click: () => did.push(`pick ${k}`) });
const own = { focus: () => did.push("own") };
openCoordAsk = i => did.push(`tab ${i}`);
const card = { dataset: { q: "1" }, querySelector: sel => (sel === "[data-coown]" ? own : (sel.match(/data-opt="(\d)"/) || [])[1] < 2 ? opt(+sel.match(/data-opt="(\d)"/)[1]) : null) };
el("pv-coord").querySelector = sel => (sel === ".cvask" ? card : null);
const page = { dataset: {}, closest: () => null };
const box = { dataset: { coown: "0", keep: coordKey(needs[0]) }, value: "Later", closest: () => true };
const msg = { id: "cv-msg", dataset: {}, closest: () => true };
const press = (key, target = page, extra = {}) => {
  did.length = 0;
  coordKeydown({ key, target, preventDefault() {}, ...extra });
  return did.join(",") || "none";
};
console.log("keys", [press("2"), press("3"), press("o"), press("Enter", box), press("Enter", msg), press("Enter", msg, { shiftKey: true }), press("ArrowRight"), press("ArrowLeft")].join(" | "));
const slow = Object.assign({}, box, waiting(""));
console.log("answer-waits", press("Enter", slow), (slow.value = "with file", slow.holdFor = () => false, landed(), did.join()), press("Enter", box, { shiftKey: true }));
console.log("typing", [press("1", { dataset: {}, closest: () => true }), press("1", page, { metaKey: true }), press("o", box)].join(" | "));
console.log("composing", press("Enter", box, { isComposing: true }), press("Enter", box, { keyCode: 229 }));
el("askdim").hidden = false;
console.log("dialog", press("1"), press("Enter", box));
el("askdim").hidden = true; el("settings").hidden = false;
console.log("behind", press("1"), press("Enter", box));
el("settings").hidden = true; el("pv-coord").hidden = true;
console.log("terminal", press("1"));
(async () => {
  // Lets the message sent above finish.
  await new Promise(done => setTimeout(done));
  const left = [];
  for (const added of [" ", ""]) {
    message.value = "see it";
    tellCoordinator = async () => { message.value += added; return true; };
    await sendMessage();
    left.push(JSON.stringify(message.value));
  }
  console.log("message-left", left.join(" "));
})();
PAGEJS
OUT=$(page_js "$JS" 2>&1)
expect "restored -,-,after #7 0" "a redraw keeps what was typed on each question, and leaves a field that still holds it alone"
expect "field true true" "an own answer is a prompt field kept through a redraw by its question"
expect "chips 1 2" "a file in an answer or a message to the coordinator shows as a chip"
expect "message-waits true told see it" "a message waits for a file on its way, also when it holds nothing else"
expect 'message-left "see it " ""' "a file pasted while a message is sent stays in the box, which is emptied otherwise"
expect "answer-waits none answer 0 with file none" "so does an own answer, and Shift-Enter starts a new line in it"
expect "failed-file 0" "an answer whose file did not arrive is not sent"
expect "saved true mine false" "a file that lands saves the text under the question it was written for, wherever that stands now"
expect "tab true" "a tab picked while a file is on its way opens the question it showed"
expect 'moved 0 told Answer to your question on #9: "New?"' "and the answer goes to its own question after the list shifted, or nowhere once that is gone"
expect "line-break 1" "a question with a carriage return is still found by the key its field reads back"
expect "keys pick 1 | none | own | answer 0 Later | message | none | tab 2 | tab 0" "number keys pick an answer, o goes to own words, Enter sends them or the message, Shift-Enter starts a new line, and the arrows move between questions"
expect "typing none | none | none" "keys typed into a field or with a modifier are left alone"
expect "composing none none" "and an Enter that ends an IME composition sends nothing"
grep -qF '<div class="composefield"><prompt-field id="cv-msg"' "$PKG/web/js/coordinator.js" &&
	pass "the message box is the session composer's own field" ||
	fail "the coordinator's message box is no prompt field, so a pasted file shows as a path"
expect "dialog none none" "nothing is picked or sent while a dialog is open"
expect "behind none none" "or while another view is in front"
expect "terminal none" "or while the terminal shows instead of the briefing"

# The answer's way to `coordinator.tell`: the page's request, then the board's route.
JS="$WORK/coord-tell.js"
cat >"$JS" <<'PAGEJS'
toast = () => {};
let asked = null;
fetch = async (url, options) => { asked = [url.replace(API, ""), JSON.parse(options.body)]; return { ok: true, json: async () => ({ ok: true }) }; };
(async () => {
  const told = await tellCoordinator("x", { pr: 7, question: "Widen it?", text: "Yes" });
  console.log("posted", told, JSON.stringify(asked));
})();
PAGEJS
OUT=$(page_js "$JS" 2>&1)
expect 'posted true ["coordinator/message",{"text":"x","answer":{"pr":7,"question":"Widen it?","text":"Yes"}}]' "the page posts the answer beside the message"

OUT=$(py <<'PY'
from types import SimpleNamespace
from pullman import coordinator, server
told, replies = [], []
coordinator.tell = lambda text, answer=None: told.append((text, answer)) or "sent"
payload = {"text": "x", "answer": {"pr": 7, "question": "Widen it?", "text": "Yes"}}
server.BoardHandler._coordinator_message(SimpleNamespace(_reply=replies.append), payload)
print("routed", told == [("x", payload["answer"])], replies)
PY
)
expect "routed True ['sent']" "and the board hands both to the coordinator"

JS="$WORK/coord-asks.js"
cat >"$JS" <<'PAGEJS'
STATE = makeFixture(false);
FETCHED_AT = Date.now() / 1000;
const repeat = { pr: 405, question: "Keep the redirect?", options: ["Yes"], from_session: true };
const own = { pr: 405, question: "Split #405?", options: ["Yes", "No"], from_session: false };
const general = { pr: null, question: "Swap is full. Stop <b>Docker</b>?", options: ["Yes"], from_session: false };
STATE.coordinator = { report: { needs_you: [own, repeat, general] } };
STATE.todos = [];
const asks = { converge: { stop: "needs-input", questions: ["Keep the redirect?"] }, choosing: { session: "converge", kind: "question", text: "Keep the redirect?" } };
const flows = { asks, answered: { ...asks, choosing: null, converge_session: "running" },
  "main at work": { working: true }, "hosted converge": { converge: { running: true, stage: "converge" } },
  "ready to merge": { review: "ready", gate: "passed" }, gone: {} };
for (const [name, flow] of Object.entries(flows)) {
  WFLOW = { 405: flow };
  console.log(name, coordShown(coordState()).map(n => n.question.split("?")[0]).join(", "));
}
WFLOW = { 405: asks };
renderCoordinator();
console.log("count", el("coord-count").textContent);
const tabs = coordNeeds(coordState());
console.log("tabs", [...tabs.matchAll(/data-coact="tab" data-q="(\d)"><span class="mk">(\d)/g)].map(m => `${m[2]}->${m[1]}`).join(" "));
renderMergeQueue();
const column = () => el("b-needs").innerHTML;
const rows = () => [...column().matchAll(/data-need-coord="([^"]*)"/g)].map(m => m[1]).join(" & ") || "none";
console.log("rows", rows(), "|", (column().match(/data-need-pr="405"/g) || []).length, column().includes("<b>Docker"));
console.log("title", column().includes('<span class="nm">Coordinator</span>'));
el("mqq").value = "settings"; renderMergeQueue();
console.log("search", rows());
el("mqq").value = ""; renderMergeQueue();
console.log("elsewhere", needRow({ ...coordItems()[0], repo: "cursors" }).includes(`data-other-repo="cursors" data-other-view="work=${sessionNames().coordinator}"`));
STATE.coordinator.report.needs_you = [{ ...own, pr: 99999 }];
console.log("off the board", needRow(coordItems()[0]).includes('<span class="nm">Pull request <span class="num">#99999</span></span>'));
STATE.coordinator.report.needs_you = [own, repeat, general];
(async () => {
  let sent = null;
  tellCoordinator = async (text, answer) => { sent = answer; return true; };
  await answerCoordinator(0, "Yes");
  console.log("sent", JSON.stringify(sent));
  console.log("answered", rows(), el("coord-count").textContent);
  const other = { ...STATE, pulls: [], coordinator: { report: { needs_you: [own, { ...general, answered: "Yes" }] } } };
  console.log("other repo", goingOnIn("cursors", { state: other, workflow: {} }).items.map(i => i.need.coord).join(" & "), COORD_ANSWERED.size);
  STATE.content_version = "v1";
  refreshWorkflow = () => {};
  let meanwhile = null;
  for (const status of [200, 304]) {
    fetchWithin = async () => {
      if (meanwhile) await meanwhile();
      return { ok: status === 200, status, headers: { get: () => "tag" }, json: async () => STATE };
    };
    await pollOnce();
    meanwhile = () => answerCoordinator(0, "Yes");
    await pollOnce();
    const sending = `${el("coord-count").textContent} ${rows().includes(coordKey(own))}`;
    meanwhile = null;
    await pollOnce();
    console.log("let go", status, sending, "|", el("coord-count").textContent, rows().includes(coordKey(own)));
  }
  STATE.coordinator.report.needs_you = [{ ...own, answered: "Yes" }, general];
  renderCoordinator();
  const held = el("coord-count").textContent;
  STATE.coordinator.report.needs_you = [own, general];
  renderCoordinator();
  console.log("expired", held, el("coord-count").textContent);
  let opened = 0;
  openCoordinator = () => { opened += 1; };
  const row = { dataset: { needCoord: coordKey(general) } };
  const target = { dataset: {}, closest: sel => (sel === "[data-need-coord]" ? row : null) };
  document.listeners.click.find(fn => String(fn).includes("needCoord"))({ target });
  console.log("click", opened, COORD_TAB === coordKey(general));

  STATE.coordinator.report.needs_you = [own, repeat, general];
  for (const [, id] of FRONT_VIEWS) el(id).hidden = id !== "prview";
  el("askdim").hidden = true; el("pairdim").hidden = true;
  const moved = [];
  openCoordAsk = i => moved.push(i);
  const card = { dataset: { q: "0" } };
  el("pv-coord").querySelector = sel => (sel === ".cvask" ? card : null);
  const press = key => coordKeydown({ key, target: { dataset: {}, closest: () => null }, preventDefault() {} });
  press("ArrowRight");
  card.dataset.q = "2";
  press("ArrowLeft");
  console.log("arrows", moved.join(" "));

  renderMergeQueue = renderPRView = renderAccounts = renderSettings = () => {};
  const counts = [{}, asks].map(flow => {
    applyWorkflow({ workflow: { 405: flow } }, null);
    return el("coord-count").textContent;
  });
  console.log("polled", counts.join(" "));
})();
PAGEJS
OUT=$(page_js "$JS" 2>&1)
expect "asks Split #405, Swap is full. Stop <b>Docker</b>" "a question the pull request's session asks itself is not asked twice, while another on the same pull request stays"
expect "answered Split #405, Swap is full. Stop <b>Docker</b>" "nor while the session works on the answer"
expect "main at work Split #405, Swap is full. Stop <b>Docker</b>" "or while any other of its sessions works"
expect "hosted converge Split #405, Swap is full. Stop <b>Docker</b>" "or a converge runs quietly in its main session"
expect "ready to merge Split #405, Keep the redirect, Swap is full. Stop <b>Docker</b>" "a pull request ready to merge asks nothing itself, so its question shows"
expect "gone Split #405, Keep the redirect, Swap is full. Stop <b>Docker</b>" "and so does one whose session no longer asks"
expect "count 2" "the Coordinator tab counts only what it asks itself"
expect "tabs 1->0 2->2" "each tab keeps its question's place in the report, so an answer goes to the right one"
expect "rows 405|Split #405? & null|Swap is full. Stop &lt;b&gt;Docker&lt;/b&gt;? | 1 false" "Needs you lists the coordinator's own questions, escaped, beside the session's own ask"
expect "title true" "and one about no pull request is titled as the coordinator's"
expect "search 405|Split #405?" "a search leaves out the questions about no pull request"
expect "off the board true" "a question about a pull request no longer on the board still has a title"
expect "elsewhere true" "another repo's question opens that repo's coordinator"
expect "answered null|Swap is full. Stop &lt;b&gt;Docker&lt;/b&gt;? 1" "an answered question leaves the column and the count at once"
expect 'sent {"pr":405,"question":"Split #405?","text":"Yes"}' "the answer goes to the board with the question it answers, for the other pages"
expect "other repo 405|Split #405? 1" "an answer given here hides no other repo's question, and one given on that repo's page does"
expect "expired 1 2" "an answer the board carried and then let go of waits again on the page that sent it"
expect "let go 200 1 false | 2 true" "a poll issued before the send keeps the question answered, and the next one without the answer brings it back"
expect "let go 304 1 false | 2 true" "also when that poll finds the snapshot unchanged"
expect "click 1 true" "a row opens the coordinator on its question"
expect "arrows 2 0" "the arrow keys step over a hidden question"
expect "polled 3 2" "and the count follows what the pull request's session asks at each poll"

JS="$WORK/coord-open.js"
cat >"$JS" <<'PAGEJS'
STATE = makeFixture(false);
FIXTURE_STATE = STATE;
const mounted = [];
mountTerminal = name => mounted.push(name);
closeTerminal = () => {};
const coord = sessionNames().coordinator;
(async () => {
  openWorkSession(coord);
  toggleCoordTerm();
  console.log("terminal", COORD_TERM, mounted.length);
  await openPRView(412);
  openWorkSession(coord);
  console.log("back", COORD_TERM, mounted.length);
  FIXTURE_STATE.coordinator_log = [{ at: 5, kind: "start", woke: [], lines: [] }];
  openWorkSession(coord);
  console.log("reread", COORD_LOG.length, COORD_LOG[0].kind);
  const sup = STATE.coordinator.supervisor;
  const sent = reply => [{ at: now() - 5, kind: "message", woke: ["hi"], lines: [], ...reply }];
  FIXTURE_STATE.coordinator_log = sent({});
  openWorkSession(coord);
  FIXTURE_STATE.coordinator_log = sent({ reply: "there" });
  loadCoordLog(coordState());
  console.log("unchecked", COORD_LOG[0].reply || "none");
  sup.checked_at = (sup.checked_at || 0) + 60;
  loadCoordLog(coordState());
  console.log("checked", COORD_LOG[0].reply);
  FIXTURE_STATE.coordinator_log = [];
  sup.checked_at += 60;
  loadCoordLog(coordState());
  console.log("replied", COORD_LOG.length);
})();
PAGEJS
OUT=$(page_js "$JS" --search '?fixture=1' 2>&1)
expect "terminal true 1" "the coordinator's terminal opens when asked for"
expect "back false 1" "going to a pull request and back opens the coordinator on its briefing again"
expect "reread 1 start" "and opening it reads its passes again, so a start it just made shows"
expect "unchecked none" "a message without a reply is not read for again before the board checks again"
expect "checked there" "but at each check the board makes, so the reply shows soon after the turn ends"
expect "replied 1" "and once it has its reply, a check alone reads nothing again"

echo "== handing one over, and taking it back =="
OUT=$(py <<'PY'
import pathlib, sys, time, types
from pullman import config, drivers, server, snapshot, state, workflow
from pullman.actions import common
from pullman.actions.common import ActionError
from pullman.model import Worktree
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-hand")
board = snapshot.Board(config.load(str(work / "board.toml")))
raw = lambda n, draft: {"number": n, "title": "t", "url": "u", "headRefName": f"b{n}", "headRefOid": f"{n:040d}",
                        "baseRefName": "dev", "isDraft": draft, "mergeable": "MERGEABLE",
                        "updatedAt": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())}
entry = types.SimpleNamespace(value={"pulls": [raw(1, False), raw(2, True), raw(3, False), raw(4, True)]}, error=None, ts=time.time(), stale=False, loading=False)
trees = [Worktree(path=f"/w/{n}", name=str(n), head=f"{n:040d}", branch=f"b{n}") for n in (1, 2, 4)]
github = board._github_panel
board._github_panel = lambda _entry, _trees, now: github(entry, trees, now)
sent = []
handler = types.SimpleNamespace(
    server=types.SimpleNamespace(board=board), _json=lambda status, body: sent.append(body)
)
hand = lambda **payload: server.BoardHandler._hand(handler, payload)
# The memo outlives the test, so each choice shows only because the route drops it.
snapshot.SNAPSHOT_MEMO_SECONDS = 3600
def held():
    return board.snapshot()["coordinated"]
print("default", held())
hand(pr="2", handed=True)
hand(pr="1", handed=False)
print("moved", held(), sent)
hand(pr="2", handed=None)
hand(pr="1", handed=None)
print("dropped", held(), workflow.handed("1"), workflow.handed("2"))
handler.server.drivers = drivers.Drivers()
handler.server.autosend = types.SimpleNamespace(cancel=lambda _subject: None)
handler._pull_worktree = lambda _board, number: pathlib.Path(f"/w/{number}")
handler._reply = lambda result, extra: sent.append(result.message)
def session(pr, action="converge", **fields):
    server.BoardHandler._session(handler, {"pr": pr, "action": action, **fields})
    return sent[-1]
def refuse(*_args, **_kw):
    raise ActionError("busy")
hand(pr="1", handed=False)
server.session_action = refuse
try:
    session("1")
except ActionError:
    print("converge refused", held(), workflow.handed("1"))
server.session_action = lambda _root, payload, **_kw: common.ActionResult(True, 0, payload["action"], ["s"])
session("1", "rebase")
print("rebased", held())
session("1", **{"from": "rocket-coordinator"})
print("converged by the coordinator", held(), workflow.handed("1"))
session("1")
session("2")
print("converged", sorted(held()))
hand(pr="1", handed=False)
print("taken back after", held())
hand(pr="1", handed=None)
hand(pr="2", handed=None)
session("1")
print("converged in scope", held(), workflow.handed("1"))
workflow.set_handed("77", False)
session("77")
session("78")
print("converged unlisted", workflow.handed("77"), workflow.handed("78"))
workflow.directory().chmod(0o500)
print("converged unsaved", session("2"))
workflow.directory().chmod(0o700)
hand(pr="4", handed=True)
def based_on(base):
    entry.value["pulls"][3]["baseRefName"] = base
    board.forget_snapshot()
    return 4 in held()
print("retargeted", [based_on(base) for base in ("feat/parent", "v2-dev", "dev", "feat/parent")])
workflow.directory().chmod(0o500)
try:
    hand(pr="1", handed=False)
    print("unwritten taken")
except ActionError as exc:
    print("unwritten", exc.status, exc)
workflow.directory().chmod(0o700)
(workflow.directory() / "pr-1.json").write_text("[]")
board.forget_snapshot()
print("unreadable", held())
for bad in ({"pr": "1"}, {"pr": "1", "handed": "no"}, {"pr": "x", "handed": True}):
    try:
        hand(**bad)
        print("taken")
    except ActionError as exc:
        print("refused", bad.get("handed", "missing"), exc)
board.close()
PY
)
expect "default [1]" "a pull request up for review with a worktree starts with the coordinator, a draft does not"
expect "moved [2] [{'ok': True, 'handed': True}, {'ok': True, 'handed': False}]" "the operator's choice beats both defaults, and the next poll shows it"
expect "dropped [1] None None" "a null drops the choice, so the defaults hold again"
expect "converge refused [] False" "a converge the board refused hands nothing over"
expect "rebased []" "and neither does another action"
expect "converged by the coordinator [] False" "nor does a converge the coordinator starts, so a take back during its pass holds"
expect "converged [1, 2]" "a converge hands over one that was taken back, and a draft"
expect "taken back after [2]" "and a take back during it still wins"
expect "converged in scope [1] None" "one already in scope keeps the defaults, so drafting it later still takes it out"
expect "converged unlisted True None" "a take back of one the board does not list yet is lifted, and nothing else about it is stored"
expect "converged unsaved converge, but it could not be handed to the coordinator" "a hand over that was not written is said, though the converge runs"
expect "retargeted [False, True, True, False]" "a stacked one that was handed over joins the coordinator only while it targets the trunk or a trunk pattern"
expect "unwritten 500 the choice could not be saved" "a take back that was not written is reported, never taken as done"
expect "unreadable []" "one whose record cannot be read is left alone, since the operator may have taken it back"
expect 'refused missing `handed` must be true, false or null' "a missing choice is refused, so it never drops the stored one"
expect 'refused no `handed` must be true, false or null' "a choice that is none of these is refused"

echo "== the session =="
config $'[coordinator]\nenabled = true\nevery_minutes = 10\nheartbeat_minutes = 120'
OUT=$(py <<'PY'
import json, pathlib, sys
import pullman.actions.claude
from pullman import actions, config, coordinator, sessions, state, todos, workflow
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state")
board = Board(config.load(str(work / "board.toml")))
checkout = pathlib.Path(board.cfg.repo_root)
todos._CHECKOUTS[str(checkout)] = checkout
now = 10_000_000.0
gh = {"present": True, "ok": True}
pulls = [{"number": 7, "state": "OPEN", "base": "dev", "worktree": "/wt", "updated_ts": now,
          "head_sha": "aaaaaaaaaa", "pr_run": {"running": True, "phase": "review"}},
         {"number": 8, "state": "OPEN", "base": "dev", "worktree": "/wt", "updated_ts": now,
          "head_sha": "bbbbbbbbbb"}]
board.snapshot = lambda **_: {"panels": {"github": gh}, "pulls": pulls}
# A healthy machine, so these wake-ups are about pull requests alone.
coordinator.read_machine = lambda: {"pressure": "normal", "swap_gb": 1.0, "disk_free_gb": 500.0}

WORKING = "────\n❯\n────\n  ⏵⏵ bypass permissions on\n⏺ Running"
RESTING = "────\n❯\n────\n  ⏵⏵ bypass permissions on"

class Engine:
    def __init__(self):
        self.up, self.ended, self.view, self.quiet = False, False, "", 0.0
        self.started, self.prompts, self.deliver = [], [], True
    def available(self): return True
    def exists(self, name): return self.up and name == sessions.fixed_name(sessions.COORD_KIND)
    def exited(self, name): return self.ended
    def screen(self, name): return self.view
    def silent_for(self, name): return self.quiet
    def ensure(self, pr, cwd, command, kind):
        name = sessions.session_name(pr, kind)
        fresh = not self.up or self.ended
        if fresh:
            self.started.append((name, cwd, command))
            self.up, self.ended, self.view, self.quiet = True, False, WORKING, 0.0
        return name, fresh
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text, prefix=""):
        self.prompts.append(text)
        return self.deliver

eng = Engine()
def tick(at):
    return coordinator.supervise(board, engine=eng, now=at)

rules = checkout / ".pullman" / "rules" / "coordinator.md"
rules.parent.mkdir(parents=True)
rules.write_text("Name the platform.")
s = tick(now)
name, cwd, command = eng.started[0]
print("start", len(eng.started), name, cwd == checkout, s["step"], s["in_scope"])
brief = actions.claude.brief_file(actions.claude.COORD_BRIEF)
saved = actions.claude._brief(sessions.COORD_KIND)
print("brief", f"--append-system-prompt-file {actions.claude._state_word(saved)}" in command, f"({saved})" in eng.prompts[0])
text = saved.read_text()
print("ruled", text.startswith(brief.read_text().rstrip()), text.endswith("\n\nName the platform.\n"))
rules.unlink()
print("named", f"--name {sessions.fixed_name(sessions.COORD_KIND)}" in command)
print("launch", "#7 converging" in eng.prompts[0], "#8 @bbbbbbbbb not converged yet" in eng.prompts[0],
      "state.json" in eng.prompts[0])
s = tick(now + 60)
print("working", len(eng.started), s["step"])

eng.view, eng.quiet = RESTING, 300.0
s = tick(now + 120)
print("resting-unchanged", s["step"], len(eng.prompts))
pulls[1]["head_sha"] = "cccccccccc"
s = tick(now + 180)
print("changed-too-soon", s["step"], s["pending"])
s = tick(now + 601)
moved = eng.prompts[-1]
print("changed", s["step"], len(eng.prompts), "#8 @ccccccccc" in moved, "#7" not in moved, "1 other" in moved)
s = tick(now + 1300)
print("told", s["step"], s["pending"])
pulls[0]["pr_run"] = {"running": True, "phase": "fix"}
pulls[0]["head_sha"] = "a2a2a2a2a2"
s = tick(now + 1900)
print("converge-progress", s["step"], s["pending"])
pulls[0]["pr_run"] = {"stop": "base-broken"}
s = tick(now + 2000)
print("waits-on-dev", s["step"], s["pending"])
s = tick(now + 601 + 7200)
print("heartbeat", s["step"], "heartbeat" in eng.prompts[-1] or "#7" in eng.prompts[-1])
kinds = [(p["kind"], p["at"] - now, p["woke"]) for p in coordinator.load()["passes"]]
print("recorded", kinds[0][:2], kinds[1][0], kinds[1][2] == [moved.splitlines()[1][2:]], kinds[-1][:2])
print("next-beat", s["heartbeat_at"] - (now + 601 + 7200))

pulls[1]["head_sha"] = "dddddddddd"
eng.deliver = False
s = tick(now + 601 + 7200 + 700)
print("undelivered", s["step"], s["pending"])
eng.deliver = True
s = tick(now + 601 + 7200 + 760)
print("redelivered", s["step"], "#8 @ddddddddd" in eng.prompts[-1])

eng.view = "  ❯ 1. Yes\n    2. No\nEnter to select · Esc to cancel"
pulls[1]["head_sha"] = "eeeeeeeeee"
s = tick(now + 20000)
print("asking", s["state"], s["step"])

gh = {"present": True, "ok": False, "error": "gh failed"}
eng.view = RESTING
s = tick(now + 30000)
print("unreadable", s.get("step"), s["error"])
gh = {"present": True, "ok": True}

eng.ended = True
s = tick(now + 40000)
print("respawn", len(eng.started), s["step"])
eng.ended = True
s = tick(now + 40030)
print("backoff", len(eng.started), s["step"])
PY
)
expect "start 1 rocket-coordinator True spawn 2" "the coordinator starts in the main checkout on the first tick"
expect "brief True True" "briefed by its file as a system prompt, so a compaction keeps it"
expect "ruled True True" "which is the built-in brief followed by the repo's extra rules"

# The board's messages point the session at these sections of the default brief.
for section in Machine Merging; do
	grep -qx "## $section" "$PKG/prompts/coordinator.md" && pass "the brief has the $section section its messages name" || fail "the brief lacks a $section section"
done
grep -q "Delete a pull request's entry once it leaves scope" "$PKG/prompts/coordinator.md" && pass "the brief keeps state.json to the pull requests in scope" || fail "the brief never says to drop a pull request from state.json"
grep -qF '"from": "<your session name>"' "$PKG/prompts/coordinator.md" && pass "the brief has the coordinator name itself in its requests" || fail "the brief never has the coordinator send its session name"
# The coordinator hands branch work to each pull request's session and never does it itself.
grep -q "Never change a branch yourself" "$PKG/prompts/coordinator.md" && ! grep -qiE "rebase it yourself|^- \*\*.*: push " "$PKG/prompts/coordinator.md" && pass "the brief forbids the coordinator to rebase or push a branch itself" || fail "the brief lets the coordinator change a branch itself"
expect "named True" "under the name other sessions reply to, never one Claude derives per start"
expect "launch True True True" "and its first pass carries every line the board read, and points at state.json"
expect "working 1 wait" "a working coordinator is never started again or interrupted"
expect "resting-unchanged wait 1" "a resting coordinator with nothing changed is left alone"
expect "changed-too-soon wait 1" "a change is held until the cadence allows a pass"
expect "changed pass 2 True True True" "then told as only the line that moved"
expect "told wait 0" "and told once"
expect "converge-progress wait 0" "a converge moving on wakes nobody"
expect "waits-on-dev wait 0" "nor does one parking on a red dev, which the board restarts itself"
expect "heartbeat pass True" "with nothing changed it still gets a heartbeat"
expect "recorded ('start', 0.0) pass True ('heartbeat', 7801.0)" "each pass is recorded with what woke it, so its log lines can be filed under it"
expect "next-beat 86400.0" "and the next heartbeat is a day off after one that told nothing new"
expect "undelivered pass 1" "a pass that did not reach it is not counted as told"
expect "redelivered pass True" "and is told on the next tick"
expect "asking asking wait" "a coordinator showing a menu is left for a person"
expect "unreadable None gh failed" "a failed GitHub read is never taken for every pull request leaving"
expect "respawn 2 spawn" "a coordinator that died is started again"
expect "backoff 2 backoff" "after a delay, so a crash loop cannot fork a session per tick"

echo "== the machine =="
OUT=$(py <<'PY'
import dataclasses, pathlib, sys
from pullman import config, coordinator, sessions, state
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-machine")
board = Board(config.load(str(work / "board.toml")))
now = 20_000_000.0
gh = {"present": True, "ok": True}
pulls = [{"number": 7, "state": "OPEN", "base": "dev", "worktree": "/wt", "updated_ts": now, "head_sha": "a" * 10}]
board.snapshot = lambda **_: {"panels": {"github": gh}, "pulls": pulls}
reading = {"pressure": "normal", "swap_gb": 1.0, "disk_free_gb": 500.0}
reads = []
def read():
    reads.append(1)
    return dict(reading)
coordinator.read_machine = read

class Engine:
    def __init__(self): self.prompts = []
    def available(self): return True
    def exists(self, name): return True
    def exited(self, name): return False
    def screen(self, name): return "────\n❯\n────\n  ⏵⏵ bypass permissions on"
    def silent_for(self, name): return 999.0
    def send_prompt(self, name, text, prefix=""): self.prompts.append(text); return True
eng = Engine()
def tick(at): return coordinator.supervise(board, engine=eng, now=at)

s = tick(now)
print("first", s["step"], s["machine"]["problems"], len(reads), "needs attention" in eng.prompts[-1])
reading["disk_free_gb"] = 12.0
told = len(eng.prompts)
s = tick(now + 1200)
print("live", s["step"], len(reads), [p["key"] for p in s["machine"]["problems"]], len(eng.prompts) - told)
s = tick(now + 3600)
print("disk", s["step"], "only 12 GB free on disk" in eng.prompts[-1], "machine pass" in eng.prompts[-1])
s = tick(now + 7200)
print("once", s["step"], [p["text"] for p in s["machine"]["problems"]])
reading.update(pressure="critical", swap_gb=30.0)
s = tick(now + 10800)
told = eng.prompts[-1]
print("worse", s["step"], "memory pressure is critical" in told, "swap holds 30.0 GB" in told, "12 GB" in told)
reading.update(pressure="normal", swap_gb=1.0, disk_free_gb=500.0)
s = tick(now + 14400)
print("cleared", s["step"], s["machine"]["problems"])
reading["disk_free_gb"] = 9.0
s = tick(now + 18000)
print("again", s["step"], "9 GB" in eng.prompts[-1], "heartbeat" in eng.prompts[-1])
s = tick(now + 25200)
print("quiet", s["step"])
s = tick(now + 104400)
print("daily", s["step"], "9 GB" in eng.prompts[-1])
reading["disk_free_gb"] = 500.0
s = tick(now + 108000)
print("gone", s["step"], s["machine"]["problems"])
reading["disk_free_gb"] = 9.0
s = tick(now + 111600)
print("next-day", s["step"], "only 9 GB free on disk" in eng.prompts[-1])
s = tick(now + 118800)
print("rearmed", s["step"], "heartbeat" in eng.prompts[-1])

held = coordinator.load()
held["machine_told"] = ["disk"]
coordinator.store(held)
s = tick(now + 119400)
print("old-record", s["step"], coordinator.load()["machine_told"])

plain = board.cfg
board.cfg = dataclasses.replace(plain, coordinator=dataclasses.replace(plain.coordinator, merge=True))
pulls[0].update(pr_run={"verdict": "READY"}, bucket="green")
s = tick(now + 120000)
print("ready", s["step"], "#7 @aaaaaaaaa merge-ready" in eng.prompts[-1])
s = tick(now + 127200)
s = tick(now + 134400)
print("queue", s["step"], "heartbeat" in eng.prompts[-1])
board.cfg = plain
s = tick(now + 141600)
print("not-merging", s["step"])

gh = {"present": True, "ok": False, "error": "gh failed"}
reading["swap_gb"] = 40.0
s = tick(now + 145200)
print("github-down", s["error"], [p["key"] for p in s["machine"]["problems"]])
PY
)
expect "first pass [] 1 False" "a healthy machine adds nothing to a pass"
expect "live wait 2 ['disk'] 0" "the button reads the machine every tick, the session is not woken before the hour"
expect "disk pass True True" "low disk wakes the coordinator with the problem, though no pull request changed"
expect "once wait ['only 12 GB free on disk']" "and is told once while it lasts, the button carrying it meanwhile"
expect "worse pass True True False" "pressure turning critical and swap filling are told, and only they"
expect "cleared wait []" "a problem that clears leaves the button"
expect "again pass False True" "back within the day it is not told again, so a problem that comes and goes wakes nobody"
expect "quiet wait" "a second heartbeat with nothing new in between waits"
expect "daily pass False" "a day, and a problem that stood all along is still told once"
expect "gone wait []" "a problem gone a day after it was told is forgotten"
expect "next-day pass True" "so its return is told again"
expect "rearmed pass True" "and a pass that told something brings the heartbeat back to its cadence"
expect "old-record wait {'disk': 0.0}" "a record that kept told problems as a bare list still loads"
expect "ready pass True" "a pull request turning merge-ready is told"
expect "queue pass True" "while merging is on and one is merge-ready the heartbeat keeps its cadence, since entering the merge queue changes no line"
expect "not-merging wait" "and waits the day again once the session may not merge"
expect "github-down gh failed ['swap', 'disk']" "a failed GitHub read never stops the machine check"

echo "== starting it from the button =="
OUT=$(py <<'PY'
import pathlib, sys
import pullman.actions.claude
import pullman.actions.common
import pullman.actions.work
from pullman import actions, coordinator, sessions, state, todos, workflow
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-button")
home = work / "home-checkout"; home.mkdir(parents=True, exist_ok=True)
todos._CHECKOUTS[str(home)] = home
class Engine:
    def __init__(self): self.calls, self.up, self.prompts, self.killed, self.lands = [], set(), [], [], True
    def available(self): return True
    def ensure(self, pr, cwd, command, kind):
        name = sessions.session_name(pr, kind); started = name not in self.up
        self.up.add(name); self.calls.append(("ensure", command)); return name, started
    def restart(self, pr, cwd, command, kind):
        name = sessions.session_name(pr, kind); self.up.add(name)
        self.calls.append(("restart", command)); return name
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text, prefix=""): self.prompts.append(text); return self.lands
    def kill(self, name): self.killed.append(name); self.up.discard(name)
e = Engine()
first, started = actions.work.start_coordinator(home, "go", model="sonnet", engine=e)
cid = workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND)
print("first", first.message, started, e.prompts, "--model sonnet" in e.calls[-1][1])
path = actions.claude._conversation_path(home, cid)
path.parent.mkdir(parents=True, exist_ok=True); path.write_text("{}\n")
e.up.clear()
actions.work.start_coordinator(home, "go again", engine=e)
print("resumed", f"--resume {cid}" in e.calls[-1][1], e.prompts[-1])
opened, started = actions.work.start_coordinator(home, "never typed", engine=e)
print("open", opened.message, started, len(e.prompts))
_, started = actions.work.start_coordinator(home, "fresh go", fresh=True, engine=e)
print("fresh", e.calls[-1][0], started, cid in workflow.superseded_ids(sessions.COORD_ID, sessions.COORD_KIND), e.prompts[-1])
passes = lambda: [p["kind"] for p in coordinator.load().get("passes") or []]
e.up.clear()
coordinator.open_session(home, "opened", engine=e)
started = passes()
coordinator.open_session(home, "never typed", engine=e)
running = passes()
coordinator.open_session(home, "fresh opened", fresh=True, engine=e)
print("recorded", started, running, passes())
print("name", sessions.parse_name(sessions.fixed_name(sessions.COORD_KIND)), sessions.parse_name("rocket-pr-7-coordinator"))
e.up.clear(); e.lands = False
try:
    actions.work.start_coordinator(home, "lost", engine=e)
    print("lost", "no error")
except actions.common.ActionError:
    print("lost", e.killed == [sessions.fixed_name(sessions.COORD_KIND)], sessions.fixed_name(sessions.COORD_KIND) not in e.up)
PY
)
expect "first coordinator started, running a pass True ['go'] True" "the button starts it with a pass, on the configured model"
expect "resumed True go again" "brought back after it stopped, it resumes its conversation"
expect "open coordinator open False 2" "pressing it while it runs only opens it, and types nothing"
expect "fresh restart True True fresh go" "a fresh conversation replaces it, and the old one stays recorded"
expect "recorded ['start'] ['start'] ['start', 'start']" "opening it records a start pass only when that started it, never for one already running"
expect "name ('coordinator', 'coordinator') None" "its name is its own, outside every pull request's namespace"
expect "lost True True" "a start whose first pass never lands is ended, so the next tick starts it again rather than reading a bare shell as at work"

echo "== a full conversation starts fresh =="
config '[coordinator]
enabled = true
fresh_above_tokens = 1000
fresh_when_idle_tokens = 500'
OUT=$(py <<'PY'
import json, os, pathlib, sys
from pullman import config, conversations, coordinator, sessions, state, workflow
from pullman.snapshot import Board
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-fresh")
board = Board(config.load(str(work / "board.toml")))
now = 30_000_000.0
pulls = [{"number": 8, "state": "OPEN", "base": "dev", "worktree": "/wt", "updated_ts": now, "head_sha": "a" * 10}]
board.snapshot = lambda **_: {"panels": {"github": {"present": True, "ok": True}}, "pulls": pulls}
coordinator.read_machine = lambda: {"pressure": "normal", "swap_gb": 1.0, "disk_free_gb": 500.0}

class Engine:
    def __init__(self): self.calls, self.prompts, self.up = [], [], False
    def available(self): return True
    def exists(self, name): return self.up
    def exited(self, name): return False
    def screen(self, name): return "────\n❯\n────\n  ⏵⏵ bypass permissions on"
    def silent_for(self, name): return 999.0
    def ensure(self, pr, cwd, command, kind):
        started = not self.up
        self.up = True
        self.calls.append("ensure")
        return sessions.session_name(pr, kind), started
    def restart(self, pr, cwd, command, kind):
        self.up = True
        self.calls.append("restart")
        return sessions.session_name(pr, kind)
    def wait_until_ready(self, name, timeout): return True
    def send_prompt(self, name, text, prefix=""): self.prompts.append(text); return True
eng = Engine()

heads = iter("bcdefghijkl")

def holds(tokens, at, *, silent=60.0, agent=None, sidechain=None):
    """Gives the conversation this much context, last written `silent` seconds before the pass at `at`."""
    cid = workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND)
    path = conversations.PROJECTS_DIR / "-checkout" / f"{cid}.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    reply = {"type": "assistant", "message": {"usage": {
        "input_tokens": 10, "cache_read_input_tokens": tokens - 10, "cache_creation_input_tokens": 0}}}
    rows = [{"type": "user", "message": {"content": "go"}}, reply]
    if sidechain is not None:
        rows.append({"type": "assistant", "isSidechain": True,
                     "message": {"usage": {"input_tokens": sidechain}}})
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
    os.utime(path, (at - silent, at - silent))
    sub = path.parent / cid / "subagents" / "agent.jsonl"
    sub.unlink(missing_ok=True)
    if agent is not None:
        sub.parent.mkdir(parents=True, exist_ok=True)
        sub.write_text("{}\n")
        os.utime(sub, (at - agent, at - agent))
    return cid

def wake(at, tokens, **how):
    """A pass at `at` for a pushed head, on a conversation holding `tokens`."""
    cid = holds(tokens, at, **how)
    pulls[0]["head_sha"] = next(heads) * 10
    s = coordinator.supervise(board, engine=eng, now=at)
    return s["step"], eng.calls.count("restart"), workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND) != cid

coordinator.supervise(board, engine=eng, now=now)
first = holds(600, now)
print("measured", conversations.context_tokens(first), conversations.context_tokens("no-such-id"))
print("small", *wake(now + 1900, 600), eng.calls, len(eng.prompts))
print("silent-small", *wake(now + 3800, 400, silent=7200.0))
print("delegating", *wake(now + 5700, 600, silent=7200.0, agent=60.0))
print("silent", *wake(now + 7600, 600, silent=3601.0),
      first in workflow.superseded_ids(sessions.COORD_ID, sessions.COORD_KIND),
      "#8 @eeeeeeeee" in eng.prompts[-1], "Run a pass now" in eng.prompts[-1])
print("not-a-spawn", len(coordinator.load().get("spawns") or []))
last = coordinator.load()["passes"][-1]
print("fresh-woke", last["kind"], last["woke"])
s = coordinator.supervise(board, engine=eng, now=now + 7660)
print("told", s["step"], s["pending"])
print("costly-start", *wake(now + 9500, 900, silent=7200.0), coordinator.load().get("floor"))
print("not-grown", *wake(now + 11400, 1200, silent=7200.0))
rules = pathlib.Path(board.cfg.repo_root) / ".pullman/rules/coordinator.md"
rules.parent.mkdir(parents=True, exist_ok=True)
rules.write_bytes(b"\xff")
before = coordinator.load()
print("rules-bad", *wake(now + 13300, 1500, sidechain=5), "extra rules" in coordinator.load()["error"],
      all(coordinator.load()[key] == before[key] for key in ("told", "passed_at", "floor")))
rules.unlink()
full = holds(1500, now + 13360, sidechain=5)
s = coordinator.supervise(board, engine=eng, now=now + 13360)
print("full", s["step"], eng.calls.count("restart"),
      workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND) != full, s["error"],
      coordinator.load()["passes"][-1]["woke"])
eng.up = False
print("died-small", *wake(now + 20000, 400, silent=7200.0)[:2], eng.calls[-1])
eng.up = False
rules.write_bytes(b"\xff")
before = coordinator.load()
print("died-rules-bad", *wake(now + 30000, 900, silent=7200.0)[:2], "extra rules" in coordinator.load()["error"],
      len(coordinator.load()["spawns"]), before["floor"],
      all(coordinator.load()[key] == before[key] for key in ("told", "passed_at", "floor")))
rules.unlink()
holds(900, now + 30060, silent=7200.0)
s = coordinator.supervise(board, engine=eng, now=now + 30060)
print("died-large", s["step"], eng.calls.count("restart"), eng.calls[-1], len(coordinator.load()["spawns"]),
      s["error"], "#8 @jjjjjjjjj" in coordinator.load()["told"]["8"])
eng.up = False
rules.write_bytes(b"\xff")
print("died-again", wake(now + 40000, 400)[0], "extra rules" in coordinator.load()["error"])
rules.unlink()
eng.up = True
print("error-over", *wake(now + 41900, 400), board.coordinator_status["error"])
PY
)
expect "measured 600 None" "the context is read from the last reply, and a missing conversation says nothing"
expect "small pass 0 False ['ensure'] 2" "a conversation under the limit is woken in place"
expect "silent-small pass 0 False" "so is one silent past the hour but under the idle limit"
expect "delegating pass 0 False" "and one whose background agent wrote a minute ago"
expect "silent pass 1 True True True True" "silent for an hour and past the idle limit, the next wake starts a fresh conversation, with every line"
expect "not-a-spawn 1" "a fresh start owes no backoff, since nothing died"
expect "fresh-woke start ['#8 @eeeeeeeee not converged yet']" "and is recorded with the changes that woke it, so they still show among its passes"
expect "told wait 0" "and the fresh session is not told the same lines again"
expect "costly-start pass 1 False 900.0" "a fresh conversation already past the idle limit at its first pass is kept, and measured"
expect "not-grown pass 1 False" "and kept past both limits until it has grown by half"
expect "rules-bad pass 1 False True True" "rules that cannot be read are the status's error, and the change stays untold"
expect "full pass 2 True None ['#8 @hhhhhhhhhh not converged yet']" "then replaced with that change once they can, and a sidechain's usage never counts"
expect "died-small spawn 2 ensure" "a session that died resumes a conversation a pass would keep"
expect "died-rules-bad spawn 2 True 1 400.0 True" "unreadable rules stop its respawn, which still counts, and leave the change untold and the conversation's measured size alone"
expect "died-large spawn 3 restart 2 None True" "and starts fresh on one a pass would replace once they can be read, still counted as a spawn"
expect "died-again spawn True" "a later respawn reports unreadable rules again"
expect "error-over pass 3 False None" "and a pass that reaches the session clears that error"

echo "== its report =="
OUT=$(py <<'PY'
import json, pathlib, sys, time
from pullman import conversations, coordinator, sessions, state, workflow
work = pathlib.Path(sys.argv[1])
state.adopt(work / "state-report")
print("none", coordinator.read_report())
coordinator.directory().mkdir(parents=True, exist_ok=True)
(coordinator.directory() / coordinator.REPORT).write_text(json.dumps({
    "at": 5, "merge_ready": [8002, "x", True, 7990], "merge_order": [7990, 8002],
    "needs_you": [{"pr": 8011, "question": "Widen it?", "options": ["Yes", " ", 3, "No", "c", "d", "e"], "from_session": True},
                  {"question": "Lane cap?", "options": "Yes", "from_session": "no"}, {"pr": 1}, "junk"],
    "notes": {"8002": "Goes first.", "x": "junk", "7990": 4, "8011": " "},
    "summary": 3}))
r = coordinator.read_report()
filtered = coordinator.read_report({7990})
assert filtered["merge_ready"] == [7990] and filtered["merge_order"] == [7990], filtered
print("report", r["at"], r["merge_ready"], r["merge_order"], r["needs_you"], repr(r["summary"]))
print("notes", r["notes"])
from pullman.actions import common
class Engine:
    lands = True
    def exists(self, name): return True
    def exited(self, name): return False
    def screen(self, name): return "────\n❯\n────\n  ⏵⏵ bypass permissions on"
    def silent_for(self, name): return 600.0
    def send_prompt(self, name, text, prefix=""): return self.lands
def answer(lands=True, **given):
    engine = Engine(); engine.lands = lands
    try:
        coordinator.tell(f"My answer: {given.get('text')}", engine=engine, answer=given)
    except common.ActionError as exc:
        return exc.status
def answered():
    return [n.get("answered") for n in coordinator.read_report()["needs_you"]]
def ask(*needs):
    (coordinator.directory() / coordinator.REPORT).write_text(json.dumps({"needs_you": needs}))
one, two = {"pr": 7, "question": "Widen it?"}, {"pr": None, "question": "Widen it?"}
ask(one, two)
print("lost", answer(lands=False, **one, text="Yes"), answer(**one), answer(pr="7", question="Widen it?", text="Yes"), answered())
answer(**one, text=" Yes ")
print("answered", answered(), answered())
ask(two)
coordinator.read_report()
ask(one, two)
print("asked again", answered(), coordinator._answers())

# An answer holds its question back until the turn that read it ended, or it was lost.
OLD, NEW = (f"{n}0000000-0000-4000-8000-000000000000" for n in "89")
typed = lambda text: {"type": "user", "message": {"content": text}}
said = lambda text, stop="end_turn": {"type": "assistant", "message": {"content": [{"type": "text", "text": text}], "stop_reason": stop}}
def write(*rows):
    path = conversations.PROJECTS_DIR / "-checkout" / f"{OLD}.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in rows))
def started(at):
    memory = coordinator.load()
    coordinator.remember_pass(memory, at, "start")
    coordinator.store(memory)
talks = lambda cid: workflow.set_claude_id(sessions.COORD_ID, sessions.COORD_KIND, cid)
ask(one)
talks(OLD)
started(time.time() - 60)
answer(**one, text="Why?")
write(typed("A pass"), said("Pass done."))
unread = answered()
write(typed("A pass"), said("Pass done."), typed("My answer: Why?"), said("looking", "tool_use"))
print("unread", unread, "reading", answered())
write(typed("A pass"), said("Pass done."), typed("My answer: Why?"), said("Because it is wide."))
print("read", answered(), coordinator._answers())
failed = {**said("API Error: 500", "stop_sequence"), "isApiErrorMessage": True}
stopped = typed([{"type": "text", "text": "[Request interrupted by user for tool use]"}])
for text, last in ("Later", typed("Next pass")), ("Soon", said("")), ("Never", failed), ("Stop", stopped):
    answer(**one, text=text)
    rows = [typed(f"My answer: {text}"), said("", "tool_use")]
    write(*rows)
    held = answered()
    write(*rows, last)
    print("wordless", held, answered())
answer(**one, text="Maybe")
held = answered()
talks(NEW)
print("replaced", held, answered())
answer(**one, text="No")
held = answered()
started(time.time() + 1)
print("restarted", held, answered())
(coordinator.directory() / coordinator.REPORT).write_text("[1, 2]")
print("not-a-report", coordinator.read_report())
PY
)
expect "none None" "no report yet reads as none"
expect "report 5.0 [8002, 7990] [7990, 8002] [{'pr': 8011, 'question': 'Widen it?', 'options': ['Yes', 'No', 'c', 'd'], 'from_session': True}, {'pr': None, 'question': 'Lane cap?', 'options': [], 'from_session': False}] ''" "a report keeps only fields of the right shape, and at most four answers to a question"
expect "notes {'8002': 'Goes first.'}" "and a note only for a pull request number that says something"
expect "lost 502 400 400 [None, None]" "an answer that never landed, or names no question or text, is not recorded"
expect "answered ['Yes', None] ['Yes', None]" "an answer shows on its question for every page, and not on the same words about something else"
expect "asked again [None, None] []" "and is forgotten once the report drops the question, so one asked again waits"
expect "unread ['Why?'] reading ['Why?']" "an answer holds while the coordinator has not read it, or its turn still runs"
expect "read [None] []" "a question kept after the turn that read its answer waits again"
expect "wordless ['Later'] [None]" "also when that turn ended without words"
expect "wordless ['Soon'] [None]" "before anything else is typed"
expect "wordless ['Never'] [None]" "or when an API error ended it"
expect "wordless ['Stop'] [None]" "or the reader interrupted it"
expect "replaced ['Maybe'] [None]" "so does one whose answer went to a conversation since replaced"
expect "restarted ['No'] [None]" "or was sent before the session started again"
expect "not-a-report None" "and a file that is not one is no report"

# The session name depends on the board, so the first message gives it.
OUT=$(py <<'PY'
import pathlib, sys
from pullman import coordinator, state
state.adopt(pathlib.Path(sys.argv[1]) / "state-name")
print("Your session name: rocket-coordinator." in coordinator.launch_message({}, pathlib.Path("/x")))
PY
)
[ "$OUT" = True ] && pass "the coordinator is told its own session name" || fail "coordinator name: $OUT"

# Every pass carries the merge switch, so turning it off holds the very next pass back.
OUT=$(py <<'PY'
import pathlib, sys
from pullman import coordinator, state
state.adopt(pathlib.Path(sys.argv[1]) / "state-merge")
for merge in (False, True):
    launch = coordinator.MERGING in coordinator.launch_message({}, pathlib.Path("/x"), merge=merge)
    passed = coordinator.MERGING in coordinator.pass_message(["#1 @abc merge-ready"], 1, merge=merge)
    print("merging", merge, launch, passed)
PY
)
expect "merging False False False" "a pass is never told merging is on while it is off"
expect "merging True True True" "and the launch and every pass are told while it is on"

# A conversation resumed from an older brief, or a project's own brief, may not know these fields.
OUT=$(py <<'PY'
import pathlib, sys
from pullman import coordinator, state
state.adopt(pathlib.Path(sys.argv[1]) / "state-fields")
messages = {
    "launch": coordinator.launch_message({}, pathlib.Path("/x")),
    "changed": coordinator.pass_message(["#1 @abc merge-ready"], 1),
    "heartbeat": coordinator.pass_message([], 1),
    "machine": coordinator.pass_message([], 1, ["swap is full"]),
}
for kind, text in messages.items():
    named = '"from": "rocket-coordinator"' in text
    short = "`summary` is one line" in text
    print("fields", kind, '"options"' in text, '"notes"' in text, named, short)
PY
)
for kind in launch changed heartbeat machine; do
	expect "fields $kind True True True True" "the $kind message asks for answers to each question, a note per pull request, the session name in each request and a short summary"
done

echo "== the merging switch =="
OUT=$(py <<'PY'
import pathlib, sys
from types import SimpleNamespace
from pullman import coordinator, settings, state
from pullman.actions import common, preferences
state.adopt(pathlib.Path(sys.argv[1]) / "state-switch")
on, off = SimpleNamespace(merge=True), SimpleNamespace(merge=False)
print("config", coordinator.merging(on), coordinator.merging(off))
print("off", preferences.settings_action({"coordinator_merge": False}).message, coordinator.merging(on))
preferences.settings_action({"coordinator_merge": True})
print("on", coordinator.merging(off))
try:
    preferences.settings_action({"coordinator_merge": "yes"})
except common.ActionError as exc:
    print("refused", exc, settings.coordinator_merge())
PY
)
expect "config True False" "without a choice the config decides whether the coordinator merges"
expect "off the coordinator leaves merging to you from its next pass False" "switched off, it stops merging even where the config says to"
expect "on True" "and switched on, it merges where the config does not"
expect "refused coordinator_merge must be true or false True" "a switch that is not true or false is refused and keeps the last choice"

echo "== what it did =="
OUT=$(py <<'PY'
import json, pathlib, sys
from datetime import datetime, timezone
from pullman import coordinator, sessions, state
from pullman.actions import common
state.adopt(pathlib.Path(sys.argv[1]) / "state-log")
print("empty", coordinator.read_log())
d = coordinator.directory(); d.mkdir(parents=True, exist_ok=True)
iso = lambda t: datetime.fromtimestamp(t, timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
memory = {}
coordinator.remember_pass(memory, 2000.4, "pass", ["#7 conflicts with dev: rebase it"])
coordinator.remember_pass(memory, 3000.0, "heartbeat")
coordinator.store(memory)
(d / coordinator.LOG).write_text(
    f"{iso(900)} #4 closed, dropped\n"
    f"{iso(1000)} #5 merged, dropped\n"
    f"{iso(2000)} #7 rebase started\n"
    f"{iso(2010)} #7 rebased and pushed\n  backup kept\n"
    f"{iso(2020)} #7 converge restarted\n"
    f"{iso(3500)} #8 merge-ready\n")
for kind, at, woke, lines in [(p["kind"], p["at"], p["woke"], p["lines"]) for p in coordinator.read_log()]:
    print("pass", kind, int(at), woke, lines)

class Engine:
    def __init__(self, view, lands=True): self.view, self.lands, self.sent = view, lands, []
    def exists(self, name): return self.view is not None
    def exited(self, name): return False
    def screen(self, name): return self.view
    def silent_for(self, name): return 600.0
    def send_prompt(self, name, text, prefix=""): self.sent.append((name, text)); return self.lands
RESTING = "────\n❯\n────\n  ⏵⏵ bypass permissions on"
MENU = "  ❯ 1. Yes\n    2. No\nEnter to select · Esc to cancel"
e = Engine(RESTING)
print("told", coordinator.tell("  Hold #8.  ", engine=e, now=3600.0).message, e.sent)
log = coordinator.read_log()
print("message", log[0]["kind"], log[0]["woke"], log[1]["kind"], log[1]["lines"])
for label, engine, text in (("blank", Engine(RESTING), " "), ("absent", Engine(None), "hi"),
                            ("menu", Engine(MENU), "hi"), ("lost", Engine(RESTING, lands=False), "hi")):
    try:
        coordinator.tell(text, engine=engine, now=3700.0)
        print(label, "sent")
    except common.ActionError as exc:
        print(label, exc.status, exc, len(coordinator._messages()))
for n in range(30):
    coordinator.tell(f"m{n}", engine=Engine(RESTING), now=4000.0 + n)
kept = coordinator._messages()
print("kept", len(kept), kept[-1]["woke"])

# What it replied: the end of the turn that read each message, from its own conversation.
from pullman import conversations, workflow
state.adopt(pathlib.Path(sys.argv[1]) / "state-replies")
OLD, NEW = (f"{n}0000000-0000-4000-8000-000000000000" for n in "67")
typed = lambda text: {"type": "user", "message": {"content": text}}
queued = lambda text: {"type": "attachment", "attachment": {"type": "queued_command", "commandMode": "prompt", "prompt": text}}
said = lambda text, stop="end_turn": {"type": "assistant", "message": {"content": [{"type": "text", "text": text}], "stop_reason": stop}}
def write(cid, *rows):
    path = conversations.PROJECTS_DIR / "-checkout" / f"{cid}.jsonl"
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(json.dumps(r) + "\n" for r in rows) + '{"type": "user", "mess')
    return path
def replies():
    log = [p for p in reversed(coordinator.read_log()) if p["kind"] == "message"]
    return [p.get("reply") for p in log], any("cid" in p for p in log)
ANSWER = 'Answer to your question on #7: "Rebase it?"\nMy answer: yes'
LONG = "\n".join(f"line {n} of a long message" for n in range(12))
tell = lambda text, at: coordinator.tell(text, engine=Engine(RESTING), now=at)
tell("Before the board kept conversations", 100.0)
print("unknown", replies())
workflow.set_claude_id(sessions.COORD_ID, sessions.COORD_KIND, OLD)
for at, text in enumerate(("Why is #7 stuck?", ANSWER, "ok", "ok", LONG, "joined one", "joined two", "joined one", "quiet")):
    tell(text, 200.0 + at)
print("no transcript", replies()[0])
old = write(OLD,
    typed("Before the board kept conversations"), said("Legacy reply."),
    typed("#7 conflicts with dev: rebase it"), said("Pass done."),
    typed("Why is #7 stuck?"), said("checking", "tool_use"), queued(ANSWER), said("It waits on a **build slot**."),
    typed("ok"), said("First ok."), typed("ok"), said("Second ok."),
    typed(f'\n\n<pasted_content id="12">\n{LONG}\n</pasted_content id="12">\n'), said("Long read."),
    typed("joined one\njoined two"), said("Both read."), typed("joined one"), said("One again."),
    typed("quiet"), said("", "tool_use"), typed("after quiet"), said("After quiet."))
workflow.set_claude_id(sessions.COORD_ID, sessions.COORD_KIND, NEW)
tell("Still there?", 300.0)
write(NEW, typed("Still there?"), said("looking", "tool_use"))
print("found", replies())
write(NEW, typed("Still there?"), said("looking", "tool_use"), said("Yes, here."))
print("ended", replies()[0][-1])
old.unlink()
print("gone", replies()[0])
PY
)
expect "empty []" "with no log and no passes there is nothing to show"
expect "pass heartbeat 3000 [] ['#8 merge-ready']" "a log line belongs to the latest pass started before it"
expect "pass pass 2000 ['#7 conflicts with dev: rebase it'] ['#7 rebase started', '#7 rebased and pushed backup kept', '#7 converge restarted']" "a pass keeps what woke it and every line it wrote, one stamped in its own second and a continued line joined to its own"
expect "pass log 900 [] ['#4 closed, dropped', '#5 merged, dropped']" "lines older than every recorded pass share one entry"
expect "told sent to the coordinator [('rocket-coordinator', 'Hold #8.')]" "the operator's message is typed into the coordinator"
expect "message message ['Hold #8.'] heartbeat ['#8 merge-ready']" "and shows among its passes, so what it does next is filed under it"
expect "blank 400 nothing to send 1" "an empty message is refused"
expect "absent 409 the coordinator is not running. Open it to start it again. 1" "a message to a coordinator that is not running is refused and not recorded"
expect "menu 409 the coordinator has a menu open. Answer it in the terminal first. 1" "and one that would answer a menu it has open"
expect "lost 502 the message did not reach the coordinator 1" "a message that never landed is reported, never recorded as sent"
expect "kept 20 ['m29']" "only the latest messages are kept"
expect "unknown ([None], False)" "a message has no reply while the board knows no conversation, and its conversation stays off the page"
expect "no transcript [None, None, None, None, None, None, None, None, None, None]" "nor while its conversation cannot be read"
expect "found (['Legacy reply.', 'It waits on a **build slot**.', 'It waits on a **build slot**.', 'First ok.', 'Second ok.', 'Long read.', 'Both read.', 'Both read.', 'One again.', None, None], False)" "each message gets the end of the turn that read it: one sent mid-turn shares that turn's reply, the same words twice are told apart, a pasted or joined one is found by its lines, a part of a joined one sent again later gets its own turn's reply, a turn that ended without words is no reply, one sent before conversations were kept is looked for in those the board knows, and a turn still running is no reply"
expect "ended Yes, here." "a reply shows once its turn has ended"
expect "gone [None, None, None, None, None, None, None, None, None, None, 'Yes, here.']" "a conversation that was deleted takes its replies along and leaves the others"

finish
