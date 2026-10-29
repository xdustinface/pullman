"""Per-pull-request Claude sessions, held in tmux.

A pull request gets a session that outlives the page looking at it. Reopening
the PR attaches the same one, with its history intact, which is the whole point:
a review and the fix that follows it have to happen in one conversation, because
`/fix` acts on what `/check` found earlier in that session. Two browser tabs, a
board restart, or a closed laptop lid must not change that.

tmux is what makes that cheap. It already solves persistence, re-attachment, and
feeding input to a running program, so this module is a thin, testable wrapper
over it rather than a process supervisor of its own.

Three deliberate choices:

* **Its own server socket.** These sessions never appear in the operator's
  personal `tmux ls`, and their own `tmux kill-server` never takes ours with it.
* **Last-touched lives in tmux**, as a session option, not in a side file that
  could disagree with the sessions that actually exist.
* **Claude is respawned when it exits.** `remain-on-exit` holds the pane open and
  the caller restarts it, so quitting Claude returns you to Claude rather than to
  a shell that can wander off.
"""

from __future__ import annotations

import re
import shutil
import subprocess
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path

SOCKET = "patchly-board"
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
TOUCHED = "@patchly_touched"
# A named buffer, so a paste never consumes or reorders whatever the operator
# has in tmux's own buffer stack.
PASTE_BUFFER = "patchly-board-paste"
# Where the server records that it already carries the board's settings, and
# which revision of them. Every option and binding `enable_scrolling` applies is
# global and outlives the board, so applying them is a once-per-server job — but
# each one is a separate `tmux` process, and there are dozens, so doing it on
# every attach cost seconds on a busy machine while the terminal sat blank.
#
# Bump `SETUP_REVISION` whenever what `enable_scrolling` applies changes, or a
# server already marked will keep the settings it was given first. A server that
# restarts loses the option along with everything else, so it re-applies on its
# own with nothing to remember.
SETUP_OPTION = "@patchly_board_setup"
SETUP_REVISION = "1"
# The size the board's terminal really is in the browser, remembered on the tmux
# server so it outlives the board process exactly as the sessions do.
#
# It has to be one number end to end, because tmux never reflows: whatever width
# a line was written at is baked into the scrollback for good. A session left
# running detached writes its whole history at `default-size`, so a default that
# does not match the browser means every one of those lines spills its tail onto
# the next row the moment anybody scrolls back through it — which reads as the
# terminal being corrupted rather than as a size disagreement. Attaching at the
# wrong size is the same fault one step later: the resize makes the program
# redraw, and the redraw lands in the history beside the copy it replaced.
SIZE_OPTION = "@patchly_board_size"
# What to assume before any browser has said. Generous rather than tmux's 80x24,
# since a session that starts printing before its first attach bakes this width.
FALLBACK_SIZE = (230, 50)
# What a drawn Claude prompt looks like in a captured pane. The caret is the
# input box itself; the status line under it is a second, independent sign, so
# a caret that has scrolled out of the capture is still recognised.
READY_MARKERS = ("❯", "bypass permissions", "Model:")
READY_POLL_SECONDS = 0.25
# Every copy-mode key that opens a prompt on the bottom line. Unbound on the
# board's own tmux server, because a prompt nothing on the page explains is
# indistinguishable from the terminal having broken.
PROMPT_KEYS = (
    "/",
    "?",
    "f",
    "F",
    "t",
    "T",
    "g",
    ":",
    "C-r",
    "C-s",
    # The repeat-count prompts, which are `M-<digit>` in the emacs table and a
    # bare digit in the vi one. Both tables get both spellings; unbinding a key
    # a table never had is a no-op.
    *(f"M-{n}" for n in range(1, 10)),
    *(str(n) for n in range(1, 10)),
)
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
# A session name reaches a tmux argument, so it is built here and never taken
# from a caller verbatim.
KIND_RE = re.compile(r"^[a-z]{1,12}$")


class SessionError(Exception):
    """tmux could not do what was asked."""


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
    """The tmux name for a PR's session of that kind.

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


class Tmux:
    """The tmux server these sessions live on.

    Every call goes through `_run`, so a test can point the whole module at a
    throwaway socket and drive the real tmux rather than a mock of it.
    """

    def __init__(self, socket: str = SOCKET) -> None:
        self.socket = socket

    # -- plumbing ----------------------------------------------------------

    def available(self) -> bool:
        return shutil.which("tmux") is not None

    def _run(self, *args: str, check: bool = True, timeout: float = 15) -> str:
        if not self.available():
            raise SessionError("tmux is not installed, so the board cannot hold sessions")
        try:
            proc = subprocess.run(  # noqa: S603 - fixed argv, names built by session_name
                ["tmux", "-L", self.socket, *args],
                capture_output=True,
                text=True,
                timeout=timeout,
            )
        except subprocess.TimeoutExpired as exc:
            # A blocked tmux used to escape as `TimeoutExpired`, which is neither
            # of the errors the request handlers know how to answer, so the
            # handling thread died without writing a response at all. The browser
            # can only report that as a network error ("TypeError: Load failed"),
            # which says nothing about tmux and sends the reader looking for a
            # connection problem that does not exist.
            raise SessionError(
                f"tmux did not answer within {timeout:g}s (`{args[0]}`), so the board gave up on it"
            ) from exc
        if check and proc.returncode != 0:
            raise SessionError((proc.stderr or proc.stdout).strip() or f"tmux {args[0]} failed")
        return proc.stdout

    def view_state(self, session: str) -> tuple[bool, int]:
        """Whether the pane is in copy-mode, and how far back it is scrolled.

        The two are not the same question, which is what the first version of
        this got wrong. A pane can be in copy-mode sitting at the bottom — a
        drag that only selected leaves it there — and reporting that as "you
        have scrolled up" puts a bar on screen contradicting what the reader
        can plainly see.

        Unreadable answers as not-in-a-mode, since claiming a pause that is not
        there is worse than missing one.
        """
        try:
            answer = self._run(
                "display-message",
                "-p",
                "-t",
                session,
                "#{pane_in_mode} #{scroll_position}",
                check=False,
                timeout=2,
            ).split()
        except SessionError:
            return (False, 0)
        if not answer or answer[0] != "1":
            return (False, 0)
        scroll = answer[1] if len(answer) > 1 else "0"
        return (True, int(scroll) if scroll.isdigit() else 0)

    def leave_copy_mode(self, session: str) -> bool:
        """Drop a pane out of copy-mode, so ordinary typing reaches the program.

        Mouse mode is on for the wheel, and wheeling up enters copy-mode over the
        pane's history. Copy-mode binds bare letters as commands, so from there
        every keystroke is eaten as navigation: `f` opens a "(jump forward)"
        prompt, the rest vanish, and the session reads as frozen while what was
        typed into it never arrives. Leaving is documented as "wheel back down
        past the bottom", which nobody does before starting to type.

        Returns whether a mode was actually cancelled.

        This sits on the keystroke path, so it is bounded hard and swallows its
        own failures: a convenience that cannot deliver must never be the reason
        a keystroke does not arrive. The short timeout is the same argument —
        the default is fifteen seconds, and nobody types through that.
        """
        try:
            in_mode = self._run(
                "display-message", "-p", "-t", session, "#{pane_in_mode}", check=False, timeout=2
            ).strip()
            if in_mode != "1":
                return False
            self._run("send-keys", "-t", session, "-X", "cancel", check=False, timeout=2)
        except SessionError:
            return False
        return True

    # -- reading -----------------------------------------------------------

    def sessions(self) -> list[Session]:
        """Every session this module owns, newest-touched first.

        No server running is no sessions, not an error: the first PR opened is
        what starts the server, so its absence is the normal resting state.
        """
        try:
            out = self._run(
                "list-sessions", "-F", f"#{{session_name}}\t#{{{TOUCHED}}}", check=False
            )
        except SessionError:
            return []
        found = []
        for line in out.splitlines():
            name, _, touched = line.partition("\t")
            parsed = parse_name(name.strip())
            if not parsed:
                continue
            pr, kind = parsed
            try:
                stamp = float(touched)
            except ValueError:
                # A session with no stamp is one tmux restarted or a hand-made
                # one. Treating it as oldest makes it the first evicted rather
                # than something that can never be reclaimed.
                stamp = 0.0
            found.append(Session(name=name.strip(), pr=pr, kind=kind, touched=stamp))
        return sorted(found, key=lambda s: s.touched, reverse=True)

    def exists(self, name: str) -> bool:
        return any(s.name == name for s in self.sessions())

    # -- writing -----------------------------------------------------------

    def touch(self, name: str, now: float | None = None) -> None:
        self._run("set-option", "-t", name, TOUCHED, str(now if now is not None else time.time()))

    def kill(self, name: str) -> None:
        self._run("kill-session", "-t", name, check=False)

    def setup_done(self) -> bool:
        """Whether this tmux server already carries the current settings.

        One cheap read standing in for the dozens of writes behind it. An
        unreadable answer is "not done", so the cost of being wrong is applying
        settings twice rather than a server left without them.
        """
        try:
            return (
                self._run("show-options", "-gv", SETUP_OPTION, check=False, timeout=5).strip()
                == SETUP_REVISION
            )
        except SessionError:
            return False

    def preferred_size(self) -> tuple[int, int]:
        """The size sessions should be created and attached at, as `(cols, rows)`.

        What the browser last said it was, falling back to a generous default
        for a tmux server nobody has attached to yet.
        """
        try:
            answer = self._run("show-options", "-gv", SIZE_OPTION, check=False, timeout=5).strip()
            cols, _, rows = answer.partition("x")
            if cols.isdigit() and rows.isdigit() and int(cols) > 0 and int(rows) > 0:
                return (int(cols), int(rows))
        except SessionError:
            pass
        return FALLBACK_SIZE

    def pin_size(self, name: str, cols: int = 0, rows: int = 0) -> None:
        """Fix this session's window size, so attaching never changes it.

        `window-size latest` makes the window follow whichever client attached
        most recently, which sounds harmless and is not: every attach and every
        detach is a resize, a resize makes a full-screen program repaint its
        whole transcript, and tmux writes that repaint into the scrollback. On a
        board that attaches and detaches constantly, the history fills with
        half-overwritten repaints — text shredded into a narrow column with
        stray characters at the right margin, which no scrollbar can make
        readable and tmux will never reflow away.

        Manual sizing means the window is the size the board's terminal is and
        stays there. It follows the browser only when the browser's size really
        changes, which is `remember_size`'s job and is rare, rather than on
        every time somebody opens a card.
        """
        if not cols or not rows:
            cols, rows = self.preferred_size()
        self._run("set-option", "-t", name, "window-size", "manual", check=False)
        self._run("resize-window", "-t", name, "-x", str(cols), "-y", str(rows), check=False)

    def remember_size(self, cols: int, rows: int) -> bool:
        """Record the browser terminal's real size, and size new sessions to it.

        Written straight through to `default-size`, so a session created while
        nothing is attached starts at the width it will eventually be read at
        rather than at a default nobody chose. Returns whether it changed, since
        re-announcing a size costs a tmux round trip and buys nothing.
        """
        if cols <= 0 or rows <= 0 or (cols, rows) == self.preferred_size():
            return False
        self._run("set-option", "-g", SIZE_OPTION, f"{cols}x{rows}", check=False)
        self._run("set-option", "-g", "default-size", f"{cols}x{rows}", check=False)
        # Carry it to the sessions that already exist. They are pinned, so this
        # is the only thing that ever resizes them — which is the point: one
        # repaint when the browser really changed shape, rather than one on
        # every attach and detach.
        for session in self.sessions():
            self.pin_size(session.name, cols, rows)
        return True

    def enable_scrolling(self, force: bool = False) -> None:
        """Let the wheel scroll the session's real history.

        The page's terminal only ever holds the visible screen — the PTY
        carries redraws, not a transcript — so the scrollback is tmux's, and
        without mouse mode a wheel never reaches it: it scrolls xterm's own
        near-empty buffer, which reads as the screen twitching a few lines.
        With mouse on, wheeling up enters tmux copy-mode over the pane's
        history and wheeling back down past the bottom leaves it again.

        Global on the server so it also covers sessions that already exist, and
        safe to repeat — but not cheap to repeat, so it is applied once per tmux
        server and skipped afterwards. Every line below is a separate `tmux`
        process, and there are sixty-odd of them; run on every attach, on a
        loaded machine, that was measured at eight seconds with the terminal
        blank and unresponsive for all of it, because the stream sends nothing
        until this returns. The history limit still reaches every pane that
        matters: it applies to panes created after it is set, and this runs
        before the first session exists.

        `force` re-applies them anyway, which is what a test that has changed a
        binding by hand needs.
        """
        if not force and self.setup_done():
            return
        self._run("set-option", "-g", "mouse", "on", check=False)
        self._run("set-option", "-g", "history-limit", "50000", check=False)
        # A session sizes from `default-size` until its first client attaches
        # (`window-size latest` has nothing to follow yet), and tmux's default
        # is 80x24. A review session starts printing immediately, so its whole
        # opening stretch got hard-wrapped at 80 columns — baked into history,
        # never reflowed, and visible as weirdly narrow text the moment anyone
        # scrolls up. Only the fallback is set here: once a browser has said what
        # the board's terminal really is, `remember_size` owns this option.
        cols, rows = FALLBACK_SIZE
        self._run("set-option", "-g", "default-size", f"{cols}x{rows}", check=False)
        # No tmux status bar: the page carries its own chrome, and the default
        # bar renders as a cryptic green strip (the session name truncated at
        # ten characters) that reads as corruption rather than information.
        self._run("set-option", "-g", "status", "off", check=False)
        # Mouse mode means tmux owns drag-selection, so what happens when the
        # button comes up is a binding rather than a given. tmux's default —
        # and what this used to set — is `copy-pipe-and-cancel`: copy, then
        # drop the highlight. From the browser that reads as the selection
        # vanishing the instant you let go, and it means no text can ever be
        # highlighted without the clipboard being overwritten, so selecting to
        # *read* a column of output silently costs you whatever you had copied.
        #
        # `stop-selection` ends the drag and keeps the highlight, copying
        # nothing. Copying is then Cmd+C, which is what every other Mac
        # application does and what the page's key handler sends back as an
        # explicit `copy-pipe-no-clear` — deliberate, and the selection stays
        # up afterwards so it can be re-copied or extended.
        self._run("set-option", "-s", "set-clipboard", "on", check=False)
        self._run("set-option", "-s", "terminal-features", "*:clipboard", check=False)
        for table in ("copy-mode", "copy-mode-vi"):
            self._run(
                "bind-key",
                "-T",
                table,
                "MouseDragEnd1Pane",
                "send-keys",
                "-X",
                "stop-selection",
                check=False,
            )
            # And nothing in this mode may open a prompt. Scrolling puts the
            # pane in copy-mode, where bare keys are tmux commands rather than
            # input, and several of them open a prompt on the bottom line: a
            # slash gives "(search up)", `f` gives "(jump forward)". From the
            # page that is a box nothing explains, swallowing everything typed
            # after it, in a terminal the reader believes is their session.
            #
            # tmux's search is a real feature and this is not the place for it:
            # these panes are one Claude session each, viewed through a browser,
            # and the board already leaves copy-mode on anything typed. Scoped
            # to the board's own server, so a tmux anywhere else is untouched.
            for key in PROMPT_KEYS:
                self._run("unbind-key", "-T", table, key, check=False)
        # Last, so a run that dies part-way leaves the server unmarked and the
        # next attach finishes the job rather than trusting a half-applied set.
        self._run("set-option", "-g", SETUP_OPTION, SETUP_REVISION, check=False)

    def copy_selection(self, name: str) -> None:
        """Copy what is highlighted in the pane, keeping the highlight.

        The counterpart to `stop-selection`: the drag only selects, and this is
        the deliberate copy behind Cmd+C. `no-clear` is the whole point — the
        highlight survives, so the same selection can be copied again or
        extended, which is how selection behaves everywhere else on the Mac.

        Fails quietly when the pane is not in copy-mode, because "Cmd+C with
        nothing selected" is a normal thing to do rather than an error.
        """
        self._run("send-keys", "-t", name, "-X", "copy-pipe-no-clear", "pbcopy", check=False)

    def paste(self, name: str, text: str) -> None:
        """Put text into the pane the way a real paste arrives.

        Through a tmux buffer rather than the keystroke queue: a paste is one
        event, not a burst of keys, and `-p` wraps it in bracketed-paste
        markers so the receiving program can tell it from typing. Claude reads
        those markers to keep a multi-line paste as one message — sent as bare
        keystrokes, every newline in it would submit.

        Copy-mode is left first for the same reason `send` does it, and this is
        the other half of that choke point: a paste lands wherever typing would.
        A pane the reader scrolled up in is in copy-mode, where the paste is
        read as copy-mode commands instead — and a dropped file's path begins
        with a slash, which opens copy-mode's search prompt and swallows
        everything after it.
        """
        self.leave_copy_mode(name)
        self._run("set-buffer", "-b", PASTE_BUFFER, "--", text, check=False)
        self._run("paste-buffer", "-p", "-d", "-b", PASTE_BUFFER, "-t", name, check=False)

    def create(self, name: str, cwd: Path, command: str, now: float | None = None) -> None:
        """Start a detached session running `command`, held open when it exits.

        `remain-on-exit` is what makes quitting Claude recoverable: the pane
        stays rather than the session disappearing, so `respawn` can put Claude
        back in the same place instead of the session vanishing mid-review.

        It is a *window* option, and it cannot be set on a window that has
        already closed — so the session is started on a plain shell, held open,
        and only then handed the real command. Starting with the command and
        setting the option afterwards is a race the command wins whenever it
        exits quickly, and the session is gone before there is anything to set.
        """
        self._run("new-session", "-d", "-s", name, "-c", str(cwd))
        self.enable_scrolling()
        self._run("set-option", "-w", "-t", name, "remain-on-exit", "on")
        # tmux sizes a window to the *smallest* attached client by default, so one
        # stale 80x24 client would pin the session to 80x24 however large the
        # reader's window is. `latest` was the answer to that and brought a worse
        # problem of its own — see `pin_size` — so the window is sized once, here,
        # and left alone.
        self.pin_size(name)
        self._run("respawn-pane", "-k", "-t", f"{name}.0", "-c", str(cwd), command)
        self.touch(name, now)

    def respawn(self, name: str, cwd: Path, command: str) -> None:
        """Put the command back in a pane whose process has exited.

        Named `-c` rather than left to the pane, which otherwise restarts in
        whatever directory the previous command wandered into.
        """
        self._run("respawn-pane", "-k", "-t", f"{name}.0", "-c", str(cwd), command, check=False)

    def dead(self, name: str) -> bool:
        """Whether the session's pane is sitting on an exited process."""
        out = self._run("list-panes", "-t", name, "-F", "#{pane_dead}", check=False)
        return out.strip().startswith("1")

    def launched(self, name: str) -> tuple[Path | None, int | None]:
        """The directory the session was started in, and its pane's pid."""
        out = self._run(
            "display-message", "-p", "-t", name, "#{session_path}\t#{pane_pid}", check=False
        )
        where, _, pid = out.strip().partition("\t")
        return (Path(where) if where else None, int(pid) if pid.isdigit() else None)

    def quiet_for(self, name: str) -> float | None:
        """Seconds since this session last printed anything, or None.

        The difference between a session that exists and work that is actually
        happening. A Claude that is working prints continuously — even its
        spinner is output — so a session silent for a while is one sitting at
        its prompt, whatever it was started to do.
        """
        out = self._run("list-windows", "-t", name, "-F", "#{window_activity}", check=False)
        stamp = out.strip().splitlines()[0] if out.strip() else ""
        try:
            return max(0.0, time.time() - float(stamp))
        except ValueError:
            return None

    def capture(self, name: str) -> str:
        """The session's screen and recent scrollback, as plain text.

        What the verdict parser reads. Enough scrollback that a review whose
        summary has scrolled off the visible pane is still found.

        `-J` rejoins lines tmux wrapped, which matters more than it looks: a
        pane holds no line longer than its width, so a sentence the program
        wrote as one line arrives as several, split at whatever column the pane
        happens to be. Anything looking for a phrase would miss it whenever the
        split landed inside one.
        """
        return self._run("capture-pane", "-p", "-J", "-t", name, "-S", "-3000", check=False)

    def screen(self, name: str) -> str:
        """Just what is on screen now, without the scrollback behind it.

        The caret row is read from this rather than from `capture`: a submitted
        prompt is echoed back into the transcript above, so anything reading the
        history too would find it there and call every submit a success.
        """
        return self._run("capture-pane", "-p", "-t", name, check=False)

    def write(self, name: str, text: str) -> None:
        """Put text in the input box without submitting it.

        `-l` sends it literally, so a command with a slash, a quote or a brace
        is not read as the name of a tmux key.
        """
        self._run("send-keys", "-t", name, "-l", text)

    def submit(self, name: str) -> None:
        """Press Enter, which is a key rather than a character."""
        self._run("send-keys", "-t", name, "Enter")

    def send(self, name: str, text: str) -> None:
        """Type a line into the session, as though the operator had typed it.

        The typing and the Enter are `write` and `submit`; what this adds is
        looking, twice, to see that each of them landed.

        Copy-mode is left first, and this is the choke point for it because every
        button that types into a session comes through here. A pane the reader
        scrolled up in is in copy-mode, where `-l` text is still delivered to the
        mode rather than to the program: every command the board sends begins
        with a slash, and in copy-mode a slash opens the search prompt. So
        pressing Merge on a scrolled-up pane typed "merge 3174" into a
        "(search down)" box and merged nothing.
        """
        self.leave_copy_mode(name)
        self.write(name, text)
        # Look before submitting. A program still starting up accepts no
        # keystrokes and silently drops them, so the board could type a whole
        # command into nothing, press Enter on an empty prompt and report the
        # session started — which is exactly how a work session came up blank
        # with its prompt nowhere. Checking the text is actually in the input
        # box turns a silent loss into a retry.
        if not self._echoed(name, text):
            self.write(name, text)
        self.submit(name)
        # And look again, because pressing Enter is not the same as the line
        # having been submitted. A prompt left sitting in the box with the
        # session reported as started is the same silent failure one step
        # later, and the operator's only clue is that nothing ever runs.
        if not self._submitted(name, text):
            self.submit(name)

    def _probe(self, text: str) -> str:
        """The leading fragment of `text` to look for on screen.

        Whitespace is collapsed and only the opening is kept: the input box
        wraps long lines and redraws them with its own padding, so the full
        string rarely appears verbatim while the opening never fails to.
        """
        return " ".join(text.split())[:24]

    def _echoed(self, name: str, text: str) -> bool:
        """Whether what was typed reached the pane, waited for rather than sampled.

        This used to be a single capture taken the instant after the keystrokes
        went out, which is a race against the program's next redraw and not a
        check of anything. Losing that race meant retyping a line that had in
        fact arrived, and the box was then holding the prompt twice.
        """
        probe = self._probe(text)
        if not probe:
            return True
        return self._wait_for(name, lambda pane: probe in " ".join(pane.split()))

    def _submitted(self, name: str, text: str) -> bool:
        """Whether the typed line has left the input box.

        The box is the row carrying the caret, and it is read on its own rather
        than against the whole pane: a submitted prompt is echoed back into the
        transcript above, so anything looking at the pane as a whole would find
        it there and call every submit a success.

        A pane drawing no caret at all answers `True`. That is not a program
        holding an unsubmitted line, and pressing Enter into something whose
        shape is not understood is worse than leaving it alone.
        """
        probe = self._probe(text)
        if not probe:
            return True
        return self._wait_for(name, lambda pane: probe not in input_line(pane))

    def _wait_for(
        self, name: str, done: Callable[[str], bool], timeout: float = SETTLE_TIMEOUT
    ) -> bool:
        """Poll the pane until `done` accepts it, or give up and say so.

        `done` is handed the capture as tmux gave it, rows intact, because one
        caller reads the pane as a whole and the other reads a single row of it.
        """
        deadline = time.time() + timeout
        while True:
            if done(self.screen(name)):
                return True
            if time.time() >= deadline:
                return False
            time.sleep(SETTLE_POLL_SECONDS)

    def wait_until_ready(self, name: str, timeout: float) -> bool:
        """Block until the pane's program can be typed into, or give up.

        Replaces guessing a fixed number of seconds. The old fixed wait was
        measured on an idle machine and held there — but this machine runs
        parallel builds, and the same launch that draws its prompt in under two
        seconds idle takes far longer under load. A budget that is usually
        enough fails exactly when the machine is busiest, and it fails
        silently, which is the worst shape available.

        Readiness is the prompt caret being drawn. Returning `False` on the
        timeout rather than raising lets the caller type anyway and report
        honestly, which beats refusing to start a session that may be a second
        from ready.
        """
        deadline = time.time() + timeout
        while time.time() < deadline:
            pane = self.screen(name)
            if any(marker in pane for marker in READY_MARKERS):
                return True
            time.sleep(READY_POLL_SECONDS)
        return False

    # -- what the board actually asks for ----------------------------------

    def ensure(
        self, pr: str | int, cwd: Path, command: str, kind: str = "main"
    ) -> tuple[str, bool]:
        """The session for this PR, created if it is not there, and touched.

        Returns `(name, started)`. `started` is what a caller needs to know
        before typing into it: a program that has only just been launched has
        not drawn its prompt yet, and keystrokes sent before it does are simply
        lost. Without this the caller cannot tell a session it must wait for from
        one that has been sitting there for an hour.
        """
        name = session_name(pr, kind)
        started = False
        if self.exists(name):
            # A session whose Claude exited is still the right session; it just
            # needs its process back. Recreating it would lose the history that
            # is the reason for keeping it.
            if self.dead(name):
                self.respawn(name, cwd, command)
                started = True
            self.touch(name)
        else:
            self.create(name, cwd, command)
            started = True
        return name, started

    def restart(self, pr: str | int, cwd: Path, command: str, kind: str) -> str:
        """Replace this PR's session of that kind with a fresh one.

        A review is not resumed: it is asked again. Carrying the previous
        review's conversation into the next one is what makes a second `/check`
        answer about the first one's findings instead of the current diff.
        """
        name = session_name(pr, kind)
        self.kill(name)
        self.create(name, cwd, command)
        return name

    def reap(
        self,
        *,
        open_prs: set[str] | None = None,
        ttl: float | None = None,
        now: float | None = None,
    ) -> list[str]:
        """Kill only what nobody can still want. There is no count bound.

        Two rules, both answers about whether anybody could still want the
        session: one whose pull request is no longer open (merged is done),
        and one nobody has opened for `ttl`. The count bound that used to be
        the third rule is gone by the operator's ruling — it evicted the
        coldest parked session for every new one created past the cap, which
        destroyed real work the moment a busy night opened a fleet of new
        sessions. The board never kills a session to save memory.

        `open_prs` of `None` means *the board could not find out*, which is not
        the same as *no pull requests are open*: a failed GitHub read must never
        be read as licence to kill every session. That rule is skipped entirely
        rather than applied to an empty set.
        """
        now = now if now is not None else time.time()
        killed: list[str] = []
        for session in self.sessions():
            closed = open_prs is not None and session.pr not in open_prs
            abandoned = ttl is not None and session.touched and (now - session.touched) > ttl
            if closed or abandoned:
                self.kill(session.name)
                killed.append(session.name)
        return killed
