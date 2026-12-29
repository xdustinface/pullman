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
PHASE_OF = {"triage": "Review", "scan": "Review", "judge": "Verify", "verify": "Verify", "fix": "Fix", "verdict": "Verdict", "gate": "Gate", "compare": "Gate"}
PHASE_OF_PAIR = {"bot:wait": "Review", "bot:judge": "Verify", "compare:review": "Verify", "compare:bot": "Verify", "compare:verdict": "Verdict"}

def run(*agents, args=None, name="converge", phases=PHASES, status=None):
    """Returns the event of a run whose agents are `(label, answer)`.

    An answer of None is an agent still at work, "lost" one that failed, and "cut" one the end of the run stopped.
    """
    home = pathlib.Path(tempfile.mkdtemp(dir=os.environ["PULLMAN_TEST_HOME"]))
    run = WorkflowRun("toolu_1", "t1", {"taskId": "w1", "runId": "wf_1", "workflowName": name, "transcriptDir": str(home)}, args, 100.0)
    progress = [{"type": "workflow_phase", "index": i, "title": p} for i, p in enumerate(phases, 1)]
    rows = []
    for i, (label, answer) in enumerate(agents, 1):
        phase = PHASE_OF_PAIR.get(":".join(label.split(":")[:2])) or PHASE_OF.get(label.split(":")[0], phases[0])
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

probe "long shared prefixes cannot merge distinct review or verdict findings" '
prefix = "The same component has two independent defects with a long shared title"
scan = ("scan:all:opus", found(finding(prefix + " A"), finding(prefix + " B")))
e = run(scan, ("judge", ruled({"refuted": True}, {})), ("fix:review:1", None))
same("indexes agree with the judge", states(e), {prefix + " A": "rejected", prefix + " B": "fixing"})
place = "packages/" + "long/path/" * 12 + "view.ts:20 — "
e = run(("verdict:1", {"verdict": "ADDRESS_FIRST", "blockers": [place + "A", place + "B"]}))
same("distinct verdicts", len({f["id"] for f in e["findings"]}), 2)
print("ok")'

probe "a finding a later cycle raises again with another line and reason keeps its row" '
moved = lambda title, line, *severity: {**finding(title, *severity, line=line), "rationale": "Now at %d" % line}
first = [("scan:all:opus", found(finding("Go"), finding("No"), finding("Note", "suggestion"))), ("judge", ruled({}, {"refuted": True}, {})), ("fix:review:1", fixed("abcdef1 fix: go"))]
rows = lambda e: [(f["title"], f["line"], f["state"]) for f in e["findings"]]
before = run(*first)
e = run(*first, ("scan:all:opus", found(moved("Go", 8), moved("No", 8), moved("Note", 8, "suggestion"))), ("judge", ruled({}, {"refuted": True})), ("fix:review:2", None))
same("only the fixed one is listed anew", rows(e), [("Go", 7, "fixed"), ("No", 8, "rejected"), ("Note", 7, "later"), ("Go", 8, "fixing")])
same("the same ids", [f["id"] for f in e["findings"]][:3], [f["id"] for f in before["findings"]])
e = run(*first, ("scan:all:opus", found(moved("Go", 8))), ("judge", "lost"), ("compare:review:2", {"cycle": 0, "matches": []}))
same("an answered comparison hides no lost judge", [e["steps"][-1][k] for k in ("cycle", "phase", "state", "result")], [2, "Verify", "failed", ""])
e = run(*first, ("scan:all:opus", found(moved("No", 8), finding("No"), moved("No", 9))), ("judge", ruled({"refuted": True}, {"refuted": True}, {"refuted": True})), ("fix:review:2", None))
same("one row each for one title", rows(e), [("Go", 7, "fixed"), ("No", 7, "rejected"), ("Note", 7, "later"), ("No", 8, "rejected"), ("No", 9, "rejected")])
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
same("the fix", results(e)[-1], (1, "Fix", "1 fixed, 1 skipped, 2 for you"))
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

probe "a shortened skip title never gives a verdict blocker credit for a fix" '
verdict = ("verdict:1", {"verdict": "ADDRESS_FIRST", "blockers": [
    "[warning] src/a.py:12 — A trailing negative applies only to the last item.",
    "[warning] src/a.py:42 — The filter lets access directions through.",
]})
skips = [{"title": "Negated lists", "reason": "Already handled."},
         {"title": "Private notes", "reason": "Outside scope."}]
def report(answer):
    return run(("scan:critical", found()), verdict, ("fix:verdict:1", answer))
reasons = "The fixer skipped several findings without saying which reason belongs to which: Already handled. Outside scope."
judged = [("scan:all:opus", found(finding("One"), finding("Two", line=9))), ("judge", ruled({}, {}))]
for e in (report(fixed(skipped=skips)), run(*judged, ("fix:review:1", fixed(skipped=skips)))):
    same("skipped batch", results(e)[-1], (1, "Fix", "2 skipped"))
    same("neither fixed", [(f["state"], f["ruled"]) for f in e["findings"]], [("later", reasons)] * 2)
e = report(fixed("abcdef1", addressed=["src/a.py:42"], skipped=skips[:1]))
same("mixed", results(e)[-1], (1, "Fix", "1 fixed, 1 skipped"))
same("one commit", [(f["state"], f["commit"]) for f in e["findings"]], [("later", None), ("fixed", "abcdef1")])
e = report(fixed("abcdef1", addressed=["Updated a filter"], skipped=skips[:1]))
same("known total", results(e)[-1], (1, "Fix", "1 fixed, 1 skipped"))
same("unknown attribution", [(f["state"], f["commit"]) for f in e["findings"]], [("open", None)] * 2)
asked = {"title": "Two", "question": "Which one?", "why": "Both work.", "options": []}
e = report(fixed("abcdef1", addressed=["src/a.py:42"], asks=[{**asked, "finding": "Negated lists"}]))
same("a shortened question", [(f["state"], f["commit"]) for f in e["findings"]], [("open", None), ("fixed", "abcdef1"), ("ask", None)])
same("a shortened question is no skip", results(e)[-1], (1, "Fix", "1 fixed, 1 for you"))
e = report(fixed(asks=[{**asked, "finding": " and ".join(verdict[1]["blockers"])}]))
same("one question on both", [f["state"] for f in e["findings"]], ["ask", "ask"])
verdict[1]["blockers"].pop()
e = report(fixed("abcdef1", addressed=["Updated a filter"], skipped=skips[:1]))
same("one blocker, known total", results(e)[-1], (1, "Fix", "1 fixed, 1 skipped"))
same("one blocker, unknown attribution", [(f["state"], f["commit"], f["ruled"]) for f in e["findings"]], [("open", None, "")])
e = run(("scan:all:opus", found(finding("One"), finding("Two", line=9))), ("judge", ruled({}, {})),
        ("fix:review:1", fixed("abcdef1", addressed=["Updated a filter"], skipped=[{"title": "Two", "reason": "Needs an answer."}], asks=[asked])))
same("asked and skipped", {f["title"]: (f["state"], f["commit"], f["ruled"]) for f in e["findings"]}, {"One": ("fixed", "abcdef1", "Seen."), "Two": ("ask", None, "Which one?")})
same("asked and skipped, counted once", results(e)[-1], (1, "Fix", "1 fixed, 1 for you"))
e = run(("scan:all:opus", found(finding("Left", line=11), finding("Right", line=11))), ("judge", ruled({}, {})),
        ("fix:review:1", fixed("abcdef1", addressed=["Updated a filter"], skipped=[{"title": "a.rs:11 Right", "reason": "Needs an answer."}], asks=[{**asked, "title": "Right"}])))
same("asked and skipped beside a neighbour", {f["title"]: (f["state"], f["commit"]) for f in e["findings"]}, {"Left": ("fixed", "abcdef1"), "Right": ("ask", None)})
twins = ("scan:all:opus", found(finding("Twin", file="x.rs", line=1), finding("Twin", file="y.rs", line=5), finding("Other")))
e = run(twins, ("judge", ruled({}, {}, {})),
        ("fix:review:1", fixed("abcdef1", addressed=["Updated a filter"], skipped=[{"title": "Twin", "reason": "Needs an answer."}],
                               asks=[{**asked, "title": "Which way?", "finding": place + " — Twin"} for place in ("x.rs:1", "y.rs:5")])))
same("both twins asked, skipped by title", {f["file"]: (f["state"], f["commit"]) for f in e["findings"]}, {"x.rs": ("ask", None), "y.rs": ("ask", None), "a.rs": ("fixed", "abcdef1")})
same("both twins counted once", results(e)[-1], (1, "Fix", "1 fixed, 2 for you"))
for what, answer in (("skipped", {"skipped": [{"title": "Two", "reason": "Needs an answer."}]}), ("addressed", {"addressed": ["Two"]})):
    e = run(("scan:all:opus", found(finding("Two"))), ("judge", ruled({})), ("fix:review:1", fixed(**answer, asks=[asked])))
    same("the only finding asked and " + what, (states(e), results(e)[-1]), ({"Two": "ask"}, (1, "Fix", "1 for you")))
pair = [finding("One"), finding("Two", line=9)]
e = run(("scan:all:opus", found(*pair)), ("judge", ruled({}, {})), ("fix:review:1", fixed(skipped=[{"title": "One and Two", "reason": "Out of scope."}])))
same("one skip for both titles", ([(f["state"], f["ruled"]) for f in e["findings"]], results(e)[-1][2]), ([("later", "Out of scope.")] * 2, "2 skipped"))
both, neither = [("fixed", "abcdef1")] * 2, [("open", None)] * 2
nested = [finding("Missing test"), finding("Missing test for the parser", line=9)]
in_order = [("fixed", "abcdef1"), ("fixed", "1234567")]
for what, raised, answer, rows, said in (
    ("one of two addressed", pair, fixed("abcdef1", addressed=["One"]), [both[0], neither[0]], "1 fixed"),
    ("an empty answer", pair, fixed(), neither, "Nothing changed"),
    ("one entry for both titles", pair, fixed("abcdef1", addressed=["One and Two"]), both, "2 fixed"),
    ("one entry for both places", twins[1]["findings"][:2], fixed("abcdef1", addressed=["Twin at x.rs:1 and y.rs:5"]), both, "2 fixed"),
    ("one title two findings share", twins[1]["findings"][:2], fixed("abcdef1", addressed=["Twin"]), neither, "1 fixed"),
    ("one skip of a title two findings share", twins[1]["findings"][:2], fixed(skipped=[{"title": "Twin", "reason": "Out of scope."}]), neither, "1 skipped"),
    ("every finding addressed", pair, fixed("abcdef1", addressed=["One", "Two"]), both, "2 fixed"),
    ("a commit each", pair, fixed("abcdef1", "1234567", addressed=["One", "Two"]), in_order, "2 fixed"),
    ("a commit each, reversed", pair, fixed("abcdef1", "1234567", addressed=["Two", "One"]), in_order[::-1], "2 fixed"),
    ("a commit each, the first paraphrased", pair, fixed("abcdef1", "1234567", addressed=["Updated a filter", "Two"]), in_order, "2 fixed"),
    ("a commit each, the last paraphrased", pair, fixed("abcdef1", "1234567", addressed=["Two", "Updated a filter"]), in_order[::-1], "2 fixed"),
    ("a commit each, both paraphrased", pair, fixed("abcdef1", "1234567", addressed=["Updated a filter", "Closed a gap"]), [("fixed", None)] * 2, "2 fixed"),
    ("several commits and nothing addressed", pair, fixed("abcdef1", "1234567"), [("fixed", None)] * 2, "2 fixed"),
    ("a skip whose title holds another", nested, fixed("abcdef1", addressed=["Missing test"], skipped=[{"title": "Missing test for the parser", "reason": "Out of scope."}]), [both[0], ("later", None)], "1 fixed, 1 skipped"),
    ("an addressed title that holds another", nested, fixed("abcdef1", addressed=["Missing test for the parser"]), [neither[0], both[0]], "1 fixed"),
    ("every finding paraphrased", pair, fixed("abcdef1", addressed=["Updated a filter", "Closed a gap"]), both, "2 fixed"),
    ("one finding addressed twice", pair, fixed("abcdef1", "1234567", addressed=["One", "One again"]), [("fixed", None), neither[0]], "1 fixed"),
    ("only an asked finding addressed", pair, fixed("abcdef1", addressed=["Two"], asks=[asked]), [neither[0], ("ask", None)], "1 for you"),
    ("a commit beside an unmatched skip", pair, fixed("abcdef1", skipped=skips[:1], asks=[asked]), [neither[0], ("ask", None)], "1 skipped, 1 for you"),
):
    e = run(("scan:all:opus", found(*raised)), ("judge", ruled({}, {})), ("fix:review:1", answer))
    same(what, ([(f["state"], f["commit"]) for f in e["findings"]], results(e)[-1][2], e["findings"][0]["ruled"]), (rows, said, "Seen."))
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
e = run(*late, ("compare:review:3", "lost"))
same("a lost comparison alone fails nothing", [e["steps"][-1][k] for k in ("cycle", "phase", "state")], [3, "Verify", "done"])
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
compared = gate(("gate:1", {"passed": False, "failures": ["a.rs:3 fails"]}), ("compare:gate:1", "lost"))
same("a lost comparison hides nothing", [compared[k] for k in ("state", "result", "hold", "why")], ["done", "Failed", True, ["a.rs:3 fails"]])
same("a pass needs none", why(passed=True, summary="All green."), [])
same("a retry clears it", gate(("gate:1", {"passed": False, "summary": "Busy."}), ("gate:1:retry", None))["why"], [])
print("ok")'

probe "a run reviewed by a bot on GitHub shows what the bot raised" '
items = [{"key": "thread:1", "verdict": "fix", "summary": "Fix this", "rationale": "Right.", "file": "a.rs", "line": 3},
         {"key": "thread:2", "verdict": "reject", "summary": "Wrong", "rationale": "Handled."}]
e = run(("bot:wait:1", {"state": "waiting", "items": [{}, {}]}), ("bot:judge:1", {"items": items}), ("fix:review:1", None), args={"reviewBot": {"login": "bot"}})
same("the items", states(e), {"Fix this": "fixing", "Wrong": "rejected"})
optional = {**items[0], "severity": "suggestion"}
later = run(("bot:wait:1", {"items": [optional]}), ("bot:judge:1", {"items": [optional]}), args={"reviewBot": {"login": "bot"}})
same("an optional improvement", (states(later), results(later)[1][2]), ({"Fix this": "later"}, "1 deferred"))
useful = {**optional, "value": "improves"}
early = run(("bot:wait:1", {"items": [useful]}), ("bot:judge:1", {"items": [useful]}), ("fix:review:1", None), args={"reviewBot": {"login": "bot"}})
same("an improvement worth checking", states(early), {"Fix this": "fixing"})
for order in (("fix", "reject"), ("reject", "fix")):
    twice = [{**items[0], "verdict": verdict} for verdict in order]
    again = run(("bot:wait:1", {"state": "changes", "items": [{}]}), ("bot:judge:1", {"items": twice}), ("fix:review:1", None), args={"reviewBot": {"login": "bot"}})
    same("one key judged twice", (states(again), results(again)[1][2]), ({"Fix this": "fixing"}, "1 confirmed"))
same("the steps", (results(e)[:2], e["bot"]), ([(1, "Review", "2 to check"), (1, "Verify", "1 confirmed, 1 rejected")], True))
for judged, said in (((), "Nothing open"), (("bot:judge:1", {"items": items[:1]}), "1 to check")):
    e = run(("bot:wait:1", {"state": "changes", "items": [{"key": k, "outdated": True} for k in ("thread:1", "thread:9")]}), *([judged] if judged else []), args={"reviewBot": {"login": "bot"}})
    same("an outdated item counts once judged", results(e)[0][2], said)
e = run(("bot:wait:1", {"items": [{"key": "thread:9", "outdated": True, "source": "maintainer"}]}), args={"reviewBot": {"login": "bot"}})
same("an outdated maintainer item counts before judgment", results(e)[0][2], "1 to check")
nowhere = [{"key": "review:%d" % i, "verdict": "fix", "summary": "Do %d" % i, "rationale": "Right."} for i in (3, 4, 13)]
e = run(("bot:wait:1", {"state": "changes", "items": [{"key": i["key"], "source": "bot"} for i in nowhere]}), ("bot:judge:1", {"items": nowhere}),
        ("fix:review:1", fixed("abcdef1 fix: it", skipped=[{"title": "bot review 3", "reason": "Out of scope."}],
                               asks=[{"title": "Which way?", "finding": "bot review 4", "question": "Which one?", "why": "Both work.", "options": []}])),
        args={"reviewBot": {"login": "bot"}}, status="completed")
same("an item known by its id alone", states(e), {"Do 3": "later", "Do 4": "ask", "Do 13": "fixed"})
threads = [{"key": "thread:PRRT_%s" % i, "verdict": "fix", "summary": "Do " + i, "rationale": "Right."} for i in "abc"]
for name in ("PRRT_b", "thread:PRRT_b"):
    e = run(("bot:wait:1", {"state": "changes", "items": [{"key": i["key"], "source": "bot"} for i in threads]}), ("bot:judge:1", {"items": threads}),
            ("fix:review:1", fixed("abcdef1 fix: a", "1234567 fix: c", skipped=[{"title": name, "reason": "Out of scope."}])), args={"reviewBot": {"login": "bot"}})
    same("a skip named " + name, states(e), {"Do a": "fixed", "Do b": "later", "Do c": "fixed"})
ask = {"title": "Which way?", "finding": "bot review 4 @c1", "question": "Which one?"}
other = {"title": "Drop the flag?", "finding": "unused flag", "question": "Drop it?"}
after = lambda *rest, asks=(ask, other), **kw: run(("bot:wait:1", {"state": "changes", "items": [{"key": i["key"], "source": "bot"} for i in nowhere]}), ("bot:judge:1", {"items": nowhere}),
                                    ("fix:review:1", fixed("abcdef1 fix: 3", "abcdef2 fix: 13", asks=asks, addressed=["bot review 3", "bot review 13"])), *rest, args={"reviewBot": {"login": "bot"}}, **kw)
asked_of = lambda e: [states(e)[t] for t in ("Do 3", "Do 4", "Drop the flag?")]
same("an answered question at work", asked_of(after(("fix:decision:1", None))), ["fixed", "fixing", "fixing"])
failed = after(("fix:decision:1", "lost"))["steps"][-1]
same("a failed continuation", (failed["state"], failed["result"]), ("failed", ""))
pair = (ask, {**other, "finding": ask["finding"]})
e = after(("fix:decision:1", fixed("abcdef3 fix: 4", addressed=["bot review 4"], skipped=[{"title": "bot review 4 (2)", "reason": "Kept."}])), asks=pair)
same("two answers on one item", (asked_of(e), results(e)[2][2]), (["fixed", "fixed", "later"], "3 fixed, 1 skipped"))
long = " ".join(["A title the card cuts"] * 9)
pair = ({**ask, "finding": "a.rs:7 — " + long}, {**other, "finding": long.upper().replace(" ", "  ")})
e = run(("scan:all:opus", found(finding(long))), ("fix:review:1", fixed(asks=pair)),
        ("fix:decision:1", fixed("abcdef3 fix: it", addressed=[long], skipped=[{"title": long + " (2)", "reason": "Kept."}])))
same("two questions that word one finding differently", [f["state"] for f in e["findings"]], ["fixed", "later"])
short, longer = "Missing test", "Missing test for the parser"
e = run(("scan:all:opus", found(finding(short), finding(longer))),
        ("fix:review:1", fixed(asks=({**ask, "finding": short}, {**other, "finding": longer}))),
        ("fix:decision:1", fixed("abcdef3 fix: it", addressed=[short], skipped=[{"title": longer, "reason": "Kept."}])))
same("two answers where one title holds the other", [(f["state"], f["ruled"]) for f in e["findings"]], [("fixed", ""), ("later", "Kept.")])
same("a follow-up that died", asked_of(after(("fix:decision:1", "lost"))), ["fixed", "open", "open"])
e = after(("fix:decision:1", fixed("abcdef3 fix: 4", skipped=[{"title": "unused flag", "reason": "Kept."}])), ("bot:wait:2", None))
same("a finished follow-up", (asked_of(e), results(e)[2][2]), (["fixed", "fixed", "later"], "3 fixed, 1 skipped"))
same("its commit and reason", [(f["commit"], f["ruled"]) for f in e["findings"] if f["title"] in ("Do 4", "Drop the flag?")], [("abcdef3", ""), (None, "Kept.")])
same("a new question", asked_of(after(("fix:decision:1", fixed("abcdef3 fix: flag", asks=[ask])))), ["fixed", "ask", "fixed"])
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
same("decided by a fixer question", states(answered(None, fixDecisions={"1": {"ann review 3": "Fix it"}}))["Rename it"], "fixing")
asked = [{"title": "Rename it?", "finding": "ann review 3"}]
same("decided by its question", states(answered(fixed("abcdef1 fix: both"), decisions={"rename  it?": "Fix it"}, escalations=asked))["Rename it"], "fixed")
same("another item decided", states(answered(None, decisions={"ann review 33": "Fix it"}))["Rename it"], "ask")
waited["head"] = "abc"
waited["items"][2].update(kind="review", version="v2")
title = "ann review 3 @c1.abc.v2"
for key in ("ann review 3", "ann review 3 @c1.abc.v1", "ann review 3 @c1.def.v2", "ann review 3 @c2.abc.v2", "Rename it?"):
    e = answered(None, decisions={key: "Fix it"}, escalations=[{"title": "Rename it?", "finding": title}])
    same("a fresh question " + key, (states(e)["Rename it"], results(e)[1][2]), ("ask", "1 confirmed, 1 rejected, 1 for you"))
same("the exact decision", states(answered(None, decisions={title: "Fix it"}))["Rename it"], "fixing")
waited["items"][1].update(author="bot", kind="thread", version="v1")
same("a bot decision overrides rejection", states(answered(None, decisions={"bot thread 2 @c1.abc.v1": "Fix it"}))["Wrong"], "fixing")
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
