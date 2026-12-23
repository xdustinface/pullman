"""Where each pull request stands on the way to a merge: review verdicts and gate runs.

Review verdicts are parsed from the review session's screen. Gate runs are records this module
writes when the board starts one. Both are keyed to the head commit, and go stale when it moves.
"""

from __future__ import annotations

import contextlib
import os
import re
import threading
import time
from pathlib import Path

from . import agents
from .providers import UnreadableState, read_state, write_json

# Holds conversation ids, review verdicts and gate logs across reboots. A lost conversation id
# orphans that pull request's transcript. Set by `state.adopt` at startup, and `None` until then
# so an early write fails loudly instead of landing in the wrong place.
WORKFLOW_DIR: Path | None = None


def directory() -> Path:
    if WORKFLOW_DIR is None:
        raise RuntimeError(
            "the board's state directory was never set; state.adopt() runs at startup"
        )
    return WORKFLOW_DIR


# The verdict line as the review command prints it, after optional decoration (bullets, indent,
# bold) and an optional `Verdict:` label, which may carry its own bold. The verdict words stay
# case-sensitive, so prose saying "ready to merge" never counts as one.
_VERDICT_LABEL = r"(?:[Vv]erdict[*_]*\s*:[*_\s]*)?"
READY_RE = re.compile(rf"^[^A-Za-z0-9]*{_VERDICT_LABEL}READY TO MERGE\b", re.MULTILINE)
ADDRESS_RE = re.compile(rf"^[^A-Za-z0-9]*{_VERDICT_LABEL}ADDRESS FIRST\b", re.MULTILINE)
# Printed under every real verdict, unlike the command discussing verdicts while it works.
VERIFICATION_RE = re.compile(r"\*?\*?Verification:", re.IGNORECASE)


def parse_verdict(text: str) -> str | None:
    """Returns `ready` or `address` from the review's screen, or None while there is none.

    The last match wins, since the review may mention the verdict words before its summary.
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
    """Returns this pull request's record, or raises `UnreadableState`."""
    return read_state(_record_path(pr), dict)


def _store(pr: str, record: dict) -> None:
    with contextlib.suppress(OSError):
        directory().mkdir(parents=True, exist_ok=True)
        write_json(_record_path(pr), record)


# How many dismissed pull requests the board offers to put back.
DISMISSED_MAX = 50
# The server answers requests on threads, and a page can send several removals at once, so each
# read, change and write of a record runs alone or one change overwrites another.
_dismissed_lock = threading.Lock()
# How many replaced conversation ids one session kind keeps. The transcripts outlive this.
SUPERSEDED_MAX = 5


def _dismissed_path() -> Path:
    return directory() / "dismissed.json"


def _dismissed() -> list[dict]:
    """Returns the dismissed pull requests, newest first, or raises `UnreadableState`."""
    held = read_state(_dismissed_path(), list)
    return [e for e in held if isinstance(e, dict) and str(e.get("pr", "")).isdigit()]


def remember_dismissed(pr: str, title: str, kinds: list[str], branch: str | None = None) -> None:
    """Records a dismissal so the card can be put back later.

    Dismissing destroys the sessions the card was drawn from, so the session kinds are kept for
    a restore to reopen. The branch is kept because `converge` and `rebase` need its worktree,
    and a closed pull request is no longer in the open list worktrees are resolved from.
    """
    with _dismissed_lock:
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
            write_json(_dismissed_path(), held[:DISMISSED_MAX])


def recently_dismissed() -> list[dict]:
    """The dismissed pull requests the board can still put back, newest first."""
    return _dismissed()


def forget_dismissed(pr: str) -> None:
    """Drop a dismissal, once it has been put back or is not worth offering."""
    with _dismissed_lock:
        held = [e for e in _dismissed() if str(e.get("pr")) != str(pr)]
        with contextlib.suppress(OSError):
            directory().mkdir(parents=True, exist_ok=True)
            write_json(_dismissed_path(), held)


# How far back merged cards reach on a board that has never kept any.
MERGED_SEED_SECONDS = 86400.0
# How many removed merged cards are remembered. Only the newest merges are listed, so an older
# removal no longer hides anything.
MERGED_REMOVED_MAX = 500
_merged_lock = threading.Lock()


def _merged_path() -> Path:
    return directory() / "merged-cards.json"


def merged_cards() -> tuple[float, list[str]]:
    """Returns since when merged pull requests get a card, and the removed ones, newest first.

    The first read sets the start a day back and stores it, so the cards stay put across
    restarts. Raises `UnreadableState`.
    """
    held = read_state(_merged_path(), dict)
    since = held.get("since")
    if not isinstance(since, int | float):
        since = time.time() - MERGED_SEED_SECONDS
        _store_merged({"since": since, "removed": []})
    removed = held.get("removed")
    if not isinstance(removed, list):
        removed = []
    return float(since), [str(n) for n in removed if str(n).isdigit()]


def set_merged_removed(pr: str, removed: bool) -> None:
    """Hides a merged pull request's card, or shows it again. Raises `UnreadableState`."""
    with _merged_lock:
        since, held = merged_cards()
        kept = [n for n in held if n != str(pr)]
        if removed:
            kept.insert(0, str(pr))
        _store_merged({"since": since, "removed": kept[:MERGED_REMOVED_MAX]})


def _store_merged(value: dict) -> None:
    with contextlib.suppress(OSError):
        directory().mkdir(parents=True, exist_ok=True)
        write_json(_merged_path(), value)


def pinned(pr: str) -> bool:
    """Whether this pull request is held at the top of its column. An unreadable record is not."""
    try:
        return bool(_load(pr).get("pinned"))
    except UnreadableState:
        return False


def set_pinned(pr: str, value: bool) -> None:
    """Holds a pull request at the top of its column, or lets it fall back."""
    record = _load(pr)
    if value:
        record["pinned"] = True
    else:
        record.pop("pinned", None)
    _store(pr, record)


def handed(pr: str) -> bool | None:
    """Whether the operator handed this pull request to the coordinator or took it back.

    None when they chose neither. An unreadable record counts as taken back, so the
    coordinator never works on one the operator may have kept.
    """
    try:
        choice = _load(pr).get("handed")
    except UnreadableState:
        return False
    return choice if isinstance(choice, bool) else None


def set_handed(pr: str, value: bool | None) -> None:
    """Hands a pull request to the coordinator, takes it back, or with None drops the choice."""
    record = _load(pr)
    if value is None:
        record.pop("handed", None)
    else:
        record["handed"] = value
    _store(pr, record)


def reasked(pr: str) -> float | None:
    """Returns the stamp of the converge stop whose question the board last asked again."""
    return _load(pr).get("reasked")


def set_reasked(pr: str, stamp: float | None) -> None:
    """Records that the converge stop stamped `stamp` had its question asked again.

    None forgets the stop recorded last.
    """
    record = _load(pr)
    record["reasked"] = stamp
    _store(pr, record)


def record_review(pr: str, verdict: str, sha: str, text: str | None = None) -> None:
    record = _load(pr)
    record["review"] = {"verdict": verdict, "sha": sha, "at": time.time()}
    _store(pr, record)
    # Keeps the findings readable after the idle review session is reclaimed.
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
    """Drops the recorded verdict and its saved output, as a fresh review starts."""
    record = _load(pr)
    record.pop("review", None)
    _store(pr, record)
    with contextlib.suppress(OSError):
        _review_text_path(pr).unlink()


def forget_question(key: str, kind: str) -> None:
    """Forget the provider id of a deleted question. Other records can share the old Ask key."""
    record = _load(key)
    for cid in (record.get("superseded") or {}).get(kind) or []:
        (record.get("superseded_at") or {}).pop(cid, None)
    for field in ("claude", "superseded", "codex_launch"):
        if field in record:
            record[field].pop(kind, None)
    if any(record.values()):
        write_json(_record_path(key), record)
    else:
        _record_path(key).unlink(missing_ok=True)


def claude_id(pr: str, kind: str) -> str | None:
    """The conversation id this PR's session of that kind speaks under."""
    return (_load(pr).get("claude") or {}).get(kind)


def set_claude_id(pr: str, kind: str, cid: str) -> None:
    """Records the conversation id, so an evicted session can be resumed.

    The id it replaces moves to the front of `superseded`, with when it was replaced, and `cid`
    leaves that list, so restoring an old id swaps the two.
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
    # The launch that waited for an id has one now, or was replaced by this one.
    (record.get("codex_launch") or {}).pop(kind, None)
    _store(pr, record)


def codex_launch(pr: str, kind: str) -> dict | None:
    """The Codex launch still waiting to learn its conversation id: `at`, `cwd` and `probe`."""
    held = (_load(pr).get("codex_launch") or {}).get(kind)
    return held if isinstance(held, dict) else None


def set_codex_launch(pr: str, kind: str, at: float, cwd: Path, probe: str) -> None:
    """Records a Codex launch, so its conversation id can be found once Codex writes it."""
    record = _load(pr)
    record.setdefault("codex_launch", {})[kind] = {"at": at, "cwd": str(cwd), "probe": probe}
    _store(pr, record)


def clear_codex_launch(pr: str, kind: str) -> None:
    """Forgets a waiting Codex launch, because another launch replaced it."""
    record = _load(pr)
    if kind in (record.get("codex_launch") or {}):
        del record["codex_launch"][kind]
        _store(pr, record)


def _records():
    """Yields every PR's id and record. An unreadable record is skipped."""
    try:
        paths = list(directory().glob("pr-*.json"))
    except OSError:
        return
    for path in paths:
        pr = path.stem[len("pr-") :]
        try:
            yield pr, _load(pr)
        except UnreadableState:
            continue


def _codex_roles_path() -> Path:
    return directory() / "codex-roles.txt"


def record_codex_role(cid: str) -> None:
    """Records the conversation of a Converge role for good, so `codex_ids` returns it.

    An id of another agent is left out. Roles start in parallel, so each id is appended rather
    than written into a shared record.
    """
    if not agents.codex_id(cid):
        return
    directory().mkdir(parents=True, exist_ok=True)
    with _codex_roles_path().open("a", encoding="utf-8") as held:
        held.write(f"{cid}\n")


def codex_ids() -> set[str]:
    """Every Codex conversation of a Converge role or in the records, current or replaced.

    A Codex launch learns its id by looking, so it must never take one of these.
    """
    held: set[str] = set()
    for _, record in _records():
        ids = list((record.get("claude") or {}).values())
        ids += [c for kept in (record.get("superseded") or {}).values() for c in kept or []]
        held.update(c for c in ids if isinstance(c, str) and agents.codex_id(c))
    with contextlib.suppress(OSError):
        held.update(_codex_roles_path().read_text("utf-8", "replace").split())
    return held


def codex_probes(pr: str, kind: str) -> list[str]:
    """The first-prompt openings of every other Codex launch still waiting for its id.

    A conversation holding one of these belongs to that launch, so this one must not take it.
    """
    probes = []
    for other, record in _records():
        for held_kind, launch in (record.get("codex_launch") or {}).items():
            probe = launch.get("probe") if isinstance(launch, dict) else None
            if probe and isinstance(probe, str) and (other, held_kind) != (str(pr), kind):
                probes.append(probe)
    return probes


def superseded_ids(pr: str, kind: str) -> list[str]:
    """The conversations this PR's session of that kind has replaced, newest first."""
    held = (_load(pr).get("superseded") or {}).get(kind) or []
    return [str(cid) for cid in held if cid]


def record_gate(
    pr: str,
    pid: int,
    sha: str,
    log: str,
    exit_file: str,
    blocked_exit: int | None = None,
    superseded_exit: int | None = None,
) -> None:
    """Records a started gate run, with the exit codes of the config it started under."""
    record = _load(pr)
    record["gate"] = {
        "pid": pid,
        "sha": sha,
        "log": log,
        "exit_file": exit_file,
        "at": time.time(),
        "blocked_exit": blocked_exit,
        "superseded_exit": superseded_exit,
    }
    _store(pr, record)


def _pid_alive(pid: int) -> bool:
    # Reaps an exited child first, since a zombie still answers `kill(pid, 0)`.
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


def _gate_state(gate: dict) -> str:
    """Returns the gate result, distinguishing a board pause from a failed command.

    The exit file is written last, so a dead pid without one means the run was killed.
    """
    exit_file = gate.get("exit_file") or ""
    try:
        code = Path(exit_file).read_text("utf-8").strip()
        if code == "stopped":
            return "stopped"
        if code == "stopping":
            # Written with the signal, while the command can still be cleaning up.
            return "running" if _pid_alive(int(gate.get("pid") or 0)) else "stopped"
        if code == "0":
            return "passed"
        if gate.get("blocked_exit") is not None and code == str(gate["blocked_exit"]):
            return "blocked"
        if gate.get("superseded_exit") is not None and code == str(gate["superseded_exit"]):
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
    choosing: dict[str, dict] | None = None,
    errors: dict[str, dict] | None = None,
    working: set[str] | None = None,
) -> dict:
    """Returns workflow state per pull request number, for the page.

    `live_reviews` maps a number to its running review pane's text. `converge_sessions` and
    `work_sessions` map a number to its session's state (`running`, `idle`, `stalled` or
    `ended`). `choosing` maps a number with a session waiting on a choice, such as a menu, to
    what `Drivers.asked` says of it and the `session` kind. `errors` maps a number with a
    session an API error stopped to what `error_retry` reports about it. `working` holds the
    numbers with a session of any kind at work.
    A pull request with nothing going on is absent.
    """
    converge_sessions = converge_sessions or {}
    idle_reviews = idle_reviews or set()
    work_sessions = work_sessions or {}
    attention_since = attention_since or {}
    choosing = choosing or {}
    working = working or set()
    out: dict[str, dict] = {}
    for pull in pulls:
        pr = str(pull.get("number") or "")
        head = str(pull.get("head_sha") or "")
        if not pr:
            continue
        try:
            record = _load(pr)
        except UnreadableState:
            # Left out: its state is unknown, and `record_review` would refuse to write it.
            continue
        entry: dict = {}

        # A pin alone keeps an entry, since the page builds its pin list from this snapshot.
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
                # An idle session at its prompt will never print a verdict.
                entry["review"] = "idle" if pr in idle_reviews else "running"
        elif review:
            entry["review"] = review.get("verdict")
            entry["review_sha"] = review.get("sha")
            if review.get("sha") and head and review["sha"] != head:
                entry["review_stale"] = True

        gate = record.get("gate") or {}
        if gate:
            entry["gate"] = _gate_state(gate)
            entry["gate_sha"] = gate.get("sha")
            entry["gate_log"] = gate.get("log")
            if gate.get("sha") and head and gate["sha"] != head:
                entry["gate_stale"] = True

        # Set only when non-empty, so a quiet pull request stays absent from the snapshot.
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

        for key, value in (
            ("converge_session", converge_sessions.get(pr)),
            ("work_session", work_sessions.get(pr)),
            ("working", pr in working),
        ):
            if value:
                entry[key] = value

        # A timestamp, not a duration, so the payload stays identical between polls and the
        # page can skip a redraw.
        stalled = attention_since.get(pr)
        if stalled:
            entry["attention"] = stalled
        if pr in choosing:
            entry["choosing"] = choosing[pr]
        if errors and pr in errors:
            entry["api_error"] = errors[pr]

        run = pull.get("pr_run") or {}
        if run:
            entry["converge"] = {
                key: run.get(key)
                for key in (
                    "stage",
                    "phase",
                    "cycle",
                    "budget",
                    "gate_kind",
                    "stop",
                    "verdict",
                    "running",
                    "dead",
                    "stale",
                    "stale_reason",
                    "moved",
                    "areas",
                    "area_total",
                    "skipped_areas",
                    "scope",
                    "classified",
                    # Stamped only at phase boundaries, so the page can show how old a phase is.
                    "at",
                    "trunk_red_claims",
                    # What a `needs-input` stop asks the reader, so the card can say it.
                    "questions",
                )
            }
            # A settled, fresh converge verdict fills in when the review has none or only a stale
            # one, which is common after converge commits fixes.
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
