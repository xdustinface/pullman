"""Reads the PR workflow's per-branch run artifact, `.pr-runs/<branch-slug>.json`.

The artifact is advisory, never an attestation, and a settled run whose tree has
moved reads as stale. Without a `stop`, a live `owner_pid` means the run is in
flight and a dead one means it died.
"""

from __future__ import annotations

import datetime as dt
import json
import re
from pathlib import Path

from . import pid_alive

SCHEMA = 1
# Where a run record lives in its worktree, newest name first.
RUN_DIRS = (".pr-runs", ".converge-runs")
MAX_BLOCKERS = 8
MAX_QUESTIONS = 4
# How a `base-broken` stop names the claims holding it in `pending`.
CLAIMED_AS = re.compile(r"^claimed as ([a-z0-9][a-z0-9-]*(?:, [a-z0-9][a-z0-9-]*)*):")


def gate_claims(gate: dict) -> list:
    """Returns the gate's `trunkRedClaims`, or `devRedClaims`, which older writers use."""
    return gate.get("trunkRedClaims") or gate.get("devRedClaims") or []


def trunk_red_claims(raw: dict) -> list[str]:
    """Returns the trunk-red claim ids a `base-broken` stop waits on.

    Taken from the gate's `trunkRedClaims`, else from `pending`. Empty means the run
    named none, which a reader must take as every open claim, never as none.
    """
    gate = raw.get("gate") if isinstance(raw.get("gate"), dict) else {}
    named = [str(c) for c in gate_claims(gate) if isinstance(c, str) and c]
    if named:
        return named
    for line in raw.get("pending") or []:
        match = CLAIMED_AS.match(str(line))
        if match:
            named.extend(match.group(1).split(", "))
    return named


def _epoch(value: object) -> float | None:
    if not isinstance(value, str) or not value:
        return None
    try:
        return dt.datetime.fromisoformat(value.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def record_paths(worktree_path: str | Path, branch: str) -> list[Path]:
    """The paths a branch's run record may sit at, the one `pullman stamp` writes first.

    A branch's `/` becomes `__`, since a file name cannot hold it.
    """
    slug = branch.replace("/", "__")
    return [Path(worktree_path) / directory / f"{slug}.json" for directory in RUN_DIRS]


def load(
    worktree_path: str,
    branch: str,
    worktree_tree_hash: str | None,
    head: str | None = None,
    dirty: bool | None = None,
) -> dict | None:
    """Returns the normalised run view for one branch, or None when it has no artifact.

    `worktree_tree_hash` is None when the worktree has not been hashed, and `head` is the
    worktree's HEAD when known. `dirty` is whether it has uncommitted edits or new files.
    `.converge-runs` is read as a fallback directory name for the same artifact.
    """
    raw = None
    for path in record_paths(worktree_path, branch):
        try:
            raw = json.loads(path.read_text("utf-8"))
            break
        except (OSError, ValueError):
            continue
    if raw is None:
        return None
    if not isinstance(raw, dict) or raw.get("schema") != SCHEMA:
        return None
    if str(raw.get("branch") or "") != branch:
        return None

    stop = raw.get("stop") or None
    owner = raw.get("owner_pid") if isinstance(raw.get("owner_pid"), int) else None
    alive = pid_alive(owner)
    running = stop is None and bool(alive)
    dead = stop is None and alive is False

    # Only a settled run, stopped or dead, is judged. A live run moves the tree on
    # every fix commit, so comparing it would always read as stale.
    stale = False
    stale_reason = None
    # Committed past the run, unlike a dirty tree, which a run that died mid-edit leaves behind.
    moved = False
    if stop is not None or dead:
        recorded = str(raw.get("tree_hash") or "")
        # A record without its head, or a caller without one, falls back to the tree.
        recorded_head = str(raw.get("head_sha") or "")
        same_head = recorded_head == head if recorded_head and head else None
        settled = "died" if dead else "finished"
        if recorded and worktree_tree_hash and recorded != worktree_tree_hash:
            stale = True
            stale_reason = f"the tree has moved since this run {settled}"
            # A run that died between two fixes committed the first one itself.
            moved = not same_head and not (dead and dirty)
        elif recorded and worktree_tree_hash is None and (dirty or not same_head):
            stale = True
            stale_reason = "the worktree's tree has not been read, so it cannot be compared"
            # Whether a dead run left edits behind is unknown here.
            moved = same_head is False and not dead

    blockers = [
        {
            "summary": str(b.get("summary") or ""),
            "file": b.get("file"),
            "line": b.get("line"),
        }
        for b in (raw.get("blockers") or [])
        if isinstance(b, dict) and b.get("summary")
    ][:MAX_BLOCKERS]
    questions = [
        str(q.get("title") or q.get("question") or "")
        for q in (raw.get("needs_input") or [])
        if isinstance(q, dict)
    ][:MAX_QUESTIONS]

    # A verdict covers only the areas reviewed. A `source` other than "classifier"
    # means no classifier chose them and the run reviewed everything by default.
    classification = raw.get("classification")
    classification = classification if isinstance(classification, dict) else {}
    areas = [str(a) for a in (raw.get("areas_reviewed") or []) if a]
    skipped = [
        {"key": str(s.get("key") or ""), "why": str(s.get("why") or "")}
        for s in (classification.get("skipped") or [])
        if isinstance(s, dict) and s.get("key")
    ]
    classified = str(classification.get("source") or "") == "classifier"

    return {
        "stage": str(raw.get("stage") or "") or None,
        "phase": str(raw.get("phase") or "") or None,
        "cycle": raw.get("cycle") if isinstance(raw.get("cycle"), int) else None,
        "budget": raw.get("budget") if isinstance(raw.get("budget"), int) else None,
        # A gate on the pull request's CI. Any other value, or none, is a local gate.
        "gate_kind": "ci" if raw.get("gate_kind") == "ci" else "local",
        "stop": stop,
        "verdict": str(raw.get("verdict") or "") or None,
        "running": running,
        "dead": dead,
        "stale": stale,
        "stale_reason": stale_reason,
        "moved": moved,
        "blockers": blockers,
        "questions": questions,
        "areas": areas,
        "area_total": len(areas) + len(skipped),
        "skipped_areas": skipped,
        "scope": str(raw.get("review_scope") or "") or None,
        "classified": classified,
        "at": _epoch(raw.get("updated_at")) or _epoch(raw.get("started_at")),
        "trunk_red_claims": trunk_red_claims(raw) if stop == "base-broken" else [],
    }
