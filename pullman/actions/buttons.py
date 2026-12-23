"""The configured PR buttons that run a shell command instead of typing into a session."""

from __future__ import annotations

from pathlib import Path

from ..config import RUN_FIELDS, ActionButton, ActionsConfig, StepConfig, expand, template_fields
from ..model import find_pull
from ..providers import run
from .common import ActionError

RUN_TIMEOUT = 60.0


def when_refusal(
    button: ActionButton,
    pr: str,
    pull: dict,
    steps: tuple[StepConfig, ...] = (),
    viewer: str | None = None,
) -> str | None:
    """Why `button` does not apply to the pull request now, or None when it does.

    `viewer` is the login `gh` posts as. A step waits on the author, so nobody else can do it.
    """
    if button.when == "draft" and not pull.get("draft"):
        return f"{button.label} is for a draft, and #{pr} is not one"
    if button.when == "ready" and pull.get("draft"):
        return f"{button.label} is for a pull request ready for review, and #{pr} is a draft"
    if button.when == "waiting":
        waiting = pull.get("waiting_steps") or ()
        owed = [s.name for s in steps if button.id in s.buttons]
        if not any(name in waiting for name in owed):
            return f"#{pr} is not waiting on its author for {' or '.join(owed)}"
        if viewer is None:
            return "the board has not read your GitHub login yet"
        if pull.get("author") != viewer:
            return f"#{pr} is not yours, and only its author can run {button.label}"
    return None


def run_button(
    action: str,
    pr: str,
    actions: ActionsConfig,
    pulls: list[dict],
    *,
    cwd: Path,
    repo: str | None,
    head: str = "",
    steps: tuple[StepConfig, ...] = (),
    viewer: str | None = None,
) -> str:
    """Runs the button's `run` in `cwd` and returns what to tell the reader.

    Each `{field}` becomes a `$PULLMAN_<FIELD>` variable, so a value never reaches the
    shell as code. `GH_REPO` points `gh` at the board's repository. A given `head` is the
    commit the reader saw, and the run is refused once the pull request has moved past it.
    """
    button = actions.button(action)
    if button is None or not button.run:
        raise ActionError(f"this board's config has no button {action} that runs a command", 404)
    pull = find_pull(pulls, pr)
    if pull is None:
        raise ActionError(f"#{pr} is not on the board", 404)
    if head and head != pull.get("head_sha"):
        raise ActionError(f"#{pr} moved to a new commit since you read it", 409)
    refusal = when_refusal(button, pr, pull, steps, viewer)
    if refusal:
        raise ActionError(refusal, 409)
    values = {
        "pr": pr,
        "base": str(pull.get("base") or ""),
        "branch": str(pull.get("branch") or ""),
        "head": str(pull.get("head_sha") or ""),
    }
    missing = sorted(f for f in template_fields(button.run) if not values.get(f))
    if missing:
        raise ActionError(
            f"#{pr}'s {missing[0]} is not known yet, so {button.label} cannot run", 409
        )
    script = expand(button.run, {f: f'"$PULLMAN_{f.upper()}"' for f in RUN_FIELDS})
    env = {f"PULLMAN_{f.upper()}": v for f, v in values.items() if v}
    if repo:
        env["GH_REPO"] = repo
    try:
        run(["/bin/bash", "-lc", script], cwd=cwd, timeout=RUN_TIMEOUT, env=env)
    except RuntimeError as exc:
        # The error leads with the whole script, which the reader already knows.
        detail = str(exc).split(script, 1)[-1].lstrip(": ")
        raise ActionError(f"{button.label} on #{pr} failed: {detail}", 502) from exc
    return f"{button.label} ran on #{pr}"
