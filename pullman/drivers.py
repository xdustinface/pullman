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
from pathlib import Path

from . import agents, sessions
from .agent_driver import (
    PAGE_COMMANDS,
    AgentDriver,
    AgentError,
    agents_dir,
    dispatch,
    last_state,
    load_meta,
    log_path,
    read_events,
    settle_exited,
)
from .claude_driver import ClaudeDriver
from .codex_driver import CodexDriver

# How each agent's session is joined again after a board restart. A Claude host that is gone is
# not started again, and a Codex thread is resumed through the shared daemon.
REJOIN = {agents.CLAUDE: ClaudeDriver.rejoin, agents.CODEX: CodexDriver.reattach}
DRIVERS = {agents.CLAUDE: ClaudeDriver, agents.CODEX: CodexDriver}


class Drivers:
    """The driver sessions the board holds, by session name."""

    def __init__(self, options: dict[str, dict] | None = None):
        # Extra arguments for each agent's driver, such as the command that runs the agent.
        self.options = options or {}
        self._changed = threading.Condition()
        self._drivers: dict[str, AgentDriver] = {}
        # When each session last logged an event, and how many events woke its readers.
        self._last: dict[str, float] = {}
        self._version: dict[str, int] = {}

    def reattach_all(self) -> None:
        """Joins every session the state directory holds that did not end."""
        for path in sorted(agents_dir().glob("*.json")):
            try:
                self.reattach(path.stem)
            except Exception as exc:  # noqa: BLE001 - one broken session must not keep the rest
                print(f"board: could not reattach {path.stem}: {exc}", flush=True)

    def reattach(self, session: str) -> AgentDriver | None:
        """Joins `session` again, or logs it `exited` when its conversation is gone.

        Returns None for a session that ended or never opened.
        """
        events = read_events(log_path(session))
        agent = load_meta(session).get("agent")
        rejoin = REJOIN.get(agent)
        if rejoin is None or last_state(events) in (None, "exited"):
            return None
        # Listening from the start, so a reader hears what the rejoin itself logs.
        heard = functools.partial(self._heard, session)
        try:
            driver = rejoin(session, listener=heard, **self.options.get(agent, {}))
        except AgentError:
            settle_exited(session)
            raise
        if driver.state() == "exited":
            return None
        self.add(session, driver, events[-1]["at"] if events else None)
        return driver

    def add(self, session: str, driver: AgentDriver, last: float | None = None) -> None:
        """Holds `driver` as the board's handle on `session`, which last logged at `last`."""
        driver.listener = functools.partial(self._heard, session)
        with self._changed:
            self._drivers[session] = driver
            self._last[session] = last or time.time()

    def get(self, session: str) -> AgentDriver | None:
        with self._changed:
            return self._drivers.get(session)

    def running(self, session: str) -> AgentDriver | None:
        """Returns the driver of `session` while its conversation's process runs, else None."""
        driver = self.get(session)
        return driver if driver is not None and driver.state() != "exited" else None

    def launch(
        self,
        session: str,
        agent: str,
        cwd: Path,
        conversation: str | None = None,
        model: str | None = None,
        mode: dict | None = None,
        **args,
    ) -> tuple[AgentDriver, str]:
        """Opens `conversation`, or a new one, for `session` through a new driver of `agent`.

        Ends the session's running driver first. `args` go to the driver over the board's own
        options for that agent. Returns the driver and the conversation's id.
        """
        self.end(session)
        options = {**self.options.get(agent, {}), **args}
        driver = DRIVERS[agent](
            session, listener=functools.partial(self._heard, session), **options
        )
        try:
            cid = driver.open(cwd, conversation, model, mode)
        except AgentError:
            # Nobody holds this driver, so a connection it made would outlive the launch.
            with contextlib.suppress(AgentError):
                driver.detach()
            raise
        self.add(session, driver)
        return driver, cid

    def end(self, session: str) -> bool:
        """Stops the conversation `session` runs and lets go of its driver. Whether one ran."""
        with self._changed:
            driver = self._drivers.pop(session, None)
        if driver is None or driver.state() == "exited":
            return False
        driver.stop()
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
        """Returns the view `session` shows in, and for a running driver its agent, model and
        mode, as the page reads them."""
        if self.running(session) is None:
            return {"view": "terminal"}
        try:
            meta = load_meta(session)
        except AgentError:
            meta = {}
        return {
            "view": "agent",
            "agent": meta.get("agent"),
            "model": meta.get("model"),
            "mode": meta.get("mode") or {},
        }

    def root(self, session: str) -> int | None:
        """Returns the pid at the root of the processes running `session`, or None.

        Only a Claude session has processes of its own, under its host. Codex sessions share one
        daemon.
        """
        driver = self.running(session)
        return driver.host_pid() if isinstance(driver, ClaudeDriver) else None

    def launched(self, session: str) -> Path | None:
        """Returns the directory the conversation of `session` runs in, or None."""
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
            quiet = 0.0 if state == "working" else max(0.0, now - last.get(session, now))
            found[session] = (state, quiet)
        return found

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
