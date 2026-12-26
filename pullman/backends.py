"""The session backend protocol, the pool rules built on it, and the zmx backend."""

from __future__ import annotations

import contextlib
import json
import os
import re
import shlex
import shutil
import subprocess
import threading
import time
from collections.abc import Callable
from pathlib import Path
from typing import Protocol, runtime_checkable

from . import sessions, todos
from .conversations import without_escapes
from .providers import UnreadableState, write_json

# Text drawn dim, up to where the style ends.
DIM_RE = re.compile(r"\x1b\[2m.*?(?=\x1b\[(?:0|22)?m|$)", re.MULTILINE)


@runtime_checkable
class SessionBackend(Protocol):
    """Everything the board asks of the thing holding its sessions."""

    kind: str

    def available(self) -> bool:
        """Whether this backend can run here."""

    def live(self) -> list[sessions.Session]:
        """Every session the board owns, newest-touched first."""

    def exists(self, name: str) -> bool: ...

    def create(self, name: str, cwd: Path, command: str, now: float | None = None) -> None: ...

    def relaunch(self, name: str, cwd: Path, command: str) -> None:
        """Puts the command back in an exited session, or recreates the session in `cwd`."""

    def kill(self, name: str) -> None: ...

    def touch(self, name: str, now: float | None = None) -> None:
        """Records that somebody looked at this session just now."""

    def exited(self, name: str) -> bool:
        """Whether the session is sitting on a process that has finished."""

    def launched(self, name: str) -> tuple[Path | None, int | None]:
        """Returns the session's start directory (for `--resume`) and the pid at its root."""

    def silent_for(self, name: str) -> float | None:
        """Seconds since this session last printed anything, or None."""

    def write(self, name: str, text: str) -> None:
        """Types text in literally, without submitting it."""

    def submit(self, name: str) -> None:
        """Presses Enter."""

    def paste(self, name: str, text: str) -> None:
        """Delivers text as one paste rather than as a burst of keystrokes."""

    @contextlib.contextmanager
    def batch(self):
        """Reads each session's output at most once inside this block, never memoising outside."""
        yield

    def text(self, name: str) -> str:
        """Returns the session's screen and recent scrollback, as plain text."""

    def screen(self, name: str) -> str:
        """Returns just the visible screen, for reading the row the caret is on."""

    def without_hint(self, name: str, screen: str) -> str:
        """Returns the session's `screen` with the input box emptied when it shows only a hint.

        Claude writes hints of its own into an empty box, which read like a typed prompt.
        """

    def attach_argv(self, name: str) -> list[str]:
        """Returns the command a pty runs to attach to this session."""

    def preferred_size(self) -> tuple[int, int]:
        """`(cols, rows)` sessions should be created and attached at."""

    def remember_size(self, cols: int, rows: int) -> bool:
        """Records the browser terminal's real size and returns whether it changed."""


class PoolPolicy:
    """The board's pool rules, built only on backend primitives so a stand-in behaves alike."""

    def kill_and_wait(self, name: str) -> None:
        """Kills the session and returns once it is gone.

        The daemon can hold the name for a moment after the kill. Raises `SessionError` when
        the session outlives the wait.
        """
        self.kill(name)
        deadline = time.time() + 5
        while self.exists(name) and time.time() < deadline:
            time.sleep(0.05)
        if self.exists(name):
            raise sessions.SessionError(
                f"{name} did not go away after being killed, so nothing was started in its place"
            )

    def history_above_screen(self, name: str) -> str:
        """Returns the session's rendered history, minus the screen that attaching repaints.

        Without a seam the whole history is returned: a repeated screen beats a missing one.
        """
        history = (self.text(name) or "").replace("\r\n", "\n")
        screen = (self.screen(name) or "").replace("\r\n", "\n")
        if not history:
            return ""
        rows = history.split("\n")
        tail = [row for row in screen.split("\n") if row.strip()]
        if not tail:
            return history
        # Matched on non-blank rows but cut on the raw index, so blank rows cannot shift it.
        filled = [i for i, row in enumerate(rows) if row.strip()]
        text = [rows[i] for i in filled]
        for size in range(min(len(tail), len(text)), 0, -1):
            if text[-size:] == tail[-size:]:
                return "\n".join(rows[: filled[len(text) - size]])
        return history

    @staticmethod
    def protected(session: sessions.Session, pinned: set[str] | None = None) -> bool:
        """Whether the session is pinned or `sessions.FIXED`, so it is never reclaimed."""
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
        """Kills the sessions `reapable` picks from `live` and returns their names."""
        killed: list[str] = []
        for session in self.reapable(self.live(), open_prs=open_prs, ttl=ttl, now=now):
            self.kill(session.name)
            killed.append(session.name)
        return killed

    def reapable(
        self,
        found: list[sessions.Session],
        *,
        open_prs: set[str] | None = None,
        ttl: float | None = None,
        now: float | None = None,
    ) -> list[sessions.Session]:
        """Returns the sessions of `found` nobody can still want. There is no count bound.

        `open_prs` of None means the read failed, so the closed-PR rule is skipped. An
        unreadable card file or trash likewise spares every task session, and so does a
        missing card file: a task session starts only from a saved card, so one beside no
        card file means the board is reading the wrong state directory.
        """
        now = now if now is not None else time.time()
        try:
            pinned, remembered = todos.pinned_ids(), todos.remembered_ids()
        except UnreadableState:
            pinned = remembered = None
        if not todos.saved():
            remembered = None
        picked: list[sessions.Session] = []
        for session in found:
            work = session.kind == sessions.WORK_KIND
            if work and remembered is None:
                continue
            if self.protected(session, pinned):
                continue
            # A task session's id is a todo id, never a PR number, so this rule
            # would read every one as closed.
            closed = (
                not work
                and session.kind != sessions.QUESTION_KIND
                and open_prs is not None
                and session.pr not in open_prs
            )
            abandoned = ttl is not None and session.touched and (now - session.touched) > ttl
            # A removed card's session survives for an undo, until the card falls
            # out of the bounded trash and nobody can ask for it again.
            forgotten = work and session.pr not in remembered
            if closed or abandoned or forgotten:
                picked.append(session)
        return picked

    def ensure(
        self, pr: str | int, cwd: Path, command: str, kind: str = "main"
    ) -> tuple[str, bool]:
        """Returns the touched session for this PR and whether it was just started.

        An exited session is relaunched rather than recreated, which keeps its history.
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
        """Replaces this PR's session of that kind with a fresh one.

        A resumed review would answer about the previous review's findings, not the diff.
        """
        name = sessions.session_name(pr, kind)
        self.kill(name)
        self.create(name, cwd, command)
        return name

    def send(self, name: str, text: str) -> None:
        """Types a line and submits it, retrying a half that did not visibly land."""
        self._type(name, text)
        self.submit(name)
        if not self._submitted(name, text):
            self.submit(name)

    def _type(self, name: str, text: str) -> None:
        """Types `text`, and again only when none of it reached the screen."""
        self.write(name, text)
        if not self._echoed(name, text):
            self.write(name, text)

    # What Claude's input box shows in place of a paste it has folded away.
    PASTE_PLACEHOLDER = "[Pasted text"

    def send_prompt(self, name: str, text: str, prefix: str = "") -> bool:
        """Pastes a prompt whole after an optional typed `prefix`, and submits it once.

        Typed as keys, a long prompt is partly folded into a placeholder. The paste is never
        repeated, since a repeat doubles it: one not seen to land returns False.
        """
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
        """Whether the input box shows this prompt or a paste placeholder."""
        return self.PASTE_PLACEHOLDER in sessions.input_line(pane) or self._in_box(pane, text)

    @staticmethod
    def _in_box(pane: str, text: str) -> bool:
        """Whether the input box shows the opening of the text's first line, or the text's end.

        A scrolled box hides the opening and can show less than the end looked for, so all it
        shows has to end the text. Whitespace is ignored, since a wrap can split a word.
        """
        line = "".join(sessions.input_line(pane).split())
        first = "".join(text.strip().partition("\n")[0].split())
        whole = "".join(text.split())
        if first[:24] in line or whole[-24:] in line:
            return True
        shown = line.removeprefix(sessions.PROMPT_CARET)
        scrolled = sessions.scrolled_border(pane.splitlines()) is not None
        return scrolled and bool(shown) and whole.endswith(shown)

    @staticmethod
    def _probe(text: str) -> str:
        """Returns the whitespace-collapsed opening of `text`, which survives line wrapping."""
        return " ".join(text.split())[:24]

    def _echoed(self, name: str, text: str) -> bool:
        probe = self._probe(text)
        if not probe:
            return True
        return self._wait_for(name, lambda pane: probe in " ".join(pane.split()))

    def _submitted(self, name: str, text: str) -> bool:
        """Whether the typed line has left the input box.

        Reads only the input box, since a submitted prompt is echoed into the transcript above.
        """
        if not text.strip():
            return True
        return self._wait_for(name, lambda pane: not self._in_box(pane, text))

    def _wait_for(
        self,
        name: str,
        done: Callable[[str], bool],
        timeout: float = sessions.SETTLE_TIMEOUT,
    ) -> bool:
        """Polls the screen until `done` accepts it. Returns False on timeout."""
        deadline = time.time() + timeout
        while True:
            if done(self.screen(name)):
                return True
            if time.time() >= deadline:
                return False
            time.sleep(sessions.SETTLE_POLL_SECONDS)

    def wait_until_ready(self, name: str, timeout: float) -> bool:
        """Blocks until a ready marker is drawn. Returns False on timeout rather than raising."""
        deadline = time.time() + timeout
        while time.time() < deadline:
            pane = self.screen(name)
            if any(marker in pane for marker in sessions.READY_MARKERS):
                return True
            time.sleep(sessions.READY_POLL_SECONDS)
        return False


class ZmxBackend(PoolPolicy):
    """Sessions held in zmx, a per-session daemon behind a plain byte pipe."""

    kind = "zmx"
    # Session labels: the backend is built fresh per use, so state lives on the session.
    SEEN_LABEL = "seen"
    SEEN_AT_LABEL = "seenat"
    TOUCHED_LABEL = "touched"

    def __init__(self, binary: str = "zmx") -> None:
        self.binary = binary
        # One `zmx list` per pass answers every per-session question.
        self._rows_cache: list[dict[str, str]] | None = None
        self._rows_at = 0.0
        # Set only for the body of `batch`: one history dump per session.
        self._text_batch: dict[str, str] | None = None
        self._batch_lock = threading.Lock()
        self._batch_depth = 0

    # Shorter than the board's poll and longer than one pass, so each poll lists once.
    ROWS_TTL = 1.0

    def invalidate(self) -> None:
        """Drops the cached session list, so a read after a write in the same pass sees it."""
        self._rows_cache = None

    def _run(self, *args: str, cwd: Path | None = None, timeout: float = 15) -> str:
        try:
            proc = subprocess.run(  # noqa: S603 - fixed argv, names built by session_name
                [self.binary, *args],
                capture_output=True,
                text=True,
                timeout=timeout,
                cwd=str(cwd) if cwd else None,
                # Explicit, or a board started inside tmux makes Claude draw for tmux.
                env={**os.environ, "TERM": "xterm-256color", "COLORTERM": "truecolor"},
                check=False,
            )
        except subprocess.TimeoutExpired as exc:
            raise sessions.SessionError(
                f"zmx did not answer within {timeout:g}s (`{args[0]}`), so the board gave up on it"
            ) from exc
        except OSError as exc:
            raise sessions.SessionError(f"zmx could not be run: {exc}") from exc
        return proc.stdout

    def available(self) -> bool:
        return shutil.which(self.binary) is not None

    def _rows(self) -> list[dict[str, str]]:
        now = time.time()
        if self._rows_cache is not None and (now - self._rows_at) < self.ROWS_TTL:
            return self._rows_cache
        # A machine without zmx holds no terminal sessions, and the agent view runs without it.
        if not self.available():
            return []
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
            # zmx's own `created` stands in until the board first touches the session.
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
        # `zmx run` into an existing session types into whatever runs there.
        self._check_typed_length(command)
        if self.exists(name):
            raise sessions.SessionError(
                f"the session {name} still exists, so starting it would type into it instead"
            )
        # `-d` starts it detached: the board attaches later, or never.
        self._run("run", name, "-d", *self._argv(command), cwd=cwd)
        self.invalidate()
        self.touch(name, now)

    def relaunch(self, name: str, cwd: Path, command: str) -> None:
        """Recreates the session, because zmx cannot put a process back in an ended one.

        `zmx run` into an ended session reports success, yet it stays ended. `cwd` is checked
        first, so a missing directory never leaves the session killed.
        """
        if not cwd.is_dir():
            raise sessions.SessionError(
                f"{cwd} is gone, so {name} was left running rather than killed with nowhere "
                "to start it again"
            )
        self._check_typed_length(command)
        self.kill_and_wait(name)
        self.create(name, cwd, command)

    def restart(self, pr: str | int, cwd: Path, command: str, kind: str) -> str:
        # The daemon can hold the name for a moment after the kill, and `create`
        # refuses a name that still exists, so a bare kill-then-create fails at random.
        name = sessions.session_name(pr, kind)
        self._check_typed_length(command)
        self.kill_and_wait(name)
        self.create(name, cwd, command)
        return name

    # `zmx run` types the line into a login shell before its editor is up, when the
    # terminal keeps at most 1024 bytes, Enter included, and silently drops the rest.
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

    @staticmethod
    def _argv(command: str) -> list[str]:
        """Returns a shell command as the separate words `zmx run` needs.

        Handed one string, zmx quotes it as one word. A login shell supplies the profile's PATH.
        """
        return ["bash", "-lc", command]

    def kill(self, name: str) -> None:
        # Without zmx no terminal holds the session, so there is nothing to end.
        if not self.available():
            return
        self._run("kill", name, "--force")
        self.invalidate()

    def touch(self, name: str, now: float | None = None) -> None:
        # Whole seconds: zmx silently refuses a label value with a dot or colon.
        stamp = int(now if now is not None else time.time())
        self._run("set", name, f"{self.TOUCHED_LABEL}={stamp}")
        self.invalidate()

    def exited(self, name: str) -> bool:
        """Whether zmx has stamped the session's process as ended."""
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

        zmx keeps no last-output stamp, so the output length is compared with the one
        stored in session labels. A first call answers 0.0, erring towards busy.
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
        # Patched in place, so the next session's read does not list the pool again.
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

    def write(self, name: str, text: str) -> None:
        self._run("send", name, text)

    def submit(self, name: str) -> None:
        self._run("send", name, "\r")

    def paste(self, name: str, text: str) -> None:
        """Delivers text as one bracketed paste, so its newlines do not each submit."""
        self._run("send", name, f"\x1b[200~{text}\x1b[201~")

    @contextlib.contextmanager
    def batch(self):
        """Shares one history dump per session inside the block. Re-entrant."""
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
        # The dump runs outside the lock, so sessions are not dumped one at a time.
        dumped = self._run("history", name)
        with self._batch_lock:
            if self._text_batch is not None:
                self._text_batch.setdefault(name, dumped)
        return dumped

    def screen(self, name: str) -> str:
        """Returns the last screenful of history: zmx keeps no separate visible screen."""
        rows = self.text(name).splitlines()
        return "\n".join(rows[-self.preferred_size()[1] :])

    def without_hint(self, name: str, screen: str) -> str:
        shown = sessions.input_line(screen)
        if shown in ("", sessions.PROMPT_CARET):
            return screen
        try:
            # Not through `text`, whose batch holds plain dumps.
            dump = self._run("history", name, "--vt")
        except sessions.SessionError:
            return screen
        styled = "\n".join(dump.splitlines()[-self.preferred_size()[1] :])
        # Claude draws a hint dim, and never what somebody typed. The text is compared too,
        # since a prompt can be typed between the two dumps.
        if (
            sessions.input_line(without_escapes(styled)) != shown
            or sessions.input_line(without_escapes(DIM_RE.sub("", styled))) != sessions.PROMPT_CARET
        ):
            return screen
        rows = screen.splitlines()
        caret = sessions.caret_row(rows)
        if caret is None or sessions.scrolled_border(rows) is not None:
            return screen
        below = range(caret + 1, len(rows))
        end = next((i for i in below if rows[i].startswith(sessions.BOX_BORDER)), caret + 1)
        return "\n".join([*rows[:caret], sessions.PROMPT_CARET, *rows[end:]])

    def attach_argv(self, name: str) -> list[str]:
        return [self.binary, "attach", name]

    # zmx has no server-wide size setting, so the browser's size is kept in the state dir.
    SIZE_FILE = "zmx-size.json"

    def _size_path(self) -> Path | None:
        try:
            return todos.state_dir() / self.SIZE_FILE
        except RuntimeError:
            # No state directory adopted yet. A remembered size is only an optimisation.
            return None

    def preferred_size(self) -> tuple[int, int]:
        """Returns the browser's last reported size, so a session is born at that width.

        Claude hard-wraps to the pty width, and a resize makes it repaint into the
        scrollback at a second width. At the remembered size the browser's fit changes nothing.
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
        """Records the browser's real size and returns whether it changed."""
        if cols <= 0 or rows <= 0 or (cols, rows) == self.preferred_size():
            return False
        path = self._size_path()
        if path is None:
            return False
        try:
            write_json(path, {"cols": int(cols), "rows": int(rows)})
        except OSError:
            return False
        return True


# Only the terminal view needs zmx, so its absence is a note rather than a fault.
NO_ZMX = "zmx is not on PATH, which only the terminal view needs. The agent view runs without it"


def current() -> SessionBackend:
    """Returns the backend for this board run, built fresh so threads share no state."""
    return ZmxBackend()
