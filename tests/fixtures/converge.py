"""Portable converge runs in the same test home as the driver tests."""

import json
import shlex
import time
import uuid
from pathlib import Path
from unittest.mock import patch

from pullman import (
    agent_driver,
    agents,
    converge,
    conversations,
    sessions,
    settings,
    state,
    workflow,
)
from pullman.actions.claude import resumable_conversation
from pullman.agent_driver import (
    AgentError,
    Emitter,
    EventLog,
    load_meta,
    log_path,
    save_meta,
    trimmed_history,
)
from pullman.workflow_run import CONVERGE_PHASES, INTERRUPTED, WorkflowRun

root = Path.home()
state.adopt(root / "state")
sessions.adopt("rocket")

# The wording of `REASK_PROMPT` that older logs hold.
OLD_REASK_PROMPT = (
    "The question or approval you last waited on is no longer open, and the user never"
    " answered it. Ask the question again, or retry the step that needed the approval."
)


class Parent(Emitter):
    def __init__(self, agent):
        self.agent = agent
        self.effort = "high" if agent == agents.CODEX else None
        self.session = "rocket-pr-41-converge"
        self.log = EventLog(log_path(self.session))
        self.listener = None
        self.sent = []

    def send(self, text):
        self.sent.append(text)

    def state(self):
        return "idle"


def rollout():
    """Writes a Codex conversation started now in `root`, and returns its stored id."""
    thread, now = str(uuid.uuid4()), time.time()
    stamp = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(now))
    meta = {"id": thread, "cwd": str(root), "timestamp": stamp}
    day = agents._sessions_dir() / time.strftime("%Y/%m/%d", time.localtime(now))
    day.mkdir(parents=True, exist_ok=True)
    line = json.dumps({"type": "session_meta", "payload": meta})
    (day / f"rollout-{int(now)}-{thread}.jsonl").write_text(line + "\n")
    return agents.CODEX_PREFIX + thread


class Worker:
    transport = "proxy"

    def __init__(self, listener, answer):
        self.listener, self.answer = listener, answer
        self.closed = False
        self.asked = []
        self.turn = "t"

    def open(self, cwd, conversation, model, mode, effort):
        assert cwd == root and conversation is None and not mode
        assert effort == ("high" if model == "codex:gpt-5" else None)
        assert model in (agents.NEON, "codex:gpt-5")
        self.cid = f"{model}:role" if model == agents.NEON else rollout()
        return self.cid

    def send(self, text):
        assert "JSON" in text
        self.asked.append(text)
        # A list holds the raw text of each reply, in order.
        listed = isinstance(self.answer, list)
        if listed and isinstance(self.answer[0], dict):
            # Events in place of a reply, for a turn that fails or never ends.
            for event in self.answer:
                self.listener(event)
            return
        said = self.answer.pop(0) if listed else json.dumps(self.answer)
        self.listener({"type": "tool.start", "title": "git diff"})
        self.listener({"type": "message", "role": "assistant", "text": said})
        self.listener({"type": "turn.end", "status": "completed"})

    def interrupt(self):
        pass

    def stop(self):
        self.closed = True


REPAIR = {
    "productionBefore": 10,
    "productionAfter": 12,
    "evidence": [],
    "designChoice": "retained",
    "designReason": "The parser can reject empty fields without replacing the decoder.",
}


def exercise(provider, gate, transport="proxy"):
    parent = Parent(provider)
    fix = {
        **REPAIR,
        "addressed": ["broken"],
        "skipped": [{"title": "Old issue", "reason": "Already handled."}],
        "commits": ["abcdef12 fix: one"],
        "needsInput": [],
        "touchedFiles": ["a.py"],
    }
    answers = [
        {"trivial": True, "subtle": False, "paired": False, "why": "tiny"},
        {
            "findings": [
                {
                    "title": "broken",
                    "severity": "critical",
                    "triage": "clear-bug",
                    "category": "correctness",
                    "file": "a.py",
                    "rationale": "bad",
                },
                {
                    "title": "The fallback loses a field",
                    "severity": "warning",
                    "triage": "clear-bug",
                    "category": "correctness",
                    "file": "a.py",
                    "rationale": "missing field",
                },
            ]
        },
        [f"All done.\n{json.dumps(fix)}", json.dumps(fix)],
        {"findings": []},
        {"verdict": "READY", "summary": "fine", "whatThisDoes": "x", "whatToTest": "y"},
        gate,
        *([gate] if gate.get("environment") else []),
    ]
    workers = []

    def worker(listener):
        w = Worker(listener, answers.pop(0))
        w.send = lambda text: sent(w, text)
        w.transport = transport
        workers.append(w)
        return w

    host = converge.Host(parent, root, "41", worker, None)
    recorded = []

    def sent(role, text, send=Worker.send):
        recorded.append((role.cid, json.loads(host.path.read_text()).get("roles")))
        send(role, text)

    host.stamp = lambda *_args, **_kwargs: None
    host.model = agents.NEON if provider == agents.ANTIGRAVITY else "codex:gpt-5"
    host.saved = {"conversation": "test", "run": provider}
    host.path.parent.mkdir(exist_ok=True)
    host.run(
        {
            "cwd": str(root),
            "base": "origin/main",
            "gate": "make test",
            "branchFiles": ["a.py"],
            "cycleCap": 5,
        },
        "t1",
    )
    # A crash during a role in the shared server leaves its conversation on disk. An ended role
    # or one on a private server leaves nothing.
    shared = provider == agents.CODEX and transport == "proxy"
    assert recorded
    for cid, roles in recorded:
        role = {"conversation": cid, "home": None, "run": provider}
        assert roles == ([role] if shared else None), recorded
    assert not host.saved.get("roles")
    events = parent.log.read()
    runs = [e for e in events if e["type"] == "workflow"]
    assert runs and not answers and all(w.closed for w in workers), events[-3:]
    assert any(e["type"] == "workflow.now" for e in events)
    # The fixer that answered in prose corrects itself, and no other role is asked twice.
    assert [len(w.asked) for w in workers[:4]] == [1, 1, 2, 1]
    assert "Do not repeat any work" in workers[2].asked[1]
    assert "/skills/converge/apply.md" in workers[2].asked[0]
    assert "read the entire cumulative branch diff" in workers[2].asked[0]
    assert "diff origin/main...HEAD" in workers[2].asked[0]
    last = runs[-1]
    assert last["budget"] == 5 and last["steps"][-1]["cycle"] == (
        3 if gate.get("environment") else 2
    ), last
    assert last["steps"][1]["result"] == "1 fixed, 1 skipped", last
    assert [(f["state"], f["commit"]) for f in last["findings"]] == [
        ("fixed", "abcdef1"),
        ("later", None),
    ], last
    assert [s["phase"] for s in last["steps"]] == ["Review", "Fix", "Review", "Verdict", "Gate"] + (
        ["Gate"] if gate.get("environment") else []
    )
    if gate.get("environment"):
        # The resumed gate may be blocked once more before it passes.
        answers.extend([gate, {"passed": True, "summary": "recovered"}])
        host.run(host.saved["args"], "resume")
        assert host.flow.outcome == "ready" and not answers and len(workers) == 9
    return last


began = time.time()
for provider in (agents.CODEX, agents.ANTIGRAVITY):
    assert exercise(provider, {"passed": True, "summary": "green"})["outcome"] == "ready"
    assert (
        exercise(provider, {"passed": False, "environment": True, "summary": "no device"})[
            "outcome"
        ]
        == "gate-blocked"
    )
green = {"passed": True, "summary": "green"}
assert exercise(agents.CODEX, green, transport="stdio")["outcome"] == "ready"


def decision_card(provider):
    """The board asks after the report and returns the picks to the same conversation."""
    from pullman import account_mover, drivers
    from pullman.actions import pr_sessions

    def connect(fresh):
        parent = Parent(provider)
        parent.session = sessions.session_name(pr, "converge")
        parent.log = EventLog(log_path(parent.session))
        board = drivers.Drivers()
        board.add(parent.session, parent)
        host = converge.Host(parent, root, "41", None, None)
        host.attach("card", fresh=fresh)
        return board, parent, host

    pr = "81" if provider == agents.CODEX else "82"
    board, parent, host = connect(True)
    questions = [
        {
            "title": "Scope",
            "question": "Extend the filter?",
            "why": "The examples are hypothetical.",
            "finding": "Filter",
            "recommended": "keep  it",
            "options": [
                {"label": "Keep it", "consequence": "Leave the rule alone."},
                {"label": "Extend it", "consequence": "Include more inputs."},
            ],
        },
        {
            "title": "Scope",
            "question": "Which inputs?",
            "finding": "Inputs",
            "recommended": "Only documented ones",
            "options": [{"label": "All"}],
        },
    ]

    def report(stop, turn, items):
        args = {"base": "origin/main"}
        host.save(stop=stop, questions=items, args=args, tree="same")
        with patch("pullman.converge.tree_hash", return_value="same"):
            host.report({"stop": stop, "needsInput": items}, args)
        assert "question card" in parent.sent[-1]
        parent._emit("turn.start", turn=turn)
        parent._emit("message", turn=turn, role="user", text=parent.sent[-1])
        assert not board.asked(parent.session)
        parent._emit("turn.end", turn=turn, status="completed")
        assert board.facts(time.time())[parent.session][0] == "waiting_input"
        return next(e for e in reversed(parent.log.read()) if e["type"] == "approval.request")

    def answer(card, picks):
        board.command(
            parent.session,
            {
                "command": "approve",
                "request": card["request"],
                "decision": "accept",
                "answers": picks,
            },
        )

    def refused(card, picks):
        try:
            answer(card, picks)
        except AgentError:
            return
        raise AssertionError("accepted an incomplete or stale reply")

    card = report("needs-input", "report1", questions)
    assert pr_sessions.busy_reason(pr, "converge", None, parent) == "it waits for an answer"
    assert pr_sessions.asks_already(pr, None, board)
    assert card["kind"] == "question" and card["turn"] == "report1"
    first, second = card["questions"]
    assert first["id"] != second["id"] and second["other"]
    assert "hypothetical" in first["question"] and "Extend the filter?" in first["question"]
    assert first["options"][0] == {
        "label": "Keep it",
        "description": "Recommended. Leave the rule alone.",
    }
    assert "Recommended" not in first["question"]
    assert second["question"] == "Recommended: Only documented ones.\n\nWhich inputs?"
    assert second["options"] == [{"label": "All"}]
    assert not host.answered()
    refused(card, {first["id"]: "Keep it"})
    picks = {first["id"]: "Keep it", second["id"]: "Only documented cases"}
    with patch.object(parent, "send", side_effect=AgentError("busy")):
        refused(card, picks)
    assert board.asked(parent.session) and not host.answered()
    # Simulate losing the board without a clean exit.
    board, parent, host = connect(False)
    assert board.asked(parent.session)["more"] == 1
    again = next(e for e in reversed(parent.log.read()) if e["type"] == "approval.request")
    refused(card, picks)
    answer(again, picks)
    assert not pr_sessions.busy_reason(pr, "converge", None, parent)
    assert not pr_sessions.asks_already(pr, None, board)
    assert host.answered() and not board.asked(parent.session)
    assert len(parent.sent) == 1 and all(v in parent.sent[0] for v in picks.values())
    refused(again, picks)
    board, parent, host = connect(False)
    assert not board.asked(parent.session)
    card = report("needs-approval", "report2", [])
    (q,) = card["questions"]
    assert any("5" in o["label"] for o in q["options"])
    answer(card, {q["id"]: "Only two more cycles"})
    assert "Only two more cycles" in parent.sent[-1] and host.answered()
    card = report("needs-approval", "pause", [])
    before = len(parent.sent)
    answer(card, {q["id"]: "Keep Converge paused"})
    assert not host.answered() and not board.asked(parent.session) and len(parent.sent) == before
    closed = [e for e in parent.log.read() if e["type"] == "approval.resolved"]
    assert closed[-1]["decision"] == "decline" and closed[-1]["replied"], closed[-1]
    assert sum("replied" in e for e in closed) == 1, closed
    board, parent, host = connect(False)
    assert not board.asked(parent.session)
    card = report("needs-input", "report3", questions)
    parent._emit("turn.start", turn="reply")
    parent._emit("message", turn="reply", role="user", text="Let us discuss first.")
    refused(card, picks)
    assert not board.asked(parent.session)

    # A message steered into the report keeps its question, and so does a cut-off report that a
    # later turn finishes.
    for turn, text in (
        ("report4", "Keep it short."),
        ("moved", account_mover.CARRY_ON_PROMPT),
        ("resumed", account_mover.RESUMED_PROMPT),
    ):
        parent._emit("turn.start", turn="report4")
        parent._emit("message", turn="report4", role="user", text=converge.REPORTED)
        if turn != "report4":
            parent._emit("turn.end", turn="report4", status="interrupted")
            parent._emit("turn.start", turn=turn)
        parent._emit("message", turn=turn, role="user", text=text)
        assert not board.asked(parent.session)
        parent._emit("turn.end", turn=turn, status="completed")
        assert board.asked(parent.session)
        board, parent, host = connect(False)
        assert board.asked(parent.session)
    # Asked again, the question returns on a new card, even after it was dismissed.
    for turn, dismissed, prompt in (
        ("reask", False, OLD_REASK_PROMPT),
        ("reask-dismissed", True, account_mover.REASK_PROMPT),
    ):
        old = host.card["request"]
        if dismissed:
            decline = {"command": "approve", "request": old, "decision": "decline"}
            board.command(parent.session, decline)
        parent._emit("turn.start", turn=turn, prompt=prompt)
        assert not board.asked(parent.session)
        parent._emit("turn.end", turn=turn, status="completed")
        assert board.asked(parent.session) and host.card["request"] != old
        board, parent, host = connect(False)
        assert board.asked(parent.session)
    # A turn that hands a typed answer to the run asks only when the run is refused.
    for turn, refusal in (("handoff", None), ("handoff-refused", AgentError("no reply"))):
        parent._emit("turn.start", turn="typed")
        parent._emit("message", turn="typed", role="user", text="Keep it.")
        parent._emit("turn.end", turn="typed", status="completed")
        before = len(parent.log.read())
        with (
            patch.object(host, "arguments", side_effect=refusal, return_value={}),
            patch.object(host, "run") as run,
        ):
            parent._emit("turn.start", turn=turn, prompt=account_mover.REASK_PROMPT)
            parent._emit("message", turn=turn, role="assistant", text="PULLMAN_CONVERGE {}")
            parent._emit("turn.end", turn=turn, status="completed")
            host.thread.join(10)
        logged = [e["type"] for e in parent.log.read()[before:]]
        asked = ["notice", "approval.request"] if refusal else []
        assert logged == ["turn.start", "message", "turn.end", *asked], logged
        assert run.called != bool(refusal)
    # Once answered, a turn the board carries on asks nothing again.
    answer(host.card, picks)
    parent._emit("turn.start", turn="answered", prompt=account_mover.RESUMED_PROMPT)
    parent._emit("turn.end", turn="answered", status="completed")
    assert not board.asked(parent.session)

    # A failed report or one that already asked through a native tool needs no second form.
    for turn in ("failed", "native"):
        parent._emit("turn.start", turn=turn, prompt=converge.REPORTED)
        if turn == "native":
            parent._emit("approval.request", turn=turn, request="tool", kind="question")
            parent._emit("approval.resolved", request="tool", decision="accept")
        status = "failed" if turn == "failed" else "completed"
        parent._emit("turn.end", turn=turn, status=status)
        assert not board.asked(parent.session)
    board, parent, host = connect(False)
    assert not board.asked(parent.session)


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    decision_card(provider)


def compare_verdicts(provider):
    """The hosted loop compares causes before stopping on two reports from the same place."""
    parent = Parent(provider)
    clean = {"findings": []}
    verdict = {
        "verdict": "ADDRESS_FIRST",
        "summary": "Fix this",
        "whatThisDoes": "x",
        "whatToTest": "y",
    }
    place = "src/" + "some/long/path/" * 6 + "file.py:1"
    first = place + " Missing input crashes the parser."
    second = place + " An empty field shifts the next column."
    fix = {
        **REPAIR,
        "addressed": ["x"],
        "commits": ["abc"],
        "skipped": [],
        "needsInput": [],
        "touchedFiles": [],
    }
    answers = [
        {"trivial": True, "subtle": False, "paired": False, "why": "tiny"},
        clean,
        {**verdict, "blockers": [first]},
        fix,
        clean,
        {**verdict, "blockers": [second]},
        {"cycle": 0, "matches": []},
        fix,
        clean,
        {**verdict, "verdict": "READY"},
    ]
    host = converge.Host(
        parent, root, "41", lambda listener: Worker(listener, answers.pop(0)), None
    )
    host.stamp = lambda *_args, **_kwargs: None
    host.model = agents.NEON if provider == agents.ANTIGRAVITY else "codex:gpt-5"
    host.run({"cwd": str(root), "base": "origin/main", "gate": "none"}, "t1")
    assert not answers and host.flow.outcome == "ready", host.flow.outcome
    assert [a["label"] for a in host.flow.agents][6:8] == ["compare:verdict:2", "fix:verdict:2"]


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    compare_verdicts(provider)


def extend(provider):
    """Spend 15 cycles, answering a partial batch, then add five after a prompt edit."""
    parent = Parent(provider)
    answers, workers = [], []

    def worker(listener):
        workers.append(Worker(listener, answers.pop(0)))
        return workers[-1]

    host = converge.Host(parent, root, "41", worker, None)
    host.model = agents.NEON if provider == agents.ANTIGRAVITY else "codex:gpt-5"
    host.stamp = lambda *_args, **_kwargs: None
    host.saved = {"conversation": "test", "run": provider}
    args = {
        "cwd": str(root),
        "base": "origin/main",
        "gate": "none",
        "approvedCycles": 10,
        "objective": "limit the input",
    }
    question = {
        "finding": "pending",
        "title": "Limit?",
        "question": "How many?",
        "why": "capacity",
        "options": [],
    }
    fix = {
        **REPAIR,
        "addressed": ["done"],
        "commits": ["abc"],
        "skipped": [],
        "needsInput": [],
        "touchedFiles": ["a"],
        "pushed": True,
    }
    verdict = {"verdict": "ADDRESS_FIRST", "summary": "fix", "whatThisDoes": "x", "whatToTest": "y"}
    clean = {"findings": []}
    answers.extend(
        [
            {"trivial": True, "paired": False, "subtle": False, "why": "small"},
            clean,
            {**verdict, "blockers": ["done", "pending"]},
            {**fix, "needsInput": [question]},
        ]
    )
    host.run(args, "start")
    assert host.saved["stop"] == "needs-input", host.saved["stop"]
    args = host.arguments({"decisions": {"pending": "Use 20"}, "guidance": "Keep the guard"})
    answers.append({**fix, "addressed": ["pending"]})
    advice = {
        "decision": "simplify",
        "evidence": "same predicate in two places",
        "design": "reuse the size check",
        "preserve": "empty input handling",
        "tests": "test_zero",
    }
    for cycle in range(2, 16):
        answers.extend([clean, {**verdict, "blockers": [f"issue {cycle}"]}])
        if cycle > 2:
            answers.append({"cycle": 0, "matches": []})
        if cycle == 2 or cycle % 3 == 0:
            answers.append(advice)
            outcome = {**fix, "designChoice": "retained", "designReason": "zero is valid"}
            if cycle == 3:
                # Correct an empty rationale in the same worker, never dispatch the edit twice.
                answers.append([json.dumps({**outcome, "designReason": " "}), json.dumps(outcome)])
            else:
                answers.append(outcome)
        else:
            answers.append(fix)
    host.run(args, "answer")
    labels = [a["label"] for a in host.flow.agents]
    assert [s for s in labels if s.startswith("simplify:")] == [
        f"simplify:{n}" for n in (2, 3, 6, 9, 12, 15)
    ]
    for i, label in enumerate(labels):
        if label.startswith("simplify:"):
            assert "limit the input" in workers[i].asked[0]
            assert "reuse the size check" in workers[i + 1].asked[0]
            assert "designReason" in workers[i + 1].asked[0]
    assert len(workers[labels.index("fix:verdict:3")].asked) == 2
    assert "Use 20" in workers[4].asked[0] and "1. done" not in workers[4].asked[0]
    assert [i for i, w in enumerate(workers) if "Keep the guard" in w.asked[0]] == [4]
    assert not answers and host.saved["stop"] == "needs-approval", host.saved["stop"]
    earlier = len(workers)
    saved = host.saved.copy()
    args = host.arguments({"approvedCycles": 5})
    original = host.schedule

    def changed(pool, msg):
        original(pool, {**msg, "prompt": msg["prompt"] + " Updated."})

    with patch.object(host, "schedule", changed):
        host.run(args, "updated")
    assert host.saved["stop"] == INTERRUPTED and len(workers) == earlier
    assert (
        host.saved["cache"] == saved["cache"]
        and host.saved["args"]["fixDecisions"] == args["fixDecisions"]
    )

    host.saved = saved
    answers.extend([clean, {**verdict, "verdict": "READY"}])
    host.run(args, "unchanged")
    assert host.saved["stop"] == "ready" and len(workers) == earlier + 2
    assert (
        host.flow.agents[-1]["label"] == "verdict:16"
        and host.flow.snapshot(host.answers)["budget"] == 20
    )

    # A result that leaves saved steps unreplayed is refused.
    cache = [*host.saved["cache"], {"key": "extra", "label": "scan:extra", "answer": {}}]
    host.saved = {**host.saved, "cache": cache}
    earlier = len(workers)
    host.run(args, "shorter")
    assert host.saved["stop"] == INTERRUPTED and len(workers) == earlier
    assert host.saved["cache"] == cache


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    with (
        patch("pullman.converge.tree_hash", return_value="same"),
        patch.object(converge.Host, "answered", return_value=True),
        patch.object(converge.Host, "refuse_conflict"),
    ):
        extend(provider)


def failed_reply(provider):
    """A failed reply holds the run and is recorded without another post."""
    parent = Parent(provider)
    workers = []
    final = {}

    def worker(listener):
        event = [e for e in parent.log.read() if e["type"] == "workflow"][-1]
        final[host.current[-1]["label"]] = event["final_stop"]
        workers.append(Worker(listener, answers.pop(0)))
        return workers[-1]

    host = converge.Host(parent, root, "41", worker, None)
    host.model = agents.NEON if provider == agents.ANTIGRAVITY else "codex:gpt-5"
    host.stamp = lambda *_args, **_kwargs: None
    host.saved = {"conversation": "test", "run": provider}
    bot = {"repo": "o/r", "pr": 41, "login": "bot", "check": "Bot", "also": [], "ci_skip": []}
    bot["request"] = "/review"
    asked = {"addressed": ["/review"], "skipped": [], "commits": [], "needsInput": []}
    asked["touchedFiles"] = []
    thread = dict(
        key="thread:T1", source="bot", author="bot", kind="thread", version="v1", outdated=False
    )
    wrong = {"key": "thread:T1", "verdict": "reject", "summary": "add a lock"}
    wrong.update(rationale="already locked", reply="It is locked.")
    answers = [
        {"state": "missing", "head": "abc", "draft": False, "items": []},
        asked,
        {"state": "approved", "head": "abc", "draft": False, "items": [thread]},
        {"items": [wrong]},
        ["no", "still no"],
    ]
    args = {"cwd": str(root), "base": "origin/main", "gate": "make test", "reviewBot": bot}
    host.run(args, "start")
    assert not answers and host.saved["stop"] == "bot-pending", host.saved["stop"]
    reply = host.saved["cache"][4]
    assert (reply["label"], reply["answer"]) == ("bot:reply:1", None), reply
    # The page warns that a stop is final only during the steps that post.
    changing = {label for label, value in final.items() if value}
    assert changing == {"bot:request:1", "bot:reply:1"}, final


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    with (
        patch("pullman.converge.tree_hash", return_value="same"),
        patch.object(converge.Host, "refuse_conflict"),
    ):
        failed_reply(provider)


def answered_review(provider, cycle):
    """An answer asked for after a cycle that changed nothing reaches the fixer on a resume."""
    item = {"key": "review:1", "source": "bot", "author": "bot", "kind": "review"}
    read = {"head": "h1", "draft": False, "items": [{**item, "version": "v1", "outdated": False}]}
    judged = {"key": "review:1", "summary": "s", "rationale": "r"}
    ask = [{**read, "state": "changes"}, {"items": [{**judged, "verdict": "ask"}]}]
    earlier = {**read, "state": "waiting", "items": [{**read["items"][0], "key": "review:2"}]}
    answers = (
        [earlier, {"items": [{**judged, "key": "review:2", "verdict": "reject"}]}]
        if cycle == 2
        else []
    )
    answers.extend(ask)
    workers = []

    def worker(listener):
        workers.append(Worker(listener, answers.pop(0)))
        return workers[-1]

    host = converge.Host(Parent(provider), root, "41", worker, None)
    host.stamp = lambda *_args, **_kwargs: None
    host.model = agents.NEON if provider == agents.ANTIGRAVITY else "codex:gpt-5"
    host.saved = {"conversation": "test", "run": "r"}
    bot = {"repo": "o/r", "pr": 41, "login": "bot", "check": "Bot"}
    args = {"cwd": str(root), "base": "origin/main", "gate": "ci", "reviewBot": bot}
    host.run(args, "t1")
    key = host.saved["questions"][0]["finding"]
    assert host.flow.outcome == "needs-input" and key == f"bot review 1 @c{cycle}.h1.v1", key
    fix = {**REPAIR, "addressed": [], "skipped": [], "needsInput": [], "touchedFiles": ["a.py"]}
    if cycle == 1:
        ask[0] = {**read, "state": "approved", "items": [{**read["items"][0], "outdated": True}]}
        ask[1] = {"items": [{**judged, "verdict": "reject"}]}
    answers += [*ask, {**fix, "commits": ["abc"], "pushed": False}]
    host.run({**args, "decisions": {key: "Fix it"}}, "t2")
    assert not answers and host.flow.agents[-1]["label"] == f"fix:review:{cycle}", host.flow.agents
    assert f"{key} => Fix it" in workers[-1].asked[0]


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    for cycle in (1, 2):
        answered_review(provider, cycle)


def waiting_launch():
    """A session still waiting for its id never takes the conversation of an ended role."""
    session = sessions.Session(sessions.session_name("41", "main"), "41", "main", 0.0)
    # A later fresh Converge replaces the record of the runs above.
    converge.Host(Parent(agents.CODEX), root, "41", None, None).attach("next", fresh=True)
    # Without a prompt, and with one that Codex stored rewritten.
    for at, probe in ((began, ""), (began - agents.PROMPT_MATCH_GRACE, "ship it")):
        workflow.set_codex_launch("41", "main", at, root, probe)
        launch = workflow.codex_launch("41", "main")
        assert agents.find_launched(launch), "no role left a conversation to take"
        assert not resumable_conversation("41", "main", root)
        assert conversations.follow([session]) == {}
        own = rollout()
        assert resumable_conversation("41", "main", root)
        assert conversations.follow([session]) == {session.name: own}


waiting_launch()


# Go through the PR button, real drivers, wire protocols and stamps, including
# a permission request from a background worker with its own request ids.
def integrated(provider):
    import os
    import subprocess
    import sys
    from unittest.mock import Mock, patch

    from pullman import config, drivers
    from pullman.actions import pr_sessions
    from pullman.actions.common import ActionError
    from pullman.providers import prruns

    cwd = root / provider
    cwd.mkdir()

    def git(*args):
        subprocess.run(["git", *args], cwd=cwd, check=True, capture_output=True)

    git("init", "-b", "topic")
    git(
        "-c",
        "user.name=test",
        "-c",
        "user.email=test@example.com",
        "commit",
        "--allow-empty",
        "-m",
        "initial",
    )
    git("branch", "origin/main")
    model = agents.NEON if provider == agents.ANTIGRAVITY else "codex:gpt-5"
    cfg = config.parse(
        f'name="rocket"\n[actions]\npreset="pullman"\n[converge]\nmodel="{model}"\n'.encode(),
        None,
        cwd,
    )
    argv = [sys.executable, str(Path(__file__).with_name("converge-provider.py")), provider]
    options = (
        {"argv": argv, "env": dict(os.environ)}
        if provider == agents.ANTIGRAVITY
        else {"proxy_argv": ["false"], "stdio_argv": argv, "timeout": 4}
    )
    board = drivers.Drivers({provider: options}, cfg=cfg)
    engine = Mock()
    engine.exists.return_value = False
    engine.live.return_value = []
    number = "45" if provider == agents.CODEX else "46"
    name = f"rocket-pr-{number}-converge"

    def launched(asked=None, on=board):
        return pr_sessions.converge_launch(number, "converge", asked, "/converge", None, on)[0]

    settings.set_personal("repo", {"job_main": "haiku", "job_converge": "sonnet"})
    assert (launched("opus"), launched()) == ("opus", "sonnet")
    settings.set_personal("repo", {"job_converge": None})
    assert launched() == model
    # Without a configured model the launch follows PR sessions.
    assert launched(on=None) is None and settings.job_model("converge") == "haiku"
    settings.set_personal("repo", {"job_main": None})

    def press(**more):
        pr_sessions.session_action(
            cwd,
            {"pr": number, "action": "converge", **more},
            cwd=cwd,
            drivers=board,
            engine=engine,
            pulls=[{"number": int(number), "branch": "topic", "base": "main"}],
            actions=cfg.actions,
        )

    # A crashed run on another account, whose role this board cannot stop.
    lost = [{"conversation": "codex:lost", "home": "/elsewhere"}]
    converge.record_path(name).parent.mkdir(exist_ok=True)
    converge.record_path(name).write_text(json.dumps({"conversation": "c0", "roles": lost}))
    foreign = {"PULLMAN_BOARD": "other", "PULLMAN_STATE_DIR": str(root / "state")}
    with (
        # A board started from another board's session inherits these.
        patch.dict(os.environ, foreign),
        patch("pullman.actions.claude._account_home", return_value=root),
        patch("pullman.codex_driver.daemon_installed", return_value=False),
    ):
        try:
            try:
                # The first press can only have confirmed the end of a busy session.
                press(force=True)
            except ActionError as error:
                assert error.retry and "could not be stopped" in str(error), error
                # The card of a restart nobody pressed shows only the reason.
                assert "Press again" in str(error) and "Press again" not in error.reason, error
            else:
                raise AssertionError("started beside a role that could not be stopped")
            assert board.running(name) is None
            press(force=True)
            parent = board.get(name)
            if isinstance(parent, drivers.Starting):
                parent = parent.started()
            since = time.monotonic()
            approved = False
            while time.monotonic() - since < 20:
                asked = not approved and board.asked(name)
                # Read after `asked`, so the request it saw is in the history.
                events = parent.history()
                if asked:
                    key = next(
                        e["request"] for e in reversed(events) if e["type"] == "approval.request"
                    )
                    board.command(
                        name, {"command": "approve", "request": key, "decision": "accept"}
                    )
                    approved = True
                if any(e.get("text") == "Reported." for e in events):
                    break
                time.sleep(0.03)
            else:
                raise AssertionError(events[-4:])
            assert approved == (provider == agents.ANTIGRAVITY)
            assert parent.agent == provider
            assert not board.runs_background(name)
            assert json.loads(converge.record_path(name).read_text())["roles"] == lost
            assert prruns.load(str(cwd), "topic", None)["stop"] == "ready"
            assert sessions.board() == "rocket"
            assert not list(log_path(name).parent.glob("role-*"))
        finally:
            board.end(name)
        if provider == agents.ANTIGRAVITY:
            saved_antigravity(board, cwd, number, name)


def saved_antigravity(board, cwd, number, name):
    """An ended Antigravity Converge can be read back and reopened from its PR."""
    from types import SimpleNamespace

    from pullman import server

    replies = []
    handler = SimpleNamespace(
        server=SimpleNamespace(drivers=board, board=SimpleNamespace(pull=lambda _pr: None)),
        _conversation_homes=lambda _pr: (cwd, cwd),
        _json=lambda _status, body: replies.append(body),
    )
    server.BoardHandler._resumable(handler, {"pr": [number]})
    assert list(replies[-1]["resumable"]) == ["converge"], replies
    logged = trimmed_history(EventLog(log_path(name)).read())
    server.BoardHandler._saved(handler, {"pr": [number], "kind": ["converge"]})
    saved = replies[-1]
    assert (saved["agent"], saved["session"]) == (agents.ANTIGRAVITY, name), saved
    assert saved["events"] == logged
    assert any(e.get("text") == "Reported." for e in saved["events"])
    # It has no terminal view, so a terminal's request gets the same events.
    server.BoardHandler._saved(handler, {"pr": [number], "kind": ["converge"], "cols": ["80"]})
    assert replies[-1] == saved, replies[-1]

    missing = workflow.claude_id(number, "converge")
    save_meta(name, {**load_meta(name), "missing": missing})
    server.BoardHandler._resumable(handler, {"pr": [number]})
    assert replies[-1]["resumable"] == {}, replies[-1]


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    integrated(provider)


def refused(host, request, reason):
    try:
        host.arguments(request)
    except AgentError as error:
        assert reason in str(error), error
    else:
        raise AssertionError(f"accepted {request}")


def controls():
    import subprocess
    import threading
    from types import SimpleNamespace
    from unittest.mock import Mock, patch

    from pullman import account_mover, drivers
    from pullman.providers import CommandFailed

    parent = Parent(agents.CODEX)
    entered = threading.Event()

    class Hanging(Worker):
        def send(self, text):
            assert text
            entered.set()

    workers = []

    def make(listener):
        workers.append(Hanging(listener, None))
        return workers[-1]

    host = converge.Host(parent, root, "41", make, None)
    host.model = "codex:gpt-5"
    host.stamp = Mock()
    args = {"cwd": str(root), "base": "origin/dev", "gate": "make check", "cycleCap": 5}
    thread = threading.Thread(target=host.run, args=(args, "stop-me"))
    thread.start()
    assert entered.wait(10)
    # The run goes on after the parent's own turn failed, so its state still counts.
    board = drivers.Drivers()
    board.add(parent.session, parent)
    parent.converge = host
    ask = {"request": "r1", "kind": "command", "title": "make"}
    for rest in ("idle", "error"):
        parent.state = lambda rest=rest: rest
        assert board.facts(time.time())[parent.session][0] == "working", rest
        workers[0].listener({"type": "approval.request", **ask})
        assert board.facts(time.time())[parent.session][0] == "waiting_approval", rest
        given = {"decision": "accept", "answers": {"q": "yes"}}
        workers[0].listener({"type": "approval.resolved", "request": "r1", **given})
        assert parent.log.read()[-1]["answers"] == {"q": "yes"}, rest
    # A pause also stops the session's own background commands, which are no part of the run.
    parent.stop_task = Mock()
    board.stop_task(parent.session, "exec-1")
    parent.stop_task.assert_called_once_with("exec-1")
    assert not host.cancel.is_set()
    del parent.state, parent.converge
    parent.listener = None
    host.command({"command": "stop_workflow", "item": host.flow.item})
    thread.join(10)
    assert not thread.is_alive() and workers[0].closed and host.flow.status == "stopped"
    assert host.flow.outcome == "user"
    host.cancel.clear()
    host.command({"command": "stop_workflow", "item": host.flow.item})
    assert not host.cancel.is_set()
    try:
        host.command({"command": "stop_workflow", "item": "unknown"})
    except AgentError:
        pass
    else:
        raise AssertionError("stopped a workflow it does not run")
    host.worker = lambda listener: Worker(listener, {"prose": True})
    host.run(args, "invalid")
    assert host.flow.status == "failed" and not parent.sent
    host.saved = {"conversation": "c", "run": "r"}
    with patch("pullman.agent_driver.write_json", side_effect=OSError("disk full")):
        try:
            host.run(args, "unsaved")
        except OSError:
            pass
        else:
            raise AssertionError("ran without saving its state")
    assert "args" not in host.saved and "stop" not in host.saved
    answers = [
        {"trivial": True, "subtle": False, "paired": False, "why": "tiny"},
        {"findings": []},
        {"verdict": "READY", "summary": "fine", "whatThisDoes": "x", "whatToTest": "y"},
    ]
    host.worker = lambda listener: Worker(listener, answers.pop(0))
    host.run({**args, "gate": "none"}, "saved")
    assert host.saved["stop"] == "ready" and not answers
    host.saved = {"args": args, "stop": "needs-approval", "tree": "same"}
    with patch("pullman.converge.tree_hash", return_value="same"):
        refused(host, {"approvedCycles": 2}, "Reply to its report")
        reported = converge.REPORTED + " The board"
        for by_board in (reported, OLD_REASK_PROMPT, *account_mover.BOARD_PROMPTS):
            parent._emit("message", role="user", text=by_board)
            refused(host, {"approvedCycles": 2}, "Reply to its report")
        parent._emit("message", role="user", text="Yes, two more")
        refused(host, {}, "approval for more cycles")
        refused(host, {"approvedCycles": 6}, "at most 5 more at a time")
        assert host.arguments({"approvedCycles": 2})["approvedCycles"] == 2
        asked = {"title": "Keep this?", "finding": "old flag"}
        host.saved.update(stop="needs-input", questions=[asked])
        parent._emit("message", role="user", text=converge.REPORTED)
        parent._emit("approval.request", request="q1", kind="question")
        refused(host, {"decisions": {"Keep this?": "yes"}}, "Reply to its report")
        parent._emit("approval.resolved", request="q1", decision="accept")
        for unasked in ("Drop that?", "Keep", ""):
            decisions = {"Keep this?": "yes", unasked: "yes"}
            refused(host, {"decisions": decisions}, "never asked about")
        # A typed reply still counts after the board's prompt about the closed question.
        for text in (converge.REPORTED, "Yes, keep it", account_mover.REASK_PROMPT):
            parent._emit("message", role="user", text=text)
        by_finding = host.arguments({"decisions": {"Old  flag": "yes"}})
        assert by_finding["decisions"] == {"Old  flag": "yes"}
        first = host.arguments({"decisions": {"Keep this?": "yes"}})
        assert first["escalations"] == host.saved["questions"]
        host.saved.update(args=first, questions=[{"title": "And this?"}])
        second = host.arguments({"decisions": {"And this?": "no"}})
        assert second["escalations"] == [asked, {"title": "And this?"}]
        assert second["decisions"] == {"Keep this?": "yes", "And this?": "no"}
        scope = {"title": "scope: apps/web is outside this branch"}
        for bot in (False, True):
            pending = [
                {**asked, "fixDispatch": 1},
                {"title": "Delete it?", "finding": "unused flag", "fixDispatch": 1},
            ]
            # The loop keys an empty finding by its title, so the raw answer is no source of keys.
            raw = {"needsInput": [{**q, "finding": ""} for q in pending]}
            host.saved.update(
                args={**args, "reviewBot": bot},
                cache=[{"label": "fix:review:1", "answer": raw}],
                questions=[*pending, scope],
            )
            refused(host, {"decisions": {"Keep this?": "yes"}}, "never asked about")
            refused(host, {"decisions": {"old flag": "yes"}}, "every pending fixer")
            choices = {"old flag": "yes", "unused flag": "no"}
            refused(host, {"decisions": choices}, "scope question")
            resumed = host.arguments({"decisions": {**choices, scope["title"]: "Keep it"}})
            assert resumed["fixDecisions"] == {"1": choices}
            assert resumed["decisions"] == {scope["title"]: "Keep it"}
            assert resumed["escalations"] == [scope]
        host.saved.update(args=first, questions=[asked], cache=[])
    refused(host, {"decisions": {"Keep this?": "yes"}}, "tree changed")
    # A stopped run got no report, so the board itself checks for a conflict with the base.
    host.saved = {"args": args, "stop": "stopped", "tree": "same"}
    found = b"base-check: CONFLICT\nconflict: a.py\nconflict: b.py\n"
    late = subprocess.TimeoutExpired("bash", converge.CONFLICT_WAIT)
    with (
        patch("pullman.converge.tree_hash", return_value="same"),
        patch("pullman.converge.subprocess.run") as check,
    ):
        check.return_value = SimpleNamespace(returncode=1, stdout=found)
        refused(host, {}, "conflicts with origin/dev in a.py, b.py. Rebase it")
        assert check.call_args.args[0][2:] == ["--root", str(root), "--base", "origin/dev"]
        assert Path(check.call_args.args[0][1]).is_file()
        for code in (0, 2):
            check.return_value = SimpleNamespace(returncode=code, stdout=b"")
            assert host.arguments({}) == args
        check.side_effect = late
        assert host.arguments({}) == args

    def fake_git(argv):
        if "nope" in argv[-1]:
            raise CommandFailed("git -C root: fatal: bad revision")
        return b"a\r.py\0b\xff.py\0"

    pushed = SimpleNamespace(push="ready", territories=("apps",))
    cfg = SimpleNamespace(github=None, gate=None, converge=pushed, repo_root=root, name="board")
    rules = root / ".pullman/rules/converge.md"
    rules.parent.mkdir(parents=True)
    rules.write_text("Name the platform.")
    host = converge.Host(parent, root, "41", make, cfg)
    with patch("pullman.converge.run_bytes", side_effect=fake_git):
        host.launch()
        refused(host, {"base": "origin/main"}, "could not read this PR's base")
        host.launch("main")
        args = host.arguments({"base": "origin/main"})
        assert args["branchFiles"] == ["a\r.py", "b\udcff.py"]
        assert args["territories"] == ["apps"]
        targeted = host.arguments({"base": "origin/main", "objective": "keep the field order"})
        assert targeted["objective"] == "keep the field order"
        assert args["rules"].endswith("Name the platform.")
        host.launch("nope")
        refused(host, {"base": "origin/nope"}, "git diff failed: git -C root: fatal: bad revision")
        host.launch("release@2")
        assert host.arguments({"base": "origin/release@2"})["base"] == "origin/release@2"
        host.launch("release/2")
        assert (
            'PULLMAN_CONVERGE {"base": "origin/release/2", "objective": "..."}' in parent.sent[-1]
        )
        refused(host, {"base": "origin/main"}, "origin/main, but this PR targets origin/release/2")
        assert host.arguments({"base": "origin/release/2"})["base"] == "origin/release/2"
        # The board supplies what step 2 reads, so a session without a `pullman` command converges.
        run = SimpleNamespace(run="make test")
        for github, gate, push, gated in (
            (None, None, "ready", "none"),
            (None, run, "ready", "make test"),
            (SimpleNamespace(review_bot=object()), run, "each-fix", "ci"),
        ):
            cfg.github, cfg.gate, cfg.converge.push = github, gate, "ready"
            host.launch("main")
            said = " ".join(parent.sent[-1].split())
            assert "skip step 2 and never run `pullman context --rules converge`, since" in said
            assert "for this whole Converge, in the prologue and again when you report" in said
            assert said.endswith("Name the platform.")
            assert f"The push mode is `{push}`. The gate is `{gated}`" in said


controls()


def rejoined(parent):
    """Logs what an Antigravity reattach does, and returns the last event before it."""
    seen = parent.log.seq
    for name in ("exited", "starting"):
        parent.log.append(parent.session, "state", {"state": name})
    return seen


class Orphan:
    """A role whose turn still runs in the shared server after its board crashed."""

    def __init__(self, calls):
        self.calls, self.turn = calls, None
        self.transport = None

    def open(self, cwd, conversation):
        assert cwd == root
        if conversation == "codex:gone":
            raise AgentError("no such thread")
        self.calls.append(conversation)
        private = conversation == "codex:private"
        self.transport = "stdio" if private else "proxy"
        self.turn = None if private or conversation == "codex:unread" else "t"

    def state(self):
        return "working" if self.transport == "proxy" else "idle"

    def interrupt(self):
        self.calls.append("interrupt")

    def stop(self):
        self.calls.append("stop")


ORPHANS = [
    {"conversation": "codex:gone", "home": None},
    {"conversation": "codex:unread", "home": None},
    {"conversation": "codex:private", "home": None},
    {"conversation": "codex:elsewhere", "home": "/other"},
    {"conversation": "codex:fixer", "home": None},
]


def crashed(provider, disk_full=False):
    """A board that died mid-run leaves a log whose run and request nobody can answer."""
    from unittest.mock import patch

    parent = Parent(provider)
    calls = []
    host = converge.Host(parent, root, "41", lambda _listener: Orphan(calls), None)
    host.path.parent.mkdir(exist_ok=True)
    roles = ORPHANS if provider == agents.CODEX else []
    record = {"conversation": "c1", "stop": "running", "args": {"cwd": str(root)}, "roles": roles}
    host.path.write_text(json.dumps(record))
    before = parent.log.seq
    for run in ("older", "lost"):
        parent._emit(
            "workflow",
            turn="t",
            item="i",
            run=run,
            status="running",
            ended=None,
            steps=[{"phase": "Review", "state": "done"}, {"phase": "Fix", "state": "running"}],
            findings=[{"id": "1", "state": "fixing"}, {"id": "2", "state": "fixed"}],
        )
    parent._emit("approval.request", turn="t", request="flow-i-1-7", kind="command")
    parent._emit("approval.request", turn="t", request="own", kind="command")
    seen = rejoined(parent) if provider == agents.ANTIGRAVITY else None
    refusal = OSError("disk full") if disk_full else None
    write = agent_driver.write_json
    with patch("pullman.agent_driver.write_json", wraps=write, side_effect=refusal):
        host.attach("c1", seen=seen)
    assert converge.of(parent) is host
    on_disk = json.loads(host.path.read_text())["stop"]
    assert on_disk == ("running" if disk_full else "interrupted")
    assert converge.hosted(parent.session, "c1")["stop"] == "interrupted"
    events = parent.log.read(before)
    # The roles that could not be stopped stay recorded, each with a notice.
    assert host.saved["roles"] == roles[:-1]
    stopped = ["stop", "codex:unread", "stop", "codex:private", "stop"]
    stopped += ["codex:fixer", "interrupt", "stop"]
    assert calls == (stopped if roles else []), calls
    texts = [e["text"] for e in events if e["type"] == "notice"]
    assert sum("may still be editing" in text for text in texts) == len(roles[:-1]), texts
    assert texts[-1].endswith(converge.RESTARTED), texts
    assert [e["request"] for e in events if e["type"] == "approval.resolved"] == ["flow-i-1-7"]
    runs = [e for e in events if e["type"] == "workflow"]
    assert [r["run"] for r in runs] == ["older", "lost", "lost"], runs
    last = runs[-1]
    assert last["status"] == "stopped" and last["ended"], last
    assert last["outcome"] == "interrupted", last
    assert [s["state"] for s in last["steps"]] == ["done", "stopped"]
    assert [f["state"] for f in last["findings"]] == ["open", "fixed"]
    refused(host, {}, "Start a fresh Converge")
    # A fresh run also stops the roles of a run whose session never came back.
    calls.clear()
    host.path.write_text(json.dumps({**record, "roles": roles[-1:]}))
    converge.clear_roles(parent.session, root, lambda _home: Orphan(calls))
    fresh = converge.Host(Parent(provider), root, "41", None, None)
    fresh.attach("c1b", fresh=True)
    assert calls == (stopped[-3:] if roles else []), calls
    assert not converge.hosted(parent.session, "c1b").get("roles")
    if not roles:
        return

    # Roles that cannot be stopped refuse a fresh run until a forced one follows a refusal that
    # named them all. They stay recorded.
    def clear(force):
        def worker(home):
            if home:
                raise AgentError("another account")
            return Orphan(calls)

        converge.clear_roles(parent.session, root, worker, force)

    left = roles[:-1]
    for named, force in (([], True), (left[:1], True), (left, False)):
        host.path.write_text(json.dumps({**record, "named": named}))
        try:
            clear(force)
        except converge.RolesLeft as error:
            assert "may still be editing" in str(error) and "another account" in str(error), error
        else:
            raise AssertionError("started beside a role that could not be stopped")
        saved = converge.hosted(parent.session, "c1")
        assert saved == {**record, "roles": left, "named": left}, saved
    clear(True)
    assert converge.hosted(parent.session, "c1") == {**record, "roles": left}
    fresh.attach("c1c", fresh=True)
    assert converge.of(fresh.parent) is fresh
    assert converge.hosted(parent.session, "c1c")["roles"] == left


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    crashed(provider)
    crashed(provider, disk_full=True)


def leftovers():
    """Every fresh Converge stops a crashed run's Codex role first, whatever it starts in."""
    from types import SimpleNamespace
    from unittest.mock import Mock, patch

    from pullman import config, drivers
    from pullman.actions import pr_sessions
    from pullman.actions.common import ActionError

    name, home = "rocket-pr-49-converge", str(root)
    record = converge.record_path(name)
    engine = Mock()
    engine.exists.return_value = False
    engine.live.return_value = []
    calls, homes = [], []

    def role(_session, home=None, **_options):
        homes.append(home)
        return Orphan(calls)

    def press(board, command, **more):
        pr_sessions.session_action(
            root,
            {"pr": "49", "action": "converge", **more},
            cwd=root,
            engine=engine,
            drivers=board,
            actions=config.ActionsConfig({"converge": command}),
        )

    def refuses(reason, *args, **more):
        try:
            press(*args, **more)
        except ActionError as error:
            assert error.retry and reason in str(error), error
        else:
            raise AssertionError(f"started although {reason}")

    for view, model, command in (
        ("agent", "opus", "/converge"),
        ("terminal", "opus", "/converge"),
        ("agent", "codex:gpt-5", "/mine"),
        ("agent", agents.NEON, "/converge"),
    ):
        case = view, model, command
        cfg = SimpleNamespace(converge=SimpleNamespace(model=model))
        board = drivers.Drivers(cfg=cfg)
        calls.clear()
        homes.clear()
        with (
            patch.dict(drivers.DRIVERS, {agents.CODEX: role}),
            patch("pullman.actions.claude._account_home", return_value=root),
            patch("pullman.settings.session_view", return_value=view),
            patch.object(pr_sessions, "_terminal_line", return_value=""),
            patch.object(pr_sessions, "_open_in_driver") as driven,
            patch.object(pr_sessions, "_open_in_terminal", return_value=(name, None)) as typed,
        ):
            opened, other = (driven, typed) if view == "agent" else (typed, driven)
            fixer = {"conversation": "codex:fixer", "home": home}
            record.write_text(json.dumps({"conversation": "c0", "roles": [fixer]}))
            # A live run that nobody agreed to end keeps its roles.
            busy = Parent(agents.CLAUDE)
            busy.session, busy.state = name, lambda: "working"
            held = drivers.Drivers(cfg=cfg)
            held.add(name, busy)
            refuses("is busy", held, command)
            assert not calls and not opened.called, case

            press(board, command)
            assert opened.call_count == 1 and not other.called, case
            assert calls == ["codex:fixer", "interrupt", "stop"] and homes == [home], (case, calls)
            assert json.loads(record.read_text())["roles"] == [], case

            gone = {"conversation": "codex:gone", "home": home}
            record.write_text(json.dumps({"conversation": "c0", "roles": [gone]}))
            refuses("could not be stopped", board, command, force=True)
            assert opened.call_count == 1, case
            press(board, command, force=True)
            assert opened.call_count == 2, case
            assert json.loads(record.read_text()) == {"conversation": "c0", "roles": [gone]}, case


leftovers()


def unended_turns():
    """A role whose turn did not end stays recorded unless the turn is known to be stopped."""
    from types import SimpleNamespace
    from unittest.mock import patch

    calls = []

    class Role(Worker):
        """`fault` is what goes wrong with the turn, `reopened` what a second connection finds."""

        fault = reopened = None

        def open(self, cwd, conversation, *_settings):
            assert cwd == root
            if conversation:
                calls.append("reopen")
                if self.reopened == "gone":
                    raise AgentError("the server is down")
                self.turn = "t" if self.reopened == "working" else None
            return "codex:role"

        def state(self):
            return "working" if self.turn else "idle"

        def send(self, text):
            if self.fault == "lost":
                self.turn = None
                self.listener({"type": "state", "state": "exited"})
            elif self.fault:
                host.cancel.set()
            else:
                super().send(text)

        def interrupt(self):
            if not self.turn:
                return
            calls.append("interrupt")
            if self.fault == "refused" and "reopen" not in calls:
                raise AgentError("no answer")

    parent = Parent(agents.CODEX)
    host = converge.Host(parent, root, "41", lambda listener: Role(listener, {}), None)
    host.model = "codex:gpt-5"
    host.stamp = lambda *_args, **_kwargs: None
    host.path.parent.mkdir(exist_ok=True)
    accepted = {"conversation": "codex:older", "home": None, "run": "older"}
    own = {"conversation": "codex:role", "home": None, "run": "r"}
    host.saved = {"conversation": "c6", "run": "r", "roles": [accepted]}
    host.flow = SimpleNamespace(item="i", turn="t", key="r")
    host.proc = SimpleNamespace(poll=lambda: None)
    for fault, reopened, expected, left in (
        (None, None, [], False),
        ("stopped", None, ["interrupt"], False),
        # The turn ended just before the interrupt.
        ("refused", "idle", ["interrupt", "reopen"], False),
        ("refused", "working", ["interrupt", "reopen", "interrupt"], False),
        ("refused", "gone", ["interrupt", "reopen"], True),
        ("lost", "working", ["reopen", "interrupt"], False),
        ("lost", "gone", ["reopen"], True),
    ):
        case = fault, reopened
        calls.clear()
        host.cancel.clear()
        host.saved["roles"] = [accepted]
        Role.fault, Role.reopened = fault, reopened
        try:
            host.ask({"id": 1, "prompt": "p", "schema": {"type": "object"}})
        except AgentError as error:
            assert fault and isinstance(error, converge.RolesLeft) == left, (case, error)
        else:
            assert not fault, case
        assert calls == expected, (case, calls)
        roles = [accepted, own] if left else [accepted]
        assert json.loads(host.path.read_text())["roles"] == roles, case

    # The run ends instead of starting another role, and resumes once this one is stopped.
    calls.clear()
    host.cancel.clear()
    host.saved["roles"] = [accepted]
    args = {"cwd": str(root), "base": "origin/main", "gate": "none", "cycleCap": 5}
    with patch("pullman.converge.tree_hash", return_value="same"):
        host.run(args, "t")
        assert host.flow.status == "failed" and len(host.flow.agents) == 1, host.flow.agents
        assert calls == ["reopen"] and host.saved["roles"] == [accepted, own], calls
        refused(host, {}, "could not be stopped")
        assert host.saved["roles"] == [accepted, own]
        Role.reopened = "working"
        assert host.arguments({}) == args
        assert converge.hosted(parent.session, "c6")["roles"] == [accepted]
        # A role of an earlier run is never touched.
        calls.clear()
        assert host.arguments({}) == args and not calls

    # A role in the shared server that a full disk cannot record gets no prompt. An Antigravity
    # role ends with the board and needs no record.
    Role.fault = Role.reopened = None
    workers = []

    def make(listener):
        workers.append(Role(listener, {}))
        return workers[-1]

    host.worker = make
    ask = {"id": 1, "prompt": "p", "schema": {"type": "object"}, "label": "scan:all"}
    with patch.object(workflow, "record_codex_role") as record:
        assert host.ask(ask) == {}
        record.assert_called_once_with(
            "codex:role", parent="c6", session=parent.session, label="scan:all"
        )
    workers.clear()
    with patch("pullman.agent_driver.write_json", side_effect=OSError("disk full")):
        try:
            host.ask(ask)
        except OSError as error:
            assert "disk full" in str(error), error
        else:
            raise AssertionError("ran a role that no later board could stop")
        assert not workers[0].asked and workers[0].closed
        assert host.saved["roles"] == [accepted]
        parent.agent = agents.ANTIGRAVITY
        assert host.ask(ask) == {}
        assert len(workers[1].asked) == 1 and workers[1].closed


unended_turns()


def missed_start():
    """A start line sent around a board restart either starts the run or is reported."""
    from unittest.mock import patch

    line = 'Ready.\nPULLMAN_CONVERGE {"base": "origin/main"}'

    def reattached(turn=None, provider=agents.CODEX):
        parent = Parent(provider)
        parent.turn = turn
        host = converge.Host(parent, root, "41", None, None)
        host.path.write_text(json.dumps({"conversation": "c3"}))
        host.attach("c3", seen=rejoined(parent) if provider == agents.ANTIGRAVITY else None)
        return parent, host

    def notices(parent):
        texts = [e["text"] for e in parent.log.read() if e["type"] == "notice"]
        return texts.count(f"Converge: {converge.MISSED}")

    log = Parent(agents.CODEX)
    log._emit("message", turn="m1", role="assistant", text=line, backfill=True)
    log._emit("turn.end", turn="m1", status="completed", backfill=True)
    parent, host = reattached()
    assert notices(parent) == 1 and not host.thread
    # Said once, not again at every restart.
    assert notices(reattached()[0]) == 1

    log = Parent(agents.CODEX)
    log._emit("message", turn="m2", role="assistant", text=line)
    parent, host = reattached("m2")
    with patch.object(converge.Host, "_start") as start:
        parent._emit("turn.end", turn="m2", status="completed")
        host.thread.join(10)
    assert start.call_args.args[0].startswith("PULLMAN_CONVERGE "), start.call_args
    assert notices(parent) == 1

    log = Parent(agents.ANTIGRAVITY)
    log._emit("message", turn="m3", role="assistant", text=line)
    log._emit("turn.end", turn="m3", status="completed")
    for _ in range(2):
        assert notices(reattached(provider=agents.ANTIGRAVITY)[0]) == 2
    # A line from before an earlier process ended is not reported.
    log = Parent(agents.ANTIGRAVITY)
    log._emit("message", turn="m4", role="assistant", text=line)
    log._emit("turn.end", turn="m4", status="completed")
    rejoined(log)
    assert notices(reattached(provider=agents.ANTIGRAVITY)[0]) == 2


missed_start()


def unbound():
    """A conversation the workflow cannot be bound to is ended, never left running."""
    from unittest.mock import Mock, patch

    from pullman import drivers

    name = "rocket-pr-47-converge"
    driver = Mock(agent=agents.CODEX, session=name)
    driver.open.return_value = "codex:1"
    actions = Mock()
    actions.command.return_value = "/converge"
    board = drivers.Drivers(cfg=Mock(actions=actions))
    then = Mock()
    with (
        patch.dict(drivers.DRIVERS, {agents.CODEX: lambda *_a, **_k: driver}),
        patch.object(converge.Host, "attach", side_effect=OSError("disk full")),
    ):
        pending = board.launch(name, agents.CODEX, root, then=then)
        try:
            pending.started()
        except AgentError as error:
            assert "disk full" in str(error)
        else:
            raise AssertionError("started without its workflow")
    assert driver.stop.called and not driver.detach.called and not then.called


unbound()


def stamped_phases():
    """A role that joins an earlier step of the card is stamped with its own phase."""
    from unittest.mock import Mock, call

    host = converge.Host(Parent(agents.CODEX), root, "41", None, None)
    host.flow = WorkflowRun("w1", "t1", {"workflowName": "converge"}, {}, 100.0)
    host.flow.phases = CONVERGE_PHASES
    host.answers, host.cache, host.current, host.phase = {}, [], [], None
    host.stamp = Mock()
    roles = [("bot:reply:1", "Fix"), ("gate:1", "Gate"), ("fix:gate:1", "Fix")]
    for i, (label, phase) in enumerate(roles):
        host.schedule(Mock(), {"id": i, "label": label, "phase": phase})
    assert host.stamp.call_args_list == [call("fix", 1), call("gate", 1), call("fix", 1)]


stamped_phases()


def reordered_replay():
    """No resume may repeat an edit or a GitHub write on a changed prefix."""
    from unittest.mock import Mock

    def replay(order, cache, task="Review"):
        host = converge.Host(Parent(agents.CODEX), root, "41", None, None)
        host.flow = WorkflowRun("w1", "t1", {"workflowName": "converge"}, {}, 100.0)
        host.flow.phases = CONVERGE_PHASES
        host.answers, host.cache, host.current, host.phase = {}, cache, [], None
        host.stamp, host.proc = Mock(), Mock()
        pool = Mock()
        for i, label in enumerate(order):
            phase = "Fix" if label.startswith("fix:") else "Verify"
            script = f"{converge.PLUGIN}/scripts/push"
            # `sh` in loop.js escapes an apostrophe differently.
            word = shlex.quote(script).replace("'\"'\"'", r"'\''")
            prompt = f"{task} with {script}, run bash {word} --wait"
            host.schedule(pool, {"id": i, "label": label, "phase": phase, "prompt": prompt})
        return host.current, pool.submit.call_count

    for label in ("fix:review:1", "bot:reply:1", "bot:request:1"):
        asked = ["verify:tests", "verify:errors", label]
        cache, started = replay(asked, [])
        assert started == 3
        for entry in cache:
            entry["answer"] = {}
        assert replay(asked, cache)[1] == 0
        for folder in ("/elsewhere/plugin", "/else where/plugin", "/else'where/plugin"):
            with patch.object(converge, "PLUGIN", Path(folder)):
                assert replay(asked, cache)[1] == 0, folder
        swapped = [asked[1], asked[0], asked[2]]
        for order, task in ((swapped, "Review"), (asked, "Check"), (asked, "Review")):
            if (order, task) == (asked, "Review"):
                del cache[-1]["answer"]
            try:
                replay(order, cache, task)
            except AgentError as error:
                assert str(error) == converge.HALF_DONE, error
            else:
                raise AssertionError(f"repeated {label}")


reordered_replay()


def dead_roles():
    """A role without a usable answer goes to the loop's own fallbacks, except a finder."""
    dead = ("no", "still no")
    finding = {
        "title": "broken",
        "severity": "critical",
        "triage": "clear-bug",
        "category": "correctness",
        "file": "a.py",
        "rationale": "bad",
    }
    triage = {"trivial": False, "subtle": False, "paired": False, "why": "code"}

    def drive(*answers):
        left = list(answers)
        parent = Parent(agents.CODEX)
        host = converge.Host(
            parent, root, "41", lambda listener: Worker(listener, left.pop(0)), None
        )
        host.stamp = lambda *_args, **_kwargs: None
        host.model = "codex:gpt-5"
        host.run(
            {"cwd": str(root), "base": "origin/main", "gate": "make test", "cycleCap": 5}, "t1"
        )
        assert not left, left
        last = [e for e in parent.log.read() if e["type"] == "workflow"][-1]
        return parent, host, last

    parent, host, last = drive(
        triage,
        {"findings": [finding]},
        list(dead),
        {
            **REPAIR,
            "addressed": ["broken"],
            "skipped": [],
            "commits": [],
            "needsInput": [],
            "touchedFiles": ["a.py"],
        },
        {"findings": []},
        {"verdict": "READY", "summary": "fine", "whatThisDoes": "x", "whatToTest": "y"},
        list(dead),
        {"passed": True, "summary": "green"},
    )
    assert last["outcome"] == "ready" and len(parent.sent) == 1, last
    assert last["findings"][0]["state"] == "fixed", last
    states = {s["phase"]: s["state"] for s in last["steps"]}
    assert states["Verify"] == "failed" and states["Gate"] == "done", states
    labels = [a["label"] for a in host.flow.agents]
    failed = [i for i, entry in enumerate(host.current) if entry["answer"] is None]
    assert [labels[i] for i in failed] == ["judge", "gate:2"], labels

    parent, host, last = drive(triage, list(dead))
    assert last["status"] == "failed" and not parent.sent, last

    limit = {"type": "turn.end", "status": "failed", "error": "You hit your usage limit."}
    signed_out = [
        {"type": "notice", "level": "error", "text": "Sign in again."},
        {"type": "state", "state": "exited"},
    ]
    for events, reason in (([limit], "usage limit."), (signed_out, "Sign in again.")):
        parent, host, last = drive(triage, events)
        notices = [e["text"] for e in parent.log.read() if e["type"] == "notice"]
        assert last["status"] == "failed"
        assert any(text.endswith(reason) for text in notices), notices


dead_roles()


def reopened():
    """Only a Codex Converge the board hosted forces the agent view when it is reopened."""
    from unittest.mock import patch

    from pullman import drivers
    from pullman.actions import pr_sessions
    from pullman.actions.common import ActionError

    name, cid = "rocket-pr-48-converge", "codex:" + "0" * 8 + "-0000-0000-0000-" + "0" * 12
    workflow.set_claude_id("48", "converge", cid)
    board = drivers.Drivers()

    def in_driver():
        _, forced = pr_sessions.converge_launch("48", "reopen-converge", None, None, None, board)
        return pr_sessions.opens_in_driver(name, True, None, board, require_driver=forced)

    with patch("pullman.settings.session_view", return_value="terminal"):
        assert not in_driver()
        converge.record_path(name).write_text(json.dumps({"conversation": "codex:another"}))
        assert not in_driver()
        converge.record_path(name).write_text(json.dumps({"conversation": cid}))
        assert in_driver()

        # A damaged record is reported, and only a fresh run replaces it.
        converge.record_path(name).write_text("{")
        try:
            in_driver()
        except ActionError as error:
            assert error.status == 409 and "not valid JSON" in str(error), error
        else:
            raise AssertionError("reopened a Converge whose record is damaged")
    parent = Parent(agents.CODEX)
    parent.session = name
    host = converge.Host(parent, root, "48", None, None)
    host.attach(cid)
    assert "not valid JSON" in parent.log.read()[-1]["text"] and not converge.of(parent)
    host.attach(cid, fresh=True)
    assert converge.of(parent) is host and converge.hosted(name, cid)


reopened()


def merge_host():
    """A merge never goes into a Codex Converge or Antigravity, nor starts beside a busy one."""
    import threading
    from unittest.mock import Mock

    from pullman import drivers
    from pullman.actions import pr_sessions
    from pullman.actions.common import ActionError

    engine = Mock()
    engine.live.return_value = []

    def chosen(*held, wanted="converge"):
        board = drivers.Drivers()
        for kind, parent in held:
            parent.session = sessions.session_name("41", kind)
            board.add(parent.session, parent)
        return pr_sessions.merge_host_kind("41", wanted, engine, root, board)

    hosted = Parent(agents.CODEX)
    host = hosted.converge = converge.Host(hosted, root, "41", None, None)
    assert chosen(("converge", hosted)) is None
    assert chosen(("converge", hosted), wanted="") is None
    assert chosen(("converge", hosted), ("main", Parent(agents.CLAUDE))) == "main"
    host.card = {"request": converge.CARD + "1"}
    assert chosen(("converge", hosted)) is None
    assert chosen(("converge", hosted), ("main", Parent(agents.CLAUDE))) == "main"
    assert chosen(("main", Parent(agents.ANTIGRAVITY)), wanted="main") is None
    assert chosen(("converge", Parent(agents.CLAUDE))) == "converge"
    # An older conversation brought back has no workflow bound to it.
    assert chosen(("converge", Parent(agents.CODEX))) is None
    assert chosen(("main", Parent(agents.CODEX)), wanted="main") == "main"

    def refuses(parent=hosted):
        for wanted in ("converge", "main"):
            try:
                chosen(("converge", parent), ("main", Parent(agents.CLAUDE)), wanted=wanted)
            except ActionError as error:
                assert "Converge is running" in str(error), error
            else:
                raise AssertionError("merged beside a busy Converge")

    def starting(error=None):
        pending = drivers.Starting(hosted, root, None, None)
        threading.Timer(0.1, pending.settle, args=(error,)).start()
        return pending

    host.proc = Mock()
    refuses()
    host.proc = None
    preparing = threading.Event()
    host.thread = threading.Thread(target=preparing.wait)
    host.thread.start()
    refuses()
    preparing.set()
    host.thread.join(10)
    assert chosen(("converge", starting())) is None
    assert chosen(("converge", starting("no agent"))) is None
    hosted.state = lambda: "working"
    refuses()
    refuses(starting())
    unhosted = Parent(agents.CODEX)
    unhosted.state = lambda: "working"
    refuses(unhosted)

    # In Terminal view there is no driver, only the conversation's id.
    name = "rocket-pr-41-converge"
    engine.live.return_value = [sessions.Session(name=name, pr="41", kind="converge", touched=0.0)]
    converge.record_path(name).write_text(json.dumps({"conversation": "codex:41"}))
    for conversation, kind in (
        ("codex:41", None),
        ("codex:another", None),
        ("claude-41", "converge"),
    ):
        workflow.set_claude_id("41", "converge", conversation)
        assert chosen() == kind, conversation

    workflow.set_claude_id("41", "converge", "codex:41")
    engine.exited.return_value = False
    resting = "› Ask Codex to do anything\n  ? for shortcuts"
    engine.screen.return_value = resting
    assert chosen() is None
    engine.screen.return_value = f"• Working (3s • esc to interrupt)\n\n{resting}"
    try:
        chosen()
    except ActionError as error:
        assert "Converge is running" in str(error), error
    else:
        raise AssertionError("merged beside a busy Converge in a terminal")


merge_host()


def cut_short(hosted, reattach):
    """A paused board starts nothing, and a run stopped while it replays keeps its steps."""
    from pullman import pause, todos

    record = converge.record_path("rocket-pr-41-converge")
    saved = record.read_text()
    paused = pause.switches(todos.state_dir())[0]
    paused.touch()
    parent, host, workers = hosted([])
    reattach(parent, host)
    paused.unlink()
    assert host.thread is None and not workers
    assert not converge.hosted(parent.session, "c2")["resume"]
    record.write_text(saved)

    parent, host, workers = hosted([])
    host._loop = lambda _args: host.stop(INTERRUPTED)
    reattach(parent, host)
    host.thread.join(10)
    assert not host.thread.is_alive() and not workers
    left = converge.hosted(parent.session, "c2")
    assert left["resume"] and left["cache"] == json.loads(saved)["cache"], left


def shut_down(provider, step):
    """The next board resumes a run cut off in `step`, unless that would repeat a changing step.

    In `judge` the run is cut off after a finished fix, with a judge before it that failed.
    """
    import threading

    from pullman import drivers

    entered = threading.Event()

    class Hanging(Worker):
        def send(self, text):
            assert text
            entered.set()

    small = {"trivial": True, "subtle": False, "paired": False, "why": "tiny"}
    flaw = {"title": "broken", "severity": "critical", "triage": "clear-bug", "file": "a.py"}
    flaw.update(category="correctness", rationale="bad")
    fix = {**REPAIR, "addressed": ["broken"], "skipped": [], "commits": [], "needsInput": []}
    fix["touchedFiles"] = ["a.py"]
    clean = {"findings": []}
    ready = {"verdict": "READY", "summary": "fine", "whatThisDoes": "x", "whatToTest": "y"}
    found, code = {"findings": [flaw]}, {**small, "trivial": False}
    before, after = {
        "review": ([small], [clean, ready]),
        "fix": ([small, found], [fix, clean, ready]),
        "judge": ([code, found, ["no", "still no"], fix], [clean, ready]),
    }[step]

    def hosted(answers):
        parent = Parent(provider)
        workers = []

        def make(listener):
            told = answers.pop(0) if answers else None
            workers.append(Worker(listener, told) if told else Hanging(listener, None))
            return workers[-1]

        host = converge.Host(parent, root, "41", make, None)
        host.model = "codex:gpt-5" if provider == agents.CODEX else agents.NEON
        host.stamp = lambda *_args, **_kwargs: None
        return parent, host, workers

    def last_run(parent):
        return [e for e in parent.log.read() if e["type"] == "workflow"][-1]

    parent, host, _ = hosted(before)
    board = drivers.Drivers()
    board.add(parent.session, parent)
    host.attach("c2", fresh=True)
    assert board.describe(parent.session)["hosted"]
    args = {"cwd": str(root), "base": "origin/main", "gate": "none", "cycleCap": 5}
    host.thread = threading.Thread(target=host.run, args=(args, "t"))
    host.thread.start()
    assert entered.wait(10)
    assert last_run(parent)["final_stop"] == (step == "fix")
    board.stop_workflows()
    assert last_run(parent)["status"] == "stopped" and not last_run(parent)["final_stop"]
    assert last_run(parent)["outcome"] == (INTERRUPTED if step == "fix" else None)
    first = last_run(parent)["run"]
    record = host.path.read_text()

    def reattach(parent, host):
        seen = rejoined(parent) if provider == agents.ANTIGRAVITY else parent.log.seq
        host.attach("c2", seen=seen)

    # A user who only opens the conversation later starts nothing.
    parent, host, workers = hosted([])
    host.attach("c2")
    assert host.thread is None and not workers
    assert not converge.hosted(parent.session, "c2")["resume"]
    host.path.write_text(record)

    if step == "review":
        cut_short(hosted, reattach)
        host.path.write_text(record)

    parent, host, workers = hosted(list(after))
    reattach(parent, host)
    if step == "fix":
        assert host.thread is None and not workers
        assert host.saved["stop"] == INTERRUPTED
        notices = [e["text"] for e in parent.log.read() if e["type"] == "notice"]
        assert notices[-1].endswith(converge.HALF_DONE), notices
        refused(host, {}, "Start a fresh Converge")
        return
    host.thread.join(20)
    done = last_run(parent)
    assert (done["run"], done["outcome"]) == (first, "ready"), done
    # The steps that had finished are not asked again.
    assert len(workers) == len(after), len(workers)
    assert len(parent.sent) == 1 and parent.sent[0].startswith(converge.REPORTED)
    # A later restart has nothing left to resume.
    parent, host, workers = hosted([])
    reattach(parent, host)
    assert host.thread is None and not workers


for provider in (agents.CODEX, agents.ANTIGRAVITY):
    for step in ("review", "fix", "judge"):
        with patch("pullman.converge.tree_hash", return_value="same"):
            shut_down(provider, step)


def lost_provider():
    """A provider that exits by itself was stopped by nobody, and its run can carry on."""
    import threading

    entered = threading.Event()

    class Hanging(Worker):
        def send(self, text):
            assert text
            entered.set()

    args = {"cwd": str(root), "base": "origin/main", "gate": "none", "cycleCap": 5}
    parent = Parent(agents.CODEX)
    host = converge.Host(parent, root, "41", lambda listener: Hanging(listener, None), None)
    host.model = "codex:gpt-5"
    host.stamp = lambda *_args, **_kwargs: None
    host.attach("c4", fresh=True)
    host.thread = threading.Thread(target=host.run, args=(args, "t"))
    host.thread.start()
    assert entered.wait(10)
    parent._emit("state", state="exited")
    host.stop("user")
    host.thread.join(10)
    last = [e for e in parent.log.read() if e["type"] == "workflow"][-1]
    assert last["status"] == "stopped" and last["outcome"] is None, last
    assert converge.hosted(parent.session, "c4")["stop"] == "stopped"


lost_provider()


def paused():
    """A pause of the board stops a hosted run as Stop does, so it can carry on later."""
    import threading
    from unittest.mock import Mock

    from pullman import drivers, pause

    entered = threading.Event()

    class Hanging(Worker):
        def send(self, text):
            assert text
            entered.set()

    for provider, model in ((agents.CODEX, "codex:gpt-5"), (agents.ANTIGRAVITY, agents.NEON)):
        entered.clear()
        parent = Parent(provider)
        board = drivers.Drivers()
        board.add(parent.session, parent)
        host = converge.Host(parent, root, "41", lambda heard: Hanging(heard, None), None)
        host.model = model
        host.stamp = lambda *_args, **_kwargs: None
        host.attach("c5", fresh=True)
        args = {"cwd": str(root), "base": "origin/main", "gate": "none", "cycleCap": 5}
        host.thread = threading.Thread(target=host.run, args=(args, "t"))
        host.thread.start()
        assert entered.wait(10)
        pending = []
        controller = pause.Controller(Mock(drivers=board))
        controller.saved = {"turns": {}}
        controller.agents(pending)
        assert f"{parent.session} background task" in pending, pending
        assert not any(": " in reason for reason in pending), pending
        host.thread.join(10)
        assert not host.thread.is_alive()
        assert converge.hosted(parent.session, "c5")["stop"] == "stopped"
        pending = []
        controller.agents(pending)
        assert not pending and not parent.sent, (pending, parent.sent)


paused()


def unsent_report():
    """A result still waiting for a busy agent when the board stops is sent once it is back.

    A full disk does not keep it from the agent.
    """
    import threading
    from unittest.mock import DEFAULT, patch

    class Busy(Parent):
        now = "working"

        def state(self):
            return self.now

    def live():
        answers = [
            {"trivial": True, "subtle": False, "paired": False, "why": "tiny"},
            {"findings": []},
            {"verdict": "READY", "summary": "fine", "whatThisDoes": "x", "whatToTest": "y"},
        ]
        parent = Busy(agents.CODEX)
        host = converge.Host(
            parent, root, "41", lambda listener: Worker(listener, answers.pop(0)), None
        )
        host.model = "codex:gpt-5"
        host.stamp = lambda *_args, **_kwargs: None
        host.attach("c5", fresh=True)
        args = {"cwd": str(root), "base": "origin/main", "gate": "none", "cycleCap": 5}
        host.arguments = lambda _request: args
        host.thread = threading.Thread(target=host._start, args=("PULLMAN_CONVERGE {}", "t"))
        host.thread.start()
        since = time.monotonic()
        while not host.saved.get("report"):
            assert time.monotonic() - since < 10, host.saved
            time.sleep(0.02)
        return parent, host

    def moved(parent):
        texts = [e["text"] for e in parent.log.read(before) if e["type"] == "notice"]
        return texts.count(f"Converge: {converge.MOVED}")

    def attached():
        parent = Parent(agents.CODEX)
        host = converge.Host(parent, root, "41", None, None)
        host.attach("c5")
        if host.thread:
            host.thread.join(10)
        return parent

    with patch("pullman.converge.tree_hash", return_value="same"):
        parent, host = live()
        host.stop(INTERRUPTED)
        host.thread.join(10)
        assert not host.thread.is_alive() and not parent.sent
        unsent = converge.hosted(parent.session, "c5")
        assert unsent["stop"] == "ready", unsent
        sent = attached().sent
        assert len(sent) == 1 and sent[0].startswith(converge.REPORTED), sent
        script = shlex.quote(str(converge.PLUGIN / "scripts/converge-base-check"))
        check = f"bash {script} --root {shlex.quote(str(root))} --base origin/main"
        assert check in sent[0].splitlines() and "CLAUDE_PLUGIN_ROOT" not in sent[0], sent
        assert "`decision-unapplied` stop cannot resume" in sent[0], sent
        assert "extra rules in the message that started this Converge still apply" in sent[0], sent
        assert not attached().sent
    host.path.write_text(json.dumps(unsent))
    before = parent.log.seq
    with patch("pullman.converge.tree_hash", return_value="moved"):
        for _ in range(2):
            parent = attached()
            assert not parent.sent
    assert moved(parent) == 1

    # The agent's own turn edits the worktree while the result waits for it to end.
    def restarted():
        host.path.write_text(json.dumps(unsent))
        parent = Busy(agents.CODEX)
        again = converge.Host(parent, root, "41", None, None)
        again.attach("c5")
        return parent, again

    for waiting in (restarted, live):
        before = parent.log.seq
        with patch("pullman.converge.tree_hash", return_value="same") as tree:
            parent, busy = waiting()
            time.sleep(0.3)
            assert busy.thread.is_alive() and not moved(parent)
            tree.return_value = "moved"
            parent.now = "idle"
            busy.thread.join(10)
        assert not busy.thread.is_alive() and not parent.sent
        assert moved(parent) == 1
        assert not converge.hosted(parent.session, "c5")["report"]

    # A failed turn leaves the agent in `error`, which still takes the result. An exited agent
    # gets it on the next attach.
    for rest, count in (("error", 1), ("exited", 0)):
        with patch("pullman.converge.tree_hash", return_value="same"):
            parent, busy = restarted()
            time.sleep(0.3)
            assert busy.thread.is_alive() and not parent.sent
            parent.now = rest
            busy.thread.join(10)
        assert not busy.thread.is_alive() and len(parent.sent) == count, (rest, parent.sent)
        assert bool(converge.hosted(parent.session, "c5")["report"]) == (not count), rest

    def filled(clearing):
        """Refuses the record of the finished run, or only the one that clears its report."""

        def refusal(_path, saved, **_options):
            if saved.get("stop") == "ready" and not (clearing and saved["report"]):
                raise OSError("disk full")
            return DEFAULT

        write = agent_driver.write_json
        return patch("pullman.agent_driver.write_json", wraps=write, side_effect=refusal)

    def finished():
        """Runs to the end and hands over the result."""
        parent, host = live()
        parent.now = "idle"
        host.thread.join(10)
        assert not host.thread.is_alive() and len(parent.sent) == 1, parent.sent
        return parent, host

    def on_disk():
        saved = json.loads(host.path.read_text())
        return saved["stop"], bool(saved.get("report"))

    # The disk fills after the last role ended, or once the agent has the result. Space returns
    # before the board stops, or only after.
    retry = patch.object(agent_driver, "HELD_RETRY", 0.05)
    with patch("pullman.converge.tree_hash", return_value="same"), retry:
        for clearing, space in ((False, True), (False, False), (True, True), (True, False)):
            case = clearing, space
            before = parent.log.seq
            with filled(clearing):
                parent, host = finished()
                assert on_disk() == (("ready", True) if clearing else ("running", False)), case
                kept = converge.hosted(parent.session, "c5")
                assert kept["stop"] == "ready" and not kept["report"], (case, kept)
                if not space:
                    agent_driver._unsaved.clear()
            since = time.monotonic()
            while space and on_disk() != ("ready", False):
                assert time.monotonic() - since < 10, (case, on_disk())
                time.sleep(0.02)
            agent_driver._unsaved.clear()
            assert not [e for e in parent.log.read(before) if e["type"] == "notice"], case
            sent = attached().sent
            assert len(sent) == (clearing and not space), (case, sent)
            stop = "ready" if clearing or space else "interrupted"
            assert on_disk() == (stop, False), case

        # A retry never replaces the record of a newer run.
        with filled(False):
            parent, host = finished()
            assert agent_driver._unsaved
            converge.Host(parent, root, "41", None, None).attach("c6", fresh=True)
            newer = host.path.read_text()
        time.sleep(0.3)
        assert host.path.read_text() == newer
        assert converge.hosted(parent.session, "c6")


unsent_report()
