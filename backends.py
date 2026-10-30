"""What the board needs from whatever holds its sessions, and who provides it.

The board does not actually want a terminal multiplexer. It wants five things:
a session that outlives the board process, a stream of bytes to put in front of
the reader, a way to type into it, a way to read what is on it as text, and a
way to end it. tmux provides those, and a great deal else besides — and the
"else" is where a week of terminal faults came from, because tmux is a second
terminal emulator sitting between Claude and the browser and it owns scrolling.

So the board talks to a `SessionBackend` instead of to tmux. The vocabulary here
is deliberately the board's, not tmux's: `focus`, not `leave copy-mode`;
`text`, not `capture-pane`. That is what makes a replacement a second
implementation of this file rather than a rewrite of the board.

Three methods exist only because tmux needs them, and each has an honest answer
on a backend that is a plain byte pipe:

* `focus` puts a pane back where typing reaches the program. A byte pipe has
  nowhere else for a keystroke to go, so it answers "there was nothing to undo".
* `view_state` says whether the reader has scrolled away from the live output.
  With the scrollback in the browser, the browser already knows, so it answers
  "following, at the bottom".
* `copy_selection` copies what is highlighted. In the browser the selection is
  the browser's, so it does nothing.

Those three answering trivially is not the interface being sloppy — it is the
whole class of fault disappearing, written down.
"""

from __future__ import annotations

import contextlib
import json
import os
import shlex
import shutil
import subprocess
import threading
import time
from collections.abc import Callable
from pathlib import Path
from typing import Protocol, runtime_checkable

import sessions
import todos

# Which backend the board uses. One name today; the point of the seam is that
# adding the second one is a new class here and nothing else. Environment rather
# than config file so a backend can be tried for a single board run without
# editing anything that outlives it.
DEFAULT_BACKEND = "tmux"
BACKEND_ENV = "PATCHLY_BOARD_BACKEND"


@runtime_checkable
class SessionBackend(Protocol):
    """Everything the board asks of the thing holding its sessions."""

    kind: str
    # Whether anything between the program and the reader needs the reader's
    # terminal to report mouse events. A multiplexer does — that is how its own
    # scrolling is driven — and where nothing sits in between, the requests
    # reaching the browser are the program's own, asking for its click targets
    # at the price of the reader being unable to select text. The board keeps
    # selection, so a backend that answers False has those requests filtered
    # out before the browser sees them.
    needs_mouse_reporting: bool

    # -- is this usable at all ---------------------------------------------

    def available(self) -> bool:
        """Whether this backend can run here, so the board can say so plainly."""

    def prepare(self) -> None:
        """One-time setup, cheap to call again once it has been done."""

    # -- the pool -----------------------------------------------------------

    def live(self) -> list[sessions.Session]:
        """Every session the board owns, newest-touched first."""

    def exists(self, name: str) -> bool: ...

    def create(self, name: str, cwd: Path, command: str, now: float | None = None) -> None: ...

    def relaunch(self, name: str, cwd: Path, command: str) -> None:
        """Put the command back in a session whose process exited.

        Keeping the session is the intent, not the contract. A backend that
        cannot restart an ended session is free to recreate it, so `cwd` is
        passed for the same reason `create` takes it.
        """

    def kill(self, name: str) -> None: ...

    def touch(self, name: str, now: float | None = None) -> None:
        """Record that somebody looked at this session just now."""

    def exited(self, name: str) -> bool:
        """Whether the session is sitting on a process that has finished."""

    def launched(self, name: str) -> tuple[Path | None, int | None]:
        """The directory the session was started in, and the pid at its root.

        Both halves are what relaunching it faithfully needs: Claude resolves
        `--resume` against the directory it runs in, and what is running under
        the root is the only sign of work the screen does not show.
        """

    def silent_for(self, name: str) -> float | None:
        """Seconds since this session last printed anything, or None."""

    # -- putting things in --------------------------------------------------

    def write(self, name: str, text: str) -> None:
        """Type text in literally, without submitting it."""

    def submit(self, name: str) -> None:
        """Press Enter."""

    def paste(self, name: str, text: str) -> None:
        """Deliver text as one paste rather than as a burst of keystrokes."""

    # -- reading it back ----------------------------------------------------

    @contextlib.contextmanager
    def batch(self):
        """Read each session's output at most once for the body of this block.

        A poll asks two questions of every session — how long it has been quiet,
        and what is on its screen — and on a backend where both are answered by
        dumping the scrollback that is two dumps per session per poll. Inside a
        batch the dump is shared, so it is one. Nothing outside a batch is
        memoised, because a reader opening a session must never be handed output
        from a second ago.
        """
        yield

    def text(self, name: str) -> str:
        """The session's screen and recent scrollback, as plain text."""

    def screen(self, name: str) -> str:
        """Just the visible screen, for reading the row the caret is on."""

    # -- showing it to somebody ---------------------------------------------

    def attach_argv(self, name: str) -> list[str]:
        """The command a pty runs to attach to this session."""

    def focus(self, name: str) -> bool:
        """Put the session where typing reaches the program. Did it have to?"""

    def view_state(self, name: str) -> tuple[bool, int]:
        """`(reader has scrolled away, how far back)`."""

    def copy_selection(self, name: str) -> None:
        """Copy whatever is highlighted, keeping the highlight."""

    # -- size ---------------------------------------------------------------

    def preferred_size(self) -> tuple[int, int]:
        """`(cols, rows)` sessions should be created and attached at."""

    def remember_size(self, cols: int, rows: int) -> bool:
        """Record the browser terminal's real size. Did it change?"""

    def pin_size(self, name: str, cols: int = 0, rows: int = 0) -> None:
        """Fix this session's size, so attaching does not change it."""


class PoolPolicy:
    """The rules the board applies on top of whatever holds the sessions.

    Eviction order, respawn-when-the-process-quits, type-then-check-it-landed
    and wait-until-it-can-be-typed-into are not properties of tmux or of zmx.
    They are what the board does, expressed only in the primitives every backend
    provides, so both get the same behaviour rather than each growing its own.
    """

    def history_above_screen(self, name: str) -> str:
        """The session's own history, minus the screen the stream will repaint.

        The right source for a terminal's scrollback, and the board spent a long
        time not using it. A session *is* a terminal emulator: it has already
        turned the program's byte stream into rendered lines, collapsing every
        repaint and applying every in-place update. Attaching to one in iTerm
        shows the whole history correctly for exactly that reason.

        The board was instead replaying its own recording of the raw pty bytes,
        which is not a transcript at all — it is a stream of screen paints, and
        writing it into a terminal re-executes every clear and every overwrite
        in it. Measured against this on one live session: the raw replay gave
        1697 lines carrying 10 erase-display sequences, the session's own
        history gave 258 rendered lines and not one.

        The tail is dropped because the session's history *includes* the live
        screen, and attaching replays that screen. Both sides are rendered text
        here, so the seam can be found by comparison rather than by trusting an
        offset — measured exact on two live sessions, 38 and 44 lines. A seam
        that cannot be found falls back to sending the history whole: a repeated
        screen is a great deal better than a missing one.
        """
        history = (self.text(name) or "").replace("\r\n", "\n")
        screen = (self.screen(name) or "").replace("\r\n", "\n")
        if not history:
            return ""
        rows = history.split("\n")
        tail = [row for row in screen.split("\n") if row.strip()]
        if not tail:
            return history
        # Matched on the non-blank rows of both sides, and cut on the raw index
        # the match starts at. Comparing a filtered slice while cutting an
        # unfiltered one is off by however many blank rows the screen holds,
        # which left most of the repainted screen sent twice.
        filled = [i for i, row in enumerate(rows) if row.strip()]
        text = [rows[i] for i in filled]
        for size in range(min(len(tail), len(text)), 0, -1):
            if text[-size:] == tail[-size:]:
                return "\n".join(rows[: filled[len(text) - size]])
        return history

    # -- what may be thrown away -------------------------------------------

    @staticmethod
    def protected(session: sessions.Session, pinned: set[str] | None = None) -> bool:
        """Whether this session may never be reclaimed, whatever the pool wants.

        A pinned work card. Pinning is the operator saying they want that card
        kept, and there is nothing else it could mean once the card has a
        session: reclaiming it anyway makes the pin a decoration on the column
        order while the thing it names is destroyed underneath.

        Deliberately unconditional — not "protected while it looks busy". The
        keep-warm bound already spares a session that is printing, and this is
        for the one that is not: parked at its prompt, cold in the ordering, and
        first to be reached for. That is exactly the session somebody pins.

        `pinned` is passed in so a pass over the whole pool reads the card list
        once rather than per session.

        The fixed sessions too, the dev-red lead and the ask session. They are
        keyed by no pull request and no card, so the closed-PR rule would read
        them as belonging to a closed one, and the TTL would take a session that
        is only opened when a question comes up. The board never ends them:
        `devred.supervise` brings the lead back when it dies, and the Ask button
        brings back the other.
        """
        if session.kind in sessions.FIXED:
            return True
        if session.kind != sessions.WORK_KIND:
            return False
        return session.pr in (todos.pinned_ids() if pinned is None else pinned)

    def reap(
        self,
        *,
        open_prs: set[str] | None = None,
        ttl: float | None = None,
        now: float | None = None,
    ) -> list[str]:
        """Kill only what nobody can still want. There is no count bound.

        Two rules, both answers about whether anybody could still want the
        session: one whose pull request is closed, and one nobody has opened
        for `ttl` (off unless configured). The third rule that used to live
        here — evicting the coldest session past a keep-warm count — is gone,
        and deliberately: it fired inside `ensure` on every session created
        past the cap, so a night that opened sixteen converge sessions
        silently destroyed sixteen parked ones, work sessions among them. The
        operator's ruling is that the board never kills a session to save
        memory. A session ends when its pull request closes, when its card's
        exit is pressed, or by a TTL the operator chose — never because
        something newer wanted its slot.

        `open_prs` of `None` means the board could not find out, which is not
        the same as no pull requests being open: a failed GitHub read must
        never be licence to kill every session, so that rule is skipped rather
        than applied to an empty set.

        A pinned card's session is held back from both. The closed-PR rule
        matters most there and is the least obvious: a work session is keyed
        by a todo id, which is never a pull request number, so `open_prs` can
        only ever fail to contain it — the rule reads every work session as
        belonging to a closed pull request.
        """
        now = now if now is not None else time.time()
        pinned = todos.pinned_ids()
        remembered = todos.remembered_ids()
        killed: list[str] = []
        for session in self.live():
            if self.protected(session, pinned):
                continue
            work = session.kind == sessions.WORK_KIND
            # Scoped away from work sessions, whose id is a todo id and never a
            # pull request number: `open_prs` can only ever fail to contain one,
            # so unscoped this rule reads every unpinned work session as
            # belonging to a closed pull request and kills the lot the first
            # time anybody wires the reap up with a real set.
            closed = not work and open_prs is not None and session.pr not in open_prs
            abandoned = ttl is not None and session.touched and (now - session.touched) > ttl
            # A card that can no longer come back. Removing one deliberately
            # leaves its session running so an undo can re-link it, but the
            # trash is bounded, so the card falls out of it and the undo stops
            # existing while the session runs on for ever. This collects it at
            # exactly the point nobody can ask for it again, which is the same
            # question the other two rules ask and not a bound on how many may
            # exist: however many sessions there are, one whose card can still
            # be restored is never touched.
            forgotten = work and session.pr not in remembered
            if closed or abandoned or forgotten:
                self.kill(session.name)
                killed.append(session.name)
        return killed

    # -- getting one --------------------------------------------------------

    def ensure(
        self, pr: str | int, cwd: Path, command: str, kind: str = "main"
    ) -> tuple[str, bool]:
        """The session for this PR, created if absent, and touched.

        `started` is what a caller needs before typing: a program only just
        launched has not drawn its prompt, and keystrokes sent before it does
        are lost. A session whose Claude exited is still the right session and
        only needs its process back — recreating it would lose the history that
        is the reason for keeping it.
        """
        name = sessions.session_name(pr, kind)
        started = False
        if self.exists(name):
            if self.exited(name):
                self.relaunch(name, cwd, command)
                started = True
            self.touch(name)
        else:
            self.create(name, cwd, command)
            started = True
        return name, started

    def restart(self, pr: str | int, cwd: Path, command: str, kind: str) -> str:
        """Replace this PR's session of that kind with a fresh one.

        A review is not resumed, it is asked again: carrying the previous
        review's conversation into the next one makes a second `/check` answer
        about the first one's findings instead of the current diff.
        """
        name = sessions.session_name(pr, kind)
        self.kill(name)
        self.create(name, cwd, command)
        return name

    # -- typing into one ----------------------------------------------------

    def send(self, name: str, text: str) -> None:
        """Type a line in and submit it, checking that each half landed.

        A program still starting accepts no keystrokes and drops them silently,
        so the board could type a whole command into nothing, press Enter on an
        empty prompt and report the session started. And pressing Enter is not
        the same as the line having been submitted. Both checks turn a silent
        loss into a retry.
        """
        self.focus(name)
        self._type(name, text)
        self.submit(name)
        if not self._submitted(name, text):
            self.submit(name)

    def _type(self, name: str, text: str) -> None:
        """Type `text`, and again only when none of it reached the screen."""
        self.write(name, text)
        if not self._echoed(name, text):
            self.write(name, text)

    # What Claude's input box shows in place of a paste it has folded away.
    PASTE_PLACEHOLDER = "[Pasted text"

    def send_prompt(self, name: str, text: str, prefix: str = "") -> bool:
        """Deliver a prompt somebody wrote, whole, and submit it once.

        `send` types its text as keystrokes, which is right for a short command
        and lost a long prompt. Claude's input box reads a burst that size as a
        paste partway through, folding the front into a `[Pasted text #1]`
        placeholder and taking the rest as typing; `send`, finding neither the
        text nor its opening on screen, typed it all again. Claude received the
        placeholder with its contents gone and the tail twice.

        So the prompt goes as one bracketed paste, which Claude stores whole
        and expands on submit, line breaks included, after an optional typed
        `prefix` such as `/pr `. The paste is never sent twice: one that cannot
        be seen to land is reported as `False`, since a repeat is what doubled
        it, and the caller still holds the prompt.
        """
        self.focus(name)
        if prefix:
            self._type(name, prefix)
        self.paste(name, text)
        if not self._wait_for(name, lambda pane: self._holds_prompt(pane, text)):
            return False
        self.submit(name)
        if not self._wait_for(name, lambda pane: not self._holds_prompt(pane, text)):
            self.submit(name)
        return True

    def _holds_prompt(self, pane: str, text: str) -> bool:
        """Whether the input box holds this prompt, inline or folded away.

        Read from the caret row alone, as `_submitted` is: once sent, the
        prompt is echoed into the transcript above, so a wider read would find
        it there and call it still waiting. So only the prompt's first line is
        looked for, since that is all the caret row shows of a short multi-line
        paste Claude keeps inline rather than folding away.
        """
        line = sessions.input_line(pane)
        first = text.strip().splitlines()[0] if text.strip() else ""
        return self.PASTE_PLACEHOLDER in line or self._probe(first) in line

    @staticmethod
    def _probe(text: str) -> str:
        """The opening of `text` to look for on screen.

        Whitespace collapsed and only the opening kept: the input box wraps long
        lines and redraws them with its own padding, so the whole string rarely
        appears verbatim while the opening never fails to.
        """
        return " ".join(text.split())[:24]

    def _echoed(self, name: str, text: str) -> bool:
        probe = self._probe(text)
        if not probe:
            return True
        return self._wait_for(name, lambda pane: probe in " ".join(pane.split()))

    def _submitted(self, name: str, text: str) -> bool:
        """Whether the typed line has left the input box.

        Read from the caret row alone rather than the whole screen: a submitted
        prompt is echoed back into the transcript above, so anything looking
        wider would find it there and call every submit a success.
        """
        probe = self._probe(text)
        if not probe:
            return True
        return self._wait_for(name, lambda pane: probe not in sessions.input_line(pane))

    def _wait_for(
        self,
        name: str,
        done: Callable[[str], bool],
        timeout: float = sessions.SETTLE_TIMEOUT,
    ) -> bool:
        """Poll the screen until `done` accepts it, or give up and say so."""
        deadline = time.time() + timeout
        while True:
            if done(self.screen(name)):
                return True
            if time.time() >= deadline:
                return False
            time.sleep(sessions.SETTLE_POLL_SECONDS)

    def wait_until_ready(self, name: str, timeout: float) -> bool:
        """Block until the session can be typed into, or give up.

        Readiness is the prompt caret being drawn. Returning `False` on the
        timeout rather than raising lets the caller type anyway and report
        honestly, which beats refusing to start a session that may be a second
        from ready.
        """
        deadline = time.time() + timeout
        while time.time() < deadline:
            pane = self.screen(name)
            if any(marker in pane for marker in sessions.READY_MARKERS):
                return True
            time.sleep(sessions.READY_POLL_SECONDS)
        return False


class TmuxBackend(PoolPolicy):
    """Sessions held in tmux, on the board's own server socket.

    A thin naming layer over `sessions.Tmux`, which is where the tmux verbs
    live. Keeping the translation in one place rather than spreading the board's
    vocabulary through that module is deliberate: `sessions.Tmux` is allowed to
    talk about panes and copy-mode, and nothing above this line is.
    """

    kind = "tmux"
    # tmux drives its own scrolling off the reader's mouse.
    needs_mouse_reporting = True

    def __init__(self, engine: sessions.Tmux | None = None) -> None:
        self.engine = engine if engine is not None else sessions.Tmux()

    def available(self) -> bool:
        return self.engine.available()

    def prepare(self) -> None:
        self.engine.enable_scrolling()

    def live(self) -> list[sessions.Session]:
        return self.engine.sessions()

    def exists(self, name: str) -> bool:
        return self.engine.exists(name)

    def create(self, name: str, cwd: Path, command: str, now: float | None = None) -> None:
        self.engine.create(name, cwd, command, now)

    def relaunch(self, name: str, cwd: Path, command: str) -> None:
        self.engine.respawn(name, cwd, command)

    def kill(self, name: str) -> None:
        self.engine.kill(name)

    def touch(self, name: str, now: float | None = None) -> None:
        self.engine.touch(name, now)

    def exited(self, name: str) -> bool:
        return self.engine.dead(name)

    def launched(self, name: str) -> tuple[Path | None, int | None]:
        return self.engine.launched(name)

    def silent_for(self, name: str) -> float | None:
        return self.engine.quiet_for(name)

    def write(self, name: str, text: str) -> None:
        self.engine.write(name, text)

    def submit(self, name: str) -> None:
        self.engine.submit(name)

    def paste(self, name: str, text: str) -> None:
        self.engine.paste(name, text)

    def text(self, name: str) -> str:
        return self.engine.capture(name)

    def screen(self, name: str) -> str:
        return self.engine.screen(name)

    def attach_argv(self, name: str) -> list[str]:
        return ["tmux", "-L", self.engine.socket, "attach", "-t", name]

    def focus(self, name: str) -> bool:
        return self.engine.leave_copy_mode(name)

    def view_state(self, name: str) -> tuple[bool, int]:
        return self.engine.view_state(name)

    def copy_selection(self, name: str) -> None:
        self.engine.copy_selection(name)

    def preferred_size(self) -> tuple[int, int]:
        return self.engine.preferred_size()

    def remember_size(self, cols: int, rows: int) -> bool:
        return self.engine.remember_size(cols, rows)

    def pin_size(self, name: str, cols: int = 0, rows: int = 0) -> None:
        self.engine.pin_size(name, cols, rows)


class ZmxBackend(PoolPolicy):
    """Sessions held in zmx: a per-session daemon and a plain byte pipe.

    The reason for it is what it does *not* do. zmx keeps the terminal state and
    the scrollback in the daemon (through ghostty's VT engine) and re-hydrates a
    reattaching client from it, so the bytes the board forwards are the
    program's own rather than a second emulator's redraws. The browser then owns
    the scrollback natively: no copy-mode, so no mode to fall into, no keys that
    become commands, and no second opinion about how wide a line is — which is
    the whole of what shredded the history under tmux.

    `zmx history` is what makes this possible at all. The board reads a session
    as text in three places (the verdict parser, the two checks that a send
    landed, and the readiness markers), and a byte pipe has no `capture-pane`.
    Measured against a real session: history includes the live screen, so an
    unsubmitted line is visible to the send checks, and `send` delivers text
    with a leading slash literally rather than as a key name.
    """

    kind = "zmx"
    # A byte pipe reports to nothing: the requests are Claude's own.
    needs_mouse_reporting = False
    # Where the last-seen output length is parked between calls. The backend is
    # built fresh per use, so anything remembered has to live with the session.
    SEEN_LABEL = "seen"
    SEEN_AT_LABEL = "seenat"
    TOUCHED_LABEL = "touched"

    def __init__(self, binary: str = "zmx") -> None:
        self.binary = binary
        # The last session list, and when it was read. Every per-session
        # question here — is it ended, how long has it been silent, does it
        # exist — is answered out of one `zmx list` covering the whole pool, so
        # asking it per session ran a fresh list per session. On a poll that
        # walks 29 sessions and asks two questions each, that was well over a
        # hundred processes for a table that had not changed between the first
        # and the last of them.
        #
        # Safe to hold because a backend is built fresh per request (`current`),
        # so this can only ever memoise within one pass. The TTL is the belt to
        # that brace: it bounds how stale an answer can be for any caller that
        # does keep an instance, without pinning the lifetime to a convention.
        self._rows_cache: list[dict[str, str]] | None = None
        self._rows_at = 0.0
        # Set only for the body of `batch`. One entry per session, so the two
        # questions a poll asks share the single dump that answers both.
        self._text_batch: dict[str, str] | None = None
        self._batch_lock = threading.Lock()
        self._batch_depth = 0

    # How long a session list may be reused. Comfortably shorter than the
    # board's own poll and far longer than one pass through the pool, so a poll
    # reads the table once and the next poll reads it again.
    ROWS_TTL = 1.0

    def invalidate(self) -> None:
        """Drop the cached session list, because this process just changed it.

        Called after anything that creates, kills or relabels a session, so a
        read that follows a write in the same pass sees the write.
        """
        self._rows_cache = None

    def _run(self, *args: str, cwd: Path | None = None, timeout: float = 15) -> str:
        try:
            proc = subprocess.run(  # noqa: S603 - fixed argv, names built by session_name
                [self.binary, *args],
                capture_output=True,
                text=True,
                timeout=timeout,
                cwd=str(cwd) if cwd else None,
                # A session inherits the board's own environment, and the board
                # is often started from inside tmux — so Claude came up believing
                # it was on `tmux-256color` and drew accordingly, in a terminal
                # that is nothing of the sort. Named here rather than left to
                # chance because it decides what colour the session renders in.
                env={**os.environ, "TERM": "xterm-256color", "COLORTERM": "truecolor"},
            )
        except subprocess.TimeoutExpired as exc:
            raise sessions.SessionError(
                f"zmx did not answer within {timeout:g}s (`{args[0]}`), so the board gave up on it"
            ) from exc
        except OSError as exc:
            raise sessions.SessionError(f"zmx could not be run: {exc}") from exc
        return proc.stdout

    # -- is this usable at all ---------------------------------------------

    def available(self) -> bool:
        return shutil.which(self.binary) is not None

    def prepare(self) -> None:
        """Nothing to set up. A byte pipe has no options to disagree about."""

    # -- the pool -----------------------------------------------------------

    def _rows(self) -> list[dict[str, str]]:
        now = time.time()
        if self._rows_cache is not None and (now - self._rows_at) < self.ROWS_TTL:
            return self._rows_cache
        rows = []
        for line in self._run("list").splitlines():
            fields = dict(part.split("=", 1) for part in line.strip().split("\t") if "=" in part)
            if fields.get("name"):
                rows.append(fields)
        self._rows_cache = rows
        self._rows_at = now
        return rows

    def live(self) -> list[sessions.Session]:
        found = []
        for row in self._rows():
            parsed = sessions.parse_name(row["name"])
            if not parsed:
                continue
            pr, kind = parsed
            # `touched` is the board's own label; `created` is zmx's and is the
            # honest fallback, since a session nobody has opened since the board
            # last restarted is genuinely as cold as when it was made.
            stamp = row.get(self.TOUCHED_LABEL) or row.get("created") or "0"
            try:
                touched = float(stamp)
            except ValueError:
                touched = 0.0
            found.append(sessions.Session(name=row["name"], pr=pr, kind=kind, touched=touched))
        return sorted(found, key=lambda s: s.touched, reverse=True)

    def exists(self, name: str) -> bool:
        return any(row["name"] == name for row in self._rows())

    def create(self, name: str, cwd: Path, command: str, now: float | None = None) -> None:
        # Refused rather than sent, because `zmx run` into a session that still
        # exists does not create anything: it types the command into whatever is
        # running there. Into a live Claude that is a prompt nobody wrote, and
        # into the shell of one that has just died it is the original launch
        # line replayed — which is how a converge session came back as
        # `--session-id <id>` on an id that already had a conversation, was
        # refused by Claude, and left the reader at a bash prompt.
        self._check_typed_length(command)
        if self.exists(name):
            raise sessions.SessionError(
                f"the session {name} still exists, so starting it would type into it instead"
            )
        # `-d` starts it with nobody watching, which is the case that matters:
        # the board creates sessions from a button press and attaches later, or
        # never. Verified to come up with `clients=0`.
        self._run("run", name, "-d", *self._argv(command), cwd=cwd)
        self.invalidate()
        self.touch(name, now)

    def relaunch(self, name: str, cwd: Path, command: str) -> None:
        """Recreate the session, because zmx cannot put a process back in one.

        `zmx run` into an ended session answers `command sent!` and the text
        really does land in its history — and then the session re-stamps
        `ended` at once, because it was written into a corpse. So the relaunch
        looked like it worked, `exited` stayed true, and the board went on
        offering to bring back a conversation whose session it had just been
        told was fine.

        Killing and recreating loses the pty, which is the honest cost and a
        small one: what the reader wants back is the conversation, and the
        board launches Claude with `--resume`, so that returns either way.

        The wait is for the name rather than a fixed pause. The kill and the
        create are two commands to a daemon, and creating into a name the old
        daemon has not finished releasing is how this reopens as the same bug
        wearing a different hat.

        The directory is checked before the kill, because a create into one
        that is gone fails only after the session it replaces has been ended.
        """
        if not cwd.is_dir():
            raise sessions.SessionError(
                f"{cwd} is gone, so {name} was left running rather than killed with nowhere "
                "to start it again"
            )
        self._check_typed_length(command)
        self._kill_and_wait(name)
        self.create(name, cwd, command)

    def restart(self, pr: str | int, cwd: Path, command: str, kind: str) -> str:
        # The daemon can hold the name for a moment after the kill, and `create`
        # refuses a name that still exists, so a bare kill-then-create fails at random.
        name = sessions.session_name(pr, kind)
        self._check_typed_length(command)
        self._kill_and_wait(name)
        self.create(name, cwd, command)
        return name

    # `zmx run` types the command into a login shell, followed by this marker,
    # usually before the shell's line editor is up. Until then the terminal keeps
    # at most 1024 bytes of a line, Enter included, and drops the rest without a
    # word: the command never runs and the shell sits there looking started.
    TASK_MARKER = "; echo ZMX_TASK_COMPLETED:$?"
    TYPED_LINE_LIMIT = 1024

    def _check_typed_length(self, command: str) -> None:
        line = shlex.join(self._argv(command)) + self.TASK_MARKER + "\n"
        if len(line.encode()) > self.TYPED_LINE_LIMIT:
            raise sessions.SessionError(
                f"the launch line is {len(line.encode())} bytes, past the "
                f"{self.TYPED_LINE_LIMIT} a terminal keeps of a typed line, so it would be cut "
                "and never run"
            )

    def _kill_and_wait(self, name: str) -> None:
        self.kill(name)
        deadline = time.time() + 5
        while self.exists(name) and time.time() < deadline:
            time.sleep(0.05)
        if self.exists(name):
            raise sessions.SessionError(
                f"{name} did not go away after being killed, so it was left alone rather than "
                "having a command typed into it"
            )

    @staticmethod
    def _argv(command: str) -> list[str]:
        """A shell command, as the separate words `zmx run` needs.

        Handed one string, zmx quotes the whole thing as a single word — so a
        command line arrives as the name of a program with spaces in it and bash
        answers `command not found`, which is what the first attempt at running
        a real session did. Passed as words it quotes each one, which is exactly
        right for a shell and its `-c`.

        A login shell rather than a bare one: what the board launches is found
        on the PATH a profile sets up, and the command may carry shell syntax of
        its own that only a shell will honour.
        """
        return ["bash", "-lc", command]

    def kill(self, name: str) -> None:
        self._run("kill", name, "--force")
        self.invalidate()

    def touch(self, name: str, now: float | None = None) -> None:
        # Whole seconds, because a label value holds a restricted alphabet: a
        # value carrying a dot or a colon is refused outright and the label is
        # simply not set, with nothing said about it. A second of resolution is
        # far finer than "which session was opened least recently" needs.
        stamp = int(now if now is not None else time.time())
        self._run("set", name, f"{self.TOUCHED_LABEL}={stamp}")
        self.invalidate()

    def exited(self, name: str) -> bool:
        """Whether the session is sitting on a finished process.

        zmx stamps the row itself when what it launched returns, so this is a
        fact rather than a reading of the output. The first attempt matched the
        completion marker in the scrollback and was wrong twice over: the shell
        echoes the command before running it, marker and all, so every session
        read as dead the moment it started — and the marker persists, so an old
        one would have condemned a session still working.
        """
        for row in self._rows():
            if row["name"] == name:
                return bool(row.get("ended"))
        return False

    def launched(self, name: str) -> tuple[Path | None, int | None]:
        for row in self._rows():
            if row["name"] == name:
                where = row.get("start_dir") or ""
                pid = row.get("pid") or ""
                return (Path(where) if where else None, int(pid) if pid.isdigit() else None)
        return (None, None)

    def silent_for(self, name: str) -> float | None:
        """Seconds since this session last printed anything.

        zmx has no equivalent of tmux's window-activity stamp, so it is measured
        rather than asked for: the length of the output is compared with what it
        was last time, and the answer is how long it has been the same. Parked on
        the session as a label because the backend is built fresh per call and
        has nowhere else to keep it.

        The first call on a session can only answer "just now", which is the safe
        direction: this decides whether a session may be evicted, so erring
        towards "busy" costs a little memory and erring the other way costs work.
        """
        size = len(self.text(name))
        now = time.time()
        seen = stamp = ""
        for row in self._rows():
            if row["name"] == name:
                seen = row.get(self.SEEN_LABEL, "")
                stamp = row.get(self.SEEN_AT_LABEL, "")
                break
        if seen == str(size) and stamp:
            try:
                return max(0.0, now - float(stamp))
            except ValueError:
                pass
        self._run("set", name, f"{self.SEEN_LABEL}={size}", f"{self.SEEN_AT_LABEL}={int(now)}")
        # The written labels are patched into the cached row rather than the
        # table being dropped. Dropping it made every session that had printed
        # since the last poll force the *next* session's read to re-list the
        # whole fleet, so a poll over a busy fleet spent one `list` per active
        # session on a table only these two labels had changed.
        self._remember_labels(name, {self.SEEN_LABEL: str(size), self.SEEN_AT_LABEL: str(int(now))})
        return 0.0

    def _remember_labels(self, name: str, labels: dict[str, str]) -> None:
        rows = self._rows_cache
        if rows is None:
            return
        for row in rows:
            if row.get("name") == name:
                row.update(labels)
                return

    # -- putting things in --------------------------------------------------

    def write(self, name: str, text: str) -> None:
        self._run("send", name, text)

    def submit(self, name: str) -> None:
        self._run("send", name, "\r")

    def paste(self, name: str, text: str) -> None:
        """Deliver text as one bracketed paste rather than as typing.

        The markers are written by hand because `send` is a raw pipe to the pty,
        which is exactly what makes this simple: under tmux the same thing needed
        a named buffer so a paste could not disturb the operator's own buffer
        stack, and there is no such stack here. Claude reads the markers to keep
        a multi-line paste as one message — sent as bare keystrokes, every
        newline in it would submit.
        """
        self._run("send", name, f"\x1b[200~{text}\x1b[201~")

    # -- reading it back ----------------------------------------------------

    @contextlib.contextmanager
    def batch(self):
        """Share one scrollback dump per session for the body of the block.

        Re-entrant, and the memo is dropped on the way out, so nothing outside
        a batch is ever answered from it. Per-session locks rather than one, so
        a pool walking the fleet dumps each session once without serialising on
        the others.
        """
        with self._batch_lock:
            self._batch_depth += 1
            if self._batch_depth == 1:
                self._text_batch = {}
        try:
            yield
        finally:
            with self._batch_lock:
                self._batch_depth -= 1
                if self._batch_depth == 0:
                    self._text_batch = None

    def text(self, name: str) -> str:
        batch = self._text_batch
        if batch is None:
            return self._run("history", name)
        with self._batch_lock:
            if name in batch:
                return batch[name]
        # Outside the lock: the dump is a subprocess, and holding the lock
        # across it would serialise the whole fleet on one session at a time.
        dumped = self._run("history", name)
        with self._batch_lock:
            if self._text_batch is not None:
                self._text_batch.setdefault(name, dumped)
        return dumped

    def screen(self, name: str) -> str:
        """The tail of the history, standing in for the visible screen.

        zmx draws no line between the two, and the caller only ever wants the
        row carrying the caret, so the last screenful is enough and asking for
        less would risk cutting the caret off.
        """
        rows = self.text(name).splitlines()
        return "\n".join(rows[-self.preferred_size()[1] :])

    # -- showing it to somebody ---------------------------------------------

    def attach_argv(self, name: str) -> list[str]:
        return [self.binary, "attach", name]

    # The argument is the protocol's, and these three take it without reading
    # it because there is genuinely nothing to do — which is the point of the
    # replacement rather than an oversight in it.
    def focus(self, name: str) -> bool:  # noqa: ARG002
        """Nothing to undo: a keystroke has nowhere else to go."""
        return False

    def view_state(self, name: str) -> tuple[bool, int]:  # noqa: ARG002
        """Always following. The browser owns the scrollback, so it knows."""
        return (False, 0)

    def copy_selection(self, name: str) -> None:
        """The selection is the browser's, and so is copying it."""

    # -- size ---------------------------------------------------------------

    # Where the browser's real terminal size is kept between board runs. tmux
    # holds this in a server option; zmx has no server-wide anything, so it is a
    # file in the board's own state directory.
    SIZE_FILE = "zmx-size.json"

    def _size_path(self) -> Path | None:
        try:
            return todos.state_dir() / self.SIZE_FILE
        except RuntimeError:
            # No state directory adopted — a test, or the board mid-startup.
            # Falling back is right: a remembered size is an optimisation, and
            # losing it costs one resize rather than correctness.
            return None

    def preferred_size(self) -> tuple[int, int]:
        """What the browser last said it was, so a session is born that width.

        This is the whole of the transcript problem, not a nicety. Claude
        hard-wraps what it prints to the width the pty reports, and a pty
        created at one width and corrected to another makes the program repaint
        its screen — into the scrollback, beside the differently-wrapped copy it
        replaced. This used to answer with a fixed fallback, so **every attach**
        created a pty at 230 columns and the browser's first fit immediately
        resized it: one repaint per open, and a history written at as many
        widths as the session had been opened. Measured on a real session:
        lines of 290, 518, 563 and 576 characters in one conversation.

        Born at the remembered size, the browser's fit matches and changes
        nothing, so the only resize left is the one that means something — the
        reader actually changing the shape of the window. That is exactly what
        tmux's `default-size` does, and its own comment says why: one repaint
        when the browser really changed shape, rather than one on every attach.
        """
        path = self._size_path()
        if path is not None:
            try:
                held = json.loads(path.read_text("utf-8"))
                cols, rows = int(held["cols"]), int(held["rows"])
                if cols > 0 and rows > 0:
                    return (cols, rows)
            except (OSError, ValueError, TypeError, KeyError):
                pass
        return sessions.FALLBACK_SIZE

    def remember_size(self, cols: int, rows: int) -> bool:
        """Record the browser's real size. Did it change?

        Answering False for an unchanged size is what keeps the write off the
        hot path: this is called on every resize the browser reports, and it
        reports one whenever a terminal is fitted.
        """
        if cols <= 0 or rows <= 0 or (cols, rows) == self.preferred_size():
            return False
        path = self._size_path()
        if path is None:
            return False
        try:
            tmp = path.with_suffix(".tmp")
            tmp.write_text(json.dumps({"cols": int(cols), "rows": int(rows)}), "utf-8")
            tmp.replace(path)
        except OSError:
            return False
        return True

    def pin_size(self, name: str, cols: int = 0, rows: int = 0) -> None:
        """Nothing to pin: a zmx session has no size of its own.

        The pty the board attaches with *is* the size the program sees, and
        `preferred_size` is what that pty is born at. There is no second size
        living in a daemon that an attach could disagree with, which is why
        this is genuinely empty rather than unimplemented."""


BACKENDS: dict[str, type] = {b.kind: b for b in (TmuxBackend, ZmxBackend)}


def current() -> SessionBackend:
    """The backend this board run is using.

    Built fresh rather than held as a module global, because every one of these
    is a handle to something outside this process and the board is threaded: a
    shared instance would only invite state that has to be locked. They are
    cheap, and the previous code constructed a `Tmux()` per call in exactly the
    same way.

    An unknown name falls back to the default rather than refusing to start. A
    board that will not open is a worse answer to a typo in an environment
    variable than a board that opens on tmux and says so.
    """
    wanted = os.environ.get(BACKEND_ENV, "").strip() or DEFAULT_BACKEND
    return BACKENDS.get(wanted, BACKENDS[DEFAULT_BACKEND])()


def stranded() -> dict[str, list[sessions.Session]]:
    """Sessions held by a backend this board is not using, by backend kind.

    A board that comes up on a different backend from the one before it
    starts with an empty pool and no view of what the previous one still
    holds. Those sessions are not listed, cannot be attached to from the page,
    and are never reaped, so they run on for as long as the machine does while
    the board reports a count smaller than the one the machine carries. This
    is the board finding out. Nothing here ends them: that is
    `reclaim_stranded`, on an explicit ask, because the operator's ruling is
    that the board never kills a session on its own initiative.

    A backend that is not installed, or that cannot answer, holds nothing as
    far as this board can tell, and is passed over rather than reported.
    """
    using = current().kind
    found: dict[str, list[sessions.Session]] = {}
    for kind, backend in BACKENDS.items():
        if kind == using:
            continue
        engine = backend()
        if not engine.available():
            continue
        try:
            held = engine.live()
        except (sessions.SessionError, OSError):
            continue
        if held:
            found[kind] = held
    return found


def reclaim_stranded() -> dict[str, list[str]]:
    """End every session `stranded` reports. Returns their names, by kind."""
    killed: dict[str, list[str]] = {}
    for kind, held in stranded().items():
        engine = BACKENDS[kind]()
        for session in held:
            engine.kill(session.name)
        killed[kind] = [session.name for session in held]
    return killed
