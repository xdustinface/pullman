"""The board's driver sessions: reattached on start, commanded by the page and read for the cards.

A driver session is one the board runs through `AgentDriver` instead of a terminal. Its events are
logged per session (`agent_driver.EventLog`), so the page follows a session by reading that log,
and this registry only wakes the readers when a driver reports something new.
"""

from __future__ import annotations

import contextlib
import functools
import threading
import time
import uuid
import weakref
from collections.abc import Callable
from pathlib import Path

from . import agents, converge, session_outputs, sessions, todos
from .agent_driver import (
    BUSY_STATES,
    PAGE_COMMANDS,
    AgentDriver,
    AgentError,
    LogTail,
    agents_dir,
    deliver,
    dispatch,
    last_state,
    load_meta,
    log_path,
    log_starting,
    read_events,
    settle_exited,
)
from .antigravity_driver import AntigravityDriver
from .claude_driver import ClaudeDriver
from .claude_driver import check_mode as check_claude_mode
from .codex_driver import CodexDriver
from .codex_driver import check_mode as check_codex_mode
from .providers import UnreadableState, read_state, write_json
from .workflow_run import INTERRUPTED, STOPPED_BY_USER

# How each agent's session is joined again after a board restart. A Claude host that is gone is
# not started again, and a Codex thread is resumed through the shared daemon.
REJOIN = {
    agents.CLAUDE: ClaudeDriver.rejoin,
    agents.CODEX: CodexDriver.reattach,
    agents.ANTIGRAVITY: AntigravityDriver.reattach,
}
DRIVERS = {
    agents.CLAUDE: ClaudeDriver,
    agents.CODEX: CodexDriver,
    agents.ANTIGRAVITY: AntigravityDriver,
}
CHECK_MODES = {agents.CLAUDE: check_claude_mode, agents.CODEX: check_codex_mode}
# The most characters a card is sent of a request's words, since a command can be a whole script.
ASK_CHARS = 200
# How long a failed start waits for its Claude host to exit, so the board may log the failure.
FAILED_START_WAIT = 2.0
# How old, in seconds, what Codex said about its commands may be before it is asked again.
LEFT_RUNNING_SECONDS = 5.0
# Claude's tools that wake its session later. Unless told to save it, Claude keeps the timer in
# its own process.
TIMER_TOOLS = ("CronCreate", "ScheduleWakeup")


def lost_path() -> Path:
    """Returns the file that keeps why each session could not be joined again, by session name."""
    return todos.state_dir() / "lost-sessions.json"


def left_running(driver) -> bool:
    """Whether a Codex driver session at rest left commands running, which end with its process.

    Its subagents count too. Also true when Codex does not say, since a build would be lost
    without a word.
    """
    if driver.state() in BUSY_STATES:
        return False
    try:
        return any(driver.background_commands(thread) for thread in driver.command_threads())
    except AgentError:
        return True


class Starting:
    """A session's driver while its agent starts. It reads `starting`, and anything else waits for
    the start to end and goes to the driver."""

    def __init__(
        self,
        driver: AgentDriver,
        cwd: Path,
        model: str | None,
        mode: dict | None,
        effort: str | None = None,
    ):
        self.driver = driver
        self.agent = driver.agent
        self.cwd = Path(cwd)
        self.model = model
        self.mode = mode or {}
        self.effort = effort
        self.error: str | None = None
        self._done = threading.Event()

    def state(self) -> str:
        if not self._done.is_set():
            return "starting"
        return "exited" if self.error else self.driver.state()

    def started(self) -> AgentDriver:
        """Returns the driver once its agent runs. Raises `AgentError` when the start failed."""
        self._done.wait()
        if self.error:
            raise AgentError(self.error)
        return self.driver

    def settle(self, error: str | None = None) -> None:
        self.error = error
        self._done.set()

    def __getattr__(self, name: str):
        return getattr(self.started(), name)


class Followed:
    """What a session's log says still runs or waits, read on from where the last read stopped."""

    def __init__(self, path: Path):
        self._tail = LogTail(path)
        self.turn = ""
        self.end = ""
        # Why the last turn failed, when its agent said so.
        self.error = ""
        self._clear()

    def _clear(self) -> None:
        # The background workflows that have not ended, and whether Claude lists any other task.
        self.runs: set[str] = set()
        self.tasks = False
        self.task_items = set()
        self.workflow_items = {}
        # Whether the agent set itself a timer. Its firing is not logged, so this stays set.
        self.timer = False
        # The requests nobody has answered, by key, oldest first.
        self.requests: dict[str, dict] = {}

    def read(self) -> Followed:
        for event in self._tail.read():
            kind, state = event.get("type"), event.get("state")
            if kind == "turn.start":
                self.turn, self.end, self.error = event.get("turn"), "", ""
            elif kind == "turn.end" and event.get("turn") == self.turn:
                # A turn cut off by a lost connection can continue, like one its process left open.
                lost = event.get("lost")
                self.end = "interrupted" if lost else event.get("status")
                self.error = "" if lost else event.get("error") or ""
            elif kind == "workflow":
                self.workflow_items[event["run"]] = event.get("item")
                (self.runs.add if event.get("status") == "running" else self.runs.discard)(
                    event["run"]
                )
            elif kind == "approval.request":
                self.requests[event["request"]] = event
            elif kind == "approval.resolved":
                self.requests.pop(event["request"], None)
            elif kind == "state" and state in ("starting", "exited"):
                # All of it ends with the process, which may have had no time to log that.
                self._clear()
                # The last turn is kept, so a resume can continue it in the next process.
                if self.turn and not self.end:
                    self.end = "interrupted"
            elif kind == "tasks":
                self.tasks = bool(event.get("tasks"))
                # Keep the same stop target when the tool call arrives in a later event.
                self.task_items = {
                    f"task:{t['task_id']}" if t.get("task_id") else t.get("item")
                    for t in event.get("tasks") or []
                }
            elif kind == "tool.start" and not event.get("backfill"):
                self.timer = self.timer or event.get("title") in TIMER_TOOLS
        return self


def _clipped(text: object) -> str:
    """Returns `text` on one line of at most `ASK_CHARS` characters."""
    line = " ".join(str(text or "").split())
    return line if len(line) <= ASK_CHARS else line[: ASK_CHARS - 1].rstrip() + "…"


class Drivers:
    """The driver sessions the board holds, by session name."""

    def __init__(self, options: dict[str, dict] | None = None, *, cfg=None):
        self.cfg = cfg
        # Extra arguments for each agent's driver, such as the command that runs the agent.
        self.options = options or {}
        self._changed = threading.Condition()
        self._drivers: dict[str, AgentDriver] = {}
        # When each session last logged an event, and how many events woke its readers.
        self._last: dict[str, float] = {}
        self._version: dict[str, int] = {}
        self._followed: dict[str, Followed] = {}
        # The saved sessions `reattach_all` has not tried yet.
        self._rejoining: set[str] = set()
        # When each idle Codex driver was last asked for commands left running, and the answer.
        self._left: weakref.WeakKeyDictionary[CodexDriver, tuple[float, bool]] = (
            weakref.WeakKeyDictionary()
        )
        # The drivers being asked now.
        self._asking: set[CodexDriver] = set()
        # Called with each event a session logs, after its readers are woken.
        self.observers: list[Callable[[str, dict], None]] = []

    def expect_saved(self) -> list[str]:
        """Marks every session the state directory holds as `rejoining`, and returns their names."""
        names = sorted(path.stem for path in agents_dir().glob("*.json"))
        with self._changed:
            self._rejoining = set(names)
        return names

    def rejoining(self, session: str) -> bool:
        """Whether `reattach_all` has yet to try `session`, so `running` cannot answer for it."""
        with self._changed:
            return session in self._rejoining

    def unjoined(self) -> list[sessions.Session]:
        """Returns the board's `rejoining` sessions that no driver runs yet."""
        with self._changed:
            names = sorted(self._rejoining)
        found = []
        for name in names:
            parsed = sessions.parse_name(name)
            if parsed and self.running(name) is None:
                found.append(sessions.Session(name=name, pr=parsed[0], kind=parsed[1], touched=0.0))
        return found

    def reattach_all(self) -> None:
        """Joins every session the state directory holds that did not end."""
        for session in self.expect_saved():
            try:
                self.reattach(session)
            except Exception as exc:  # noqa: BLE001 - one broken session must not keep the rest
                print(f"board: could not reattach {session}: {exc}", flush=True)
            finally:
                with self._changed:
                    self._rejoining.discard(session)

    def reattach(self, session: str) -> AgentDriver | None:
        """Joins `session` again, or logs it `exited` when its conversation is gone.

        Returns None for a session that ended or never opened.
        """
        events = read_events(log_path(session))
        meta = load_meta(session)
        agent = meta.get("agent")
        rejoin = REJOIN.get(agent)
        if rejoin is None or last_state(events) in (None, "exited"):
            return None
        if last_state(events) == "starting":
            # The board went down mid-start, so the launch was never recorded or prompted.
            if agent == agents.CLAUDE:
                with contextlib.suppress(AgentError):
                    rejoin(session, **self.options.get(agent, {})).stop()
            settle_exited(session, "the board stopped while the session started", FAILED_START_WAIT)
            return None
        # Listening from the start, so a reader hears what the rejoin itself logs.
        heard = functools.partial(self._heard, session)
        args = dict(self.options.get(agent, {}))
        # A record an older board saved names no folder. A running Claude host already has its own.
        if agent != agents.CLAUDE and not meta.get("folder"):
            parsed = sessions.parse_name(session)
            if parsed:
                pr, kind = parsed
                args["folder"] = session_outputs.artifact_folder(kind, pr)
        try:
            driver = rejoin(session, listener=heard, **args)
        except AgentError as exc:
            reason = (
                f"The board could not reconnect to this session: {str(exc).rstrip('.')}."
                " Open it again to resume its conversation."
            )
            settle_exited(session, reason)
            with self._changed:
                write_json(lost_path(), {**read_state(lost_path(), dict), session: reason})
            raise
        if driver.state() == "exited":
            return None
        self.add(session, driver, events[-1]["at"] if events else None)
        if self.cfg and agent in (agents.CODEX, agents.ANTIGRAVITY):
            meta = load_meta(session)
            seen = events[-1]["seq"]
            self._workflow(driver, Path(meta["cwd"]), meta.get("conversation"), False, seen)
        return driver

    def lost(self, live: set[str]) -> dict[str, str]:
        """Returns why each session could not be joined again, by name, and forgets the `live` ones.

        Kept on disk, since a later restart does not try an ended session again.
        """
        with self._changed:
            try:
                held = read_state(lost_path(), dict)
            except UnreadableState:
                return {}
            kept = {name: reason for name, reason in held.items() if name not in live}
            if kept != held:
                # One that cannot be forgotten now is tried again on the next poll.
                with contextlib.suppress(OSError):
                    write_json(lost_path(), kept)
            return kept

    def add(self, session: str, driver: AgentDriver, last: float | None = None) -> None:
        """Holds `driver` as the board's handle on `session`, which last logged at `last`."""
        driver.listener = functools.partial(self._heard, session)
        with self._changed:
            self._drivers[session] = driver
            self._last[session] = last or time.time()

    def touch(self, session: str) -> None:
        """Counts `session` as heard from now, before its agent logs what it was just sent."""
        with self._changed:
            if session in self._drivers:
                self._last[session] = time.time()

    def get(self, session: str) -> AgentDriver | None:
        with self._changed:
            return self._drivers.get(session)

    def running(self, session: str) -> AgentDriver | None:
        """Returns the driver of `session` while its conversation's process runs, else None."""
        driver = self.get(session)
        return driver if driver is not None and driver.state() != "exited" else None

    def cut_by_restart(self) -> bool:
        """Whether a restart of the board would cut a session off.

        That is one that starts or is joined again, and an agent that runs as the board's own
        child while it has a turn, a Codex subagent or a Codex background command running.
        Every other agent outlives the board. Never waits for Codex.
        """
        with self._changed:
            if self._rejoining:
                return True
            held = list(self._drivers.items())
        for session, driver in held:
            state = driver.state()
            if state == "starting":
                return True
            own = driver.driver if isinstance(driver, Starting) else driver
            child = isinstance(own, AntigravityDriver) or (
                isinstance(own, CodexDriver) and own.transport == "stdio"
            )
            if not child or state == "exited":
                continue
            if state in BUSY_STATES:
                return True
            if isinstance(own, CodexDriver) and (
                own.runs_subagents() or self._last_left_running(session, own)
            ):
                return True
        return False

    def _last_left_running(self, session: str, driver: CodexDriver) -> bool:
        """Returns the last answer of `left_running`, and asks again in a thread once it is old.

        True without an answer from after the session's last event, since a turn can have left a
        command running.
        """
        with self._changed:
            asked, left = self._left.get(driver, (0.0, True))
            if asked < self._last.get(session, 0.0):
                asked, left = 0.0, True
            if time.time() - asked < LEFT_RUNNING_SECONDS or driver in self._asking:
                return left
            self._asking.add(driver)
        threading.Thread(target=self._ask_left_running, args=(driver,), daemon=True).start()
        return left

    def _ask_left_running(self, driver: CodexDriver) -> None:
        asked, left = time.time(), True
        try:
            left = left_running(driver)
        finally:
            with self._changed:
                self._left[driver] = (asked, left)
                self._asking.discard(driver)

    def hosts_converge(self) -> bool:
        """Whether the board itself runs a Converge. A restart ends that run for good."""
        with self._changed:
            return any(converge.running(driver) for driver in self._drivers.values())

    def launch(
        self,
        session: str,
        agent: str,
        cwd: Path,
        conversation: str | None = None,
        model: str | None = None,
        mode: dict | None = None,
        then=None,
        prompt: str | None = None,
        effort: str | None = None,
        **args,
    ) -> Starting:
        """Starts `conversation`, or a new one, for `session` through a new driver of `agent`.

        Returns at once, and the session reads `starting` until the agent runs, since an agent can
        take seconds to start. `then(driver, cid)` runs once it does. `prompt` is what `then` will
        send, logged as waiting until it can. A start that fails logs its reason in the session's
        log. Ends the session's running driver first. `args` go to the driver over the board's own
        options for that agent.
        """
        self.end(session)
        # Logged before the driver opens the log, so its numbering continues after this event.
        log_starting(session, prompt)
        self._heard(session, {})
        options = {**self.options.get(agent, {}), **args}
        driver = DRIVERS[agent](
            session, listener=functools.partial(self._heard, session), **options
        )
        pending = Starting(driver, cwd, model, mode, effort)
        with self._changed:
            self._drivers[session] = pending
        threading.Thread(
            target=self._start,
            args=(session, pending, conversation, then),
            daemon=True,
        ).start()
        return pending

    def _workflow(
        self,
        driver: AgentDriver,
        cwd: Path,
        cid: str | None,
        fresh: bool,
        seen: int | None = None,
    ) -> None:
        """Binds a built-in Converge session to the board's workflow host, and no other session.

        `seen` is the last event logged before a reattach.
        """
        if not self.cfg or driver.agent not in (agents.CODEX, agents.ANTIGRAVITY):
            return
        parsed = sessions.parse_name(driver.session)
        if not parsed or parsed[1] != "converge":
            return
        if fresh and self.cfg.actions.command("converge") not in converge.COMMANDS:
            return

        def worker(listener):
            codex = driver.agent == agents.CODEX
            args = {"home": driver.home, "env": driver.env} if codex else {}
            return self._role(driver.agent, listener=listener, **args)

        converge.Host(driver, cwd, parsed[0], worker, self.cfg).attach(cid, fresh, seen)

    def _role(self, agent: str, **args) -> AgentDriver:
        """Returns a driver of `agent` for one conversation that is no session of the board."""
        options = {**self.options.get(agent, {}), **args}
        child = DRIVERS[agent]("role-" + uuid.uuid4().hex, **options)
        child.transient = True
        return child

    def clear_converge(self, session: str, cwd: Path, force: bool) -> None:
        """Ends the Converge `session` runs and stops the roles its earlier runs left in `cwd`.

        Needed before every fresh Converge, whichever agent or view it starts in. Raises
        `converge.RolesLeft` as `converge.clear_roles` does.
        """
        self.end(session)

        def worker(home):
            if home and not Path(home).is_dir():
                raise AgentError("its account is no longer on this computer")
            # Only Codex roles outlive their board, so only they are recorded.
            return self._role(agents.CODEX, home=home)

        converge.clear_roles(session, cwd, worker, force)

    def _start(self, session, pending: Starting, conversation, then) -> None:
        """Opens the conversation of `pending`, runs `then`, and puts the driver in its place.

        `then` runs first, so a command that waited on the start reaches the agent after it.
        """
        driver = pending.driver
        try:
            picks = (pending.model, pending.mode, pending.effort)
            cid = driver.open(pending.cwd, conversation, *picks)
        except Exception as exc:  # noqa: BLE001 - an uncaught error would leave every waiter blocked
            # Nobody holds this driver, so a connection it made would outlive the launch.
            try:
                with contextlib.suppress(AgentError):
                    driver.detach()
            finally:
                self._fail(session, pending, f"the session could not be started: {exc}")
            return
        # A session ended while it started is stopped by whoever ended it.
        if self.get(session) is pending:
            try:
                self._workflow(driver, pending.cwd, cid, not conversation)
                if then is not None:
                    then(driver, cid)
            except Exception as exc:  # noqa: BLE001 - the session's log is where the user reads why
                # The board cannot account for an agent it did not record or prompt, so it ends it.
                try:
                    with contextlib.suppress(AgentError):
                        driver.stop()
                finally:
                    reason = f"the session started, but could not be set up: {exc}"
                    self._fail(session, pending, reason)
                return
        with self._changed:
            if self._drivers.get(session) is pending:
                self._drivers[session] = driver
        pending.settle()
        self._heard(session, {})

    def _fail(self, session: str, pending: Starting, reason: str) -> None:
        try:
            # Logged while the session is held, so a launch that replaces it waits and logs after.
            settle_exited(session, reason, FAILED_START_WAIT)
        finally:
            with self._changed:
                if self._drivers.get(session) is pending:
                    del self._drivers[session]
            pending.settle(reason)
            self._heard(session, {})

    def stop_workflows(self) -> None:
        """Release board-owned roles before shutdown. Provider sessions can reattach."""
        with self._changed:
            hosts = [host for d in self._drivers.values() if (host := converge.of(d))]
        for host in hosts:
            host.stop(INTERRUPTED)
        for host in hosts:
            if host.thread:
                host.thread.join()

    def end(self, session: str, hand_over: bool = False) -> bool:
        """Stops the conversation `session` runs and lets go of its driver. Whether one ran.

        With `hand_over` it returns once another process can resume the conversation.
        """
        with self._changed:
            driver = self._drivers.pop(session, None)
        if isinstance(driver, Starting):
            try:
                driver = driver.started()
            except AgentError:
                return False
        host = converge.of(driver)
        if host:
            host.stop(STOPPED_BY_USER)
            if host.thread:
                host.thread.join()
        if driver is None or driver.state() == "exited":
            return False
        driver.stop(hand_over)
        return True

    def live(self) -> list[sessions.Session]:
        """Returns the board's sessions whose conversation runs, newest first."""
        with self._changed:
            held = list(self._drivers.items())
            last = dict(self._last)
        found = []
        for name, driver in held:
            parsed = sessions.parse_name(name)
            if parsed and driver.state() != "exited":
                touched = last.get(name, 0.0)
                found.append(
                    sessions.Session(name=name, pr=parsed[0], kind=parsed[1], touched=touched)
                )
        return sorted(found, key=lambda s: s.touched, reverse=True)

    def describe(self, session: str) -> dict:
        """Returns the view `session` shows in, and for a running driver its agent, model,
        effort and mode, as the page reads them. `outdated` marks a Claude host on older code, and
        `commands` names the page's commands a Claude host takes. `hosted` marks a session whose
        Converge the board runs."""
        driver = self.running(session)
        if driver is None:
            return {"view": "terminal"}
        if isinstance(driver, Starting):
            meta = {
                "agent": driver.agent,
                "model": driver.model,
                "effort": driver.effort,
                "mode": driver.mode,
            }
            return {"view": "agent", **meta}
        try:
            meta = load_meta(session)
        except AgentError:
            meta = {}
        found = {
            "view": "agent",
            "agent": meta.get("agent"),
            "model": meta.get("model"),
            "effort": meta.get("effort"),
            "mode": meta.get("mode") or {},
        }
        if isinstance(driver, ClaudeDriver):
            if self.outdated(session):
                found["outdated"] = True
            commands = driver.host_commands()
            if commands is not None:
                found["commands"] = commands
        if converge.of(driver):
            found["hosted"] = True
        return found

    def outdated(self, session: str) -> bool:
        """Whether `session` runs in a Claude host on older code than the board's package."""
        driver = self.running(session)
        return isinstance(driver, ClaudeDriver) and driver.outdated()

    def root(self, session: str) -> int | None:
        """Returns the pid at the root of the processes running `session`, or None.

        Only a Claude session has processes of its own, under its host. Codex sessions share one
        daemon.
        """
        driver = self.running(session)
        return driver.host_pid() if isinstance(driver, ClaudeDriver) else None

    def account(self, session: str) -> tuple[str | None, float | None]:
        """Returns the account folder a Codex session runs on, None for the terminal's own login,
        and when its conversation was opened."""
        driver = self.running(session)
        driver = driver.driver if isinstance(driver, Starting) else driver
        if not isinstance(driver, CodexDriver):
            return None, None
        return driver.home, driver.opened_at

    def launched(self, session: str) -> Path | None:
        """Returns the directory the conversation of `session` runs in, or None."""
        driver = self.get(session)
        if isinstance(driver, Starting):
            return driver.cwd
        try:
            cwd = load_meta(session).get("cwd")
        except AgentError:
            return None
        return Path(cwd) if cwd else None

    def command(self, session: str, command: dict) -> object:
        """Runs a command from the page on the session's driver and returns its answer."""
        if command.get("command") not in PAGE_COMMANDS:
            raise AgentError(f"the board does not take {command.get('command')!r} for a session")
        driver = self.get(session)
        if driver is None or driver.state() == "exited":
            raise AgentError("that session has no agent running")
        if isinstance(driver, Starting):
            driver = driver.started()
        if command["command"] in ("send", "steer"):
            text = command.get("text")
            if not isinstance(text, str) or not text:
                raise AgentError(f"{command['command']} needs text")
            # Only for a message, so a failed lookup never blocks an answer or a stop.
            if driver.state() != "working":
                self.adopt_turn(session)
            # The page picks one from a state that may be old, so a turn can have begun or ended.
            # It has no use for the receipt.
            deliver(driver, text, command.get("skill") or None, self._in_turn(session, driver))
            return None
        host = converge.of(driver)
        if host and (
            command["command"] == "stop_workflow"
            or (command["command"] == "approve" and str(command.get("request")).startswith("flow-"))
        ):
            return host.command(command)
        if command["command"] == "stop_task" and "items" in command:
            if not isinstance(driver, CodexDriver) or "item" in command:
                raise AgentError("This request needs a Codex list of tool calls")
            return driver.stop_tasks(command["items"])
        return dispatch(driver, command)

    def facts(self, now: float) -> dict[str, tuple[str, float]]:
        """Returns `(state, quiet)` per session whose agent runs.

        `quiet` is how long the session logged nothing, and zero while a turn runs, since the
        driver says outright that it works.
        """
        with self._changed:
            held = list(self._drivers.items())
            last = dict(self._last)
        found = {}
        for session, driver in held:
            state = driver.state()
            if state == "exited":
                continue
            host = converge.of(driver)
            if host and host.proc and state in ("idle", "error"):
                state = "waiting_approval" if host.pending else "working"
            quiet = 0.0 if state == "working" else max(0.0, now - last.get(session, now))
            found[session] = (state, quiet)
        return found

    def _in_turn(self, session: str, driver: AgentDriver) -> bool:
        """Whether `driver` runs a turn. It can also wait on a request between turns."""
        state = driver.state()
        # Codex can hold a turn before its start is logged, and `ClaudeDriver` holds no turn.
        return state in BUSY_STATES and (
            state == "working"
            or getattr(driver, "turn", None) is not None
            or self.runs_turn(session)
        )

    def runs_turn(self, session: str) -> bool:
        """Whether the log of `session` holds a turn that has not ended."""
        with self._changed:
            followed = self._follow(session)
            return bool(followed.turn) and not followed.end

    def pause_facts(self, session: str):
        """The last turn and stop targets for running background work."""
        with self._changed:
            f = self._follow(session)
            items = {f.workflow_items[key] for key in f.runs}
            # `stop_commands` ends the commands of Codex, once its turn was interrupted.
            if not isinstance(self._drivers.get(session), CodexDriver):
                items |= f.task_items
            return f.turn, f.end, items

    def stop_task(self, session: str, item: str) -> None:
        """Stops the background task `item` of `session`, also a Converge the board hosts."""
        driver = self.get(session)
        host = converge.of(driver)
        # A session that hosts a Converge can have background commands of its own.
        if host and host.flow and host.flow.item == item:
            host.command({"command": "stop_workflow", "item": item})
        elif driver:
            driver.stop_task(item)

    def turn_error(self, session: str) -> str:
        """Returns why the last turn of `session` failed, or "" when its log does not say."""
        with self._changed:
            return self._follow(session).error

    def adopt_turn(self, session: str) -> None:
        """Logs the start of the running turn of a Codex session when its log lacks it."""
        driver = self.running(session)
        if isinstance(driver, CodexDriver):
            driver.adopt_turn()

    def main_working(self, session: str) -> bool:
        """Whether the main thread of a Codex session works, even while a subagent waits."""
        driver = self.running(session)
        return isinstance(driver, CodexDriver) and driver.main_working()

    def interrupt_children(self, session: str, pending: set) -> bool:
        """Interrupts the running subagents of a Codex session. Returns whether any still runs."""
        driver = self.running(session)
        return isinstance(driver, CodexDriver) and driver.interrupt_children(pending)

    def stop_commands(self, session: str, pending: set) -> bool:
        """Stops the commands a Codex session left running. Returns whether any still runs."""
        driver = self.running(session)
        return isinstance(driver, CodexDriver) and driver.stop_commands(pending)

    def poll_tasks(self) -> None:
        """Asks providers without task notifications for changes, without waiting."""
        with self._changed:
            held = list(self._drivers.values())
        for driver in held:
            if isinstance(driver, CodexDriver) and driver.state() != "exited":
                driver.poll_tasks()

    def runs_background(self, session: str) -> bool:
        """Whether a workflow, subagent or other background task still runs in `session`."""
        with self._changed:
            followed = self._follow(session)
            return bool(followed.runs) or followed.tasks

    def keeps_timer(self, session: str) -> bool:
        """Whether the agent of `session` set a timer since it started, which dies with it."""
        with self._changed:
            return self._follow(session).timer

    def _follow(self, session: str) -> Followed:
        return self._followed.setdefault(session, Followed(log_path(session))).read()

    def asked(self, session: str) -> dict | None:
        """Returns the request `session` has waited on longest, for its card, or None.

        `kind` is the request's kind, `at` when it was made, and `text` a question in full, what
        a command is said to do, or else the request's title. `titled` marks that last case.
        `reason` says why it was asked, and `more` counts a form's further questions.
        """
        with self._changed:
            request = next(iter(self._follow(session).requests.values()), None)
        if request is None:
            return None
        ask = {"kind": request.get("kind"), "at": request["at"]}
        questions = request.get("questions") or []
        if questions:
            ask["text"] = questions[0].get("question") or _clipped(request.get("title"))
            ask["more"] = len(questions) - 1
            return ask
        said = request.get("description")
        ask.update(text=_clipped(said or request.get("title")), titled=not said)
        if ask["titled"] and ask["kind"] == "file_change":
            # The card shows the file's name, which clipping would cut off a long path.
            ask["text"] = request.get("title") or ""
        if request.get("reason"):
            ask["reason"] = _clipped(request["reason"])
        return ask

    def version(self, session: str) -> int:
        with self._changed:
            return self._version.get(session, 0)

    def wait(self, session: str, seen: int, timeout: float) -> int:
        """Waits up to `timeout` seconds for an event of `session` past version `seen`."""
        with self._changed:
            self._changed.wait_for(lambda: self._version.get(session, 0) != seen, timeout)
            return self._version.get(session, 0)

    def _heard(self, session: str, event: dict) -> None:
        with self._changed:
            self._last[session] = event.get("at") or time.time()
            self._version[session] = self._version.get(session, 0) + 1
            self._changed.notify_all()
        for observer in list(self.observers):
            try:
                observer(session, event)
            except Exception as exc:  # noqa: BLE001 - an observer must not break the session's log
                print(f"board: an observer of {session} failed: {exc}", flush=True)
