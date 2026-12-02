"""Composes one board snapshot from whichever providers the config named.

This is where the honest-absence rule is actually enforced. Every panel is built
from a provider that may not exist, may have failed, or may be mid-refresh, and
each of those three is a different thing to say. Nothing here invents a value to
fill a gap: a panel with no provider says so, a panel whose provider failed says
what failed and how old the value it is still showing is, and a panel that has
never had a value says it is loading.

The joins live here too, because none of them belong to a single provider: a PR
gets its gate verdict from a worktree, its distance from trunk from a batched
`for-each-ref`, and its bucket from all three.
"""

from __future__ import annotations

import dataclasses
import re
import subprocess
import threading
import time
from pathlib import Path

import actions.claude
import backends
import backlog
import conversations
import coordinator
import features
import lanes
import platforms
import sessions
import settings
import state
import todos
import trunkred
import workflow
from cache import Cache
from config import BoardConfig, PoolConfig
from model import (
    Item,
    LaneActivity,
    Panel,
    PullRequest,
    VerdictSegment,
    find_pull,
    jsonable,
)
from providers import prruns
from providers.accounts import AccountsProvider
from providers.appruns import AppRunProvider
from providers.exec_provider import ExecProvider
from providers.github import GitHubPRProvider, to_pull_request
from providers.leases import LeasePoolProvider
from providers.processes import (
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
from providers.slots import SlotPoolProvider, typical_holds
from providers.trunkred import TrunkRedProvider
from providers.worktrees import WorktreeProvider

# Cleanliness is the one per-worktree cost, so it is scoped to the worktrees
# something else already points at, and bounded even then.
MAX_CLEAN_CHECKS = 80


# How long an assembled snapshot may be handed out again. Comfortably under the
# page's 2s poll, so it only ever collapses the requests of a single poll.
SNAPSHOT_MEMO_SECONDS = 1.0

# How long the live-session list is reused. The window a session created
# somewhere the board did not watch takes to reach a card, so it is short —
# every handler that creates or ends one drops the cache outright rather than
# waiting this out.
SESSIONS_LIVE_SECONDS = 10.0

# How often a live session is asked whether its conversation has moved. Costs
# a `ps` over the whole machine, so it rides the cache's pool rather than the
# poll. See `_sessions_live`.
CONVERSATION_FOLLOW_SECONDS = 10.0

# Threads the cache refreshes background keys on. One per key that can be in
# flight at once — the process table, the merge queue, the Claude accounts, the
# worktree fleet, its cleanliness scan and the conversation follow — with room
# to spare, because a key that finds no thread is not slow, it is stale: it
# waits behind whichever refresh is running and serves its old value until one
# frees up. The work is a subprocess and therefore almost entirely waiting, so
# the threads cost little beyond their stacks.
BACKGROUND_WORKERS = 8


class Board:
    """Owns the providers and the cache, and produces snapshots."""

    def __init__(self, cfg: BoardConfig) -> None:
        self.cfg = cfg
        self.features = features.of(cfg)
        # Before anything names a session: the names are this board's alone.
        sessions.adopt(cfg.name)
        actions.claude.adopt(cfg.claude, cfg.trunk_red.session_env if cfg.trunk_red else ())
        self.cache = Cache(name=cfg.name, workers=BACKGROUND_WORKERS)
        # The last assembled snapshot, reused for a beat. See `snapshot`.
        self._memo: tuple[float, int, dict] | None = None
        self._memo_lock = threading.Lock()
        # The first slots pool is the primary one and keeps the panel names the
        # page and the tests already know. Any further pool is a real semaphore
        # with its own size, queue and holds, reported beside it rather than
        # folded into it: a lint waiting on an analyzer lane is not a compile
        # lane being busy, and one number covering both describes neither.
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
        # A short-lived cache of the live zmx sessions, shared by every state
        # poll so the merged-pull join does not add a zmx list per request.
        self._live_sessions: tuple[float, list] = (0.0, [])
        # Bumped by `forget_sessions`. A read or a build already under way on
        # another request thread saw the sessions from before the forget, and
        # storing its answer afterwards would put a removed card back for a
        # whole cache window, so each one only stores if this has not moved.
        self._sessions_epoch = 0
        # Whether the backend has ever answered.
        self._live_read_ok = False
        self.processes = ProcessProvider(cfg.processes) if cfg.processes else None
        self.appruns = AppRunProvider(cfg.appruns) if cfg.appruns else None
        self.accounts = AccountsProvider(cfg.accounts) if cfg.accounts else None
        self.trunk_red = (
            TrunkRedProvider(cfg.trunk_red, todos.main_checkout(cfg.repo_root))
            if cfg.trunk_red
            else None
        )
        # What the trunk-red supervisor last saw and did, written by its own
        # thread and only read here. Empty until its first tick.
        self.trunk_red_status: dict = {}
        # The coordinator's, the same way.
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
        """The lane log, reduced to what each label typically takes.

        The raw events are deliberately not carried in the snapshot. A thousand
        of them ride in every poll for a panel the page does not draw, and the
        only thing read from them is the per-label typical. `/api/history` still
        serves the events themselves for anyone who wants them.
        """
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
        """One further slots pool: its lanes and its own typical durations.

        The typicals ride inside the pool's own panel rather than in a second
        top-level history panel, because they are only ever read beside these
        lanes and a pool's own log is the only honest source for them.
        """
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
        """The config of the slots pool with this name, falling back to the primary.

        A pool's own `long_hold_seconds` is what its lanes are judged against:
        a 40-second lint and a 30-minute cross-compile share no useful mark.
        """
        for provider in [self.slots, *self.extra_slots] if self.slots else []:
            if provider.name == name:
                return provider.cfg
        return self.slots.cfg

    def _absent(self, name: str, title: str, reason: str) -> Panel:
        return Panel(name=name, title=title, present=False, ok=False, reason=reason)

    def trunk_red_entry(self, *, blocking: bool = False):
        """The open claims as last read, or None when there is no record to read.

        One cache key for the page and the supervisor, so the two never disagree
        about which claims are open and the script runs once per TTL between them.
        """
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
            # Configured but failing: a fault to show, never the hidden state.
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
                "lead_session": sessions.fixed_name(sessions.TRUNK_RED_KIND),
                "supervisor": self.trunk_red_status,
            },
        )

    # -- the snapshot ------------------------------------------------------

    def pull(self, number: str) -> dict | None:
        """The pull request numbered `number` in the current snapshot, or None."""
        return find_pull(self.snapshot().get("pulls") or [], number)

    def snapshot(self, *, blocking: bool = False) -> dict:
        """The whole board, assembled from the panel caches.

        Memoised for a beat, because assembling it is not free and the page asks
        for it twice in the same breath: `/api/state` serves it, and
        `/api/workflow` — fired from the same 2s poll — needs the pull requests
        out of it. Each build judges every worktree in the fleet and lays out a
        payload of a few hundred kilobytes, so building it once per poll instead
        of twice halves that whole cost.

        The memo is shorter than the poll, so no reader waits longer for a
        reading than they did before. It is dropped the moment any panel is
        expired, which is what an action does when it needs the next poll to
        show its result, and it is bypassed entirely for `blocking` callers such
        as `--dump-state` that have no later poll to correct them.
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
        # A shallow copy: the state handler pops `now` out to hash the rest and
        # puts it back, and that must not reach the next reader's copy. The
        # clock itself is re-read, so a memoised snapshot never hands back a
        # stale "now" for the page to measure its own lag against.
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

        # Every further slots pool, each carrying its own lanes, queue and
        # typical durations, so the page can draw it in the same idiom without
        # any of them borrowing the primary pool's numbers.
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

        # Primed before the worktrees because the cleanliness scan is scoped to
        # the worktrees that have a PR, and on a cold start it would otherwise
        # have nothing to scope by and walk the whole fleet.
        gh_entry = self._prime_github(blocking=blocking)
        panels["processes"] = self._process_panel(
            panels["lanes"], extra_lane_panels, now, blocking=blocking
        )
        worktrees, wt_panel = self._worktree_panel(blocking=blocking)
        panels["worktrees"] = wt_panel

        pulls, gh_panel = self._github_panel(gh_entry, worktrees, now)
        pulls.extend(self._session_held_pulls(pulls))
        pulls.sort(key=lambda p: -p.number)
        open_pulls = [p for p in pulls if p.state == "OPEN"]
        panels["github"] = gh_panel

        if self.appruns is not None:
            panels["appruns"] = self._panel(
                "appruns",
                "App runner",
                "appruns",
                self.appruns.cfg.ttl,
                self.appruns.read,
                blocking=blocking,
            )

        # In the background, because the account tool reads a handful of files
        # per account and a poll must never wait on it.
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
        # The count, not the list: the list is truncated to what the panel shows,
        # and a verdict that says 8 beside a panel saying 12 is worse than none.
        # The count of builds actually running outside the cap. Parked daemons
        # and idle leftovers are in the panel with their own lines; putting them
        # in this number would be claiming work that is not happening.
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
                    # What the buttons type, so each one can say so.
                    "actions": dict(self.cfg.actions.commands),
                    "work_prefix": self.cfg.work.prefix,
                    "gate_run": self.cfg.gate.run if self.cfg.gate else None,
                    "sessions": {
                        "pr_prefix": sessions.pr_prefix(),
                        "ask": sessions.fixed_name(sessions.ASK_KIND),
                        "coordinator": sessions.fixed_name(sessions.COORD_KIND),
                    },
                },
                # What this board's config turns on. The page draws nothing for a
                # feature that is off, and the server refuses its routes.
                "features": self.features,
                "capabilities": {
                    # The desktop controls this machine can serve. The page hides
                    # the others rather than offering a button that only errors.
                    "desktop": platforms.capabilities(self.cfg.terminal),
                    "reprioritize": (lanes_data.get("control") or {}),
                    # Per pool, because a control script can know how to reorder
                    # one queue and have no way to name another.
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
                # The configured app-run lanes, in order: what each is called,
                # which pull requests it suits and what its runner page offers.
                "appRunLanes": self._app_run_lanes(),
                # Which pull requests are held at the top of their column. A
                # list of its own rather than a field on each pull, because a
                # pull is what GitHub said it is and a pin is this board's own
                # note about it — and because the workflow map beside it is
                # deliberately absent for a pull with nothing going on, which
                # is exactly when a pin still has to be readable.
                "pins": [str(p.number) for p in pulls if workflow.pinned(str(p.number))],
                "todos": self._todos_view(),
                "coordinator": self._coordinator_view(),
                # How many prompts each session has queued behind it, so the
                # drawer's own toggle can say so without being opened. Counts
                # only: the prompts themselves are read when the drawer opens,
                # because carrying every subject's words through a two-second
                # poll would be paying for all of them to render one.
                "backlog_counts": self._backlog_counts(),
                # What Remove can still take back. Carried in the snapshot
                # rather than fetched when the list is opened, because it is
                # opened in a hurry after a misclick and a round trip then is
                # the one moment it must not cost anything.
                "trash": self._trash_view(),
                # False until the session backend has answered once. An empty
                # session list means "none running" only when this is true.
                "sessions_known": self._live_read_ok,
                "state": self._state_view(),
                # Board-wide preferences, so the page renders what the board is
                # actually set to rather than what this browser last chose. The
                # vocabulary rides along with the value: the models a dropdown
                # may offer are the ones the launcher will accept, and deriving
                # them from one list is what keeps an option from being offered
                # and then silently ignored.
                "settings": {
                    "model": settings.model(),
                    "models": [
                        {"id": m, "label": settings.MODEL_LABELS.get(m, m)} for m in settings.MODELS
                    ],
                    # Whether sessions started now ask before acting: the
                    # operator's switch over `[claude] permission_mode`.
                    **self._prompt_settings(),
                    # How wide the machine is open for builds. The agent figure
                    # rides along because it is what the number actually costs
                    # an agent, and deriving it on the page would put the pool's
                    # reserve policy in two places.
                    **self._lane_settings(),
                },
                # Branch to open pull request, so a lane or a queued ticket can
                # say which review its build belongs to. Built once here rather
                # than scanned per row in the page.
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
        # `ps` over a couple of thousand processes takes seconds on a machine
        # that is already loaded, which is precisely when this panel matters, so
        # it never runs on the request thread.
        entry = self.cache.get(
            "processes", cfg.ttl, self.processes.read, background=True, blocking=blocking
        )
        raw = entry.value or {}
        # The lane holders are the whole point of the comparison, so a lanes
        # panel that failed leaves this one unable to answer rather than
        # reporting every build as unslotted.
        # Every pool's holders, not just the primary's. A lint holding an
        # analyzer lane is capped work, and leaving it out of this map would
        # report every lint as running outside the cap.
        owners: dict[int, int] = {}
        for panel in [lanes, *extra]:
            for slot in (panel.data or {}).get("slots") or []:
                if slot.pid is not None:
                    owners[slot.pid] = slot.n
        rows = raw.get("rows") or []
        # Gradle's client and its daemon are separate trees, so a busy daemon is
        # judged by whether anything admitted could be waiting on it.
        gradle_slotted = serves_slotted_gradle(rows, owners, cfg) if rows else False
        heavy = classify(rows, cfg, owners, gradle_slotted=gradle_slotted)
        # Keyed by pool, because lane 1 exists in every pool and a flat map
        # would have them overwrite each other.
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
        # Without the lane holders there is nothing to compare against, so every
        # build would read as unslotted. Say the comparison could not be made
        # rather than accuse all of them.
        unslotted = [h for h in heavy if not h.slotted] if lanes_known else []
        slotted = [h for h in heavy if h.slotted]
        # A build a person started in an IDE is neither: it never asked the cap
        # for permission, and it is not the fleet's work to account for. It is
        # shown in a reserved lane instead, and only what is shown there is
        # taken out of this panel, so a build with no free reserved lane to
        # appear in stays counted here rather than vanishing from the board.
        interactive = interactive_builds(rows, unslotted, cfg) if rows else []
        free_reserved = [
            slot
            for slot in (lanes.data or {}).get("slots") or []
            if slot.reserved and not slot.occupied
        ]
        shown = interactive[: len(free_reserved)]
        claimed: set[int] = set()
        for build in shown:
            # Every tree the build owns, not only the one naming the row, or the
            # rest would be drawn in a lane and counted here at the same time.
            for root in build.pids or (build.pid,):
                claimed |= subtree_pids(rows, root)
        unslotted = [h for h in unslotted if h.pid not in claimed]
        # The three sub-classes are the whole point: a headline that counts a
        # parked daemon and a corpse alongside a running build reports five
        # problems where there is one, and a reader who learns that stops
        # reading the number.
        active = [h for h in unslotted if h.activity == ACTIVE]
        daemons = [h for h in unslotted if h.activity == DAEMON]
        remnants = [h for h in unslotted if h.activity == REMNANT]
        # A daemon doing an admitted build's work is not the fleet running
        # uncapped: it is the cap's own work, in another process tree.
        serving = [h for h in unslotted if h.activity == SERVING]
        # Only the active set weighs on the alarm. Daemons are supposed to be
        # there, and a remnant is worth reaping without being worth shouting at.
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
                # The human's own builds, in the order the reserved lanes take
                # them. `interactive_unshown` is the honest remainder: those are
                # still in the rows and counts above.
                "interactive": shown,
                "interactive_unshown": len(interactive) - len(shown),
                "patterns": raw.get("patterns") or [],
            },
        )

    def _lane_activity(self, rows: list[dict], lanes: Panel, now: float) -> dict:
        """What every held lane's process tree is doing, and whether it is wedged.

        A lane holder can be alive and doing nothing at all: the sccache server
        dying under memory pressure leaves its clients blocked forever on a
        socket that will never answer, and the lane is held until someone
        notices. `alive` cannot see that and CPU can, so the two are reported as
        different things: a lane burning CPU past its mark is slow, a lane
        burning none is wedged.

        A gradle-class lane is exempt from the verdict, never from the
        measurement. Gradle hands its work to a daemon detached from the client,
        so the client's tree is idle by construction for the whole build and its
        CPU is evidence of nothing. Without the exemption every Android build
        past the mark was reported wedged while its worker burned CPU a few pids
        away, which is the worst kind of wrong for this row: it invites killing
        a build that is working.

        The lane is recognised by its own label, not by scanning its subtree for
        a marker. `serves_slotted_gradle` does the latter and has to, since it
        answers a question about daemons that have no lane of their own — but it
        matches against whole command lines, and those carry worktree paths, so
        an iOS lane in a worktree branched as `android-build-…` would match on
        its path alone and be quietly exempted. The label is set by the recipe
        that took the lane and names the command rather than where it ran.
        """
        cfg = self.cfg.processes
        mark = self._pool_cfg(lanes.title).long_hold_seconds if self.slots else 1800
        out: dict[str, LaneActivity] = {}
        for slot in (lanes.data or {}).get("slots") or []:
            if not slot.occupied or slot.alive is False or slot.since is None:
                continue
            # A lane the board holds carries the board's own pid, which is busy
            # doing something else entirely, so the tree under it says nothing
            # about this lane and the verdict would be drawn from a stranger.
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
        # Off the request thread, for the same reason the process table and the
        # merge queue are: the read is four git calls, and the ahead-behind one
        # walks every local branch in the repository. Measured at load 150 over
        # 123 worktrees and 408 branches, `worktree list` took 110-218ms and
        # `for-each-ref --format=%(ahead-behind:)` 226-402ms, so one poll in
        # every `ttl` stalled for half a second or more on work the page could
        # perfectly well have drawn a beat later. It was the last costly panel
        # still answered inline, and the only reason it stayed that way is that
        # nothing here reads as expensive until the fleet is this large.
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
                # Not "pending": these are the worktrees nothing points at, so
                # the board deliberately never spends a `git status` on them.
                "cleanliness_unchecked": sum(1 for t in trees if t["path"] not in clean),
            },
        )
        return judged, panel

    def _cleanliness(self, trees: list[dict], *, blocking: bool) -> dict[str, dict]:
        cfg = self.cfg.worktrees
        if cfg.dirty_check == "off":
            return {}
        wanted = self._interesting(trees)
        # Nothing to ask about is not an answer worth keeping for a minute. The
        # list is derived from the worktree read and the merge queue, and both
        # land in the background, so early in a board's life it is empty for a
        # reason that has nothing to do with the fleet. Cached, that emptiness
        # would outlive the reason and leave every card without a cleanliness
        # reading until `dirty_ttl` ran out.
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
        """The worktrees worth a status call: the ones with a PR or a running build."""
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
            # Nothing points anywhere yet (first poll, or no GitHub provider), so
            # fall back to the whole fleet rather than reporting nothing at all.
            wanted = [t["path"] for t in trees]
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
        raw = entry.value or {}
        pulls = []
        by_branch = {w.branch: w for w in worktrees if w.branch}
        by_head = {w.head: w for w in worktrees if w.head}
        for record in raw.get("pulls") or []:
            pull = to_pull_request(record, cfg)
            if pull is None:
                continue
            # A fork's branch name says nothing about a local branch of the same
            # name, so a fork's pull request is matched by its head commit alone.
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

    def _session_held_pulls(self, pulls: list) -> list:
        """Merged or closed pulls whose board sessions are still alive.

        Merging removes a pull from the open list at exactly the moment its
        merge session starts the interesting part — rebasing stacked children,
        closing resolved issues — so a pull with live sessions keeps its card,
        marked with its real state, until the user dismisses it. Dismissing is
        what reaps the sessions; nothing here does.
        """
        if self.github is None:
            return []
        open_numbers = {str(p.number) for p in pulls}
        out: list = []
        seen: set[str] = set()
        for sess in self._sessions_live():
            number = sess.pr
            # Work sessions are keyed by a todo id, not a pull request number,
            # so they never belong in this join (and must not cost a gh call).
            # Asked of the kind rather than of the id, which only looked like it
            # excluded them: a todo id is twelve hex characters, so roughly one
            # in three hundred is all digits and passed for a pull request.
            if sess.kind == sessions.WORK_KIND:
                continue
            if not number or not number.isdigit() or number in open_numbers or number in seen:
                continue
            seen.add(number)
            raw = self.github.lookup(number)
            if not raw:
                continue
            pull = to_pull_request(raw, self.cfg.github)
            if pull is not None and pull.state != "OPEN":
                out.append(pull)
        return out

    def _pr_run_items(self, worktrees: list, pulls: list) -> list:
        """The /pr pipeline states parked on a human, as attention items.

        Pulls carry their artifact already. Worktrees whose branch has no open
        pull are scanned too, because a run parked on plan approval exists
        before any pull request does — that state was previously invisible
        everywhere.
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
        """Where the durable state lives, and whether it holds anything yet.

        The page needs both. A board is not able to tell "nothing saved yet"
        from "pointed at the wrong directory", so it reports the fact and
        names the path rather than rendering a blank board that looks live.
        """
        return {"dir": str(todos.state_dir()), "empty": state.is_empty()}

    def _coordinator_view(self) -> dict | None:
        """The coordinator for the header: whether it is on, what it is doing, what it said."""
        if self.cfg.coordinator is None:
            return None
        return {
            "session": sessions.fixed_name(sessions.COORD_KIND),
            "supervisor": self.coordinator_status,
            "report": coordinator.read_report(),
        }

    def _todos_view(self) -> list[dict]:
        """The saved prompts, each stamped with whether its session is live."""
        items = todos.load()
        live = {s.name for s in self._sessions_live()}
        for item in items:
            item["running"] = bool(item.get("session")) and item["session"] in live
            # Not the same claim as "its session has ended", and the page draws
            # them differently: until the backend has answered once, a card that
            # names a session is one whose state nobody knows yet. Saying
            # "closed" there invites parking or restarting a session that is
            # running perfectly well somewhere the board could not see.
            item["session_unknown"] = bool(item.get("session")) and not self._live_read_ok
        return items

    def _backlog_counts(self) -> dict[str, int]:
        """Pending prompt counts per subject, or nothing if they cannot be read.

        Never fatal: a backlog directory that will not list is a drawer with no
        number on it, which is a great deal better than a snapshot that fails
        and takes the whole board with it.
        """
        try:
            return backlog.counts()
        except (OSError, RuntimeError):
            return {}

    def _trash_view(self) -> list[dict]:
        """Removed cards the board can put back, each stamped live or not.

        Work cards and dismissed pull requests, in one list, because "put back
        the thing I just removed" is one question and having to know which kind
        of card it was before looking is not an answer. They are merged newest
        first and each carries what its own restore needs.
        """
        items = todos.recently_removed()
        live = {s.name for s in self._sessions_live()}
        for item in items:
            item["running"] = bool(item.get("session")) and item["session"] in live
        # A dismissed pull request never has a live session — ending them is
        # what the dismissal was — so it is stamped by what it can bring back
        # rather than by what is still up.
        for entry in workflow.recently_dismissed():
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
        """The build-lane pool this board can resize, or None if it has none."""
        pools = self.cfg.pools_of("slots")
        return pools[0] if pools else None

    def _prompt_settings(self) -> dict:
        mode = actions.claude.permission_mode()
        return {
            "prompts": "off" if mode == actions.claude.PROMPTS_OFF_MODE else "on",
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
        """Put the stored lane cap back in force, stopping only what was named.

        Called when the board starts and on the server's lane-cap timer, both
        with nothing named: a lane carrying a build the operator let finish is
        taken when it ends, without anything having to be killed to get there.
        """
        pool = self.lane_pool()
        if pool is None or not pool.total:
            return None
        total = settings.lane_total(pool.total)
        if total >= pool.total and not stop_lanes:
            # No cap in force, so there is nothing to hold and no reason to walk
            # the pool on every poll.
            return None
        return lanes.apply(
            Path(pool.dir),
            lambda: settings.lane_total(pool.total),
            pool.total,
            pool.reserve,
            stop_lanes=stop_lanes,
        )

    def forget_sessions(self) -> None:
        """Drop the live-session cache, so a dismiss is visible on the next poll."""
        with self._memo_lock:
            self._sessions_epoch += 1
        self._live_sessions = (0.0, [])
        # Whether the backend has ever answered. Until it has, an empty list is
        # "not asked yet", not "nothing is running".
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
            # A read that failed is not an answer, and the answer it used to be
            # mistaken for is the worst one available: on a cold start `cached`
            # is empty, so one slow `zmx list` rendered every card as having no
            # session — which now reads as "parked", a state the operator acts
            # on. Observed on a restart with 69 sessions alive, every one of
            # them shown as closed.
            #
            # So the failure is not stamped into the cache. Returning the last
            # known list is still the best guess available, but writing it with
            # a fresh timestamp would serve that guess for the whole window
            # instead of retrying on the next poll two seconds later, which is
            # what turned a blink into ten seconds of a board saying the
            # machine was idle.
            return cached
        # Asked here because a conversation can only be followed while its
        # process is alive: `/clear` starts a new one under a new id, and once
        # the session has been evicted there is nothing left to read it from.
        # This is the board's one regular pass over live sessions, so it is
        # also the only place the question can be asked in time.
        #
        # Off the request thread, though. Following means one `ps -axww` over
        # every process on the machine and a regex across its whole output —
        # 89-123ms and 474KB at load 143, measured — plus a stored id read per
        # session. The process panel was moved off the poll for exactly that
        # `ps`; this second copy of it was left behind on the thread answering
        # `/api/state`. The cache is the throttle rather than the store here:
        # the value is a report of what moved and nothing reads it, so what is
        # wanted from it is the TTL, the single flight and the pool.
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
        """A lane past its own pool's mark, as either wedged or merely slow."""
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
        """The decisions one slots pool's lanes and queue are asking for.

        Item keys carry the pool for every pool but the primary, so two pools
        each holding a dead lane 2 raise two cards rather than one overwriting
        the other. The primary keeps the bare keys the board has always used.
        """
        items: list[Item] = []
        data = panel.data or {}
        cfg = self._pool_cfg(panel.title)
        prefix = "" if primary else f"{_slug(panel.title)}-"

        # "Lane 2" is unambiguous on a one-pool machine and says nothing on a
        # machine with two, so the pool is named where it is not the primary.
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
                # Held on purpose and for as long as the setting stands, so its
                # age is not news and there is no build to free.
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

        # Every pool's lanes and queue, each judged against its own marks. A
        # pool nobody is using contributes nothing, which is the point: an idle
        # pool is not news.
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
        # Only the alarm state raises a card. Work outside the cap on a machine
        # that is coping is worth seeing in the panel and is not a decision.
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
        # A leftover is worth reaping and is never an emergency: nothing is
        # waiting on it, it is just holding memory until someone kills it.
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

        # What earned a green pull request its place, said in the item about it.
        passed, after = {
            "artifacts": ("passed its gate", "the gate has to run again after that"),
            "checks": ("passed its checks", "its checks run again on the rebased branch"),
            "none": ("is up for review", "it needs a fresh look after that"),
        }[self.cfg.verdict]
        for pull in pulls:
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
    """Give every head sha its subject and date, in one git call for the lot.

    Every worktree shares the repository's object store, so one `git log` at the
    root describes a commit whichever worktree it belongs to, and the whole board
    costs one call rather than two per pull request.

    `--ignore-missing` is what makes that safe: a remote head this machine has
    never fetched is an unknown object, and without it one such sha makes `git
    log` refuse the entire list — so a single unfetched branch would leave every
    other pull request undescribed. Undescribed is a fine outcome on its own; the
    sha is still shown, which is the part that says whether the two sides agree.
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
    """A pull request's own commits, newest first, read from the shared object store.

    Walked from the local head when there is a worktree, so a commit not yet
    pushed is listed too and flagged, which is the one thing GitHub's own list
    cannot show. Stops at the base branch's remote ref, so a branch behind its
    trunk lists only its own work rather than the trunk's history beneath it.
    `None` when the head is not an object this machine has, which the page
    reports as unreadable rather than as a branch with no commits.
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
        # A remote head never fetched here leaves nothing to compare against,
        # and flagging every commit as unpushed would be the wrong answer.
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


# The verdicts that put a pull request in the green bucket.
PASSING = ("verified", "checks_passed")


def check_detail(pull: PullRequest, cfg) -> str:
    """Why a pull request's checks give the verdict they do, in one sentence."""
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
    }[pull.checks]
    return f"{detail}. {pull.checks_detail}" if pull.checks_detail else detail


def attach_worktree(pull: PullRequest, worktree, cfg, now: float) -> PullRequest:
    if cfg.verdict == "checks":
        # `checks_passed`, `checks_failed`, `checks_running` or `checks_none`.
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

    Read only where GitHub decides the verdict, so the gate-artifact board
    sorts exactly as it always has.
    """
    return cfg.verdict != "artifacts" and pull.review == "CHANGES_REQUESTED"


def bucket_for(pull: PullRequest, verdict: str, cfg, now: float) -> str:
    """green, stale or active: which column a pull request's verdict earns it.

    With no verdict source, an open pull request is green once it is up for
    review: neither a draft nor sent back with changes requested.
    """
    if verdict in PASSING and not on_author(pull, cfg):
        return "green"
    if idle_days(pull, now) >= cfg.stale_days:
        return "stale"
    if verdict == "none" and not pull.draft and not on_author(pull, cfg):
        return "green"
    return "active"


def is_ready(pull: PullRequest, cfg: BoardConfig) -> bool:
    """Whether a PR can be merged as it stands, with no caveat worth reading first.

    A stacked pull request never qualifies, however green it is. Merging one
    lands it in its parent's branch rather than in the trunk, so "ready to
    merge" would be inviting an action that does not do what the column says —
    and the parent can still change under it, which would make the review that
    earned the green a review of something else. It stays in progress until it
    is rebased onto the trunk, which is the moment it becomes a real candidate.

    Trunk unknown (no GitHub config) means every pull request is judged on its
    own merits as before, rather than every one being demoted by a comparison
    that cannot be made.

    Where GitHub decides the verdict, a review GitHub still requires holds a
    pull request back, and its distance from trunk does not: the checks ran on
    what GitHub would merge, and a gate artifact's age is what that rule judges.
    """
    if pull.bucket != "green" or pull.draft:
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
    """What one further slots pool is worth saying in the verdict line."""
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
    """The one line that answers "is anything stuck, and what should I merge next"."""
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
    # Every lane, not just the unreserved ones: an interactive build may legitimately
    # hold the reserved lane, and "4 of 3 lanes running" reads as a bug.
    segments.append(VerdictSegment("accent", len(running), f"of {len(slots)} lanes running"))
    # Last, and only when there is something to say: this is the number that was
    # invisible while the machine was at load 499 and the lanes read calm. It is
    # loud only when the machine is actually in trouble, so that the colour keeps
    # meaning something.
    if unslotted:
        # "building" is a measured claim: these are the ones burning CPU or too
        # new to have started yet, never the parked daemons or the leftovers.
        tone = "bad" if unslotted_level == "alarm" else "idle"
        segments.append(VerdictSegment(tone, unslotted, "building outside the cap"))
    # Another pool speaks only when it has something to say. An idle pool is not
    # news, and a chip that is always there is one the reader stops seeing.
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
    """A pool's name as a key fragment: lowercase, non-alphanumerics collapsed."""
    return re.sub(r"[^a-z0-9]+", "-", name.lower()).strip("-") or "pool"


def fmt_mb(mb: float | None) -> str:
    """Megabytes at the scale a reader thinks in, so 8620 reads as 8.4 GB."""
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
