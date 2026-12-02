"""Which of the board's features this config turns on.

One map, built once from the config, answers that question everywhere: the
snapshot sends it so the page draws only what is configured, and the server
checks it before any route acts. A section's presence turns its feature on, and
`enabled = false` turns it off without deleting the section, which `config.py`
applies by leaving that section `None`.
"""

from __future__ import annotations

from config import ACTION_KEYS, BoardConfig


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
        "accounts": cfg.accounts is not None,
        "trunk_red": cfg.trunk_red is not None,
        "coordinator": cfg.coordinator is not None,
        "gate": cfg.gate is not None and cfg.gate.run is not None,
        # Where a pull request's verdict comes from: local gate artifacts, its
        # GitHub checks, or, with neither on, nothing but its review state.
        "gate_verdicts": cfg.verdict == "artifacts",
        "check_verdicts": cfg.verdict == "checks",
        "work_prefix": cfg.work.prefix is not None,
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
    "/api/account": "accounts",
    "/api/reprioritize": "lanes",
    "/api/history": "lanes",
    "/api/pr-detail": "github",
    "/api/search": "github",
}


def refusal(route: str, on: dict[str, bool]) -> str | None:
    """Why `route` is refused on this board, or None when its feature is on."""
    wanted = ROUTE_FEATURES.get(route)
    if wanted is None or on.get(wanted):
        return None
    return f"this board's config does not turn on {wanted}"
