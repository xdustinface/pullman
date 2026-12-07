"""Detects sessions waiting on a person, and for how long.

Silence is not the signal: Claude prints nothing for minutes while it waits on a build or a
subagent. The screen is. A running turn draws a spinner above its input box and lists background
tasks below its status row, and a selection menu means a run has stopped. The input caret alone
proves nothing, since the box is drawn while a turn runs too.

The clock measures how long a session has been classified as waiting. Opening a session repaints
it, so a clock driven by output would restart whenever somebody looked.
"""

from __future__ import annotations

import re

# How long a session must wait before it is flagged. Longer than the gap between tool calls.
IDLE_SECONDS = 60.0
# Claude's permission-mode row, the last row of its status block.
STATUS_ROW = "⏵⏵"
# What a running turn lists below that row: the main task, and one per subagent.
TASK_MARKERS = ("⏺", "◯")
# The input box's caret, and the spinner a running turn draws above the box: a glyph, a verb
# ending in an ellipsis, then the elapsed time in brackets. A finished turn's summary has no
# ellipsis. A finished message starts with `⏺`, and Claude cuts a long one short with "… (".
CARET = "❯"
SPINNER = re.compile(r"^[^\s⏺] \S.*…\s*\(")
# A menu awaiting a choice. Both are required, so merely printing the words does not count.
SELECT_MARKERS = ("Enter to select", "Esc to cancel")
# Codex at rest: its shortcut hint under the input row, which it draws only for an empty input.
# A running turn's status row sits just above the input row and offers to interrupt it.
CODEX_CARET = "›"
CODEX_HINT = "? for shortcuts"
CODEX_WORKING = "esc to interrupt"
# How many rows above Codex's input row are read for that status row.
CODEX_STATUS_ROWS = 3


def waiting_for_a_human(screen: str) -> bool:
    """Whether this screen has stopped and wants an answer.

    Task markers count only below the status row, since earlier output on the pane contains them.
    """
    if not screen:
        return False
    if all(marker in screen for marker in SELECT_MARKERS):
        return True
    rows = [row for row in screen.splitlines() if row.strip()]
    status = max((i for i, row in enumerate(rows) if STATUS_ROW in row), default=None)
    if status is None:
        # No status row: Codex, a shell, a pager or a program starting up, not Claude at rest.
        return _codex_waiting(rows)
    if any(row.strip().startswith(TASK_MARKERS) for row in rows[status + 1 :]):
        return False
    return not _spinning(rows[:status])


def _spinning(rows: list[str]) -> bool:
    """Whether the first unindented row above the input box is a running turn's spinner.

    Only that row is read, since a transcript also prints ellipses. Indented rows, such as a
    right-edge notice or a tool's progress line, are skipped.
    """
    caret = max((i for i, row in enumerate(rows) if row.strip().startswith(CARET)), default=None)
    if caret is None:
        return False
    # Above the caret is the box's top rule, then whatever the box sits under.
    above = next((row for row in reversed(rows[: max(caret - 1, 0)]) if not row[:1].isspace()), "")
    return bool(SPINNER.match(above))


def _codex_waiting(rows: list[str]) -> bool:
    """Whether these rows show Codex at rest: its hint below the input row, and no running turn."""
    carets = [i for i, row in enumerate(rows) if row.strip().startswith(CODEX_CARET)]
    caret = carets[-1] if carets else None
    if caret is None or not any(CODEX_HINT in row for row in rows[caret + 1 :]):
        return False
    above = rows[max(caret - CODEX_STATUS_ROWS, 0) : caret]
    return not any(CODEX_WORKING in row for row in above)


def ready_for_a_prompt(screen: str) -> tuple[bool, str]:
    """Returns whether a prompt typed now would be read as a new instruction, and why not.

    Stricter than `waiting_for_a_human`: typing at a selection menu answers the menu instead of
    queueing the prompt. The two refusals are named apart, since waiting behind work is fine to
    override and answering a menu is not.
    """
    if not waiting_for_a_human(screen):
        return False, "it is working"
    if all(marker in screen for marker in SELECT_MARKERS):
        return False, "it is waiting on a choice, and a prompt would answer it"
    return True, ""


class Watch:
    """Per-session waiting state, held across polls."""

    def __init__(self, idle_seconds: float = IDLE_SECONDS) -> None:
        self.idle_seconds = idle_seconds
        # name -> when it started waiting, for the ones that are.
        self._since: dict[str, float] = {}
        # Every session observed since the board started.
        self._known: set[str] = set()

    def observe(self, name: str, screen: str, now: float, quiet: float | None = None) -> None:
        """Record what this session's screen says it is doing at `now`.

        `quiet` is how long the session has printed nothing. It only dates the first
        observation, so a session that already sat at its prompt before the board started
        has waited since its last output, not since the restart.
        """
        first = name not in self._known
        self._known.add(name)
        if not waiting_for_a_human(screen):
            self._since.pop(name, None)
            return
        # Keep the existing start time: it is the clock.
        self._since.setdefault(name, now - quiet if first and quiet else now)

    def rearm(self, name: str, now: float) -> None:  # noqa: ARG002 - uniform signature
        """Restarts this session's clock, because something was sent to it.

        Clears the waiting state before a poll sees the session react. `now` is unused but kept so
        the signature matches the other methods.
        """
        self._since.pop(name, None)

    def forget(self, live: set[str]) -> None:
        """Drops sessions that are gone, so the map cannot grow without bound."""
        for name in [n for n in self._since if n not in live]:
            del self._since[name]
        self._known &= live

    def waiting_since(self, name: str, now: float) -> float | None:
        """Returns when this session started waiting, once it has waited `idle_seconds`, else None.

        The start time rather than the duration, so the page renders a live age that does not go
        stale between polls.
        """
        started = self._since.get(name)
        if started is None or (now - started) < self.idle_seconds:
            return None
        return started
