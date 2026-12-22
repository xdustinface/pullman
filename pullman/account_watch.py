"""Watches for sessions a usage limit cut off, and for when to offer another account."""

from __future__ import annotations

import time
from dataclasses import dataclass, field

from . import account_moves, accounts
from .accounts.offer import offer

# Where a session cut off by a usage limit stands.
CUT_PREVIOUS = "previous"
CUT_ACTIVE = "active"
CUT_UNKNOWN = "unknown"


@dataclass
class Watch:
    """The sessions a usage limit cut off, by name, each with one of the `CUT_` values."""

    limits_checked_at: float = 0.0
    cut_off: dict[str, str] = field(default_factory=dict)
    # The agent each of them runs, and when it hit its limit, in epoch seconds.
    agents: dict[str, str] = field(default_factory=dict)
    hit_at: dict[str, float] = field(default_factory=dict)
    # The sessions any other API error stopped, by name.
    errors: dict[str, account_moves.TurnError] = field(default_factory=dict)
    # When each session owed a move was last seen waiting on an answer, in epoch seconds.
    asked_at: dict[str, float] = field(default_factory=dict)
    # When the process table was last read for a limit menu, in epoch seconds.
    menus_checked_at: float = 0.0
    # When the accounts were last checked early for a limit menu, in epoch seconds.
    menu_check_at: float = 0.0


def _providers(server) -> list[dict]:
    """Returns the accounts the page last fetched, so a poll never waits on a check."""
    entry = server.board.cache.peek("accounts") if server.board.accounts is not None else None
    return entry.value["providers"] if entry is not None and entry.ok else []


def has_room(server, agent: str, since: float) -> bool | None:
    """Whether the account in use for `agent` is below its limits, by a check made after `since`.

    Returns None when no check is that recent.
    """
    provider = next((p for p in _providers(server) if p["id"] == agent), None)
    if provider is None:
        return None
    rows, in_use = provider["accounts"], provider["in_use"]
    usage = next((row["usage"] for row in rows if row["id"] == in_use), None) or {}
    if not usage.get("limits") or (usage.get("updated_at") or 0.0) <= since:
        return None
    return offer(rows, in_use, False, time.time()) is None


def _offers(server) -> list[dict]:
    """Returns the account to offer instead of the one in use, for each provider that needs one."""
    found = []
    for provider in _providers(server):
        kind, in_use = provider["id"], provider["in_use"]
        ran_out = _ran_out(server.account_watch, provider)
        offered = offer(provider["accounts"], in_use, ran_out, time.time())
        if offered:
            found.append({"provider": kind, "in_use": in_use, **offered})
    return found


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
        if where == CUT_ACTIVE and watch.agents.get(name) == provider["id"]
    )


def report(server) -> dict | None:
    """Returns what the header shows: the accounts to offer, and the sessions a limit cut off.

    Each cut-off session carries its move state, taken from the account move in progress.
    """
    switches = filter(None, map(account_moves.last_switch, accounts.PROVIDERS))
    revived = {name for switch in switches for name in switch.get("revived") or []}
    record = account_moves.pending() or {}
    owed = set(record.get("sessions", []))
    left = {entry["name"]: entry["reason"] for entry in record.get("left", [])}
    cut: dict[str, str] = {}
    for name, where in sorted(server.account_watch.cut_off.items()):
        if where == CUT_UNKNOWN:
            cut[name] = "what is running in it could not be read"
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
    offers = _offers(server)
    return {"offers": offers, "cut_off": cut} if offers or cut else None
