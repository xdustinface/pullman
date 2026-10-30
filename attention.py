"""Which sessions are waiting on a person, and have been for long enough to say.

A card that looks the same whether its session is mid-build or has been sitting
at its prompt for ten minutes makes the reader open every one of them to find
out. This answers the one question that matters across a whole deck: is anything
waiting on me.

**Silence is not the signal, and must not be used as one.** A Claude prints
nothing at all while it waits on a build or a subagent, and those waits run to
minutes — the old eviction quiet-floor sat at 900 seconds for exactly that
reason, after a 45-second floor called 13 of 20 sessions idle with most of them
plainly mid-task. A silence-driven marker fires on working sessions, and a
marker that fires on working sessions means nothing.

**The screen is the signal.** While a turn is running, Claude draws a spinner
row straight above its input box, `· Ionizing… (8m 31s · ↓ 15.4k tokens)`, and
lists background work underneath its status row: `⏺` for the main task and `◯`
per subagent or workflow. When the turn ends the spinner goes, so the box and
the rows under it are the last thing on the pane. The task list alone is not
enough: a turn thinking or running a command in the foreground lists nothing
under the status row, and read as waiting. A selection menu is the other
waiting state and the most urgent one, since a run has stopped dead until
somebody picks.

*Not* the input caret, which is what this was first built on and is wrong: the
box is drawn while a turn runs too, so messages can be queued into it. Checked
against 29 live sessions, the caret classified every one of them as waiting,
working ones included.

**The clock is how long the session has been classified as waiting**, which is
what makes opening one leave it alone. Attaching repaints the pane, and a
repaint is output, so any clock driven by activity stamps or by the screen's
bytes restarts the moment somebody looks — the one thing that must not happen
here. Looking at a session does not change what it is doing, so the
classification is unmoved and the clock runs on. Anything that genuinely changes
what it is doing — the session starting work again, a prompt being fired into it
— flips it back to working and re-arms, which states the rule once instead of as
a list of exceptions.
"""

from __future__ import annotations

import re

# How long a session must sit waiting before it is worth flagging. Long enough
# that the gap between two tool calls never trips it, short enough to be the
# answer to "is anything waiting on me" rather than a summary of the last hour.
IDLE_SECONDS = 60.0
# The row Claude draws its permission mode on, which is the last row of the
# status block and therefore the boundary the task list appears below.
STATUS_ROW = "⏵⏵"
# What a running turn puts under that row: the main task, and one per subagent.
# Both are named, since either one alone means a turn is running.
TASK_MARKERS = ("⏺", "◯")
# The input box's caret, and the spinner a running turn draws above the box at
# the left edge: a glyph, its verb trailing off, then the elapsed time in
# brackets. A finished turn's summary (`✻ Worked for 3m 2s`) has no ellipsis.
CARET = "❯"
SPINNER = re.compile(r"^\S \S.*…\s*\(")
# A menu awaiting a choice. Both halves are required, so a session that merely
# prints the words is not mistaken for one showing the menu.
SELECT_MARKERS = ("Enter to select", "Esc to cancel")


def waiting_for_a_human(screen: str) -> bool:
    """Whether this screen has stopped and wants an answer.

    The task list is looked for *below* the status row rather than anywhere on
    the pane. Those glyphs appear in ordinary output too — a transcript of a
    previous turn is full of them — and finding one there would call every
    session working for as long as its last turn stayed on screen.
    """
    if not screen:
        return False
    if all(marker in screen for marker in SELECT_MARKERS):
        return True
    rows = [row for row in screen.splitlines() if row.strip()]
    status = max((i for i, row in enumerate(rows) if STATUS_ROW in row), default=None)
    if status is None:
        # No status row means the pane is not showing a Claude at rest at all —
        # a shell, a pager, something starting up. Not something to claim is
        # waiting on anybody.
        return False
    if any(row.strip().startswith(TASK_MARKERS) for row in rows[status + 1 :]):
        return False
    return not _spinning(rows[:status])


def _spinning(rows: list[str]) -> bool:
    """Whether the first row above the input box is a running turn's spinner.

    Only that one row is read, since a transcript also prints ellipses and
    brackets. Indented rows are passed over on the way up: a notice drawn at the
    right edge can sit between the spinner and the box, and a tool's own
    progress line (`⎿  Running… (4s)`) is indented too.
    """
    caret = max((i for i, row in enumerate(rows) if row.strip().startswith(CARET)), default=None)
    if caret is None:
        return False
    # Above the caret is the box's top rule, then whatever the box sits under.
    above = next((row for row in reversed(rows[: max(caret - 1, 0)]) if not row[:1].isspace()), "")
    return bool(SPINNER.match(above))


def ready_for_a_prompt(screen: str) -> tuple[bool, str]:
    """Whether a prompt typed now would be read as a new instruction.

    Deliberately stricter than `waiting_for_a_human`, and the difference is the
    whole point. That one answers "does this want a human", and a menu awaiting
    a choice is the loudest possible yes — but typing a prompt at a menu does
    not queue the prompt, it *answers the menu*. A backlog prompt fired at a
    plan approval picks whichever option its first character lands on, so the
    plan is accepted or rejected by text that was never about it, and the
    prompt is spent.

    So the two refusals are separated and both are named, because the operator
    overriding this needs to know which one they are overriding: waiting behind
    work is a fair thing to queue behind, and answering a question with the
    wrong answer is not.
    """
    if not waiting_for_a_human(screen):
        return False, "it is working"
    if all(marker in screen for marker in SELECT_MARKERS):
        return False, "it is waiting on a choice, and a prompt would answer it"
    return True, ""


class Watch:
    """Per-session waiting state, held across polls.

    Owned by the server rather than kept in a module global, so a test drives it
    with a clock it chooses rather than the wall clock.
    """

    def __init__(self, idle_seconds: float = IDLE_SECONDS) -> None:
        self.idle_seconds = idle_seconds
        # name -> when it started waiting, for the ones that are.
        self._since: dict[str, float] = {}

    def observe(self, name: str, screen: str, now: float) -> None:
        """Record what this session's screen says it is doing at `now`."""
        if not waiting_for_a_human(screen):
            self._since.pop(name, None)
            return
        # Already waiting: keep the moment it started, which is the clock. Only
        # a session that was working sets a new one.
        self._since.setdefault(name, now)

    def rearm(self, name: str, now: float) -> None:  # noqa: ARG002 - see below
        """Start this session's clock again, because something was sent to it.

        The next poll would catch this anyway, once the session has drawn what it
        was given. This is for the gap before that: a card still saying "waiting
        on you" a poll or two after the prompt was fired is the card disagreeing
        with the session, which is the fault the marker exists to fix rather than
        one to introduce.

        `now` is taken and unused so the caller reads the same as every other
        method here, and so a later change of mind about what re-arming means
        does not change the call sites.
        """
        self._since.pop(name, None)

    def forget(self, live: set[str]) -> None:
        """Drop sessions that are gone, so the map cannot grow without bound."""
        for name in [n for n in self._since if n not in live]:
            del self._since[name]

    def waiting_since(self, name: str, now: float) -> float | None:
        """When this session started waiting, once it has waited long enough.

        None covers both "working" and "waiting, but not for long enough yet",
        because neither is something to put on a card. The moment it started is
        returned rather than the duration, so the page renders a live age from
        it without the payload carrying a number that goes stale between polls.
        """
        started = self._since.get(name)
        if started is None or (now - started) < self.idle_seconds:
            return None
        return started
