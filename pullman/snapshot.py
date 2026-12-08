"""Composes one board snapshot from whichever providers the config names.

A missing, failed or still-loading provider each renders as itself, never as an
invented value. The joins across providers (a PR's gate verdict, trunk distance
and bucket) live here too.
"""

from __future__ import annotations

import dataclasses
import re
import subprocess
import threading
import time
from pathlib import Path

from . import (
    backends,
    backlog,
    conversations,
    coordinator,
    features,
    labels,
    lanes,
    platforms,
    sessions,
    settings,
    state,
    todos,
    trunkred,
    workflow,
)
from .actions import claude
from .cache import Cache
from .config import BoardConfig, PoolConfig
from .model import (
    Item,
    LaneActivity,
    Panel,
    PullRequest,
    VerdictSegment,
    find_pull,
    jsonable,
)
from .providers import UnreadableState, prruns
from .providers.accounts import AccountsProvider
from .providers.appruns import AppRunProvider
from .providers.exec_provider import ExecProvider
from .providers.github import GitHubPRProvider, to_pull_request
from .providers.leases import LeasePoolProvider
from .providers.processes import (
    ACTIVE,
    DAEMON,
    REMNANT,
    SERVING,
    ProcessProvider,
    alarm_state,
    classify,
    interactive_builds,
    lane_activity,
    serves_slotted_gradle,
    subtree_pids,
)
from .providers.review import ReviewProvider
from .providers.slots import SlotPoolProvider, typical_holds
from .providers.trunkred import TrunkRedProvider
from .providers.worktrees import WorktreeProvider

# Cleanliness costs one check per worktree, so only referenced worktrees are
# checked, up to this many.
MAX_CLEAN_CHECKS = 80


# Under the page's poll interval, so the memo only merges requests of one poll.
SNAPSHOT_MEMO_SECONDS = 1.0

# How long the live-session list is reused. Handlers that create or end a session
# drop it at once, so this only delays sessions started outside the board.
SESSIONS_LIVE_SECONDS = 10.0

# How often live sessions are checked for a moved conversation. Each check runs a
# machine-wide `ps`, so it refreshes in the background rather than per poll.
CONVERSATION_FOLLOW_SECONDS = 10.0

# At least one thread per background key that can refresh at once. A key with no
# free thread serves its stale value until one frees up.
BACKGROUND_WORKERS = 8

# Converge stops that only a person can clear: severity, rank, what happened and what to do.
FAILED_STOPS = {
    "base-conflict": (
        "stuck",
        4,
        "its base moved and now conflicts with it",
        "Rebase the branch onto its base and resolve the conflict, then start a fresh converge "
        "rather than resuming this one.",
    ),
    "fix-failed": (
        "attention",
        7,
        "its fixer agent died",
        "The fixer may have left edits half made. Check the worktree before anything else, "
        "then start the converge again.",
    ),
    "gate-failed": (
        "attention",
        7,
        "its gate agent died",
        "The gate may have stopped partway and left a partial run in the tree. Check the "
        "worktree before anything else, then start the converge again.",
    ),
    "verdict-failed": (
        "attention",
        7,
        "its verdict agent died",
        "No verdict came back, so the branch is not known to be ready. Check the worktree "
        "before anything else, then start the converge again.",
    ),
}


class Board:
    """Owns the providers and the cache, and produces snapshots."""

    def __init__(self, cfg: BoardConfig) -> None:
        self.cfg = cfg
        self.features = features.of(cfg)
        # Must run before anything names a session.
        sessions.adopt(cfg.name)
        claude.adopt(cfg.claude, cfg.trunk_red.session_env if cfg.trunk_red else (), cfg.codex)
        self.cache = Cache(name=cfg.name, workers=BACKGROUND_WORKERS)
        self._memo: tuple[float, int, dict] | None = None
        self._memo_lock = threading.Lock()
        # The first slots pool is primary and owns the `lanes` panel names. Each
        # further pool is its own semaphore and is reported beside it, never merged.
        slot_cfgs = cfg.pools_of("slots")
        self.slots = SlotPoolProvider(slot_cfgs[0]) if slot_cfgs else None
        self.extra_slots = tuple(SlotPoolProvider(pool, primary=False) for pool in slot_cfgs[1:])
        self.leases = tuple(LeasePoolProvider(pool) for pool in cfg.pools if pool.kind == "leases")
        self.worktrees = (
            WorktreeProvider(
                cfg.repo_root, cfg.worktrees, cfg.github.trunk if cfg.github else "main", cfg.gate
            )
            if cfg.worktrees
            else None
        )
        self.github = GitHubPRProvider(cfg.github) if cfg.github else None
        # `[review]` needs `[github]`, which config refuses to load without.
        self.review = (
            ReviewProvider(cfg.review, self.github, todos.main_checkout(cfg.repo_root))
            if cfg.review and self.github
            else None
        )
        self._live_sessions: tuple[float, list] = (0.0, [])
        # Bumped by `forget_sessions`. A read already under way stores its answer
        # only if this has not moved, so it cannot put a removed card back.
        self._sessions_epoch = 0
        self._live_read_ok = False
        self.processes = ProcessProvider(cfg.processes) if cfg.processes else None
        self.appruns = AppRunProvider(cfg.appruns) if cfg.appruns else None
        self.accounts = AccountsProvider(cfg.accounts) if cfg.accounts else None
        self.trunk_red = (
            TrunkRedProvider(cfg.trunk_red, todos.main_checkout(cfg.repo_root))
            if cfg.trunk_red
            else None
        )
        # Written by the supervisor and coordinator threads, only read here.
        self.trunk_red_status: dict = {}
        self.coordinator_status: dict = {}
        self.execs = tuple(ExecProvider(p) for p in cfg.providers)

    def close(self) -> None:
        self.cache.close()

    # -- panels ------------------------------------------------------------

    def _panel(
        self,
        name: str,
        title: str,
        key: str,
        ttl: float,
        producer,
        *,
        background: bool = False,
        blocking: bool = False,
        persist: bool = False,
    ) -> Panel:
        entry = self.cache.get(
            key, ttl, producer, background=background, blocking=blocking, persist=persist
        )
        return Panel(
            name=name,
            title=title,
            present=True,
            ok=entry.error is None and entry.value is not None,
            ts=entry.ts,
            stale=entry.stale,
            error=entry.error,
            ttl=ttl,
            data=entry.value,
        )

    def _history_panel(self, provider: SlotPoolProvider, key: str, *, blocking: bool) -> Panel:
        """Returns the lane log reduced to each label's typical hold, without raw events."""
        cfg = provider.cfg
        entry = self.cache.get(
            key,
            cfg.history_ttl,
            lambda: provider.read_history(cfg.history_lines),
            blocking=blocking,
        )
        raw = entry.value or {}
        events = raw.get("events") or []
        return Panel(
            name=key,
            title=f"{provider.name} history",
            present=True,
            ok=entry.error is None and entry.value is not None,
            ts=entry.ts,
            stale=entry.stale,
            error=entry.error,
            ttl=cfg.history_ttl,
            data={
                "path": raw.get("path"),
                "exists": bool(raw.get("present")),
                "events_read": len(events),
                "samples": cfg.typical_samples,
                "typical": typical_holds(events, cfg.typical_samples),
            },
        )

    def _extra_lane_panel(self, provider: SlotPoolProvider, *, blocking: bool) -> Panel:
        """Returns a further slots pool's panel: its lanes and its own typical holds."""
        key = f"pool:lanes:{provider.name}"
        panel = self._panel(
            key, provider.name, key, provider.cfg.ttl, provider.read, blocking=blocking
        )
        history = self._history_panel(provider, f"history:{provider.name}", blocking=blocking)
        data = dict(panel.data or {})
        data["typical"] = (history.data or {}).get("typical") or {}
        data["name"] = provider.name
        return dataclasses.replace(panel, data=data)

    def _pool_cfg(self, name: str):
        """Returns the config of the slots pool named `name`, or the primary's."""
        for provider in [self.slots, *self.extra_slots] if self.slots else []:
            if provider.name == name:
                return provider.cfg
        return self.slots.cfg

    def _absent(self, name: str, title: str, reason: str) -> Panel:
        return Panel(name=name, title=title, present=False, ok=False, reason=reason)

    def trunk_red_entry(self, *, blocking: bool = False):
        """Returns the open trunk-red claims, cached under one key the supervisor shares."""
        if self.trunk_red is None or not self.trunk_red.available():
            return None
        return self.cache.get(
            "trunk-red",
            self.trunk_red.cfg.ttl,
            self.trunk_red.read,
            background=not blocking,
            blocking=blocking,
        )

    def _trunk_red_panel(self, *, blocking: bool) -> Panel:
        trunk = self.cfg.trunk
        title = f"{trunk} red"
        if self.trunk_red is None:
            return self._absent("trunk_red", title, "no [trunk_red] in the board config")
        if not self.trunk_red.available():
            # Configured but unreadable is a fault, never the hidden state.
            return Panel(
                name="trunk_red",
                title=title,
                present=True,
                ok=False,
                error=f"there is no {self.trunk_red.cfg.script} in {self.trunk_red.checkout}, "
                f"so whether {trunk} is red cannot be read",
            )
        entry = self.trunk_red_entry(blocking=blocking)
        return Panel(
            name="trunk_red",
            title=title,
            present=True,
            ok=entry.error is None and entry.value is not None,
            ts=entry.ts,
            stale=entry.stale,
            error=entry.error,
            ttl=self.trunk_red.cfg.ttl,
            data={
                "trunk": trunk,
                "claims": (entry.value or {}).get("claims") or [],
                "lead_enabled": self.trunk_red.cfg.lead,
                "lead_session": trunkred.lead_name(
                    {s.name for s in self._sessions_live()}.__contains__
                ),
                "supervisor": self.trunk_red_status,
            },
        )

    # -- the snapshot ------------------------------------------------------

    def pull(self, number: str) -> dict | None:
        """Returns the pull request numbered `number` in the current snapshot, or None.

        A pull request waiting on the operator's review counts, since its view opens too.
        """
        snap = self.snapshot()
        return find_pull(snap.get("pulls") or [], number) or find_pull(
            snap.get("review_pulls") or [], number
        )

    def snapshot(self, *, blocking: bool = False) -> dict:
        """Returns the whole board, assembled from the panel caches.

        Memoised for `SNAPSHOT_MEMO_SECONDS`, since one page poll asks for it twice.
        Expiring any panel drops the memo, and `blocking` callers bypass it.
        """
        if not blocking:
            cached = self._memoised()
            if cached is not None:
                return cached
        generation = self.cache.generation
        epoch = self._sessions_epoch
        built = self._build(blocking=blocking)
        if not blocking:
            with self._memo_lock:
                if epoch == self._sessions_epoch:
                    self._memo = (time.time(), generation, built)
        return dict(built)

    def _memoised(self) -> dict | None:
        with self._memo_lock:
            memo = self._memo
        if memo is None:
            return None
        built_at, generation, value = memo
        if time.time() - built_at >= SNAPSHOT_MEMO_SECONDS:
            return None
        if generation != self.cache.generation:
            return None
        # A copy, because the state handler pops `now` to hash the rest. `now` is
        # re-read so a memoised snapshot never reports a stale clock.
        fresh = dict(value)
        fresh["now"] = time.time()
        return fresh

    def _build(self, *, blocking: bool = False) -> dict:
        now = time.time()
        panels: dict[str, Panel] = {}

        panels["lanes"] = (
            self._panel(
                "lanes",
                self.slots.name,
                "pool:lanes",
                self.slots.cfg.ttl,
                self.slots.read,
                blocking=blocking,
            )
            if self.slots
            else self._absent(
                "lanes",
                "build lanes",
                "no build-lane pool is configured, so how busy this machine is cannot be shown",
            )
        )

        panels["history"] = (
            self._history_panel(self.slots, "history", blocking=blocking)
            if self.slots
            else self._absent("history", "lane history", "there is no build-lane pool to log")
        )

        extra_lane_panels = [
            self._extra_lane_panel(provider, blocking=blocking) for provider in self.extra_slots
        ]
        panels["lanes_extra"] = Panel(
            name="lanes_extra",
            title="other lane pools",
            present=bool(extra_lane_panels),
            ok=all(p.ok for p in extra_lane_panels),
            ts=min((p.ts for p in extra_lane_panels if p.ts), default=None),
            data=extra_lane_panels,
            reason=None if extra_lane_panels else "this machine has one lane pool",
        )

        lease_panels = []
        for provider in self.leases:
            lease_panels.append(
                self._panel(
                    f"pool:{provider.name}",
                    provider.name,
                    f"pool:{provider.name}",
                    provider.cfg.ttl,
                    provider.read,
                    blocking=blocking,
                )
            )
        panels["pools"] = Panel(
            name="pools",
            title="device pools",
            present=bool(lease_panels),
            ok=all(p.ok for p in lease_panels),
            ts=min((p.ts for p in lease_panels if p.ts), default=None),
            data=lease_panels,
            reason=None if lease_panels else "no device pools are configured",
        )

        # Before the worktrees: the cleanliness scan is scoped to worktrees with a
        # PR, and on a cold start it would otherwise walk every worktree.
        gh_entry = self._prime_github(blocking=blocking)
        panels["processes"] = self._process_panel(
            panels["lanes"], extra_lane_panels, now, blocking=blocking
        )
        worktrees, wt_panel = self._worktree_panel(blocking=blocking)
        panels["worktrees"] = wt_panel

        pulls, gh_panel = self._github_panel(gh_entry, worktrees, now)
        pulls.extend(self._session_held_pulls(pulls, blocking=blocking))
        pulls.sort(key=lambda p: -p.number)
        open_pulls = [p for p in pulls if p.state == "OPEN"]
        panels["github"] = gh_panel
        review_pulls, panels["review"] = self._review_panel(
            open_pulls, worktrees, now, blocking=blocking
        )

        if self.appruns is not None:
            panels["appruns"] = self._panel(
                "appruns",
                "App runner",
                "appruns",
                self.appruns.cfg.ttl,
                self.appruns.read,
                blocking=blocking,
            )

        # In the background, so a poll never waits on the account tool.
        panels["accounts"] = (
            self._panel(
                "accounts",
                "Claude accounts",
                "accounts",
                self.accounts.cfg.ttl,
                self.accounts.read,
                background=True,
                blocking=blocking,
            )
            if self.accounts is not None
            else self._absent("accounts", "Claude accounts", "no [accounts] in the board config")
        )

        panels["trunk_red"] = self._trunk_red_panel(blocking=blocking)

        for provider in self.execs:
            panels[f"exec:{provider.name}"] = self._panel(
                f"exec:{provider.name}",
                provider.cfg.title or provider.name,
                f"exec:{provider.name}",
                provider.cfg.ttl,
                provider.read,
                blocking=blocking,
            )

        items = self._items(now, panels, worktrees, open_pulls)
        items = sorted([*items, *self._pr_run_items(worktrees, open_pulls)], key=lambda i: i.rank)
        # The count, not the truncated list, and only active builds: parked
        # daemons and remnants are not work happening outside the cap.
        outside = (panels["processes"].data or {}).get("active_count") or 0
        outside_level = (panels["processes"].data or {}).get("level") or "quiet"
        ready = [p for p in open_pulls if is_ready(p, self.cfg)]
        green_not_ready = [p for p in open_pulls if p.bucket == "green" and p not in ready]
        lanes_data = panels["lanes"].data or {}
        slots = lanes_data.get("slots") or []
        waiters = [w for w in (lanes_data.get("waiters") or []) if w.alive and w.rank]
        running = [s for s in slots if s.occupied and s.alive is not False]

        return jsonable(
            {
                "now": now,
                "project": {
                    "name": self.cfg.name,
                    "root": str(self.cfg.repo_root),
                    "config": str(self.cfg.source) if self.cfg.source else None,
                    "repo": self.cfg.github.repo if self.cfg.github else None,
                    "trunk": self.cfg.github.trunk if self.cfg.github else None,
                    "trunk_patterns": list(self.cfg.github.trunk_patterns)
                    if self.cfg.github
                    else [],
                    "accent": {"day": self.cfg.accent_day, "night": self.cfg.accent_night},
                    "theme": {"day": dict(self.cfg.theme.day), "night": dict(self.cfg.theme.night)},
                    "actions": dict(self.cfg.actions.commands),
                    "buttons": [
                        {"id": b.id, "label": b.label, "hint": b.hint}
                        for b in self.cfg.actions.buttons
                    ],
                    "work_prefix": self.cfg.work.prefix,
                    "self_review_comment": self.cfg.github.self_review.comment
                    if self.cfg.github and self.cfg.github.self_review
                    else None,
                    "viewer": self.github.viewer if self.github else None,
                    "gate_run": self.cfg.gate.run if self.cfg.gate else None,
                    "sessions": {
                        "pr_prefix": sessions.pr_prefix(),
                        "ask": sessions.fixed_name(sessions.ASK_KIND),
                        "coordinator": sessions.fixed_name(sessions.COORD_KIND),
                    },
                },
                "features": self.features,
                "capabilities": {
                    "desktop": platforms.capabilities(self.cfg.terminal),
                    "reprioritize": (lanes_data.get("control") or {}),
                    # Per pool, since a control script may reorder one queue only.
                    "queues": [
                        {"name": panel.title, "control": (panel.data or {}).get("control") or {}}
                        for panel in [panels["lanes"], *extra_lane_panels]
                        if panel.present
                    ],
                },
                "panels": panels,
                "summary": {
                    "verdict": verdict_line(
                        items,
                        ready,
                        green_not_ready,
                        waiters,
                        running,
                        slots,
                        outside,
                        outside_level,
                        extra_pools=[_pool_summary(panel) for panel in extra_lane_panels],
                    ),
                    "stuck": [i.key for i in items if i.severity == "stuck"],
                    "ready": [p.number for p in ready],
                    "lanes_running": len(running),
                    "lanes_total": len(slots),
                    "waiting": len(waiters),
                    "unslotted": outside,
                },
                "items": items,
                "worktrees": worktrees,
                "pulls": pulls,
                # Apart from `pulls`, so nothing steers, gates or readies someone else's work.
                "review_pulls": review_pulls,
                "appRunLanes": self._app_run_lanes(),
                # Separate from the workflow map, which omits idle pulls that can be pinned.
                "pins": [str(p.number) for p in pulls if workflow.pinned(str(p.number))],
                "todos": self._todos_view(),
                "coordinator": self._coordinator_view(),
                # Counts only: the queued prompts are fetched when the drawer opens.
                "backlog_counts": self._backlog_counts(),
                # In the snapshot so undoing a misclicked Remove needs no round trip.
                "trash": self._trash_view(),
                # False until the session backend has answered once. An empty
                # session list means "none running" only when this is true.
                "sessions_known": self._live_read_ok,
                "state": self._state_view(),
                # Board-wide preferences, with the models the launcher accepts, so
                # the page never offers an option that would be ignored.
                "settings": {
                    "model": settings.model(),
                    "models": settings.model_choices(),
                    "default_model_label": settings.default_label(),
                    **self._prompt_settings(),
                    **self._lane_settings(),
                    "editor": settings.editor(),
                    "editors": settings.installed_editors(),
                    "mode": settings.mode(),
                    "palette": settings.palette(),
                    "keys": settings.keys(),
                    # What applies with nothing set on the board, which Settings names.
                    "config_model": self.cfg.claude.model,
                    "config_permission_mode": self.cfg.claude.permission_mode,
                },
                "branch_prs": {
                    p.branch: {"number": p.number, "url": p.url, "title": p.title}
                    for p in open_pulls
                    if p.branch
                },
            }
        )

    # -- build work outside the lanes --------------------------------------

    def _process_panel(
        self, lanes: Panel, extra: list[Panel], now: float, *, blocking: bool
    ) -> Panel:
        if self.processes is None:
            return self._absent(
                "processes",
                "outside the lanes",
                "process reporting is off, so builds running outside the lane cap are not shown",
            )
        cfg = self.cfg.processes
        # `ps` can take seconds on a loaded machine, exactly when this panel
        # matters, so it never runs on the request thread.
        entry = self.cache.get(
            "processes", cfg.ttl, self.processes.read, background=True, blocking=blocking
        )
        raw = entry.value or {}
        # Every pool's holders, or capped work in a further pool reads as uncapped.
        owners: dict[int, int] = {}
        for panel in [lanes, *extra]:
            for slot in (panel.data or {}).get("slots") or []:
                if slot.pid is not None:
                    owners[slot.pid] = slot.n
        rows = raw.get("rows") or []
        # Gradle's client and daemon are separate trees, so a busy daemon counts as
        # slotted when an admitted client could be waiting on it.
        gradle_slotted = serves_slotted_gradle(rows, owners, cfg) if rows else False
        heavy = classify(rows, cfg, owners, gradle_slotted=gradle_slotted)
        # Keyed by pool, since every pool has a lane 1.
        activity = (
            {
                panel.title: self._lane_activity(rows, panel, now)
                for panel in [lanes, *extra]
                if panel.present
            }
            if rows
            else {}
        )
        lanes_known = lanes.present and bool(lanes.data)
        # Without lane holders every build would read as unslotted, so none is.
        unslotted = [h for h in heavy if not h.slotted] if lanes_known else []
        slotted = [h for h in heavy if h.slotted]
        # IDE builds are drawn in free reserved lanes. Only those drawn leave this
        # panel, so a build with no free reserved lane stays counted here.
        interactive = interactive_builds(rows, unslotted, cfg) if rows else []
        free_reserved = [
            slot
            for slot in (lanes.data or {}).get("slots") or []
            if slot.reserved and not slot.occupied
        ]
        shown = interactive[: len(free_reserved)]
        claimed: set[int] = set()
        for build in shown:
            # Every tree the build owns, or the rest would be counted twice.
            for root in build.pids or (build.pid,):
                claimed |= subtree_pids(rows, root)
        unslotted = [h for h in unslotted if h.pid not in claimed]
        active = [h for h in unslotted if h.activity == ACTIVE]
        daemons = [h for h in unslotted if h.activity == DAEMON]
        remnants = [h for h in unslotted if h.activity == REMNANT]
        # A daemon doing an admitted build's work is capped work in another tree.
        serving = [h for h in unslotted if h.activity == SERVING]
        # Only active builds raise the alarm. Daemons are expected and remnants
        # only need reaping.
        level, reason = alarm_state(
            count=len(active),
            cpu_percent=sum(h.cpu for h in active),
            rss_mb=sum(h.rss_mb for h in active),
            load_per_core=raw.get("load_per_core"),
            load=(raw.get("load") or [None])[0],
            cores=raw.get("cores"),
            pressure=raw.get("pressure"),
            cfg=cfg,
        )
        return Panel(
            name="processes",
            title="outside the lanes",
            present=True,
            ok=entry.error is None and entry.value is not None,
            ts=entry.ts,
            stale=entry.stale,
            error=entry.error,
            ttl=cfg.ttl,
            data={
                "lanes_known": lanes_known,
                "heavy": heavy[: cfg.top] if not lanes_known else [],
                "heavy_count": len(heavy),
                "load": raw.get("load"),
                "cores": raw.get("cores"),
                "load_per_core": raw.get("load_per_core"),
                "pressure": raw.get("pressure"),
                "level": level,
                "level_reason": reason,
                "alert_unslotted": cfg.alert_unslotted,
                "unslotted": unslotted[: cfg.top],
                "unslotted_count": len(unslotted),
                "unslotted_cpu": round(sum(h.cpu for h in unslotted), 1),
                "unslotted_rss_mb": round(sum(h.rss_mb for h in unslotted), 1),
                "active_count": len(active),
                "active_cpu": round(sum(h.cpu for h in active), 1),
                "active_rss_mb": round(sum(h.rss_mb for h in active), 1),
                "daemon_count": len(daemons),
                "daemon_rss_mb": round(sum(h.rss_mb for h in daemons), 1),
                "serving_count": len(serving),
                "serving_cpu": round(sum(h.cpu for h in serving), 1),
                "remnant_count": len(remnants),
                "remnant_rss_mb": round(sum(h.rss_mb for h in remnants), 1),
                "remnant_pids": [h.pid for h in remnants],
                "slotted_count": len(slotted),
                "lane_activity": activity,
                # IDE builds in reserved-lane order. `interactive_unshown` builds
                # are still in the counts above.
                "interactive": shown,
                "interactive_unshown": len(interactive) - len(shown),
                "patterns": raw.get("patterns") or [],
            },
        )

    def _lane_activity(self, rows: list[dict], lanes: Panel, now: float) -> dict:
        """Returns what each held lane's process tree is doing, and whether it is wedged.

        A lane past its long-hold mark that burns no CPU is wedged; one that burns
        CPU is only slow. A gradle-class lane is never wedged, because Gradle runs
        the work in a detached daemon and leaves the client's tree idle. It is
        recognised by its label, not its command lines, which carry worktree paths
        that could match a marker by accident.
        """
        cfg = self.cfg.processes
        mark = self._pool_cfg(lanes.title).long_hold_seconds if self.slots else 1800
        out: dict[str, LaneActivity] = {}
        for slot in (lanes.data or {}).get("slots") or []:
            if not slot.occupied or slot.alive is False or slot.since is None:
                continue
            # A lane the board holds carries the board's own pid, whose tree says
            # nothing about the lane.
            if slot.held:
                continue
            found = lane_activity(rows, slot.pid)
            if not found.found:
                continue
            past_mark = (now - slot.since) >= mark
            label = (slot.label or "").lower()
            detached = any(marker in label for marker in cfg.gradle_markers)
            out[str(slot.n)] = dataclasses.replace(
                found,
                wedged=past_mark
                and not detached
                and not found.served
                and found.cpu_percent <= cfg.wedge_cpu_percent,
            )
        return out

    # -- worktrees ---------------------------------------------------------

    def _worktree_panel(self, *, blocking: bool) -> tuple[list, Panel]:
        if self.worktrees is None:
            return [], self._absent(
                "worktrees",
                "worktrees & gate state",
                "worktree reporting is switched off in the board config",
            )
        cfg = self.cfg.worktrees
        # Off the request thread: the ahead-behind read walks every local branch,
        # which gets slow with many worktrees and branches.
        entry = self.cache.get(
            "worktrees", cfg.ttl, self.worktrees.read, background=True, blocking=blocking
        )
        raw = entry.value or {}
        trees = raw.get("worktrees") or []
        clean = self._cleanliness(trees, blocking=blocking)
        judged = [self.worktrees.judge(t, clean.get(t["path"])) for t in trees]
        ahead_behind = raw.get("ahead_behind") or {}
        judged = [
            dataclasses.replace(
                w,
                ahead=ahead_behind.get(w.branch, (None, None))[0] if w.branch else None,
                behind=ahead_behind.get(w.branch, (None, None))[1] if w.branch else None,
            )
            for w in judged
        ]
        panel = Panel(
            name="worktrees",
            title="worktrees & gate state",
            present=True,
            ok=entry.error is None and entry.value is not None,
            ts=entry.ts,
            stale=entry.stale,
            error=entry.error,
            ttl=cfg.ttl,
            data={
                "count": len(judged),
                "gates": list(self.worktrees.gate.labels),
                "gate_dir": self.worktrees.gate.dir,
                "fetch_age": raw.get("fetch_age"),
                "trunk_ref": raw.get("trunk_ref"),
                "ahead_behind_error": raw.get("ahead_behind_error"),
                # Worktrees nothing points at, which never get a `git status`.
                "cleanliness_unchecked": sum(1 for t in trees if t["path"] not in clean),
            },
        )
        return judged, panel

    def _cleanliness(self, trees: list[dict], *, blocking: bool) -> dict[str, dict]:
        cfg = self.cfg.worktrees
        if cfg.dirty_check == "off":
            return {}
        wanted = self._interesting(trees)
        # Not cached: an empty list early on only means the background reads have
        # not landed, and caching it would blank every card until `dirty_ttl`.
        if not wanted:
            return {}
        entry = self.cache.get(
            "worktrees.clean",
            cfg.dirty_ttl,
            lambda: self.worktrees.cleanliness(wanted),
            background=True,
            blocking=blocking,
        )
        return entry.value or {}

    def _interesting(self, trees: list[dict]) -> list[str]:
        """Returns the worktrees worth a status call.

        Those are the ones with a PR, a lane record or a work card's labelled branch.
        """
        by_branch = {t.get("branch"): t["path"] for t in trees if t.get("branch")}
        wanted: list[str] = []
        pulls = self.cache.peek("github") or None
        payload = pulls.value if pulls else None
        if payload:
            for raw in payload.get("pulls") or []:
                path = by_branch.get(raw.get("headRefName"))
                if path and path not in wanted:
                    wanted.append(path)
        lanes = self.cache.peek("pool:lanes")
        if lanes and lanes.value:
            for record in list(lanes.value.get("slots") or []) + list(
                lanes.value.get("waiters") or []
            ):
                path = getattr(record, "worktree", None)
                if path and path not in wanted:
                    wanted.append(path)
        if not wanted:
            # Nothing points anywhere yet, so fall back to every worktree.
            wanted = [t["path"] for t in trees]
        else:
            for card in self._work_cards():
                path = by_branch.get(labels.work_branch(card))
                if path and path not in wanted:
                    wanted.append(path)
        return wanted[:MAX_CLEAN_CHECKS]

    # -- pull requests -----------------------------------------------------

    def _prime_github(self, *, blocking: bool):
        if self.github is None:
            return None
        return self.cache.get(
            "github",
            self.cfg.github.cache_seconds,
            self.github.read,
            background=True,
            blocking=blocking,
            persist=True,
        )

    def _github_panel(self, entry, worktrees: list, now: float) -> tuple[list, Panel]:
        if self.github is None or entry is None:
            return [], self._absent(
                "github",
                "merge queue",
                "no GitHub repo is configured, so open pull requests cannot be shown",
            )
        cfg = self.cfg.github
        pulls = self._cards((entry.value or {}).get("pulls") or [], worktrees, now)
        panel = Panel(
            name="github",
            title="merge queue",
            present=True,
            ok=entry.error is None and entry.value is not None,
            ts=entry.ts,
            stale=entry.stale,
            error=entry.error,
            ttl=cfg.cache_seconds,
            data={
                "repo": cfg.repo,
                "trunk": cfg.trunk,
                "trunk_patterns": list(cfg.trunk_patterns),
                "verdict": cfg.verdict,
                "required_checks": list(cfg.required_checks),
                "count": len(pulls),
                "loading": entry.loading and entry.value is None,
                "stale_days": cfg.stale_days,
                "behind_warn": cfg.behind_warn,
            },
        )
        return pulls, panel

    def _review_panel(
        self, open_pulls: list, worktrees: list, now: float, *, blocking: bool
    ) -> tuple[list, Panel]:
        """Returns the open pull requests `[review] command` names, and its panel.

        `why` holds each one's reason by number. `missing` names the ones neither list
        holds, such as one merged since the command last ran.
        """
        if self.review is None:
            return [], self._absent("review", "to review", "no [review] command is configured")
        entry = self.cache.get(
            "review",
            self.review.cfg.ttl,
            self.review.read,
            background=True,
            blocking=blocking,
            persist=True,
        )
        value = entry.value or {}
        named = value.get("flagged") or []
        records = value.get("pulls")
        source = open_pulls if records is None else self._cards(records, worktrees, now)
        by_number = {p.number: p for p in source if p.state == "OPEN"}
        wanted = [e["number"] for e in named]
        pulls = sorted((by_number[n] for n in wanted if n in by_number), key=lambda p: -p.number)
        panel = Panel(
            name="review",
            title="to review",
            present=True,
            ok=entry.error is None and entry.value is not None,
            ts=entry.ts,
            stale=entry.stale,
            error=entry.error,
            ttl=self.review.cfg.ttl,
            data={
                "why": {str(e["number"]): e["why"] for e in named if e.get("why")},
                "missing": [n for n in wanted if n not in by_number],
                "loading": entry.loading and entry.value is None,
            },
        )
        return pulls, panel

    def _cards(self, records: list, worktrees: list, now: float) -> list[PullRequest]:
        """Returns `gh`'s pull request records as cards joined to their worktrees, newest first."""
        cfg = self.cfg.github
        pulls = []
        by_branch = {w.branch: w for w in worktrees if w.branch}
        by_head = {w.head: w for w in worktrees if w.head}
        for record in records:
            pull = to_pull_request(record, cfg)
            if pull is None:
                continue
            # A fork's branch name says nothing about a local branch of that name,
            # so a fork's pull request is matched by head commit only.
            worktree = (None if pull.fork else by_branch.get(pull.branch)) or by_head.get(
                pull.head_sha
            )
            pull = attach_worktree(pull, worktree, cfg, now)
            if worktree is not None and pull.branch:
                run = prruns.load(worktree.path, pull.branch, worktree.tree_hash)
                if run is not None:
                    pull = dataclasses.replace(pull, pr_run=run)
            local = getattr(worktree, "head", None) if worktree is not None else None
            pull = dataclasses.replace(
                pull,
                local_head={"sha": local} if local else None,
                remote_head={"sha": pull.head_sha} if pull.head_sha else None,
            )
            pulls.append(pull)
        pulls = describe_heads(pulls, self.cfg.repo_root)
        pulls.sort(key=lambda p: -p.number)
        return pulls

    def _session_held_pulls(self, pulls: list, *, blocking: bool = False) -> list:
        """Returns merged or closed pulls whose board sessions are still alive.

        The card stays until its sessions end: on Remove, or once `merged_cards` finds them all
        at rest.
        """
        if self.github is None:
            return []
        open_numbers = {str(p.number) for p in pulls}
        out: list = []
        seen: set[str] = set()
        for sess in self._sessions_live():
            number = sess.pr
            # Work sessions are keyed by a todo id, which can be all digits, so
            # they are excluded by kind rather than by the shape of the id.
            if sess.kind == sessions.WORK_KIND:
                continue
            if not number or not number.isdigit() or number in open_numbers or number in seen:
                continue
            seen.add(number)
            # In the background, so a restart with many merged cards does not hold the first poll.
            # An open answer is held for the list TTL too, so a session on an open pull outside
            # the open list costs one read per TTL rather than one per poll.
            entry = self.cache.get(
                f"held-pr-{number}",
                self.cfg.github.cache_seconds,
                lambda number=number: self._held_pull(number),
                background=True,
                blocking=blocking,
            )
            pull = entry.value and to_pull_request(entry.value, self.cfg.github)
            if pull and pull.state != "OPEN":
                out.append(pull)
        return out

    def _held_pull(self, number: str) -> dict:
        """Returns a session-held pull request's fields, or raises so the next poll asks again."""
        raw = self.github.lookup(number)
        if not raw:
            raise RuntimeError(f"gh could not read #{number}")
        return raw

    def _pr_run_items(self, worktrees: list, pulls: list) -> list:
        """Returns pipeline runs parked on a human, as attention items.

        Worktrees without an open pull are scanned too, since a run awaiting plan
        approval exists before its pull request.
        """
        items: list[Item] = []
        seen: set[str] = set()
        for pull in pulls:
            if pull.pr_run and pull.branch:
                seen.add(pull.branch)
                item = self._pr_run_item(pull.pr_run, f"#{pull.number}", pull.branch, pull.url)
                if item:
                    items.append(item)
        for w in worktrees:
            if not w.branch or w.branch in seen:
                continue
            run = prruns.load(w.path, w.branch, w.tree_hash)
            if run:
                item = self._pr_run_item(run, w.branch, w.branch, None)
                if item:
                    items.append(item)
        return items

    def _pr_run_item(self, run: dict, label: str, branch: str, url: str | None):
        stop = run.get("stop")
        at = run.get("at")
        key = f"prrun-{branch}"
        if stop == "not-converging":
            blockers = run.get("blockers") or []
            first = blockers[0]["summary"] if blockers else ""
            return Item(
                key=key,
                severity="stuck",
                kind="prrun",
                rank=4,
                title=f"{label} converge is contested — do not re-run",
                why=(
                    "a blocker came back unchanged after a fix attempt, so the fixer and the "
                    "rubric disagree and re-running cannot settle it"
                    + (f". First blocker: {first}" if first else "")
                ),
                since=at,
                url=url,
            )
        if stop == "needs-input":
            questions = run.get("questions") or []
            return Item(
                key=key,
                severity="attention",
                kind="prrun",
                rank=8,
                title=f"{label} converge is waiting on a decision",
                why=(
                    questions[0]
                    if questions
                    else "the fixer hit a design decision and refused to guess"
                )
                + " — answer in its session",
                since=at,
                url=url,
            )
        if stop == "needs-approval":
            budget = run.get("budget")
            spent = f"its {budget}-cycle budget" if budget else "its cycle budget"
            return Item(
                key=key,
                severity="attention",
                kind="prrun",
                rank=9,
                title=f"{label} converge spent {spent} short of ready",
                why="approve more cycles in its session, or take the branch over",
                since=at,
                url=url,
            )
        failed = FAILED_STOPS.get(stop)
        if failed and not run.get("moved"):
            severity, rank, what, why = failed
            return Item(
                key=key,
                severity=severity,
                kind="prrun",
                rank=rank,
                title=f"{label} converge stopped: {what}",
                why=why,
                since=at,
                url=url,
            )
        if run.get("dead"):
            return Item(
                key=key,
                severity="attention",
                kind="prrun",
                rank=7,
                title=f"{label} {run.get('stage') or 'a run'} died mid-run",
                why=(
                    "the run stopped stamping and its owner process is gone, so the worktree "
                    "state is unknown — look at it before re-running anything"
                ),
                since=at,
                url=url,
            )
        if run.get("phase") == "awaiting-approval":
            return Item(
                key=key,
                severity="attention",
                kind="prrun",
                rank=7,
                title=f"a /pr plan on {branch} is waiting for approval",
                why="no code exists yet; the run is parked until the plan is read in its session",
                since=at,
                url=url,
            )
        return None

    def _state_view(self) -> dict:
        """Returns where the durable state lives and whether it is empty."""
        return {"dir": str(todos.state_dir()), "empty": state.is_empty()}

    def _coordinator_view(self) -> dict | None:
        """Returns the coordinator's session, supervisor status and last report."""
        if self.cfg.coordinator is None:
            return None
        return {
            "session": sessions.fixed_name(sessions.COORD_KIND),
            "supervisor": self.coordinator_status,
            "report": coordinator.read_report(),
        }

    def _work_cards(self) -> list[dict]:
        """Returns the saved prompts, or none when their file is unreadable."""
        # An unreadable card file draws as empty. The board log and any change to it say why.
        try:
            return todos.load()
        except UnreadableState:
            return []

    def _todos_view(self) -> list[dict]:
        """Returns the saved prompts, each stamped with whether its session is live."""
        items = self._work_cards()
        live = {s.name for s in self._sessions_live()}
        for item in items:
            item["running"] = bool(item.get("session")) and item["session"] in live
            # Until the backend has answered once, a session's state is unknown,
            # which the page must not draw as ended.
            item["session_unknown"] = bool(item.get("session")) and not self._live_read_ok
        return items

    def _backlog_counts(self) -> dict[str, int]:
        """Returns pending prompt counts per subject, or `{}` when they cannot be read."""
        try:
            return backlog.counts()
        except (OSError, RuntimeError):
            return {}

    def _trash_view(self) -> list[dict]:
        """Returns removed work cards and dismissed pull requests, newest first."""
        try:
            items = todos.recently_removed()
        except UnreadableState:
            items = []
        live = {s.name for s in self._sessions_live()}
        for item in items:
            item["running"] = bool(item.get("session")) and item["session"] in live
        try:
            dismissed = workflow.recently_dismissed()
        except UnreadableState:
            dismissed = []
        # Dismissing a pull request ends its sessions, so none is running.
        for entry in dismissed:
            items.append(
                {
                    "pr": str(entry.get("pr")),
                    "title": str(entry.get("title") or ""),
                    "kinds": list(entry.get("kinds") or []),
                    "removed_at": entry.get("removed_at"),
                    "running": False,
                }
            )
        items.sort(key=lambda i: i.get("removed_at") or 0, reverse=True)
        return items

    def lane_pool(self):
        """Returns the build-lane pool this board can resize, or None."""
        pools = self.cfg.pools_of("slots")
        return pools[0] if pools else None

    def _prompt_settings(self) -> dict:
        mode = claude.permission_mode()
        return {
            "prompts": "off" if mode == claude.PROMPTS_OFF_MODE else "on",
            "permission_mode": mode,
        }

    def _app_run_lanes(self) -> list[dict]:
        if self.appruns is None:
            return []
        return [
            {
                "id": lane.id,
                "label": lane.label,
                "platform": lane.platform,
                "pr_labels": list(lane.pr_labels),
                "default": lane.default,
                "pair": lane.pair,
                "preferred": lane.preferred,
                "empty_log_note": lane.empty_log_note,
            }
            for lane in self.appruns.cfg.lanes
        ]

    def _lane_settings(self) -> dict:
        pool = self.lane_pool()
        if pool is None or not pool.total:
            return {}
        total = settings.lane_total(pool.total)
        return {
            "lanes": total,
            "lanes_max": pool.total,
            "lanes_min": lanes.MIN_LANES,
            "lanes_agents": lanes.agent_cap(total, pool.reserve),
        }

    def apply_lane_cap(self, stop_lanes: object = ()) -> dict | None:
        """Puts the stored lane cap back in force, stopping only `stop_lanes`.

        A busy lane not named in `stop_lanes` is taken once its build ends.
        """
        pool = self.lane_pool()
        if pool is None or not pool.total:
            return None
        total = settings.lane_total(pool.total)
        if total >= pool.total and not stop_lanes:
            return None
        return lanes.apply(
            Path(pool.dir),
            lambda: settings.lane_total(pool.total),
            pool.total,
            pool.reserve,
            stop_lanes=stop_lanes,
        )

    def forget_sessions(self) -> None:
        """Drops the live-session cache, so a dismiss is visible on the next poll."""
        with self._memo_lock:
            self._sessions_epoch += 1
        self._live_sessions = (0.0, [])
        self._live_read_ok = False
        with self._memo_lock:
            self._memo = None

    def _sessions_live(self) -> list:
        ts, cached = self._live_sessions
        now = time.time()
        if now - ts < SESSIONS_LIVE_SECONDS:
            return cached
        epoch = self._sessions_epoch
        try:
            live = backends.current().live()
        except (sessions.SessionError, subprocess.SubprocessError):
            # Serve the last known list without restamping it, so the next poll
            # retries. A failed read never means "no sessions".
            return cached
        # `/clear` moves a conversation to a new id, readable only while its process
        # lives. The cache just throttles the `ps` onto a background thread.
        self.cache.get(
            "conversations",
            CONVERSATION_FOLLOW_SECONDS,
            lambda: conversations.follow(live),
            background=True,
        )
        if epoch == self._sessions_epoch:
            self._live_sessions = (now, live)
        self._live_read_ok = True
        return live

    def _long_hold_item(
        self, slot, where: str, wedge: LaneActivity | None, cfg, lane_name: str, prefix: str
    ) -> Item:
        """Returns an item for a lane past its pool's mark, as wedged or merely slow."""
        mark = fmt_short(cfg.long_hold_seconds)
        if wedge is None:
            return Item(
                key=f"{prefix}lane-{slot.n}-long",
                severity="attention",
                kind="lane",
                rank=11,
                title=f"{lane_name} has been held a long time",
                why=(
                    f"pid {slot.pid} has held it for longer than this pool's {mark} mark. "
                    "A running build cannot be handed over, so nothing can free it but the "
                    "build itself."
                ),
                since=slot.since,
                meta=where,
                command=f"ps -o etime=,command= -p {slot.pid}",
            )
        spent = (
            f"{wedge.cpu_seconds:.0f}s of CPU time in total"
            if wedge.cpu_seconds is not None
            else "no measurable CPU time"
        )
        target = wedge.idle_pid if wedge.idle_pid is not None else slot.pid
        deepest = (
            f"The deepest idle process under it is {wedge.idle_name} (pid {wedge.idle_pid}), "
            "which is the one to kill: killing the wrapper holding the lane would leak the "
            "lane instead of freeing it."
            if wedge.idle_pid is not None and wedge.idle_depth > 0
            else "Nothing is left under it, so the holder itself is all there is to kill."
        )
        return Item(
            key=f"{prefix}lane-{slot.n}-long",
            severity="stuck",
            kind="lane",
            rank=5,
            title=f"{lane_name} is over budget and nothing in it is running",
            why=(
                f"pid {slot.pid} is past this pool's {mark} mark and its whole process tree "
                f"({wedge.processes} process(es)) is using {wedge.cpu_percent:.1f}% CPU, with "
                f"{spent}. That is what a wedged build looks like rather than a slow one. "
                + deepest
            ),
            since=slot.since,
            meta=wedge.idle_command or where,
            command=f"kill {target}",
        )

    # -- what needs a decision ---------------------------------------------

    def _pool_items(self, panel: Panel, wedged: dict, *, primary: bool, now: float) -> list[Item]:
        """Returns the items one slots pool's lanes and queue raise.

        Keys carry the pool name for every pool but the primary, so two pools'
        lane 2 never share a key.
        """
        items: list[Item] = []
        data = panel.data or {}
        cfg = self._pool_cfg(panel.title)
        prefix = "" if primary else f"{_slug(panel.title)}-"

        def lane_name(n: int) -> str:
            return f"Lane {n}" if primary else f"Lane {n} of {panel.title}"

        for slot in data.get("slots") or []:
            if not slot.occupied:
                continue
            if slot.pid is None:
                items.append(
                    Item(
                        key=f"{prefix}lane-{slot.n}-malformed",
                        severity="attention",
                        kind="lane",
                        rank=13,
                        title=f"{lane_name(slot.n)} is held by something the board cannot name",
                        why=f"{slot.malformed}. The lane is taken either way.",
                        since=slot.since,
                    )
                )
                continue
            age = None if slot.since is None else max(0.0, now - slot.since)
            where = f"{slot.label or 'unlabelled'} · {slot.worktree or 'unknown worktree'}"
            if slot.alive is False:
                items.append(
                    Item(
                        key=f"{prefix}lane-{slot.n}",
                        severity="attention",
                        kind="lane",
                        rank=10,
                        title=f"{lane_name(slot.n)} is held by a process that is gone",
                        why=(
                            f"pid {slot.pid} exited without releasing it. The next build "
                            "to ask for a lane reclaims it automatically, so this only "
                            "costs while nothing is building."
                        ),
                        since=slot.since,
                        meta=where,
                    )
                )
            elif slot.held:
                # Held on purpose by the board, so its age is not news.
                continue
            elif age is not None and age > cfg.long_hold_seconds:
                items.append(
                    self._long_hold_item(
                        slot, where, wedged.get(str(slot.n)), cfg, lane_name(slot.n), prefix
                    )
                )

        for waiter in data.get("waiters") or []:
            if not waiter.alive or waiter.arrival is None:
                continue
            if max(0.0, now - waiter.arrival) < cfg.slow_wait_seconds:
                continue
            items.append(
                Item(
                    key=f"{prefix}waiter-{waiter.pid}",
                    severity="attention",
                    kind="queue",
                    rank=12,
                    title=(
                        f"{waiter.label or 'a build'} has been waiting for "
                        + ("a lane" if primary else f"a lane in {panel.title}")
                    ),
                    why=(
                        f"pid {waiter.pid} is number {waiter.rank} in the queue "
                        f"at {waiter.priority} priority."
                    ),
                    since=waiter.arrival,
                    meta=waiter.branch or waiter.worktree,
                )
            )
        return items

    def _items(
        self, now: float, panels: dict[str, Panel], worktrees: list, pulls: list
    ) -> list[Item]:
        items: list[Item] = trunkred.items(
            now,
            (panels["trunk_red"].data or {}).get("claims") or [],
            self.cfg.trunk,
            self.cfg.trunk_red.script if self.cfg.trunk_red else "",
        )
        processes = panels["processes"].data or {}
        activity = processes.get("lane_activity") or {}
        gate_cfg = self.cfg.gate
        by_path = {w.path: w for w in worktrees}

        for panel in [panels["lanes"], *(panels["lanes_extra"].data or [])]:
            if not panel.present:
                continue
            items.extend(
                self._pool_items(
                    panel,
                    {n: a for n, a in (activity.get(panel.title) or {}).items() if a.wedged},
                    primary=panel.name == "lanes",
                    now=now,
                )
            )

        outside = processes.get("active_count") or 0
        # Only the alarm state raises a card. Uncapped work on a coping machine is
        # shown in the panel only.
        if outside and processes.get("level") == "alarm":
            running = [h for h in (processes.get("unslotted") or []) if h.activity == ACTIVE]
            where = ", ".join(sorted({h.worktree or h.name for h in running}))
            builds = "build is" if outside == 1 else "builds are"
            items.append(
                Item(
                    key="processes-unslotted",
                    severity="stuck",
                    kind="process",
                    rank=4,
                    title=f"{outside} {builds} running outside the cap while the machine struggles",
                    why=(
                        "These builds hold no lane, so the cap never saw them and the lanes "
                        "above read calm while they run. "
                        + (processes.get("level_reason") or "The machine is under strain.")
                    ),
                    meta=where or None,
                    command="ps -Aww -o pid,ppid,pcpu,rss,command | sort -k3 -rn | head -20",
                )
            )
        # Leftovers are worth reaping but never urgent: nothing waits on them.
        leftovers = processes.get("remnant_count") or 0
        pids = processes.get("remnant_pids") or []
        if leftovers and pids:
            held = processes.get("remnant_rss_mb") or 0
            items.append(
                Item(
                    key="processes-remnants",
                    severity="attention",
                    kind="process",
                    rank=16,
                    title=(
                        f"{leftovers} idle leftover{'' if leftovers == 1 else 's'} "
                        f"{'is' if leftovers == 1 else 'are'} holding {fmt_mb(held)}"
                    ),
                    why=(
                        "Each one is idle and has lost the caller that was waiting on it, so "
                        "nothing will collect its output. Killing them frees the memory and "
                        "affects nothing else."
                    ),
                    meta=", ".join(
                        sorted(
                            {
                                h.worktree or h.name
                                for h in (processes.get("unslotted") or [])
                                if h.activity == REMNANT
                            }
                        )
                    )
                    or None,
                    command="kill " + " ".join(str(pid) for pid in pids),
                )
            )

        for panel in panels["pools"].data or []:
            data = panel.data or {}
            pool = next((p for p in self.cfg.pools if p.name == panel.title), None)
            for lease in data.get("leases") or []:
                if lease.owner is None or lease.alive is not False:
                    continue
                items.append(
                    Item(
                        key=f"lease-{panel.title}-{lease.key}",
                        severity="stuck",
                        kind="lease",
                        rank=2,
                        title=f"A {panel.title} lease is held by a process that is gone",
                        why=(
                            f"{lease.key} is leased to pid {lease.owner}, which is not running. "
                            "Until it is released the device is unavailable to everything else."
                        ),
                        since=lease.since,
                        meta=", ".join(f"{k} {v}" for k, v in lease.extra.items()) or None,
                        command=release_command(pool, lease.key),
                    )
                )

        for worktree in worktrees:
            if worktree.verdict in ("failed", "mutated"):
                items.append(
                    Item(
                        key=f"gate-{worktree.name}",
                        severity="stuck",
                        kind="gate",
                        rank=1,
                        title=f"The gate in {worktree.name} is red",
                        why=worktree.verdict_detail,
                        meta=worktree.branch,
                        command=template(
                            gate_cfg.verify_command if gate_cfg else None, worktree.path
                        ),
                    )
                )

        passed, after = {
            "artifacts": ("passed its gate", "the gate has to run again after that"),
            "checks": ("passed its checks", "its checks run again on the rebased branch"),
            "none": ("is up for review", "it needs a fresh look after that"),
        }[self.cfg.verdict]
        self_review = self.cfg.github.self_review if self.cfg.github else None
        for pull in pulls:
            if self_review is not None and pull.verdict == "checks_self_review":
                items.append(
                    Item(
                        key=f"self-review-{pull.number}",
                        severity="attention",
                        kind="pr",
                        rank=12,
                        title=f"#{pull.number} is waiting on its author's self-review",
                        why=(
                            f"{pull.verdict_detail}. Posting {self_review.comment} on the pull "
                            "request clears it."
                        ),
                        since=pull.updated_ts,
                        meta=pull.title,
                        url=pull.url,
                    )
                )
            if pull.bucket != "green":
                continue
            worktree = by_path.get(pull.worktree) if pull.worktree else None
            base = pull.base or self.cfg.github.trunk
            if pull.mergeable == "CONFLICTING":
                items.append(
                    Item(
                        key=f"pr-{pull.number}",
                        severity="stuck",
                        kind="pr",
                        rank=3,
                        title=f"#{pull.number} {passed} but conflicts with {base}",
                        why=(
                            f"{base} moved underneath it. It cannot be merged until the "
                            f"conflict is resolved, and {after}."
                        ),
                        since=pull.updated_ts,
                        meta=pull.title,
                        url=pull.url,
                        command=(
                            f"git -C {worktree.path} rebase origin/{base}" if worktree else None
                        ),
                    )
                )
            elif (
                self.cfg.verdict == "artifacts"
                and pull.behind_trunk is not None
                and pull.behind_trunk >= self.cfg.github.behind_warn
            ):
                items.append(
                    Item(
                        key=f"pr-{pull.number}",
                        severity="attention",
                        kind="pr",
                        rank=16,
                        title=f"#{pull.number} passed its gate, {pull.behind_trunk} commits ago",
                        why=(
                            f"the gate passed on a tree {pull.behind_trunk} commits behind "
                            f"{self.cfg.github.trunk}, so it says nothing about how the "
                            "merged result behaves."
                        ),
                        since=pull.updated_ts,
                        meta=pull.title,
                        url=pull.url,
                        command=template(gate_cfg.copy_command if gate_cfg else None, worktree.path)
                        if worktree
                        else None,
                    )
                )

        for worktree in worktrees:
            if worktree.verdict != "stale":
                continue
            pull = next((p for p in pulls if p.worktree == worktree.path), None)
            if pull is None:
                continue
            items.append(
                Item(
                    key=f"gate-stale-{worktree.name}",
                    severity="attention",
                    kind="gate",
                    rank=14,
                    title=f"The gate artifact in {worktree.name} no longer matches the tree",
                    why=worktree.verdict_detail + ". A stale artifact is not a pass.",
                    meta=worktree.branch,
                    url=pull.url,
                    command=template(gate_cfg.copy_command if gate_cfg else None, worktree.path),
                )
            )

        for pull in pulls:
            if pull.bucket != "stale":
                continue
            items.append(
                Item(
                    key=f"pr-idle-{pull.number}",
                    severity="attention",
                    kind="pr",
                    rank=30,
                    title=f"#{pull.number} has not moved in {idle_days(pull, now):.0f} days",
                    why=f"{behind_word(pull.behind_trunk, self.cfg.github.trunk)}, "
                    f"{mergeable_word(pull.mergeable)}",
                    since=pull.updated_ts,
                    meta=pull.title,
                    url=pull.url,
                )
            )

        items.sort(key=lambda i: (i.rank, i.since if i.since is not None else float("inf")))
        return items


# -- joins and derivations --------------------------------------------------


def describe_heads(pulls: list[PullRequest], root) -> list[PullRequest]:
    """Adds each head sha's subject and date, in one `git log` over the shared object store.

    `--ignore-missing` stops one unfetched remote head from failing the whole list.
    """
    wanted = {
        head["sha"]
        for pull in pulls
        for head in (pull.local_head, pull.remote_head)
        if head and head.get("sha")
    }
    if not wanted:
        return pulls
    described: dict[str, dict] = {}
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv, shas matched below
            [
                "git",
                "-C",
                str(root),
                "log",
                "--no-walk",
                "--ignore-missing",
                "--format=%H%x09%ct%x09%s",
                *sorted(wanted),
            ],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
        for line in proc.stdout.splitlines():
            sha, _, rest = line.partition("\t")
            stamp, _, subject = rest.partition("\t")
            if sha not in wanted:
                continue
            described[sha] = {
                "subject": subject,
                "ts": float(stamp) if stamp.isdigit() else None,
            }
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return pulls

    def fill(head: dict | None) -> dict | None:
        if not head or not head.get("sha"):
            return None
        return {**head, **described.get(head["sha"], {})}

    return [
        dataclasses.replace(p, local_head=fill(p.local_head), remote_head=fill(p.remote_head))
        for p in pulls
    ]


HISTORY_LIMIT = 30


def branch_history(root, pull: dict, remote: str = "origin") -> list[dict] | None:
    """Returns a pull request's own commits, newest first, or None when the head is unknown.

    Walks from the local head when there is one, so unpushed commits are listed and
    flagged, and stops at the base branch's remote ref.
    """
    local = (pull.get("local_head") or {}).get("sha")
    pushed = (pull.get("remote_head") or {}).get("sha")
    tip = local or pushed
    if not tip:
        return None
    stop = [f"^{remote}/{pull['base']}"] if pull.get("base") else []

    def git(*args: str) -> list[str] | None:
        try:
            proc = subprocess.run(  # noqa: S603 - fixed argv, shas come from the snapshot
                ["git", "-C", str(root), *args],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        return proc.stdout.splitlines() if proc.returncode == 0 else None

    lines = git("log", f"-n{HISTORY_LIMIT}", "--format=%H%x09%ct%x09%s", tip, *stop, "--")
    if lines is None:
        return None
    unpushed: set[str] = set()
    if local and pushed and local != pushed:
        # An unfetched remote head yields nothing here rather than flagging every
        # commit as unpushed.
        unpushed = set(git("rev-list", local, f"^{pushed}", *stop, "--") or [])
    commits = []
    for line in lines:
        sha, _, rest = line.partition("\t")
        stamp, _, subject = rest.partition("\t")
        commits.append(
            {
                "sha": sha,
                "subject": subject,
                "ts": float(stamp) if stamp.isdigit() else None,
                "unpushed": sha in unpushed,
            }
        )
    return commits


PASSING = ("verified", "checks_passed")
# Green because the next step is a human review, but not mergeable until the
# self-review check passes.
AWAITING_REVIEW = ("checks_self_review",)


def check_detail(pull: PullRequest, cfg) -> str:
    """Returns one sentence on why a pull request's checks give their verdict."""
    which = (
        f"the required checks ({', '.join(cfg.required_checks)})"
        if cfg.required_checks
        else "every check"
    )
    detail = {
        "passed": f"{which} passed on the head commit",
        "failed": f"failing on the head commit: {', '.join(pull.checks_failing)}",
        "running": "a check is still running, or has not reported, on the head commit",
        "none": "GitHub reports no checks on the head commit, so nothing has verified it",
        "self_review": f"{which} passed on the head commit, and "
        f"{cfg.self_review.check if cfg.self_review else 'the self-review check'} waits on "
        "the author's self-review",
    }[pull.checks]
    return f"{detail}. {pull.checks_detail}" if pull.checks_detail else detail


def attach_worktree(pull: PullRequest, worktree, cfg, now: float) -> PullRequest:
    if cfg.verdict == "checks":
        verdict, detail = f"checks_{pull.checks}", check_detail(pull, cfg)
    elif cfg.verdict == "none":
        verdict, detail = (
            "none",
            "this board has no verdict source, so only the review state counts",
        )
    elif worktree is None:
        verdict = "no_worktree"
        detail = "there is no local worktree on this branch, so its gate state is unknown"
    else:
        verdict, detail = worktree.verdict, worktree.verdict_detail
    found = (
        {"worktree": worktree.path, "behind_trunk": worktree.behind, "gates": worktree.gates}
        if worktree is not None
        else {}
    )
    return dataclasses.replace(
        pull,
        **found,
        verdict=verdict,
        verdict_detail=detail,
        bucket=bucket_for(pull, verdict, cfg, now),
    )


def idle_days(pull: PullRequest, now: float) -> float:
    if pull.updated_ts is None:
        return 0.0
    return max(0.0, (now - pull.updated_ts) / 86400.0)


def on_author(pull: PullRequest, cfg) -> bool:
    """Whether GitHub's review sent the pull request back to its author.

    Ignored under the `artifacts` verdict, where the gate artifact decides.
    """
    return cfg.verdict != "artifacts" and pull.review == "CHANGES_REQUESTED"


def bucket_for(pull: PullRequest, verdict: str, cfg, now: float) -> str:
    """Returns the pull request's column: `green`, `stale` or `active`.

    With no verdict source, a pull request is green once it is neither a draft
    nor sent back with changes requested.
    """
    if verdict in (*PASSING, *AWAITING_REVIEW) and not on_author(pull, cfg):
        return "green"
    if idle_days(pull, now) >= cfg.stale_days:
        return "stale"
    if verdict == "none" and not pull.draft and not on_author(pull, cfg):
        return "green"
    return "active"


def is_ready(pull: PullRequest, cfg: BoardConfig) -> bool:
    """Whether a pull request can be merged as it stands.

    A stacked pull request never qualifies: it would merge into its parent, not the
    trunk. Under a GitHub verdict a required review holds it back but trunk distance
    does not, since the checks ran on the merge result.
    """
    if pull.bucket != "green" or pull.draft or pull.verdict in AWAITING_REVIEW:
        return False
    if cfg.github and pull.base and not cfg.github.is_trunk(pull.base):
        return False
    if pull.mergeable != "MERGEABLE":
        return False
    if cfg.verdict != "artifacts":
        return pull.review != "REVIEW_REQUIRED"
    behind = pull.behind_trunk
    return behind is not None and behind < (cfg.github.behind_warn if cfg.github else 25)


def release_command(pool: PoolConfig | None, key: str) -> str | None:
    if pool is None or not pool.release_command:
        return None
    return " ".join(part.replace("{key}", key) for part in pool.release_command)


def template(command: str | None, worktree: str) -> str | None:
    if not command:
        return None
    return command.replace("{worktree}", worktree)


def behind_word(behind: int | None, trunk: str) -> str:
    if behind is None:
        return f"its distance from {trunk} is unknown, because it has no local branch"
    return f"{behind} commits behind {trunk}"


def mergeable_word(state: str) -> str:
    return {
        "MERGEABLE": "no conflicts",
        "CONFLICTING": "conflicts with trunk",
        "UNKNOWN": "GitHub is still working out whether it merges",
    }.get(state, state.lower())


def _pool_summary(panel: Panel) -> dict:
    """Returns a further slots pool's busy, total and waiting counts."""
    data = panel.data or {}
    slots = data.get("slots") or []
    waiters = [w for w in (data.get("waiters") or []) if w.alive and w.rank]
    return {
        "name": panel.title,
        "busy": sum(1 for s in slots if s.occupied and s.alive is not False),
        "total": len(slots),
        "waiting": len(waiters),
    }


def verdict_line(
    items,
    ready,
    green_not_ready,
    waiters,
    running,
    slots,
    unslotted=0,
    unslotted_level="quiet",
    extra_pools=(),
) -> list[VerdictSegment]:
    """Returns the summary line: what is stuck and what is ready to merge."""
    stuck = [i for i in items if i.severity == "stuck"]
    segments = [
        VerdictSegment("bad", len(stuck), "stuck")
        if stuck
        else VerdictSegment("ok", None, "nothing is stuck")
    ]
    segments.append(VerdictSegment("ok" if ready else "idle", len(ready), "ready to merge"))
    if green_not_ready:
        segments.append(VerdictSegment("warn", len(green_not_ready), "green but not mergeable"))
    if waiters:
        earliest = min(w.arrival for w in waiters if w.arrival is not None)
        segments.append(VerdictSegment("warn", len(waiters), "waiting", "worst", earliest))
    else:
        segments.append(VerdictSegment("idle", None, "nobody is waiting"))
    # Counts reserved lanes too, or a reserved-lane build reads as "4 of 3 running".
    segments.append(VerdictSegment("accent", len(running), f"of {len(slots)} lanes running"))
    # Active builds only, never parked daemons or leftovers. Loud only in alarm.
    if unslotted:
        tone = "bad" if unslotted_level == "alarm" else "idle"
        segments.append(VerdictSegment(tone, unslotted, "building outside the cap"))
    for pool in extra_pools:
        if not pool["busy"] and not pool["waiting"]:
            continue
        waiting = pool["waiting"]
        segments.append(
            VerdictSegment(
                "idle",
                None,
                f"{pool['busy']}/{pool['total']} {pool['name']} busy",
                f"{waiting} waiting" if waiting else None,
            )
        )
    return segments


def _slug(name: str) -> str:
    """Returns a pool name as a lowercase key fragment."""
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") or "pool"


def fmt_mb(mb: float | None) -> str:
    """Formats megabytes, switching to GB from 1024 MB."""
    if mb is None:
        return "—"
    return f"{mb / 1024.0:.1f} GB" if mb >= 1024 else f"{round(mb)} MB"


def fmt_short(seconds: float | None) -> str:
    if seconds is None:
        return "—"
    seconds = max(0, int(round(seconds)))
    if seconds < 60:
        return f"{seconds}s"
    if seconds < 3600:
        return f"{round(seconds / 60)}m"
    if seconds < 86400:
        return f"{seconds // 3600}h"
    return f"{seconds // 86400}d"
