"""Board-wide preferences: the session model and the build-lane count."""

from __future__ import annotations

from pathlib import Path

import lanes
import settings
from actions.common import ActionError, ActionResult


def settings_action(payload: dict, pool: object = None) -> ActionResult:
    """Change a board-wide preference: the session model, or the build lanes.

    A model takes effect on the next session the board starts, never on one
    already running — a model is chosen when Claude is launched, so a live pane
    keeps the one it was started with until it is restarted.

    A lane count takes effect at once, and downwards that means ending builds:
    the operator lowering it is asking for the machine back now, so the lanes
    above the new cap are taken and whatever was building in them is stopped,
    newest first. Nothing touches the lanes reserved for interactive builds.
    """
    if "lanes" in payload:
        return _lanes_action(payload, pool)
    if "prompts" in payload:
        return _prompts_action(payload)
    if "model" not in payload:
        raise ActionError("nothing to set")
    wanted = payload.get("model")
    # Empty is the real "no preference" answer, so only a value that was meant
    # to name a model and does not is an error. Silently storing it as "no
    # preference" would read as the board accepting a model it will not launch.
    if wanted and not settings.clean_model(wanted):
        raise ActionError(f"{wanted!r} is not a model the board can launch")
    chosen = settings.set_model(wanted)
    label = settings.MODEL_LABELS.get(chosen, "your Claude default")
    return ActionResult(True, 0, f"new sessions will run on {label}", [])


def _prompts_action(payload: dict) -> ActionResult:
    """Switch whether the board's sessions ask before acting.

    It reaches sessions started after the switch. A running session keeps the
    mode it was launched with until it is restarted.
    """
    try:
        chosen = settings.set_prompts(payload.get("prompts"))
    except ValueError as exc:
        raise ActionError(str(exc)) from exc
    said = "ask before acting" if chosen == "on" else "act without asking"
    return ActionResult(True, 0, f"sessions started from now on will {said}", [])


def _lanes_action(payload: dict, pool: object) -> ActionResult:
    if pool is None or not getattr(pool, "total", 0):
        raise ActionError("this board has no build-lane pool to resize", 409)
    wanted = settings.clean_lanes(payload.get("lanes"), pool.total)
    if wanted is None:
        raise ActionError(f"lanes must be a number between {lanes.MIN_LANES} and {pool.total}")
    # Which builds to end, named by lane. Only a lane the plan would actually
    # take can be named: a number from the page is checked against what is in
    # the way rather than trusted, so this can never become a way to kill an
    # arbitrary build by asking the board to.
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
