"""Per-pull-request Claude sessions: their names, and what reading one needs.

A pull request gets a session that outlives the page looking at it. Reopening
the PR attaches the same one, with its history intact, which is the whole point:
a review and the fix that follows it have to happen in one conversation, because
`/fix` acts on what `/check` found earlier in that session. Two browser tabs, a
board restart, or a closed laptop lid must not change that.

zmx holds the sessions (`backends.ZmxBackend`). This module owns what is true
whatever holds them: how a session is named, and what a drawn prompt looks like.
"""

from __future__ import annotations

import re
from dataclasses import dataclass

PREFIX = "patchly-pr-"
WORK_PREFIX = "patchly-work-"
WORK_ID_RE = re.compile(r"^[a-z0-9]{4,32}$")
# The one kind that is a prefix rather than a suffix, and therefore the one that
# cannot also be a PR sub-kind. Named so both halves of the naming agree on it.
WORK_KIND = "work"
# The board's sessions that belong to no card at all: the lead that fixes a red
# `dev`, the one kept open for asking anything, and the coordinator that steers
# every pull request towards merge. Each has one fixed name
# outside both namespaces, so no pull request's teardown, no closed-PR reap and
# no forgotten-card reap can ever match it.
DEV_RED_KIND = "devred"
DEV_RED_ID = "dev-red-lead"
DEV_RED_NAME = "patchly-dev-red-lead"
ASK_KIND = "ask"
ASK_ID = "ask"
ASK_NAME = "patchly-ask"
COORD_KIND = "coordinator"
COORD_ID = "coordinator"
COORD_NAME = "patchly-coordinator"
FIXED = {
    DEV_RED_KIND: (DEV_RED_ID, DEV_RED_NAME),
    ASK_KIND: (ASK_ID, ASK_NAME),
    COORD_KIND: (COORD_ID, COORD_NAME),
}
# What to assume before any browser has said. Generous rather than a terminal's
# usual 80x24, since Claude hard-wraps what it prints to the width it is given.
FALLBACK_SIZE = (230, 50)
# What a drawn Claude prompt looks like in a captured pane. The caret is the
# input box itself; the status line under it is a second, independent sign, so
# a caret that has scrolled out of the capture is still recognised.
READY_MARKERS = ("❯", "bypass permissions", "Model:")
READY_POLL_SECONDS = 0.25
# The caret Claude draws its input box with. Finding the typed line still on
# that row is how the board knows a submit did not take.
PROMPT_CARET = "❯"
# How long to keep looking for what was typed, and for it to leave the box
# again. Both are waits for something to *appear on screen*, which is a render
# rather than a round trip, so a fraction of a second is generous — but a
# machine running parallel builds redraws late, and reading a pane too early is
# the whole fault these replace.
SETTLE_TIMEOUT = 4.0
SETTLE_POLL_SECONDS = 0.1
# A session name reaches a zmx argument, so it is built here and never taken
# from a caller verbatim.
KIND_RE = re.compile(r"^[a-z]{1,12}$")


class SessionError(Exception):
    """The session backend could not do what was asked."""


@dataclass(frozen=True)
class Session:
    """One live session: which PR it belongs to, and when it was last opened."""

    name: str
    pr: str
    kind: str
    touched: float

    @property
    def is_review(self) -> bool:
        return self.kind == "review"


def input_line(pane: str) -> str:
    """The caret row of a captured pane, whitespace collapsed."""
    rows = [row for row in pane.splitlines() if row.strip().startswith(PROMPT_CARET)]
    return " ".join(rows[-1].split()) if rows else ""


def session_name(pr: str | int, kind: str = "main") -> str:
    """The session name for a PR's session of that kind.

    `main` carries no suffix so the common case reads as `patchly-pr-3049`.
    The `work` kind is the one non-PR family keyed by an id: a `/pr` run started
    from the board's todo list, which exists before any pull request does, keyed
    by the todo's id instead of a number (`patchly-work-<id>`). The `FIXED`
    sessions are the others, and there is only ever one of each.
    """
    pr = str(pr).strip()
    if kind in FIXED:
        fixed_id, fixed_name = FIXED[kind]
        if pr != fixed_id:
            raise SessionError(f"'{fixed_name}' is the only session of its kind")
        return fixed_name
    if kind == WORK_KIND:
        if not WORK_ID_RE.match(pr):
            raise SessionError("a work session needs a todo id")
        return f"{WORK_PREFIX}{pr}"
    if not pr.isdigit():
        raise SessionError("a session belongs to a pull request number")
    if not KIND_RE.match(kind):
        raise SessionError(f"'{kind}' is not a session kind")
    return f"{PREFIX}{pr}" if kind == "main" else f"{PREFIX}{pr}-{kind}"


def parse_name(name: str) -> tuple[str, str] | None:
    """`(pr, kind)` for a session this module owns, or None for anything else.

    Total against `session_name`, which callers rely on: a name that parses is
    one that spells itself again. `patchly-pr-<n>-work` is the exception that
    proves it — `work` is not a PR sub-kind but the other prefix entirely, so
    `session_name` would spell that pair `patchly-work-<n>` and hand back a
    different session in the other namespace. Refused here rather than
    round-tripped into somebody else's session.
    """
    for kind, (fixed_id, fixed_name) in FIXED.items():
        if name == fixed_name:
            return (fixed_id, kind)
    if name.startswith(WORK_PREFIX):
        wid = name[len(WORK_PREFIX) :]
        return (wid, WORK_KIND) if WORK_ID_RE.match(wid) else None
    if not name.startswith(PREFIX):
        return None
    rest = name[len(PREFIX) :]
    pr, _, kind = rest.partition("-")
    if not pr.isdigit():
        return None
    kind = kind or "main"
    return None if kind == WORK_KIND or kind in FIXED else (pr, kind)
