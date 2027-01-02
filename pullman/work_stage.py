"""How far a task card is: planning, building, in review or merged.

A pull request is a fact and wins. What the session stamped with `pullman stamp` fills in
what nothing else shows, mostly the planning before a branch exists.
"""

from __future__ import annotations

import contextlib
from pathlib import Path

from . import workflow
from .providers import UnreadableState, pid_alive, read_state

# In the workflow directory, one file per task card, since the sessions write them themselves.
STAMPS = "stamps"
PLAN_PHASES = ("planning", "awaiting-approval")
BUILD_PHASES = ("implementing", "pushing")


def stamp_path(workflow_dir: Path, card_id: str) -> Path:
    return workflow_dir / STAMPS / f"{card_id}.json"


def stamped(card_id: str) -> dict:
    """Returns the card's last stamp, or `{}` without a readable one."""
    try:
        return read_state(stamp_path(workflow.directory(), card_id), dict)
    except UnreadableState:
        return {}


def prune(reachable_cards: set[str]) -> None:
    """Deletes the stamps of task cards not in `reachable_cards` (`todos.remembered_ids`)."""
    for path in (workflow.directory() / STAMPS).glob("*.json"):
        if path.stem not in reachable_cards:
            with contextlib.suppress(OSError):
                path.unlink()


def awaits_approval(stamp: dict, answered_at: float) -> bool:
    """Whether a live session waits on the user to approve its plan.

    `answered_at` is when the user last answered the session. A stamp from before it no longer
    waits, since a session can read the answer and never stamp again.
    """
    return (
        stamp.get("phase") == "awaiting-approval"
        and not stamp.get("stop")
        and (stamp.get("at") or 0) >= answered_at
        and pid_alive(stamp.get("owner_pid")) is True
    )


def stage(card: dict, prs: list[dict], stamp: dict, branch: str, branches: set[str]) -> str:
    """Returns `saved`, `plan`, `build`, `review`, `merged` or `talk`.

    `prs` are the pull requests the card's sessions opened. `branch` is the one its session
    works on, and `branches` are those checked out in a worktree, without the trunk. `talk` is
    a session with no sign of a change yet: a question, or research.
    """
    if not card.get("session"):
        return "saved"
    unmerged = [p for p in prs if p.get("state", "OPEN") == "OPEN"]
    if unmerged:
        return "build" if all(p.get("draft") for p in unmerged) else "review"
    if card.get("finished_at"):
        return "merged"
    # A stamp from before the newest pull request is about that one, which is finished.
    newest = max((p.get("created_ts") or 0 for p in prs), default=0)
    if not stamp.get("stop") and (stamp.get("at") or 0) > newest:
        if stamp.get("phase") in PLAN_PHASES:
            return "plan"
        if stamp.get("phase") in BUILD_PHASES:
            return "build"
    if branch in branches and branch not in {p.get("branch") for p in prs}:
        return "build"
    return "merged" if any(p.get("state") == "MERGED" for p in prs) else "talk"
