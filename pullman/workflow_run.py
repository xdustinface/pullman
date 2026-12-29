"""Reads a workflow Claude runs in the background, for the card the agent view draws of it.

Claude reports a run's agents in `task_progress` messages. What each agent answered is only in the
run's journal on disk, and how the run ended only in its run file. A converge run is also read for
its cycles and findings, from the labels its script gives the agents. Every other workflow shows
its phases alone.
"""

from __future__ import annotations

import hashlib
import json
import re
from itertools import takewhile
from pathlib import Path

from .agents import claude_label

# The outcomes of a run stopped from the page that can still resume, and of one that cannot:
# its board died, it was stopped while it committed or posted, or resuming would have repeated
# finished work. Every other one is the script's own word.
STOPPED_BY_USER = "user"
INTERRUPTED = "interrupted"
CONVERGE = "converge"
CONVERGE_PHASES = ["Review", "Verify", "Fix", "Verdict", "Gate"]
CONVERGE_BUDGET = 5
# From the third cycle on, converge fixes only critical findings.
FULL_BAR_CYCLES = 2

GRADES = ("critical", "warning", "suggestion", "nitpick")

# Converge's agents that size up a review rather than do it.
HELPERS = ("triage", "classify")

# An agent in one of these states has not answered yet.
WORKING = ("start", "progress")
# The argument that best says what a tool call is about, in order of preference.
SUBJECTS = ("command", "file_path", "notebook_path", "pattern", "path", "url", "query", "skill")
# The tool an agent answers with, which is no step of its work.
ANSWER_TOOL = "StructuredOutput"
# How much of an agent's transcript is read for its latest tool call.
TAIL_READ = 256 * 1024
TEXT_MAX = 900
TITLE_MAX = 140

_NUMBERED = re.compile(r"^(?:fix:\w+|verdict|gate(?::[^:]*)?|bot:\w+):(\d+)(?::|$)")
_GRADE = re.compile(r"^\s*\[(critical|warning|suggestion|nitpick)[^\]]*\]\s*", re.I)
_PLACE = re.compile(r"`?((?:[\w.@-]+/)*[\w@-][\w.@-]*\.[A-Za-z]\w*)(?::(\d+))?`?")
_PLACED = re.compile(r"(?:[^\n\"(.]|\.(?=\S)|\([^()\n]*\)){0,160}?:\s+(?=\S)")
_SHA = re.compile(r"^[0-9a-f]{7,40}\b")


def _dict(value) -> dict:
    return value if isinstance(value, dict) else {}


def _dicts(value) -> list[dict]:
    return [v for v in value if isinstance(v, dict)] if isinstance(value, list) else []


def _strings(value) -> list[str]:
    return [v for v in value if isinstance(v, str)] if isinstance(value, list) else []


def _number(value, default: int = 0) -> int:
    return value if isinstance(value, int) and not isinstance(value, bool) else default


def _settle(verdicts: list[dict], own: str) -> dict:
    """Returns the one of a finding's `verdicts` that Converge acts on, or {} without any.

    The upholding one with the highest grade wins. One without a grade counts as `own`, the
    reviewer's.
    """

    def rank(verdict):
        grade = verdict.get("severity")
        return GRADES.index(grade if grade in GRADES else own)

    upheld = [v for v in verdicts if not v.get("refuted")]
    return min(upheld, key=rank) if upheld else next(iter(verdicts), {})


def _cut(text, limit: int) -> str:
    text = str(text or "").strip()
    return text if len(text) <= limit else text[: limit - 1].rstrip() + "…"


def _count(n: int, one: str, many: str | None = None) -> str:
    return f"{n} {one if n == 1 else many or one}"


def _unique(values) -> list[str]:
    return list(dict.fromkeys(v for v in values if v))


def read_json(path: Path) -> dict:
    try:
        return _dict(json.loads(path.read_text(encoding="utf-8")))
    except (OSError, ValueError):
        return {}


class WorkflowRun:
    """One background workflow, from its launch to its end."""

    def __init__(
        self,
        item: str,
        turn: str | None,
        launched: dict,
        args,
        at: float,
        labels: dict[str, str] | None = None,
    ):
        self.labels = labels or {}
        self.item = item
        self.turn = turn
        self.task = str(launched.get("taskId") or "")
        self.run = str(launched.get("runId") or "")
        self.name = str(launched.get("workflowName") or "")
        self.dir = Path(str(launched.get("transcriptDir") or ""))
        if isinstance(args, str):
            try:
                args = json.loads(args)
            except ValueError:
                args = {}
        self.args = _dict(args)
        self.started = at
        self.ended: float | None = None
        self.status = "running"
        self.outcome: str | None = None
        # Whether the run file said how the run ended, or is no longer looked for.
        self.settled = False
        self.phases: list[str] = []
        self.agents: list[dict] = []
        # Seconds earlier launches of a resumed run took, and each agent's, which a resume forgets.
        self.earlier = 0.0
        self.took: dict[str, float] = {}
        self._answers: dict = {}

    @property
    def key(self) -> str:
        """The id a resumed run keeps, or the launching call's when Claude named none."""
        return self.run or self.item

    def resumes(self, before: WorkflowRun | None) -> None:
        """Carries over the time an earlier launch of this run took."""
        if before is not None:
            ended = self.started if before.ended is None else before.ended
            self.earlier = before.earlier + max(0.0, ended - before.started)
            self.took = before.took
            return
        # A host started since knows nothing of the launch before, but its run file does.
        spent = read_json(self._file()).get("durationMs")
        if isinstance(spent, int | float):
            self.earlier = spent / 1000

    def take(self, progress) -> None:
        """Takes the agents and phases a message lists. One without a list changes nothing."""
        entries = _dicts(progress)
        if not entries:
            return
        self.phases = [str(e.get("title")) for e in entries if e.get("type") == "workflow_phase"]
        self.agents = [e for e in entries if e.get("type") == "workflow_agent"]
        for agent in self.agents:
            if isinstance(agent.get("durationMs"), int | float):
                self.took[str(agent.get("agentId"))] = agent["durationMs"] / 1000

    def finish(self, status, at: float) -> None:
        self.ended = at
        self.status = {"completed": "completed", "failed": "failed"}.get(status, "stopped")

    def settle(self) -> bool:
        """Reads how a completed run ended, and returns whether its run file said so yet.

        Claude writes the file a moment after it reports the end. A resumed run finds the file of
        the launch before, which names another task.
        """
        said = read_json(self._file())
        if said.get("taskId") != self.task:
            return False
        self.settled = True
        stop = _dict(said.get("result")).get("stop")
        self.outcome = stop if isinstance(stop, str) else None
        return True

    def owes(self) -> bool:
        """Whether an agent is done whose answer the journal did not hold at the last look."""
        return any(
            a.get("state") == "done" and a.get("agentId") not in self._answers for a in self.agents
        )

    def now(self, index) -> str | None:
        """Returns the latest tool call of the agent numbered `index`, as its transcript has it."""
        agent = next((a for a in self.agents if a.get("index") == index), None)
        if agent is None or not agent.get("agentId"):
            return None
        path = self.dir / f"agent-{agent['agentId']}.jsonl"
        try:
            with path.open("rb") as lines:
                lines.seek(max(0, path.stat().st_size - TAIL_READ))
                tail = lines.read().decode(errors="replace")
        except OSError:
            return None
        for line in reversed(tail.splitlines()):
            if '"tool_use"' not in line:
                continue
            try:
                content = _dict(_dict(json.loads(line)).get("message")).get("content")
            except ValueError:
                continue
            for block in reversed(_dicts(content)):
                if block.get("type") == "tool_use" and block.get("name") != ANSWER_TOOL:
                    return _tool_words(str(block.get("name") or ""), _dict(block.get("input")))
        return None

    def event(self) -> dict:
        """Returns the fields of a `workflow` event: where the run stands now."""
        return self.snapshot(self._journal())

    def snapshot(self, answers: dict) -> dict:
        """Project provider answers into the shared workflow card."""
        self._answers = answers
        converge = self.name == CONVERGE and set(CONVERGE_PHASES) <= set(self.phases)
        agents = self._numbered() if converge else self._plain()
        fields = {
            "turn": self.turn,
            "item": self.item,
            "run": self.key,
            "name": self.name,
            "status": self.status,
            "started": round(self.started, 3),
            "ended": None if self.ended is None else round(self.ended, 3),
            "earlier": round(self.earlier, 3),
            "outcome": self.outcome,
            "phases": CONVERGE_PHASES if converge else self.phases,
        }
        if not converge:
            return {**fields, "steps": self._steps(agents, {}, {})}
        read = Converge(agents, self.ended is not None, self.args)
        cap = _number(self.args.get("cycleCap")) or CONVERGE_BUDGET
        fields["bot"] = bool(self.args.get("reviewBot"))
        fields["budget"] = cap + _number(self.args.get("approvedCycles"))
        return {
            **fields,
            "steps": self._steps(agents, read.said, read.why),
            "findings": read.findings,
        }

    def _file(self) -> Path:
        # `<session>/subagents/workflows/<run>` holds the agents, `<session>/workflows` the runs.
        return self.dir.parent.parent.parent / "workflows" / f"{self.run}.json"

    def _journal(self) -> dict:
        """Returns what each agent answered, by its id."""
        answers = {}
        try:
            with (self.dir / "journal.jsonl").open(encoding="utf-8") as lines:
                for line in lines:
                    try:
                        row = _dict(json.loads(line))
                    except ValueError:
                        continue
                    if row.get("type") == "result":
                        answers[row.get("agentId")] = row.get("result")
        except (OSError, UnicodeDecodeError):
            pass
        return answers

    def _plain(self) -> list[dict]:
        def model_name(agent: dict) -> str:
            value = str(agent.get("model") or "")
            return claude_label(value, self.labels.get(value, ""))

        return [
            {
                **agent,
                "label": str(agent.get("label") or ""),
                "model": model_name(agent),
                "phase": str(agent.get("phaseTitle") or ""),
                "cycle": 1,
                "answer": _dict(self._answers.get(agent.get("agentId"))),
            }
            for agent in self.agents
        ]

    def _numbered(self) -> list[dict]:
        """Returns the agents with the converge cycle each belongs to.

        Most labels carry the cycle. A reviewer's does not, so a review after a fix starts the next.
        """
        agents = self._plain()
        cycle, fixed = 1, False
        for agent in agents:
            named = _NUMBERED.match(agent["label"])
            if named:
                cycle = int(named[1])
            elif agent["phase"] == "Review" and fixed:
                cycle += 1
            fixed = agent["phase"] == "Fix" or (fixed and agent["phase"] != "Review")
            agent["cycle"] = cycle
        return agents

    def latest_step(self) -> tuple[str, int]:
        """Returns the phase and converge cycle of the agent added last."""
        agent = self._numbered()[-1]
        return agent["phase"], agent["cycle"]

    def _steps(self, agents: list[dict], said: dict, why: dict) -> list[dict]:
        """Returns one entry per cycle and phase.

        `said` has the words for what each came to, and `why` the reasons it did not pass.
        """
        groups: dict[tuple[int, str], list[dict]] = {}
        for agent in agents:
            groups.setdefault((agent["cycle"], agent["phase"]), []).append(agent)
        steps = []
        for (cycle, phase), mine in groups.items():
            readers = [a for a in mine if a["label"] not in HELPERS] or mine
            states = [a.get("state") for a in mine]
            # A comparison never decides a step's outcome: the loop reads a lost one as no match.
            outcomes = [
                a.get("state")
                for a in mine
                if not (self.name == CONVERGE and a["label"].startswith("compare:"))
            ]
            if any(s in WORKING for s in states):
                state = "running" if self.ended is None else "stopped"
            # Stopping a run turns its working agents to `error`, marked apart from a real failure.
            elif any(a.get("endedWithRun") == "stopped" for a in mine):
                state = "stopped"
            # Fix and Gate run sequentially. A failed last agent fails the step.
            elif self.name == CONVERGE and phase in ("Fix", "Gate") and outcomes[-1:] == ["error"]:
                state = "failed"
            elif "done" in outcomes or not outcomes:
                state = "done"
            else:
                state = "failed"
            result, hold = said.get((cycle, phase), ("", False))
            steps.append(
                {
                    "cycle": cycle,
                    "phase": phase,
                    "models": _unique(a["model"] for a in readers),
                    "agents": len(readers),
                    "state": state,
                    "seconds": self._seconds(mine),
                    "result": result if state == "done" else "",
                    "hold": hold and state == "done",
                    "why": why.get((cycle, phase), []) if state == "done" else [],
                }
            )
        return steps

    def _seconds(self, agents: list[dict]) -> float | None:
        """Returns how long a step took, or None when an agent of it runs or its time is lost.

        Agents of one step can run side by side, so a step's time is from the first start to the
        last end. A resumed run replays an agent at once, so a replayed one counts as it first took.
        """
        took = [self.took.get(str(a.get("agentId"))) for a in agents]
        if any(t is None for t in took):
            return None
        starts = [a.get("startedAt") for a in agents]
        if any(a.get("cached") or not isinstance(a.get("startedAt"), int | float) for a in agents):
            return round(max(took), 1)
        ends = [start / 1000 + t for start, t in zip(starts, took, strict=True)]
        return round(max(ends) - min(starts) / 1000, 1)


def _tool_words(name: str, given: dict) -> str:
    subject = next((given[k] for k in SUBJECTS if isinstance(given.get(k), str)), "")
    line = next((row.strip() for row in subject.splitlines() if row.strip()), "")
    return _cut(line if name == "Bash" and line else f"{name} {line}".strip(), 200)


def _norm(text) -> str:
    return re.sub(r"\s+", " ", str(text or "").lower()).strip()


def _finding_key(finding: dict) -> str:
    """Returns what converge tells two findings of one cycle apart by."""
    return json.dumps(
        [
            finding.get("file"),
            finding.get("line"),
            finding.get("category"),
            _norm(finding.get("title")),
            _norm(finding.get("rationale")),
        ]
    )


def _topic_key(finding: dict) -> str:
    """Returns what converge recognises a finding by when a later cycle raises it again.

    The line and the rationale can differ by then.
    """
    return json.dumps([finding.get("file"), finding.get("category"), _norm(finding.get("title"))])


def _blocker(text: str) -> dict:
    """Returns a verdict's blocker, which is one sentence or more, as a finding."""
    grade = _GRADE.match(text)
    rest = text[grade.end() :] if grade else text
    # A bare `name.word` inside the sentence is as likely code as a file.
    places = _PLACE.finditer(rest[:200])
    place = next((m for m in places if "/" in m[1] or m[2] or m.start() < 4), None)
    title = rest
    placed = None
    if place and place.start() < 4:
        # What the blocker says follows the places it names, after the first colon of that sentence.
        placed = _PLACED.match(rest[place.end() :])
        if placed:
            title = rest[place.end() + placed.end() :]
    title = re.split(r"(?<=[.!?])\s+(?=[A-Z`])|\n", title.strip(), maxsplit=1)[0]
    return {
        "severity": grade[1].lower() if grade else "warning",
        # A title that still starts with its path keeps it as written.
        "title": (title[:1].upper() + title[1:] if placed else title).rstrip("."),
        "file": place[1] if place else "",
        "line": int(place[2]) if place and place[2] else None,
        "why": rest,
    }


class Converge:
    """The findings of a converge run, and what each of its steps came to.

    `agents` are the run's agents with their cycle and answer, `args` the script's arguments.
    `said` maps a cycle and phase to `(words, hold)`, where `hold` marks a result that sends the
    branch back for another fix. `why` maps the same key to the reasons a gate gave for not passing.
    """

    def __init__(self, agents: list[dict], ended: bool, args: dict):
        self.agents = agents
        self.ended = ended
        every = args.get("blockersOnly") is False
        self.weigh_suggestions = args.get("blockersOnly") is None
        self.blocking = ("critical", "warning") + (("suggestion",) if every else ())
        # What the person has decided, each keyed by its item or by the question asked about it.
        asked = {_norm(e.get("title")): e.get("finding") for e in _dicts(args.get("escalations"))}
        self.decisions = _dict(args.get("decisions"))
        self.legacy_decisions = [str(asked.get(_norm(k)) or k) for k in self.decisions]
        self.legacy_decisions += [
            k for d in _dict(args.get("fixDecisions")).values() for k in _dict(d)
        ]
        self.findings: list[dict] = []
        self.said: dict[tuple[int, str], tuple[str, bool]] = {}
        self.why: dict[tuple[int, str], list[str]] = {}
        self._keys: dict[str, dict] = {}
        # The `_topic_key` of each review finding, by its `_finding_key`.
        self._topics: dict[str, str] = {}
        # What the fixer calls a finding when that is not its title, by finding id. For a review
        # bot's item it is the GitHub id.
        self._github: dict[str, str] = {}
        # The uncut title of each review finding, which converge keys questions by, by finding id.
        self._full: dict[str, str] = {}
        self.tracked: set[str] = set()
        self.last = max((a["cycle"] for a in agents), default=1)
        for cycle in sorted({a["cycle"] for a in agents}):
            mine = [a for a in agents if a["cycle"] == cycle]
            self._review(cycle, mine)
            self._bot(cycle, mine)
            self._verdict(cycle, mine)
            self._gate(cycle, mine)

    def _add(self, cycle: int, key: str, finding: dict, by: list[str], state: str) -> dict:
        """Returns the listed finding, reusing one an earlier cycle left or rejected."""
        held = self._keys.get(key)
        closed = held is not None and held["state"] in ("fixed", "settled")
        if held is None or (closed and held["cycle"] != cycle):
            # The page remembers an opened finding by its id, and a place in the list can shift.
            mark = hashlib.sha256(key.encode("utf-8", "surrogatepass")).hexdigest()[:8]
            held = {"id": f"{cycle}.{mark}", "cycle": cycle, "commit": None}
            self.findings.append(held)
            self._keys[key] = held
        held.update(
            title=_cut(finding.get("title"), TITLE_MAX),
            file=str(finding.get("file") or ""),
            line=_number(finding.get("line")) or None,
            severity=str(finding.get("severity") or ""),
            by=by,
            why=_cut(finding.get("why") or finding.get("rationale"), TEXT_MAX),
            ruled=_cut(finding.get("ruled"), TEXT_MAX),
            state=state,
        )
        return held

    def _carry(self, raised: dict[str, dict]) -> None:
        """Files the rows of earlier cycles under the keys their findings have in `raised`.

        Each row goes to one finding, and never away from a finding raised again word for word.
        """
        rows: dict[str, list[str]] = {}
        for key, held in self._keys.items():
            closed = held["state"] in ("fixed", "settled")
            if key in self._topics and key not in raised and not closed:
                rows.setdefault(self._topics[key], []).append(key)
        for key, entry in raised.items():
            topic = self._topics[key] = _topic_key(entry["finding"])
            if key not in self._keys and rows.get(topic):
                self._keys[key] = self._keys.pop(rows[topic].pop(0))

    def _review(self, cycle: int, agents: list[dict]) -> None:
        scans = [a for a in agents if a["label"].startswith("scan:")]
        if not scans:
            return
        merged: dict[str, dict] = {}
        notes: dict[str, dict] = {}
        for scan in scans:
            for finding in _dicts(scan["answer"].get("findings")):
                bucket = merged if finding.get("severity") in self.blocking else notes
                entry = bucket.setdefault(
                    _finding_key(finding), {"finding": dict(finding), "by": [], "from": []}
                )
                entry["by"].append(scan["model"])
                entry["from"].append(scan["label"])
        critical_only = all(a["label"] == "scan:critical" for a in scans)
        words = _count(len(merged), "to check") if merged else ""
        if notes:
            words += (", " if words else "") + _count(len(notes), "note", "notes")
        nothing = "Nothing critical" if critical_only else "Nothing found"
        self.said[cycle, "Review"] = (words or nothing, False)

        judges = [a for a in agents if a["label"] == "judge" or a["label"].startswith("verify:")]
        self._judge(judges, merged)
        ruled = {k: e for k, e in merged.items() if not e.get("folded")}
        judged = bool(judges) and all(a.get("state") not in WORKING for a in judges)
        moved_on = cycle < self.last or any(
            a["phase"] in ("Fix", "Verdict", "Gate") for a in agents
        )
        self._carry({**ruled, **notes})
        kept = []
        for key, entry in ruled.items():
            finding = entry["finding"]
            blocks = finding.get("severity") in self.blocking and (
                finding.get("severity") == "critical" or cycle <= FULL_BAR_CYCLES
            )
            if entry.get("refuted"):
                state = "rejected"
            elif not (judged or moved_on or critical_only):
                state = "open" if self.ended else "checking"
            elif not blocks or finding.get("category") == "commit":
                state = "later"
            else:
                state = "open"
            held = self._add(cycle, key, finding, _unique(entry["by"]), state)
            self._full[held["id"]] = str(finding.get("title") or "")
            if state == "open":
                kept.append(held)
        for key, entry in notes.items():
            if key not in self._keys:
                self._add(cycle, key, entry["finding"], _unique(entry["by"]), "later")
        if judged:
            rejected = sum(1 for e in ruled.values() if e.get("refuted"))
            parts = [(len(ruled) - rejected, "confirmed"), (rejected, "rejected")]
            said = ", ".join(f"{n} {word}" for n, word in parts if n)
            self.said[cycle, "Verify"] = (said or "Nothing to check", False)
        self._fix(cycle, kept, agents, "fix:review:", moved_on)

    def _judge(self, judges: list[dict], merged: dict[str, dict]) -> None:
        """Notes on each merged finding what the judges made of it.

        A judge names findings by their place in the list it was given, counted from 1. The one
        judge gets them all, and `verify:<area>` those of that area's reviewers.

        Of a finding and its duplicates, the first upheld one stays, with the highest grade among
        the upheld. One that is not about a commit message goes first, since a `commit` finding
        never blocks. All of them have to be refuted for the finding to be.
        """
        for judge in judges:
            area = judge["label"].removeprefix("verify:")
            items = [
                entry
                for entry in merged.values()
                if judge["label"] == "judge"
                or any(f"{label}:".startswith(f"scan:{area}:") for label in entry["from"])
            ]
            verdicts = _dicts(judge["answer"].get("verdicts"))
            roots: list[int] = []
            groups: dict[int, list[dict]] = {}
            for index, entry in enumerate(items, 1):
                said = [v for v in verdicts if _number(v.get("index")) == index]
                verdict = _settle(said, entry["finding"].get("severity"))
                root = _number(verdict.get("duplicateOf"))
                roots.append(roots[root - 1] if 0 < root < index else index)
                groups.setdefault(roots[-1], []).append(entry)
                entry["refuted"] = bool(verdict.get("refuted"))
                entry["finding"]["ruled"] = verdict.get("reason")
                if verdict.get("severity") in GRADES:
                    entry["finding"]["severity"] = verdict["severity"]
            for group in groups.values():
                upheld = [entry for entry in group if not entry["refuted"]]
                kept = next(
                    (e for e in upheld if e["finding"].get("category") != "commit"),
                    (upheld or group)[0],
                )
                if upheld:
                    grades = [entry["finding"]["severity"] for entry in upheld]
                    kept["finding"]["severity"] = min(grades, key=GRADES.index)
                kept["by"] = [by for entry in group for by in entry["by"]]
                for entry in group:
                    if entry is not kept:
                        entry["folded"] = True

    def _bot_verdict(self, cycle: int, origin: dict, head, verdict: str) -> str:
        """Converge leaves a maintainer's item to the person, whatever the judge said."""
        github_id = _github_id(origin)
        maintainer = origin.get("source") == "maintainer"
        if maintainer:
            verdict = "ask"
        if "version" not in origin:
            # Older journals also accepted a question as a key.
            if verdict == "ask" and any(_names(d, github_id) for d in self.legacy_decisions):
                return "fix"
            return verdict
        # Match the loop's botTitle exactly: the asking cycle, and what a maintainer's answer saw.
        title = f"{origin.get('author')} {origin.get('kind')} {github_id} @c{cycle}"
        if f"{title}.{head}.{origin['version']}" in self.decisions:
            return "fix" if head and origin["version"] else "ask"
        if any(k.startswith(title + ".") for k in self.decisions):
            return "ask"
        return verdict

    def _bot(self, cycle: int, agents: list[dict]) -> None:
        """Reads a run whose reviewer is a bot on GitHub."""
        if not any(a["label"].startswith("bot:") for a in agents):
            return
        wait = next((a for a in reversed(agents) if a["label"].startswith("bot:wait:")), None)
        judge = next((a for a in agents if a["label"].startswith("bot:judge:")), None)
        if wait is not None:
            # Converge reads outdated items too, and judges only those that still count.
            judged = {i.get("key") for i in _dicts(judge["answer"].get("items") if judge else [])}
            count = sum(
                not i.get("outdated")
                or i.get("source") == "maintainer"
                or i.get("key") in judged
                or i.get("key") in self.tracked
                for i in _dicts(wait["answer"].get("items"))
            )
            said = _count(count, "to check") if count else "Nothing open"
            self.said[cycle, "Review"] = (said, False)
        if judge is None:
            return
        read = wait["answer"] if wait else {}
        raised = {i.get("key"): i for i in _dicts(read.get("items"))}
        states = {"fix": "open", "reject": "rejected", "ask": "ask", "later": "later"}
        # Converge keeps one answer per key: a question over a fix, and a fix over a rejection.
        calls = ("ask", "fix", "reject")
        items: dict = {}
        for item in _dicts(judge["answer"].get("items")):
            item = {
                **item,
                "verdict": item.get("verdict") if item.get("verdict") in calls else "fix",
            }
            held = items.get(item.get("key"))
            if held is None or calls.index(item["verdict"]) < calls.index(held["verdict"]):
                items[item.get("key")] = item
        kept, tally = [], dict.fromkeys(states, 0)
        for item in items.values():
            origin = raised.get(item.get("key"), {})
            verdict = item["verdict"]
            # Old journals predate versioned items and can omit the grade on a valid fix.
            severity = item.get("severity", None if "version" in origin else "warning")
            worthwhile = (
                self.weigh_suggestions
                and severity == "suggestion"
                and str(item.get("rationale") or "").strip()
                and (
                    item.get("value") == "simplifies"
                    or (cycle <= FULL_BAR_CYCLES and item.get("value") == "improves")
                )
            )
            if verdict == "fix" and severity not in self.blocking and not worthwhile:
                verdict = "later"
            verdict = self._bot_verdict(cycle, origin, read.get("head"), verdict)
            if verdict in ("reject", "later") or any(
                _names(k, _github_id(origin)) for k in self.decisions
            ):
                self.tracked.add(item.get("key"))
            tally[verdict] += 1
            state = states[verdict]
            if state == "ask" and cycle < self.last:
                state = "settled"
            finding = {**item, "title": item.get("summary")}
            if verdict == "ask":
                finding["ruled"] = item.get("question") or "What should this branch do?"
            by = "the review bot"
            if origin.get("source") in ("also", "maintainer"):
                by = str(origin.get("author") or "a reviewer")
            held = self._add(cycle, f"bot|{item.get('key')}", finding, [by], state)
            self._github[held["id"]] = _github_id(item)
            if state == "open":
                kept.append(held)
        parts = [
            (tally["fix"], "confirmed"),
            (tally["reject"], "rejected"),
            (tally["ask"], "for you"),
            (tally["later"], "deferred"),
        ]
        said = ", ".join(f"{n} {word}" for n, word in parts if n)
        self.said[cycle, "Verify"] = (said or "Nothing to check", False)
        self._fix(cycle, kept, agents, "fix:review:", cycle < self.last)

    def _verdict(self, cycle: int, agents: list[dict]) -> None:
        verdict = next((a["answer"] for a in agents if a["label"].startswith("verdict:")), {})
        if not verdict:
            return
        if verdict.get("verdict") == "READY":
            self.said[cycle, "Verdict"] = ("Ready", False)
            return
        blockers = [b for b in _strings(verdict.get("blockers")) if b.strip()]
        blockers = blockers or [str(verdict.get("summary") or "")]
        self.said[cycle, "Verdict"] = (f"{len(blockers)} to fix first", True)
        kept = []
        for text in blockers:
            key = f"verdict|{text}"
            kept.append(self._add(cycle, key, _blocker(text), ["the verdict"], "open"))
        self._fix(cycle, kept, agents, "fix:verdict:", False)

    def _gate(self, cycle: int, agents: list[dict]) -> None:
        # A started gate reports `passed` too. Only a refused start is a result of its own.
        gates = [
            a["answer"]
            for a in agents
            if a["label"].startswith("gate:")
            and isinstance(a["answer"].get("passed"), bool)
            and not (a["label"].startswith("gate:start:") and a["answer"]["passed"])
        ]
        if gates:
            gate = gates[-1]
            if gate["passed"]:
                self.said[cycle, "Gate"] = ("Passed", False)
            else:
                self.said[cycle, "Gate"] = (
                    "Could not run"
                    if gate.get("environment") or gate.get("baseConflict")
                    else "Failed",
                    True,
                )
                failures = [f for f in _strings(gate.get("failures")) if f.strip()]
                reasons = failures or [str(gate.get("summary") or "")]
                self.why[cycle, "Gate"] = [_cut(r, TEXT_MAX) for r in reasons if r.strip()]
            self._fix(cycle, [], agents, "fix:gate:", False)

    def _fix(
        self, cycle: int, kept: list[dict], agents: list[dict], label: str, moved_on: bool
    ) -> None:
        """Settles the findings `kept` handed to the fixer whose label starts with `label`.

        A `fix:decision:` agent after it works on what the fixer before it asked about.
        `moved_on` says the run went past them, so without a fixer they were left for later.
        """
        fixers = [a for a in agents if a["label"].startswith("fix:")]
        while fixers and not fixers[0]["label"].startswith(label):
            fixers.pop(0)
        if not fixers:
            for finding in kept if moved_on else ():
                finding["state"] = "later"
            return
        answered = self._fixer(cycle, kept, fixers[0], (0, 0))
        for fixer in takewhile(lambda a: a["label"].startswith("fix:decision:"), fixers[1:]):
            if answered is None:
                return
            kept, done = answered
            for finding in kept:
                finding.update(state="open", ruled="")
            answered = self._fixer(cycle, kept, fixer, done)

    def _fixer(
        self, cycle: int, kept: list[dict], fixer: dict, before: tuple[int, int]
    ) -> tuple[list[dict], tuple[int, int]] | None:
        """Settles the findings `kept` by the answer of one `fixer`, or returns None without one.

        Returns the findings it asked about, and how many the step fixed and skipped with the
        `before` of earlier fixers.
        """
        answer = fixer["answer"]
        if fixer.get("state") != "done" or not answer:
            if not self.ended and fixer.get("state") != "error":
                for finding in kept:
                    finding["state"] = "fixing"
            return None
        asks, skipped = _dicts(answer.get("needsInput")), _dicts(answer.get("skipped"))
        addressed = _strings(answer.get("addressed"))
        # Keep the unique answer keys from keyQuestions when one item raises two questions.
        names = {}
        for ask in asks:
            base = str(ask.get("finding") or ask.get("title") or "").strip()
            about = self._about({"finding": base}, kept)
            github_id = self._github.get(about[0]["id"], "") if len(about) == 1 else ""
            if _names(base, github_id):
                base = github_id
            else:
                base = self._item_title(str(ask.get("finding") or ""), kept) or base
            name, n = base, 1
            while name in names.values():
                n += 1
                name = f"{base} ({n})"
            names[id(ask)] = name
        remaining, used, asked = [], [], []
        for finding in kept:
            about = [a for a in asks if finding in self._about(a, kept)]
            if about:
                # Two findings can share a title, so each takes a question of its own first.
                ask = next((a for a in about if a not in used), about[0])
                used.append(ask)
                # The run stops to ask, so a later cycle means the question was answered.
                finding["state"] = "settled" if cycle < self.last else "ask"
                finding["ruled"] = _cut(ask.get("question"), TEXT_MAX)
                asked.append(finding)
            else:
                remaining.append(finding)
        asks = [a for a in asks if a not in used]
        for ask in asks:
            # A fixer can ask about something no reviewer raised.
            new = {**ask, "ruled": ask.get("question")}
            state = "settled" if cycle < self.last else "ask"
            held = self._add(cycle, f"ask|{ask.get('title')}", new, ["the fix"], state)
            asked.append(held)
        # A skip that names only findings the fixer asked about says nothing new.
        skipped = [
            s
            for s in skipped
            if not (named := self._about(s, kept)) or any(f in remaining for f in named)
        ]
        # A question that names a finding we cannot match may be about any remaining one.
        unsure = any(a.get("finding") and not self._about(a, kept) for a in asks)
        commits = _strings(answer.get("commits"))
        fixed, done, left, ordered = self._fixed_findings(
            kept, remaining, skipped, addressed, commits, unsure
        )
        for finding in fixed:
            finding["state"] = "fixed"
        shas = [m[0][:7] for m in map(_SHA.match, commits) if m]
        if ordered and len(shas) == len(fixed) == done:
            for finding, sha in zip(fixed, shas, strict=True):
                finding["commit"] = sha
        elif len(shas) == 1:
            for finding in fixed:
                finding["commit"] = shas[0]
        done, left = before[0] + done, before[1] + left
        waits = len(_dicts(answer.get("needsInput")))
        parts = [(done, "fixed"), (left, "skipped"), (waits, "for you")]
        said = ", ".join(f"{n} {word}" for n, word in parts if n)
        self.said[cycle, "Fix"] = (said or "Nothing changed", False)
        for row, ask in zip(asked, used + asks, strict=True):
            self._github[row["id"]] = names[id(ask)]
        return asked, (done, left)

    def _fixed_findings(
        self,
        kept: list[dict],
        remaining: list[dict],
        skipped: list[dict],
        addressed: list[str],
        commits: list[str],
        unsure: bool,
    ) -> tuple[list[dict], int, int, bool]:
        """Return identifiable fixes, the total fixed, the total skipped and whether order is known.

        The fixes are in `addressed` order. That order is unknown when several of them
        were inferred, because nothing says which entry or commit belongs to which.

        Entries are matched against all of `kept`. Matching only `remaining` could credit
        an entry for a settled finding to its neighbour. The findings `addressed` names count
        as fixed. The rest do too when `addressed` has an unknown entry for each of them, or
        is empty beside `commits`, unless we are `unsure` or a skip matches no finding or
        does not tell its findings apart.
        """
        if not remaining:
            # Gate failures have no finding rows, and a finding the fixer asked about is not fixed.
            other = [t for t in addressed if not self._about({"title": t}, kept)]
            return [], len(other), len(skipped), True
        # A fixer can shorten a verdict or omit its location. An unmatched skip means
        # we cannot infer a fix just because nothing named the finding as skipped.
        unmatched = []
        left = 0
        for skip in skipped:
            matches = self._about(skip, kept)
            if not matches or not self._tells_apart(str(skip.get("title") or ""), matches):
                unmatched.append(skip)
                continue
            for finding in [f for f in matches if f in remaining]:
                remaining.remove(finding)
                finding["state"] = "later"
                finding["ruled"] = _cut(skip.get("reason"), TEXT_MAX)
                left += 1
        left += len(unmatched)

        # `None` holds the position of an entry we cannot match.
        fixed, leftover = [], remaining
        for title in addressed:
            matches = self._about({"title": title}, kept)
            clear = self._tells_apart(title, matches)
            named = [f for f in matches if clear and f in leftover]
            fixed += named
            leftover = [f for f in leftover if f not in named]
            # An entry that repeats a credited or settled finding says nothing about the rest.
            if not matches or any(f in leftover for f in matches):
                fixed.append(None)
        unknown = fixed.count(None)
        covered = unknown >= len(leftover) if addressed else bool(commits)
        if covered and not unmatched and not unsure:
            ordered = unknown <= 1 and len(leftover) <= 1
            rest = iter(leftover)
            fixed = [f or next(rest, None) for f in fixed]
            fixed = [f for f in fixed if f] + list(rest)
            return fixed, len(fixed), left, ordered
        fixed = [f for f in fixed if f]
        # Leave ambiguous rows open. Never attach a skip reason or commit by guesswork.
        # A commit without an `addressed` entry may be the fix of any of them.
        guessed = unsure or unknown or (commits and not addressed)
        if not guessed and len(leftover) == len(unmatched):
            why = " ".join(str(s.get("reason") or "") for s in unmatched)
            if len(unmatched) > 1:
                why = (
                    "The fixer skipped several findings without saying which reason "
                    f"belongs to which: {why}"
                )
            for finding in leftover:
                finding["state"] = "later"
                finding["ruled"] = _cut(why, TEXT_MAX)
        return fixed, len(fixed) + unknown, left, True

    def _about(self, entry: dict, findings: list[dict]) -> list[dict]:
        """Returns the findings `entry` names, by the fixer's name for them, else title, else place.

        When several titles match, the place picks among them.
        """
        text = f"\n{entry.get('title') or ''}\n{entry.get('finding') or ''}"
        # Longest first, so a name or title inside a longer one is not taken as named too.
        ids, rest = set(), text
        for name in sorted(
            {self._github.get(f["id"], "").lower() for f in findings} - {""}, key=len, reverse=True
        ):
            if _names(rest, name):
                ids.add(name)
                rest = _name_pattern(name).sub("\n", rest)
        if ids:
            return [f for f in findings if self._github.get(f["id"], "").lower() in ids]
        titles, rest = set(), text.lower()
        for title in sorted({_title(f) for f in findings} - {""}, key=len, reverse=True):
            if title in rest:
                titles.add(title)
                rest = rest.replace(title, "\n")
        titled = [f for f in findings if _title(f) in titles]
        placed = [f for f in titled or findings if _places(text, f)]
        return placed or titled

    def _item_title(self, text: str, findings: list[dict]) -> str:
        """Returns the title of the one review finding `text` names, as `itemNamed` in converge."""
        full = [self._full.get(f["id"]) for f in findings]
        titles = [t for t in full if _norm(t) and _norm(t) in _norm(text)]
        longest = [t for t in titles if len(_norm(t)) == max(len(_norm(o)) for o in titles)]
        return longest[0] if len(longest) == 1 else ""

    def _tells_apart(self, text: str, matches: list[dict]) -> bool:
        """Whether `text` names each of `matches` by an id, title or place of its own."""
        ids = [f for f in matches if _names(text, self._github.get(f["id"], ""))]
        titles = {f["title"].lower() for f in matches if _titles(text, f)}
        places = {(f["file"], f["line"]) for f in matches if _places(text, f)}
        return len(matches) in (1, len(ids), len(titles), len(places))


def _github_id(item: dict) -> str:
    """Returns the id in a review bot item's `<kind>:<id>` key."""
    return str(item.get("key") or "").partition(":")[2]


def _names(text: str, github_id: str) -> bool:
    """Whether `text` names `github_id`, as converge's title `<author> <kind> <id>` does.

    The id alone or the item's `<kind>:<id>` key also counts.
    """
    return bool(github_id) and _name_pattern(github_id).search(text) is not None


def _name_pattern(github_id: str) -> re.Pattern[str]:
    return re.compile(rf"(?:^|\s|thread:|review:){re.escape(github_id)}(?![\w-])", re.I)


def _title(finding: dict) -> str:
    """Returns the finding's title in the form it is searched for in a fixer's text."""
    # A verdict's blocker is listed with its first letter capitalised.
    return finding["title"].rstrip("…").lower()


def _titles(text: str, finding: dict) -> bool:
    """Whether `text` holds the finding's title."""
    title = _title(finding)
    return bool(title) and title in text.lower()


def _places(text: str, finding: dict) -> bool:
    """Whether `text` holds the finding's `file:line`, and not just as part of a longer one."""
    if not (finding["file"] and finding["line"]):
        return False
    place = re.escape(f"{finding['file']}:{finding['line']}")
    return re.search(rf"(?<![\w./-]){place}(?!\d)", text) is not None
