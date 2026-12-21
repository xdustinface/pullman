"""Which of the board's features the config turns on.

A config section's presence turns its feature on. `config.py` leaves a section with
`enabled = false` as `None`, so it reads as off here.
"""

from __future__ import annotations

from .config import ACTION_KEYS, BoardConfig


def of(cfg: BoardConfig) -> dict[str, bool]:
    """Every feature by name, and whether this board offers it."""
    on = {
        "github": cfg.github is not None,
        "worktrees": cfg.worktrees is not None,
        "lanes": bool(cfg.pools_of("slots")),
        "leases": bool(cfg.pools_of("leases")),
        "processes": cfg.processes is not None,
        "providers": bool(cfg.providers),
        "appruns": cfg.appruns is not None,
        "app_run": cfg.appruns is not None and cfg.appruns.runner is not None,
        "app_pair": cfg.appruns is not None and any(lane.pair for lane in cfg.appruns.lanes),
        "accounts": cfg.accounts.enabled,
        "trunk_red": cfg.trunk_red is not None,
        "coordinator": cfg.coordinator is not None,
        "gate": cfg.gate is not None and cfg.gate.run is not None,
        # With neither verdict on, a pull request shows only its review state.
        "gate_verdicts": cfg.verdict == "artifacts",
        "check_verdicts": cfg.verdict == "checks",
        "work_prefix": cfg.work.prefix is not None,
        # Not `review`, which is the Review action's button.
        "to_review": cfg.review is not None,
    }
    on["machine"] = on["lanes"] or on["leases"] or on["processes"] or on["providers"]
    for key in ACTION_KEYS:
        on[key] = cfg.actions.command(key) is not None
    return on


# What a route needs before it may act. A route not listed is core and always on.
ROUTE_FEATURES = {
    "/api/run": "app_run",
    "/api/run/stop": "appruns",
    "/api/devices": "appruns",
    "/api/adb-pair": "app_pair",
    "/api/gate": "gate",
    "/api/coordinator": "coordinator",
    "/api/coordinator/log": "coordinator",
    "/api/coordinator/message": "coordinator",
    "/api/pr/hand": "coordinator",
    "/api/account": "accounts",
    "/api/account/moved": "accounts",
    "/api/reprioritize": "lanes",
    "/api/history": "lanes",
    "/api/pr-detail": "github",
    "/api/pr-opening": "github",
    "/api/pr-conversation": "github",
    "/api/pr-files": "github",
    "/api/pr-file": "github",
    "/api/pr/viewed": "github",
    "/api/pr/comment": "github",
    "/api/pr/reply": "github",
    "/api/pr/resolve": "github",
    "/api/pr/line-comment": "github",
    "/api/pr/review": "github",
    "/api/pr/task": "github",
    "/api/pr/text": "github",
    "/api/pr/rerun": "github",
    "/api/refs": "github",
    "/api/ref": "github",
    "/api/mentionable": "github",
    "/api/search": "github",
    "/api/pulls": "github",
    "/api/pulls/counts": "github",
    "/api/issues": "github",
    "/api/issue": "github",
    "/api/issue/state": "github",
    "/api/issue/options": "github",
    "/api/issue/edit": "github",
    "/api/issue/comment": "github",
    "/api/issue/task": "github",
    "/api/issue/text": "github",
    "/api/pr/self-review": "github",
    "/api/pr/ready": "github",
    "/api/pr/run": "github",
}


def refusal(route: str, on: dict[str, bool]) -> str | None:
    """Why `route` is refused on this board, or None when its feature is on."""
    wanted = ROUTE_FEATURES.get(route)
    if wanted is None or on.get(wanted):
        return None
    return f"this board's config does not turn on {wanted}"
