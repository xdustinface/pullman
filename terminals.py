"""Pseudo-terminals, so a session can be driven from the page itself.

The board holds each pull request's Claude session in zmx. This is the other
half: a real PTY per session running `zmx attach`, with its output streamed to
the browser and keystrokes posted back. zmx stays the thing that owns the
session, so a browser tab closing detaches a client and changes nothing about
the work going on inside.

Why a PTY at all, rather than piping the session's output: Claude draws a
full-screen interface, and a program only does that when it believes it is
talking to a terminal. Without a PTY it switches to line-buffered plain output,
there is no window size to report, and nothing renders.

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
import re
import select
import shutil
import signal
import struct
import termios
import threading
import time

import cache

# Output is read in chunks this size. Large enough that a full-screen redraw
# arrives in a few reads, small enough that a keystroke's echo is not held back
# waiting for the buffer to fill.
READ_BYTES = 16384
# DECSET/DECRST: the private modes a program turns on and off in its terminal.
# The ones that matter here are the alternate screen (1049) and mouse reporting
# (1000/1002/1006), all of which a program usually sets once, at the top of
# the stream.
MODE_RE = re.compile(rb"\x1b\[\?([0-9;]+)([hl])")
# Enough of the previous chunk to re-join a mode escape that a read split down
# the middle. The longest of them is a handful of bytes, so this is generous.
MODE_SCAN_OVERLAP = 64
# How much output one terminal keeps for a reader that attaches to it.
#
# This used to be a screenful and a bit, because the reader scrolled the
# session's own history and the backlog only had to paint the first frame. With
# the scrollback in the browser it is the other way round: on a fresh attach
# this buffer *is* the whole of the reader's history, and everything older than
# it is gone for good. So it is sized as history rather than as a repaint —
# roughly ten thousand lines, against the thirteen hundred a screenful bought.
#
# It bounds a terminal NOBODY is reading. A connected reader's unread bytes are
# never trimmed (up to the runaway cap below): trimming them was how whole
# passages vanished from the middle of a transcript. Claude streams a message by
# repainting it, so a tall block is hundreds of kilobytes a second of terminal
# bytes; when the browser stalled for a few seconds — an occluded window, a
# machine at load 190 — the drain thread crossed this bound and cut the front
# off, which was exactly the bytes the reader had not consumed yet. The earliest
# of those are the top rows of the streaming block, emitted once when they
# scrolled out of the repaint region and never again, so the reader came back to
# a message whose tail rendered perfectly and whose head no longer existed.
BACKLOG_BYTES = 2 * 1024 * 1024
# The ceiling a lagging reader can hold the buffer open to. Without one, a
# reader that connects and then never consumes — a wedged renderer, a client
# that stopped reading without the socket closing — grows the buffer without
# bound. Past this the trim proceeds over the reader, and the stream tells it
# so, which turns a silent hole into a labelled seam.
RUNAWAY_BACKLOG_BYTES = 64 * 1024 * 1024
# How long a reader's position is honoured after its stream ends.
#
# A reader is registered per HTTP stream, so a browser re-establishing its event
# source has *no* stream for a moment — and with no reader registered the trim
# below lost its floor entirely and ran over the bytes that were in flight. The
# reconnecting reader then came back, was fast-forwarded to whatever survived,
# and painted a contiguous hole into the middle of the transcript with nothing
# to say so. That is the same loss the floor was added to prevent, through the
# one window the floor did not cover.
#
# Generous on purpose: holding two megabytes for half a minute costs nothing,
# and the alternative is silently discarding what somebody is mid-way through
# reading. A reader that never comes back is bounded by the runaway cap exactly
# as a connected one is.
READER_GRACE_SECONDS = 30.0
# A byte-exact copy of everything each stream hands its reader, under
# `<tmp>/ops-board-<uid>/trace/`. `PATCHLY_BOARD_TRACE=1` turns it on.
#
# This exists because five rounds of "the transcript is cut off" were each
# diagnosed by reading code and reasoning about which hop could plausibly lose
# bytes. Every one of them found a real fault, and none of them was the one that
# mattered, because nothing anywhere records what was actually delivered. With a
# trace the question stops being an argument: search it for the missing text —
# present means the reader was sent it and the page lost it, absent means it
# never got that far, and the session's own history says whether the board ever
# had it to send.
#
# Off by default: it keeps everything a session prints, including any secret
# echoed to a terminal, so it is only collected when someone asks for it.
TRACE_ENABLED = os.environ.get("PATCHLY_BOARD_TRACE") == "1"
# What one session may keep, and how long any of it lives.
#
# A rolling pair rather than one growing file: the reader notices a gap within
# minutes, so recent bytes are the ones worth having, and a cap that simply
# stopped writing would go quiet exactly when a long-running session finally
# misbehaved. Two files bound a session at twice this and always retain at least
# the most recent one's worth.
#
# Terminal output is mostly repaint, so this is far more than the text it
# carries — which is why it is capped at all.
TRACE_MAX_BYTES = 16 * 1024 * 1024
# Traces outlive the board so a fault noticed after a restart is still readable,
# but not indefinitely: anything this old belongs to a session nobody is going to
# ask about now.
TRACE_MAX_AGE = 2 * 24 * 60 * 60.0
# How often a wall-clock stamp is written beside the trace, as `HH:MM:SS <byte>`
# lines in `<session>.idx`.
#
# The trace is a byte stream with no time in it, and the page's own loss reports
# are stamped, so the two could not be lined up: answering "were these bytes
# re-delivered afterwards" meant hunting for repeated blocks by hand, which is a
# guess dressed as evidence. One line a second indexes a 16 MB trace in a few
# hundred lines and makes that a lookup.
TRACE_STAMP_SECONDS = 1.0
# The board's own copy of everything a session has ever printed, under
# `<tmp>/ops-board-<uid>/transcript/<session>.log`.
#
# This exists because the terminal could only ever show what the *session* still
# held. A board terminal is a pty attached to the session, and an attach replays
# the session's scrollback — so once that scrollback has rolled, or the pty has
# been reclaimed while the session sat idle and re-attached later, the earlier
# transcript is gone before the board is ever asked for it. Measured on a real
# report: the board had delivered 209 KB over six hours and the session held the
# last 22 KB, and the terminal showed exactly that 22 KB. Nothing was being lost
# in transit; there was nothing left to replay.
#
# So the board keeps its own, appended as the pty is drained — once, at the
# source, rather than per reader, so two tabs cannot write the same bytes twice.
# It is per session name and survives the pty being replaced, which is the whole
# point: that is the boundary the reader kept losing their history across.
TRANSCRIPT_MAX_BYTES = 32 * 1024 * 1024
# Erase-display, in every spelling: `ESC[J`, `ESC[0J`, `ESC[1J`, `ESC[2J`,
# `ESC[3J`. Stripped from a *replayed* transcript and nowhere else — see
# `Terminal._replayable`, which is where the reason lives.
_ERASE_DISPLAY = re.compile(rb"\x1b\[[0-3]?J")
# Counts pty instances in this process, so a resume cursor can be checked against
# the buffer it was measured in. Restarting the board restarts the count, which is
# correct: those buffers are gone too.
_EPOCH = 0
# The mouse-reporting modes, which a program turns on to be sent clicks and
# drags. Honouring them is what stops a drag selecting text, because the drag is
# delivered to the program instead of to the browser's own selection.
MOUSE_MODES = frozenset({b"1000", b"1001", b"1002", b"1003", b"1005", b"1006", b"1015", b"1016"})
# A fragment at the very end of a chunk that could still grow into one of those
# escapes. It is held back rather than passed on, since a request split down the
# middle by a read boundary is one that would otherwise slip through — which is
# what made this fail intermittently rather than never.
PARTIAL_MODE_RE = re.compile(rb"\x1b(?:\[\??[0-9;]*)?\Z")
# The narrower question `_flush_held` asks: could this fragment still become a
# *private*-mode request specifically? Private modes are the ones written
# `ESC [ ? <params>`, so a fragment that already carries parameters without a
# `?` (`ESC [ 3 8 ; 5`, the start of an SGR colour) never can, while a bare
# `ESC`, an `ESC [`, or anything after the `?` still might.
#
# This is what a released fragment is tested against, because releasing one that
# could still complete is how mouse reporting reached the reader switched on:
# the two halves are filtered separately, neither looks like a mode request on
# its own, and the escape reassembles downstream with its mouse parameter
# intact.
MOUSE_PREFIX_RE = re.compile(rb"\x1b(?:\[(?:\?[0-9;]*)?)?\Z")
# Past this a fragment is not an unfinished mode escape, whatever it looks like,
# so holding it back would be holding real output back for ever.
MAX_HELD_MODE = 24
# How long a held fragment waits for the rest of its escape before it is passed
# on anyway. A real split is one burst cut by a read boundary, so the halves are
# microseconds apart; this is far longer than that and still far shorter than
# anyone would notice a trailing fragment being late. Releasing on the first
# idle poll instead would defeat the holding entirely whenever the two halves
# happened to straddle one.
HELD_MODE_GRACE = 1.0
# How long a terminal with no reader may sit before it is closed. A browser tab
# that goes away stops consuming its stream, and the PTY behind it would
# otherwise hold a zmx client attached for ever — which is visible as a phantom
# client resizing the session for a window nobody is looking at.
IDLE_TIMEOUT = 90.0
# How long a closed terminal's program gets to exit before it is killed. Closing
# the pty hangs it up, which ends it in milliseconds; this only bounds one that
# ignores both the hangup and the SIGTERM.
REAP_GRACE = 2.0


def _clamped(rows: int, cols: int) -> tuple[int, int]:
    """A window size bounded to what a terminal can sensibly be told.

    One implementation, because the size is applied in two places — the child
    sets it before `execvp` and `resize` sets it afterwards — and a clamp that
    disagreed between them would make the recorded size differ from the applied
    one, which is exactly what `resize`'s dedupe reads.
    """
    return (max(4, min(rows, 200)), max(20, min(cols, 500)))


def _without_mouse_modes(match: re.Match[bytes]) -> bytes:
    """One DECSET/DECRST escape with its mouse modes removed.

    Rebuilt rather than dropped whole, because one escape can carry several
    modes and the others are none of this filter's business: `\\x1b[?1049;1000h`
    asks for the alternate screen as well, and swallowing that would leave the
    reader painting a full-screen interface into the scrollback.
    """
    kept = [mode for mode in match.group(1).split(b";") if mode not in MOUSE_MODES]
    if not kept:
        return b""
    return b"\x1b[?" + b";".join(kept) + match.group(2)


class Terminal:
    """One PTY attached to one session.

    Output is drained by a reader thread into a bounded backlog. A client that
    connects mid-session gets the backlog first, so the screen is populated
    immediately rather than staying blank until the next redraw.
    """

    def __init__(
        self,
        name: str,
        argv: list[str],
        cwd: str | None = None,
        size: tuple[int, int] = (50, 230),
        strip_mouse: bool = False,
    ) -> None:
        self.name = name
        # Whether to take the mouse-reporting requests out of the stream. It is
        # the caller's call because it depends on what is on the far side: where
        # something between the program and this pty needs the reader's mouse
        # events for its own scrolling, stripping them breaks scrolling; where
        # the program is talking directly, the requests are its own and
        # honouring them costs the reader text selection instead.
        self.strip_mouse = strip_mouse
        self.lock = threading.Lock()
        self.buffer = bytearray()
        # How many bytes have been trimmed off the front. Readers hold an
        # absolute position in the output rather than an index into this
        # buffer, so trimming does not silently rewind them.
        self.dropped = 0
        # Each connected reader's position, so the trim can stay behind the
        # slowest of them. The registration is what makes "nobody is reading"
        # and "somebody is reading slowly" different states — before it they
        # trimmed identically, and a reader stalled for a few seconds under
        # machine load had its unread bytes cut out from under it.
        self.readers: dict[int, int] = {}
        # Positions of readers whose stream has ended, kept briefly so a browser
        # reconnecting does not lose the bytes it had not reached yet.
        self.parked: dict[int, tuple[int, float]] = {}
        self._reader_seq = 0
        # When the trace was last stamped with the wall clock.
        self.traced_at = 0.0
        # How much transcript this session had before this pty opened. Everything
        # below it belongs to an earlier attach, so it is exactly the part the
        # live stream can never replay — which makes it exactly what a mounting
        # terminal has to be given to be whole.
        self.transcript_base = self._transcript_size()
        # Every private terminal mode seen going past, and whether it was last
        # set or reset. Kept apart from the backlog because it has to outlive
        # it: a program announces the alternate screen and mouse reporting
        # once, in the first kilobyte or so of the pty's life, and trimming
        # eventually throws that away. A browser attaching after the trim would
        # otherwise be a terminal nobody had told which modes it is in.
        self.modes: dict[bytes, bytes] = {}
        # The tail of the last chunk, re-scanned with the next one so an escape
        # split across a read is still seen. Recording a mode twice is harmless
        # (the second says what the first did), which is what makes the overlap
        # safe to scan rather than something that has to be tracked exactly.
        self.mode_tail = b""
        # The same idea for the filter above, kept separate because this one
        # holds bytes back from the reader rather than only re-scanning them: a
        # fragment here has not been passed on yet, and `_flush_held` is what
        # guarantees it eventually is.
        self.mouse_tail = b""
        # When that fragment was held, so the grace above is measured from it.
        self.mouse_tail_at = 0.0
        # Whether the far side asked to be sent mouse events, recorded as the
        # request is filtered out. False until it does, which is the safe way
        # round: a wheel event delivered to a program not expecting one arrives
        # as text and types into the prompt.
        self.wants_mouse = False
        self.closed = False
        self.touched = time.time()
        # Which pty a resume cursor belongs to.
        #
        # A cursor is a byte offset into *this* terminal's buffer and means
        # nothing in another's. Without a token to check it against, a browser
        # reconnecting across a new pty — a board restart, a terminal re-created
        # for any reason — hands back an offset from the old one, which is far
        # past the end of the new buffer and is silently taken as "already up to
        # date". The reader then resumes at the live edge and everything the new
        # terminal held is skipped: a hole, with its own earlier scrollback still
        # above it and new output arriving below.
        global _EPOCH  # noqa: PLW0603 - one counter for the process
        _EPOCH += 1
        self.epoch = f"{_EPOCH:x}"
        # The size this pty was last actually told, so an unchanged one costs
        # nothing. State lives on the terminal rather than the caller because it
        # is the pty the size belongs to: a fresh one is a fresh object, so a
        # reconnect re-announcing the same numbers is applied rather than
        # skipped, which is exactly the case that must not be deduplicated.
        self.size: tuple[int, int] | None = None
        self.reaped = False
        self._reap_lock = threading.RLock()
        # Everything the child needs is worked out here, since the child may run
        # nothing that takes a lock. A lock another server thread held at the fork
        # stays held in the child for good. `os.execvp` takes one: it searches PATH
        # inside `warnings.catch_warnings()`, as every `subprocess` call does, so a
        # fork beside one left the child stuck and the session's pane empty.
        program = shutil.which(argv[0]) or argv[0]
        # A terminal-shaped TERM, or Claude's rendering falls back to something
        # far plainer than what xterm.js can display.
        env = {**os.environ, "TERM": "xterm-256color"}
        winsize = struct.pack("HHHH", *_clamped(*size), 0, 0)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:  # pragma: no cover - the child never returns
            try:
                if cwd:
                    os.chdir(cwd)
                # The size goes on before the program does, from inside the
                # child, against its own controlling terminal.
                #
                # Setting it from the parent instead is a race it loses about as
                # often as it wins: `pty.fork` returns in both processes at once,
                # so the child can reach `execvp` and the program can read its
                # window size before the parent's ioctl lands. A fresh pty is
                # 80x24, so what the program reads is 24 rows — it hydrates the
                # whole transcript into a 24-row terminal, and everything that
                # scrolls past during that hydration is gone from the reader's
                # scrollback before the real size arrives. That is a contiguous
                # hole in the middle of the transcript, with text intact either
                # side of it, varying run to run because it is a race.
                #
                # Here there is no race at all: this runs before `execvp`, so
                # there is no program yet to read the wrong answer.
                with contextlib.suppress(OSError):
                    fcntl.ioctl(0, termios.TIOCSWINSZ, winsize)
                os.execve(program, argv, env)
            finally:
                os._exit(1)
        # Recorded rather than re-applied: the child already set exactly this, so
        # issuing it again from here would be the redundant resize `resize`
        # exists to dedupe — and on a multiplexer a resize is a full redraw
        # written into the scrollback beside the copy it replaced.
        self.size = _clamped(*size)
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
                self._flush_held()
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
                if self.strip_mouse:
                    chunk = self._strip_mouse_reporting(chunk)
                    if not chunk:
                        continue
                self._note_modes(chunk)
                self._transcribe(chunk)
                self.buffer.extend(chunk)
                # Bounded: a build's output is unbounded, and what is dropped
                # off the front is history the reader can no longer reach. But
                # never past a connected reader's position — those bytes are not
                # history, they are output in flight, and cutting them left a
                # contiguous hole mid-transcript whenever the browser fell a few
                # seconds behind a streaming repaint. Only past the runaway cap
                # does the trim proceed over a reader, and `read_from` is what
                # then reports the skip.
                if len(self.buffer) > BACKLOG_BYTES:
                    trim = len(self.buffer) - BACKLOG_BYTES
                    floor = self._floor()
                    if floor is not None:
                        trim = min(trim, max(0, floor - self.dropped))
                        if len(self.buffer) > RUNAWAY_BACKLOG_BYTES:
                            trim = len(self.buffer) - BACKLOG_BYTES
                    if trim:
                        del self.buffer[:trim]
                        self.dropped += trim
        self.closed = True
        # Closed by this thread, the only one that reads it. Closed by `close`, the
        # number was free while this loop could still poll it, so a pty opened next
        # could get it and lose its first output to this reader.
        with contextlib.suppress(OSError):
            os.close(self.fd)

    def _strip_mouse_reporting(self, chunk: bytes) -> bytes:
        """`chunk` with the mouse-reporting requests taken out.

        Called under the lock, from the reader thread only.

        Anything that could still become such a request is held back until the
        rest of it arrives, so an escape that a read boundary cut in half is
        filtered rather than passed through in two harmless-looking pieces.
        """
        data = self.mouse_tail + chunk
        self.mouse_tail = b""
        partial = PARTIAL_MODE_RE.search(data)
        if partial and len(data) - partial.start() <= MAX_HELD_MODE:
            self.mouse_tail = data[partial.start() :]
            self.mouse_tail_at = time.time()
            data = data[: partial.start()]
        # Remembered on the way past, because this is the only place the answer
        # exists: the request is about to be taken out, and `_note_modes` reads
        # what is left. What it buys is the wheel — a program that asked to be
        # sent mouse events understands one, so the reader's wheel can be
        # delivered as the wheel it is rather than as the page key that is the
        # only other thing a terminal can be told to scroll by.
        for match in MODE_RE.finditer(data):
            if not MOUSE_MODES.intersection(match.group(1).split(b";")):
                continue
            self.wants_mouse = match.group(2) == b"h"
        return MODE_RE.sub(_without_mouse_modes, data)

    def _flush_held(self) -> None:
        """Let go of a fragment kept back waiting for the rest of an escape.

        Held bytes are only ever a guess that more is coming. When it does not
        — the program said its piece and went quiet — that fragment still has
        to reach the reader, or the tail of the output is swallowed for as long
        as the session stays silent. Called on an idle poll, so the wait is
        bounded by this side rather than by the far side.

        Except for one fragment, which is held however long the silence lasts:
        the one that could still become a private-mode request. Releasing that
        one defeats the whole filter. The halves are filtered independently, so
        neither `ESC [ ? 1 0 4 9 ; 1 0 0 0` nor the `h` that finishes it looks
        like a mode request on its own, and the escape reassembles in the
        reader with its mouse parameter still in it — which turns mouse
        reporting on in a terminal the board deliberately keeps it off in, and
        costs the reader the wheel and text selection both.

        Holding it costs nothing to read. A held fragment is never printable
        text: `PARTIAL_MODE_RE` matches an `ESC` and then only `[`, `?`, digits
        and semicolons, so what is withheld is an incomplete escape, which
        renders as nothing whether it arrives or not. Trading a few invisible
        bytes for the wheel is the right way round.
        """
        with self.lock:
            if not self.mouse_tail or time.time() - self.mouse_tail_at < HELD_MODE_GRACE:
                return
            if MOUSE_PREFIX_RE.search(self.mouse_tail):
                return
            held, self.mouse_tail = self.mouse_tail, b""
            self._note_modes(held)
            self.buffer.extend(held)

    def _note_modes(self, chunk: bytes) -> None:
        """Record the private modes this chunk sets or resets.

        Called under the lock, from the reader thread only.
        """
        data = self.mode_tail + chunk
        for params, action in MODE_RE.findall(data):
            # One escape can carry several modes (`\x1b[?1000;1006h`), and each
            # is its own switch.
            for mode in params.split(b";"):
                if mode:
                    self.modes[mode] = action
        self.mode_tail = data[-MODE_SCAN_OVERLAP:]

    def _mode_preamble(self) -> bytes:
        """The escapes that put a fresh reader's terminal into the current modes.

        In the order the modes were first seen, which is the order the far side
        chose: the alternate screen comes before what is drawn into it.
        """
        return b"".join(b"\x1b[?" + mode + action for mode, action in self.modes.items())

    def close(self) -> None:
        # The reader thread closes the pty once it sees this.
        self.closed = True
        self._signal(signal.SIGTERM)
        # Waited on from a thread because the program is still on its way out
        # when the signal returns, so a wait here finds nothing to collect, and
        # an uncollected child stays in the process table as a zombie for the
        # life of the board. Blocking here instead would hold the `Terminals`
        # lock that `sweep` and `open` call this under.
        threading.Thread(target=self._reap_after_close, daemon=True).start()

    def _reap_after_close(self) -> None:
        deadline = time.monotonic() + REAP_GRACE
        while not self._reap(os.WNOHANG):
            if time.monotonic() >= deadline:
                self._signal(signal.SIGKILL)
                self._reap(0)
                return
            time.sleep(0.05)

    def _reap(self, flags: int) -> bool:
        """Collect the program's exit status. True once it has been collected."""
        with self._reap_lock:
            if not self.reaped:
                try:
                    pid, _ = os.waitpid(self.pid, flags)
                except OSError:
                    pid = self.pid
                self.reaped = pid != 0
            return self.reaped

    def _signal(self, sig: int) -> None:
        # Only while uncollected: until then the pid is still this child's, and
        # once collected it is free for the system to hand to any process.
        with self._reap_lock:
            if not self._reap(os.WNOHANG):
                with contextlib.suppress(ProcessLookupError):
                    os.kill(self.pid, sig)

    @property
    def alive(self) -> bool:
        if self.closed:
            return False
        return not self._reap(os.WNOHANG)

    # -- io ----------------------------------------------------------------

    def register_reader(self, cursor: int | None = None) -> int:
        """Announce a reader, so the trim stays behind its position.

        Registered at the oldest retained byte, which is where a fresh reader's
        first read starts anyway — registering at the live end instead would
        leave the backlog it is about to consume unprotected for exactly the
        window it is being consumed in.

        A reader resuming a stream it already had passes the position it reached,
        so the bytes it has not seen are held from the moment it returns rather
        than from wherever the trim had got to meanwhile.
        """
        with self.lock:
            self._reader_seq += 1
            rid = self._reader_seq
            at = self.dropped if cursor is None else max(self.dropped, cursor)
            self.readers[rid] = at
            return rid

    @property
    def has_readers(self) -> bool:
        """Whether anybody is attached, or on their way back.

        Parked positions count: a reader mid-reconnect is somebody watching, and
        sweeping the terminal in that window would take the pty out from under
        them just as surely as sweeping it while they were connected.
        """
        with self.lock:
            cutoff = time.time() - READER_GRACE_SECONDS
            return bool(self.readers) or any(when >= cutoff for _, when in self.parked.values())

    def resume_cursor(self, header: str | None) -> int | None:
        """The offset in a `Last-Event-ID`, if it was measured in this pty.

        Anything else is `None`, meaning start from the oldest byte still held: a
        repaint costs a moment, where believing a foreign offset costs whatever
        sat between it and the live edge, silently.
        """
        epoch, _, offset = (header or "").partition(":")
        if epoch != self.epoch or not offset.isdigit():
            return None
        return int(offset)

    def update_reader(self, rid: int, cursor: int) -> None:
        with self.lock:
            if rid in self.readers:
                self.readers[rid] = cursor
            # Being read is activity. Without this the only things that counted
            # were typing and connecting, so a terminal somebody was watching
            # read as abandoned the whole time it was busiest.
            self.touched = time.time()

    def drop_reader(self, rid: int) -> None:
        """Withdraw a reader, parking its position for a grace period.

        Has to be certain: a reader that disconnects without this pins the
        buffer until the runaway cap, so the caller holds it in a `finally`.

        Parked rather than forgotten, because a browser re-establishing its event
        source passes through here on the way — and dropping the floor outright
        for that window is what let the trim run over the bytes in flight and put
        a silent hole in the middle of the transcript. The position is honoured
        for `READER_GRACE_SECONDS` more, which covers a reconnect and expires on
        its own for a tab that has genuinely gone.
        """
        with self.lock:
            at = self.readers.pop(rid, None)
            if at is not None:
                self.parked[rid] = (at, time.time())

    def _floor(self) -> int | None:
        """The oldest position any reader still needs, live or reconnecting.

        Called under the lock.
        """
        cutoff = time.time() - READER_GRACE_SECONDS
        for rid, (_, when) in list(self.parked.items()):
            if when < cutoff:
                del self.parked[rid]
        held = list(self.readers.values()) + [at for at, _ in self.parked.values()]
        return min(held) if held else None

    def _transcript_path(self):
        return cache.cache_dir("transcript") / f"{self.name}.log"

    def _transcript_size(self) -> int:
        try:
            return self._transcript_path().stat().st_size
        except OSError:
            return 0

    def _transcribe(self, chunk: bytes) -> None:
        """Append to the board's own copy of this session's output.

        Called from the drain thread, under the lock, once per chunk read from
        the pty — never per reader, so two tabs cannot write the same bytes
        twice and the file stays a linear transcript.

        Never allowed to fail loudly: a full disk costs the history and nothing
        else, which is the same bargain the trace makes.
        """
        with contextlib.suppress(OSError):
            path = self._transcript_path()
            if path.exists() and path.stat().st_size + len(chunk) > TRANSCRIPT_MAX_BYTES:
                # Rolled rather than grown without bound. The base recorded at
                # open is an offset into the file that just moved, so it is
                # re-read: serving from a stale one would hand the reader the
                # wrong half of their own history.
                path.replace(path.with_suffix(".1.log"))
                self.transcript_base = 0
            with path.open("ab") as fh:
                fh.write(chunk)

    @staticmethod
    def _replayable(data: bytes) -> bytes:
        """History with the sequences that would erase it on the way in removed.

        The one that actually loses the reader's history, and it survived every
        earlier fix because those were all about *which bytes to send*. The bytes
        were always arriving. `ESC[<n>J` erases the display, and Claude's
        full-screen UI emits it on every repaint — so writing a raw transcript
        into the terminal replays each of those clears and wipes everything
        written above it. The reader is left with whatever followed the last one.

        Measured on the live converge session in the report: 311 KB served, 1697
        lines in it, 10 erase-display sequences, the last at byte 175573 — and
        427 lines left on screen. Three quarters of the history destroyed by the
        replay itself, with the server, the endpoint and the page all correct.

        Only the erase is dropped, and only here. Cursor motion is left alone
        (measured: removing it recovers not one extra line, and turns the UI's
        in-place counter updates into stray fragments), and the live stream is
        untouched — a clear arriving in real time means the session really did
        clear its screen, which is the reader's own terminal behaving normally.
        The cost is that a repaint appends instead of overwriting, so some frames
        repeat. Repetition is recoverable by scrolling; erasure is not.
        """
        return _ERASE_DISPLAY.sub(b"", data)

    def history_before_this_pty(self) -> bytes:
        """Everything this session printed that the live stream cannot replay.

        The boundary is where the stream's backlog actually begins, which is
        **not** where this pty opened. The stream replays `self.buffer`, and
        that buffer is trimmed to `BACKLOG_BYTES` as the session runs — so a pty
        that has outlived its own 2 MB backlog has dropped bytes off the front,
        and those bytes were printed *after* `transcript_base`.

        Bounding this at `transcript_base` alone therefore left the range
        `[transcript_base, transcript_base + dropped)` served by nothing at all:
        past the end of what history would hand over, and off the front of what
        the stream still holds. It is in the transcript file the whole time,
        which is why this reads as history being cut off on a session that has
        plainly printed more than the board is showing. Measured on a live work
        session: a 2.59 MB transcript against a 2 MB backlog, so ~590 KB of the
        middle was unreachable.

        `dropped` is added instead, which is the same rule stated correctly:
        hand over everything up to the first byte the stream will send, so the
        reader gets each byte exactly once and no byte not at all.
        """
        with self.lock:
            upto = self.transcript_base + self.dropped
        if upto <= 0:
            return b""
        with contextlib.suppress(OSError), self._transcript_path().open("rb") as fh:
            return self._replayable(fh.read(upto))
        return b""

    def trace(self, chunk: bytes) -> None:
        """Record what a reader was handed.

        Appended per session rather than per stream, so a reconnect continues the
        same file: the gap being chased is usually *at* a reconnect, and splitting
        the evidence across two files at exactly that point would hide it.

        Never allowed to fail loudly. This is diagnostics for a fault in the very
        path it is watching, so a full disk or an unwritable directory must cost
        the evidence and nothing else.
        """
        if not TRACE_ENABLED or not chunk:
            return
        with contextlib.suppress(OSError):
            path = cache.cache_dir("trace") / f"{self.name}.bin"
            index = path.with_suffix(".idx")
            if path.exists() and path.stat().st_size + len(chunk) > TRACE_MAX_BYTES:
                # The older half is dropped whole rather than trimmed from the
                # front, which a file cannot do cheaply. What survives is always
                # at least one file's worth of the most recent output.
                path.replace(path.with_suffix(".1.bin"))
                # Rolled with it, or its offsets would point into a file that is
                # no longer the one they were measured in — an index that lies
                # is worse than none, since it reads as an answer.
                if index.exists():
                    index.replace(path.with_suffix(".1.idx"))
                self.traced_at = 0.0
            with path.open("ab") as fh:
                fh.write(chunk)
                end = fh.tell()
            now = time.time()
            if now - self.traced_at >= TRACE_STAMP_SECONDS:
                self.traced_at = now
                with index.open("a", encoding="utf-8") as fh:
                    fh.write(f"{time.strftime('%H:%M:%S', time.localtime(now))} {end}\n")

    def note(self, text: str) -> None:
        """Record something the *reader* did with what it was sent.

        The byte trace proves what left the server, which is only half an
        answer: a gap can just as easily be the page throwing bytes away after
        they arrived, and until now nothing on that side said so. Kept beside the
        trace and stamped, so the two read together.
        """
        if not TRACE_ENABLED or not text:
            return
        with contextlib.suppress(OSError):
            path = cache.cache_dir("trace") / f"{self.name}.client.log"
            stamp = time.strftime("%H:%M:%S")
            with path.open("a") as fh:
                fh.write(f"{stamp} {text}\n")

    @staticmethod
    def prune_traces(now: float) -> None:
        """Drop traces nobody is going to ask about.

        Called from the same sweep that reaps terminals, so an idle board with a
        long-dead session does not keep its output for ever.
        """
        if not TRACE_ENABLED:
            return
        with contextlib.suppress(OSError):
            for pattern in ("*.bin", "*.idx", "*.client.log"):
                for path in cache.cache_dir("trace").glob(pattern):
                    with contextlib.suppress(OSError):
                        if now - path.stat().st_mtime > TRACE_MAX_AGE:
                            path.unlink()

    def live_edge(self) -> int:
        """The position a reader starts at to receive only what happens next.

        The whole backlog is skipped, which is the point. A terminal handed the
        session's own rendered scrollback does not want that scrollback painted
        again as raw bytes — those bytes are screen paints, and replaying them
        re-runs every clear and every absolute cursor move in them, either
        erasing what is above or landing on top of it.
        """
        with self.lock:
            return self.dropped + len(self.buffer)

    def frame_edge(self) -> int:
        """The position the last full screen paint begins at, or the live edge.

        Where a reader with its own scrollback should actually start. The live
        edge alone left an idle session *blank*: nothing paints until the
        program next speaks, and a Claude sitting at its prompt speaks only
        when spoken to — so the reader got their transcript, a divider, and
        empty space where the input box should be. Starting at the last
        `ESC[2J` replays exactly one clean repaint, the current screen, and
        nothing of the history behind it. It also lands on a frame boundary,
        so the stream never begins mid-escape.
        """
        with self.lock:
            at = bytes(self.buffer).rfind(b"\x1b[2J")
            if at < 0:
                return self.dropped + len(self.buffer)
            return self.dropped + at

    def on_alternate_screen(self, wait: float = 0.0) -> bool:
        """Whether the far side draws on the alternate screen, waiting to know.

        The mode rides the attach's first bytes — the alternate screen is
        entered before anything is drawn into it — so a short wait answers for
        a freshly opened terminal, where reading the modes immediately always
        said no: the asking request runs before the reader thread has seen a
        byte. Output arriving without the mode settles it the other way, so
        the wait is only paid in full against a session printing nothing,
        which is then read as classic — the answer that serves a record
        rather than the one that withholds it.
        """
        deadline = time.monotonic() + wait
        while True:
            mode = self.modes.get(b"1049")
            if mode is not None:
                return mode == b"h"
            # A paint has landed and said nothing about the alternate screen:
            # a classic-renderer session.
            if self.live_edge() > 2048:
                return False
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.02)

    def replay_tail(self) -> bytes:
        """The bytes a reader starting at `frame_edge` is about to be replayed.

        The same span as content rather than as a position. On a long-viewed
        session the last full paint sits well behind the visible screen, and
        everything painted since is replayed with it — so a record served
        above the stream has to know all of it, not just the final screenful,
        to stop where the replay starts repeating it. Empty when no full paint
        is buffered, because the stream then starts at the live edge and
        replays nothing.
        """
        with self.lock:
            data = bytes(self.buffer)
        at = data.rfind(b"\x1b[2J")
        return data[at:] if at >= 0 else b""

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

        A reader that starts past the front is handed the current terminal modes
        first. The backlog is a window on the output, not the whole of it, and
        the escapes that turn on the alternate screen and mouse reporting were
        sent once at the very beginning — so once anything has been trimmed, the
        backlog alone describes a terminal in the wrong modes.
        """
        with self.lock:
            end = self.dropped + len(self.buffer)
            preamble = self._mode_preamble() if self.dropped else b""
            if cursor is None or cursor < self.dropped:
                cursor = self.dropped
            else:
                # Mid-stream: this reader was there for the real escapes.
                preamble = b""
            if cursor >= end:
                return preamble, end
            return preamble + bytes(self.buffer[cursor - self.dropped :]), end

    def write(self, data: bytes) -> None:
        self.touched = time.time()
        if self.closed:
            return
        with contextlib.suppress(OSError):
            os.write(self.fd, data)

    def resize(self, rows: int, cols: int) -> None:
        """Tell the PTY its window size.

        Without this the far side believes it is 80x24 whatever the browser is,
        and a full-screen interface draws to the wrong shape — which looks like a
        rendering bug and is really a missing ioctl.
        """
        rows, cols = _clamped(rows, cols)
        # A resize is not free and not invisible: whatever is running redraws
        # its whole screen, which is what gets written into the scrollback.
        # Re-announcing a size the pty already has buys nothing and leaves a
        # duplicate screen in the history.
        if (rows, cols) == self.size or self.closed:
            return
        self.size = (rows, cols)
        with contextlib.suppress(OSError):
            fcntl.ioctl(self.fd, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))


class Terminals:
    """Every live PTY, keyed by session name."""

    def __init__(self) -> None:
        self.lock = threading.Lock()
        self.live: dict[str, Terminal] = {}

    def get(self, name: str) -> Terminal | None:
        with self.lock:
            return self.live.get(name)

    def open(
        self,
        name: str,
        argv: list[str],
        cwd: str | None = None,
        size: tuple[int, int] = (50, 230),
        strip_mouse: bool = False,
    ) -> Terminal:
        with self.lock:
            existing = self.live.get(name)
            if existing and existing.alive:
                existing.touched = time.time()
                return existing
            if existing:
                existing.close()
            term = Terminal(name, argv, cwd, size, strip_mouse)
            self.live[name] = term
            return term

    def close(self, name: str) -> None:
        with self.lock:
            term = self.live.pop(name, None)
        if term:
            term.close()

    def sweep(self, timeout: float = IDLE_TIMEOUT) -> list[str]:
        """Close terminals nobody is reading, and dead ones.

        Called from the poll the board is already doing, so an abandoned tab
        does not leave a client attached indefinitely.

        A terminal with a reader is never swept, however long it has been since
        anything was typed into it. `touched` moves on input and on a stream
        connecting, and never on output, so a session being *watched* looked
        idle from here the moment the reader stopped typing — which is most of
        the time, and exactly the time a long answer is being printed.

        Closing one is not recoverable, which is what made it so expensive: the
        pty goes, the stream ends, the browser reconnects, and a fresh attach
        replays nothing at all. Everything printed between the sweep and the
        reconnect is gone from that reader's transcript for good, while the
        scrollback either side of it stays — a contiguous hole in the middle of
        a conversation, worst on the long answers, and invisible to the server,
        which is looking at a brand new terminal that has dropped nothing.
        """
        now = time.time()
        gone = []
        Terminal.prune_traces(now)
        with self.lock:
            for name, term in list(self.live.items()):
                if term.alive and (term.has_readers or now - term.touched <= timeout):
                    continue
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
