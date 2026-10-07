"""A breakage claimed on the trunk itself, as an item at the top of the board.

When `dev` is red every branch whose gate reaches the broken check is held up by
it, so it outranks anything about one branch. The record is written by the repo's
`scripts/dev-red.py` (one directory per claim under PATCHLY_DEV_RED_DIR); the board
only reads it, and a machine with no record shows nothing. Read here directly,
never by running that script, because the board must keep drawing whichever
branch the checkout it runs from is on.
"""

from __future__ import annotations

import json
import os
from pathlib import Path

from model import Item

DIR = Path(os.environ.get("PATCHLY_DEV_RED_DIR", Path.home() / ".local/state/patchly/dev-red"))
# Mirrors scripts/dev-red.py: past this a confirmed claim stops waiving anything.
CONFIRMED_TTL_SECONDS = int(os.environ.get("PATCHLY_DEV_RED_TTL_HOURS", "48")) * 3600


def _alive(pid: object) -> bool:
    if not isinstance(pid, int) or pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    return True


def _claims(directory: Path) -> list[dict]:
    claims = []
    for path in sorted((directory / "claims").glob("*/claim.json")):
        try:
            claim = json.loads(path.read_text())
        except (OSError, ValueError):
            continue
        if isinstance(claim, dict) and claim.get("id") and claim.get("status") != "fixed":
            claims.append(claim)
    return claims


def _checks(claim: dict) -> str:
    targets = claim.get("targets") or []
    if any(t.get("kind") == "compile" for t in targets):
        return f"{claim.get('half')} does not compile"
    names = [t.get("target", "?") for t in targets]
    return f"{claim.get('half')}: " + ", ".join(names)


def items(now: float, directory: Path | None = None) -> list[Item]:
    out = []
    for claim in _claims(directory or DIR):
        alive = _alive(claim.get("owner_pid"))
        owner = "its owner session is " + ("alive" if alive else "gone")
        fix = f"Fix PR #{claim['fix_pr']}. " if claim.get("fix_pr") else ""
        checks = _checks(claim)
        if claim.get("status") == "suspected":
            title = f"dev may be red: {checks}"
            why = (
                f"Claimed, not yet reproduced on dev, and {owner}. Other branches are not "
                "to fix it, and no gate waives it until it is confirmed."
            )
            if not alive:
                why += " A claim whose owner is gone is free for the next session to take."
        elif now - (claim.get("confirmed_at") or now) > CONFIRMED_TTL_SECONDS:
            title = f"dev is red and its fix is overdue: {checks}"
            why = (
                f"{fix}Confirmed over {CONFIRMED_TTL_SECONDS // 3600}h ago and still unfixed, "
                "so gates no longer waive it and every branch reaching it fails again. "
                f"{owner.capitalize()}."
            )
        else:
            title = f"dev is red: {checks}"
            why = (
                f"{fix}Confirmed on dev. Gates waive a claimed test or hook and pause a half "
                f"that cannot compile, so nobody fixes it on their own branch. "
                f"{owner.capitalize()}."
            )
        issue = f" · issue #{claim['issue']}" if claim.get("issue") else ""
        out.append(
            Item(
                key=f"dev-red-{claim['id']}",
                severity="stuck",
                kind="dev-red",
                rank=0,
                title=title,
                why=why,
                since=claim.get("created_at"),
                meta=claim["id"] + issue,
                command=f"python3 scripts/dev-red.py show {claim['id']}",
            )
        )
    return out
