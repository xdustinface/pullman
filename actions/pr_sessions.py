"""The sessions a pull request's buttons open, and parking them."""

from __future__ import annotations

from pathlib import Path

import account_moves
import attention
import backends
import sessions
import todos
import workflow
from actions.claude import CLAUDE_BOOT_TIMEOUT, _claude_command, mark_fresh, resumable_conversation
from actions.common import ActionError, ActionResult, pr_number
from config import ActionsConfig, expand, template_fields
from model import find_pull

# What each button does in the pull request's session. A `typed` action types
# the command `[actions]` names for it, and is refused when there is none.
# `open` types nothing: it is the session itself that was asked for.
#
# `review` is the one that replaces rather than resumes. A second review has to
# judge the current diff, and it cannot do that from a conversation that already
# holds the last review's findings. `fix` then lands in that same review session
# on purpose, because a fix acts on what the review found earlier in the
# conversation — put it anywhere else and it has nothing to work from.
SESSION_ACTIONS = {
    "open": {"kind": "main", "fresh": False},
    "review": {"kind": "review", "typed": True, "fresh": True},
    "fix": {"kind": "review", "typed": True, "fresh": False},
    # The review-and-fix loop. It runs in its own session (interaction happens
    # there — escalations ask real questions), always in the branch's worktree:
    # /converge will not create one, and running it in the main checkout would
    # converge whatever branch happens to be checked out there.
    "converge": {"kind": "converge", "typed": True, "fresh": True, "needs_worktree": True},
    "rebase": {"kind": "main", "typed": True, "fresh": False},
    # Merge runs the /merge skill — merge, worktree teardown, branch deletion —
    # not a bare `gh pr merge`. Its session lives in the main checkout rather
    # than the pull request's worktree, because tearing down the directory you
    # are standing in is exactly the kind of thing /merge does.
    "merge": {"kind": "merge", "typed": True, "fresh": True, "home": "repo"},
    # Bringing a reclaimed session back: `open`, but for a kind other than
    # `main`. Nothing is sent and no id is minted, so the conversation reopens
    # where it stopped instead of being replaced. `review` and `converge` are
    # exactly the two whose own buttons mint a fresh id, which is what otherwise
    # leaves a finished conversation on disk with no way back to it — its output
    # is kept and readable, but there is no way to ask it anything.
    "reopen-review": {"kind": "review", "fresh": False},
    "reopen-converge": {"kind": "converge", "fresh": False, "needs_worktree": True},
}


# The actions above that only ever reopen. They must refuse when there is
# nothing to reopen, rather than quietly minting an id and opening an empty
# session: a button called "Bring back" that starts a blank conversation is
# worse than no button, because the output it appeared beside is still on screen.
REOPEN_ACTIONS = ("reopen-review", "reopen-converge")


# Every kind whose conversation is worth offering back, which is not the same
# list. `main` has no reopen action because its own button already resumes
# rather than replacing — but the page still has to be told the conversation is
# there, or it says nothing has been started for this pull request "yet" over a
# session that only needs opening.
RESUMABLE_KINDS = ("main", "review", "converge")


# Which live session a merge is typed into, best first. The reviewing kinds lead
# because /merge can lean on what that conversation already read; `main` is the
# general session and last. A `merge` session of its own is not here: reusing one
# is what the ordinary path already does.
MERGE_HOSTS = ("converge", "review", "main")


def merge_host_kind(pr: str, wanted: str, engine: object) -> str | None:
    """The kind of live session to merge in, or None to open a merge session.

    `wanted` is the kind the board has on screen, which is the honest answer to
    "the open session" whenever there is more than one — the order below is only
    the fallback for a caller that did not say. It is checked against what is
    actually live rather than trusted, so a stale page cannot type /merge into a
    session that is not there.
    """
    live = live_kinds(pr, engine)
    if wanted in live:
        return wanted
    return next((kind for kind in MERGE_HOSTS if kind in live), None)


def live_kinds(pr: str, engine: object) -> set[str]:
    """The session kinds live for this pull request.

    Work sessions are excluded because their id is a todo id and never a pull
    request number, so one can only ever be another pull request's by accident
    of matching text.
    """
    return {s.kind for s in engine.live() if s.pr == pr and s.kind != sessions.WORK_KIND}


def worktree_holder(pr: str, kind: str, engine: object, where: Path) -> str | None:
    """The kind of a different session already standing in `where`, this pull request's tree.

    Every kind but `merge` opens in the branch's own worktree, so two kinds is
    two Claudes in one directory — each with a fixer that commits and a prologue
    that rebases and force-pushes. Measured once at three sessions writing or
    waiting in one tree inside nine hours.

    The same kind is not a collision: that is the session itself, and opening it
    attaches rather than adding a writer. Nor is one standing somewhere else,
    such as a main session opened before the branch had a worktree, which held
    the converge off a tree it was never in. A session whose directory cannot
    be read is counted, since a second writer is the worse mistake.
    """
    target = where.resolve()
    for other in sorted(live_kinds(pr, engine)):
        if other == kind:
            continue
        launched, _ = engine.launched(sessions.session_name(pr, other))
        if launched is None or launched.resolve() == target:
            return other
    return None


def refuse_busy_replace(pr: str, kind: str, engine: object, force: bool) -> None:
    """Refuse to replace this session while it is in the middle of something.

    A fresh review or converge is a replacement, not a resume, and the replacing
    is the point — a second `/check` carrying the first one's conversation
    answers about its findings rather than the current diff. So an idle session
    is still replaced silently, and re-review keeps its single press.

    What must not happen silently is the other case: a run that has been working
    for forty minutes ended by a second press of the button that started it,
    with no prompt and its conversation orphaned under an id the replacement has
    already overwritten.

    `ready_for_a_prompt` is the gate rather than `waiting_for_a_human`, because
    both of its refusals cost something here — mid-turn destroys running work,
    and a menu awaiting a choice destroys a decision somebody still has to make.
    Its failure modes point the right way for a destructive action too: an empty
    or unreadable screen, and a session still booting, all read as busy and
    refuse rather than replace.

    A session that does not exist is not a replacement at all, so the first press
    on a pull request is never refused.
    """
    if force:
        return
    name = sessions.session_name(pr, kind)
    if not engine.exists(name):
        return
    ok, why = attention.ready_for_a_prompt(engine.screen(name))
    if ok:
        return
    raise ActionError(
        f"#{pr}'s {kind} session is busy: {why}. Press again to replace it, "
        "or open it to see what it is doing.",
        409,
        retry=True,
    )


def stacked_on(pr: str, pulls: list[dict]) -> dict | None:
    """The open pull request this one is stacked on, if its base is that one's branch.

    Read off the open set rather than a trunk name: a base that is some other
    open pull request's head is stacked whatever the repository calls its trunk,
    and once that pull request merges, GitHub retargets this one onto the trunk
    and it stops answering here with nothing else to update.
    """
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


def typed_command(action: str, pr: str, actions: ActionsConfig, pulls: list[dict]) -> str | None:
    """The text a typed action sends for this pull request, or None for an untyped one.

    Refused when `[actions]` names no command for it, before anything runs, and
    when the command names a branch the board has not read for this pull request.
    """
    if not SESSION_ACTIONS[action].get("typed"):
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
    """Open a pull request's Claude session, or type a command into it.

    `cwd` is the pull request's own worktree when the board knows of one, and it
    matters more than it looks: a session opened in the wrong tree would have
    `/rebase` rebase whichever branch happens to be checked out there, and
    `/check` read a diff belonging to something else. Falling back to the main
    checkout is the honest default — wrong branch, but not a *different* branch's
    work. Never `repo_root` itself, which is wherever the board was started: run
    from a feature worktree, that is exactly a different branch's work.
    """
    pr = pr_number(payload.get("pr"))
    action = str(payload.get("action", "open")).strip()
    if action not in SESSION_ACTIONS:
        raise ActionError(f"action must be one of {', '.join(SESSION_ACTIONS)}")

    spec = SESSION_ACTIONS[action]
    send = typed_command(action, pr, actions or ActionsConfig(), pulls or [])
    # A stacked pull request is converged once it targets the trunk, never before.
    # Its base keeps changing under it while the pull request below is reviewed
    # and fixed, so a verdict and a gate drawn against it go stale unnoticed, a
    # fix can land in the wrong pull request, and the rebase onto the trunk after
    # the one below merges voids every cycle spent here anyway. Reopening a saved
    # converge conversation is the operator's own call and stays allowed.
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
    # The other place a conversation for this pull request can be filed. A `/pr`
    # run launches in the main checkout and works in the worktree from there, so
    # the transcript belongs to the checkout even though the work does not.
    home = todos.main_checkout(repo_root)
    if action == "merge":
        # A session that already holds this pull request runs the merge, rather
        # than a third Claude opening beside it. /merge even falls back to "the
        # PR /check reviewed in this conversation", so the one already looking
        # at it is the right place. Safe because the session exists: `cwd` and
        # `home` only choose where a session is *created*, so reusing one types
        # into the shell it already has, and /merge tears the worktree down as
        # its final chained act, after everything needing that shell has run.
        #
        # Only `review` was considered here, which stopped matching how the
        # board is used: review runs under /converge now, so the open session is
        # a converge one and every merge opened a third session next to it.
        chosen = merge_host_kind(pr, str(payload.get("in_kind", "")).strip(), engine)
        if chosen:
            spec = {"kind": chosen, "fresh": False}
    at_home = spec.get("home") == "repo"
    where = home if at_home or not (cwd and cwd.is_dir()) else cwd
    if action != "merge":
        # Every other action opens in the branch's own worktree, so a live
        # session of another kind there is a second writer rather than a second
        # window. `merge` is exempt above because it asks the same question and
        # answers it better: its command is a one-shot any holder can run, so it
        # redirects into that session instead of refusing. A converge or a check
        # each drive their own loop, and typing one into a session running the
        # other stacks two loops in one conversation.
        holder = worktree_holder(pr, spec["kind"], engine, where)
        if holder is not None:
            raise ActionError(
                f"#{pr}'s {holder} session is already in that worktree. Open it rather than "
                "starting a second Claude beside it, or park it first.",
                409,
            )
    if spec.get("needs_worktree") and not (cwd and cwd.is_dir()):
        raise ActionError(
            "converge needs the branch's worktree and this pull request has none — "
            "it will not create one",
            409,
        )

    # Asked about the conversation this is actually reopening, which is the
    # named one when a superseded id was given: the current id may well have no
    # transcript, and refusing on its absence would hide the older one behind it.
    wanted_cid = str(payload.get("cid") or "") or None
    if wanted_cid and wanted_cid not in workflow.superseded_ids(pr, spec["kind"]):
        raise ActionError("that conversation is not one this session replaced", 409)
    if action in REOPEN_ACTIONS and not resumable_conversation(
        pr, spec["kind"], where, home, wanted_cid
    ):
        raise ActionError("there is no saved conversation to bring back", 409)

    # `where` can move here: a conversation filed under the main checkout has to
    # be resumed from there, or Claude finds nothing and opens an empty one.
    # Asked before anything touches the session. While it is being restarted its
    # name is briefly gone, so opening it then would create a second one under
    # the same name, and anything typed would land in a Claude being replaced.
    if account_moves.is_moving(sessions.session_name(pr, spec["kind"])):
        raise ActionError(
            f"#{pr}'s session is restarting on the new account — try again shortly", 409
        )
    command, where = _claude_command(pr, spec["kind"], where, spec["fresh"], home, cid=wanted_cid)
    try:
        if spec["fresh"] or wanted_cid:
            refuse_busy_replace(pr, spec["kind"], engine, bool(payload.get("force")))
            # The recorded verdict describes the review being replaced, so it
            # goes before the new one starts — a queue still coloured by the
            # old review while a new one runs would be answering the wrong
            # question.
            if spec["fresh"]:
                workflow.clear_review(pr)
            # Bringing an earlier conversation back replaces the session too.
            # Ensuring it instead attached to whichever conversation was
            # running, so the button reopened the current one every time.
            name = engine.restart(pr, where, command, spec["kind"])
            started = True
            if wanted_cid:
                workflow.set_claude_id(pr, spec["kind"], wanted_cid)
        else:
            # Opening an idle session relaunches it on its own conversation,
            # which is what resuming in iTerm does and the only thing that
            # makes the visible screen right: Claude reprints the whole run at
            # this terminal's size. A working session, a drafted prompt or a
            # queued message is attached instead — the relaunch would eat them.
            name, started = engine.ensure(pr, where, command, spec["kind"])
        if started:
            # A just-launched pane reprints its conversation from the top, so
            # the terminal must not also be handed a rendered transcript.
            mark_fresh(name)
        if send:
            # Claude has to have drawn its prompt before it can be typed into.
            # Keystrokes sent to a program still starting up are dropped, which
            # showed up as a command sitting in the input with its Enter lost.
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
    """End the live sessions `match` selects, and report what was ended.

    Parking is the opposite of removing: it closes the window, never the work.
    The board mints a conversation id for every session it opens and remembers
    it, so a killed Claude is resumed by the next open rather than started
    empty — which is what makes this safe to offer as a button rather than as
    a thing the operator does with a heavy heart.

    Nothing else is written. The card, its prompt, its pin, its verdict and its
    conversation id all belong to records this does not touch, so the only
    difference afterwards is that no process is holding memory.
    """
    names = [s.name for s in engine.live() if match(s)]
    for name in names:
        engine.kill(name)
    return names
