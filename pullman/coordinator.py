"""The coordinator: one always-running session that steers pull requests toward merge.

The board does the watching and the session only the judging, so it is woken only
with the pull request lines that changed into a state needing action. A machine
problem (memory pressure, swap, low disk) shows on the button as it stands, and is
told when the `health_every_minutes` check finds it, at most once a day. A dead session
is started again with the trunk-red lead's backoff. A conversation past
`fresh_above_tokens`, or past `fresh_when_idle_tokens` after an hour of silence, starts
fresh at its next pass or when a dead session is started again.
"""

from __future__ import annotations

import contextlib
import json
import math
import re
import shutil
import threading
import time
from collections.abc import Sequence
from datetime import datetime
from pathlib import Path

from . import (
    account_moves,
    backends,
    config,
    conversations,
    platforms,
    sessions,
    settings,
    todos,
    trunkred,
    workflow,
)
from . import digest as conversation_digest
from .actions import claude, common, work
from .providers import UnreadableState, write_json
from .providers.processes import PRESSURE_NAMES, pressure_rank

TICK_SECONDS = 60.0
DAY_SECONDS = 86400.0
# Claude keeps a conversation's prompt cached this long after its last reply. A wake
# after that pays for the whole conversation again, so a fresh one is the cheaper wake.
PROMPT_CACHE_SECONDS = 3600.0
# A conversation the board started fresh is replaced again only once it holds this
# many times what it held at its first pass, so a costly start is never repeated at once.
FRESH_GROWTH = 1.5
# Older than this a pull request is dormant, and left alone unless it moves or is handed over.
DORMANT_SECONDS = 7 * 86400

DIR = "coordinator"
RECORD = "supervisor.json"
# Written by the session, read by the board for the header.
REPORT = "report.json"
# Written by the session, one line per action, each led by its UTC time.
LOG = "actions.log"
# What the operator sent the session from the board, one JSON object per line.
MESSAGES = "messages.jsonl"
# The operator's answers that hold back a question the report still asks, as a JSON list.
ANSWERS = "answers.json"
# How many recent passes the board keeps and shows, and how much of the log it reads for them.
PASS_HISTORY = 20
LOG_TAIL_BYTES = 64 * 1024
# A needs-you entry offers at most this many answers before the operator's own words.
MAX_OPTIONS = 4
# Held around every paste into the coordinator's input box. Two pastes at once land in one
# prompt, and the second then waits for text the first Enter already sent.
_send_lock = threading.Lock()
# Held around every read-modify-write of `RECORD`, so the supervisor and a start from the
# board never overwrite each other's changes.
_record_lock = threading.Lock()
# Held around every read-modify-write of `ANSWERS`.
_answers_lock = threading.Lock()
# Said on every pass while `[coordinator] merge` is on, so switching it off holds
# the next pass back even in a conversation that was told it was on.
MERGING = "Merging is on for this pass (see Merging in your brief)."
# Said on every pass, since a resumed conversation or a project's own brief may not know
# these fields.
REPORT_FIELDS = (
    "In the report, every `needs_you` entry, also one kept from an earlier pass, has "
    '`"options": ["...", "..."]`: two to four short answers, the one you recommend first. '
    "Leave out what the board shows itself: a menu, question dialog or permission prompt open in "
    "a pull request's own session, an API error that stopped it, and its converge stopped on a "
    "question, a spent cycle budget or problems that came back after a fix. Put what helps to "
    "answer one in that pull request's note. The board does not ask about any other converge stop, "
    "so ask here when one needs the operator. The board does not show a question a "
    "session wrote in its reply before ending its turn, so pass that one on. "
    "The board stops asking for a converge once `.pr_run.moved` is true, so ask that yourself. "
    'A question you pass on for a session has `"from_session": true`. '
    '`"notes": {"<pr>": "..."}` says in one plain sentence per pull request in scope why a '
    "merge-ready one sits where it does in the order, or what another one waits on. "
    "Each question names what to decide in one short sentence ending in a question mark, "
    "with the background in sentences after it. `summary` is one line per thing that "
    'changed, a few words each such as "#409 merged", without commit hashes or anything '
    "the other fields say."
)


def directory() -> Path:
    return workflow.directory() / DIR


def merging(cfg: object) -> bool:
    """Whether the coordinator merges the merge queue: the operator's switch, else the config's."""
    chosen = settings.coordinator_merge()
    return cfg.merge if chosen is None else chosen


# -- what each pull request is doing --------------------------------------------


# The full reason for a hold is on the card. GitHub can change it on every
# refresh, so keep it out of the wake-up line until the PR can merge.
HELD = " converge READY but held"
WAITING = " converge READY but waiting"
PASSIVE = (" converging", ": the board restarts it once fixed", WAITING)
MERGE_READY = " merge-ready"
# The stops of a converge that can end short of ready although an earlier verdict was `READY`.
BOT_STOPS = ("bot-held", "bot-silent")
UNSETTLED_STOPS = (
    "base-conflict",
    "base-broken",
    "bot-pending",
    "decision-unapplied",
    "fix-failed",
    "gate-failed",
    "needs-approval",
    "needs-input",
    "not-converging",
    "verdict-failed",
)
# Ends the line of a stop the page no longer lists in Needs you, as `prNeed` skips one
# the branch has moved past.
UNASKED = " (the branch has moved past the run, so the board no longer asks)"


def passive(line: str) -> bool:
    return line.endswith(PASSIVE)


def out_of_scope(pull: dict, trunk: str, now: float, patterns: tuple[str, ...] = ()) -> str | None:
    """Why the coordinator leaves this pull request alone, or None when it is in scope.

    The operator's own choice beats the defaults, which leave a draft or a dormant one alone.
    A stacked one stays out even when handed over, because its base keeps moving until it
    targets the trunk.
    """
    if str(pull.get("state") or "OPEN") != "OPEN":
        return "closed"
    handed = pull.get("handed")
    if handed is False:
        return "taken back"
    if pull.get("draft") and not handed:
        return "draft"
    if not pull.get("worktree"):
        return "no worktree"
    if not config.on_trunk(pull.get("base") or trunk, trunk, patterns):
        return "stacked"
    updated = pull.get("updated_ts") or 0.0
    running = (pull.get("pr_run") or {}).get("running")
    if now - updated > DORMANT_SECONDS and not handed and not running:
        return "dormant"
    return None


def hand_over_converged(pr: str, pull: dict | None, cfg: object, now: float) -> bool:
    """Hands over a pull request whose converge was just asked for. Returns False when unsaved.

    One already in scope keeps the defaults, so it still leaves once it is drafted or dormant.
    `pull` is None for one the board does not list yet, where only a take back counts.
    """
    if pull is None:
        outside = workflow.handed(pr) is False
    else:
        outside = out_of_scope(pull, cfg.trunk, now, cfg.trunk_patterns) is not None
    if not outside:
        return True
    try:
        workflow.set_handed(pr, True)
    except UnreadableState:
        return False
    return workflow.handed(pr) is True


def left_alone(
    pulls: list[dict], trunk: str, now: float, patterns: tuple[str, ...] = ()
) -> dict[str, int]:
    """How many open pull requests are out of scope, by reason."""
    counts: dict[str, int] = {}
    for pull in pulls:
        reason = out_of_scope(pull, trunk, now, patterns)
        if reason and reason != "closed":
            counts[reason] = counts.get(reason, 0) + 1
    return counts


def held_back(pulls: list[dict], lines: dict[str, str]) -> list[dict]:
    """The in-scope pull requests a converge found READY that still cannot merge, each with why."""
    out = []
    for pull in pulls:
        reviewed = _reviewed(pull)
        if reviewed and pull.get("hold") and str(pull.get("number")) in lines:
            out.append({"pr": pull.get("number"), "why": pull["hold"]})
    return out


def _reviewed(pull: dict) -> bool:
    """Whether a converge cleared the branch as it is, with no commit since.

    A `READY` verdict can be older than what the run stopped on. The review bot's approval stands
    in for the verdict, which such a run records only once the bot approved.
    """
    run = pull.get("pr_run") or {}
    stop = run.get("stop")
    if run.get("moved") or stop in UNSETTLED_STOPS:
        return False
    if stop in BOT_STOPS:
        return bool(pull.get("bot_approved"))
    return str(run.get("verdict") or "").upper() == "READY"


def _hand_gate(pull: dict) -> str | None:
    """How a gate started on the board went on this head, where no gate artifact decides that."""
    verdict = str(pull.get("verdict") or "")
    if verdict != "none" and not verdict.startswith("checks_"):
        return None
    return workflow.gate_on(str(pull.get("number")), str(pull.get("head_sha") or ""))


def _gated(pull: dict, stop: str | None, hand: str | None) -> bool:
    """Whether a green pull request passed a gate, also when its run stopped before that."""
    if hand in ("failed", "running"):
        return False
    verdict = str(pull.get("verdict") or "")
    if stop not in ("gate-blocked", *BOT_STOPS) or hand == "passed":
        return True
    # Without a verdict source every open pull request is green, whatever its checks say.
    if verdict == "none":
        return bool(pull.get("ci_passed")) and pull.get("checks") == "passed"
    return bool(pull.get("ci_passed")) or not verdict.startswith("checks_")


def _kept_back(edited: bool, hand: str | None) -> str | None:
    """What keeps a reviewed pull request back that the run itself did not stop on."""
    if edited:
        return " but its worktree has other files: look for uncommitted edits"
    return {"failed": " but its gate failed: read its log", "running": ", gate running"}.get(
        hand or ""
    )


def classify(
    pull: dict, trunk: str, now: float, patterns: tuple[str, ...] = (), error: str | None = None
) -> str | None:
    """One line saying what this pull request needs, or None when it is out of scope.

    The head is part of the line, so a push is a change even when the state is
    not. Distance behind the trunk is not, or every merge to it would wake the
    session for every pull request at once. Neither is a running converge's
    phase or head, which move on every step and every fix commit it makes.
    `error` is the API error one of its sessions stopped on, which the board no
    longer retries. It comes first, since that session holds up everything else.
    """
    if out_of_scope(pull, trunk, now, patterns):
        return None
    run = pull.get("pr_run") or {}
    head = str(pull.get("head_sha") or "")[:9] or "?"
    tag = f"#{pull.get('number')} @{head}"
    if error:
        return f"{tag} its session stopped on an API error the board gave up retrying: {error}"
    if pull.get("mergeable") == "CONFLICTING":
        return f"{tag} conflicts with {trunk}: rebase it"
    stop = run.get("stop")
    if run.get("dead"):
        return f"{tag} converge died mid-run: restart it"
    if run.get("running"):
        return f"#{pull.get('number')} converging"
    ready, moved = _reviewed(pull), bool(run.get("moved"))
    pushed = (pull.get("local_head") or {}).get("sha") == (pull.get("remote_head") or {}).get("sha")
    # Ahead of the stops, so a gate re-run by hand that went green reads as
    # ready even while the card still carries the stop it was blocked on.
    edited = ready and bool(run.get("stale"))
    hand = _hand_gate(pull) if ready else None
    green = pull.get("bucket") == "green" and _gated(pull, stop, hand)
    if ready and green and pushed and not edited:
        if pull.get("hold"):
            waiting = (
                pull.get("approvals_error")
                or pull.get("missing_approvers")
                or pull.get("mergeable") == "UNKNOWN"
                or pull.get("merge_state") == "UNKNOWN"
            )
            if waiting and pull.get("review") != "CHANGES_REQUESTED":
                return f"{tag}{WAITING}"
            return f"{tag}{HELD}"
        return f"{tag}{MERGE_READY}"
    if stop == "base-broken":
        return f"{tag} converge waits on a red {trunk}: the board restarts it once fixed"
    unasked = UNASKED if moved else ""
    if stop == "needs-input":
        question = (run.get("questions") or ["a decision"])[0]
        return f"{tag} converge asks: {question}{unasked}"
    if stop == "needs-approval":
        return f"{tag} converge spent its cycle budget short of ready{unasked}"
    if stop == "not-converging":
        return f"{tag} converge is contested: the same problems came back after a fix{unasked}"
    # Only a converge counts cycles, so a stop of the `pr` skill asks for nothing here.
    if moved and (run.get("verdict") or run.get("cycle") is not None or stop in BOT_STOPS):
        return f"{tag} changed since its converge: start it again"
    if ready and (kept := _kept_back(edited, hand)):
        return f"{tag} converge READY{kept}"
    if stop == "gate-blocked" and run.get("gate_kind") == "ci":
        return f"{tag} converge READY but its CI could not run: re-run its CI"
    if stop == "gate-blocked":
        return f"{tag} converge READY but its gate is blocked ({pull.get('verdict')}): re-gate it"
    if ready:
        if not pushed:
            return f"{tag} converge READY but differs from GitHub: have its session push or pull"
        # Green checks that still prove no gate are the review bot's own.
        gate = "none" if pull.get("bucket") == "green" else pull.get("verdict")
        return f"{tag} converge READY, gate {gate}"
    if stop:
        return f"{tag} converge stopped {stop}"
    return f"{tag} not converged yet"


def digest(
    pulls: list[dict],
    trunk: str,
    now: float,
    patterns: tuple[str, ...] = (),
    errors: dict[str, str] | None = None,
) -> dict[str, str]:
    """Each in-scope pull request's line, by number. `errors` is `classify`'s, by number."""
    errors = errors or {}
    lines = {}
    for pull in pulls:
        line = classify(pull, trunk, now, patterns, errors.get(str(pull.get("number"))))
        if line is not None:
            lines[str(pull.get("number"))] = line
    return lines


def changes(told: dict[str, str], lines: dict[str, str]) -> list[str]:
    """What moved since the session was last told, newest number first.

    Passive lines are among them, so a pass tells the whole story, but only the
    others are worth waking the session for.
    """
    out = [lines[pr] for pr in sorted(lines, key=int, reverse=True) if told.get(pr) != lines[pr]]
    gone = sorted((pr for pr in told if pr not in lines), key=int, reverse=True)
    out += [
        f"#{pr} left scope: merged, closed, taken back, drafted, stacked or dormant" for pr in gone
    ]
    return out


# -- the machine ----------------------------------------------------------------


def read_machine() -> dict:
    """Memory pressure, swap and free disk, each None where it could not be read.

    Free disk is the home volume's as `df` reports it, not Finder's figure, which
    counts space held by local snapshots as available.
    """
    reading: dict = {
        "pressure": PRESSURE_NAMES.get(platforms.memory_pressure()),
        "swap_gb": platforms.swap_gb(),
        "disk_free_gb": None,
    }
    with contextlib.suppress(OSError):
        reading["disk_free_gb"] = shutil.disk_usage(Path.home()).free / platforms.GB
    return reading


def machine_problems(reading: dict, cfg: object) -> list[dict]:
    """What is wrong with the machine, each with the key it is told under.

    The pressure key carries its level, so a warning that turns critical is
    told again.
    """
    problems = []
    pressure = reading.get("pressure")
    if pressure_rank(pressure) >= 2:
        problems.append({"key": f"pressure:{pressure}", "text": f"memory pressure is {pressure}"})
    swap = reading.get("swap_gb")
    if swap is not None and swap >= cfg.swap_alarm_gb:
        problems.append({"key": "swap", "text": f"swap holds {swap:.1f} GB"})
    free = reading.get("disk_free_gb")
    if free is not None and free < cfg.disk_alarm_gb:
        problems.append({"key": "disk", "text": f"only {free:.0f} GB free on disk"})
    return problems


def told_problems(held: object, keys: list[str], now: float) -> dict[str, float]:
    """When each machine problem was told, without the ones that may be told again.

    A problem is forgotten once it is gone and was told a day ago or longer, so
    one that comes and goes wakes the session at most once a day. `held` is a
    bare list of keys in a record written before the times were kept.
    """
    told = held if isinstance(held, dict) else dict.fromkeys(held or [], 0.0)
    return {k: at for k, at in told.items() if k in keys or now - at < DAY_SECONDS}


# -- what the board remembers between ticks -------------------------------------


def load() -> dict:
    try:
        held = json.loads((directory() / RECORD).read_text("utf-8"))
    except (OSError, ValueError):
        return {}
    return held if isinstance(held, dict) else {}


def store(record: dict) -> None:
    with contextlib.suppress(OSError):
        path = directory() / RECORD
        path.parent.mkdir(parents=True, exist_ok=True)
        write_json(path, record)


def _answers() -> list[dict]:
    """The operator's answers as `{pr, question, text, at, cid}`, as `tell` stored them."""
    try:
        held = json.loads((directory() / ANSWERS).read_text("utf-8"))
    except (OSError, ValueError):
        return []
    return [a for a in held if isinstance(a, dict)] if isinstance(held, list) else []


def _store_answers(answers: list[dict]) -> None:
    with contextlib.suppress(OSError):
        write_json(directory() / ANSWERS, answers)


def _asked(entry: dict) -> tuple:
    """What tells a question apart. The same wording can be asked about two pull requests."""
    return entry.get("pr"), entry.get("question")


def _checked_answer(raw: object) -> dict:
    """The question a message answers and the answer, as the page sent them."""
    answer = raw if isinstance(raw, dict) else {}
    pr, question, text = (answer.get(key) for key in ("pr", "question", "text"))
    valid_pr = pr is None or (isinstance(pr, int) and not isinstance(pr, bool))
    if not (valid_pr and isinstance(question, str) and isinstance(text, str) and text.strip()):
        raise common.ActionError("answer must hold a question, its pull request and a text")
    return {"pr": pr, "question": question, "text": text.strip()}


def _unsettled(answers: list[dict]) -> list[dict]:
    """The answers the coordinator may still act on.

    One is settled once the turn that read it ended. One is lost once the session started
    again or moved to another conversation. This reads transcripts, so call it only with
    answers held.
    """
    starts = [p["at"] for p in load().get("passes") or [] if p["kind"] == "start"]
    started = max(starts, default=0.0)
    try:
        current = workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND)
    except UnreadableState:
        current = None
    live = [
        a
        for a in answers
        if (a.get("at") or 0.0) > started and (not current or a.get("cid") in (None, current))
    ]
    if not live:
        return []
    ended = {m["at"] for m in _with_replies(_messages()) if m.get("ended")}
    return [a for a in live if a["at"] not in ended]


def _with_answers(needs: list[dict]) -> list[dict]:
    """The questions, each one the operator answered with that answer as `answered`.

    An answer is forgotten once its question is gone, so the same one asked again later waits.
    A question kept after its answer was read or lost waits again too.
    """
    asked = [_asked(need) for need in needs]
    with _answers_lock:
        held = _answers()
        kept = [a for a in held if _asked(a) in asked]
        kept = _unsettled(kept) if kept else kept
        if len(kept) != len(held):
            _store_answers(kept)
    given = {_asked(a): a.get("text") for a in kept}
    return [
        {**need, "answered": given[key]} if given.get(key) else need
        for need, key in zip(needs, asked, strict=True)
    ]


def read_report(ready: set[int] | None = None) -> dict | None:
    """What the session last reported, kept to the shape the page draws.

    Written by a model, so every field is checked rather than trusted, and a
    field that is not what it should be is dropped rather than failing the rest.
    """
    try:
        raw = json.loads((directory() / REPORT).read_text("utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(raw, dict):
        return None

    def numbers(key: str) -> list[int]:
        value = raw.get(key)
        if not isinstance(value, list):
            return []
        # The agent's last report may predate a push or a dismissed approval.
        return [
            n
            for n in value
            if isinstance(n, int) and not isinstance(n, bool) and (ready is None or n in ready)
        ]

    def words(value: object) -> list[str]:
        if not isinstance(value, list):
            return []
        return [w.strip() for w in value if isinstance(w, str) and w.strip()]

    needs = []
    for entry in raw.get("needs_you") or []:
        if isinstance(entry, dict) and isinstance(entry.get("question"), str):
            pr = entry.get("pr")
            needs.append(
                {
                    "pr": pr if isinstance(pr, int) and not isinstance(pr, bool) else None,
                    "question": entry["question"],
                    "options": words(entry.get("options"))[:MAX_OPTIONS],
                    "from_session": entry.get("from_session") is True,
                }
            )
    notes = raw.get("notes")
    at = raw.get("at")
    summary = raw.get("summary")
    return {
        "at": float(at) if isinstance(at, (int, float)) and not isinstance(at, bool) else None,
        "merge_ready": numbers("merge_ready"),
        "merge_order": numbers("merge_order"),
        "needs_you": _with_answers(needs),
        "notes": {
            str(pr): note
            for pr, note in (notes.items() if isinstance(notes, dict) else ())
            if str(pr).isdigit() and isinstance(note, str) and note.strip()
        },
        "summary": summary if isinstance(summary, str) else "",
    }


# -- what it did ----------------------------------------------------------------


STAMP = re.compile(r"^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ)\s+(.*)$")
# The tags Claude wraps a long pasted message in.
PASTE_TAG = re.compile(r"</?pasted_content\b[^>]*>")


def remember_pass(memory: dict, now: float, kind: str, woke: Sequence[str] = ()) -> None:
    """Records a pass the board started (`start`, `pass` or `heartbeat`) and what woke it."""
    entry = {"at": now, "kind": kind, "woke": list(woke)}
    memory["passes"] = [*(memory.get("passes") or []), entry][-PASS_HISTORY:]


def _log_lines() -> list[tuple[float, str]]:
    """The end of the session's log as (time, text), oldest first.

    A line without a valid time continues the one before it. The first line of the read
    is dropped when the read starts mid-file, since it is likely cut.
    """
    path = directory() / LOG
    try:
        with path.open("rb") as handle:
            size = handle.seek(0, 2)
            handle.seek(max(size - LOG_TAIL_BYTES, 0))
            text = handle.read().decode("utf-8", "replace")
    except OSError:
        return []
    rows = text.splitlines()
    if size > LOG_TAIL_BYTES:
        rows = rows[1:]
    out: list[tuple[float, str]] = []
    for row in rows:
        found = STAMP.match(row)
        if found:
            try:
                at = datetime.strptime(found[1], "%Y-%m-%dT%H:%M:%S%z").timestamp()
            except ValueError:
                at = None
            if at is not None:
                out.append((at, found[2].strip()))
                continue
        if out and row.strip():
            out[-1] = (out[-1][0], f"{out[-1][1]} {row.strip()}")
    return out


def _messages() -> list[dict]:
    """What the operator sent from the board, oldest first."""
    try:
        rows = (directory() / MESSAGES).read_text("utf-8").splitlines()
    except OSError:
        return []
    out = []
    for row in rows[-PASS_HISTORY:]:
        with contextlib.suppress(ValueError):
            entry = json.loads(row)
            if isinstance(entry, dict) and isinstance(entry.get("at"), (int, float)):
                text = str(entry.get("text") or "")
                cid = entry.get("cid")
                out.append(
                    {
                        "at": float(entry["at"]),
                        "kind": "message",
                        "woke": [text],
                        "cid": cid if isinstance(cid, str) else None,
                    }
                )
    return out


def _typed_lines(text: str) -> str:
    return "\n".join(line.strip() for line in PASTE_TAG.sub("", text).strip().splitlines())


def _reply(said: list[tuple[str, str]], start: int, text: str) -> tuple[str | None, int]:
    """Finds the operator's message `text` in `said` from `start` on.

    Returns what the session said at the end of the turn that read it, and where to look for
    the next message. The first is "" when that turn ended without words, and None when it
    still runs or `text` was not found. Claude can join waiting messages into one, so `text` also
    matches as whole lines of a longer one. That one is searched again for the next message,
    unless `text` is its last part.
    """
    wanted = _typed_lines(text)
    for i in range(start, len(said)):
        role, words = said[i]
        typed = _typed_lines(words) if role == conversation_digest.USER else None
        if typed == wanted or (typed and f"\n{wanted}\n" in f"\n{typed}\n"):
            reports = (t for r, t in said[i + 1 :] if r == conversation_digest.REPORT)
            last = typed == wanted or typed.endswith(f"\n{wanted}")
            return next(reports, None), i + last
    return None, start


def _with_replies(messages: list[dict]) -> list[dict]:
    """Returns the operator's messages, oldest first, each with the `reply` it got, if any.

    `ended` is set once the turn that read the message ended, also when it said nothing.

    A message is looked for in the conversation `tell` recorded with it. One recorded
    without a conversation is looked for in those the board still knows. Messages the
    session read in one turn share its reply.
    """
    try:
        current = workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND)
        replaced = workflow.superseded_ids(sessions.COORD_ID, sessions.COORD_KIND)
    except UnreadableState:
        current, replaced = None, []
    known = [*reversed(replaced), *([current] if current else [])]
    said: dict[str, list[tuple[str, str]]] = {}
    reached: dict[str, int] = {}
    out = []
    for message in messages:
        entry = {k: v for k, v in message.items() if k != "cid"}
        for cid in [message["cid"]] if message.get("cid") else known:
            if cid not in said:
                said[cid] = []
                with contextlib.suppress(OSError):
                    said[cid] = conversation_digest.exchange(cid, ended_only=True)
            reply, reached[cid] = _reply(said[cid], reached.get(cid, 0), message["woke"][0])
            if reply is not None:
                entry["ended"] = True
                if reply:
                    entry["reply"] = reply
                break
        out.append(entry)
    return out


def read_log() -> list[dict]:
    """The latest passes, newest first, each with what started it and the log lines it wrote.

    A log line belongs to the latest pass or message that started before it, or in the same
    second, since log lines carry whole seconds. Lines older than every one the board
    recorded share one entry, with what started them unknown. A message also has the
    session's `reply` to it, once the turn that read it has ended.
    """
    messages = [{k: v for k, v in m.items() if k != "ended"} for m in _with_replies(_messages())]
    starts = sorted([*(load().get("passes") or []), *messages], key=lambda p: p["at"])
    passes = [{**p, "lines": []} for p in starts]
    loose: dict | None = None
    for at, text in _log_lines():
        owner = None
        for entry in passes:
            if math.floor(entry["at"]) <= at:
                owner = entry
            else:
                break
        if owner is None:
            loose = loose or {"at": at, "kind": "log", "woke": [], "lines": []}
            owner = loose
        owner["lines"].append(text)
    merged = sorted([*([loose] if loose else []), *passes], key=lambda p: p["at"], reverse=True)
    return merged[:PASS_HISTORY]


def start(repo_root: Path, prompt: str, **options: object) -> tuple[common.ActionResult, bool]:
    """Opens the coordinator with `work.start_coordinator`, under `_send_lock`.

    A session started here is typed its launch prompt, which must not merge with a `tell`.
    """
    with _send_lock:
        return work.start_coordinator(repo_root, prompt, **options)


def open_session(repo_root: Path, prompt: str, **options: object) -> common.ActionResult:
    """Opens the coordinator for the operator, recording a `start` pass when that started it."""
    now = time.time()
    result, started = start(repo_root, prompt, **options)
    if started:
        with _record_lock:
            memory = load()
            remember_pass(memory, now, "start")
            store(memory)
    return result


def tell(
    text: str,
    engine: object | None = None,
    now: float | None = None,
    answer: object = None,
) -> common.ActionResult:
    """Types the operator's message into the coordinator, and records it for the board's view.

    `answer` is the `{pr, question, text}` of a message that answers one of its questions.
    """
    text = text.strip()
    if not text:
        raise common.ActionError("nothing to send")
    given = None if answer is None else _checked_answer(answer)
    engine = engine if engine is not None else backends.current()
    name = sessions.fixed_name(sessions.COORD_KIND)
    if account_moves.is_moving(name):
        raise common.ActionError("the coordinator is restarting, try again shortly", 409)
    state = trunkred.observe_lead(engine, name)
    if state in ("absent", "ended"):
        raise common.ActionError("the coordinator is not running. Open it to start it again.", 409)
    if state == "asking":
        raise common.ActionError(
            "the coordinator has a menu open. Answer it in the terminal first.", 409
        )
    with _send_lock:
        if not engine.send_prompt(name, text):
            raise common.ActionError("the message did not reach the coordinator", 502)
        path = directory() / MESSAGES
        path.parent.mkdir(parents=True, exist_ok=True)
        try:
            kept = path.read_text("utf-8").splitlines()[1 - PASS_HISTORY :]
        except OSError:
            kept = []
        entry = {"at": time.time() if now is None else now, "text": text}
        # Kept with the message, since the board forgets the conversations it replaced.
        with contextlib.suppress(UnreadableState):
            entry["cid"] = workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND)
        path.write_text("".join(f"{row}\n" for row in [*kept, json.dumps(entry)]), "utf-8")
        if given:
            given.update(at=entry["at"], cid=entry.get("cid"))
            with _answers_lock:
                others = [a for a in _answers() if _asked(a) != _asked(given)]
                _store_answers([*others, given])
    return common.ActionResult(True, 0, "sent to the coordinator", [])


# -- the session ----------------------------------------------------------------


def last_pass_at(memory: dict) -> float:
    """When the session was last woken: its last pass, or its last start if that is later."""
    return max([memory.get("passed_at") or 0.0, *(memory.get("spawns") or [])])


def step(state: str, memory: dict, now: float, every: float, heartbeat: float, moved: bool) -> str:
    """spawn, backoff, pass or wait: what to do about the coordinator this tick.

    `asking` and `moving` wait: a prompt typed at a menu answers it, and a
    session moving accounts is about to be brought back by the move itself.
    """
    spawns = memory.get("spawns") or []
    if state in ("absent", "ended"):
        return "spawn" if now >= trunkred.next_spawn_at(spawns, now) else "backoff"
    if state != "resting":
        return "wait"
    gap = now - last_pass_at(memory)
    if gap >= heartbeat or (moved and gap >= every):
        return "pass"
    return "wait"


def heartbeat_seconds(cfg: object, memory: dict, mergeable: bool) -> float:
    """How long after its last pass the session is woken with nothing changed.

    A day after a pass that told nothing new, unless a merge-ready pull request
    may be merged, which only a heartbeat notices.
    """
    heartbeat = cfg.heartbeat_minutes * 60
    if memory.get("quiet") and not mergeable:
        heartbeat = max(heartbeat, DAY_SECONDS)
    return heartbeat


def _lines(lines: dict[str, str]) -> str:
    return "\n".join(f"- {line}" for line in lines) if lines else "- none"


def _machine(problems: list[str]) -> str:
    if not problems:
        return ""
    return "\nThe machine needs attention (see Machine in your brief):\n" + _lines(problems)


def _merging(merge: bool) -> str:
    return f"\n{MERGING}" if merge else ""


def _reminders() -> str:
    """Returns what every message repeats, whatever the coordinator's brief says."""
    name = sessions.fixed_name(sessions.COORD_KIND)
    return (
        f'{REPORT_FIELDS} Send `"from": "{name}"` in every POST to `/api/session`: without it, '
        "a converge you start undoes the operator's take back."
    )


def launch_message(
    lines: dict[str, str], checkout: Path, machine: Sequence[str] = (), merge: bool = False
) -> str:
    ordered = [lines[pr] for pr in sorted(lines, key=int, reverse=True)]
    return (
        "You are the board's coordinator. Your brief is your system prompt "
        f"({claude.saved_brief(claude.COORD_BRIEF)}). "
        f"Main checkout: {checkout}. Your directory: {directory()}. "
        f"Your session name: {sessions.fixed_name(sessions.COORD_KIND)}. "
        "Start from state.json in your directory, and drop from it every pull request "
        "not listed here. Run a pass now. The board read every pull request in scope as:\n"
        + _lines(ordered)
        + _machine(list(machine))
        + _merging(merge)
        + f"\n{_reminders()}"
    )


def pass_message(
    moved: list[str], total: int, machine: Sequence[str] = (), merge: bool = False
) -> str:
    if not moved and machine:
        return (
            f"Coordinator machine pass.{_machine(list(machine))}\nNo pull request changed. "
            f"Report it, refresh {directory() / REPORT}, then end your turn. {_reminders()}"
        )
    unchanged = total - len([m for m in moved if "left scope" not in m])
    head = (
        "Coordinator pass. Changed since your last pass:"
        if moved
        else ("Coordinator heartbeat pass. Nothing changed since your last pass:")
    )
    return (
        f"{head}\n{_lines(moved)}\n{max(unchanged, 0)} other pull requests are as you last saw "
        f"them.{_machine(list(machine))}{_merging(merge)}\nAct on what changed, refresh "
        f"{directory() / REPORT}, then end your turn. {_reminders()}"
    )


def context_full(cfg: object, now: float, memory: dict) -> bool:
    """Whether the coordinator's next pass should start a fresh conversation.

    It should past `fresh_above_tokens`, and past `fresh_when_idle_tokens` once the
    conversation has been silent for `PROMPT_CACHE_SECONDS`. A conversation that
    cannot be read is not full: starting fresh on no evidence would drop one the
    operator may be mid-way through.

    A `floor` of None in `memory` marks a conversation the board started fresh and
    has not measured yet. Its size at this first pass is recorded there.
    """
    try:
        cid = workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND)
    except UnreadableState:
        return False
    used = conversations.context_tokens(cid)
    if used is None:
        return False
    if memory.get("floor", 0.0) is None:
        memory["floor"] = float(used)
    grown = FRESH_GROWTH * (memory.get("floor") or 0.0)
    if used >= max(cfg.fresh_above_tokens, grown):
        return True
    written = conversations.last_written(cid)
    idle = written is not None and now - written >= PROMPT_CACHE_SECONDS
    return idle and used >= max(cfg.fresh_when_idle_tokens, grown)


def supervise(board: object, engine: object | None = None, now: float | None = None) -> dict:
    """Read the pull requests, keep the coordinator alive, and wake it on a change.

    Acts only on a GitHub read that worked: an empty list from a failed read is
    not every pull request merging at once, and telling the session so would
    have it forget the lot.
    """
    with _record_lock:
        return _supervise(board, engine, now)


def _supervise(board: object, engine: object | None, now: float | None) -> dict:
    now = time.time() if now is None else now
    cfg = board.cfg.coordinator
    memory = load()
    # Read every tick, before the pull requests, so the button stays current and a
    # failed GitHub read never stops it. The session's view moves every `health_every_minutes`.
    reading = read_machine()
    live = {**reading, "at": now, "problems": machine_problems(reading, cfg)}
    machine = memory.get("machine") or {}
    if now - (machine.get("at") or 0.0) >= cfg.health_every_minutes * 60:
        machine = live
        memory["machine"] = machine
        store(memory)
    problems = machine.get("problems") or []
    keys = [p["key"] for p in problems]
    told_machine = told_problems(memory.get("machine_told"), keys, now)
    memory["machine_told"] = told_machine
    fresh = [p["text"] for p in problems if p["key"] not in told_machine]
    told_now = {**dict.fromkeys(keys, now), **told_machine}
    snap = board.snapshot()
    gh = (snap.get("panels") or {}).get("github") or {}
    if not gh.get("present") or not gh.get("ok"):
        status = {
            "checked_at": now,
            "error": gh.get("error") or "pull requests not readable",
            "machine": live,
        }
        board.coordinator_status = status
        return status
    repo = board.cfg.github
    pulls = snap.get("pulls") or []
    trunk = repo.trunk if repo else "main"
    patterns = repo.trunk_patterns if repo else ()
    lines = digest(pulls, trunk, now, patterns, board.stopped_on_error)
    engine = engine if engine is not None else backends.current()
    told = memory.get("told") or {}
    moved = changes(told, lines)
    actionable = [m for m in moved if not passive(m)]
    name = sessions.fixed_name(sessions.COORD_KIND)
    state = "moving" if account_moves.is_moving(name) else trunkred.observe_lead(engine, name)
    merge = merging(cfg)
    # A pull request can enter the merge queue with its line unchanged, so while the
    # session may merge one, only a heartbeat notices.
    mergeable = merge and any(line.endswith(MERGE_READY) for line in lines.values())
    heartbeat = heartbeat_seconds(cfg, memory, mergeable)
    action = step(state, memory, now, cfg.every_minutes * 60, heartbeat, bool(actionable or fresh))
    # A pass that tells nothing new is a heartbeat, and the next one waits a day.
    quiet = not (actionable or fresh)
    passed = {"told": lines, "passed_at": now, "machine_told": told_now, "quiet": quiet}
    checkout = todos.main_checkout(board.cfg.repo_root)
    if action == "spawn":
        spawns = [
            t for t in memory.get("spawns") or [] if now - t < trunkred.RESPAWN_WINDOW_SECONDS
        ]
        # A dead session resumes its conversation unless a pass would replace it too.
        full = context_full(cfg, now, memory)
        # Counted before it is attempted, as the lead's is, so a start that
        # hangs or fails still pushes the next one back.
        memory["spawns"] = [*spawns, now]
        store(memory)
        try:
            # Built before the pass is recorded, so a failure keeps `floor` and the untold changes.
            message = launch_message(
                lines, checkout, fresh if full else [p["text"] for p in problems], merge
            )
            memory.update(passed)
            if full:
                memory["floor"] = None
            store(memory)
            start(
                board.cfg.repo_root,
                message,
                fresh=full,
                model=cfg.model,
                engine=engine,
            )
            remember_pass(memory, now, "start")
            memory.pop("error", None)
            state = "working"
            where = " in a fresh conversation" if full else ""
            print(f"board: started the coordinator{where}", flush=True)
        except common.ActionError as exc:
            memory["error"] = str(exc)
    elif action == "pass" and context_full(cfg, now, memory):
        # Not counted as a spawn: nothing died, so no backoff is owed.
        try:
            # Built before the record changes, so a failure leaves the changes for the next tick.
            message = launch_message(lines, checkout, fresh, merge)
            memory.update(passed, floor=None)
            store(memory)
            start(
                board.cfg.repo_root,
                message,
                fresh=True,
                model=cfg.model,
                engine=engine,
            )
            remember_pass(memory, now, "start", [*actionable, *fresh])
            memory.pop("error", None)
            state = "working"
            print("board: started the coordinator in a fresh conversation", flush=True)
        except common.ActionError as exc:
            memory["error"] = str(exc)
    elif action == "pass":
        with contextlib.suppress(sessions.SessionError), _send_lock:
            if engine.send_prompt(name, pass_message(moved, len(lines), fresh, merge)):
                memory.update(passed)
                memory.pop("error", None)
                woke = [*actionable, *fresh]
                remember_pass(memory, now, "pass" if woke else "heartbeat", woke)
    store(memory)
    status = {
        "checked_at": now,
        "state": state,
        "step": action,
        "in_scope": len(lines),
        "left_alone": left_alone(pulls, trunk, now, patterns),
        # Only while the session may merge: otherwise the operator merges, and reads the queue.
        "held": held_back(pulls, lines) if merge else [],
        "pending": len(actionable),
        "passed_at": memory.get("passed_at"),
        "heartbeat_at": last_pass_at(memory) + heartbeat_seconds(cfg, memory, mergeable),
        "next_spawn_at": trunkred.next_spawn_at(memory.get("spawns") or [], now),
        "error": memory.get("error"),
        "machine": live,
    }
    board.coordinator_status = status
    return status
