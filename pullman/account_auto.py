"""Switches the Claude account by itself before the one in use runs out (`[accounts] switch_at`).

The switch itself is the operator's own (`account_action`), so the sessions running at it are
moved over as each comes to rest (`account_mover`).
"""

from __future__ import annotations

import threading
import time
from dataclasses import dataclass, field

from . import account_moves
from .actions.accounts import account_action
from .actions.common import ActionError
from .config import SWITCH_MARGIN

# Verdicts: keep the account, read its limits again first, switch, or say why it cannot.
STAY = "stay"
REFRESH = "refresh"
SWITCH = "switch"
WARN = "warn"

# How often the threshold is checked. A session cut off by a limit is acted on at once.
CHECK_SECONDS = 30.0
# Weekly use read longer ago than this is read again before it may keep the account in use.
LIMITS_FRESH_SECONDS = 600.0
# The shortest time between any switch, from this board, another board or a terminal, and the
# next automatic one. Long enough
# for the sessions the last switch moved to report the new account's use. Short enough that a
# wrong pick stalls the board for minutes, not hours.
SWITCH_GAP_SECONDS = 900.0
# How long after a failed automatic switch the board tries again.
RETRY_SECONDS = 120.0

# Polls can run side by side, so starting the switch is checked and done under this.
_start_lock = threading.Lock()

# Where a session cut off by a usage limit stands.
CUT_PREVIOUS = "previous"
CUT_ACTIVE = "active"
CUT_UNKNOWN = "unknown"
# A Codex session, which waits for Codex's own limit to reset.
CUT_CODEX = "codex"


@dataclass
class Watch:
    """The board's automatic switching and the sessions a usage limit cut off."""

    checked_at: float = 0.0
    refreshed_at: float = 0.0
    failed_at: float = 0.0
    limits_checked_at: float = 0.0
    warning: str | None = None
    switching: threading.Thread | None = None
    # Session name to one of the `CUT_` values.
    cut_off: dict[str, str] = field(default_factory=dict)


def weekly_use(account: dict, now: float) -> float | None:
    """Returns an account's weekly use in percent, or None when it was never read.

    A window whose reset time has passed is empty, whatever it last said.
    """
    week = (account.get("limits") or {}).get("seven_day") or {}
    used, resets = week.get("used_percentage"), week.get("resets_at")
    if not _number(used):
        return None
    if _number(resets) and resets <= now:
        return 0.0
    return float(used)


def _number(value: object) -> bool:
    return isinstance(value, int | float) and not isinstance(value, bool)


def plan(
    status: dict,
    switch_at: float,
    *,
    limit_hit: bool,
    last_switch_at: float | None,
    now: float,
) -> tuple[str, str | None, str]:
    """Returns what to do about the account in use: a verdict, the account to switch to, and why.

    Use only grows within a week, so a stale reading at or past `switch_at` still counts.
    A stale one below it is read again first, since the account may have passed it since.
    """
    accounts = [a for a in status.get("accounts") or [] if isinstance(a, dict)]
    active = next((a for a in accounts if a.get("active")), None)
    if active is None:
        return STAY, None, ""
    name = active.get("name")
    used = weekly_use(active, now)
    if limit_hit:
        trigger = f"a session hit {name}'s usage limit"
    elif used is not None and used >= switch_at:
        trigger = f"{name} reached {used:.0f}% of its weekly limit"
    else:
        updated = (active.get("limits") or {}).get("updated_at")
        fresh = _number(updated) and now - updated < LIMITS_FRESH_SECONDS
        return (STAY if fresh else REFRESH), None, ""
    if last_switch_at is not None and now - last_switch_at < SWITCH_GAP_SECONDS:
        return (
            WARN,
            None,
            f"{trigger}, but the last switch was under {SWITCH_GAP_SECONDS / 60:.0f} minutes ago,"
            " so the board waits before switching again",
        )
    ceiling = switch_at - SWITCH_MARGIN
    room = sorted(
        (use, a["name"])
        for a in accounts
        if a is not active
        and a.get("logged_in")
        and not a.get("probe_failed_at")
        and isinstance(a.get("name"), str)
        and (use := weekly_use(a, now)) is not None
        and use <= ceiling
    )
    if not room:
        return (
            WARN,
            None,
            f"{trigger}, and no other account has room: one needs to be logged in, answering,"
            f" and at most {ceiling:.0f}% through its week",
        )
    return SWITCH, room[0][1], trigger


def cached_status(server) -> dict | None:
    """Returns the accounts the page last fetched, or None when there are none."""
    if server.board.accounts is None:
        return None
    entry = server.board.cache.peek("accounts")
    return entry.value if entry is not None and entry.ok else None


def consider(server, limit_hit: bool) -> None:
    """Checks the account in use against `switch_at`, and starts a switch or a limits check.

    Reads the accounts the page last fetched, so a poll never waits on the account tool.
    """
    watch: Watch = server.account_watch
    provider = server.board.accounts
    switch_at = provider.cfg.switch_at if provider is not None else None
    if switch_at is None:
        watch.warning = None
        return
    if watch.switching is not None and watch.switching.is_alive():
        return
    now = time.time()
    if not limit_hit and now - watch.checked_at < CHECK_SECONDS:
        return
    watch.checked_at = now
    status = cached_status(server)
    if status is None:
        return
    # The last switch by anyone: this board's own record, or what the account tool reports.
    own = account_moves.last_switch()
    known = [at for at in (own and own["at"], status.get("switched_at")) if at]
    last = max(known) if known else None
    verdict, target, why = plan(
        status, switch_at, limit_hit=limit_hit, last_switch_at=last, now=now
    )
    if verdict == STAY:
        watch.warning = None
    elif verdict == WARN:
        watch.warning = f"{why[0].upper()}{why[1:]}."
    elif verdict == REFRESH:
        if now - watch.refreshed_at >= LIMITS_FRESH_SECONDS:
            watch.refreshed_at = now
            provider.refresh()
    # The account tool refuses a switch while its limits check holds the lock.
    elif not provider.refreshing() and now - watch.failed_at >= RETRY_SECONDS:
        with _start_lock:
            if watch.switching is not None and watch.switching.is_alive():
                return
            watch.switching = threading.Thread(
                target=_switch,
                args=(server, provider, target, why, last or 0.0),
                name="board-account-switch",
                daemon=True,
            )
            watch.switching.start()


def _switch(server, provider, target: str, why: str, since: float) -> None:
    """Switches to `target`, refused by the account tool if anyone switched after `since`.

    That refusal is what stops two boards that decided at once from both switching.
    """
    watch: Watch = server.account_watch
    try:
        result = account_action(
            provider, {"op": "use", "name": target}, why=why, since=since, drivers=server.drivers
        )
        watch.warning = None
        print(f"board: {why}: {result.message}", flush=True)
    except ActionError as exc:
        watch.failed_at = time.time()
        watch.warning = f"The automatic switch to {target} failed: {exc}."
    finally:
        server.board.cache.expire("accounts")


def report(server) -> dict | None:
    """Returns what the header shows: the last automatic switch, a warning, and cut-off sessions.

    Each cut-off session carries its move state, taken from the account move in progress.
    """
    watch: Watch = server.account_watch
    switch = account_moves.last_switch()
    auto = (
        {key: switch.get(key) for key in ("at", "account", "previous", "why")}
        if switch and switch.get("auto")
        else None
    )
    revived = set(switch.get("revived") or []) if switch else set()
    record = account_moves.pending() or {}
    owed = set(record.get("sessions", []))
    left = {entry["name"]: entry["reason"] for entry in record.get("left", [])}
    cut: dict[str, str] = {}
    for name, where in sorted(watch.cut_off.items()):
        if where == CUT_UNKNOWN:
            cut[name] = "what is running in it could not be read"
        elif where == CUT_CODEX:
            cut[name] = "it ran out of Codex usage, so it waits for Codex's limit to reset"
        elif where == CUT_ACTIVE:
            cut[name] = (
                "it ran out on the account in use, so it moves once the board switches"
                if _switches_by_itself(server)
                else "it ran out on the account in use: switch to another one to move it"
            )
        elif name in server.move_waiting:
            cut[name] = f"moving: {server.move_waiting[name]}"
        elif name in left:
            cut[name] = f"not moved: {left[name]}"
        elif name in revived and name not in owed:
            cut[name] = "already restarted once since the last switch, so it is left alone"
        else:
            cut[name] = "waiting to move"
    if auto is None and watch.warning is None and not cut:
        return None
    return {"auto": auto, "warning": watch.warning, "cut_off": cut}


def _switches_by_itself(server) -> bool:
    provider = server.board.accounts
    return provider is not None and provider.cfg.switch_at is not None
