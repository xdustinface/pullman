"""Where each pull request stands on the way to a merge.

The board holds a review session per pull request and can start a gate run.
This module is the memory between those events: which pull requests are being
reviewed right now, what the finished reviews concluded, and how the gate run
the operator chose to start is going. The merge queue draws its colours from
this — orange while something is running, red when a review said address
first, green when the review said ready, and both ticks once the gate has
passed too.

Two sources, deliberately different in kind:

* **Review verdicts are read from the review session's own screen.** `/check`
  always leads its summary with a line-anchored `READY TO MERGE` or
  `ADDRESS FIRST: …` and always prints a `**Verification:**` line under it, so
  the pane is parseable without teaching the review command anything about
  this board. The parse requires both markers and takes the last match, so the
  command restating its own mandate mid-review does not read as a verdict.
* **Gate runs are records this module writes itself**, because the board is
  what starts them: a pid, a log, and an exit file, the same shape as the app
  runner's status.

Everything is keyed to the pull request's head commit. A verdict for a commit
that is no longer the head is reported stale rather than silently reused —
new commits mean the thing that was judged no longer exists.
"""

from __future__ import annotations

import contextlib
import json
import os
import re
import shutil
import subprocess
import time
from pathlib import Path


def _durable_dir() -> Path:
    """Where the board keeps what it must not lose across a reboot.

    This holds each session's Claude conversation id, the review verdicts and
    the gate logs. The conversation *transcripts* live under ~/.claude and
    survive anything, but the id is the only thing linking a pull request to
    its transcript — lose the id and reopening the pull request starts an empty
    conversation while the real one is orphaned on disk. That is not temporary
    data, so it does not live in a temporary directory the OS is free to clear.

    Anchored on the main checkout, like the todo list, because the board is
    usually run from a worktree and a worktree is deleted when its branch
    merges.
    """
    override = os.environ.get("PATCHLY_BOARD_WORKFLOW_DIR")
    if override:
        return Path(override)
    root = Path(__file__).resolve().parent.parent.parent
    try:
        common = subprocess.run(  # noqa: S603 - fixed argv
            ["git", "-C", str(root), "rev-parse", "--git-common-dir"],
            capture_output=True,
            text=True,
            timeout=10,
        )
        if common.returncode == 0 and common.stdout.strip():
            resolved = (root / common.stdout.strip()).resolve()
            if resolved.name == ".git":
                root = resolved.parent
    except (OSError, subprocess.SubprocessError):
        pass
    target = root / ".board-state"
    # One-time carry across from the old temporary location, so an upgrade does
    # not read as every session having lost its conversation.
    legacy = Path(os.environ.get("TMPDIR", "/tmp")) / "patchly-board-workflow"
    if not target.exists() and legacy.is_dir():
        with contextlib.suppress(OSError):
            shutil.copytree(legacy, target)
    return target


WORKFLOW_DIR = _durable_dir()

# The verdict line as /check prints it, allowing the CLI's own decoration
# (bullets, indentation, bold markers) before it on the line.
READY_RE = re.compile(r"^[^A-Za-z0-9]*READY TO MERGE\b", re.MULTILINE)
ADDRESS_RE = re.compile(r"^[^A-Za-z0-9]*ADDRESS FIRST\b", re.MULTILINE)
# Printed directly under every verdict, which is what separates a real printed
# review from the command talking about verdicts while it works.
VERIFICATION_RE = re.compile(r"\*?\*?Verification:", re.IGNORECASE)


def parse_verdict(text: str) -> str | None:
    """The review's verdict from its screen, or None while there is not one.

    The last match wins: the summary leads with the verdict, but the review
    also discusses the words on the way there, and anything the operator
    scrolled past stays in the pane.
    """
    if not text or not VERIFICATION_RE.search(text):
        return None
    last = None
    for match in READY_RE.finditer(text):
        if last is None or match.start() > last[0]:
            last = (match.start(), "ready")
    for match in ADDRESS_RE.finditer(text):
        if last is None or match.start() > last[0]:
            last = (match.start(), "address")
    return last[1] if last else None


def _record_path(pr: str) -> Path:
    return WORKFLOW_DIR / f"pr-{pr}.json"


def _review_text_path(pr: str) -> Path:
    return WORKFLOW_DIR / f"review-{pr}.txt"


def _load(pr: str) -> dict:
    try:
        return json.loads(_record_path(pr).read_text("utf-8"))
    except (OSError, ValueError):
        return {}


def _store(pr: str, record: dict) -> None:
    with contextlib.suppress(OSError):
        WORKFLOW_DIR.mkdir(parents=True, exist_ok=True)
        tmp = _record_path(pr).with_suffix(".tmp")
        tmp.write_text(json.dumps(record), "utf-8")
        tmp.replace(_record_path(pr))


def record_review(pr: str, verdict: str, sha: str, text: str | None = None) -> None:
    record = _load(pr)
    record["review"] = {"verdict": verdict, "sha": sha, "at": time.time()}
    _store(pr, record)
    # The verdict without the findings is half an answer: "address first" is
    # only actionable while the list of what to address can still be read, and
    # the session that printed it is reclaimed when it goes idle. So the
    # review's own screen is kept beside the verdict.
    if text is not None:
        with contextlib.suppress(OSError):
            _review_text_path(pr).write_text(text, "utf-8")


def review_text(pr: str) -> str:
    """The saved output of the review that produced the verdict, or empty."""
    if not str(pr).isdigit():
        return ""
    try:
        return _review_text_path(str(pr)).read_text("utf-8")
    except OSError:
        return ""


def clear_review(pr: str) -> None:
    """A fresh review supersedes the recorded verdict the moment it starts."""
    record = _load(pr)
    record.pop("review", None)
    _store(pr, record)
    with contextlib.suppress(OSError):
        _review_text_path(pr).unlink()


def claude_id(pr: str, kind: str) -> str | None:
    """The conversation id this PR's session of that kind speaks under."""
    return (_load(pr).get("claude") or {}).get(kind)


def set_claude_id(pr: str, kind: str, cid: str) -> None:
    """Remember the conversation id, so an evicted session can be resumed.

    The tmux session and its Claude process are what the keep-warm bound
    reclaims; the conversation itself lives on disk under the id. Holding the
    id here is what turns eviction from losing a conversation into closing a
    window on it.
    """
    record = _load(pr)
    record.setdefault("claude", {})[kind] = cid
    _store(pr, record)


def record_gate(pr: str, pid: int, sha: str, log: str, exit_file: str) -> None:
    record = _load(pr)
    record["gate"] = {
        "pid": pid,
        "sha": sha,
        "log": log,
        "exit_file": exit_file,
        "at": time.time(),
    }
    _store(pr, record)


def _pid_alive(pid: int) -> bool:
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except (OSError, PermissionError):
        return True
    return True


def _gate_state(gate: dict) -> str:
    """running, passed or failed — from the exit file, then the pid.

    The exit file is written by the wrapper as its last act, so it is the
    authority; a missing exit file with a dead pid means the run was killed,
    which is a failure and not something to wait on.
    """
    exit_file = gate.get("exit_file") or ""
    try:
        code = Path(exit_file).read_text("utf-8").strip()
        return "passed" if code == "0" else "failed"
    except (OSError, ValueError):
        pass
    return "running" if _pid_alive(int(gate.get("pid") or 0)) else "failed"


def snapshot(
    pulls: list[dict],
    live_reviews: dict[str, str],
    converge_sessions: dict[str, str] | None = None,
    idle_reviews: set[str] | None = None,
) -> dict:
    """Workflow state per pull request number, for the page.

    `pulls` carries each PR's number and head sha; `live_reviews` maps a PR
    number to its review pane's current text, for the ones with a review
    session running; `converge_sessions` maps a PR number to `running` or
    `ended` for the ones with a converge session, which is the liveness signal
    that needs no artifact. A PR with nothing going on is simply absent, so the
    page never has to filter out empty entries.
    """
    converge_sessions = converge_sessions or {}
    idle_reviews = idle_reviews or set()
    out: dict[str, dict] = {}
    for pull in pulls:
        pr = str(pull.get("number") or "")
        head = str(pull.get("head_sha") or "")
        if not pr:
            continue
        record = _load(pr)
        entry: dict = {}

        pane = live_reviews.get(pr)
        review = record.get("review") or {}
        if pane is not None:
            verdict = parse_verdict(pane)
            if verdict:
                if review.get("verdict") != verdict or review.get("sha") != head:
                    record_review(pr, verdict, head, text=pane)
                entry["review"] = verdict
                entry["review_sha"] = head
            else:
                # No verdict on screen: either it is still working, or it is a
                # session sitting at its prompt that will never produce one.
                entry["review"] = "idle" if pr in idle_reviews else "running"
        elif review:
            entry["review"] = review.get("verdict")
            entry["review_sha"] = review.get("sha")
            if review.get("sha") and head and review["sha"] != head:
                # Judged a commit that is no longer the head: say so rather
                # than colouring the queue with a verdict about the past.
                entry["review_stale"] = True

        gate = record.get("gate") or {}
        if gate:
            entry["gate"] = _gate_state(gate)
            entry["gate_sha"] = gate.get("sha")
            entry["gate_log"] = gate.get("log")
            if gate.get("sha") and head and gate["sha"] != head:
                entry["gate_stale"] = True

        session_state = converge_sessions.get(pr)
        if session_state:
            entry["converge_session"] = session_state

        run = pull.get("pr_run") or {}
        if run:
            entry["converge"] = {
                key: run.get(key)
                for key in (
                    "stage",
                    "phase",
                    "cycle",
                    "budget",
                    "stop",
                    "verdict",
                    "running",
                    "dead",
                    "stale",
                    "stale_reason",
                    "areas",
                    "area_total",
                    "skipped_areas",
                    "scope",
                    "classified",
                )
            }
            # A settled, still-fresh converge verdict is a second review-verdict
            # source. The board's own review sessions keep precedence; converge
            # fills in when there is no review verdict, or only a stale one —
            # which is also the common case after converge fixed anything, since
            # its commits move the head out from under the old review.
            verdict = run.get("verdict")
            if (
                run.get("stop")
                and not run.get("stale")
                and verdict in ("READY", "ADDRESS_FIRST")
                and (not entry.get("review") or entry.get("review_stale"))
            ):
                entry["review"] = "ready" if verdict == "READY" else "address"
                entry["review_sha"] = head
                entry.pop("review_stale", None)

        if entry:
            out[pr] = entry
    return out
