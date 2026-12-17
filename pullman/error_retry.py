"""Tells a session an API error stopped to carry on, and says which ones need a person.

Claude Code retries a failed request for a few minutes, then files the error as its reply and
waits at its prompt. Nothing wakes it again, so a network outage leaves every session it hit
stopped, with no question for anyone to answer. A usage limit is the account move's to handle.
"""

from __future__ import annotations

import re
import threading
from collections.abc import Callable
from dataclasses import dataclass, field

from . import account_moves, agents, attention, sessions
from .account_mover import CARRY_ON, driver_of, prompt_to_carry_on
from .actions.accounts import running_agent
from .actions.common import ActionError
from .agent_driver import AgentError

# How long after each error the next prompt to carry on is sent. Claude has already retried
# for minutes, so an error still there is an outage, and the waits grow to outlast one.
RETRY_AFTER = (60.0, 300.0, 900.0, 1800.0, 3600.0)
# An error older than this when first seen is not retried. Its session sat unnoticed, and the
# work it stopped may have been dropped since.
RETRY_WITHIN = 86400.0
# Sessions their own supervisor wakes, which a prompt from here would type over.
SUPERVISED = (sessions.COORD_KIND, sessions.TRUNK_RED_KIND)

# Errors no retry clears: the login, the account or the conversation itself is the problem.
NEEDS_A_PERSON = re.compile(
    r"authenticat|bearer token|/login|not logged in|login expired|payment|billing|subscription"
    r"|organization has disabled|another account|credit balance|prompt is too long",
    re.IGNORECASE,
)


def prompt(text: str) -> str:
    return f"Your last turn stopped on an error: {text.strip().rstrip('.')}. {CARRY_ON}"


@dataclass
class Stop:
    """An API error a session stopped on, and the prompts sent to carry on since the first."""

    at: float
    text: str
    tries: int = 0
    # When the last prompt was sent.
    sent_at: float = 0.0
    # When the board first held back a due prompt, since the session could not take one.
    held_since: float = 0.0
    retry: bool = True

    def needs_a_person(self, now: float) -> bool:
        """Whether no retry clears it, the retries ran out, or the session could not be prompted.

        The last prompt counts as failed once a later error ends its turn, or once the session
        sits on the old error the longest wait after it, which means the prompt never landed.
        A session held back from its due prompt for the longest wait is handed over too.
        """
        if not self.retry or NEEDS_A_PERSON.search(self.text):
            return True
        if self.held_since and now - self.held_since >= RETRY_AFTER[-1]:
            return True
        if self.tries < len(RETRY_AFTER):
            return False
        return self.at > self.sent_at or now - self.sent_at >= RETRY_AFTER[-1]

    def retry_at(self) -> float | None:
        """When the next prompt is due, or None when no more will be sent.

        Timed from the later of the error and the last prompt, so a prompt that never landed
        is sent again too.
        """
        if not self.retry or NEEDS_A_PERSON.search(self.text) or self.tries >= len(RETRY_AFTER):
            return None
        return max(self.at, self.sent_at) + RETRY_AFTER[self.tries]


@dataclass
class Watch:
    """The sessions an API error stopped, by name."""

    stops: dict[str, Stop] = field(default_factory=dict)
    # The sessions whose conversation ends on their error right now. The others are working on
    # a prompt, and keep their count of tries until a turn ends without an error.
    current: set[str] = field(default_factory=set)

    def observe(
        self,
        errors: dict[str, account_moves.TurnError],
        at_rest: set[str],
        live: set[str],
        now: float,
    ) -> None:
        """Records each session's error. A session at rest without one finished a turn since,
        which ends its run of retries."""
        for name in list(self.stops):
            if name not in live or (name in at_rest and name not in errors):
                del self.stops[name]
        for name, error in errors.items():
            if name not in live:
                continue
            stop = self.stops.get(name)
            if stop is None:
                self.stops[name] = Stop(error.at, error.text, retry=now - error.at < RETRY_WITHIN)
            elif error.at != stop.at:
                # The tries and the last prompt carry over. The rest described the earlier error.
                stop.at, stop.text = error.at, error.text
                stop.held_since = 0.0
                stop.retry = now - error.at < RETRY_WITHIN
        self.current = set(errors) & set(self.stops)

    def retrying(self, now: float) -> set[str]:
        """The stopped sessions the board is still getting going, which wait on nobody."""
        return {n for n in self.current if not self.stops[n].needs_a_person(now)}

    def report(self, name: str, now: float) -> dict | None:
        """What the page and the coordinator are told about this session's error."""
        if name not in self.current:
            return None
        stop = self.stops[name]
        needs_you = stop.needs_a_person(now)
        return {
            "text": stop.text,
            "at": stop.at,
            "tries": stop.tries,
            "retry_at": None if needs_you else stop.retry_at(),
            "needs_you": needs_you,
        }


def advance(
    server, engine, live_sessions: list, facts: dict, waiting: dict, now: float
) -> set[str]:
    """Prompts each stopped session whose retry is due, and returns the ones still retried.

    Only a session at rest is prompted. A menu would take the prompt as its answer, and text
    typed into the input box would be sent with it.
    """
    watch: Watch = server.error_retry
    at_rest = {name for name, since in waiting.items() if since is not None}
    live = {s.name for s in live_sessions if s.kind not in SUPERVISED}
    watch.observe(server.account_watch.errors, at_rest, live, now)
    by_name = {s.name: s for s in live_sessions}
    for name in watch.current:
        stop = watch.stops[name]
        due = stop.retry_at()
        if due is None or now < due:
            continue
        driver = driver_of(server, name, facts)
        if not _takes_a_prompt(name, by_name[name], driver, facts, at_rest):
            stop.held_since = stop.held_since or now
            continue
        stop.tries += 1
        stop.sent_at = now
        stop.held_since = 0.0
        if account_moves.claim(name):
            text = prompt(stop.text)
            send_claimed(server, engine, name, driver is not None, text, "the prompt to carry on")
    return watch.retrying(now)


def _takes_a_prompt(name: str, sess, driver, facts: dict, at_rest: set[str]) -> bool:
    """Whether the session can take a prompt now: at rest, not moving, and its box empty."""
    if name not in at_rest or account_moves.is_moving(name):
        return False
    if driver is not None:
        return driver.state() == "idle"
    screen = facts[name][2]
    agent = running_agent(sess) or agents.CLAUDE
    ready, _ = attention.ready_for_a_prompt(screen, agent)
    return ready and not account_moves.typed_but_not_sent(screen, agent)


def send_claimed(
    server,
    engine,
    name: str,
    driven: bool,
    text: str,
    label: str,
    on_failure: Callable[[], None] | None = None,
) -> None:
    """Sends a prompt in the background, since a terminal waits to see it land.

    The caller has claimed the session with `account_moves.claim`. The claim is released once
    the prompt landed or failed. `label` names the prompt in the board's log. `on_failure`
    runs before the release when the prompt did not land.
    """

    def run() -> None:
        landed = False
        try:
            try:
                landed = prompt_to_carry_on(server, engine, name, driven, text)
                if not landed:
                    print(f"board: {label} did not reach {name}", flush=True)
            except (ActionError, AgentError, sessions.SessionError, OSError) as exc:
                print(f"board: {label} could not be sent to {name}: {exc}", flush=True)
            if not landed and on_failure is not None:
                on_failure()
        finally:
            account_moves.release(name)

    threading.Thread(target=run, name="board-prompt", daemon=True).start()
