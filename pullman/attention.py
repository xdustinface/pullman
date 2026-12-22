"""Detects sessions waiting on a person, and for how long.

Silence is not the signal: an agent prints nothing for minutes while it waits on a build or a
subagent. The screen is, and it is read the way the session's own agent draws it. A running
Claude turn draws a spinner above its input box and lists background tasks below its status row,
and a selection menu means a run has stopped. The input caret alone proves nothing, since the box
is drawn while a turn runs too.

The clock measures how long a session has been classified as waiting. Opening a session repaints
it, so a clock driven by output would restart whenever somebody looked.
"""

from __future__ import annotations

import re

from . import agents, sessions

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
# Claude puts the key hints together in a footer. The same words can
# appear in earlier output or in a draft. Key capitalisation varies between versions.
CLAUDE_MENU_FOOTER = re.compile(
    r"enter to (?:select|confirm) · (?:[^·]+ · )*esc to cancel", re.IGNORECASE
)
# Numbered option, with the caret on the selected one.
CLAUDE_OPTION = re.compile(rf"(?:{CARET} *)?\d+\. ")
# Codex at rest: a hint under the input row that it draws only for an empty input. The shortcut
# hint on the alternate screen, the agents hint at the end of the status line without it.
# It draws them while a turn runs too, so its status row above the input row is read as well:
# the elapsed time and the key that interrupts the turn. The status line under the input row
# also shows a spinner while a turn runs, even when a streaming reply hides that status row.
CODEX_HINTS = ("? for shortcuts", "← for agents")
CODEX_WORKING = re.compile(r"\((?:\d+h )?(?:\d+m )?\d+s • .+ to interrupt\)")
CODEX_SPINNER = re.compile(r"· [⠋⠙⠹⠸⠼⠴⠦⠧⠇⠏](?: ·|\s*$)")
# How many rows above Codex's input row are read for that status row. Queued prompts are
# listed between the two.
CODEX_STATUS_ROWS = 12
# Codex replaces its input row with a view while it waits on an answer, and the view's caret
# marks the chosen option. The view's last row is a footer naming it: an approval or a popup, a
# question or a tool's form, a picker, and the folder-trust screen. Only the start of that row is
# read. Without the alternate screen the last row can be the status line, which starts with the
# model name and carries the thread title, the user's own text.
CODEX_MENU_FOOTERS = (
    "Press enter to confirm or",
    "tab to add notes | enter to submit",
    "enter to submit",
    "enter select",
    "enter continue",
)

# What a screen shows: a prompt at rest, or a choice awaiting an answer. Anything else is work.
AT_REST = "at rest"
CHOOSING = "choosing"
# The driver states that wait on a person, as a screen at rest or at a choice does.
DRIVER_WAITING = ("idle", "waiting_approval", "waiting_input", "error")
# The driver states that wait on a choice, as a screen showing a menu does.
DRIVER_CHOOSING = ("waiting_approval", "waiting_input")


def waiting_for_a_human(screen: str, agent: str = agents.CLAUDE) -> bool:
    """Whether this screen, drawn by `agent`, has stopped and wants an answer."""
    return _reading(screen, agent) is not None


def choosing(screen: str, agent: str = agents.CLAUDE, *, skip_limit: bool = False) -> bool:
    """Whether a choice is pending, optionally skipping menus after a usage limit.

    Codex skips all menus after a limit. Claude can open unrelated pickers while
    the limit is still the last event in its transcript.
    """
    if not skip_limit:
        return _reading(screen, agent) == CHOOSING
    if agent != agents.CLAUDE:
        return False
    rows = [row for row in screen.splitlines() if row.strip()]
    footer = _claude_menu_footer(rows)
    if footer is None:
        return False
    rows = [row.strip() for row in rows]
    # A transcript can still end in a limit error after another picker opens.
    # Options can wrap. Stop at this menu's first option or a previous footer.
    for i in reversed(range(footer)):
        if _footer_start(rows, i) is not None:
            break
        option = rows[i].removeprefix(CARET).lstrip().lower()
        if option.startswith("1. "):
            # A narrow pane can hide the heading. Require the full reset phrase then.
            if option.startswith("1. stop and wait for limit to reset"):
                return False
            return not (
                i > 0
                and rows[i - 1].lower() == "what do you want to do?"
                and option.startswith("1. stop and wait ")
                and "limit" in option
            )
    return True


def at_limit_menu(screen: str) -> bool:
    """Whether this Claude screen shows the menu of a reached usage limit."""
    return choosing(screen) and not choosing(screen, skip_limit=True)


def _reading(screen: str, agent: str) -> str | None:
    """Returns `AT_REST` or `CHOOSING` for a session waiting on a person, None otherwise."""
    if not screen:
        return None
    rows = [row for row in screen.splitlines() if row.strip()]
    if agent == agents.CODEX:
        return _codex_reading(rows)
    return _claude_reading(rows)


def _footer_start(rows: list[str], end: int) -> int | None:
    """A narrow pane can split the footer across two rows under the options."""
    last = rows[end].strip()
    if CLAUDE_MENU_FOOTER.fullmatch(last):
        return end
    if (
        end >= 2
        and CLAUDE_OPTION.match(rows[end - 2].strip())
        and CLAUDE_MENU_FOOTER.fullmatch(rows[end - 1].strip() + " " + last)
    ):
        return end - 1
    return None


def _claude_menu_footer(rows: list[str]) -> int | None:
    """Find a footer at the bottom or just above Claude's status and empty input box."""
    if not rows:
        return None
    bottom = _footer_start(rows, len(rows) - 1)
    if bottom is not None:
        return bottom

    # A scrolled box always holds a draft, and the draft can quote a menu.
    if sessions.scrolled_border(rows) is not None:
        return None
    # Status lines below the box are user-configurable. Anchor to the last input
    # box instead, and never look above a draft or a wrapped input.
    caret = sessions.caret_row(rows, CARET)
    if caret is not None and caret > 1 and not rows[caret - 1].strip().strip("─"):
        if (
            rows[caret].strip() != CARET
            or caret + 1 >= len(rows)
            or rows[caret + 1].strip().strip("─")
        ):
            return None
        ends = (caret - 2,)
    elif rows[-1].lstrip().startswith(STATUS_ROW):
        # The permission row can be preceded by a custom status line.
        ends = (len(rows) - 2, len(rows) - 3)
    else:
        return None
    for end in ends:
        if end >= 1:
            start = _footer_start(rows, end)
            if start and CLAUDE_OPTION.match(rows[start - 1].strip()):
                return start
    return None


def _claude_reading(rows: list[str]) -> str | None:
    """Task markers count only below the status row, since earlier output on the pane has them."""
    if _claude_menu_footer(rows) is not None:
        return CHOOSING
    status = max((i for i, row in enumerate(rows) if STATUS_ROW in row), default=None)
    if status is None:
        # No status row: a shell, a pager or a program starting up, not Claude at rest.
        return None
    if any(row.strip().startswith(TASK_MARKERS) for row in rows[status + 1 :]):
        return None
    return None if _spinning(rows[:status]) else AT_REST


def _spinning(rows: list[str]) -> bool:
    """Whether the first unindented row above the input box is a running turn's spinner.

    Only that row is read, since a transcript also prints ellipses. Indented rows, such as a
    right-edge notice or a tool's progress line, are skipped.
    """
    top = sessions.scrolled_border(rows)
    if top is None:
        caret = sessions.caret_row(rows, CARET)
        if caret is None:
            return False
        # The box's top rule is the row above its caret.
        top = max(caret - 1, 0)
    above = next((row for row in reversed(rows[:top]) if not row[:1].isspace()), "")
    return bool(SPINNER.match(above))


def _codex_reading(rows: list[str]) -> str | None:
    """Reads Codex's last caret row: an option in a view, or its input row.

    Only rows below that caret name a view, since the transcript above echoes every prompt
    behind the same caret.
    """
    caret = max(
        (i for i, row in enumerate(rows) if row.strip().startswith(sessions.CODEX_PROMPT_CARET)),
        default=None,
    )
    if caret is None:
        return None
    below = rows[caret + 1 :]
    if below and below[-1].lstrip().startswith(CODEX_MENU_FOOTERS):
        return CHOOSING
    if not any(hint in row for row in below for hint in CODEX_HINTS):
        return None
    if any(CODEX_SPINNER.search(row) for row in below):
        return None
    above = rows[max(caret - CODEX_STATUS_ROWS, 0) : caret]
    return None if any(CODEX_WORKING.search(row) for row in above) else AT_REST


def ready_for_a_prompt(screen: str, agent: str = agents.CLAUDE) -> tuple[bool, str]:
    """Returns whether a prompt typed now would be read as a new instruction, and why not.

    Stricter than `waiting_for_a_human`: typing at a selection menu answers the menu instead of
    queueing the prompt. The two refusals are named apart, since waiting behind work is fine to
    override and answering a menu is not.
    """
    reading = _reading(screen, agent)
    if reading is None:
        return False, "it is working"
    if reading == CHOOSING:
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
        # The waiting sessions whose wait is a choice: a menu, an approval or a question.
        self._choosing: set[str] = set()

    def observe(
        self,
        name: str,
        screen: str,
        now: float,
        quiet: float | None = None,
        agent: str = agents.CLAUDE,
    ) -> None:
        """Record what this session's screen, drawn by `agent`, says it is doing at `now`.

        `quiet` is how long the session has printed nothing. It only dates the first
        observation, so a session that already sat at its prompt before the board started
        has waited since its last output, not since the restart.
        """
        reading = _reading(screen, agent)
        self.observe_waiting(name, reading is not None, now, quiet, reading == CHOOSING)

    def observe_state(self, name: str, state: str, now: float, quiet: float | None = None) -> None:
        """Record what a driver session's `state` says it is doing at `now`, as `observe` does."""
        self.observe_waiting(name, state in DRIVER_WAITING, now, quiet, state in DRIVER_CHOOSING)

    def observe_waiting(
        self,
        name: str,
        waiting: bool,
        now: float,
        quiet: float | None = None,
        choosing: bool = False,
    ) -> None:
        first = name not in self._known
        self._known.add(name)
        if waiting and choosing:
            self._choosing.add(name)
        else:
            self._choosing.discard(name)
        if not waiting:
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
        self._choosing.discard(name)

    def forget(self, live: set[str]) -> None:
        """Drops sessions that are gone, so the map cannot grow without bound."""
        for name in [n for n in self._since if n not in live]:
            del self._since[name]
        self._known &= live
        self._choosing &= live

    def waiting_since(self, name: str, now: float) -> float | None:
        """Returns when this session started waiting, once it has waited `idle_seconds`, else None.

        The start time rather than the duration, so the page renders a live age that does not go
        stale between polls.
        """
        started = self._since.get(name)
        if started is None or (now - started) < self.idle_seconds:
            return None
        return started

    def choosing(self, name: str, now: float) -> bool:
        """Whether this session has waited `idle_seconds` on a choice rather than at its prompt."""
        return name in self._choosing and self.waiting_since(name, now) is not None
