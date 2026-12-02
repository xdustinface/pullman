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

# A board's name, which starts every session name it owns. zmx lists every
# board's sessions on the machine, so the name is the only thing telling this
# board's apart from another's. Set once by `adopt`, before anything is named.
BOARD_NAME_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}")
_BOARD: str | None = None
WORK_ID_RE = re.compile(r"[a-z0-9]{4,32}")
# The one kind that is a prefix rather than a suffix, and therefore the one that
# cannot also be a PR sub-kind. Named so both halves of the naming agree on it.
WORK_KIND = "work"
# The board's sessions that belong to no card at all: the lead that fixes a red
# trunk, the one kept open for asking anything, and the coordinator that steers
# every pull request towards merge. Each has one fixed name, `<board>-<id>`,
# outside both namespaces, so no pull request's teardown, no closed-PR reap and
# no forgotten-card reap can ever match it.
#
# The trunk-red lead keeps the id and kind it had as the dev-red lead. Its
# conversation is stored under them, so a new name would orphan a running lead
# and start a second one beside it.
TRUNK_RED_KIND = "devred"
TRUNK_RED_ID = "dev-red-lead"
ASK_KIND = "ask"
ASK_ID = "ask"
COORD_KIND = "coordinator"
COORD_ID = "coordinator"
FIXED = {
    TRUNK_RED_KIND: TRUNK_RED_ID,
    ASK_KIND: ASK_ID,
    COORD_KIND: COORD_ID,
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
KIND_RE = re.compile(r"[a-z]{1,12}")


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


def adopt(board: str) -> None:
    """Name every session after `board` from now on."""
    if not BOARD_NAME_RE.fullmatch(board):
        raise SessionError(f"'{board}' is not a board name")
    global _BOARD
    _BOARD = board


def board() -> str:
    """The adopted board name. Refused before `adopt`, so no session is misnamed."""
    if _BOARD is None:
        raise SessionError("no board name was adopted, so no session can be named")
    return _BOARD


def pr_prefix() -> str:
    return f"{board()}-pr-"


def work_prefix() -> str:
    return f"{board()}-work-"


def fixed_name(kind: str) -> str:
    """The one name of a `FIXED` session kind."""
    return f"{board()}-{FIXED[kind]}"


def session_name(pr: str | int, kind: str = "main") -> str:
    """The session name for a PR's session of that kind.

    `main` carries no suffix so the common case reads as `<board>-pr-3049`.
    The `work` kind is the one non-PR family keyed by an id: a `/pr` run started
    from the board's todo list, which exists before any pull request does, keyed
    by the todo's id instead of a number (`<board>-work-<id>`). The `FIXED`
    sessions are the others, and there is only ever one of each.
    """
    pr = str(pr).strip()
    if kind in FIXED:
        if pr != FIXED[kind]:
            raise SessionError(f"'{fixed_name(kind)}' is the only session of its kind")
        return fixed_name(kind)
    if kind == WORK_KIND:
        if not _work_id(pr):
            raise SessionError("a work session needs a todo id")
        return f"{work_prefix()}{pr}"
    if not _pr_number(pr):
        raise SessionError("a session belongs to a pull request number")
    if kind == "main":
        return f"{pr_prefix()}{pr}"
    if not _pr_kind(kind):
        raise SessionError(f"'{kind}' is not a session kind")
    return f"{pr_prefix()}{pr}-{kind}"


# Another board's names are a longer board name plus `-<suffix>`, so one of ours
# can only end in a whole suffix of theirs. The only suffixes without a hyphen
# are the fixed ids, so refusing those as a work id or a kind keeps a board
# named `<board>-work` or `<board>-pr-<n>` out of this one's names.
def _pr_number(pr: str) -> bool:
    return pr.isascii() and pr.isdigit()


def _work_id(wid: str) -> bool:
    return bool(WORK_ID_RE.fullmatch(wid)) and wid not in FIXED.values()


def _pr_kind(kind: str) -> bool:
    """A suffixed kind. `main` is spelled without one, so `-main` is not ours."""
    reserved = {"main", WORK_KIND, *FIXED, *FIXED.values()}
    return bool(KIND_RE.fullmatch(kind)) and kind not in reserved


def parse_name(name: str) -> tuple[str, str] | None:
    """`(pr, kind)` for a session this board owns, or None for anything else.

    Total against `session_name`, which callers rely on: a name that parses is
    one that spells itself again. Anything else is refused, another board's
    names included, because every sweep that ends sessions reads only what
    parses here. `<board>-pr-<n>-work` is one such name: `session_name` would
    spell that pair `<board>-work-<n>`, a different session in the other
    namespace.
    """
    for kind in FIXED:
        if name == fixed_name(kind):
            return (FIXED[kind], kind)
    if name.startswith(work_prefix()):
        wid = name[len(work_prefix()) :]
        return (wid, WORK_KIND) if _work_id(wid) else None
    if not name.startswith(pr_prefix()):
        return None
    pr, _, kind = name[len(pr_prefix()) :].partition("-")
    if not _pr_number(pr):
        return None
    if not kind:
        return (pr, "main")
    return (pr, kind) if _pr_kind(kind) else None
