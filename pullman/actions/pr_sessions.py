"""The sessions a pull request's buttons open, and parking them."""

from __future__ import annotations

import contextlib
import threading
import time
from collections.abc import Callable
from dataclasses import replace
from pathlib import Path

from .. import (
    account_moves,
    agents,
    attention,
    backends,
    converge,
    conversations,
    efforts,
    sessions,
    settings,
    todos,
    workflow,
)
from ..agent_driver import BUSY_STATES, AgentError, answered_since, deliver, load_meta
from ..config import ActionsConfig, GitHubConfig, expand, template_fields
from ..drivers import CHECK_MODES, Starting
from ..model import find_pull
from ..providers import UnreadableState
from .buttons import when_refusal
from .claude import (
    CLAUDE_BOOT_TIMEOUT,
    Launch,
    _brief,
    _conversation_path,
    _terminal_line,
    launch_driver,
    mark_fresh,
    never_asks,
    new_agent,
    plan_launch,
    record_launch,
    recorded_cwd,
    resumable_conversation,
    session_agent,
)
from .common import ActionError, ActionResult, PermanentRefusal, pr_number

# A `typed` action types the command `[actions]` names for it.
SESSION_ACTIONS = {
    "open": {"kind": "main", "fresh": False},
    # Needs the branch's worktree: in the main checkout it would act on
    # whichever branch is checked out there.
    "converge": {"kind": "converge", "typed": True, "fresh": True, "needs_worktree": True},
    "rebase": {"kind": "main", "typed": True, "fresh": False},
    # Opens in the main checkout, because the merge command may remove the worktree.
    "merge": {"kind": "merge", "typed": True, "fresh": True, "home": "repo"},
    # Resumes a reclaimed Converge, whose own button always starts fresh.
    "reopen-converge": {"kind": "converge", "fresh": False, "needs_worktree": True},
}


# Any other kind is a configured button's session.
BUILTIN_KINDS = frozenset(spec["kind"] for spec in SESSION_ACTIONS.values())


# No action opens this kind, but a session of it from an older version can still run in a worktree.
LEFTOVER_KIND = "review"
WORKTREE_KINDS = BUILTIN_KINDS | {LEFTOVER_KIND}


# Refuses when there is nothing to reopen, rather than open an empty session.
REOPEN_ACTIONS = ("reopen-converge",)


# The actions that type no command, so they can start a session on a first message.
STARTS = ("open", *REOPEN_ACTIONS)


# Includes `main`, which needs no reopen action, so the page can still show its conversation exists.
RESUMABLE_KINDS = ("main", "converge")


# Live session kinds a merge is typed into, best first. Converge leads because its
# conversation already read the pull request.
MERGE_HOSTS = ("converge", "main")


# The board's own sessions that never leave a terminal. The coordinator runs unattended, and the
# board briefs it and watches it through its terminal. It stays there until the agent view has
# carried real work for a while. The chat session is a plain conversation, so it follows Settings
# like any other.
TERMINAL_ONLY = frozenset(sessions.FIXED) - {sessions.ASK_KIND}


def merge_host_kind(
    pr: str, wanted: str, engine: object, tree: Path | None, drivers=None
) -> str | None:
    """Returns the live session kind to merge in, or None to open a merge session.

    `wanted`, the kind on screen, wins when it is live and can take a merge. Refuses while a
    Converge that cannot take it or a leftover session is busy, since a merge may remove the
    worktree. `tree` is where the pull request's branch is checked out, if anywhere.
    """
    live = live_kinds(pr, engine, drivers)
    if LEFTOVER_KIND in live and _is_leftover(
        LEFTOVER_KIND, _launched_in(pr, LEFTOVER_KIND, engine, drivers), tree
    ):
        name = sessions.session_name(pr, LEFTOVER_KIND)
        driver = drivers.running(name) if drivers is not None else None
        if (driver is not None or not engine.exited(name)) and busy_reason(
            pr, LEFTOVER_KIND, engine, driver
        ):
            raise ActionError(
                f"#{pr}'s {LEFTOVER_KIND} session is busy. Merge once it ends, or park it first.",
                409,
            )
    if drivers is not None:
        held = {kind: drivers.running(sessions.session_name(pr, kind)) for kind in live}
        driver = held.get("converge")
        if isinstance(driver, Starting):
            # The workflow is bound only once the agent has started.
            try:
                driver = held["converge"] = driver.started()
            except AgentError:
                driver = None
                del held["converge"]
        if (
            "converge" in held
            and not takes_merge(pr, "converge", driver)
            # The process of a terminal session can be gone while its last screen is kept.
            and (driver is not None or not engine.exited(sessions.session_name(pr, "converge")))
            # An open question card keeps a session busy, but its run has ended.
            and (
                busy_reason(pr, "converge", engine, None)
                if driver is None
                else driver.state() in BUSY_STATES or converge.running(driver)
            )
        ):
            raise ActionError(
                f"Converge is running on #{pr}. Merge once it ends, or stop it first.", 409
            )
        live = {kind for kind, driver in held.items() if takes_merge(pr, kind, driver)}
    if wanted in live:
        return wanted
    return next((kind for kind in MERGE_HOSTS if kind in live), None)


def takes_merge(pr: str, kind: str, driver) -> bool:
    """Whether the live session of `kind` can be sent the merge command.

    `driver` is None for a session in a terminal. Only Claude's Converge takes one, and
    Antigravity never does. The others may not have the merge skill, and an agent without it
    could merge without its approval and head checks.
    """
    if kind == "converge":
        agent = session_agent(pr, kind) if driver is None else driver.agent
        return agent == agents.CLAUDE
    return driver is None or driver.agent != agents.ANTIGRAVITY


def live_sessions(engine: object, drivers=None) -> list[sessions.Session]:
    """Returns the board's live sessions, in a terminal or run by `drivers`."""
    driven = drivers.live() if drivers is not None else []
    return sessions.not_driven(engine.live(), driven) + driven


def live_kinds(pr: str, engine: object, drivers=None) -> set[str]:
    """Returns the session kinds live for this pull request, task sessions excluded.

    Refuses while the board has yet to rejoin one that can hold the worktree.
    """
    # Checked first, so a session rejoined between the two reads counts as live.
    refuse_rejoining(lambda s: s.pr == pr and s.kind in WORKTREE_KINDS, drivers)
    return {
        s.kind
        for s in live_sessions(engine, drivers)
        if s.pr == pr and s.kind != sessions.WORK_KIND
    }


def _launched_in(pr: str, kind: str, engine: object, drivers=None) -> Path | None:
    """Returns the directory a live session of the pull request started in, or None when unknown."""
    name = sessions.session_name(pr, kind)
    if drivers is not None and drivers.running(name) is not None:
        return drivers.launched(name)
    return engine.launched(name)[0]


def _is_leftover(kind: str, where: Path | None, tree: Path | None) -> bool:
    """Whether a `kind` session in `where` can be from an older version, at work in `tree`.

    `tree` is where the pull request's branch is checked out, if anywhere. A configured button can
    have that id too, but its session opens in the main checkout, which seldom holds the branch.
    An unknown directory counts as `tree`.
    """
    if kind != LEFTOVER_KIND:
        return False
    return where is None or (tree is not None and where.resolve() == tree.resolve())


def worktree_holders(
    pr: str, kind: str, engine: object, where: Path, tree: Path | None, drivers=None
) -> list[str]:
    """Returns the kinds of this pull request's other live sessions in `where`.

    Two sessions in one worktree are two writers. The same kind is the session
    itself, not a collision. A configured button's session neither holds a
    worktree nor is refused by one, because it opens in the main checkout, which
    every pull request's button sessions share anyway. `tree` is where the pull request's
    branch is checked out, if anywhere. A session whose directory
    cannot be read counts as in `where`, since a second writer is the worse mistake.
    Refuses while the board has yet to rejoin one that can hold the worktree.
    """
    if kind not in BUILTIN_KINDS and not _is_leftover(kind, where, tree):
        return []
    target = where.resolve()
    held = []
    for other in sorted(live_kinds(pr, engine, drivers)):
        if other == kind or other not in WORKTREE_KINDS:
            continue
        launched = _launched_in(pr, other, engine, drivers)
        if other == LEFTOVER_KIND and not _is_leftover(other, launched, tree):
            continue
        if launched is None or launched.resolve() == target:
            held.append(other)
    return held


def busy_reason(pr: str, kind: str, engine: object, driver) -> str | None:
    """Returns why this session is busy, or None when it rests or does not run.

    `driver` is None for a session in a terminal. `ready_for_a_prompt` is the check there, not
    `waiting_for_a_human`, because a session mid-turn or showing a menu must not be ended either.
    An unreadable screen or a booting session counts as busy. A driver session is busy while it
    works, waits on a person or runs a board-hosted Converge.
    """
    if driver is not None:
        why = BUSY_STATES.get(converge.session_state(driver))
        return why or ("Converge is running" if converge.running(driver) else None)
    name = sessions.session_name(pr, kind)
    if not engine.exists(name):
        return None
    ok, why = attention.ready_for_a_prompt(engine.screen(name), session_agent(pr, kind))
    return None if ok else why


def left_running(driver) -> bool:
    """Whether a Codex driver session at rest left commands or subagents running, which a move
    would end.

    Also when Codex does not say, since a build would be lost without a word.
    """
    if driver.state() in BUSY_STATES:
        return False
    try:
        return driver.runs_commands() or driver.runs_subagents()
    except AgentError:
        return True


def runs_under(root: int | None, agent: str) -> bool:
    """Whether a command runs under the `agent` process below `root`, or that cannot be read."""
    rows = account_moves.process_table()
    return rows is None or root is None or account_moves.agent_under(rows, root, agent)[1]


def subagents_wrote(name: str, window: float = conversations.WORK_QUIET_SECONDS) -> bool:
    """Whether a subagent of the session `name` wrote its transcript in the last `window` seconds,
    or that cannot be read."""
    try:
        cid = workflow.claude_id(*sessions.parse_name(name))
        written = conversations.subagents_written(cid, window)
    except UnreadableState:
        return True
    return written is not None and time.time() - written < window


def runs_behind(name: str, driver, drivers) -> bool:
    """Whether the driver session `name`, at rest, may still run something in the background."""
    if driver.agent == agents.CODEX:
        return left_running(driver)
    if drivers.runs_background(name):
        return True
    # A Claude host on older code may not log what it runs in the background. Its processes show
    # the commands, and the subagents inside it show only by the transcripts they write.
    # A current host's log is enough, and an MCP server started with `sh -c` would read as work.
    if driver.agent != agents.CLAUDE or not drivers.outdated(name):
        return False
    return subagents_wrote(name) or runs_under(drivers.root(name), driver.agent)


def ending_reason(
    pr: str, kind: str, engine: object, drivers=None, timers: bool = False
) -> str | None:
    """Returns why this session should not end without a word, or None when it may.

    A session at rest may still run something in the background, which ends with its process.
    With `timers`, a driver session that set itself a timer counts too. That is not the default,
    since a timer that already fired still counts.
    """
    name = sessions.session_name(pr, kind)
    driver = drivers.running(name) if drivers is not None else None
    why = busy_reason(pr, kind, engine, driver)
    if why is None:
        if driver is not None:
            behind = runs_behind(name, driver, drivers)
        else:
            behind = engine.exists(name) and (
                subagents_wrote(name)
                or runs_under(engine.launched(name)[1], session_agent(pr, kind))
            )
        if behind:
            why = "it still runs something in the background, which would stop"
        elif timers and driver is not None and drivers.keeps_timer(name):
            why = "it set itself a timer, which would be lost"
    if why is None:
        return None
    called = "chat" if kind == sessions.ASK_KIND else kind
    who = f"the {called} session" if kind in sessions.FIXED else f"#{pr}'s {kind} session"
    return f"{who} is busy: {why}"


def refuse_busy_replace(
    pr: str,
    kind: str,
    engine: object,
    force: bool,
    ending: str = "replace it",
    drivers=None,
    timers: bool = False,
) -> None:
    """Refuses to end this session while `ending_reason` names one, unless `force` is set.

    `ending` names what a second press does to it.
    """
    reason = None if force else ending_reason(pr, kind, engine, drivers, timers)
    if reason is None:
        return
    raise ActionError(
        f"{reason}. Press again to {ending}, or open it to see what it is doing.",
        409,
        retry=True,
        reason=reason,
    )


def refuse_busy_holders(
    pr: str, holders: list[str], replaces: bool, engine: object, drivers=None
) -> None:
    """Refuses a Converge that would park a busy session of `holders`.

    A second press ends every session in the way, so the refusal names each busy one. With
    `replaces`, that includes the converge session itself.
    """
    reasons = [r for kind in holders if (r := ending_reason(pr, kind, engine, drivers))]
    if not reasons:
        return
    own = ending_reason(pr, "converge", engine, drivers) if replaces else None
    reasons += [own] if own else []
    ending, look = "park it", "it to see what it is"
    if len(reasons) > 1:
        ending, look = "end them", "them to see what they are"
    reason = ". ".join(reasons)
    raise ActionError(
        f"{reason}. Press again to {ending} and start the converge, or open {look} doing.",
        409,
        retry=True,
        reason=reason,
    )


def refuse_replace(
    pr: str, spec: dict, engine: object, force: bool, where: Path, drivers=None
) -> None:
    """Refuses to replace the session of `spec` while it is busy, or an agent its Converge left
    behind may still edit `where`.

    `force` is as in `refuse_busy_replace` and `converge.clear_roles`. A fresh Converge ends the
    session's driver, since that has to stop before the agents left behind can be known.
    """
    refuse_busy_replace(pr, spec["kind"], engine, force, drivers=drivers)
    if spec["kind"] == "converge" and spec["fresh"] and drivers is not None:
        drivers.clear_converge(sessions.session_name(pr, "converge"), where, force)


def stacked_on(pr: str, pulls: list[dict], github: GitHubConfig | None = None) -> dict | None:
    """Returns the open pull request whose branch is this one's base, or None.

    A fork's branch only shares the name, and one that targets the trunk is never stacked.
    """
    mine = find_pull(pulls, pr)
    base = (mine or {}).get("base")
    if not base or (github and github.is_trunk(base)):
        return None
    return next(
        (
            p
            for p in pulls
            if p.get("branch") == base
            and not p.get("fork")
            and str(p.get("number")) != pr
            and str(p.get("state") or "OPEN") == "OPEN"
        ),
        None,
    )


def action_spec(action: str, actions: ActionsConfig, new: bool = False) -> dict:
    """Returns how `action` runs: a built-in `SESSION_ACTIONS` entry or a configured button.

    A configured button gets a fresh session of its own kind in the main checkout,
    so it never sits beside a converge in the branch's worktree. It may run beside
    the pull request's other sessions there. `new` starts a new conversation where the
    built-in action would resume one.
    """
    if action in SESSION_ACTIONS:
        spec = SESSION_ACTIONS[action]
        return {**spec, "fresh": True} if new else spec
    button = actions.button(action)
    if button is not None and button.run:
        raise ActionError(f"{action} runs a command, so it opens no session", 400)
    if button is not None:
        return {"kind": action, "typed": True, "fresh": True, "home": "repo"}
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
    button = actions.button(action)
    # An unread pull request is not refused here, as the branch check below covers it.
    refusal = when_refusal(button, pr, pull) if button and pull else None
    if refusal:
        raise ActionError(refusal, 409)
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


def start_picks(payload: dict, action: str) -> tuple[str, str | None, dict | None, str | None]:
    """Returns the first message, the model, the permission mode and the effort `payload` picks.

    An empty effort asks for the default level, where None picks nothing. Refused on an action
    that types its own command, and for a model or level the board does not know.
    """
    text = str(payload.get("text") or "").strip()
    asked, mode, effort = payload.get("model"), payload.get("mode"), payload.get("effort")
    fresh = payload.get("new")
    picked = text or (asked and action != "converge") or mode or fresh or effort is not None
    if picked and action not in STARTS:
        raise ActionError(f"{action} starts with its own command, so it takes no picks", 400)
    if fresh and action != "open":
        raise ActionError("only open starts a new conversation", 400)
    model = settings.work_model(asked) if action == "converge" else settings.clean_model(asked)
    if asked and model is None:
        raise ActionError(f"{asked!r} is not a model the board knows", 400)
    if effort and not efforts.known(effort):
        raise ActionError(f"{effort!r} is not an effort level the board knows", 400)
    if mode and not (isinstance(mode, dict) and all(isinstance(v, str) for v in mode.values())):
        raise ActionError("mode must be an object of strings", 400)
    return text, model, mode or None, effort


def refuse_restarting(name: str, drivers, sending: bool, label: str) -> None:
    """Refuses while session `name` restarts, naming it `label`.

    A session about to be sent a message is marked first, so a restart about to begin sees it was
    used.
    """
    if sending and drivers is not None:
        drivers.touch(name)
    if account_moves.is_moving(name) or (drivers is not None and awaits_rejoin(name, drivers)):
        raise ActionError(f"{label} is restarting, try again shortly", 409)


def picked_launch(
    pr: str,
    spec: dict,
    where: Path,
    home: Path,
    cid: str | None,
    text: str,
    model: str | None,
    mode: dict | None,
    effort: str | None,
    drivers=None,
) -> Launch:
    """Returns the launch of a pull request's session on the picks `start_picks` read.

    With `drivers`, a resumed conversation takes what is not picked from `keep_settings`. An empty
    `effort` is the agent's own level there, as in a running session, and the board's default in a
    new conversation.
    """
    plan = (pr, spec["kind"], where, spec["fresh"], home, model, cid)
    launch = plan_launch(*plan)
    if text:
        # Planned again, since each agent has its own way to call the skill `text` can start with.
        launch = plan_launch(*plan, prompt=agents.skill_call(text, launch.agent))
    if model and agents.of_model(model) != launch.agent:
        raise ActionError("that conversation cannot go on with another agent's model", 409)
    if mode:
        try:
            mode = CHECK_MODES[launch.agent](mode)
        except AgentError as exc:
            raise ActionError(str(exc), 400) from exc
    if drivers is not None and not (spec["fresh"] or cid):
        launch = keep_settings(launch, drivers)
    if effort == "" and launch.resume:
        effort = efforts.OWN
    # A resumed conversation keeps its own model, mode and effort only while none is picked.
    return replace(
        launch,
        model=model or launch.model,
        mode=mode or launch.mode,
        effort=launch.effort if effort is None else effort,
    )


def converge_launch(
    pr: str,
    action: str,
    model: str | None,
    send: str | None,
    wanted_cid: str | None,
    drivers,
) -> tuple[str | None, bool]:
    """Returns the model to launch on and whether the session must open in Agent view.

    Refuses when the built-in loop cannot run on that model, or its saved record cannot be read.
    """
    portable = False
    if action == "converge":
        cfg = getattr(drivers, "cfg", None)
        model = model or settings.converge_model(cfg and cfg.converge.model)
        portable = send in converge.COMMANDS and new_agent("converge", model) != agents.CLAUDE
        if model == agents.NEON and not portable:
            raise ActionError("Antigravity needs the built-in Converge command", 409)
        if portable:
            if drivers is None:
                raise ActionError("Converge needs the agent view for this provider", 409)
            try:
                converge.available()
            except AgentError as exc:
                raise ActionError(str(exc), 409) from exc
    elif action == "reopen-converge":
        # A Codex Converge the board never hosted opens in the view Settings chose.
        cid = wanted_cid or workflow.claude_id(pr, "converge")
        try:
            portable = agents.of_conversation(cid) == agents.ANTIGRAVITY or bool(
                converge.hosted(sessions.session_name(pr, "converge"), cid)
            )
        except AgentError as exc:
            raise ActionError(str(exc), 409) from exc
    return model, portable


# Held from the check that nothing runs a session until its launch is registered. Without it two
# starts could both pass the check, and the second would end the agent the first one started.
# Take it before `todos.changing`, never the other way round.
_launch_locks: dict[str, threading.RLock] = {}


def launch_lock(name: str) -> threading.RLock:
    return _launch_locks.setdefault(name, threading.RLock())


def session_ended(name: str, engine: object, drivers) -> bool:
    """Whether no agent runs in session `name`, in a driver or a terminal."""
    driven = drivers is not None and drivers.running(name) is not None
    return not driven and (not engine.exists(name) or engine.exited(name))


def _resume_folder(
    name: str,
    spec: dict,
    wanted_cid: str | None,
    restore: Callable[..., Path | None] | None,
    engine: object,
    drivers,
) -> Path | None:
    """Returns what `restore` answers for the conversation the action resumes, or None.

    A running session is only attached to, so it needs no folder. An earlier conversation
    replaces it.
    """
    if restore is None or spec["fresh"]:
        return None
    if not wanted_cid and not session_ended(name, engine, drivers):
        return None
    return restore(spec["kind"], cid=wanted_cid)


def _not_resumable(pr: str, kind: str, wanted_cid: str | None) -> ActionError:
    """Returns the refusal for a conversation that cannot be brought back."""
    # A waiting Codex launch is newer than the recorded conversation.
    waiting = not wanted_cid and workflow.codex_launch(pr, kind)
    cid = None if waiting else wanted_cid or workflow.claude_id(pr, kind)
    ran_in = recorded_cwd(pr, kind, cid) if cid else None
    # Google keeps an Antigravity conversation, so its folder does not decide.
    if ran_in and not ran_in.is_dir() and agents.of_conversation(cid) != agents.ANTIGRAVITY:
        return ActionError(
            f"the worktree of #{pr}'s conversation is gone, so it cannot continue. "
            "Start a new session from its card",
            409,
        )
    return PermanentRefusal("there is no saved conversation to bring back", 409)


def session_action(
    repo_root: Path,
    payload: dict,
    cwd: Path | None = None,
    engine: object | None = None,
    pulls: list[dict] | None = None,
    actions: ActionsConfig | None = None,
    drivers=None,
    prompt: str | None = None,
    restore: Callable[..., Path | None] | None = None,
    github: GitHubConfig | None = None,
) -> ActionResult:
    """Opens a pull request's Claude session, or types a command into it.

    `cwd` is the pull request's worktree when known. Without one the session
    opens in the main checkout, never `repo_root`, which may be another
    branch's worktree. A running session stays in the view it runs in, and a new
    one starts in the view Settings chose: a terminal, or a driver of `drivers`.
    `prompt` is sent when the action types no command of its own. A first message goes to
    the session either way. The picked model and mode only start one.

    `restore` takes the session's kind and an earlier conversation's `cid`, and returns the
    folder that conversation resumes in, or None to use `cwd`. It refuses a folder that no longer
    belongs to the pull request, so a caller that can resume a conversation has to pass it.
    """
    pr = pr_number(payload.get("pr"))
    action = str(payload.get("action", "open")).strip()
    actions = actions or ActionsConfig()
    spec = action_spec(action, actions, bool(payload.get("new")))
    text, model, mode, effort = start_picks(payload, action)
    send = typed_command(action, pr, actions, pulls or []) or prompt
    # A stacked pull request's base keeps moving, so it converges only once it
    # targets the trunk. Reopening a saved converge conversation stays allowed.
    if action == "converge" and pulls:
        below = stacked_on(pr, pulls, github)
        if below is not None:
            raise ActionError(
                f"#{pr} is stacked on #{below.get('number')} ({below.get('branch')}). "
                "It is converged once it targets the trunk, after that one merges.",
                409,
            )
    engine = engine if engine is not None else backends.current()
    # A session launched in the main checkout files its conversation there.
    home = todos.main_checkout(repo_root)
    if action == "merge":
        # A live session of this pull request runs the merge instead of a new one.
        # `where` only matters when a session is created, so the reused one keeps its shell.
        wanted = str(payload.get("in_kind", "")).strip()
        chosen = merge_host_kind(pr, wanted, engine, cwd, drivers)
        if chosen:
            spec = {"kind": chosen, "fresh": False}
    # Checks the named superseded conversation when one is given, not the current id.
    wanted_cid = str(payload.get("cid") or "") or None
    if wanted_cid and wanted_cid not in workflow.superseded_ids(pr, spec["kind"]):
        raise ActionError("that conversation is not one this session replaced", 409)
    name = sessions.session_name(pr, spec["kind"])
    cwd = _resume_folder(name, spec, wanted_cid, restore, engine, drivers) or cwd
    at_home = spec.get("home") == "repo"
    where = home if at_home or not (cwd and cwd.is_dir()) else cwd
    # A second session in the same worktree would be a second writer. `merge`
    # is exempt because it redirects into the live session instead.
    holders = (
        [] if action == "merge" else worktree_holders(pr, spec["kind"], engine, where, cwd, drivers)
    )
    if holders and spec["kind"] == "converge":
        # A converge parks the sessions in its way, since it is the next step
        # for that branch. A holder's own request is its consent to end.
        asker = str(payload.get("from") or "")
        if not payload.get("force"):
            asked = [h for h in holders if asker != sessions.session_name(pr, h)]
            replaces = spec["fresh"] or bool(payload.get("cid"))
            refuse_busy_holders(pr, asked, replaces, engine, drivers)
    elif holders:
        raise ActionError(
            f"#{pr}'s {holders[0]} session is already in that worktree. Open it rather than "
            "starting a second Claude beside it, or park it first.",
            409,
        )

    must_resume = action in REOPEN_ACTIONS or (
        action == "open"
        and not spec["fresh"]
        and bool(payload.get("resume"))
        and session_ended(name, engine, drivers)
    )
    if must_resume and not resumable_conversation(pr, spec["kind"], where, home, wanted_cid):
        raise _not_resumable(pr, spec["kind"], wanted_cid)
    if spec.get("needs_worktree") and not (cwd and cwd.is_dir()):
        raise PermanentRefusal(
            "converge needs the branch's worktree and this pull request has none — "
            "it will not create one",
            409,
        )

    with launch_lock(name):
        # During an account move the session's name is briefly gone, so opening it
        # would create a duplicate.
        refuse_restarting(name, drivers, bool(send or text), f"#{pr}'s session")
        replacing = spec["fresh"] or bool(wanted_cid)
        model, portable = converge_launch(pr, action, model, send, wanted_cid, drivers)
        driven = opens_in_driver(name, replacing, engine, drivers, require_driver=portable)
        if not driven:
            refuse_without_terminals(engine)
        # A terminal session whose process ended does not count. `ensure` relaunches it on the
        # picks.
        running = not replacing and (
            drivers.running(name) is not None
            if driven
            else engine.exists(name) and not engine.exited(name)
        )
        paste = False
        if running:
            # The session already runs, so the first message is a message to it.
            paste = bool(text)
            send, text, model, mode, effort = text or send, "", None, None, None
        launch = None
        if not driven or replacing or drivers.running(name) is None:
            keep = drivers if driven else None
            picks = (model, mode, effort)
            launch = picked_launch(pr, spec, where, home, wanted_cid, text, *picks, keep)
        line = "" if driven else _terminal_line(launch)
        try:
            if replacing:
                refuse_replace(pr, spec, engine, bool(payload.get("force")), where, drivers)
            # Parked only once nothing can refuse.
            park_sessions(engine, lambda s: s.pr == pr and s.kind in holders, drivers)
            if driven:
                base = (find_pull(pulls or [], pr) or {}).get("base")
                _open_in_driver(name, launch, wanted_cid, send, engine, drivers, base)
            else:
                if replacing and drivers is not None:
                    drivers.end(name)
                name, send = _open_in_terminal(
                    pr,
                    spec["kind"],
                    launch.cwd,
                    line,
                    launch.record,
                    replacing,
                    wanted_cid,
                    send,
                    engine,
                    paste,
                )
        except sessions.SessionError as exc:
            raise ActionError(f"the session could not be prepared: {exc}", 409) from exc
        except converge.RolesLeft as exc:
            press = f"{exc} Press again to start a new one anyway."
            raise ActionError(press, 409, retry=True, reason=str(exc)) from exc
        except AgentError as exc:
            raise ActionError(f"the session could not be prepared: {exc}", 409) from exc

    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"{action} on #{pr}",
        command=[name, send or text or "(attach only)"],
    )


# Held while a converge session is asked again, so two clicks never send the prompt twice.
_ASKING_AGAIN = threading.Lock()


def ask_converge_again(
    repo_root: Path,
    payload: dict,
    text: str,
    answered_text: str,
    cwd: Path | None = None,
    engine: object | None = None,
    pulls: list[dict] | None = None,
    actions: ActionsConfig | None = None,
    drivers=None,
    restore: Callable[..., Path | None] | None = None,
) -> ActionResult:
    """Has a pull request's converge session ask again the question its run stopped on.

    Sends `text` to the session, or `answered_text` when its event log shows the question
    answered since the stop. Brings its conversation back first when it ended. Sends nothing
    to a session already asking, and refuses one that is busy, so a second click or another
    window never types the prompt twice. `force` in `payload` ends busy sessions in
    the way of the converge, never the converge itself.
    """
    pr = pr_number(payload.get("pr"))
    run = (find_pull(pulls or [], pr) or {}).get("pr_run") or {}
    if run.get("stop") != "needs-input" or run.get("running") or run.get("moved"):
        raise ActionError(f"#{pr}'s converge run no longer waits on a question", 409)
    engine = engine if engine is not None else backends.current()
    name = sessions.session_name(pr, "converge")
    if not _ASKING_AGAIN.acquire(blocking=False):
        raise ActionError(f"#{pr}'s converge is being asked again already", 409)
    try:
        if asks_already(pr, engine, drivers):
            return ActionResult(
                ok=True,
                exit_code=0,
                message=f"#{pr}'s converge already asks",
                command=[name, "(attach only)"],
            )
        at = run.get("at")
        answered = at is not None and answered_since(name, at)
        result = session_action(
            repo_root,
            {"pr": pr, "action": "reopen-converge", "force": bool(payload.get("force"))},
            cwd=cwd,
            engine=engine,
            pulls=pulls,
            actions=actions,
            drivers=drivers,
            prompt=answered_text if answered else text,
            restore=restore,
        )
        # The poll then leaves this stop alone, as it does one a restart asked again.
        with contextlib.suppress(UnreadableState):
            workflow.set_reasked(pr, at)
        does = "carries on with your answer" if answered else "asks its question again"
        return replace(result, message=f"#{pr}'s converge {does}")
    finally:
        _ASKING_AGAIN.release()


def asks_already(pr: str, engine: object, drivers=None) -> bool:
    """Whether the converge session of `pr` waits on a choice now. False when it rests or ended.

    Raises `ActionError` for a session that is busy, since a prompt would land in its turn.
    """
    name = sessions.session_name(pr, "converge")
    driver = drivers.running(name) if drivers is not None else None
    if driver is not None:
        state = converge.session_state(driver)
        if state in attention.DRIVER_CHOOSING:
            return True
        if state in BUSY_STATES:
            raise ActionError(f"#{pr}'s converge cannot be asked now: {BUSY_STATES[state]}", 409)
        return False
    if not engine.exists(name) or engine.exited(name):
        return False
    agent = session_agent(pr, "converge")
    screen = engine.screen(name)
    if attention.choosing(screen, agent):
        return True
    ready, why = attention.ready_for_a_prompt(screen, agent)
    if not ready:
        raise ActionError(f"#{pr}'s converge cannot be asked now: {why}", 409)
    return False


def refuse_without_terminals(engine: object) -> None:
    """Refuses a terminal launch on a machine without zmx. The agent view needs no zmx."""
    if not engine.available():
        raise ActionError("zmx is not installed, so the board cannot hold sessions", 409)


def awaits_rejoin(name: str, drivers) -> bool:
    """Whether the board has yet to rejoin the session `name` after it started.

    `reattach_all` would join the conversation beside a process started now.
    """
    return drivers.rejoining(name) and drivers.running(name) is None


def refuse_rejoining(match, drivers) -> None:
    """Refuses while the board has yet to rejoin a session `match` selects."""
    if drivers is not None and any(match(s) for s in drivers.unjoined()):
        raise ActionError("the session is restarting, try again shortly", 409)


def opens_in_driver(
    name: str, replacing: bool, engine: object, drivers, *, require_driver: bool = False
) -> bool:
    """Whether a session action on `name` goes to a driver rather than a terminal.

    A running session stays in the view it runs in, and a new one starts in the view
    Settings chose unless its agent needs a driver. Refuses a session the board has yet to
    rejoin.
    """
    if drivers is None:
        return False
    if awaits_rejoin(name, drivers):
        raise ActionError("the session is restarting, try again shortly", 409)
    if not replacing and drivers.running(name) is not None:
        return True
    if not replacing and engine.exists(name):
        return False
    return require_driver or settings.session_view() == "agent"


def _open_in_driver(
    name: str,
    launch,
    wanted_cid: str | None,
    send: str | None,
    engine,
    drivers,
    base: str | None = None,
) -> None:
    """Starts `launch` through a driver, then sends `send` to the session once its agent runs.

    A `launch` of None leaves the driver that runs `name` as it is. `base` is the pull
    request's base branch, which a board-hosted Converge holds its agent to.
    """
    if launch is None:
        if send:
            send_to_driver(drivers.running(name), send)
        return

    def started(driver) -> None:
        if wanted_cid:
            workflow.set_claude_id(launch.pr, launch.kind, wanted_cid)
        if send in converge.COMMANDS and converge.of(driver):
            driver.converge.launch(base)
        elif send:
            send_to_driver(driver, send)

    # One view per session: a terminal it ran in before ends first.
    if engine.exists(name):
        engine.kill(name)
    launch_driver(drivers, launch, started)


def _open_in_terminal(
    pr: str,
    kind: str,
    where: Path,
    command: str,
    record,
    replacing: bool,
    wanted_cid: str | None,
    send: str | None,
    engine: object,
    paste: bool = False,
) -> tuple[str, str | None]:
    """Opens the session in a terminal, sends it `send`, and returns its name and what was sent.

    A command is typed. `paste` is for a person's message, whose newlines must not each submit.
    Raises `ActionError` when the pasted message did not arrive.
    """
    if replacing:
        # Restart rather than ensure, which would attach to the running conversation.
        name = engine.restart(pr, where, command, kind)
        started = True
        if wanted_cid:
            workflow.set_claude_id(pr, kind, wanted_cid)
    else:
        # `ensure` relaunches an idle session so Claude reprints at this
        # terminal's size. A busy session or a drafted prompt is attached instead.
        name, started = engine.ensure(pr, where, command, kind)
    if started:
        mark_fresh(name)
        record_launch(record)
    if send:
        # Both agents read the same skills, and each calls one its own way. Read after
        # the launch, since an attached session keeps the agent it already runs.
        send = agents.skill_call(send, session_agent(pr, kind))
        # Keystrokes sent before Claude draws its prompt are dropped.
        if started:
            engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
        if not paste:
            engine.send(name, send)
        elif not engine.send_prompt(name, send):
            raise ActionError("the message did not reach the session", 409)
    return name, send


# Two replies to an ended session must not both reopen it, since the second would end the
# agent the first one started. Restoring the worktree can hold a lock for minutes.
_view_locks: dict[str, threading.Lock] = {}


def _view_lock(name: str) -> threading.Lock:
    return _view_locks.setdefault(name, threading.Lock())


def switch_view(
    repo_root: Path,
    name: str,
    view: str,
    engine: object,
    drivers,
    force: bool = False,
    restart: bool = False,
    restore: Callable[[], object] | None = None,
    tree: Path | None = None,
) -> None:
    """Moves the session `name` to `view`, `terminal` or `agent`, on the same conversation.

    A conversation runs in one view at a time. The other view's process ends, and is waited
    for, before the conversation resumes in `view`. A session already in `view` is left as it
    is, unless `restart` asks for a new process there, which runs the board's current code. A
    busy session is refused unless `force` is set, and so is a move into a worktree another
    session of the pull request works in, before anything is ended.

    `restore` brings back the worktree of the conversation, and refuses one that no longer belongs
    to the pull request. It is called when no agent runs the session or its folder is gone, so a
    running session that still has its folder moves without it. `tree` is where the pull
    request's branch was checked out before that, if anywhere.
    Refused when something else started the session meanwhile.
    """
    if view not in settings.SESSION_VIEWS:
        raise ActionError(f"there is no {view!r} view", 400)
    parsed = sessions.parse_name(name)
    if parsed is None or parsed[1] in TERMINAL_ONLY:
        raise ActionError(f"{name} runs only in a terminal", 409)
    pr, kind = parsed
    if kind == sessions.QUESTION_KIND:
        raise ActionError("Questions stay in Chat", 409)
    with _view_lock(name):
        driver = drivers.running(name)
        in_terminal = driver is None and engine.exists(name)
        already = (view == "agent" and driver is not None) or (view == "terminal" and in_terminal)
        if already and not restart:
            return
        if account_moves.is_moving(name) or awaits_rejoin(name, drivers):
            raise ActionError("the session is restarting, try again shortly", 409)
        if view == "terminal":
            refuse_without_terminals(engine)
        ending = "restart it" if restart else "move it"
        refuse_busy_replace(pr, kind, engine, force, ending=ending, drivers=drivers, timers=True)
        had_terminal = engine.exists(name)
        if restore is not None:
            where = _ran_in(name, engine, drivers)
            if session_ended(name, engine, drivers) or (where is not None and not where.is_dir()):
                restore()
        # `restore` can take minutes, so it runs outside this lock, which every start takes.
        with launch_lock(name):
            started = driver is None and drivers.running(name) is not None
            if started or (not had_terminal and engine.exists(name)):
                raise ActionError("the session was started meanwhile, try again", 409)
            refuse_busy_replace(
                pr, kind, engine, force, ending=ending, drivers=drivers, timers=True
            )
            launch = resume_launch(repo_root, pr, kind, engine, drivers)
            home = todos.main_checkout(repo_root)
            # A pull request without a worktree runs its sessions in the main checkout too, so
            # only `tree` tells whether that one has the branch.
            own = tree if launch.cwd.resolve() == home.resolve() else launch.cwd
            holders = worktree_holders(pr, kind, engine, launch.cwd, own, drivers)
            if holders:
                raise ActionError(
                    f"#{pr}'s {', '.join(holders)} session works in that worktree, "
                    "so this one stays where it is",
                    409,
                )
            reopen(launch, view, engine, drivers)
            if kind == sessions.WORK_KIND:
                todos.mark_unparked(pr)


def _ran_in(name: str, engine: object, drivers) -> Path | None:
    """Returns the folder the session `name` runs in, or ran in last, or None when unknown."""
    if drivers.running(name) is None and engine.exists(name):
        return engine.launched(name)[0]
    # A driver's saved directory outlives its process, so an exited driver still resumes there.
    return drivers.launched(name)


def resume_launch(repo_root: Path, pr: str, kind: str, engine: object, drivers) -> Launch:
    """Returns the launch that resumes the conversation of a session in the folder it ran in.

    A session the agent view runs, or ran last, keeps what `keep_settings` says. One in a terminal
    keeps the model its Claude runs with until a reply names one. Refused when the session has no
    conversation to resume yet.
    """
    name = sessions.session_name(pr, kind)
    home = todos.main_checkout(repo_root)
    in_terminal = drivers.running(name) is None and engine.exists(name)
    # A driver's saved directory outlives its process, so an exited driver still resumes there.
    where, root = engine.launched(name) if in_terminal else (drivers.launched(name), None)
    launch = plan_launch(pr, kind, where or home, False, home, brief=_brief(kind))
    # A launch on any other id would start a new conversation rather than move this one.
    if not launch.conversation or launch.conversation != workflow.claude_id(pr, kind):
        raise ActionError("that session has no conversation to move yet", 409)
    if not in_terminal:
        return keep_settings(launch, drivers)
    if launch.agent == agents.CLAUDE and not _answered(launch):
        running, _ = account_moves.agent_under(account_moves.process_table() or [], root)
        if running:
            # No flag stands for Claude's own default, which the job's model must not replace.
            return replace(launch, model=account_moves.flag_of(running["command"], "--model"))
    return launch


def _answered(launch: Launch) -> bool:
    """Whether a reply in the Claude conversation of `launch` names its model."""
    transcript = _conversation_path(launch.cwd, launch.conversation)
    return account_moves.conversation_model(transcript)[0] is not None


def keep_settings(launch: Launch, drivers, asked: str | None = None) -> Launch:
    """Returns `launch` with the permission mode its conversation last had in the agent view, and
    with a picked model or effort that has not replied yet.

    A Claude conversation without a reply also keeps the model it started on, unless `launch` is
    on the model the caller `asked` for.

    A picked effort that is the agent's own level becomes `efforts.OWN`. A session that ended keeps
    no mode that never asks, since prompts may be on by now.
    """
    name = sessions.session_name(launch.pr, launch.kind)
    try:
        meta = load_meta(name)
    except AgentError as exc:
        raise ActionError(str(exc), 409) from exc
    if meta.get("conversation") != launch.conversation:
        return launch
    model = launch.model
    if meta.get("model_picked") or (
        "model" in meta
        and not (asked and asked == model)
        and launch.agent == agents.CLAUDE
        # Claude writes no transcript before the first message, so a running session may not resume.
        and (launch.resume or drivers.running(name) is not None)
        and not _answered(launch)
    ):
        # A saved None stands for Claude's own default, which the job's model must not replace.
        model = meta.get("model")
    effort = (meta.get("effort") or efforts.OWN) if meta.get("effort_picked") else launch.effort
    mode = meta.get("mode")
    if mode and never_asks(mode) and drivers.running(name) is None:
        # Without a mode of its own, the launch follows the prompts setting.
        mode = None
    return replace(launch, model=model, effort=effort, mode=mode)


def reopen(launch: Launch, view: str, engine: object, drivers) -> Starting | None:
    """Ends whatever runs the session of `launch`, waits for it to be gone, then starts `launch`
    in `view`. The new process starts on the account in use now.

    Returns the starting driver in the agent view, and None in a terminal.
    """
    if view == "terminal" and launch.agent == agents.ANTIGRAVITY:
        raise ActionError("Google Antigravity runs in Agent view only", 409)
    name = sessions.session_name(launch.pr, launch.kind)
    # Only the agent view hears the line that starts or resumes a board-hosted run.
    if view == "terminal" and launch.agent == agents.CODEX:
        try:
            hosted = converge.hosted(name, launch.conversation)
        except AgentError as exc:
            raise ActionError(str(exc), 409) from exc
        if hosted:
            raise ActionError("This Converge runs in Agent view only", 409)
    try:
        end_and_wait(engine, name, drivers)
        if view == "agent":
            return launch_driver(drivers, launch)
        else:
            command = _terminal_line(launch)
            _open_in_terminal(
                launch.pr,
                launch.kind,
                launch.cwd,
                command,
                launch.record,
                False,
                None,
                None,
                engine,
            )
            return None
    except (sessions.SessionError, AgentError) as exc:
        raise ActionError(f"the session could not be moved: {exc}", 409) from exc


def send_to_driver(driver, text: str, steer: bool = True) -> dict | None:
    """Sends `text` to a driver session, added to the running turn when one runs.

    Without `steer` it only ever starts a turn, and the driver refuses it while one runs.
    """
    if driver is None:
        raise ActionError("the session ended before the command could reach it", 409)
    if isinstance(driver, Starting):
        driver = driver.started()
    return deliver(driver, text) if steer else driver.send(text)


def park_sessions(engine: object, match, drivers=None) -> list[str]:
    """Ends the live sessions `match` selects, and returns their names.

    Only the process ends. The conversation id is kept, so the next open resumes it.
    Refuses while the board has yet to rejoin a session `match` selects.
    """
    refuse_rejoining(match, drivers)
    held = [s.name for s in live_sessions(engine, drivers) if match(s)]
    for name in held:
        end_session(engine, name, drivers)
    return held


def end_session(engine: object, name: str, drivers=None) -> None:
    """Ends the session `name` in whichever view runs it.

    A driver that cannot be stopped raises `SessionError`, as a terminal that cannot be killed does.
    """
    try:
        # A terminal left under the name would show as the session once the driver is gone.
        if drivers is not None and drivers.end(name) and not engine.exists(name):
            return
    except AgentError as exc:
        raise sessions.SessionError(str(exc)) from exc
    engine.kill(name)


def end_and_wait(engine: object, name: str, drivers=None) -> None:
    """Ends the session `name` and returns once another process can resume its conversation.

    Raises `SessionError` or `AgentError` when it cannot be ended.
    """
    if drivers is not None:
        drivers.end(name, hand_over=True)
    # Also a terminal left under the name of a conversation the driver ran.
    if engine.exists(name):
        engine.kill_and_wait(name)


def dismiss_sessions(
    engine: object,
    number: str,
    title: str,
    branch: str | None,
    held: list | None = None,
    drivers=None,
) -> list[str]:
    """Ends a merged or closed pull request's sessions and files it in the trash.

    `branch` is the local one, from `local_branch`, since a restore looks for its worktree.
    Ends `held`, or every live session of the pull request when None. Returns the names ended.
    The kinds are recorded before the kill, so a restore can reopen them. With nothing to end,
    the trash entry already filed for the pull request keeps its kinds and branch. Raises
    `UnreadableState` before ending anything when the trash cannot be read. Refuses while the board
    has yet to rejoin a session of the pull request.
    """
    refuse_rejoining(lambda s: s.pr == number, drivers)
    if held is None:
        held = [s for s in live_sessions(engine, drivers) if s.pr == number]
    kinds = [s.kind for s in held if s.kind in RESUMABLE_KINDS]
    if not held:
        filed = next((e for e in workflow.recently_dismissed() if str(e.get("pr")) == number), {})
        kinds = list(filed.get("kinds") or [])
        branch = branch or filed.get("branch")
    workflow.remember_dismissed(number, title, kinds, branch=branch)
    for sess in held:
        end_session(engine, sess.name, drivers)
    return [s.name for s in held]
