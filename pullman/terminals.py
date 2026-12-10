"""PTYs attached to zmx sessions, so the board's page can drive a session.

A full-screen program only renders when it sees a terminal, hence a real PTY. zmx owns the
session, so closing a tab only detaches a client. Output goes out as server-sent events and
keystrokes come in as POSTs, which needs nothing beyond the standard library.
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

from . import cache

READ_BYTES = 16384
# DECSET/DECRST private-mode escapes, such as the alternate screen (1049) and mouse reporting.
MODE_RE = re.compile(rb"\x1b\[\?([0-9;]+)([hl])")
# Bytes of the previous chunk re-scanned, so a mode escape split across two reads is still seen.
MODE_SCAN_OVERLAP = 64
# Output kept per terminal. A fresh attach gets nothing older than this, but a connected
# reader's unread bytes are never trimmed below `RUNAWAY_BACKLOG_BYTES`.
BACKLOG_BYTES = 2 * 1024 * 1024
# Hard cap for a reader that never consumes. Past it the trim runs over the reader, and the
# stream tells the reader about the skip.
RUNAWAY_BACKLOG_BYTES = 64 * 1024 * 1024
# How long a dropped reader's position still holds back the trim, so a browser reconnecting its
# event source does not lose the bytes it had not reached.
READER_GRACE_SECONDS = 30.0
# Byte-exact copy of what each stream sent, under `<tmp>/pullman-<uid>/trace/`, for diagnosing
# transcript loss. Off by default because it records any secret echoed to a terminal.
TRACE_ENABLED = os.environ.get("PULLMAN_TRACE") == "1"
# Per-session trace size. The trace rolls over into a pair of files, so the most recent output
# is always kept.
TRACE_MAX_BYTES = 16 * 1024 * 1024
# Traces survive a board restart but are pruned after this age.
TRACE_MAX_AGE = 2 * 24 * 60 * 60.0
# Interval of the `HH:MM:SS <byte offset>` lines in `<session>.idx`, which line the trace up with
# the page's timestamped loss reports.
TRACE_STAMP_SECONDS = 1.0
# Size of the board's own copy of each session's output, `<tmp>/pullman-<uid>/transcript/`.
# It outlives the pty, so history stays available after the session's own scrollback has rolled.
TRANSCRIPT_MAX_BYTES = 32 * 1024 * 1024
# Erase-display (`ESC[J`, `ESC[0J` to `ESC[3J`). Stripped only from a replayed transcript, see
# `Terminal._replayable`.
_ERASE_DISPLAY = re.compile(rb"\x1b\[[0-3]?J")
# Counts PTYs in this process, so a resume cursor can be matched to the buffer it came from.
_EPOCH = 0
# Sets this process's PTYs apart from an earlier one's. A board restarted in place keeps
# its pid and counts from zero again, while pages still hold cursors from before.
_BOOT = os.urandom(4).hex()
# Mouse-reporting modes. While one is on, a drag goes to the program instead of selecting text.
MOUSE_MODES = frozenset({b"1000", b"1001", b"1002", b"1003", b"1005", b"1006", b"1015", b"1016"})
# A trailing fragment that could still grow into a mode escape. It is held back, so an escape
# split by a read boundary is still filtered.
PARTIAL_MODE_RE = re.compile(rb"\x1b(?:\[\??[0-9;]*)?\Z")
# A fragment that could still become a private-mode request (`ESC [ ?`). An SGR fragment such as
# `ESC [ 38;5` cannot. `_flush_held` never releases a match, or its halves would rejoin
# downstream with mouse reporting switched on.
MOUSE_PREFIX_RE = re.compile(rb"\x1b(?:\[(?:\?[0-9;]*)?)?\Z")
# Past this length a trailing fragment is real output, not an unfinished escape.
MAX_HELD_MODE = 24
# How long a held fragment waits for the rest of its escape. A real split completes within
# microseconds, so this outlasts an idle poll without visibly delaying output.
HELD_MODE_GRACE = 1.0
# Idle time before a terminal with no reader is closed, so an abandoned tab does not keep a zmx
# client attached and resizing the session.
IDLE_TIMEOUT = 90.0
# How long a closed terminal's program gets to exit after the hangup and SIGTERM before SIGKILL.
REAP_GRACE = 2.0


def _clamped(rows: int, cols: int) -> tuple[int, int]:
    """Returns the window size bounded to sane terminal limits.

    Shared by the child and `resize`, so the recorded size always matches the applied one.
    """
    return (max(4, min(rows, 200)), max(20, min(cols, 500)))


def _without_mouse_modes(match: re.Match[bytes]) -> bytes:
    """Returns one DECSET/DECRST escape with only its mouse modes removed.

    Other modes in the same escape, such as the alternate screen in `\x1b[?1049;1000h`, are kept.
    """
    kept = [mode for mode in match.group(1).split(b";") if mode not in MOUSE_MODES]
    if not kept:
        return b""
    return b"\x1b[?" + b";".join(kept) + match.group(2)


class Terminal:
    """One PTY attached to one session.

    A reader thread drains output into a bounded backlog, which a client connecting mid-session
    gets first, so its screen is not blank until the next redraw.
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
        # Whether to remove mouse-reporting requests from the stream. A layer between the program
        # and this pty that scrolls on mouse events needs them; a program talking directly would
        # cost the reader text selection.
        self.strip_mouse = strip_mouse
        self.lock = threading.Lock()
        self.buffer = bytearray()
        # Bytes trimmed off the front. Readers hold absolute positions, so a trim never moves them.
        self.dropped = 0
        # Each connected reader's position. The trim never passes the slowest one.
        self.readers: dict[int, int] = {}
        # Positions of readers whose stream ended, held for `READER_GRACE_SECONDS`.
        self.parked: dict[int, tuple[int, float]] = {}
        self._reader_seq = 0
        self.traced_at = 0.0
        # Transcript size before this pty opened. Bytes below it came from an earlier attach, which
        # the live stream cannot replay.
        self.transcript_base = self._transcript_size()
        # Last set or reset action per private mode. Kept apart from the backlog because a program
        # sends these once at the start, and a reader attaching after the trim still needs them.
        self.modes: dict[bytes, bytes] = {}
        # Tail of the last chunk, re-scanned with the next so a split escape is still seen. Scanning
        # a mode twice is harmless.
        self.mode_tail = b""
        # A fragment held back from the reader until its escape completes, see `_flush_held`.
        self.mouse_tail = b""
        self.mouse_tail_at = 0.0
        # Whether the program asked for mouse events. False until it does, since a wheel event sent
        # to a program not expecting one types into its prompt.
        self.wants_mouse = False
        self.closed = False
        self.touched = time.time()
        # Identifies this pty in resume cursors. An offset into another pty's buffer must not be
        # trusted, or a reconnect would skip everything this pty holds.
        global _EPOCH
        _EPOCH += 1
        self.epoch = f"{_BOOT}-{_EPOCH:x}"
        # The size last applied, so an unchanged one is not re-sent. It is per pty, so a reconnect
        # to a new pty applies the same size again.
        self.size: tuple[int, int] | None = None
        self.reaped = False
        self._reap_lock = threading.RLock()
        # Resolved before the fork, because the child must not take a lock: one held by another
        # thread at fork time stays held for good. `os.execvp` takes one while searching PATH.
        program = shutil.which(argv[0]) or argv[0]
        # Without a terminal-like TERM, the program falls back to plainer rendering.
        env = {**os.environ, "TERM": "xterm-256color"}
        winsize = struct.pack("HHHH", *_clamped(*size), 0, 0)
        self.pid, self.fd = pty.fork()
        if self.pid == 0:  # pragma: no cover - the child never returns
            try:
                if cwd:
                    os.chdir(cwd)
                # Set the size in the child before exec. Set from the parent, it races the program's
                # first size read, which then renders at 80x24 and loses scrollback.
                with contextlib.suppress(OSError):
                    fcntl.ioctl(0, termios.TIOCSWINSZ, winsize)
                os.execve(program, argv, env)  # noqa: S606 - an argv list, never a shell
            finally:
                os._exit(1)
        # Recorded, not re-applied: a redundant resize makes a multiplexer redraw into the
        # scrollback.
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
                # EIO means the far side has gone, which is the normal end of a terminal.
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
                # Trim to `BACKLOG_BYTES`, but never past a reader's position unless the buffer has
                # grown past `RUNAWAY_BACKLOG_BYTES`.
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
        # Closed here, by the only thread reading it. Closed elsewhere, the fd number could go to a
        # new pty while this loop still polls it.
        with contextlib.suppress(OSError):
            os.close(self.fd)

    def _strip_mouse_reporting(self, chunk: bytes) -> bytes:
        """Returns `chunk` without mouse-reporting requests. Called under the lock.

        A trailing fragment that could still become such a request is held back until it completes.
        """
        data = self.mouse_tail + chunk
        self.mouse_tail = b""
        partial = PARTIAL_MODE_RE.search(data)
        if partial and len(data) - partial.start() <= MAX_HELD_MODE:
            self.mouse_tail = data[partial.start() :]
            self.mouse_tail_at = time.time()
            data = data[: partial.start()]
        # Recorded here because the request is about to be removed. A program that asked for mouse
        # events can be sent the reader's wheel as a wheel rather than as page keys.
        for match in MODE_RE.finditer(data):
            if not MOUSE_MODES.intersection(match.group(1).split(b";")):
                continue
            self.wants_mouse = match.group(2) == b"h"
        return MODE_RE.sub(_without_mouse_modes, data)

    def _flush_held(self) -> None:
        """Releases a held fragment once `HELD_MODE_GRACE` passes without the rest of its escape.

        A fragment that could still become a private-mode request stays held, or it would rejoin
        downstream with mouse reporting on. It is an incomplete escape, so holding it hides no text.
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
        """Records the private modes this chunk sets or resets. Called under the lock."""
        data = self.mode_tail + chunk
        for params, action in MODE_RE.findall(data):
            for mode in params.split(b";"):
                if mode:
                    self.modes[mode] = action
        self.mode_tail = data[-MODE_SCAN_OVERLAP:]

    def _mode_preamble(self) -> bytes:
        """Returns the escapes that restore the current modes, in the order the program set them."""
        return b"".join(b"\x1b[?" + mode + action for mode, action in self.modes.items())

    def close(self) -> None:
        # The reader thread closes the pty once it sees this.
        self.closed = True
        self._signal(signal.SIGTERM)
        # Reaped from a thread: the program is still exiting when the signal returns, and blocking
        # here would hold the `Terminals` lock that `sweep` and `open` call this under.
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
        """Collects the program's exit status. True once it has been collected."""
        with self._reap_lock:
            if not self.reaped:
                try:
                    pid, _ = os.waitpid(self.pid, flags)
                except OSError:
                    pid = self.pid
                self.reaped = pid != 0
            return self.reaped

    def _signal(self, sig: int) -> None:
        # Only while uncollected: after that the pid may belong to another process.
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
        """Registers a reader so the trim stays behind its position, and returns its id.

        A fresh reader starts at the oldest retained byte, where its first read begins. A resuming
        reader passes `cursor`, the position it had reached.
        """
        with self.lock:
            self._reader_seq += 1
            rid = self._reader_seq
            at = self.dropped if cursor is None else max(self.dropped, cursor)
            self.readers[rid] = at
            return rid

    @property
    def has_readers(self) -> bool:
        """Whether anyone is attached, counting readers within `READER_GRACE_SECONDS` of leaving."""
        with self.lock:
            cutoff = time.time() - READER_GRACE_SECONDS
            return bool(self.readers) or any(when >= cutoff for _, when in self.parked.values())

    def resume_cursor(self, header: str | None) -> int | None:
        """Returns the offset in a `Last-Event-ID` if it was measured in this pty, else `None`.

        `None` restarts at the oldest held byte: a repaint is cheaper than silently skipping ahead.
        """
        epoch, _, offset = (header or "").partition(":")
        if epoch != self.epoch or not offset.isdigit():
            return None
        return int(offset)

    def update_reader(self, rid: int, cursor: int) -> None:
        with self.lock:
            if rid in self.readers:
                self.readers[rid] = cursor
            # Being read counts as activity, so a watched terminal is not swept as idle.
            self.touched = time.time()

    def drop_reader(self, rid: int) -> None:
        """Withdraws a reader, parking its position for `READER_GRACE_SECONDS`.

        Call it in a `finally`: a reader never dropped pins the buffer up to the runaway cap.
        Parking covers a browser reconnecting its event source.
        """
        with self.lock:
            at = self.readers.pop(rid, None)
            if at is not None:
                self.parked[rid] = (at, time.time())

    def _floor(self) -> int | None:
        """Returns the oldest position a live or parked reader still needs. Called under lock."""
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
        """Appends a chunk to the board's own copy of this session's output.

        Called once per chunk read from the pty, never per reader, so the file stays linear. Write
        errors are ignored: a full disk costs the history and nothing else.
        """
        with contextlib.suppress(OSError):
            path = self._transcript_path()
            if path.exists() and path.stat().st_size + len(chunk) > TRANSCRIPT_MAX_BYTES:
                # Rolled at the cap. The base was an offset into the old file, so it resets.
                path.replace(path.with_suffix(".1.log"))
                self.transcript_base = 0
            with path.open("ab") as fh:
                fh.write(chunk)

    @staticmethod
    def _replayable(data: bytes) -> bytes:
        """Returns history with erase-display sequences removed.

        A full-screen program clears the display on every repaint, so replaying a raw transcript
        would wipe everything above the last clear. Only the replay is filtered: repaints then
        repeat instead of erasing, and a clear in the live stream is real. Cursor motion is kept,
        since removing it garbles in-place updates.
        """
        return _ERASE_DISPLAY.sub(b"", data)

    def history_before_this_pty(self) -> bytes:
        """Returns this session's output that the live stream cannot replay.

        That is everything before the first byte still in the backlog: `transcript_base` plus
        `dropped`, since a long-lived pty has also trimmed its own backlog.
        """
        with self.lock:
            upto = self.transcript_base + self.dropped
        if upto <= 0:
            return b""
        with contextlib.suppress(OSError), self._transcript_path().open("rb") as fh:
            return self._replayable(fh.read(upto))
        return b""

    def trace(self, chunk: bytes) -> None:
        """Appends what a reader was sent to this session's trace.

        Per session rather than per stream, so a reconnect, where gaps usually appear, stays in one
        file. Write errors are ignored.
        """
        if not TRACE_ENABLED or not chunk:
            return
        with contextlib.suppress(OSError):
            path = cache.cache_dir("trace") / f"{self.name}.bin"
            index = path.with_suffix(".idx")
            if path.exists() and path.stat().st_size + len(chunk) > TRACE_MAX_BYTES:
                # Rolled away whole, since a file cannot be cheaply trimmed from the front.
                path.replace(path.with_suffix(".1.bin"))
                # The index rolls with it, or its offsets would point into the wrong file.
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
        """Appends a timestamped note of what the page did with its bytes, beside the trace."""
        if not TRACE_ENABLED or not text:
            return
        with contextlib.suppress(OSError):
            path = cache.cache_dir("trace") / f"{self.name}.client.log"
            stamp = time.strftime("%H:%M:%S")
            with path.open("a") as fh:
                fh.write(f"{stamp} {text}\n")

    @staticmethod
    def prune_traces(now: float) -> None:
        """Deletes traces older than `TRACE_MAX_AGE`."""
        if not TRACE_ENABLED:
            return
        with contextlib.suppress(OSError):
            for pattern in ("*.bin", "*.idx", "*.client.log"):
                for path in cache.cache_dir("trace").glob(pattern):
                    with contextlib.suppress(OSError):
                        if now - path.stat().st_mtime > TRACE_MAX_AGE:
                            path.unlink()

    def live_edge(self) -> int:
        """Returns the position at which a reader receives only new output.

        For a reader that already shows the session's rendered scrollback, replaying raw paints
        would re-run their clears and cursor moves over it.
        """
        with self.lock:
            return self.dropped + len(self.buffer)

    def frame_edge(self) -> int:
        """Returns the position of the last full-screen paint (`ESC[2J`), or the live edge.

        Starting there replays just the current screen, so an idle session is not blank, and the
        stream begins on a frame boundary rather than mid-escape.
        """
        with self.lock:
            at = bytes(self.buffer).rfind(b"\x1b[2J")
            if at < 0:
                return self.dropped + len(self.buffer)
            return self.dropped + at

    def on_alternate_screen(self, wait: float = 0.0) -> bool:
        """Whether the program draws on the alternate screen, waiting up to `wait` seconds.

        The mode arrives in the attach's first bytes, so a fresh terminal needs a moment. Output
        without the mode, or the timeout, answers no.
        """
        deadline = time.monotonic() + wait
        while True:
            mode = self.modes.get(b"1049")
            if mode is not None:
                return mode == b"h"
            # Output has arrived without the mode, so the session is not on the alternate screen.
            if self.live_edge() > 2048:
                return False
            if time.monotonic() >= deadline:
                return False
            time.sleep(0.02)

    def replay_tail(self) -> bytes:
        """Returns the bytes from `frame_edge` to the end, which a reader starting there replays.

        A record served above the stream needs them to stop where the replay starts repeating it.
        Empty when no full paint is buffered.
        """
        with self.lock:
            data = bytes(self.buffer)
        at = data.rfind(b"\x1b[2J")
        return data[at:] if at >= 0 else b""

    def read_from(self, cursor: int | None) -> tuple[bytes, int]:
        """Returns everything after `cursor`, and the cursor to resume from.

        Not destructive, since several readers share one terminal. `None`, or a cursor behind the
        trim, starts at the oldest retained byte. Once anything is trimmed, that start is prefixed
        with the current modes, whose original escapes are gone.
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
        """Sets the PTY's window size."""
        rows, cols = _clamped(rows, cols)
        # A resize makes the program redraw its whole screen into the scrollback, so a repeat is
        # skipped.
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
        """Closes dead terminals and those idle past `timeout` with no reader. Returns their names.

        A terminal with a reader is never swept: `touched` does not move on output, and closing a
        watched pty loses everything printed before the reader reconnects.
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
