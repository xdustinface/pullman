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
import time
from pathlib import Path

# Where the board keeps what it must not lose across a reboot: each session's
# Claude conversation id, the review verdicts and the gate logs. The
# conversation *transcripts* live under ~/.claude and survive anything, but the
# id is the only thing linking a pull request to its transcript — lose the id
# and reopening the pull request starts an empty conversation while the real
# one is orphaned on disk.
#
# Set once by `state.adopt` at startup, and `None` until then so a record
# written before the board has been told where its state lives fails loudly
# rather than landing somewhere nobody will look for it.
WORKFLOW_DIR: Path | None = None


def directory() -> Path:
    if WORKFLOW_DIR is None:
        raise RuntimeError(
            "the board's state directory was never set; state.adopt() runs at startup"
        )
    return WORKFLOW_DIR


# The verdict line as /check prints it, allowing the CLI's own decoration
# (bullets, indentation, bold markers) before it on the line, and the optional
# `Verdict:` label it now prints in front of the words themselves.
#
# That label is why #3064 sat at "review session open, not running" over a
# review that had said READY TO MERGE: the pane held `  Verdict: READY TO
# MERGE`, and a prefix class of `[^A-Za-z0-9]*` cannot cross the letters in
# `Verdict`, so the match failed and no verdict was ever recorded. Decoration
# and a label are different things and the pattern only allowed for the first.
#
# The verdict words stay case-sensitive on purpose. Only the label is allowed to
# vary, because lowercasing the verdict itself would let a sentence discussing
# the review ("...so this is ready to merge") count as one.
_VERDICT_LABEL = r"(?:[Vv]erdict\s*:\s*)?"
READY_RE = re.compile(rf"^[^A-Za-z0-9]*{_VERDICT_LABEL}READY TO MERGE\b", re.MULTILINE)
ADDRESS_RE = re.compile(rf"^[^A-Za-z0-9]*{_VERDICT_LABEL}ADDRESS FIRST\b", re.MULTILINE)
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
    return directory() / f"pr-{pr}.json"


def _review_text_path(pr: str) -> Path:
    return directory() / f"review-{pr}.txt"


def _load(pr: str) -> dict:
    try:
        return json.loads(_record_path(pr).read_text("utf-8"))
    except (OSError, ValueError):
        return {}


def _store(pr: str, record: dict) -> None:
    with contextlib.suppress(OSError):
        directory().mkdir(parents=True, exist_ok=True)
        tmp = _record_path(pr).with_suffix(".tmp")
        tmp.write_text(json.dumps(record), "utf-8")
        tmp.replace(_record_path(pr))


# How many dismissed pull requests the board offers to put back. Bounded like
# the todo trash, and for the same reason: a permanent list of removals would
# compete with the live work for the reader's attention.
DISMISSED_MAX = 50
# How many replaced conversations one session kind keeps a pointer to. A way
# back to the last few, not an archive — the transcripts are Claude's own and
# survive regardless, so what is bounded here is only how far back the board
# offers to look.
SUPERSEDED_MAX = 5


def _dismissed_path() -> Path:
    return directory() / "dismissed.json"


def _dismissed() -> list[dict]:
    try:
        held = json.loads(_dismissed_path().read_text("utf-8"))
    except (OSError, ValueError):
        return []
    return [e for e in held if isinstance(e, dict) and str(e.get("pr", "")).isdigit()]


def remember_dismissed(pr: str, title: str, kinds: list[str], branch: str | None = None) -> None:
    """Record a dismissal so the card can be put back later.

    A merged pull request's card exists only while a board session for it is
    alive, so dismissing it destroys the thing the card was drawn from and there
    is no hidden record to unhide. What survives is each session's conversation,
    filed under the id this module already keeps, so the kinds are what has to be
    remembered: restoring reopens them, and the conversations come back with
    them. Storing the title too, because a put-back list that can only say
    "#4467" is asking the reader to remember what that was.

    The branch is remembered for the one kind that cannot be reopened without
    it. `converge` and `rebase` need the branch's worktree and will not create
    one, and the worktree can only be found by branch — but a dismissed pull
    request is merged or closed, so it has already left the open list the board
    resolves worktrees from. Recording it here is what lets the restore find the
    tree without asking GitHub again.
    """
    held = [e for e in _dismissed() if str(e.get("pr")) != str(pr)]
    held.insert(
        0,
        {
            "pr": str(pr),
            "title": title,
            "kinds": list(kinds),
            "branch": branch or None,
            "removed_at": time.time(),
        },
    )
    with contextlib.suppress(OSError):
        directory().mkdir(parents=True, exist_ok=True)
        tmp = _dismissed_path().with_suffix(".tmp")
        tmp.write_text(json.dumps(held[:DISMISSED_MAX]), "utf-8")
        tmp.replace(_dismissed_path())


def recently_dismissed() -> list[dict]:
    """The dismissed pull requests the board can still put back, newest first."""
    return _dismissed()


def forget_dismissed(pr: str) -> None:
    """Drop a dismissal, once it has been put back or is not worth offering."""
    held = [e for e in _dismissed() if str(e.get("pr")) != str(pr)]
    with contextlib.suppress(OSError):
        directory().mkdir(parents=True, exist_ok=True)
        tmp = _dismissed_path().with_suffix(".tmp")
        tmp.write_text(json.dumps(held), "utf-8")
        tmp.replace(_dismissed_path())


def pinned(pr: str) -> bool:
    """Whether this pull request is held at the top of its column."""
    return bool(_load(pr).get("pinned"))


def set_pinned(pr: str, value: bool) -> None:
    """Hold a pull request at the top of its column, or let it fall back.

    Kept in the per-PR record this module already writes rather than in a list
    of its own: the pin belongs to the pull request, and a separate store would
    be a second thing to keep in step with the same lifecycle.
    """
    record = _load(pr)
    if value:
        record["pinned"] = True
    else:
        record.pop("pinned", None)
    _store(pr, record)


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

    The id being replaced is kept rather than dropped. A fresh review or
    converge mints a new id and lands here, and the conversation it displaces is
    still on disk — but nothing pointed at it any more, so to the operator it
    was simply gone, and the only way back was reading the id out of a transcript
    store by hand. Bounded, because this is a way back to the last few and not
    an archive: the transcripts themselves are Claude's and outlive it either
    way.

    Bringing a replaced one back is the same write the other way round: the one
    brought back leaves the list, so it is never offered as its own way back,
    and the one it displaces joins it. When each was replaced is kept beside the
    list, since an id alone gives the reader nothing to choose by.
    """
    record = _load(pr)
    held = record.setdefault("claude", {})
    previous = held.get(kind)
    if previous and previous != cid:
        replaced = record.setdefault("superseded", {})
        kept = [c for c in [previous, *(replaced.get(kind) or [])] if c != cid]
        replaced[kind] = kept[:SUPERSEDED_MAX]
        listed = {c for ids in replaced.values() for c in ids or []}
        at = {c: t for c, t in (record.get("superseded_at") or {}).items() if c in listed}
        at[previous] = time.time()
        record["superseded_at"] = at
    held[kind] = cid
    _store(pr, record)


def superseded_ids(pr: str, kind: str) -> list[str]:
    """The conversations this PR's session of that kind has replaced, newest first."""
    held = (_load(pr).get("superseded") or {}).get(kind) or []
    return [str(cid) for cid in held if cid]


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
    # A child of this board that has exited but never been waited on is still
    # in the process table and still answers the probe below. Waiting on it
    # here is what makes the answer honest. A pid that is not this board's
    # child — a gate an earlier board started — is left to the probe.
    if pid > 0:
        with contextlib.suppress(OSError):
            if os.waitpid(pid, os.WNOHANG)[0] == pid:
                return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except (OSError, PermissionError):
        return True
    return True


# `just gate` leaves with this when the only non-zero halves never got a device.
# Mirrors GATE_BLOCKED_EXIT in scripts/lib/gate-tree.sh.
GATE_BLOCKED_EXIT = "70"

# And with this when the only non-zero halves stood down because a newer
# revision arrived for the same work. Mirrors GATE_SUPERSEDED_EXIT in
# scripts/lib/gate-supersede.sh.
GATE_SUPERSEDED_EXIT = "71"


def _gate_state(gate: dict) -> str:
    """running, passed, blocked, superseded or failed — from the exit file, then the pid.

    The exit file is written by the wrapper as its last act, so it is the
    authority; a missing exit file with a dead pid means the run was killed,
    which is a failure and not something to wait on.

    A blocked run is its own state, not a red: nothing was compiled or tested,
    so it is neither a pass nor a verdict on the branch. Collapsing it into
    `failed` would have the queue contradict the recipe's own summary. A
    superseded one is the same shape, for the revision that overtook it.
    """
    exit_file = gate.get("exit_file") or ""
    try:
        code = Path(exit_file).read_text("utf-8").strip()
        if code == "0":
            return "passed"
        if code == GATE_BLOCKED_EXIT:
            return "blocked"
        if code == GATE_SUPERSEDED_EXIT:
            return "superseded"
        return "failed"
    except (OSError, ValueError):
        pass
    return "running" if _pid_alive(int(gate.get("pid") or 0)) else "failed"


def snapshot(
    pulls: list[dict],
    live_reviews: dict[str, str],
    converge_sessions: dict[str, str] | None = None,
    idle_reviews: set[str] | None = None,
    work_sessions: dict[str, str] | None = None,
    attention_since: dict[str, float] | None = None,
) -> dict:
    """Workflow state per pull request number, for the page.

    `pulls` carries each PR's number and head sha; `live_reviews` maps a PR
    number to its review pane's current text, for the ones with a review
    session running; `converge_sessions` maps a PR number to `running`, `idle`,
    `stalled` or `ended` for the ones with a converge session, which is the liveness signal
    that needs no artifact. A PR with nothing going on is simply absent, so the
    page never has to filter out empty entries.

    `work_sessions` is the same signal for the `/pr` run that opened the pull
    request, which is keyed by a todo id rather than by a number and so had no
    way to reach a card at all — the caller resolves that, and what arrives
    here is already keyed by pull request like everything else.
    """
    converge_sessions = converge_sessions or {}
    idle_reviews = idle_reviews or set()
    work_sessions = work_sessions or {}
    attention_since = attention_since or {}
    out: dict[str, dict] = {}
    for pull in pulls:
        pr = str(pull.get("number") or "")
        head = str(pull.get("head_sha") or "")
        if not pr:
            continue
        record = _load(pr)
        entry: dict = {}

        # Carried on the entry rather than gathered by a second pass over the
        # records: this loop has the record open already, and the pin was
        # reaching the page through no path at all — the button wrote it and
        # nothing ever read it back, so the card could not draw itself pinned,
        # the column could not order by it, and the toggle recomputed "want" from
        # an always-empty set and so only ever re-pinned.
        #
        # It is also why a pinned pull request is the one thing that keeps an
        # otherwise idle entry alive below: absent from the snapshot, it would be
        # absent from the pin list built off it, which is the same silence again.
        if record.get("pinned"):
            entry["pinned"] = True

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

        # The conversations a fresh review or converge has replaced, by kind, so
        # the view can offer a way back to one. The ids themselves rather than a
        # count, because a row with no id has nothing to reopen — five per kind
        # at most, and only for a pull request that has actually replaced one,
        # so it costs less than the round trip it saves. Written only where
        # there are any, following every other key here: an entry is absent for
        # a pull request with nothing going on, and a key carrying an empty map
        # would make every quiet one look like it had something.
        replaced = {
            kind: [str(cid) for cid in ids if cid]
            for kind, ids in (record.get("superseded") or {}).items()
            if isinstance(ids, list) and any(ids)
        }
        if replaced:
            entry["superseded"] = replaced
            at = record.get("superseded_at") or {}
            entry["superseded_at"] = {
                cid: at[cid] for ids in replaced.values() for cid in ids if cid in at
            }

        session_state = converge_sessions.get(pr)
        if session_state:
            entry["converge_session"] = session_state

        work_state = work_sessions.get(pr)
        if work_state:
            entry["work_session"] = work_state

        # When this pull request started waiting on a person, absent while it is
        # not. Sent as the moment rather than a duration so the page renders a
        # live age from it, and so the payload is identical between polls while
        # nothing changes — which is what lets the page skip a redraw.
        stalled = attention_since.get(pr)
        if stalled:
            entry["attention"] = stalled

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
                    # When the run last said anything. Carried because the
                    # artifact is stamped at phase boundaries and nowhere in
                    # between, so "implementing" is a claim about the moment it
                    # was written and not about now. Dropping it left a phase
                    # from an hour ago rendering identically to one from five
                    # seconds ago, which is most of what "the card does not
                    # match the session" looks like from the outside.
                    "at",
                    "dev_red_claims",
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
