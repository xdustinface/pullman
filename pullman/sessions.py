"""Session naming for the board's pull requests, and what a drawn prompt looks like.

A pull request keeps one long-lived session across tabs and board restarts, so a review and the
fix that follows it share one conversation. zmx holds the sessions (`backends.ZmxBackend`).
"""

from __future__ import annotations

import os
import re
from dataclasses import dataclass

# Prefix of every session name this board owns. zmx lists every board's sessions, so the name
# is what tells them apart. Set once by `adopt`, before anything is named.
BOARD_NAME_RE = re.compile(r"[a-z0-9][a-z0-9-]{0,31}")
_BOARD: str | None = None
WORK_ID_RE = re.compile(r"[a-z0-9]{4,32}")
# Work and questions have their own prefixes. A question id includes ask- so its
# workflow record can never collide with a PR number or a work card id.
WORK_KIND = "work"
QUESTION_KIND = "chat-question"
QUESTION_ID_RE = re.compile(r"ask-[0-9a-f]{12}")
# Sessions that belong to no card, each with one fixed name `<board>-<id>` outside both
# namespaces, so no PR teardown or card reap can match it. Changing the trunk-red kind or id
# would orphan a running lead, whose conversation is stored under them.
TRUNK_RED_KIND = "trunkred"
TRUNK_RED_ID = "trunk-red-lead"
ASK_KIND = "ask"
ASK_ID = "ask"
COORD_KIND = "coordinator"
COORD_ID = "coordinator"
FIXED = {
    TRUNK_RED_KIND: TRUNK_RED_ID,
    ASK_KIND: ASK_ID,
    COORD_KIND: COORD_ID,
}
# Size assumed before a browser reports one. Wider than 80x24 because Claude hard-wraps its
# output to the width it is given.
FALLBACK_SIZE = (230, 50)
# Signs of a drawn prompt in a captured pane. The status-line markers still match when the caret
# has scrolled out of the capture.
# Codex draws its shortcut hint, or its agents hint without the alternate screen, under an empty
# input line, and never over a menu.
READY_MARKERS = ("❯", "bypass permissions", "Model:", "? for shortcuts", "← for agents")
READY_POLL_SECONDS = 0.25
# The input box's caret, Claude's then Codex's. A typed line still on that row means the
# submit did not take.
PROMPT_CARET = "❯"
CODEX_PROMPT_CARET = "›"
PROMPT_CARETS = (PROMPT_CARET, CODEX_PROMPT_CARET)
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
# The rule drawn above and below the input box.
BOX_BORDER = "─"
# The top border of a box too tall for its frame, which hides its first rows and the caret.
SCROLLED_BORDER_RE = re.compile(r"─+ ↑ \d+ more\b")
# How long to wait for typed text to appear in the input box, and to leave it again. Generous,
# because a loaded machine redraws late.
SETTLE_TIMEOUT = 4.0
SETTLE_POLL_SECONDS = 0.1
# Names a session the board runs in the agent view, where zmx sets no `ZMX_SESSION`.
SESSION_ENV = "PULLMAN_SESSION"
# A session name reaches a zmx argument, so its parts are validated, never taken verbatim.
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


def scrolled_border(rows: list[str]) -> int | None:
    """Returns the row of a scrolled input box's top border, or None when its caret is in view.

    The box's own rows start at column 0. Message rows are indented, whatever they start with.
    """
    border = max((i for i, row in enumerate(rows) if SCROLLED_BORDER_RE.match(row)), default=None)
    if border is None or any(row.startswith(PROMPT_CARETS) for row in rows[border + 1 :]):
        return None
    return border


def caret_row(rows: list[str], carets: str | tuple[str, ...] = PROMPT_CARETS) -> int | None:
    """Returns the row of the input box's caret, or the last caret row when no box is found.

    The box's caret is at column 0, right under its top border. A caret further down the box
    belongs to the message. An echoed prompt has no border above it, so it is not the box.
    Codex draws no border, so its box starts at the `›` at column 0 above the indented rows of
    the message, blank ones included. Under a menu's footer the last caret row is the chosen
    option, and a `›` at column 0 above it is an echoed prompt.
    """
    last = max((i for i, row in enumerate(rows) if row.strip().startswith(carets)), default=None)
    if last is None:
        return None
    for i in range(last, 0, -1):
        if rows[i].startswith(BOX_BORDER):
            break
        if rows[i].startswith(carets) and rows[i - 1].startswith(BOX_BORDER):
            return i
    footer = next((row.lstrip() for row in reversed(rows) if row.strip()), "")
    if CODEX_PROMPT_CARET in carets and not footer.startswith(CODEX_MENU_FOOTERS):
        for i in range(last, -1, -1):
            if rows[i].startswith(CODEX_PROMPT_CARET):
                return i
            if rows[i].strip() and not rows[i][0].isspace():
                break
    return last


def input_line(pane: str) -> str:
    """Returns the input box's text from its caret row, whitespace collapsed.

    Rows a long input wraps onto are included up to the box's bottom border. Without
    a border below, only the caret row is read, so output under it is never taken for input.
    A box scrolled past its caret is read from its first visible row, behind a caret of its own.
    """
    rows = pane.splitlines()
    caret = caret_row(rows)
    border = scrolled_border(rows)
    if border is not None:
        rows = [*rows[:border], PROMPT_CARET, *rows[border + 1 :]]
        caret = border
    if caret is None:
        return ""
    below = rows[caret:]
    end = next((i for i, row in enumerate(below) if row.startswith(BOX_BORDER)), 1)
    return " ".join(" ".join(below[:end]).split())


def adopt(board: str) -> None:
    """Names every session after `board` from now on."""
    if not BOARD_NAME_RE.fullmatch(board):
        raise SessionError(f"'{board}' is not a board name")
    global _BOARD
    _BOARD = board


def board() -> str:
    """Returns the adopted board name. Raises before `adopt`, so no session is misnamed."""
    if _BOARD is None:
        raise SessionError("no board name was adopted, so no session can be named")
    return _BOARD


def own_session() -> str:
    """Returns the name of the session this process runs in, or "" outside one."""
    return os.environ.get(SESSION_ENV) or os.environ.get("ZMX_SESSION", "")


def pr_prefix() -> str:
    return f"{board()}-pr-"


def work_prefix() -> str:
    return f"{board()}-work-"


def fixed_name(kind: str) -> str:
    """Returns the one name of a `FIXED` session kind."""
    return f"{board()}-{FIXED[kind]}"


def session_name(pr: str | int, kind: str = "main") -> str:
    """Returns the session name for a PR's session of `kind`.

    `main` has no suffix (`<board>-pr-<n>`). `work` is keyed by a todo id instead of a PR number
    (`<board>-work-<id>`), and each `FIXED` kind has exactly one session.
    """
    pr = str(pr).strip()
    if kind in FIXED:
        if pr != FIXED[kind]:
            raise SessionError(f"'{fixed_name(kind)}' is the only session of its kind")
        return fixed_name(kind)
    if kind == QUESTION_KIND:
        if not QUESTION_ID_RE.fullmatch(pr):
            raise SessionError("a question needs a Chat id")
        return f"{board()}-{pr}"
    if kind == WORK_KIND:
        if not _work_id(pr):
            raise SessionError("a task session needs a todo id")
        return f"{work_prefix()}{pr}"
    if not _pr_number(pr):
        raise SessionError("a session belongs to a pull request number")
    if kind == "main":
        return f"{pr_prefix()}{pr}"
    if not is_pr_kind(kind):
        raise SessionError(f"'{kind}' is not a session kind")
    return f"{pr_prefix()}{pr}-{kind}"


# Another board's names are its longer name plus `-<suffix>`, so one of ours can only end in a
# whole suffix of theirs. The only hyphen-free suffixes are the fixed ids, so refusing them as a
# work id or kind keeps a board named `<board>-work` or `<board>-pr-<n>` out of these names.
def _pr_number(pr: str) -> bool:
    return pr.isascii() and pr.isdigit()


def _work_id(wid: str) -> bool:
    return bool(WORK_ID_RE.fullmatch(wid)) and wid not in FIXED.values()


def is_pr_kind(kind: str) -> bool:
    """A suffixed kind. `main` is spelled without one, so `-main` is not ours."""
    reserved = {"main", WORK_KIND, *FIXED, *FIXED.values()}
    return bool(KIND_RE.fullmatch(kind)) and kind not in reserved


def parse_name(name: str) -> tuple[str, str] | None:
    """Returns `(pr, kind)` for a session this board owns, or None for anything else.

    The exact inverse of `session_name`, since every sweep that ends sessions reads only what
    parses here. So `<board>-pr-<n>-work` is refused: `session_name` spells that pair
    `<board>-work-<n>`, a different session.
    """
    for kind in FIXED:
        if name == fixed_name(kind):
            return (FIXED[kind], kind)
    if name.startswith(f"{board()}-ask-"):
        key = name[len(board()) + 1 :]
        return (key, QUESTION_KIND) if QUESTION_ID_RE.fullmatch(key) else None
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
    return (pr, kind) if is_pr_kind(kind) else None


def not_driven(terminals: list[Session], driven: list[Session]) -> list[Session]:
    """Returns `terminals` without those that share a name with a `driven` session.

    A driver runs that conversation, so such a terminal is only a shell left under its name.
    """
    names = {s.name for s in driven}
    return [s for s in terminals if s.name not in names]
