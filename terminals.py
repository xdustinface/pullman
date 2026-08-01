"""Pseudo-terminals, so a session can be driven from the page itself.

The board holds each pull request's Claude session in tmux. This is the other
half: a real PTY per session running `tmux attach`, with its output streamed to
the browser and keystrokes posted back. tmux stays the thing that owns the
session, so a browser tab closing detaches a client and changes nothing about
the work going on inside.

Why a PTY at all, rather than piping tmux's output: Claude draws a full-screen
interface, and a program only does that when it believes it is talking to a
terminal. Without a PTY it switches to line-buffered plain output, there is no
window size to report, and nothing renders.

Transport is server-sent events out and ordinary POSTs in, which needs nothing
outside the standard library. A WebSocket would be tidier in one direction and
require hand-rolling RFC 6455 framing in this process; on loopback the round
trip for a keystroke is not measurable against a person typing.
"""

from __future__ import annotations

import contextlib
import errno
import fcntl
import os
import pty
import select
import signal
import struct
import termios
import threading
import time

# Output is read in chunks this size. Large enough that a full-screen redraw
# arrives in a few reads, small enough that a keystroke's echo is not held back
# waiting for the buffer to fill.
READ_BYTES = 16384
# How long a terminal with no reader may sit before it is closed. A browser tab
# that goes away stops consuming its stream, and the PTY behind it would
# otherwise hold a tmux client attached for ever — which is visible as a phantom
# client resizing the session for a window nobody is looking at.
IDLE_TIMEOUT = 90.0


class Terminal:
    """One PTY attached to one tmux session.

    Output is drained by a reader thread into a bounded backlog. A client that
    connects mid-session gets the backlog first, so the screen is populated
    immediately rather than staying blank until the next redraw.
    """

    def __init__(self, name: str, argv: list[str], cwd: str | None = None) -> None:
        self.name = name
        self.lock = threading.Lock()
        self.buffer = bytearray()
        # How many bytes have been trimmed off the front. Readers hold an
        # absolute position in the output rather than an index into this
        # buffer, so trimming does not silently rewind them.
        self.dropped = 0
        self.closed = False
        self.touched = time.time()
        # The size this pty was last actually told, so an unchanged one costs
        # nothing. State lives on the terminal rather than the caller because it
        # is the pty the size belongs to: a fresh one is a fresh object, so a
        # reconnect re-announcing the same numbers is applied rather than
        # skipped, which is exactly the case that must not be deduplicated.
        self.size: tuple[int, int] | None = None
        self.pid, self.fd = pty.fork()
        if self.pid == 0:  # pragma: no cover - the child never returns
            try:
                if cwd:
                    os.chdir(cwd)
                # A terminal-shaped TERM, or Claude's rendering falls back to
                # something far plainer than what xterm.js can display.
                os.environ["TERM"] = "xterm-256color"
                os.execvp(argv[0], argv)
            finally:
                os._exit(1)
        # A fresh pty is 80x24 until a resize arrives, and with `window-size
        # latest` tmux follows this client immediately — so the attach starts
        # at the same generous size sessions default to, rather than yanking
        # the window down to a corner until the page's first fit lands.
        with contextlib.suppress(OSError):
            self.resize(50, 230)
        self.reader = threading.Thread(target=self._drain, daemon=True)
        self.reader.start()

    # -- lifecycle ---------------------------------------------------------

    def _drain(self) -> None:
        while not self.closed:
            try:
                ready, _, _ = select.select([self.fd], [], [], 0.4)
            except (OSError, ValueError):
                break
            if not ready:
                continue
            try:
                chunk = os.read(self.fd, READ_BYTES)
            except OSError as exc:
                # EIO is how a PTY reports that the far side has gone, which is
                # the normal end of a terminal rather than a fault.
                if exc.errno not in (errno.EIO, errno.EBADF):
                    continue
                break
            if not chunk:
                break
            with self.lock:
                self.buffer.extend(chunk)
                # Bounded: a build's output is unbounded and a backlog is only
                # ever used to paint a screen, so only the last screenful or so
                # is worth keeping.
                if len(self.buffer) > 256 * 1024:
                    trim = len(self.buffer) - 256 * 1024
                    del self.buffer[:trim]
                    self.dropped += trim
        self.closed = True

    def close(self) -> None:
        self.closed = True
        with contextlib.suppress(OSError):
            os.close(self.fd)
        with contextlib.suppress(OSError, ProcessLookupError):
            os.kill(self.pid, signal.SIGTERM)
        with contextlib.suppress(OSError, ChildProcessError):
            os.waitpid(self.pid, os.WNOHANG)

    @property
    def alive(self) -> bool:
        if self.closed:
            return False
        try:
            pid, _ = os.waitpid(self.pid, os.WNOHANG)
        except (OSError, ChildProcessError):
            return False
        return pid == 0

    # -- io ----------------------------------------------------------------

    def read_from(self, cursor: int | None) -> tuple[bytes, int]:
        """Everything after `cursor`, and the cursor to resume from.

        Deliberately not a destructive read. This terminal is shared — two tabs
        on one pull request, and briefly the outgoing and incoming stream either
        side of a page reload — and a read that consumed the buffer let whichever
        reader polled first take bytes the others then never saw. Each got a
        different subset of a redraw, so the screen painted with pieces missing:
        indistinguishable from a session that had lost what was typed into it.

        `None` starts at the oldest retained byte, so a tab that connects or
        reconnects repaints from the backlog rather than waiting for the far side
        to redraw of its own accord.
        """
        with self.lock:
            end = self.dropped + len(self.buffer)
            if cursor is None or cursor < self.dropped:
                cursor = self.dropped
            if cursor >= end:
                return b"", end
            return bytes(self.buffer[cursor - self.dropped :]), end

    def write(self, data: bytes) -> None:
        self.touched = time.time()
        with contextlib.suppress(OSError):
            os.write(self.fd, data)

    def resize(self, rows: int, cols: int) -> None:
        """Tell the PTY its window size.

        Without this the far side believes it is 80x24 whatever the browser is,
        and a full-screen interface draws to the wrong shape — which looks like a
        rendering bug and is really a missing ioctl.
        """
        rows = max(4, min(rows, 200))
        cols = max(20, min(cols, 500))
        # A resize is not free and not invisible: tmux resizes the window, and
        # whatever is running redraws its whole screen, which is what gets
        # written into the scrollback. Re-announcing a size the pty already has
        # buys nothing and leaves a duplicate screen in the history.
        if (rows, cols) == self.size:
            return
        self.size = (rows, cols)
        with contextlib.suppress(OSError):
            fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


class Terminals:
    """Every live PTY, keyed by tmux session name."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.live: dict[str, Terminal] = {}

    def get(self, name: str) -> Terminal | None:
        with self.lock:
            return self.live.get(name)

    def open(self, name: str, argv: list[str], cwd: str | None = None) -> Terminal:
        with self.lock:
            existing = self.live.get(name)
            if existing and existing.alive:
                existing.touched = time.time()
                return existing
            if existing:
                existing.close()
            term = Terminal(name, argv, cwd)
            self.live[name] = term
            return term

    def close(self, name: str) -> None:
        with self.lock:
            term = self.live.pop(name, None)
        if term:
            term.close()

    def sweep(self, timeout: float = IDLE_TIMEOUT) -> list[str]:
        """Close terminals whose reader has gone, and dead ones.

        Called from the poll the board is already doing, so an abandoned tab
        does not leave a tmux client attached indefinitely.
        """
        now = time.time()
        gone = []
        with self.lock:
            for name, term in list(self.live.items()):
                if not term.alive or now - term.touched > timeout:
                    self.live.pop(name, None)
                    gone.append(name)
                    term.close()
        return gone

    def close_all(self) -> None:
        with self.lock:
            terms = list(self.live.values())
            self.live.clear()
        for term in terms:
            term.close()
