"""Decides when to offer the operator another account. It never switches by itself."""

from __future__ import annotations

from .. import accounts

# Use of a limit, in percent, from which the board offers another account.
NEAR = 90.0
# The most an offered account may have used of a limit. More, and it would soon run out too.
ROOM = 70.0

USABLE = (accounts.OK, accounts.EXPIRING)


def used(limit: dict, now: float) -> float:
    """Returns how much of a limit is used, in percent. One whose reset has passed is empty."""
    resets_at = limit.get("resets_at")
    return 0.0 if resets_at and resets_at <= now else limit["used_percentage"]


def offer(rows: list[dict], in_use: str, cut_off: bool, now: float) -> dict | None:
    """Returns why to leave the account `in_use` and which account to use instead, or None.

    `rows` are the accounts of one provider as the page gets them, and `cut_off` is whether a
    limit stopped a session on the account in use. `account` is None when no other has room.
    """
    current = next((row for row in rows if row["id"] == in_use), None)
    if current is None:
        return None
    model = None
    full = max(
        (limit for limit in _limits(current) if used(limit, now) >= NEAR),
        # A limit on everything matters more than one on a single model.
        key=lambda limit: (limit["model"] is None, used(limit, now)),
        default=None,
    )
    if current["state"] == accounts.SIGNED_OUT:
        why = "it is signed out"
    elif current["state"] == accounts.NO_PLAN:
        why = "it has no paid plan any more"
    elif full is not None:
        model = full["model"]
        why = f"it used {used(full, now):.0f}% of its {_spoken(full)}"
    elif cut_off:
        why = "a session ran into its usage limit"
    else:
        return None
    with_room = [
        (most, row["id"])
        for row in rows
        if row is not current
        and row["state"] in USABLE
        and (most := _most_used(row, model, now)) is not None
        and most <= ROOM
    ]
    return {"why": why, "model": model, "account": min(with_room)[1] if with_room else None}


def _limits(row: dict) -> list[dict]:
    return list((row["usage"] or {}).get("limits", ()))


def _matter(row: dict, model: str | None) -> list[dict]:
    """Returns the limits that stop `model` on an account: its own and the ones on everything."""
    return [limit for limit in _limits(row) if limit["model"] in (None, model)]


def _most_used(row: dict, model: str | None, now: float) -> float | None:
    """Returns the fullest limit that matters for `model`, or None when one was never read."""
    limits = _matter(row, model)
    if not limits or (model and all(limit["model"] != model for limit in limits)):
        return None
    return max(used(limit, now) for limit in limits)


def _spoken(limit: dict) -> str:
    """Returns a limit as it reads in a sentence, such as "weekly Fable limit"."""
    length = limit["label"].split(",")[0].lower().replace("hours", "hour")
    return " ".join(word for word in (length, limit["model"], "limit") if word)
