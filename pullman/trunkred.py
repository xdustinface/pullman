"""Breakages claimed on the trunk, and the task cards whose sessions fix them.

Claims come from the repo's `[trunk_red] script`, read through `providers.trunkred`.
With `[trunk_red] lead = true` the board makes a task card for each breakage, keeps its
session going until the claims are fixed, and restarts each `base-broken` converge once its
claims are. This runs on the server's own timer rather than the page's poll, so it works with
no page open.
"""

from __future__ import annotations

import contextlib
import time
from pathlib import Path

from . import (
    account_moves,
    agents,
    attention,
    backends,
    error_retry,
    opened_prs,
    sessions,
    settings,
    todos,
    workflow,
)
from .actions import claude, common, pr_sessions, work
from .agent_driver import AgentError, load_meta
from .providers import UnreadableState, read_state, write_json

TICK_SECONDS = 30.0
# Silence at the prompt needed before a session counts as resting, so a pause
# between two tool calls does not.
REST_SECONDS = 90.0
# How often a resting session is reminded of claims it already knows about. A new
# claim it was never told of is said at once.
NUDGE_EVERY_SECONDS = 600.0
# How long a session rests after its last claim was fixed before its card is finished.
FINISH_SECONDS = 600.0
RESPAWN_BASE_SECONDS = 60.0
RESPAWN_MAX_SECONDS = 1800.0
RESPAWN_WINDOW_SECONDS = 3600.0
# How often the converge cards are swept without a claim having changed. A card
# can stop `base-broken` after its claims were fixed, and only a sweep finds it.
SWEEP_EVERY_SECONDS = 300.0

# Renaming this file drops the start history and the converges already restarted.
RECORD = "trunk-red.json"
# The session earlier boards fixed every claim in. A board ends one that still runs, since it
# would fix the same claims as the cards.
OLD_LEAD = "trunk-red-lead"


# -- what the board remembers between ticks -------------------------------------


def _record_path() -> Path:
    return workflow.directory() / RECORD


def load() -> dict:
    """Returns the record, or raises `UnreadableState` when it cannot be read."""
    return read_state(_record_path(), dict)


def store(record: dict) -> None:
    with contextlib.suppress(OSError):
        path = _record_path()
        path.parent.mkdir(parents=True, exist_ok=True)
        write_json(path, record)


def repair_prs() -> set[str]:
    """Returns the pull requests the repair sessions look after, by number."""
    with contextlib.suppress(UnreadableState):
        return {pr for task in (load().get("tasks") or {}).values() for pr in task.get("prs") or []}
    return set()


# -- the sessions ---------------------------------------------------------------


def observe_terminal(engine: object, name: str, agent: str = agents.CLAUDE) -> str:
    """absent, ended, working, asking or resting: what a board-kept session is doing.

    `asking` is a menu on its screen. A prompt typed at a menu answers it, so a session
    showing one is left for a person.
    """
    if not engine.exists(name):
        return "absent"
    if engine.exited(name):
        return "ended"
    screen = engine.screen(name)
    if not attention.waiting_for_a_human(screen, agent):
        return "working"
    if not attention.ready_for_a_prompt(screen, agent)[0]:
        return "asking"
    quiet = engine.silent_for(name)
    return "resting" if quiet is not None and quiet >= REST_SECONDS else "working"


def observe(board: object, engine: object, pr: str, kind: str, driven: dict) -> str:
    """What a session is doing in either view, or `moving` while the board restarts it.

    `driven` is `Drivers.facts`.
    """
    name = sessions.session_name(pr, kind)
    if account_moves.is_moving(name) or (
        board.drivers is not None and pr_sessions.awaits_rejoin(name, board.drivers)
    ):
        return "moving"
    if name not in driven:
        return observe_terminal(engine, name, claude.session_agent(pr, kind))
    state, quiet = driven[name]
    if state in attention.DRIVER_CHOOSING:
        return "asking"
    return "resting" if state in ("idle", "error") and quiet >= REST_SECONDS else "working"


def next_spawn_at(spawns: list[float], now: float) -> float:
    """When a session may next be started, given when it was started before.

    The delay doubles with each recent start, so a session that crashes on launch is
    not restarted every tick.
    """
    recent = [t for t in spawns if now - t < RESPAWN_WINDOW_SECONDS]
    if not recent:
        return now
    delay = min(RESPAWN_BASE_SECONDS * 2 ** (len(recent) - 1), RESPAWN_MAX_SECONDS)
    return max(recent) + delay


def task_step(open_ids: list[str], state: str, memory: dict, ready: str | None, now: float) -> str:
    """spawn, backoff, nudge or wait: what to do about a card's session this tick.

    `ready` is the open fix that waits only for a person. The session is reminded once after
    that begins, in case it may merge the fix itself, and then left alone.
    """
    spawns = memory.get("spawns") or []
    if state in ("absent", "ended"):
        return "spawn" if now >= next_spawn_at(spawns, now) else "backoff"
    if state != "resting":
        return "wait"
    if set(open_ids) - set(memory.get("told") or []):
        return "nudge"
    if ready and memory.get("ready") == ready:
        return "wait"
    last = max([memory.get("told_at") or 0.0, *spawns])
    return "nudge" if now - last >= NUDGE_EVERY_SECONDS else "wait"


# -- what they are told ---------------------------------------------------------


def brief() -> Path:
    """The repair sessions' brief, which `[claude] brief_dir` can supply."""
    return claude.brief_file(claude.TRUNK_RED_BRIEF)


def _only_these(ids: list[str]) -> str:
    """Names the claims a session fixes. A repo's own brief may still say every open claim."""
    return (
        f"Your claims are only these: {', '.join(ids)}. Where the brief speaks of every open "
        "claim, it means these, because another session fixes each other one. Keep their ids, "
        "since the board follows a claim by its id."
    )


def task_prompt(claims: list[dict], checkout: Path, trunk: str, script: Path) -> str:
    lines = [
        f"{trunk} is broken and you fix it. Read {brief()} and follow it to the end.",
        _only_these([str(c["id"]) for c in claims]),
        f"Main checkout: {checkout}. Trunk-red script: {script}.",
    ]
    fixes = sorted({str(c["fix_pr"]) for c in claims if c.get("fix_pr")})
    if fixes:
        lines.append(
            f"A fix was already opened as #{', #'.join(fixes)}. If it is still open, continue it "
            "instead of opening a second one."
        )
    return "\n\n".join(lines)


def start_note(card: dict, open_ids: list[str]) -> str:
    """Says what a card's prompt does not: an earlier session, and claims that changed since."""
    notes = []
    if card["started_at"]:
        notes.append(
            "An earlier session worked on this and ended. Look for its branches, worktrees and "
            "pull requests first and continue them."
        )
    if (only := _only_these(open_ids)) not in card["prompt"]:
        notes.append(f"This list replaces any earlier one. {only}")
    return "\n\n".join(notes)


def nudge_message(open_ids: list[str], trunk: str) -> str:
    return (
        f"{trunk} is still broken and your turn has ended. {_only_these(open_ids)} "
        f"Carry on with your brief ({brief()}) and do not stop while one of them is open, unless "
        "its fix only waits for a person to merge it."
    )


def title(claims: list[dict], trunk: str) -> str:
    """Names a card after the first check that fails."""
    first = claims[0]
    targets = [
        str(t["target"])
        for c in claims
        for t in c.get("targets") or []
        if isinstance(t, dict) and t.get("target")
    ]
    half = str(first.get("half") or "")
    what = ", ".join(filter(None, [half, *targets[:1]])) or str(first["id"])
    more = f" and {len(targets) - 1} more" if len(targets) > 1 else ""
    return f"Fix {trunk}: {what[: todos.MAX_TITLE - len(more) - len(trunk) - 5]}{more}"


# -- converges waiting on the trunk ---------------------------------------------


def waiting_on_trunk(pull: dict | None) -> bool:
    """Whether this pull request's converge stopped because the base is broken."""
    run = (pull or {}).get("pr_run") or {}
    return run.get("stop") == "base-broken" and not run.get("running")


def held_by(pull: dict, open_ids: list[str]) -> list[str]:
    """The open claims a `base-broken` card still waits on.

    A stop that named no claim waits on every open one, because the alternative
    reading, that it waits on nothing, would restart it into the same red gate.
    """
    named = (pull.get("pr_run") or {}).get("trunk_red_claims") or []
    return [c for c in named if c in open_ids] if named else list(open_ids)


def last_model(pr: str) -> str | None:
    """Returns the model the pull request's converge last ran on, or None when it is not known."""
    try:
        meta = load_meta(sessions.session_name(pr, "converge"))
        cid = workflow.claude_id(pr, "converge")
    except (AgentError, UnreadableState):
        return None
    # The meta of an agent view session outlives it, so it can describe an older run.
    if not cid or meta.get("conversation") != cid:
        return None
    return settings.work_model(meta.get("model"))


def sweep_converges(board: object, open_ids: list[str], woken: dict) -> dict:
    """Restart each `base-broken` converge whose claims are all fixed, once per stop.

    `woken` maps a pull request to the stamp of the stop it was restarted for,
    and is updated in place. Returns what each card is doing, for the panel.
    """
    every = board.snapshot().get("pulls") or []
    pulls = [p for p in every if is_open(p) and waiting_on_trunk(p)]
    waiting: dict[str, list[str]] = {}
    restarted: list[str] = []
    refused: dict[str, str] = {}
    for pull in pulls:
        pr = str(pull.get("number") or "")
        if not pr:
            continue
        held = held_by(pull, open_ids)
        if held:
            waiting[pr] = held
            continue
        stamp = str((pull.get("pr_run") or {}).get("at") or "")
        if woken.get(pr) == stamp:
            continue
        tree = pull.get("worktree")
        payload = {"pr": pr, "action": "converge"}
        if model := last_model(pr):
            payload["model"] = model
        try:
            pr_sessions.session_action(
                board.cfg.repo_root,
                payload,
                cwd=Path(tree) if tree else None,
                pulls=every,
                actions=board.cfg.actions,
                drivers=board.drivers,
                github=board.cfg.github,
            )
        except common.ActionError as exc:
            # Nothing was restarted, so trying again next sweep is not a loop.
            refused[pr] = exc.reason
            continue
        woken[pr] = stamp
        restarted.append(pr)
    # Only the cards still parked on a stop need remembering.
    for pr in [p for p in woken if p not in {str(x.get("number")) for x in pulls}]:
        del woken[pr]
    if restarted:
        board.forget_sessions()
        print(
            f"board: {board.cfg.trunk} is fixed, restarted converge on #{', #'.join(restarted)}",
            flush=True,
        )
    return {"waiting": waiting, "restarted": restarted, "refused": refused}


# -- the cards ------------------------------------------------------------------


def is_open(pull: dict | None) -> bool:
    return pull is not None and str(pull.get("state") or "OPEN") == "OPEN"


def waits_for_a_person(pull: dict) -> bool:
    """Whether an open fix has nothing left for its session to do."""
    return (
        not pull.get("draft")
        and pull.get("checks") not in ("failed", "running")
        and pull.get("review") != "CHANGES_REQUESTED"
        and pull.get("mergeable") != "CONFLICTING"
    )


class Repairs:
    """One tick over the cards that fix the trunk."""

    def __init__(self, board: object, engine: object, claims: list[dict], record: dict, now: float):
        self.board, self.engine, self.record, self.now = board, engine, record, now
        self.claims = {str(c["id"]): c for c in claims}
        self.trunk = board.cfg.trunk
        self.pulls = {str(p.get("number")): p for p in board.snapshot().get("pulls") or []}
        self.opened = board.opened_prs()
        self.driven = board.drivers.facts(now) if board.drivers is not None else {}
        self.live = pr_sessions.live_sessions(engine, board.drivers)
        self.cards: list[dict] = []
        self.changed = False

    def _load_cards(self) -> list[dict]:
        """Reads the unfinished cards, oldest first."""
        cards = filter(todos.repairing, todos.load())
        self.cards = sorted(cards, key=lambda c: c["created_at"] or 0)
        return self.cards

    def prs(self, card_id: str) -> list[str]:
        return opened_prs.linked_prs(card_id, self.pulls, self.opened.get(card_id) or {})

    def fixes(self, card: dict) -> list[str]:
        """Returns the open pull requests that fix what is still broken of a card's claims."""
        broken = [self.claims[c] for c in card["claims"] if c in self.claims]
        if not broken:
            return []
        found = dict.fromkeys([*self.prs(card["id"]), *(str(c.get("fix_pr")) for c in broken)])
        return [n for n in found if is_open(self.pulls.get(n))]

    def _at_work(self, sess: sessions.Session) -> bool:
        """Whether a session works or asks something. One at rest can still run a workflow."""
        state = observe(self.board, self.engine, sess.pr, sess.kind, self.driven)
        if state == "resting":
            return bool(
                pr_sessions.ending_reason(sess.pr, sess.kind, self.engine, self.board.drivers)
            )
        return state not in ("absent", "ended")

    def fixed_elsewhere(self, claim: dict, card_id: str = "") -> str | None:
        """Returns the open fix of `claim` that a session other than `card_id`'s looks after.

        Of several cards that share a fix only the oldest looks after it, so the board never
        wakes two writers on one pull request.
        """
        number = str(claim.get("fix_pr") or "")
        if not is_open(self.pulls.get(number)):
            return None
        sharing = (c["id"] for c in self.cards if not c["parked"] and number in self.fixes(c))
        held = next(sharing, card_id) != card_id or any(
            self._at_work(sess)
            for sess in self.live
            if (
                sess.pr == number
                if sess.kind != sessions.WORK_KIND
                else sess.pr != card_id and number in self.prs(sess.pr)
            )
        )
        # The owner may run outside the board. A card's own session can be the owner too.
        return number if held or (not card_id and claim.get("owner_alive")) else None

    def assign(self) -> dict[str, str]:
        """Gives every open claim to a card, and returns those fixed elsewhere with their fix.

        A claim joins the card that had it, then one that fixes a claim broken by the same
        commit. A claim whose card the user removed gets no second one while it stays open.
        """
        owned = self.record.setdefault("owned", {})
        for cid in [c for c in owned if c not in self.claims]:
            del owned[cid]
        elsewhere = {}
        with todos.changing:
            cards = self._load_cards()
            new: dict[str, list[str]] = {}
            for cid, claim in self.claims.items():
                card = next((c for c in cards if cid in c["claims"]), None)
                if card is not None:
                    owned[cid] = card["id"]
                    continue
                if cid in owned:
                    continue
                if fix := self.fixed_elsewhere(claim):
                    elsewhere[cid] = fix
                    continue
                sha = claim.get("broke_sha")
                same = [c for c in cards if sha and sha in map(self._broke_sha, c["claims"])]
                if same:
                    same[0]["claims"].append(cid)
                    todos.set_claims(same[0]["id"], same[0]["claims"])
                    owned[cid] = same[0]["id"]
                    self.changed = True
                else:
                    new.setdefault(str(sha or f"claim {cid}"), []).append(cid)
            room = todos.MAX_ITEMS - len(todos.load())
            for ids in list(new.values())[: max(0, room)]:
                owned.update(dict.fromkeys(ids, self._add(ids)["id"]))
        return elsewhere

    def _broke_sha(self, claim_id: str) -> str | None:
        return (self.claims.get(claim_id) or {}).get("broke_sha")

    def _add(self, ids: list[str]) -> dict:
        claims = [self.claims[i] for i in ids]
        provider = self.board.trunk_red
        self.changed = True
        return todos.add(
            task_prompt(claims, provider.checkout, self.trunk, provider.script),
            plain=True,
            model=settings.job_model("trunkred"),
            auto_title=title(claims, self.trunk),
            claims=ids,
        )

    def run(self) -> dict:
        """Moves every card on by one step, and returns what each is doing."""
        elsewhere = self.assign()
        cards = self._load_cards()
        held = self.record.get("tasks") or {}
        tasks = self.record["tasks"] = {c["id"]: held.get(c["id"]) or {} for c in cards}
        status = {}
        started = False
        for card in cards:
            memory = tasks[card["id"]]
            try:
                told = self._advance(card, memory, may_start=not started)
            except (common.ActionError, sessions.SessionError, AgentError, UnreadableState) as exc:
                memory["error"] = str(exc)
                told = {"state": "absent", "step": "failed"}
            started = started or told["step"] == "spawn"
            status[card["id"]] = {
                **told,
                "error": memory.get("error"),
                "next_spawn_at": next_spawn_at(memory.get("spawns") or [], self.now),
            }
        if self.changed:
            self.board.forget_sessions()
        return {"tasks": status, "elsewhere": elsewhere}

    def _advance(self, card: dict, memory: dict, may_start: bool) -> dict:
        state = observe(self.board, self.engine, card["id"], sessions.WORK_KIND, self.driven)
        open_ids = [c for c in card["claims"] if c in self.claims]
        if not open_ids:
            return {"state": state, "step": self._finish(card, memory, state)}
        memory.pop("done_at", None)
        prs = self.fixes(card)
        # A parked session looks after nothing, so the coordinator may.
        memory["prs"] = [] if card["parked"] else prs
        ready = next((n for n in prs if waits_for_a_person(self.pulls[n])), None)
        if not ready:
            memory.pop("ready", None)
        said = {"state": state, "ready": ready}
        if card["parked"]:
            return {**said, "step": "parked"}
        if all(self.fixed_elsewhere(self.claims[c], card["id"]) for c in open_ids):
            return {**said, "step": "elsewhere"}
        step = task_step(open_ids, state, memory, ready, self.now)
        if step == "spawn":
            step = self._start(card, memory, open_ids) if may_start else "wait"
        elif step == "nudge":
            step = self._nudge(card, memory, open_ids, ready)
        return {**said, "step": step}

    def _start(self, card: dict, memory: dict, open_ids: list[str]) -> str:
        recent = [t for t in memory.get("spawns") or [] if self.now - t < RESPAWN_WINDOW_SECONDS]
        memory.update(spawns=[*recent, self.now], told=open_ids, told_at=self.now)
        # Counted before it is attempted, so a start that hangs or fails still
        # pushes the next one back rather than retrying every tick.
        store(self.record)
        self.changed = True
        root, drivers = self.board.cfg.repo_root, self.board.drivers
        if work.start_repair(root, card["id"], start_note(card, open_ids), drivers) is None:
            return "wait"
        memory.pop("error", None)
        print(f"board: {self.trunk} is broken, started a fix for {', '.join(open_ids)}", flush=True)
        return "spawn"

    def _nudge(self, card: dict, memory: dict, open_ids: list[str], ready: str | None) -> str:
        name = sessions.session_name(card["id"], sessions.WORK_KIND)
        if self._typed(card["id"], name) or not account_moves.claim(name):
            return "wait"
        memory.update(told=open_ids, told_at=self.now)
        if ready:
            memory["ready"] = ready
        text = nudge_message(open_ids, self.trunk)
        error_retry.send_claimed(
            self.board, self.engine, name, name in self.driven, text, "the trunk reminder"
        )
        return "nudge"

    def _typed(self, card_id: str, name: str) -> bool:
        """Whether a terminal's input box holds text that someone has not sent."""
        return name not in self.driven and account_moves.typed_but_not_sent(
            self.engine.screen(name), claude.session_agent(card_id, sessions.WORK_KIND)
        )

    def _finish(self, card: dict, memory: dict, state: str) -> str:
        """Finishes a card whose claims are all fixed, once its session has rested for a while."""
        if not card["session"]:
            todos.remove(card["id"])
            self.changed = True
            return "finished"
        if state == "resting":
            if self.now - memory.setdefault("done_at", self.now) < FINISH_SECONDS:
                return "wait"
        elif state not in ("absent", "ended"):
            memory.pop("done_at", None)
            return "wait"
        name = sessions.session_name(card["id"], sessions.WORK_KIND)
        with pr_sessions.launch_lock(name):
            keep = state == "resting" and (card["pinned"] or self._in_use(card["id"], name))
            if state != "absent" and not keep:
                pr_sessions.end_session(self.engine, name, self.board.drivers)
            todos.mark_finished(card["id"])
        self.changed = True
        return "finished"

    def _in_use(self, card_id: str, name: str) -> bool:
        """Whether ending the session would cut something off. It then stays an ordinary one."""
        kind, drivers = sessions.WORK_KIND, self.board.drivers
        busy = pr_sessions.ending_reason(card_id, kind, self.engine, drivers, timers=True)
        return bool(busy) or self._typed(card_id, name)


def _end_old_lead(engine: object) -> None:
    name = f"{sessions.board()}-{OLD_LEAD}"
    if engine.exists(name):
        engine.kill(name)
        print(f"board: ended {name}, task cards fix the trunk now", flush=True)


# -- the tick -------------------------------------------------------------------


def supervise(board: object, engine: object | None = None, now: float | None = None) -> dict:
    """Read the claims, keep a card's session on each, wake what waits.

    Acts only on a record it could actually read: a failed read is not "no
    claims", and treating it as one would finish every card and restart every
    waiting converge into the same red gate.
    """
    now = time.time() if now is None else now
    entry = board.trunk_red_entry(blocking=True)
    # The cache serves the last good value beside a failed refresh, which is
    # right for the page and wrong here: it would act on claims as they were.
    if entry is None or entry.value is None or entry.error:
        board.trunk_red_status = {"checked_at": now, "error": getattr(entry, "error", None)}
        return board.trunk_red_status
    claims = entry.value.get("claims") or []
    open_ids = sorted(str(c["id"]) for c in claims)
    engine = engine if engine is not None else backends.current()
    earlier = getattr(board, "trunk_red_status", None) or {}
    status = {"checked_at": now, "open": open_ids, "error": None, "tasks": {}, "elsewhere": {}}
    try:
        record = load()
    except UnreadableState as exc:
        board.trunk_red_status = {**status, "error": str(exc)}
        return board.trunk_red_status
    record.pop("lead", None)
    try:
        _end_old_lead(engine)
        status.update(Repairs(board, engine, claims, record, now).run())
    except (common.ActionError, sessions.SessionError, UnreadableState) as exc:
        # The converges below need neither the cards nor their sessions.
        status["error"] = str(exc)

    sweep = record.get("sweep") or {}
    status["cards"] = earlier.get("cards") or {}
    if sweep.get("open") != open_ids or now - (sweep.get("at") or 0.0) >= SWEEP_EVERY_SECONDS:
        status["cards"] = sweep_converges(board, open_ids, record.setdefault("woken", {}))
        record["sweep"] = {"open": open_ids, "at": now}
    store(record)
    board.trunk_red_status = status
    return status
