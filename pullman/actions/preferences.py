"""Preferences set on the page: the session model and effort, prompts, session view, build lanes,
editor, look, shortcuts, and what each tab shows."""

from __future__ import annotations

from pathlib import Path

from .. import efforts, hosting, lanes, settings, todos
from .claude import _chosen_model
from .common import ActionError, ActionResult


def settings_action(
    payload: dict, pool: object = None, *, labels: dict[str, str] | None = None
) -> ActionResult:
    """Changes one preference, named by the payload's key. Every repo shares some of them.

    An effort sent along with a model is stored with it, so an Undo can restore both.

    A model, effort or prompt mode reaches only sessions started afterwards. A lower
    lane count stops only the builds the request names by lane. Any other busy
    lane is taken once its build finishes.
    """
    if "personal" in payload:
        try:
            settings.set_personal(payload.get("scope"), payload["personal"])
        except ValueError as exc:
            raise ActionError(str(exc)) from exc
        return ActionResult(True, 0, "Preference saved", [])
    if "lanes" in payload:
        return _lanes_action(payload, pool)
    if "prompts" in payload:
        return _prompts_action(payload)
    if "session_view" in payload:
        return _session_view_action(payload)
    if "editor" in payload:
        return _editor_action(payload)
    if "mode" in payload:
        return _mode_action(payload)
    if "palette" in payload:
        return _palette_action(payload)
    if "keys" in payload:
        return _keys_action(payload)
    if "work_view" in payload:
        return _work_view_action(payload)
    if "queue_view" in payload:
        return _queue_view_action(payload)
    if "categories" in payload:
        return _categories_action(payload)
    if "filing" in payload:
        return _filing_action(payload)
    if "coordinator_merge" in payload:
        return _coordinator_merge_action(payload)
    if "model" not in payload:
        if "effort" in payload:
            return _effort_action(payload)
        raise ActionError("nothing to set")
    wanted = payload.get("model")
    # Empty means "no preference". Any other unknown value is refused, not stored as empty.
    if wanted and not settings.clean_model(wanted):
        raise ActionError(f"{wanted!r} is not a model the board can launch")
    picked = _picked_effort(payload)
    chosen = settings.set_model(wanted)
    label = settings.model_label(chosen, labels) if chosen else f"your {settings.default_label()}"
    said = f"new sessions will run on {label}"
    if "effort" in payload:
        settings.set_effort(picked)
        return ActionResult(True, 0, said, [])
    level, known = settings.effort(), efforts.listed(_chosen_model(None))
    # A model not listed yet can still take the level, and every launch checks it again.
    if level and known is not None and level not in known:
        settings.set_effort(None)
        said += f", which has no {level} effort, so the level is back on the default"
    return ActionResult(True, 0, said, [])


def _picked_effort(payload: dict) -> str | None:
    """Returns the effort level `payload` names, one that any listed model takes, or None.

    Every launch checks the level against its own model, so one that lacks it starts without it.
    """
    wanted = payload.get("effort") or None
    if wanted and not efforts.known(wanted):
        raise ActionError(f"{wanted!r} is not an effort level the board knows")
    return wanted


def _effort_action(payload: dict) -> ActionResult:
    """Picks the effort level sessions start at."""
    wanted = _picked_effort(payload)
    settings.set_effort(wanted)
    said = f"at {wanted} effort" if wanted else "at their model's default effort"
    return ActionResult(True, 0, f"new sessions will run {said}", [])


def _prompts_action(payload: dict) -> ActionResult:
    """Switches whether sessions started from now on ask before acting."""
    try:
        chosen = settings.set_prompts(payload.get("prompts"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    said = "ask before acting" if chosen == "on" else "act without asking"
    return ActionResult(True, 0, f"sessions started from now on will {said}", [])


def _coordinator_merge_action(payload: dict) -> ActionResult:
    """Switches whether the coordinator merges the merge queue, from its next pass on."""
    try:
        chosen = settings.set_coordinator_merge(payload.get("coordinator_merge"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    said = "merges the merge queue" if chosen else "leaves merging to you"
    return ActionResult(True, 0, f"the coordinator {said} from its next pass", [])


def _session_view_action(payload: dict) -> ActionResult:
    """Chooses how sessions started from now on show. A running session keeps its view."""
    try:
        chosen = settings.set_session_view(payload.get("session_view"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    said = "in the agent view" if chosen == "agent" else "in their terminal"
    return ActionResult(True, 0, f"sessions started from now on show {said}", [])


def _editor_action(payload: dict) -> ActionResult:
    """Chooses the editor a worktree opens in. Empty goes back to the default."""
    try:
        chosen = settings.set_editor(payload.get("editor"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    if chosen is None:
        raise ActionError("no editor the board can open is installed on this machine", 409)
    found = settings.editor_app(chosen)
    return ActionResult(True, 0, f"worktrees will open in {found[0]}", [])


def _mode_action(payload: dict) -> ActionResult:
    try:
        chosen = settings.set_mode(payload.get("mode"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    said = "follows the system appearance" if chosen == "system" else f"stays {chosen}"
    return ActionResult(True, 0, f"the board {said}", [])


def _palette_action(payload: dict) -> ActionResult:
    """Picks the colour palette. The page names it in its own toast."""
    try:
        settings.set_palette(payload.get("palette"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    return ActionResult(True, 0, "theme saved", [])


def _keys_action(payload: dict) -> ActionResult:
    """Replaces the shortcut overrides. The page names the changed command in its own toast."""
    try:
        settings.set_keys(payload.get("keys") or {})
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    return ActionResult(True, 0, "shortcuts saved", [])


def _work_view_action(payload: dict) -> ActionResult:
    try:
        settings.set_work_view(payload.get("work_view"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    return ActionResult(True, 0, "saved", [])


def _queue_view_action(payload: dict) -> ActionResult:
    try:
        settings.set_queue_view(payload.get("queue_view"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    return ActionResult(True, 0, "saved", [])


def _categories_action(payload: dict) -> ActionResult:
    """Replaces the task categories. The page says what changed in its own toast."""
    try:
        with todos.changing:
            settings.set_categories(payload.get("categories") or [])
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    return ActionResult(True, 0, "categories saved", [])


def _filing_action(payload: dict) -> ActionResult:
    try:
        on = settings.set_filing(payload.get("filing"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    said = "Claude files new cards" if on else "new cards stay unsorted until you file them"
    return ActionResult(True, 0, said, [])


def _lanes_action(payload: dict, pool: object) -> ActionResult:
    if pool is None or not getattr(pool, "total", 0):
        raise ActionError("this board has no build-lane pool to resize", 409)
    if hosting.keeps_lanes(pool.dir):
        raise ActionError(
            "the host keeps these lanes for every repo, so change them on the host's page", 409
        )
    wanted = settings.clean_lanes(payload.get("lanes"), pool.total)
    if wanted is None:
        raise ActionError(f"lanes must be a number between {lanes.MIN_LANES} and {pool.total}")
    # Only a lane the plan would take can be stopped, so the page cannot kill an arbitrary build.
    asked = {int(n) for n in (payload.get("stop") or []) if str(n).strip().lstrip("-").isdigit()}
    in_the_way = {
        h["lane"] for h in lanes.plan(Path(pool.dir), wanted, pool.total, pool.reserve)["evict"]
    }
    stop = sorted(asked & in_the_way)
    refused = sorted(asked - in_the_way)

    settings.set_lane_total(wanted, pool.total)
    report = lanes.apply(Path(pool.dir), wanted, pool.total, pool.reserve, stop_lanes=stop)
    killed, waiting, unstopped = report["killed"], report["waiting"], report["unstopped"]
    said = f"{wanted} of {pool.total} lanes, {report['agents']} for agents"

    def where(builds: list[dict]) -> str:
        return ", ".join(sorted({h["worktree"].rsplit("/", 1)[-1] or "?" for h in builds}))

    if killed:
        plural = "" if len(killed) == 1 else "s"
        said += f" — stopped {len(killed)} build{plural} in {where(killed)}"
    if unstopped:
        one = len(unstopped) == 1
        said += (
            f", but could not stop {len(unstopped)} build{'' if one else 's'} in "
            f"{where(unstopped)}, so {'its lane is' if one else 'each lane is'} taken once "
            f"{'it finishes' if one else 'its build finishes'}"
        )
    if waiting:
        said += (
            f", and {len(waiting)} lane{'' if len(waiting) == 1 else 's'} "
            "will be taken once the build in it finishes"
        )
    if refused:
        said += f" (lane {', '.join(str(n) for n in refused)} had nothing to stop)"
    return ActionResult(True, 0, said, [])
