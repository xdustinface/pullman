"""The /pr pipeline's per-branch run artifact, read from a branch's worktree.

`converge.js` stamps `.pr-runs/<branch-slug>.json` (schema 1) at start and on
every phase boundary, so the board can see a run's in-flight phase, its settled
verdict, and the states parked on a human — without running anything. The
artifact is advisory input, never an attestation: the gate artifact keeps that
role, and a run whose tree has moved since it finished reads as stale with the
reason rather than being believed.

Liveness follows the rule every other provider uses: `stop` absent with a live
`owner_pid` is a run in flight, `stop` absent with a dead one is a run that
died where it stood.
"""

from __future__ import annotations

import datetime as dt
import json
import re
from pathlib import Path

from . import pid_alive

SCHEMA = 1
MAX_BLOCKERS = 8
MAX_QUESTIONS = 4
# How a `base-broken` stop names the claims holding it in `pending`.
CLAIMED_AS = re.compile(r"^claimed as ([a-z0-9][a-z0-9-]*(?:, [a-z0-9][a-z0-9-]*)*):")


def trunk_red_claims(raw: dict) -> list[str]:
    """The trunk-red claim ids a `base-broken` stop is waiting on, or none named.

    The gate's own `devRedClaims` when the stamp kept it, else the ids the stop
    wrote into `pending`. Empty means the run named none, which a reader must
    take as "every open claim", never as "nothing to wait for".
    """
    gate = raw.get("gate") if isinstance(raw.get("gate"), dict) else {}
    named = [str(c) for c in (gate.get("devRedClaims") or []) if isinstance(c, str) and c]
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


def load(worktree_path: str, branch: str, worktree_tree_hash: str | None) -> dict | None:
    """The normalised run view for one branch, or None when there is nothing.

    `worktree_tree_hash` is the worktree provider's already-computed digest
    (None for a dirty tree), so staleness costs no extra hashing here.

    Both directory names are read. `.pr-runs` is the agreed name (the artifact
    covers the whole /pr run, not just converge), and accepting the older
    `.converge-runs` costs one `stat` and means the rename on the writer's side
    is never a flag day where the board goes blind.
    """
    slug = branch.replace("/", "__")
    raw = None
    for directory in ("pr-runs", "converge-runs"):
        path = Path(worktree_path) / f".{directory}" / f"{slug}.json"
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

    # Staleness judges any run that is not still going. A run in flight rewrites
    # the tree on every fix commit, so comparing digests mid-run would call every
    # live run stale — but a run that stopped and one that died are both settled,
    # and only the first used to be judged. A dead run has no `stop` by
    # definition, so it was never compared and stayed fresh for ever: a converge
    # abandoned four days and several commits ago still announced "died mid-run
    # — worktree state unknown" over the top of the review that had happened
    # since. That warning is worth shouting while it is about *this* tree, and
    # says nothing once the tree has moved on.
    stale = False
    stale_reason = None
    if stop is not None or dead:
        recorded = str(raw.get("tree_hash") or "")
        settled = "died" if dead else "finished"
        if recorded and worktree_tree_hash and recorded != worktree_tree_hash:
            stale = True
            stale_reason = f"the tree has moved since this run {settled}"
        elif recorded and worktree_tree_hash is None:
            stale = True
            stale_reason = "the worktree has uncommitted changes"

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

    # What the review actually covered. `/converge` classifies the diff once
    # and reviews only the areas with subject matter in it, so a verdict of
    # READY can mean two areas or six — and a card that says only "READY"
    # implies the second. `source` is the honest-absence axis: "classifier"
    # means a decision was made, anything else means the run fell open to
    # reviewing everything with nobody deciding, which is not the same claim.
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
        "stop": stop,
        "verdict": str(raw.get("verdict") or "") or None,
        "running": running,
        "dead": dead,
        "stale": stale,
        "stale_reason": stale_reason,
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
