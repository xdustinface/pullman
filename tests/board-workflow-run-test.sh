#!/usr/bin/env bash
# Guard how the board reads a workflow Claude runs in the background: the cycle each step of a
# converge run belongs to, what each step came to, and where every finding stands, from the
# reviewers that raised it through the judge, the fixer and the verdict.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

probe() {
  local what=$1 out
  out=$(PYTHONPATH="$BOARD" python3 -c "$HARNESS$2" 2>&1 | tail -1)
  if [ "$out" = "ok" ]; then pass "$what"; else fail "$what (got: $out)"; fi
}

HARNESS='
import json, os, pathlib, tempfile
from pullman.workflow_run import WorkflowRun

PHASES = ["Review", "Verify", "Fix", "Verdict", "Gate"]
PHASE_OF = {"triage": "Review", "scan": "Review", "judge": "Verify", "verify": "Verify", "fix": "Fix", "verdict": "Verdict", "gate": "Gate"}
BOT = {"bot:wait": "Review", "bot:judge": "Verify"}

def run(*agents, args=None, name="converge", phases=PHASES, status=None):
    """Returns the event of a run whose agents are `(label, answer)`.

    An answer of None is an agent still at work, "lost" one that failed, and "cut" one the end of the run stopped.
    """
    home = pathlib.Path(tempfile.mkdtemp(dir=os.environ["PULLMAN_TEST_HOME"]))
    run = WorkflowRun("toolu_1", "t1", {"taskId": "w1", "runId": "wf_1", "workflowName": name, "transcriptDir": str(home)}, args, 100.0)
    progress = [{"type": "workflow_phase", "index": i, "title": p} for i, p in enumerate(phases, 1)]
    rows = []
    for i, (label, answer) in enumerate(agents, 1):
        phase = BOT.get(":".join(label.split(":")[:2])) or PHASE_OF.get(label.split(":")[0], phases[0])
        state = "progress" if answer is None else "error" if answer in ("lost", "cut") else "done"
        model = "sonnet" if "sonnet" in label else "claude-haiku-5-5" if label == "triage" else "claude-opus-5-5"
        agent = {"type": "workflow_agent", "index": i, "label": label, "phaseTitle": phase, "agentId": "a%d" % i, "model": model,
                 "state": state, "startedAt": 100000 + i * 1000}
        if answer == "cut":
            agent["endedWithRun"] = "stopped"
        if state == "done":
            agent["durationMs"] = 2000
            rows.append({"type": "result", "agentId": "a%d" % i, "result": answer})
        progress.append(agent)
    (home / "journal.jsonl").write_text("".join(json.dumps(r) + "\n" for r in rows))
    run.take(progress)
    if status:
        run.finish(status, 200.0)
    return run.event()

def finding(title, severity="warning", file="a.rs", line=7, category="correctness"):
    return {"title": title, "severity": severity, "file": file, "line": line, "category": category, "triage": "clear-bug", "rationale": "Why " + title}

def found(*findings):
    return {"findings": list(findings)}

def ruled(*verdicts):
    return {"verdicts": [{"index": i, "refuted": False, "reason": "Seen.", **v} for i, v in enumerate(verdicts, 1)]}

def fixed(*commits, skipped=(), asks=(), addressed=()):
    return {"addressed": list(addressed), "skipped": list(skipped), "commits": list(commits), "needsInput": list(asks), "touchedFiles": []}

READY = {"verdict": "READY", "summary": "Fine."}
states = lambda e: {f["title"]: f["state"] for f in e["findings"]}
ids = lambda e: {f["title"]: f["id"] for f in e["findings"]}
results = lambda e: [(s["cycle"], s["phase"], s["result"]) for s in e["steps"]]

def same(what, got, want):
    if got != want:
        raise SystemExit(what + " " + repr(got))
'

probe "a finding is checked, confirmed, fixed and tied to its commit as the run goes on" '
start = [("triage", {"paired": True})]
scans = [("scan:all:opus", found(finding("One"), finding("Note", "suggestion"))), ("scan:all:sonnet", found(finding("one"), finding("Two", file="b.rs")))]
e = run(*start, ("scan:all:opus", scans[0][1]), ("scan:all:sonnet", None))
same("while reviewing", (states(e), e["steps"][0]["models"], e["steps"][0]["agents"]), ({"One": "checking", "Note": "later"}, ["Opus 5.5", "Sonnet"], 2))
early = ids(e)
e = run(*start, *scans, ("judge", None))
same("while judging", states(e), {"One": "checking", "Two": "checking", "Note": "later"})
same("the same ids with a finding between", (ids(e)["One"], ids(e)["Note"], len(set(ids(e).values()))), (early["One"], early["Note"], 3))
same("raised by both", e["findings"][0]["by"], ["Opus 5.5", "Sonnet"])
same("the review", results(e)[0], (1, "Review", "2 to check, 1 note"))
judged = [*start, *scans, ("judge", ruled({}, {"refuted": True, "reason": "It is handled."}))]
e = run(*judged, ("fix:review:1", None))
same("while fixing", states(e), {"One": "fixing", "Two": "rejected", "Note": "later"})
same("the ruling", e["findings"][1]["ruled"], "It is handled.")
same("the check", results(e)[1], (1, "Verify", "1 confirmed, 1 rejected"))
e = run(*judged, ("fix:review:1", fixed("abcdef1234 fix: one")), ("scan:all:opus", None))
same("once fixed", (states(e)["One"], e["findings"][0]["commit"]), ("fixed", "abcdef1"))
same("the next cycle", [(s["cycle"], s["phase"], s["state"]) for s in e["steps"]][-2:], [(1, "Fix", "done"), (2, "Review", "running")])
e = run(*judged, ("fix:review:1", "cut"), status="stopped")
same("stopped", (states(e)["One"], e["steps"][-1]["state"]), ("open", "stopped"))
e = run(scans[0], ("scan:all:sonnet", "cut"), status="stopped")
same("stopped with one reviewer done", results(e) + [e["steps"][0]["state"]], [(1, "Review", ""), "stopped"])
e = run(scans[0], ("scan:all:sonnet", "lost"), ("judge", "cut"), status="stopped")
same("a reviewer lost before the stop", [s["state"] for s in e["steps"]], ["done", "stopped"])
e = run(*judged, ("fix:review:1", "lost"))
same("a lost fixer", (states(e)["One"], e["steps"][-1]["state"]), ("open", "failed"))
print("ok")'

probe "a judge folds a duplicate into the finding it names, and regrades one below the bar" '
many = ("scan:all:opus", found(finding("One"), finding("Same as one", file="b.rs"), finding("Small")))
e = run(many, ("judge", ruled({}, {"duplicateOf": 1}, {"severity": "nitpick"})), ("fix:review:1", None))
same("folded", states(e), {"One": "fixing", "Small": "later"})
same("the same id after the fold", ids(e)["Small"], ids(run(many, ("judge", None)))["Small"])
for category, first, second, want in (
    ("correctness", {"refuted": True}, {}, ("Copy", "fixing", "warning")),
    ("correctness", {"severity": "suggestion"}, {}, ("One", "fixing", "warning")),
    ("correctness", {}, {"severity": "critical"}, ("One", "fixing", "critical")),
    ("correctness", {}, {"refuted": True, "severity": "critical"}, ("One", "fixing", "warning")),
    ("correctness", {"refuted": True}, {"refuted": True}, ("One", "rejected", "warning")),
    ("commit", {}, {}, ("Copy", "fixing", "warning")),
):
    pair = ("scan:all:opus", found(finding("One", category=category))), ("scan:all:sonnet", found(finding("Copy", file="b.rs")))
    e = run(*pair, ("judge", ruled(first, {"duplicateOf": 1, **second})), ("fix:review:1", None))
    same("a split fold", [(f["title"], f["state"], f["severity"], f["by"]) for f in e["findings"]], [(*want, ["Opus 5.5", "Sonnet"])])
e = run(("scan:correctness:opus", found(finding("One"))), ("scan:security", found(finding("Two", file="b.rs"))),
        ("verify:correctness", ruled({})), ("verify:security", ruled({"refuted": True})), ("fix:review:1", None))
same("each area its own judge", states(e), {"One": "fixing", "Two": "rejected"})
lower = {"index": 1, "refuted": True, "severity": "suggestion"}
for twice in ([lower, {"index": 1}], [{"index": 1}, lower], [{**lower, "refuted": False}, {"index": 1}]):
    e = run(("scan:all:opus", found(finding("One"))), ("judge", ruled(*twice)), ("fix:review:1", None))
    same("two verdicts on one finding", (states(e), e["findings"][0]["severity"]), ({"One": "fixing"}, "warning"))
same("one cycle", {s["cycle"] for s in e["steps"]}, {1})
print("ok")'

probe "what the fixer skips is left for later, and what it asks waits for the person until the run goes on" '
scan = ("scan:all:opus", found(finding("One"), finding("Two", line=9), finding("Three", line=11)))
asks = [{"title": "Two", "finding": "[warning] a.rs:9", "question": "Which one?", "why": "Both work.", "options": []},
        {"title": "Rename it?", "question": "Is the name right?", "why": "It is locked.", "options": []}]
fixer = ("fix:review:1", fixed("abcdef1 fix: one", skipped=[{"title": "a.rs:11 Three", "reason": "Out of scope."}], asks=asks))
e = run(scan, ("judge", ruled({}, {}, {})), fixer, status="completed")
same("asked", states(e), {"One": "fixed", "Two": "ask", "Three": "later", "Rename it?": "ask"})
same("the question", {f["title"]: f["ruled"] for f in e["findings"]}["Two"], "Which one?")
same("its own question", {f["title"]: (f["ruled"], f["why"]) for f in e["findings"]}["Rename it?"], ("Is the name right?", "It is locked."))
same("the fix", results(e)[-1], (1, "Fix", "1 fixed, 2 for you"))
e = run(scan, ("judge", ruled({}, {}, {})), fixer, ("scan:all:opus", None))
same("answered", (states(e)["Two"], states(e)["Rename it?"]), ("settled", "settled"))
ask = lambda title: ("fix:review:1", fixed("abcdef1 fix: it", asks=[{"title": title, "finding": "[warning] a.rs:11", "question": "Which one?", "why": "Both work.", "options": []}]))
e = run(("scan:all:opus", found(finding("First", line=1), finding("Last", line=11))), ("judge", ruled({}, {})), ask("Which way?"))
same("line 11 is not line 1", states(e), {"First": "fixed", "Last": "ask"})
e = run(("scan:all:opus", found(finding("Left", line=11), finding("Right", line=11))), ("judge", ruled({}, {})), ask("Right"))
same("a title over a place", states(e), {"Left": "fixed", "Right": "ask"})
twins = ("scan:all:opus", found(finding("Twin", file="x.rs", line=1), finding("Twin", file="y.rs", line=5)))
by_file = lambda **answer: {f["file"]: f["state"] for f in run(twins, ("judge", ruled({}, {})), ("fix:review:1", fixed("abcdef1 fix: it", **answer)))["findings"]}
same("a question on the second of two with one title", by_file(asks=[{"title": "Which way?", "finding": "y.rs:5 — Twin", "question": "Which one?", "why": "Both work.", "options": []}]), {"x.rs": "fixed", "y.rs": "ask"})
same("a skip of the second", by_file(skipped=[{"title": "y.rs:5 — Twin", "reason": "Out of scope."}]), {"x.rs": "fixed", "y.rs": "later"})
print("ok")'

probe "a verdict blocker becomes a finding, and later cycles fix only what is critical" '
blocker = "[warning] src/a.rs:12 and src/b.rs:3 (`go`): the retry never ends. It loops."
early = [("scan:all:opus", found()), ("verdict:1", {"verdict": "ADDRESS_FIRST", "summary": "One.", "blockers": [blocker]})]
e = run(*early, ("fix:verdict:1", None))
f = e["findings"][0]
same("the blocker", (f["title"], f["file"], f["line"], f["severity"], f["by"], f["state"]),
     ("The retry never ends", "src/a.rs", 12, "warning", ["the verdict"], "fixing"))
same("the verdict", [(s["result"], s["hold"]) for s in e["steps"]][:2], [("Nothing found", False), ("1 to fix first", True)])
bare = "[warning] src/a.rs: the retry never ends."
e = run(early[0], ("verdict:1", {"verdict": "ADDRESS_FIRST", "summary": "One.", "blockers": [bare]}),
        ("fix:verdict:1", fixed(asks=[{"title": "How should it end?", "finding": bare, "question": "Which one?", "why": "Both work.", "options": []}])), status="completed")
same("a blocker without a line", states(e), {"The retry never ends": "ask"})
place = lambda text: [run(early[0], ("verdict:1", {"verdict": "ADDRESS_FIRST", "summary": "One.", "blockers": [text]}))["findings"][0][k] for k in ("file", "line")]
same("a code name is no file", place("[warning] Stopping through `run.event` never redraws the card."), ["", None])
same("a path after a code name", place("[warning] Stopping through `run.event` breaks src/a.rs:4."), ["src/a.rs", 4])
late = [*early, ("fix:verdict:1", fixed("abcdef1 fix: end it")), ("scan:all:opus", found()), ("verdict:2", {"verdict": "ADDRESS_FIRST", "summary": "Two things.", "blockers": []}),
        ("fix:verdict:2", fixed("1234567 fix: both")), ("scan:critical", found(finding("Late"), finding("Worst", "critical", line=1)))]
e = run(*late, ("fix:review:3", None))
same("the third cycle", (e["steps"][-1]["cycle"], states(e)), (3, {"The retry never ends": "fixed", "Two things": "fixed", "Late": "later", "Worst": "fixing"}))
print("ok")'

probe "a started gate is no result, and a failed or blocked one says so" '
base = [("scan:all:opus", found()), ("verdict:1", READY)]
gate = lambda *agents: run(*base, *agents)["steps"][-1]
same("started", gate(("gate:start:1", {"passed": True}))["result"], "")
same("passed", gate(("gate:start:1", {"passed": True}), ("gate:wait:ios+web:1", {"ending": "done", "halves": []}), ("gate:verdict:1", {"passed": True}))["result"], "Passed")
lost = [("gate:start:1", {"passed": True}), ("gate:wait:ios:1", "lost"), ("gate:wait:ios:1:retry", "lost")]
same("its last agent died", gate(*lost)["state"], "failed")
same("a retry that answered", gate(*lost[:2], ("gate:wait:ios:1:retry", {"ending": "done", "halves": []}), ("gate:verdict:1", {"passed": True}))["state"], "done")
same("failed", [gate(("gate:1", {"passed": False}))[k] for k in ("result", "hold")], ["Failed", True])
same("blocked", gate(("gate:1:retry", {"passed": False, "environment": True}))["result"], "Could not run")
same("held by a base conflict", gate(("gate:1", {"passed": False, "baseConflict": True}))["result"], "Could not run")
why = lambda **answer: gate(("gate:1", answer))["why"]
same("its failures", why(passed=False, summary="Two broke.", failures=["a.rs:3 fails", " ", "b.rs:9 fails"]), ["a.rs:3 fails", "b.rs:9 fails"])
same("its summary without any", why(passed=False, summary="The base is broken.", failures=[]), ["The base is broken."])
same("no reason given", why(passed=False), [])
same("why it could not run", why(passed=False, environment=True, summary="No simulator was free."), ["No simulator was free."])
same("a pass needs none", why(passed=True, summary="All green."), [])
same("a retry clears it", gate(("gate:1", {"passed": False, "summary": "Busy."}), ("gate:1:retry", None))["why"], [])
print("ok")'

probe "a run reviewed by a bot on GitHub shows what the bot raised" '
items = [{"key": "thread:1", "verdict": "fix", "summary": "Fix this", "rationale": "Right.", "file": "a.rs", "line": 3},
         {"key": "thread:2", "verdict": "reject", "summary": "Wrong", "rationale": "Handled."}]
e = run(("bot:wait:1", {"state": "waiting", "items": [{}, {}]}), ("bot:judge:1", {"items": items}), ("fix:review:1", None), args={"reviewBot": {"login": "bot"}})
same("the items", states(e), {"Fix this": "fixing", "Wrong": "rejected"})
for order in (("fix", "reject"), ("reject", "fix")):
    twice = [{**items[0], "verdict": verdict} for verdict in order]
    again = run(("bot:wait:1", {"state": "changes", "items": [{}]}), ("bot:judge:1", {"items": twice}), ("fix:review:1", None), args={"reviewBot": {"login": "bot"}})
    same("one key judged twice", (states(again), results(again)[1][2]), ({"Fix this": "fixing"}, "1 confirmed"))
same("the steps", (results(e)[:2], e["bot"]), ([(1, "Review", "2 to check"), (1, "Verify", "1 confirmed, 1 rejected")], True))
nowhere = [{"key": "review:%d" % i, "verdict": "fix", "summary": "Do %d" % i, "rationale": "Right."} for i in (3, 4, 13)]
e = run(("bot:wait:1", {"state": "changes", "items": [{"key": i["key"], "source": "bot"} for i in nowhere]}), ("bot:judge:1", {"items": nowhere}),
        ("fix:review:1", fixed("abcdef1 fix: it", skipped=[{"title": "bot review 3", "reason": "Out of scope."}],
                               asks=[{"title": "Which way?", "finding": "bot review 4", "question": "Which one?", "why": "Both work.", "options": []}])),
        args={"reviewBot": {"login": "bot"}}, status="completed")
same("an item known by its id alone", states(e), {"Do 3": "later", "Do 4": "ask", "Do 13": "fixed"})
same("no id in the event", set(e["findings"][0]), {"id", "cycle", "commit", "title", "file", "line", "severity", "by", "why", "ruled", "state"})
waited = {"state": "changes", "items": [{"key": "thread:1", "source": "bot"}, {"key": "thread:2", "source": "bot"}, {"key": "review:3", "source": "maintainer", "author": "ann"}]}
items.append({"key": "review:3", "verdict": "fix", "summary": "Rename it", "rationale": "Fair.", "file": "b.rs", "line": 5})
e = run(("bot:wait:1", waited), ("bot:judge:1", {"items": items}), ("fix:review:1", fixed("abcdef1 fix: this")), args={"reviewBot": {"login": "bot"}}, status="completed")
same("a maintainer asks the person", states(e), {"Fix this": "fixed", "Wrong": "rejected", "Rename it": "ask"})
same("what it asks", (e["findings"][2]["ruled"], results(e)[1][2]), ("What should this branch do?", "1 confirmed, 1 rejected, 1 for you"))
same("who raised each", [f["by"] for f in e["findings"]], [["the review bot"], ["the review bot"], ["ann"]])
answered = lambda fixer, **args: run(("bot:wait:1", waited), ("bot:judge:1", {"items": items}), ("fix:review:1", fixer), args={"reviewBot": {"login": "bot"}, **args})
e = answered(None, decisions={"ann review 3": "Fix it"})
same("once decided the fixer has it", (states(e), results(e)[1][2]), ({"Fix this": "fixing", "Wrong": "rejected", "Rename it": "fixing"}, "2 confirmed, 1 rejected"))
asked = [{"title": "Rename it?", "finding": "ann review 3"}]
same("decided by its question", states(answered(fixed("abcdef1 fix: both"), decisions={"rename  it?": "Fix it"}, escalations=asked))["Rename it"], "fixed")
same("another item decided", states(answered(None, decisions={"ann review 33": "Fix it"}))["Rename it"], "ask")
thread = {"key": "thread:1", "rationale": "Right.", "file": "a.rs", "line": 3}
seen = {"state": "changes", "items": [{"key": "thread:1", "source": "bot", "author": "bot", "lastSource": "bot", "lastAuthor": "bot"}]}
def judged(*answers, decided=(), last=seen, comments=()):
    """Runs one cycle over one thread per answer, the last reading `last` and still being fixed.

    `comments` are the ids of the last comment in the thread, one per cycle, for a run that records them.
    """
    agents = []
    for n, (summary, answer) in enumerate(zip(("First", "Second", "Third"), answers), 1):
        ends = n == len(answers)
        read = last if ends else seen
        if comments:
            read = {**read, "items": [{**read["items"][0], "lastId": comments[n - 1]}]}
        agents += [(f"bot:wait:{n}", read), (f"bot:judge:{n}", {"items": [{**thread, "summary": summary, **answer}]}),
                   (f"fix:review:{n}", None if ends else fixed("abcdef1 fix: it"))]
    return run(*agents, args={"reviewBot": {"login": "bot"}, "decisions": dict.fromkeys(decided, "Do it")})
twice = lambda first, second, *decided, last=seen: judged(first, second, decided=decided, last=last)
ask, new = {"verdict": "ask"}, {"verdict": "ask", "newCase": True}
e = twice(ask, {"verdict": "fix", "newCase": False}, "bot thread 1")
same("a decided thread judged again", (states(e), [r[2] for r in results(e) if r[:2] == (2, "Verify")]), ({"First": "fixed"}, ["Nothing to check"]))
same("a new case is asked", states(twice(ask, new, "bot thread 1")), {"First": "fixed", "Second": "ask"})
same("and once decided the fixer has it", states(twice(ask, new, "bot thread 1", "bot thread case 2 1")), {"First": "fixed", "Second": "fixing"})
for comment, want in (("C1", {"First": "fixed"}), ("C2", {"First": "fixed", "Second": "ask"})):
    same("a new case only in a comment no fixer had, " + comment, states(judged(ask, new, decided=["bot thread 1"], comments=["C1", comment])), want)
same("a question about a fixed thread", states(twice({"verdict": "fix"}, ask, "bot thread 1")), {"First": "fixed", "Second": "ask"})
same("a new case from the bot is fixed", states(twice({"verdict": "fix"}, {"verdict": "fix", "newCase": True})), {"First": "fixed", "Second": "fixing"})
same("and numbered as a case of its own", states(judged({"verdict": "fix"}, {"verdict": "fix", "newCase": True}, ask, decided=["bot thread case 3 1"])), {"First": "fixed", "Second": "fixed", "Third": "fixing"})
wrong, back = {"verdict": "reject", "newCase": True}, {"verdict": "fix", "newCase": False}
same("a rejected new case leaves a fixed thread at the case before it", states(judged({"verdict": "fix"}, wrong, back)), {"First": "fixed", "Second": "rejected", "Third": "fixing"})
same("and a decided one", states(judged(ask, wrong, back, decided=["bot thread 1"])), {"First": "fixed", "Second": "rejected"})
other = {"state": "changes", "items": [{**seen["items"][0], "lastSource": "other", "lastAuthor": "passerby"}]}
e = twice({"verdict": "fix"}, {"verdict": "fix", "newCase": True}, last=other)
same("a new case from anyone else is asked", (states(e), e["findings"][1]["by"]), ({"First": "fixed", "Second": "ask"}, ["passerby"]))
same("and so is anything else they say, new case or not", states(twice({"verdict": "fix"}, {"verdict": "reject"}, last=other)), {"First": "fixed", "Second": "ask"})
e = judged({"verdict": "fix"}, last=other)
same("in a thread not fixed before too", (states(e), e["findings"][0]["by"]), ({"First": "ask"}, ["the review bot"]))
late = {"verdict": "fix", "lastSource": "other", "lastAuthor": "passerby", "lastId": "C2"}
same("a comment only the judge read counts", states(judged(late, comments=["C1"])), {"First": "ask"})
for verdict in ("fix", "reject"):
    cleared = {"verdict": verdict, "lastSource": "bot", "lastAuthor": "bot", "lastId": "C2"}
    same("one the wait read is never cleared, judged " + verdict, states(judged(cleared, last=other)), {"First": "ask"})
    same("nor is one it missed, judged " + verdict, states(judged(cleared, comments=["C1"])), {"First": "ask"})
same("is decided as a case of its own", states(twice({"verdict": "fix"}, ask, "bot thread case 2 1")), {"First": "fixed", "Second": "fixing"})
print("ok")'

probe "the budget comes from the arguments, as an object or as JSON text, and another workflow shows its phases alone" '
scan = ("scan:all:opus", None)
same("by default", run(scan)["budget"], 5)
same("given", run(scan, args={"cycleCap": 2, "approvedCycles": 3})["budget"], 5)
same("as text", run(scan, args=json.dumps({"cycleCap": 7}))["budget"], 7)
same("as nonsense", run(scan, args="nothing")["budget"], 5)
e = run(("look", {"x": 1}), ("look again", None), name="survey", phases=["Look"])
same("another workflow", ("findings" in e, "budget" in e, [(s["phase"], s["agents"], s["state"]) for s in e["steps"]]), (False, False, [("Look", 2, "running")]))
print("ok")'

finish
