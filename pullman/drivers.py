"""The board's driver sessions: reattached on start, commanded by the page and read for the cards.

A driver session is one the board runs through `AgentDriver` instead of a terminal. Its events are
logged per session (`agent_driver.EventLog`), so the page follows a session by reading that log,
and this registry only wakes the readers when a driver reports something new.
"""

from __future__ import annotations

import functools
import threading
import time

from . import agents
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
