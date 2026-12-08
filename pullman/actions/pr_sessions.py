"""The sessions a pull request's buttons open, and parking them."""

from __future__ import annotations

from pathlib import Path

from .. import account_moves, agents, attention, backends, sessions, todos, workflow
from ..config import ActionsConfig, expand, template_fields
from ..model import find_pull
from .claude import (
    CLAUDE_BOOT_TIMEOUT,
    _launch_command,
    mark_fresh,
    record_launch,
    resumable_conversation,
    session_agent,
)
from .common import ActionError, ActionResult, pr_number

# A `typed` action types the command `[actions]` names for it. `review` starts
# a fresh conversation so it judges the current diff, not its last findings.
# `fix` resumes the review session because it acts on those findings.
SESSION_ACTIONS = {
    "open": {"kind": "main", "fresh": False},
    "review": {"kind": "review", "typed": True, "fresh": True},
    "fix": {"kind": "review", "typed": True, "fresh": False},
    # Needs the branch's worktree: in the main checkout it would act on
    # whichever branch is checked out there.
    "converge": {"kind": "converge", "typed": True, "fresh": True, "needs_worktree": True},
    "rebase": {"kind": "main", "typed": True, "fresh": False},
    # Opens in the main checkout, because the merge command may remove the worktree.
    "merge": {"kind": "merge", "typed": True, "fresh": True, "home": "repo"},
    # Resume a reclaimed session of a kind whose own button always starts fresh.
    "reopen-review": {"kind": "review", "fresh": False},
    "reopen-converge": {"kind": "converge", "fresh": False, "needs_worktree": True},
}


# Any other kind is a configured button's session.
BUILTIN_KINDS = frozenset(spec["kind"] for spec in SESSION_ACTIONS.values())


# These refuse when there is nothing to reopen, rather than open an empty session.
REOPEN_ACTIONS = ("reopen-review", "reopen-converge")


# Includes `main`, which needs no reopen action, so the page can still show its conversation exists.
RESUMABLE_KINDS = ("main", "review", "converge")


# Live session kinds a merge is typed into, best first. The reviewing kinds
# lead because their conversation already read the pull request.
MERGE_HOSTS = ("converge", "review", "main")


def merge_host_kind(pr: str, wanted: str, engine: object) -> str | None:
    """Returns the live session kind to merge in, or None to open a merge session.

    `wanted`, the kind on screen, wins when it is live.
    """
    live = live_kinds(pr, engine)
    if wanted in live:
        return wanted
    return next((kind for kind in MERGE_HOSTS if kind in live), None)


def live_kinds(pr: str, engine: object) -> set[str]:
    """Returns the session kinds live for this pull request, work sessions excluded."""
    return {s.kind for s in engine.live() if s.pr == pr and s.kind != sessions.WORK_KIND}


def worktree_holders(pr: str, kind: str, engine: object, where: Path) -> list[str]:
    """Returns the kinds of this pull request's other live sessions in `where`.

    Two sessions in one worktree are two writers. The same kind is the session
    itself, not a collision. A configured button's session neither holds a
    worktree nor is refused by one, because it opens in the main checkout, which
    every pull request's button sessions share anyway. A session whose directory
    cannot be read counts as in `where`, since a second writer is the worse mistake.
    """
    if kind not in BUILTIN_KINDS:
        return []
    target = where.resolve()
    held = []
    for other in sorted(live_kinds(pr, engine)):
        if other == kind or other not in BUILTIN_KINDS:
            continue
        launched, _ = engine.launched(sessions.session_name(pr, other))
        if launched is None or launched.resolve() == target:
            held.append(other)
    return held


def refuse_busy_replace(
    pr: str, kind: str, engine: object, force: bool, ending: str = "replace it"
) -> None:
    """Refuses to end this session while it is busy, unless `force` is set.

    An idle session is ended silently. `ready_for_a_prompt` is the check, not
    `waiting_for_a_human`, because a session mid-turn or showing a menu must not
    be ended either. An unreadable screen or a booting session counts as busy.
    `ending` names what a second press does to it.
    """
    if force:
        return
    name = sessions.session_name(pr, kind)
    if not engine.exists(name):
        return
    ok, why = attention.ready_for_a_prompt(engine.screen(name), session_agent(pr, kind))
    if ok:
        return
    raise ActionError(
        f"#{pr}'s {kind} session is busy: {why}. Press again to {ending}, "
        "or open it to see what it is doing.",
        409,
        retry=True,
    )


def stacked_on(pr: str, pulls: list[dict]) -> dict | None:
    """Returns the open pull request whose branch is this one's base, or None."""
    mine = find_pull(pulls, pr)
    base = (mine or {}).get("base")
    if not base:
        return None
    return next(
        (
            p
            for p in pulls
            if p.get("branch") == base
            and str(p.get("number")) != pr
            and str(p.get("state") or "OPEN") == "OPEN"
        ),
        None,
    )


def action_spec(action: str, actions: ActionsConfig) -> dict:
    """Returns how `action` runs: a built-in `SESSION_ACTIONS` entry or a configured button.

    A configured button gets a fresh session of its own kind in the main checkout,
    so it never sits beside a converge in the branch's worktree. It may run beside
    the pull request's other sessions there. It leaves the recorded review verdict alone.
    """
    if action in SESSION_ACTIONS:
        return SESSION_ACTIONS[action]
    if actions.button(action) is not None:
        return {"kind": action, "typed": True, "fresh": True, "home": "repo", "keeps_review": True}
    known = [*SESSION_ACTIONS, *(b.id for b in actions.buttons)]
    raise ActionError(f"action must be one of {', '.join(known)}")


def typed_command(action: str, pr: str, actions: ActionsConfig, pulls: list[dict]) -> str | None:
    """Returns the text a typed action sends, or None for an untyped action.

    Refused when `[actions]` names no command, or the command needs a branch the
    board has not read for this pull request.
    """
    if not action_spec(action, actions).get("typed"):
        return None
    command = actions.command(action)
    if command is None:
        raise ActionError(f"this board's config gives {action} no command", 404)
    pull = find_pull(pulls, pr) or {}
    values = {
        "pr": pr,
        "base": str(pull.get("base") or ""),
        "branch": str(pull.get("branch") or ""),
    }
    missing = sorted(f for f in template_fields(command) if not values.get(f))
    if missing:
        raise ActionError(
            f"#{pr}'s {missing[0]} branch is not known yet, so {action} cannot name it", 409
        )
    return expand(command, values)


def session_action(
    repo_root: Path,
    payload: dict,
    cwd: Path | None = None,
    engine: object | None = None,
    pulls: list[dict] | None = None,
    actions: ActionsConfig | None = None,
) -> ActionResult:
    """Opens a pull request's Claude session, or types a command into it.

    `cwd` is the pull request's worktree when known. Without one the session
    opens in the main checkout, never `repo_root`, which may be another
    branch's worktree.
    """
    pr = pr_number(payload.get("pr"))
    action = str(payload.get("action", "open")).strip()
    actions = actions or ActionsConfig()
    spec = action_spec(action, actions)
    send = typed_command(action, pr, actions, pulls or [])
    # A stacked pull request's base keeps moving, so it converges only once it
    # targets the trunk. Reopening a saved converge conversation stays allowed.
    if action == "converge" and pulls:
        below = stacked_on(pr, pulls)
        if below is not None:
            raise ActionError(
                f"#{pr} is stacked on #{below.get('number')} ({below.get('branch')}). "
                "It is converged once it targets the trunk, after that one merges.",
                409,
            )
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("zmx is not installed, so the board cannot hold sessions", 409)
    # A session launched in the main checkout files its conversation there.
    home = todos.main_checkout(repo_root)
    if action == "merge":
        # A live session of this pull request runs the merge instead of a new one.
        # `where` only matters when a session is created, so the reused one keeps its shell.
        chosen = merge_host_kind(pr, str(payload.get("in_kind", "")).strip(), engine)
        if chosen:
            spec = {"kind": chosen, "fresh": False}
    at_home = spec.get("home") == "repo"
    where = home if at_home or not (cwd and cwd.is_dir()) else cwd
    # A second session in the same worktree would be a second writer. `merge`
    # is exempt because it redirects into the live session instead.
    holders = [] if action == "merge" else worktree_holders(pr, spec["kind"], engine, where)
    if holders and spec["kind"] == "converge":
        # A converge parks the sessions in its way, since it is the next step
        # for that branch. A holder's own request is its consent to end.
        asker = str(payload.get("from") or "")
        for holder in holders:
            refuse_busy_replace(
                pr,
                holder,
                engine,
                bool(payload.get("force")) or asker == sessions.session_name(pr, holder),
                ending="park it and start the converge",
            )
    elif holders:
        raise ActionError(
            f"#{pr}'s {holders[0]} session is already in that worktree. Open it rather than "
            "starting a second Claude beside it, or park it first.",
            409,
        )
    if spec.get("needs_worktree") and not (cwd and cwd.is_dir()):
        raise ActionError(
            "converge needs the branch's worktree and this pull request has none — "
            "it will not create one",
            409,
        )

    # Checks the named superseded conversation when one is given, not the current id.
    wanted_cid = str(payload.get("cid") or "") or None
    if wanted_cid and wanted_cid not in workflow.superseded_ids(pr, spec["kind"]):
        raise ActionError("that conversation is not one this session replaced", 409)
    if action in REOPEN_ACTIONS and not resumable_conversation(
        pr, spec["kind"], where, home, wanted_cid
    ):
        raise ActionError("there is no saved conversation to bring back", 409)

    # During an account move the session's name is briefly gone, so opening it
    # would create a duplicate.
    if account_moves.is_moving(sessions.session_name(pr, spec["kind"])):
        raise ActionError(
            f"#{pr}'s session is restarting on the new account — try again shortly", 409
        )
    command, where, record = _launch_command(
        pr, spec["kind"], where, spec["fresh"], home, cid=wanted_cid
    )
    replacing = spec["fresh"] or bool(wanted_cid)
    try:
        if replacing:
            refuse_busy_replace(pr, spec["kind"], engine, bool(payload.get("force")))
        # Parked only once nothing can refuse.
        park_sessions(engine, lambda s: s.pr == pr and s.kind in holders)
        if replacing:
            # The recorded verdict belongs to the review being replaced.
            if spec["fresh"] and not spec.get("keeps_review"):
                workflow.clear_review(pr)
            # Restart rather than ensure, which would attach to the running conversation.
            name = engine.restart(pr, where, command, spec["kind"])
            started = True
            if wanted_cid:
                workflow.set_claude_id(pr, spec["kind"], wanted_cid)
        else:
            # `ensure` relaunches an idle session so Claude reprints at this
            # terminal's size. A busy session or a drafted prompt is attached instead.
            name, started = engine.ensure(pr, where, command, spec["kind"])
        if started:
            mark_fresh(name)
            record_launch(record)
        if send:
            # Both agents read the same skills, and each calls one its own way. Read after
            # the launch, since an attached session keeps the agent it already runs.
            send = agents.skill_call(send, session_agent(pr, spec["kind"]))
            # Keystrokes sent before Claude draws its prompt are dropped.
            if started:
                engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
            engine.send(name, send)
    except sessions.SessionError as exc:
        raise ActionError(f"the session could not be prepared: {exc}", 409) from exc

    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"{action} on #{pr}",
        command=[name, send or "(attach only)"],
    )


def park_sessions(engine: object, match) -> list[str]:
    """Ends the live sessions `match` selects, and returns their names.

    Only the process ends. The conversation id is kept, so the next open resumes it.
    """
    names = [s.name for s in engine.live() if match(s)]
    for name in names:
        engine.kill(name)
    return names


def dismiss_sessions(
    engine: object, number: str, title: str, branch: str | None, held: list | None = None
) -> list[str]:
    """Ends a merged or closed pull request's sessions and files it in the trash.

    Ends `held`, or every live session of the pull request when None. Returns the names ended.
    The kinds are recorded before the kill, so a restore can reopen them. Raises
    `UnreadableState` before ending anything when the trash cannot be read.
    """
    if held is None:
        held = [s for s in engine.live() if s.pr == number]
    workflow.remember_dismissed(
        number, title, [s.kind for s in held if s.kind in RESUMABLE_KINDS], branch=branch
    )
    for sess in held:
        engine.kill(sess.name)
    return [s.name for s in held]
