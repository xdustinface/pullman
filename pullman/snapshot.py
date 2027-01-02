"""Composes one board snapshot from whichever providers the config names.

A missing, failed or still-loading provider each renders as itself, never as an
invented value. The joins across providers (a PR's gate verdict, trunk distance
and bucket) live here too.
"""

from __future__ import annotations

import dataclasses
import functools
import subprocess
import threading
import time
from collections import OrderedDict
from collections.abc import Callable
from pathlib import Path

from . import (
    backends,
    backlog,
    config_editor,
    conversations,
    coordinator,
    efforts,
    features,
    hosting,
    labels,
    lanes,
    opened_prs,
    platforms,
    sessions,
    settings,
    state,
    todos,
    trunkred,
    work_facts,
    workflow,
)
from .actions import claude
from .agent_driver import offered_skills
from .cache import Cache, Entry
from .config import BoardConfig
from .model import (
    LaneActivity,
    Panel,
    PullRequest,
    find_pull,
    jsonable,
)
from .providers import CommandFailed, UnreadableState, prruns, read_slot
from .providers.accounts import TTL as ACCOUNTS_TTL
from .providers.accounts import AccountsProvider
from .providers.appruns import AppRunProvider
from .providers.blobs import SharedReads
from .providers.exec_provider import ExecProvider
from .providers.github import GitHubPRProvider, to_pull_request
from .providers.issues import IssueProvider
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


# How often the transcripts of the task cards are searched for pull requests they opened.
OPENED_PRS_TTL = 15.0
WORK_FACTS_TTL = 5.0
# How often GitHub is asked about those that left the board. A finished one is asked once.
FINISHED_PRS_TTL = 30.0

# Under the page's poll interval, so the memo only merges requests of one poll.
SNAPSHOT_MEMO_SECONDS = 1.0
# How long a request waits for a build already under way before it builds its own, so one
# that hangs never holds up the rest. The page gives up on a request after 20 seconds.
SNAPSHOT_WAIT_SECONDS = 5.0

# How many commits keep their description.
DESCRIBED_LIMIT = 1024

# How long the live-session list is reused. Handlers that create or end a session
# drop it at once, so this only delays sessions started outside the board.
SESSIONS_LIVE_SECONDS = 10.0

# How often live sessions are checked for a moved conversation. Each check runs a
# machine-wide `ps`, so it refreshes in the background rather than per poll.
CONVERSATION_FOLLOW_SECONDS = 10.0

# At least one thread per background key that can refresh at once. A key with no
# free thread serves its stale value until one frees up.
BACKGROUND_WORKERS = 10

# Unlike panel names, PR numbers are supplied by the caller.
DETAIL_LIMIT = 64
DETAIL_READERS = 4


class Board:
    """Owns the providers and the cache, and produces snapshots."""

    # The server's driver sessions, which count as live beside the terminal ones.
    drivers = None

    def __init__(self, cfg: BoardConfig) -> None:
        self.cfg = cfg
        self.features = features.of(cfg)
        # Must run before anything names a session.
        sessions.adopt(cfg.name)
        claude.adopt(cfg.claude, cfg.trunk_red.session_env if cfg.trunk_red else (), cfg.codex)
        efforts.adopt(todos.main_checkout(cfg.repo_root))
        self.cache = Cache(name=cfg.name, workers=BACKGROUND_WORKERS)
        self._details: OrderedDict[str, Entry] = OrderedDict()
        self._detail_lock = threading.Lock()
        self._detail_reads = SharedReads()
        self._detail_slots = threading.BoundedSemaphore(DETAIL_READERS)
        self._detail_requests = threading.BoundedSemaphore(4 * DETAIL_READERS)
        self._memo: tuple[float, int, dict] | None = None
        self._memo_lock = threading.Lock()
        # Held by the request that builds, so the others of one page poll share its answer.
        self._build_lock = threading.Lock()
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
        self.issues = IssueProvider(cfg.github.repo) if cfg.github else None
        # When the probe last saw GitHub hold news the open list lacks.
        self._github_news = 0.0
        # `[review]` needs `[github]`, which config refuses to load without.
        self.review = (
            ReviewProvider(cfg.review, self.github, todos.main_checkout(cfg.repo_root))
            if cfg.review and self.github
            else None
        )
        self._live_sessions: tuple[float, list] = (0.0, [])
        # Bumped by `forget_sessions` and `forget_snapshot`. A read already under way stores
        # its answer only if this has not moved, so it cannot put a removed card back.
        self._sessions_epoch = 0
        self._live_read_ok = False
        # The sessions still rejoining when the live ones were last read.
        self._unjoined: set[str] = set()
        self.processes = ProcessProvider(cfg.processes) if cfg.processes else None
        self.appruns = AppRunProvider(cfg.appruns) if cfg.appruns else None
        self.accounts = AccountsProvider() if cfg.accounts.enabled else None
        if self.accounts is not None:
            self.accounts.sign_ins.changed = lambda: self.cache.expire("accounts")
        self.trunk_red = (
            TrunkRedProvider(cfg.trunk_red, todos.main_checkout(cfg.repo_root))
            if cfg.trunk_red
            else None
        )
        # Written by the supervisor and coordinator threads, only read here.
        self.trunk_red_status: dict = {}
        self.coordinator_status: dict = {}
        # The API error each pull request's session stopped on, which the board no longer retries.
        self.stopped_on_error: dict[str, str] = {}
        self.execs = tuple(ExecProvider(p) for p in cfg.providers)

    def close(self) -> None:
        if self.accounts is not None:
            self.accounts.close()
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

    def pull_detail(self, number: str) -> dict | None:
        """Read a PR for display only, without making it a target of board actions.

        Use view, since a closed PR outside the author filter can reopen without ever
        coming back through the queue. Share the result with the two commit routes.
        """
        if self.github is None:
            return None

        def read() -> dict:
            raw = self.github.view(number)
            # The queue holds out the checks of some steps and ignores short failures.
            # The detail view should show all reported jobs, including those two.
            display = dataclasses.replace(
                self.cfg.github,
                steps=tuple(dataclasses.replace(s, in_verdict=True) for s in self.cfg.github.steps),
                check_noise_seconds=0,
            )
            pull = to_pull_request(raw, display)
            if pull is None or str(pull.number) != number:
                raise RuntimeError(f"GitHub did not return pull request #{number}")
            # Only the pushed head is relevant. Even a matching branch may be unrelated.
            detail = jsonable(attach_worktree(pull, None, self.cfg.github, time.time()))
            if pull.head_sha:
                detail["remote_head"] = {"sha": pull.head_sha}
            # Re-running a job requires a failed check in the board's snapshot.
            for check in [*detail["check_list"], *(detail["display_checks"] or [])]:
                check["rerun"] = None
            return detail

        try:
            return self._detail_read(number, read)
        except CommandFailed as exc:
            reason = str(exc).lower()
            if "could not resolve to a pullrequest" in reason or "no pull requests found" in reason:
                return None
            raise

    def held_detail(self, number: str) -> dict | None:
        """A head hint for independent file and conversation reads. Never waits for GitHub."""
        with self._detail_lock:
            held = self._details.get(number)
            return held.value if held and held.ok else None

    def history_bases(self, base: str, head: str) -> list[str]:
        """Share the comparison between the history and individual commit routes."""
        return self._detail_read(f"{base}...{head}", lambda: self.github.shared_bases(base, head))

    def _detail_read(self, key: str, read: Callable):
        def fresh() -> Entry | None:
            ttl = min(30, self.cfg.github.cache_seconds)
            with self._detail_lock:
                held = self._details.get(key)
                if held and time.monotonic() - held.ts < ttl:
                    self._details.move_to_end(key)
                    return held
            return None

        def cached() -> Entry:
            if held := fresh():
                return held
            with read_slot(self._detail_slots, "Too many pull request lookups. Try again shortly."):
                entry = Entry(read(), time.monotonic())
            with self._detail_lock:
                self._details[key] = entry
                self._details.move_to_end(key)
                if len(self._details) > DETAIL_LIMIT:
                    self._details.popitem(last=False)
            return entry

        if held := fresh():
            return held.value
        # Bound followers as well as producers before any HTTP thread can wait.
        with read_slot(
            self._detail_requests, "Too many readers waiting for GitHub. Try again shortly."
        ):
            return self._detail_reads.get(key, cached).value

    def snapshot(self, *, blocking: bool = False) -> dict:
        """Returns the whole board, assembled from the panel caches.

        Memoised for `SNAPSHOT_MEMO_SECONDS`, and built by one request at a time, since one
        page poll asks for it twice at once. Expiring any panel or calling `forget_snapshot`
        drops the memo, and `blocking` callers bypass it.
        """
        if blocking:
            return dict(self._build(blocking=True))
        cached = self._memoised()
        if cached is not None:
            return cached
        held = self._build_lock.acquire(timeout=SNAPSHOT_WAIT_SECONDS)
        try:
            # A build that failed, or that a write overtook, left nothing here to share.
            cached = self._memoised()
            return cached if cached is not None else self._build_and_keep()
        finally:
            if held:
                self._build_lock.release()

    def _build_and_keep(self) -> dict:
        """Builds a snapshot and memoises it, unless something was written meanwhile."""
        generation = self.cache.generation
        epoch = self._sessions_epoch
        built = self._build()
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
        self._prime_github_probe(blocking=blocking)
        panels["processes"] = self._process_panel(
            panels["lanes"], extra_lane_panels, now, blocking=blocking
        )
        worktrees, wt_panel = self._worktree_panel(blocking=blocking)
        panels["worktrees"] = wt_panel

        pulls, gh_panel = self._github_panel(gh_entry, worktrees, now)
        pulls.extend(self._merged_pulls(pulls, blocking=blocking))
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

        # In the background, so a poll never waits for it.
        panels["accounts"] = (
            self._panel(
                "accounts",
                "Accounts",
                "accounts",
                ACCOUNTS_TTL,
                self.accounts.read,
                background=True,
                blocking=blocking,
            )
            if self.accounts is not None
            else self._absent("accounts", "Accounts", "[accounts] is off in the board config")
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

        ready = [p for p in open_pulls if is_ready(p, self.cfg)]
        lanes_data = panels["lanes"].data or {}

        return jsonable(
            {
                "now": now,
                "conversation_cleanup_days": conversations.default_cleanup_days(),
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
                        {
                            "id": b.id,
                            "label": b.label,
                            "hint": b.hint,
                            "run": b.run,
                            "when": b.when,
                            "confirm": b.confirm,
                        }
                        for b in self.cfg.actions.buttons
                    ],
                    "steps": [
                        {
                            "name": st.name,
                            "check": st.check,
                            "waiting_label": st.waiting_label,
                            "done_label": st.done_label,
                            "in_verdict": st.in_verdict,
                            "buttons": list(st.buttons),
                        }
                        for st in (self.cfg.github.steps if self.cfg.github else ())
                    ],
                    "work_prefix": self.cfg.work.prefix,
                    "viewer": self.github.viewer if self.github else None,
                    "can_write": bool(self.github and self.github.can_write),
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
                        {
                            "name": panel.title,
                            "dir": (panel.data or {}).get("dir"),
                            "control": (panel.data or {}).get("control") or {},
                        }
                        for panel in [panels["lanes"], *extra_lane_panels]
                        if panel.present
                    ],
                },
                "panels": panels,
                "summary": {"ready": [p.number for p in ready]},
                "worktrees": worktrees,
                "pulls": pulls,
                # Apart from `pulls`, so nothing steers, gates or readies someone else's work.
                "review_pulls": review_pulls,
                "appRunLanes": self._app_run_lanes(),
                # Separate from the workflow map, which omits idle pulls that can be pinned.
                "pins": [str(p.number) for p in pulls if workflow.pinned(str(p.number))],
                "todos": self._todos_view(),
                # What the new prompt dialog offers before its own session runs.
                "skills": offered_skills(),
                "coordinator": self._coordinator_view({p.number for p in ready}),
                "coordinated": [
                    p.number
                    for p in pulls
                    if self.cfg.coordinator
                    and self.cfg.github
                    and not coordinator.out_of_scope(
                        jsonable(p), self.cfg.github.trunk, now, self.cfg.github.trunk_patterns
                    )
                ],
                # Counts only: the queued prompts are fetched when the drawer opens.
                "backlog_counts": self._backlog_counts(),
                # In the snapshot so undoing a misclicked Remove needs no round trip.
                "trash": self._trash_view(),
                "state": self._state_view(),
                # The preferences set on the page, with the models the launcher accepts, so
                # the page never offers an option that would be ignored.
                "settings": {
                    "personal": settings.personal(),
                    "configuration": list(config_editor.fields_for(self.cfg))
                    if self.cfg.source
                    else [],
                    "coordinator_model": self.cfg.coordinator and self.cfg.coordinator.model,
                    "converge_model": self.cfg.converge.model,
                    "model": settings.model(),
                    "models": settings.model_choices(claude.model_labels(self.cache)),
                    "effort": settings.effort(),
                    "efforts": efforts.offered(),
                    "effort_defaults": efforts.defaults(),
                    "default_model_label": settings.default_label(),
                    **self._prompt_settings(),
                    "session_view": settings.session_view(),
                    **self._lane_settings(),
                    "editor": settings.editor(),
                    "editors": settings.installed_editors(),
                    "mode": settings.mode(),
                    "palette": settings.palette(),
                    "keys": settings.keys(),
                    "work_view": settings.work_view(),
                    "queue_view": settings.queue_view(),
                    "categories": settings.categories(),
                    "filing": "on" if settings.filing() else "off",
                    "coordinator_merge": self.cfg.coordinator
                    and coordinator.merging(self.cfg.coordinator),
                    # Which of these every repo shares, and where their values came from.
                    "shared": settings.shared(),
                    "moved": settings.moved(),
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
        level, reason, condition = alarm_state(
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
                "cpu_busy": raw.get("cpu_busy"),
                "pressure": raw.get("pressure"),
                "level": level,
                "level_reason": reason,
                "condition": condition,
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
        # A Refresh expires the answer, and then every worktree is read again.
        last = self.cache.peek("worktrees.clean")
        known = last.value if last and last.ts is not None else None
        entry = self.cache.get(
            "worktrees.clean",
            cfg.dirty_ttl,
            lambda: self.worktrees.cleanliness(wanted, known),
            background=True,
            blocking=blocking,
        )
        return entry.value or {}

    def _interesting(self, trees: list[dict]) -> list[str]:
        """Returns the worktrees worth a status call.

        Those are the ones with a PR, a lane record or a task card's labelled branch.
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
            for card in self.work_cards():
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

    def _prime_github_probe(self, *, blocking: bool) -> None:
        if self.github is None or blocking or not self.cfg.github.probe_seconds:
            return
        self.cache.get(
            "github.probe", self.cfg.github.probe_seconds, self._probe_github, background=True
        )

    def _probe_github(self) -> bool:
        """Expires the open list when it was read before GitHub last held news it lacks.

        A read already under way when the news came is read again once it lands.
        """
        entry = self.cache.peek("github")
        if entry is None or not isinstance(entry.value, dict):
            return False
        news = self.github.probe(entry.value.get("pulls") or [])
        if news:
            self._github_news = time.time()
        entry = self.cache.peek("github")
        read_at = (entry.started or entry.ts) if entry else None
        if read_at is not None and entry.ts is not None and read_at < self._github_news:
            self.cache.expire("github")
        return news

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
                "required_approvers": list(cfg.required_approvers),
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
        repairs = trunkred.repair_prs() if self.trunk_red and self.trunk_red.cfg.lead else set()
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
                run = prruns.load(
                    worktree.path,
                    pull.branch,
                    worktree.tree_hash,
                    worktree.head,
                    worktree.dirty or worktree.untracked,
                )
                if run is not None:
                    pull = dataclasses.replace(pull, pr_run=run)
            local = getattr(worktree, "head", None) if worktree is not None else None
            pull = dataclasses.replace(
                pull,
                local_head={"sha": local} if local else None,
                remote_head={"sha": pull.head_sha} if pull.head_sha else None,
                hold=ready_hold(pull, self.cfg),
                handed=workflow.handed(str(pull.number)),
                repair=str(pull.number) in repairs,
            )
            pulls.append(pull)
        pulls = describe_heads(pulls, self.cfg.repo_root)
        pulls.sort(key=lambda p: -p.number)
        return pulls

    def _session_held_pulls(self, pulls: list, *, blocking: bool = False) -> list:
        """Returns merged or closed pulls whose board sessions are still alive.

        A closed card stays until its sessions end: on Remove, or once `merged_cards` finds them
        all at rest. A merged one outside `_merged_pulls` is held the same way.
        """
        if self.github is None:
            return []
        listed_numbers = {str(p.number) for p in pulls}
        out: list = []
        seen: set[str] = set()
        for sess in self._sessions_live():
            number = sess.pr
            # Task sessions are keyed by a todo id, which can be all digits, so
            # they are excluded by kind rather than by the shape of the id.
            if sess.kind == sessions.WORK_KIND:
                continue
            if not number or not number.isdigit() or number in listed_numbers or number in seen:
                continue
            seen.add(number)
            # In the background, so a restart with many merged cards does not hold the first poll.
            # An open answer is held for the list TTL too, so a session on an open pull outside
            # the open list costs one read per TTL rather than one per poll.
            entry = self.cache.get(
                f"held-pr-{number}",
                self.cfg.github.cache_seconds,
                lambda number=number: self.github.view(number),
                background=True,
                blocking=blocking,
            )
            pull = entry.value and to_pull_request(entry.value, self.cfg.github)
            if pull and pull.state != "OPEN":
                out.append(pull)
        return out

    def _merged_pulls(self, pulls: list, *, blocking: bool = False) -> list:
        """Returns the pull requests merged since the board began keeping them, less the removed.

        A merged card stays until Remove, whether or not it has sessions. An unreadable record of
        the removed cards shows none, rather than every one of them again.
        """
        if self.github is None:
            return []
        try:
            since, removed = workflow.merged_cards()
        except UnreadableState:
            return []
        entry = self.cache.get(
            "merged",
            self.cfg.github.cache_seconds,
            lambda: self.github.merged(since),
            background=True,
            blocking=blocking,
            persist=True,
        )
        skip = {str(p.number) for p in pulls} | set(removed)
        merged = (to_pull_request(raw, self.cfg.github) for raw in entry.value or [])
        return [p for p in merged if p and p.state == "MERGED" and str(p.number) not in skip]

    def kept_merged(self, number: str) -> bool:
        """Whether `number` has a merged card that stays without its sessions.

        Only one `_merged_pulls` lists does. False when the list or the removed record is unknown.
        """
        try:
            removed = workflow.merged_cards()[1]
        except UnreadableState:
            return False
        return self.listed_merged(number) and str(number) not in removed

    def listed_merged(self, number: str) -> bool:
        """Whether the last list of merged pull requests holds `number`, removed or not."""
        entry = self.cache.peek("merged")
        return str(number) in {str(raw.get("number")) for raw in (entry and entry.value) or []}

    def _state_view(self) -> dict:
        """Returns where the durable state lives and whether it is empty."""
        return {"dir": str(todos.state_dir()), "empty": state.is_empty()}

    def _coordinator_view(self, ready: set[int]) -> dict | None:
        """Returns the coordinator's session, supervisor status and last report."""
        if self.cfg.coordinator is None:
            return None
        return {
            "session": sessions.fixed_name(sessions.COORD_KIND),
            "supervisor": self.coordinator_status,
            "report": coordinator.read_report(ready),
            "merge": coordinator.merging(self.cfg.coordinator),
        }

    def opened_prs(self) -> dict[str, dict]:
        """Returns what `opened_prs.scan` last found, or none before the first scan ends."""
        github = self.cfg.github
        entry = self.cache.get(
            "opened-prs",
            OPENED_PRS_TTL,
            lambda: opened_prs.scan(github.repo if github else None),
            background=True,
            persist=True,
        )
        return entry.value or {}

    def work_facts(self) -> dict[str, dict]:
        """Returns what `work_facts.read` last found, or none before the first read ends."""
        entry = self.cache.get(
            "work-facts",
            WORK_FACTS_TTL,
            lambda: work_facts.read(self.work_cards()),
            background=True,
            persist=True,
        )
        return entry.value or {}

    def finished_prs(self, numbers: set[str], on_board: set[str]) -> dict[str, dict]:
        """Returns those of the pull requests `numbers` that are not `on_board`, by number."""
        if self.github is None:
            return {}
        wanted = numbers - on_board

        def read() -> dict[str, dict]:
            entry = self.cache.peek("finished-prs")
            # One back on the board was reopened, so what was held about it is out of date.
            held = {n: p for n, p in (entry and entry.value or {}).items() if n not in on_board}
            # An empty answer is asked again: lost access to the repo reads like a missing one.
            final = ("MERGED", "CLOSED")
            ask = [n for n in wanted if (held.get(n) or {}).get("state") not in final]
            return {**held, **self.github.pulls(sorted(ask, key=int))} if ask else held

        entry = self.cache.get(
            "finished-prs", FINISHED_PRS_TTL, read, background=True, persist=True
        )
        return {n: pull for n, pull in (entry.value or {}).items() if pull and n in wanted}

    def work_cards(self) -> list[dict]:
        """Returns the saved prompts, or none when their file is unreadable."""
        # An unreadable card file draws as empty. The board log and any change to it say why.
        try:
            return todos.load()
        except UnreadableState:
            return []

    def _todos_view(self) -> list[dict]:
        """Returns the saved prompts, each stamped with whether its session is live."""
        return self._stamp_sessions(self.work_cards())

    def _stamp_sessions(self, items: list[dict]) -> list[dict]:
        """Stamps each item with whether its session is live, and returns `items`."""
        live = {s.name for s in self._sessions_live()}
        for item in items:
            name = item.get("session")
            item["running"] = bool(name) and name in live
            # Until the backend has answered once, or while the session rejoins, its state
            # is unknown, which the page must not draw as ended.
            rejoining = name in self._unjoined and not item["running"]
            item["session_unknown"] = bool(name) and (not self._live_read_ok or rejoining)
        return items

    def session_fields(self) -> dict[str, list[dict]]:
        """Returns the snapshot's cards and removed items, read again with their sessions."""
        return {"todos": self._todos_view(), "trash": self._trash_view()}

    def _backlog_counts(self) -> dict[str, int]:
        """Returns pending prompt counts per subject, or `{}` when they cannot be read."""
        try:
            return backlog.counts()
        except (OSError, RuntimeError):
            return {}

    def _trash_view(self) -> list[dict]:
        """Returns removed task cards and dismissed pull requests, newest first."""
        try:
            items = todos.recently_removed()
        except UnreadableState:
            items = []
        self._stamp_sessions(items)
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
            "lanes_host": hosting.keeps_lanes(pool.dir),
        }

    def apply_lane_cap(self, stop_lanes: object = ()) -> dict | None:
        """Puts the stored lane cap back in force, stopping only `stop_lanes`.

        A busy lane not named in `stop_lanes` is taken once its build ends.
        """
        pool = self.lane_pool()
        if pool is None or not pool.total or hosting.keeps_lanes(pool.dir):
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
        self.forget_snapshot()

    def forget_snapshot(self) -> None:
        """Drops the memoised snapshot, so a saved setting is visible on the next poll."""
        with self._memo_lock:
            self._sessions_epoch += 1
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
            functools.partial(conversations.follow, live),
            background=True,
        )
        unjoined: set[str] = set()
        if self.drivers is not None:
            # Read before the live ones, so a session that joins in between is in one of them.
            unjoined = {s.name for s in self.drivers.unjoined()}
            driven = self.drivers.live()
            live = sessions.not_driven(live, driven) + driven
        if epoch == self._sessions_epoch:
            self._live_sessions = (now, live)
        self._unjoined = unjoined
        self._live_read_ok = True
        return live


# -- joins and derivations --------------------------------------------------


# What `git log` said of each commit. A commit never changes, so an answer stays true.
_described: dict[str, dict] = {}


def describe_heads(pulls: list[PullRequest], root) -> list[PullRequest]:
    """Adds each head sha's subject and date, from one `git log` of those not described yet."""
    wanted = {
        head["sha"]
        for pull in pulls
        for head in (pull.local_head, pull.remote_head)
        if head and head.get("sha")
    }
    described = {sha: found for sha in wanted if (found := _described.get(sha))}
    if unknown := wanted - described.keys():
        read = _read_commits(unknown, root)
        if len(_described) + len(read) > DESCRIBED_LIMIT:
            _described.clear()
        _described.update(read)
        described |= read
    if not described:
        return pulls

    def fill(head: dict | None) -> dict | None:
        if not head or not head.get("sha"):
            return None
        return {**head, **described.get(head["sha"], {})}

    return [
        dataclasses.replace(p, local_head=fill(p.local_head), remote_head=fill(p.remote_head))
        for p in pulls
    ]


def _read_commits(shas: set[str], root) -> dict[str, dict]:
    """Returns the subject and date of each of `shas` the shared object store holds.

    `--ignore-missing` stops one unfetched remote head from failing the whole list.
    """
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
                *sorted(shas),
            ],
            capture_output=True,
            text=True,
            timeout=15,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired, ValueError):
        return {}
    found: dict[str, dict] = {}
    for line in proc.stdout.splitlines():
        sha, _, rest = line.partition("\t")
        stamp, _, subject = rest.partition("\t")
        if sha in shas:
            found[sha] = {"subject": subject, "ts": float(stamp) if stamp.isdigit() else None}
    return found


PASSING = ("verified", "checks_passed")
# Green because only a step the author owes is left, but not mergeable until that is done.
AWAITING_AUTHOR = ("checks_waiting",)


def author_wait(pull: PullRequest) -> str:
    return f"it waits on its author for {', '.join(pull.waiting_steps)}"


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
        "waiting": f"{which} passed on the head commit, and {author_wait(pull)}",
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
    if verdict in (*PASSING, *AWAITING_AUTHOR) and not on_author(pull, cfg):
        return "green"
    if idle_days(pull, now) >= cfg.stale_days:
        return "stale"
    if verdict == "none" and not pull.draft and not on_author(pull, cfg):
        return "green"
    return "active"


def ready_hold(pull: PullRequest, cfg: BoardConfig) -> str | None:
    """Why a pull request cannot be merged as it stands, or None when it can.

    A stacked pull request never qualifies: it would merge into its parent, not the
    trunk. Under a GitHub verdict a required review holds it back but trunk distance
    does not, since the checks ran on the merge result. The reason carries no count,
    so it reads the same until the pull request itself changes.
    """
    if pull.draft:
        return "it is a draft"
    if cfg.github and pull.base and not cfg.github.is_trunk(pull.base):
        return f"it is stacked on {pull.base}"
    if pull.verdict in AWAITING_AUTHOR:
        return author_wait(pull)
    if pull.bucket != "green":
        return "changes were requested" if on_author(pull, cfg) else pull.verdict_detail
    if pull.approvals_error:
        return pull.approvals_error
    if pull.missing_approvers:
        return "waiting for approval on this commit from " + ", ".join(pull.missing_approvers)
    if pull.mergeable != "MERGEABLE":
        if pull.mergeable == "CONFLICTING":
            return "it conflicts with the trunk"
        return "GitHub has not said whether it merges cleanly"
    if pull.merge_blockers:
        return ", ".join(pull.merge_blockers)
    if cfg.verdict != "artifacts":
        return "a review is still required" if pull.review == "REVIEW_REQUIRED" else None
    behind = pull.behind_trunk
    if behind is None:
        return "its distance behind the trunk is unknown"
    if behind >= (cfg.github.behind_warn if cfg.github else 25):
        return "it is too far behind the trunk for its gate to count"
    return None


def is_ready(pull: PullRequest, cfg: BoardConfig) -> bool:
    """Whether a pull request can be merged as it stands."""
    return ready_hold(pull, cfg) is None
