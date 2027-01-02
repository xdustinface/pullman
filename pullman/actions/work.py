"""Tasks started from a prompt: todos, the backlog, the coordinator and trunk repairs."""

from __future__ import annotations

import threading
import time
from collections.abc import Callable
from pathlib import Path

from .. import (
    account_moves,
    agents,
    attention,
    backends,
    backlog,
    conversations,
    efforts,
    labels,
    session_outputs,
    sessions,
    settings,
    todos,
    workflow,
)
from ..agent_driver import BUSY_STATES, AgentError
from ..providers import UnreadableState
from . import categories, titles
from .claude import (
    CLAUDE_BOOT_TIMEOUT,
    _brief,
    _chosen_model,
    _claude_command,
    _launch_command,
    launch_driver,
    mark_fresh,
    next_agent,
    plan_launch,
    record_launch,
    resumable_conversation,
    session_agent,
)
from .common import ActionError, ActionResult
from .pr_sessions import (
    keep_settings,
    launch_lock,
    opens_in_driver,
    park_sessions,
    refuse_rejoining,
    refuse_restarting,
    refuse_without_terminals,
    send_to_driver,
)


def _refuse_long_prompt(prompt: str) -> None:
    """Refuses a prompt longer than `todos.MAX_PROMPT`, naming its length and the limit."""
    if len(prompt) > todos.MAX_PROMPT:
        raise ActionError(
            f"that prompt is {len(prompt)} characters and the limit is "
            f"{todos.MAX_PROMPT}. Shorten it, or put the detail in a file and "
            "point the prompt at it."
        )


def _picks(payload: dict) -> dict[str, str | None]:
    """Returns the model and effort a card asks for. One the board cannot launch is dropped.

    A level stays while its model is not listed. The launch checks it again.
    """
    model = settings.work_model(payload.get("model"))
    effort = efforts.kept(
        payload.get("effort"), model or settings.job_model("work") or _chosen_model(None)
    )
    return {"model": model, "effort": effort}


def todo_action(
    repo_root: Path, payload: dict, prefix: str | None = None, drivers=None
) -> tuple[ActionResult, str | None]:
    """Applies an action to the saved-prompt list, returning the result and any started session.

    A session starts in the main checkout, since `[work] prefix` is expected to
    create its own worktree. `drivers` runs it when Settings chose the agent view.
    """
    action = str(payload.get("action", "")).strip()
    if action == "add":
        prompt = str(payload.get("prompt", "")).strip()
        if not prompt:
            raise ActionError("the prompt is empty")
        _refuse_long_prompt(prompt)
        picks = _picks(payload)
        queue = _queue(payload)
        with todos.changing:
            item = todos.add(
                prompt,
                plain=bool(payload.get("plain")),
                **picks,
                issues=payload.get("issues"),
                auto_title=payload.get("title"),
                title=payload.get("name"),
                category=_category(payload),
            )
        if queue:
            try:
                backlog.fill(f"work-{item['id']}", queue, payload.get("held") is True)
            except (OSError, UnreadableState, backlog.BacklogError) as exc:
                todos.remove(item["id"])
                raise ActionError(f"its queued prompts could not be saved: {exc}", 409) from exc
        if not item["auto_title"]:
            titles.request(item)
        if not item["placed"]:
            categories.request(item)
        if payload.get("start"):
            return _todo_start(repo_root, item, prefix, drivers)
        return ActionResult(True, 0, "saved", [item["id"]]), None
    if action == "remove":
        return _todo_remove(
            str(payload.get("id", "")),
            bool(payload.get("end")),
            drivers,
            payload.get("moved_to"),
        ), None
    if action == "edit":
        prompt = str(payload.get("prompt", "")).strip()
        if not prompt:
            raise ActionError("the prompt is empty")
        _refuse_long_prompt(prompt)
        item = todos.edit(
            str(payload.get("id", "")),
            prompt,
            plain=bool(payload.get("plain")),
            **_picks(payload),
        )
        if item is None:
            raise ActionError("no saved prompt with that id")
        if not item["auto_title"]:
            titles.request(item)
        # An edit after a start does not reach the running conversation.
        if item.get("started_at"):
            return ActionResult(True, 0, "saved — its session still has the old prompt", []), None
        return ActionResult(True, 0, "saved", []), None
    if action in ("rename", "pin", "place"):
        return _todo_set(action, payload), None
    if action == "restore":
        item = todos.restore(str(payload.get("id", "")))
        return ActionResult(bool(item), 0, "restored" if item else "nothing to restore", []), None
    if action == "start":
        wanted = str(payload.get("id", ""))
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is None:
            raise ActionError("no saved prompt with that id")
        return _todo_start(repo_root, item, prefix, drivers, again=bool(payload.get("again")))
    if action == "park":
        wanted = str(payload.get("id", ""))
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is None:
            raise ActionError("no saved prompt with that id")
        with launch_lock(sessions.session_name(wanted, sessions.WORK_KIND)):
            ended = _park_card(item, drivers)
            todos.mark_parked(wanted)
        # The card keeps `started_at`, so the next start resumes instead of retyping the prompt.
        return ActionResult(True, 0, "parked" if ended else "nothing to park", []), None
    raise ActionError(
        "action must be add, edit, remove, rename, pin, place, restore, start or park"
    )


def _todo_set(action: str, payload: dict) -> ActionResult:
    """Changes how a card shows: its title, whether it is pinned or its category."""
    card = str(payload.get("id", ""))
    if action == "rename":
        # A title is display only. Clearing it shows the automatic one again.
        item = todos.rename(card, str(payload.get("title", "")))
        said = "named" if item and item["title"] else "back to its automatic title"
    elif action == "pin":
        item = todos.set_pinned(card, bool(payload.get("pinned")))
        said = "pinned" if item and item["pinned"] else "unpinned"
    else:
        with todos.changing:
            item = todos.place(card, _category(payload))
        said = "moved"
    if item is None:
        raise ActionError("no saved prompt with that id")
    return ActionResult(True, 0, said, [])


def _category(payload: dict) -> str | None:
    """Returns the id of the category a request names, or None when it names none."""
    wanted = payload.get("category")
    if not wanted:
        return None
    if not any(c["id"] == wanted for c in settings.categories()):
        raise ActionError("that category is not on the board any more")
    return wanted


def _queue(payload: dict) -> list[str]:
    """Returns the prompts a new card's session gets after its first, checked one by one."""
    queue = payload.get("queue") or []
    if not isinstance(queue, list) or not all(isinstance(p, str) and p.strip() for p in queue):
        raise ActionError("`queue` must be a list of prompts")
    for prompt in queue:
        _refuse_long_prompt(prompt)
    return [prompt.strip() for prompt in queue]


def handover(card_id: str, cfg) -> dict:
    """Returns what another board's card needs to carry on this one's work.

    `note` goes after the prompt and points a new session at the earlier conversation, its branch
    and its saved files. It is empty for a card with none of them, such as one never started.
    `queue` holds the prompts still queued behind the session, and `held` whether they wait.
    """
    card = next((i for i in todos.load() if i["id"] == card_id), None)
    if card is None:
        raise ActionError("no saved prompt with that id")
    queued = backlog.load(f"work-{card_id}")
    return {
        "note": _handover_note(card, cfg),
        "queue": [item["prompt"] for item in queued["items"]],
        "held": queued["held"],
    }


def _handover_note(card: dict, cfg) -> str:
    session = card.get("session")
    if not session:
        return ""
    lines = []
    path = conversations.transcript(workflow.claude_id(card["id"], sessions.WORK_KIND))
    # The path is cached, and Claude deletes old transcripts.
    if path is not None and path.is_file():
        lines.append(
            f"- The earlier conversation is saved in {path}. It is JSON lines and can be long, so "
            "search it rather than reading it whole. Look for the plan, my answers and the "
            "latest messages first."
        )
    branch = labels.work_branch(card)
    # Continuing on the trunk would commit to it.
    if branch and not (cfg.github.is_trunk(branch) if cfg.github else branch == "main"):
        lines.append(
            f"- It worked on the branch `{branch}`. If this repository has that branch, continue "
            "on it, in its worktree if there is one. Otherwise its code is only a reference."
        )
    saved = session_outputs.outputs(session)
    if saved:
        lines.append(f"- The files it saved for me are in {saved[0]['folder']}.")
    if not lines:
        return ""
    return "\n".join(
        [
            f"This task was moved here from the {cfg.name} board, where a session already worked "
            "on it and was ended. Carry on from where it stopped instead of starting over.",
            *lines,
        ]
    )


def _todo_remove(wanted: str, end: bool, drivers=None, moved_to: object = None) -> ActionResult:
    """Removes a card, first ending its session when `end` is set."""
    if end:
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is not None:
            _park_card(item, drivers)
    removed = todos.remove(wanted, moved_to)
    # The id comes back so the page can offer an undo.
    if removed is None:
        # The trash tells a second press of Remove from an unknown id.
        if todos.was_removed(wanted):
            return ActionResult(True, 0, "already gone", [])
        raise ActionError("no saved prompt with that id")
    name = removed.get("title") or removed.get("auto_title") or removed["prompt"]
    short = name[:48] + ("…" if len(name) > 48 else "")
    return ActionResult(True, 0, f"removed “{short}”", [removed["id"]])


def _park_card(item: dict, drivers=None) -> list[str]:
    """Ends a card's session and returns the names ended. The conversation id is kept.

    Refused while the session moves to another account, since the move would start it again.
    """
    if account_moves.is_moving(str(item.get("session") or "")):
        raise ActionError("that session is restarting, try again shortly", 409)
    return park_sessions(backends.current(), lambda s: s.name == item.get("session"), drivers)


def _refuse_lost_conversation(item: dict, name: str, engine: object, drivers) -> None:
    """Refuses to start a card whose recorded conversation is gone, unless its session runs.

    The refusal can be overridden, since a new start sends the prompt again and may redo
    finished work. A Codex launch still waiting for its id never had a conversation to lose.
    While the board has yet to rejoin the session, the refusal says so and has no override.
    """
    cid = workflow.claude_id(item["id"], "work")
    if not cid or workflow.codex_launch(item["id"], "work") is not None:
        return
    refuse_rejoining(lambda s: s.name == name, drivers)
    if drivers is not None and drivers.running(name) is not None:
        return
    if engine.exists(name) and not engine.exited(name):
        return
    why = ""
    if agents.of_conversation(cid) == agents.CLAUDE:
        why = " Claude Code deletes conversations that were not used for a while."
    raise ActionError(
        f"This card's earlier conversation is no longer on this machine.{why}\n\n"
        "Starting again sends the card's original prompt to a new conversation, "
        "which may redo work that is already finished.",
        409,
        retry=True,
    )


def start_repair(
    repo_root: Path, card_id: str, note: str = "", drivers=None
) -> ActionResult | None:
    """Starts the card of a broken trunk on a new conversation, or returns None to leave it.

    Never resumed, since a resumed conversation can open on a menu, or on what ended it before.
    `note` goes after the card's prompt. A card the user parked or removed meanwhile is left.
    """
    with launch_lock(sessions.session_name(card_id, sessions.WORK_KIND)):
        item = next((i for i in todos.load() if i["id"] == card_id), None)
        if item is None or item["parked"] or not todos.repairing(item):
            return None
        sent = f"{item['prompt']}\n\n{note}" if note else item["prompt"]
        return _todo_start(repo_root, item, None, drivers, anew=sent)[0]


def _todo_start(
    repo_root: Path,
    item: dict,
    prefix: str | None,
    drivers=None,
    again: bool = False,
    anew: str | None = None,
) -> tuple[ActionResult, str]:
    """Starts this prompt's session, or resumes its conversation.

    The agent starts on the prompt when the conversation is new, or when it is gone and
    `again` confirms starting over. `anew` always starts a new conversation, with that prompt.
    """
    with launch_lock(sessions.session_name(item["id"], sessions.WORK_KIND)):
        return _start_card(repo_root, item, prefix, drivers, again, anew)


def _start_card(
    repo_root: Path, item: dict, prefix: str | None, drivers, again: bool, anew: str | None
) -> tuple[ActionResult, str]:
    engine = backends.current()
    first_time = not item.get("started_at")
    name = sessions.session_name(item["id"], "work")
    if account_moves.is_moving(name):
        raise ActionError("that session is restarting, try again shortly", 409)
    # Task sessions run in the main checkout, never the board's own root, so
    # their transcripts are filed where every board looks. `resuming` is read
    # first because `_launch_command` silently starts fresh when nothing is found.
    home = todos.main_checkout(repo_root)
    resuming = anew is None and resumable_conversation(item["id"], "work", home)
    if not (first_time or resuming or again or anew):
        _refuse_lost_conversation(item, name, engine, drivers)
    agent = next_agent(item["id"], "work", item.get("model"))
    google = (session_agent(item["id"], "work") if resuming else agent) == agents.ANTIGRAVITY
    lead = "" if google or item.get("plain") or not prefix else agents.skill_call(prefix, agent)
    prompt = lead + (anew or item["prompt"]) if first_time or not resuming else None
    # Without `fresh`, a launch always resumes a recorded Antigravity conversation.
    held = workflow.claude_id(item["id"], "work")
    lost = not resuming and agents.of_conversation(held) == agents.ANTIGRAVITY
    fresh = lost or anew is not None
    picks = {"model": item.get("model"), "effort": item.get("effort")}
    try:
        if google and drivers is None:
            raise ActionError("Google Antigravity requires Agent view", 409)
        if google and engine.exists(name) and engine.exited(name):
            # One view per session: an ended terminal still holds the name.
            engine.kill_and_wait(name)
        if opens_in_driver(name, False, engine, drivers, require_driver=google):
            started = drivers.running(name) is None
            if started:
                launch = plan_launch(item["id"], "work", home, fresh, prompt=prompt, **picks)
                if resuming:
                    launch = keep_settings(launch, drivers, item.get("model"))
                launch_driver(drivers, launch)
        elif google:
            # A terminal still runs under this name, with the agent the card had before.
            engine.touch(name)
            started = False
        else:
            refuse_without_terminals(engine)
            work_command, work_home, record = _launch_command(
                item["id"], "work", home, fresh=fresh, prompt=prompt, **picks
            )
            name, started = engine.ensure(item["id"], work_home, work_command, "work")
            if started:
                mark_fresh(name)
                record_launch(record)
        todos.mark_started(item["id"], name)
        if started and first_time:
            if lead:
                message = f"started — {lead.strip()} is planning"
            else:
                message = f"started — {agent.capitalize()} has the prompt"
        elif started and resuming:
            message = "brought back — its conversation resumed"
        elif started:
            message = "its earlier conversation is gone — started again from the prompt"
        else:
            message = "already running — attaching"
        return ActionResult(True, 0, message, [name]), name
    except sessions.SessionError as exc:
        raise ActionError(f"the task could not be prepared: {exc}", 409) from exc


def _brief_kept_session(engine: object, name: str, prompt: str, what: str) -> None:
    """Sends a kept-alive session its first prompt, or ends it.

    A session left without its prompt would look alive to its supervisor and
    never be restarted. Ended, it is respawned on the next tick.
    """
    mark_fresh(name)
    engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
    if not engine.send_prompt(name, prompt):
        engine.kill(name)
        raise ActionError(
            f"{what} started, but its first prompt did not reach it, so it was ended to retry",
            409,
        )


def start_coordinator(
    repo_root: Path,
    prompt: str,
    fresh: bool = False,
    model: str | None = None,
    engine: object | None = None,
) -> tuple[ActionResult, bool]:
    """Opens the coordinator, starting it with `prompt` when it is not running.

    Resumed by default, because the operator answers its questions in this
    conversation. `prompt` is typed only into a session started here. Returns the
    result and whether this call started the session.
    """
    engine = engine if engine is not None else backends.current()
    if not engine.available():
        raise ActionError("no session backend is installed, so the board cannot hold sessions", 409)
    if account_moves.is_moving(sessions.fixed_name(sessions.COORD_KIND)):
        raise ActionError("the coordinator is restarting, try again shortly", 409)
    home = todos.main_checkout(repo_root)
    command, where = _claude_command(
        sessions.COORD_ID,
        sessions.COORD_KIND,
        home,
        fresh=fresh,
        model=settings.job_model(sessions.COORD_KIND) or model,
        brief=_brief(sessions.COORD_KIND),
    )
    try:
        if fresh:
            name = engine.restart(sessions.COORD_ID, where, command, sessions.COORD_KIND)
            started = True
        else:
            name, started = engine.ensure(sessions.COORD_ID, where, command, sessions.COORD_KIND)
        if not started:
            return ActionResult(True, 0, "coordinator open", [name]), False
        _brief_kept_session(engine, name, prompt, "the coordinator")
    except sessions.SessionError as exc:
        raise ActionError(f"the coordinator could not be started: {exc}", 409) from exc
    message = (
        "fresh coordinator started, /resume brings back the last one"
        if fresh
        else ("coordinator started, running a pass")
    )
    return ActionResult(True, 0, message, [name]), True


BACKLOG_ACTIONS = ("add", "edit", "remove", "move", "run", "restore", "hold", "skip")

# How long the top prompt waits after a turn ends, so the reader can stop it from going.
AUTOSEND_DELAY = 5.0


def backlog_session(subject: str) -> str:
    """Returns the session a subject's backlog sends into.

    For a pull request that is always `main`, since the other kinds each run their own loop.
    """
    subject = backlog.clean_subject(subject)
    if subject.startswith("work-"):
        return sessions.session_name(subject[len("work-") :], sessions.WORK_KIND)
    return sessions.session_name(subject[len("pr-") :], "main")


def backlog_subject(session: str) -> str | None:
    """Returns the subject whose backlog sends into `session`, or None when none does.

    The inverse of `backlog_session`.
    """
    parsed = sessions.parse_name(session)
    if parsed is None:
        return None
    key, kind = parsed
    subject = {sessions.WORK_KIND: f"work-{key}", "main": f"pr-{key}"}.get(kind)
    if subject is None:
        return None
    try:
        return backlog.clean_subject(subject)
    except backlog.BacklogError:
        return None


class BacklogAutosend:
    """Sends a driven session's top queued prompt `AUTOSEND_DELAY` seconds after a turn completes.

    Only a turn that ended `completed` starts the wait, so an interrupt or a failure leaves
    the queue alone. The send goes through `_backlog_run`, which refuses a session that is busy
    or waits on a person by then. `on_sent` is called with the session a prompt went to.
    """

    def __init__(
        self, drivers, on_sent: Callable[[str], None] | None = None, delay: float = AUTOSEND_DELAY
    ):
        self.drivers = drivers
        self.on_sent = on_sent
        self.delay = delay
        self.blocked = lambda: False
        self._deferred = set()
        # The subjects cancelled since they were last armed. `suspend` hands the countdowns to
        # the pause, so a later `cancel` can only reach them through this.
        self._cancelled: set[str] = set()
        self._sending = 0
        self._lock = threading.Lock()
        self._waits: dict[str, tuple[float, threading.Timer]] = {}

    def heard(self, session: str, event: dict) -> None:
        """Takes one event a driven session logged."""
        kind = event.get("type")
        if kind not in ("turn.start", "turn.end") or event.get("backfill"):
            return
        subject = backlog_subject(session)
        if subject is None:
            return
        if kind == "turn.end" and event.get("status") == "completed":
            self.arm(subject)
        else:
            self.cancel(subject)

    def arm(self, subject: str) -> None:
        """Starts the wait for `subject`, unless its queue is empty, held or unreadable."""
        with self._lock:
            self._cancelled.discard(subject)
        try:
            data = backlog.load(subject)
        except UnreadableState:
            return
        if data["held"] or not data["items"]:
            return
        timer = threading.Timer(self.delay, self._fire, (subject,))
        timer.daemon = True
        with self._lock:
            old = self._waits.pop(subject, None)
            self._waits[subject] = (time.time() + self.delay, timer)
        if old is not None:
            old[1].cancel()
        timer.start()

    def cancel(self, subject: str) -> None:
        with self._lock:
            self._cancelled.add(subject)
            self._deferred.discard(subject)
            wait = self._waits.pop(subject, None)
        if wait is not None:
            wait[1].cancel()

    def sending(self) -> bool:
        with self._lock:
            return self._sending > 0

    def cancelled(self) -> set[str]:
        """Returns the subjects cancelled since they were last armed."""
        with self._lock:
            return set(self._cancelled)

    def suspend(self) -> set[str]:
        """Save the countdowns that should restart when the board resumes."""
        with self._lock:
            for _, timer in self._waits.values():
                timer.cancel()
            subjects = self._deferred.union(self._waits)
            self._waits.clear()
            self._deferred.clear()
            return subjects

    def resume(self, subjects: list[str]) -> None:
        """Restart saved countdowns and any that expired while sessions reconnected.

        Skips the ones cancelled since `suspend`.
        """
        with self._lock:
            waiting = self._deferred.union(subjects) - self._cancelled
            self._deferred.clear()
            self._cancelled.clear()
        for subject in waiting:
            self.arm(subject)

    def due(self, subject: str) -> float | None:
        """Returns when `subject`'s top prompt goes by itself, or None when it waits for a press."""
        with self._lock:
            wait = self._waits.get(subject)
        return wait[0] if wait else None

    def busy(self) -> bool:
        """Whether a prompt is being sent or about to be. A restart forgets it."""
        with self._lock:
            return bool(self._waits or self._deferred or self._sending)

    def _fire(self, subject: str) -> None:
        with self._lock:
            wait = self._waits.get(subject)
            if not wait or wait[1] is not threading.current_thread():
                return
            self._waits.pop(subject)
            if self.blocked():
                self._deferred.add(subject)
                return
            self._sending += 1
        try:
            self._send(subject)
        finally:
            with self._lock:
                self._sending -= 1

    def _send(self, subject: str) -> None:
        name = backlog_session(subject)
        # Read before `running`, since a session gets its driver before it stops `rejoining`.
        rejoining = self.drivers.rejoining(name)
        # Only a driven session, since the terminal's screen says too little to type into safely.
        if self.drivers.running(name) is None:
            if rejoining:
                self.arm(subject)
            return
        try:
            if backlog.load(subject)["held"]:
                return
            result = _backlog_run(subject, False, self.drivers)
        except (ActionError, UnreadableState) as exc:
            print(f"board: kept {subject}'s next prompt queued: {exc}", flush=True)
            return
        if self.on_sent is not None:
            self.on_sent(result.command[0])


def backlog_action(
    payload: dict, drivers=None, autosend: BacklogAutosend | None = None
) -> ActionResult:
    """Applies an action to a session's prompt queue: add, edit, remove, move, run, restore,
    hold or skip.

    `run` sends the top prompt to a session in either view, a driver of `drivers` included.
    `hold` sets whether the queue may send by itself, and `skip` stops the wait `autosend` runs
    after this turn.
    """
    action = str(payload.get("action", "")).strip()
    if action not in BACKLOG_ACTIONS:
        raise ActionError(f"action must be one of {', '.join(BACKLOG_ACTIONS)}")
    try:
        subject = backlog.clean_subject(payload.get("subject"))
    except backlog.BacklogError as exc:
        raise ActionError(str(exc)) from exc
    item_id = str(payload.get("id", ""))

    try:
        if action == "add":
            at = payload.get("at")
            backlog.add(
                subject, str(payload.get("prompt", "")), at if isinstance(at, int) else None
            )
            return ActionResult(True, 0, "queued", [])
        if action == "hold":
            held = payload.get("held") is True
            backlog.set_held(subject, held)
            if autosend is not None:
                autosend.cancel(subject)
                # Let go while the session rests, the top prompt counts down as after a turn.
                driver = drivers.running(backlog_session(subject)) if drivers is not None else None
                if not held and driver is not None and driver.state() == "idle":
                    autosend.arm(subject)
            return ActionResult(True, 0, "held" if held else "sends by itself again", [])
        if action == "skip":
            if autosend is not None:
                autosend.cancel(subject)
            return ActionResult(True, 0, "it waits for the next turn", [])
        if action == "edit":
            if backlog.edit(subject, item_id, str(payload.get("prompt", ""))) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "saved", [])
        if action == "remove":
            if backlog.remove(subject, item_id) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "removed", [])
        if action == "move":
            if backlog.move(subject, item_id, int(payload.get("delta") or 0)) is None:
                raise ActionError("no queued prompt with that id")
            return ActionResult(True, 0, "moved", [])
        if action == "restore":
            if backlog.restore_sent(subject, item_id) is None:
                raise ActionError("that prompt is not in the sent list")
            return ActionResult(True, 0, "back at the top", [])
    except backlog.BacklogError as exc:
        raise ActionError(str(exc)) from exc
    if autosend is not None:
        # A prompt sent by hand starts the next turn, so the wait must not send another into it.
        autosend.cancel(subject)
    return _backlog_run(subject, bool(payload.get("force")), drivers, item_id, by_hand=True)


def _backlog_run(
    subject: str, force: bool, drivers=None, want: str = "", by_hand: bool = False
) -> ActionResult:
    """Types the top prompt into the session, then takes it off the queue.

    The prompt is removed only after the send succeeds, so a failed send loses nothing.
    A second send for `subject` while one is under way is refused, not run after it, because
    the session has just been given a prompt. A `want` id that is no longer the top is refused,
    so a press meant for a prompt the timer already sent does not send the next one.
    """
    try:
        with backlog.sending(subject) as item:
            if want and item["id"] != want:
                raise ActionError("that prompt has already gone, or is no longer next", 409)
            return _send_top(subject, item, force, drivers, by_hand)
    except backlog.BacklogError as exc:
        raise ActionError(str(exc), 409) from exc


def _send_top(
    subject: str, item: dict, force: bool, drivers=None, by_hand: bool = False
) -> ActionResult:
    name = backlog_session(subject)
    # Not overridable by `force`: a prompt sent during a restart is lost.
    refuse_restarting(name, drivers, True, "that session")
    driver = drivers.running(name) if drivers is not None else None
    if driver is not None:
        state = driver.state()
        if not force and state in BUSY_STATES:
            raise ActionError(f"the session is busy: {BUSY_STATES[state]}", 409)
        try:
            receipt = send_to_driver(driver, item["prompt"], steer=force)
        except AgentError as exc:
            raise ActionError(
                f"the prompt did not reach the session, so it stays queued: {exc}", 409
            ) from exc
        backlog.mark_sent(subject, item["id"], receipt, by_hand)
        return ActionResult(True, 0, "sent to the session", [name])
    engine = backends.current()
    if not engine.available():
        raise ActionError("zmx is not installed, so the board cannot reach the session", 409)
    if not any(s.name == name for s in engine.live()):
        # Never started as a side effect of sending a prompt.
        raise ActionError("that session is not open — open it first, then run this", 409)
    if not force:
        pr, kind = sessions.parse_name(name)
        ok, why = attention.ready_for_a_prompt(engine.screen(name), session_agent(pr, kind))
        if not ok:
            raise ActionError(f"the session is busy: {why}", 409)
    if not engine.send_prompt(name, item["prompt"]):
        raise ActionError("the prompt did not reach the session, so it stays queued", 409)
    backlog.mark_sent(subject, item["id"], by_hand=by_hand)
    return ActionResult(True, 0, "sent to the session", [name])
