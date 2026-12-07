"""Breakages claimed on the trunk: the stuck items the board shows, and the lead that fixes them.

Claims come from the repo's `[trunk_red] script`, read through `providers.trunkred`.
With `[trunk_red] lead = true` the board keeps one lead session alive while any claim
is open, and restarts each `base-broken` converge once its claims are fixed. This
runs on the server's own timer rather than the page's poll, so it works with no
page open.
"""

from __future__ import annotations

import contextlib
import json
import time
from collections.abc import Callable
from pathlib import Path

from . import account_moves, attention, backends, sessions, workflow
from .actions import claude, common, pr_sessions, work
from .model import Item
from .providers import write_json

# Mirrors the record's script: past this a confirmed claim stops waiving anything.
CONFIRMED_TTL_SECONDS = 48 * 3600

TICK_SECONDS = 30.0
# Silence at the prompt needed before the lead counts as resting, so a pause
# between two tool calls does not.
REST_SECONDS = 90.0
# How often a resting lead is reminded of claims it already knows about. A new
# claim it was never told of is said at once.
NUDGE_EVERY_SECONDS = 600.0
RESPAWN_BASE_SECONDS = 60.0
RESPAWN_MAX_SECONDS = 1800.0
RESPAWN_WINDOW_SECONDS = 3600.0
# How often the converge cards are swept without a claim having changed. A card
# can stop `base-broken` after its claims were fixed, and only a sweep finds it.
SWEEP_EVERY_SECONDS = 300.0

# Renaming this file drops the lead's spawn history and the converges already restarted.
RECORD = "trunk-red.json"
# The record's name before the rename, read until publication while the new one is missing.
OLD_RECORD = "dev-red.json"


# -- the items at the top of the board ------------------------------------------


def _checks(claim: dict) -> str:
    targets = claim.get("targets") or []
    if any(t.get("kind") == "compile" for t in targets):
        return f"{claim.get('half')} does not compile"
    names = [t.get("target", "?") for t in targets]
    return f"{claim.get('half')}: " + ", ".join(names)


def items(now: float, claims: list[dict], trunk: str, script: str) -> list[Item]:
    """One stuck item per open claim on `trunk`, each offering `script show <id>`."""
    out = []
    for claim in claims:
        alive = bool(claim.get("owner_alive"))
        # A claim read from CI has no owner session, so it says nothing about one.
        owned = "owner_alive" in claim
        owner = f"Its owner session is {'alive' if alive else 'gone'}." if owned else ""
        fix = f"Fix PR #{claim['fix_pr']}. " if claim.get("fix_pr") else ""
        checks = _checks(claim)
        if claim.get("status") == "suspected":
            title = f"{trunk} may be red: {checks}"
            why = (
                f"Claimed, not yet reproduced on {trunk}. {owner} Other branches are not "
                "to fix it, and no gate waives it until it is confirmed."
            )
            if owned and not alive:
                why += " A claim whose owner is gone is free for the next session to take."
        elif now - (claim.get("confirmed_at") or now) > CONFIRMED_TTL_SECONDS:
            title = f"{trunk} is red and its fix is overdue: {checks}"
            why = (
                f"{fix}Confirmed over {CONFIRMED_TTL_SECONDS // 3600}h ago and still unfixed, "
                f"so gates no longer waive it and every branch reaching it fails again. {owner}"
            )
        else:
            title = f"{trunk} is red: {checks}"
            why = (
                f"{fix}Confirmed on {trunk}. Gates waive a claimed test or hook and pause a half "
                f"that cannot compile, so nobody fixes it on their own branch. {owner}"
            )
        why = " ".join(why.split())
        issue = f" · issue #{claim['issue']}" if claim.get("issue") else ""
        out.append(
            Item(
                key=f"trunk-red-{claim['id']}",
                severity="stuck",
                kind="trunk-red",
                rank=0,
                title=title,
                why=why,
                since=claim.get("created_at"),
                meta=claim["id"] + issue,
                command=f"python3 {script} show {claim['id']}",
            )
        )
    return out


# -- what the board remembers between ticks -------------------------------------


def _record_path() -> Path:
    return workflow.directory() / RECORD


def load() -> dict:
    path = _record_path()
    if not path.exists():
        path = workflow.directory() / OLD_RECORD
    try:
        held = json.loads(path.read_text("utf-8"))
    except (OSError, ValueError):
        return {}
    return held if isinstance(held, dict) else {}


def store(record: dict) -> None:
    with contextlib.suppress(OSError):
        path = _record_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        write_json(path, record)


# -- the lead -------------------------------------------------------------------


def lead_name(exists: Callable[[str], bool]) -> str:
    """Returns the lead's session name: the old one while only a lead started under it exists.

    An account move kills a lead before it starts it again, so a move in progress keeps
    that lead's name and no second lead starts in the gap.
    """
    old = sessions.fixed_name(sessions.OLD_TRUNK_RED_KIND)
    new = sessions.fixed_name(sessions.TRUNK_RED_KIND)
    held = exists(old) or account_moves.is_moving(old)
    return old if held and not (exists(new) or account_moves.is_moving(new)) else new


def observe_lead(engine: object, name: str) -> str:
    """absent, ended, working, asking or resting: what a board-kept session is doing.

    `asking` is a menu on its screen. The brief forbids asking, but a prompt
    typed at a menu answers it, so a lead showing one is left for a person.
    """
    if not engine.exists(name):
        return "absent"
    if engine.exited(name):
        return "ended"
    screen = engine.screen(name)
    if not attention.waiting_for_a_human(screen):
        return "working"
    if not attention.ready_for_a_prompt(screen)[0]:
        return "asking"
    quiet = engine.silent_for(name)
    return "resting" if quiet is not None and quiet >= REST_SECONDS else "working"


def next_spawn_at(spawns: list[float], now: float) -> float:
    """When the lead may next be started, given when it was started before.

    The delay doubles with each recent start, so a lead that crashes on launch is
    not restarted every tick.
    """
    recent = [t for t in spawns if now - t < RESPAWN_WINDOW_SECONDS]
    if not recent:
        return now
    delay = min(RESPAWN_BASE_SECONDS * 2 ** (len(recent) - 1), RESPAWN_MAX_SECONDS)
    return max(recent) + delay


def lead_step(open_ids: list[str], lead: str, memory: dict, now: float) -> str:
    """spawn, backoff, nudge or wait: what to do about the lead this tick."""
    if not open_ids:
        return "wait"
    spawns = memory.get("spawns") or []
    if lead in ("absent", "ended"):
        return "spawn" if now >= next_spawn_at(spawns, now) else "backoff"
    if lead == "resting":
        told = set(memory.get("told") or [])
        last = max([memory.get("told_at") or 0.0, *spawns])
        if set(open_ids) - told or now - last >= NUDGE_EVERY_SECONDS:
            return "nudge"
    return "wait"


def brief() -> Path:
    """The lead's brief, which `[claude] brief_dir` can supply."""
    return claude.brief_file(claude.TRUNK_RED_BRIEF)


def launch_message(open_ids: list[str], checkout: Path, trunk: str, script: Path) -> str:
    return (
        f"You are the lead fixing a red {trunk}. Read {brief()} and follow it to the end. "
        f"Open claims right now: {', '.join(open_ids)}. Main checkout: {checkout}. "
        f"Trunk-red script: {script}."
    )


def nudge_message(open_ids: list[str], trunk: str) -> str:
    return (
        f"{trunk} is red: claims still open: {', '.join(open_ids)}, and your turn has ended. "
        f"Carry on with your brief ({brief()}) from step 1. Never ask, and never stop "
        "while a claim is open."
    )


# -- converges waiting on the trunk ---------------------------------------------


def waiting_on_trunk(pull: dict | None) -> bool:
    """Whether this pull request's converge stopped because the base is broken."""
    run = (pull or {}).get("pr_run") or {}
    return run.get("stop") == "base-broken" and not run.get("running")


def held_by(pull: dict, open_ids: list[str]) -> list[str]:
    """The open claims a `base-broken` card still waits on.

    A stop that named no claim waits on every open one, because the alternative
    reading, that it waits on nothing, would restart it into the same red gate.
    """
    named = (pull.get("pr_run") or {}).get("trunk_red_claims") or []
    return [c for c in named if c in open_ids] if named else list(open_ids)


def sweep_converges(board: object, open_ids: list[str], woken: dict) -> dict:
    """Restart each `base-broken` converge whose claims are all fixed, once per stop.

    `woken` maps a pull request to the stamp of the stop it was restarted for,
    and is updated in place. Returns what each card is doing, for the panel.
    """
    every = board.snapshot().get("pulls") or []
    pulls = [p for p in every if str(p.get("state") or "OPEN") == "OPEN" and waiting_on_trunk(p)]
    waiting: dict[str, list[str]] = {}
    restarted: list[str] = []
    refused: dict[str, str] = {}
    for pull in pulls:
        pr = str(pull.get("number") or "")
        if not pr:
            continue
        held = held_by(pull, open_ids)
        if held:
            waiting[pr] = held
            continue
        stamp = str((pull.get("pr_run") or {}).get("at") or "")
        if woken.get(pr) == stamp:
            continue
        tree = pull.get("worktree")
        try:
            pr_sessions.session_action(
                board.cfg.repo_root,
                {"pr": pr, "action": "converge"},
                cwd=Path(tree) if tree else None,
                pulls=every,
                actions=board.cfg.actions,
            )
        except common.ActionError as exc:
            # Nothing was restarted, so trying again next sweep is not a loop.
            refused[pr] = str(exc)
            continue
        woken[pr] = stamp
        restarted.append(pr)
    # Only the cards still parked on a stop need remembering.
    for pr in [p for p in woken if p not in {str(x.get("number")) for x in pulls}]:
        del woken[pr]
    if restarted:
        board.forget_sessions()
        print(
            f"board: {board.cfg.trunk} is fixed, restarted converge on #{', #'.join(restarted)}",
            flush=True,
        )
    return {"waiting": waiting, "restarted": restarted, "refused": refused}


# -- the tick -------------------------------------------------------------------


def supervise(board: object, engine: object | None = None, now: float | None = None) -> dict:
    """Read the claims, keep one lead alive while any is open, wake what waits.

    Acts only on a record it could actually read: a failed read is not "no
    claims", and treating it as one would let the lead go and restart every
    waiting converge into the same red gate.
    """
    now = time.time() if now is None else now
    entry = board.trunk_red_entry(blocking=True)
    # The cache serves the last good value beside a failed refresh, which is
    # right for the page and wrong here: it would act on claims as they were.
    if entry is None or entry.value is None or entry.error:
        status = {"checked_at": now, "error": getattr(entry, "error", None)}
        board.trunk_red_status = status
        return status
    open_ids = sorted(str(c["id"]) for c in entry.value.get("claims") or [])
    trunk = board.cfg.trunk
    engine = engine if engine is not None else backends.current()
    record = load()
    memory = record.setdefault("lead", {})
    name = lead_name(engine.exists)
    lead = "moving" if account_moves.is_moving(name) else observe_lead(engine, name)
    step = lead_step(open_ids, lead, memory, now)
    if step == "spawn":
        spawns = [t for t in memory.get("spawns") or [] if now - t < RESPAWN_WINDOW_SECONDS]
        memory.update(spawns=[*spawns, now], told=open_ids, told_at=now)
        # Counted before it is attempted, so a start that hangs or fails still
        # pushes the next one back rather than retrying every tick.
        store(record)
        try:
            # A dead lead under the old name is never reaped, so it goes before the new one starts.
            if name != sessions.fixed_name(sessions.TRUNK_RED_KIND):
                engine.kill(name)
            work.start_trunk_red_lead(
                board.cfg.repo_root,
                launch_message(open_ids, board.trunk_red.checkout, trunk, board.trunk_red.script),
                engine,
            )
            memory.pop("error", None)
            lead = "working"
            print(f"board: {trunk} is red ({', '.join(open_ids)}), started its lead", flush=True)
        except (common.ActionError, sessions.SessionError) as exc:
            memory["error"] = str(exc)
    elif step == "nudge":
        memory.update(told=open_ids, told_at=now)
        with contextlib.suppress(sessions.SessionError):
            engine.send_prompt(name, nudge_message(open_ids, trunk))

    sweep = record.get("sweep") or {}
    cards = (getattr(board, "trunk_red_status", None) or {}).get("cards") or {}
    if sweep.get("open") != open_ids or now - (sweep.get("at") or 0.0) >= SWEEP_EVERY_SECONDS:
        cards = sweep_converges(board, open_ids, record.setdefault("woken", {}))
        record["sweep"] = {"open": open_ids, "at": now}
    store(record)
    status = {
        "checked_at": now,
        "open": open_ids,
        "lead": lead,
        "step": step,
        "next_spawn_at": next_spawn_at(memory.get("spawns") or [], now),
        "error": memory.get("error"),
        "cards": cards,
    }
    board.trunk_red_status = status
    return status
