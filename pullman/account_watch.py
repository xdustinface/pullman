"""Watches for sessions a usage limit cut off, and for when to offer another account."""

from __future__ import annotations

import time
from dataclasses import dataclass, field

from . import account_moves, agents
from .accounts.offer import offer

# Where a session cut off by a usage limit stands.
CUT_PREVIOUS = "previous"
CUT_ACTIVE = "active"
CUT_UNKNOWN = "unknown"
# A Codex session, which waits for Codex's own limit to reset.
CUT_CODEX = "codex"


@dataclass
class Watch:
    """The sessions a usage limit cut off, by name, each with one of the `CUT_` values."""

    limits_checked_at: float = 0.0
    cut_off: dict[str, str] = field(default_factory=dict)
    # When each Claude session among them hit its limit, in epoch seconds.
    hit_at: dict[str, float] = field(default_factory=dict)


def _offer(server) -> dict | None:
    """Returns the account to offer instead of the Claude one in use, or None.

    Reads the accounts the page last fetched, so a poll never waits on a check.
    """
    if server.board.accounts is None:
        return None
    entry = server.board.cache.peek("accounts")
    if entry is None or not entry.ok:
        return None
    found = next((p for p in entry.value["providers"] if p["id"] == agents.CLAUDE), None)
    if found is None:
        return None
    offered = offer(
        found["accounts"], found["in_use"], _ran_out(server.account_watch, found), time.time()
    )
    return offered and {"provider": found["id"], "in_use": found["in_use"], **offered}


def _ran_out(watch: Watch, provider: dict) -> bool:
    """Whether a limit cut a session off on the account in use since it was last checked.

    A later check shows by itself whether the limit is still used up. A hit from before the
    switch was on the account left.
    """
    current = next((a for a in provider["accounts"] if a["id"] == provider["in_use"]), {})
    checked_at = (current.get("usage") or {}).get("updated_at") or 0.0
    since = max(checked_at, provider["switched_at"] or 0.0)
    return any(
        watch.hit_at.get(name, 0.0) > since
        for name, where in watch.cut_off.items()
        if where == CUT_ACTIVE
    )


def report(server) -> dict | None:
    """Returns what the header shows: the account to offer, and the sessions a limit cut off.

    Each cut-off session carries its move state, taken from the account move in progress.
    """
    switch = account_moves.last_switch()
    revived = set(switch.get("revived") or []) if switch else set()
    record = account_moves.pending() or {}
    owed = set(record.get("sessions", []))
    left = {entry["name"]: entry["reason"] for entry in record.get("left", [])}
    cut: dict[str, str] = {}
    for name, where in sorted(server.account_watch.cut_off.items()):
        if where == CUT_UNKNOWN:
            cut[name] = "what is running in it could not be read"
        elif where == CUT_CODEX:
            cut[name] = "it ran out of Codex usage, so it waits for Codex's limit to reset"
        elif where == CUT_ACTIVE:
            cut[name] = "it ran out on the account in use: switch to another one to move it"
        elif name in server.move_waiting:
            cut[name] = f"moving: {server.move_waiting[name]}"
        elif name in left:
            cut[name] = f"not moved: {left[name]}"
        elif name in revived and name not in owed:
            cut[name] = "already restarted once since the last switch, so it is left alone"
        else:
            cut[name] = "waiting to move"
    offered = _offer(server)
    return {"offer": offered, "cut_off": cut} if offered or cut else None
