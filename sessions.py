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

import os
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
TOUCHED = "@patchly_touched"
# What the LRU keeps warm. Past this the coldest is killed, because every live
# session is a Claude process holding context and a share of this machine.
#
# Overridable because the right number is a property of how somebody works, not
# of this code: a dozen open pull requests plus a handful of work sessions sits
# at the default exactly, and a pool pinned at its cap evicts something on every
# single open, which reads as the board destroying sessions at random.
DEFAULT_KEEP = int(os.environ.get("PATCHLY_BOARD_KEEP_SESSIONS", 0) or 20)
# How long a session must have been silent before eviction may consider it idle.
#
# Fifteen minutes, not the seconds it looks like it should be. A Claude prints
# continuously while it is *typing*, but it prints nothing at all while it waits
# — on a build, on a subagent, on a long tool call — and those waits run to
# minutes. Measured on a live board, a 45s floor called 13 of 20 sessions idle,
# several of them quiet for barely a minute and plainly mid-task.
#
# The 45s figure came from the converge panel, which asks a different question:
# there, silence means the loop has stopped. Here it only means nothing was
# printed, which is not the same as nothing happening. Erring long is cheap —
# the cap still bounds the pool, and an abandoned session is silent forever, so
# it is still reached.
WORKING_QUIET_SECONDS = 900.0
# A named buffer, so a paste never consumes or reorders whatever the operator
# has in tmux's own buffer stack.
PASTE_BUFFER = "patchly-board-paste"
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


def session_name(pr: str | int, kind: str = "main") -> str:
    """The tmux name for a PR's session of that kind.

    `main` carries no suffix so the common case reads as `patchly-pr-3049`.
    The `work` kind is the one non-PR family: a `/pr` run started from the
    board's todo list, which exists before any pull request does, keyed by the
    todo's id instead of a number (`patchly-work-<id>`).
    """
    pr = str(pr).strip()
    if kind == "work":
        if not WORK_ID_RE.match(pr):
            raise SessionError("a work session needs a todo id")
        return f"{WORK_PREFIX}{pr}"
    if not pr.isdigit():
        raise SessionError("a session belongs to a pull request number")
    if not KIND_RE.match(kind):
        raise SessionError(f"'{kind}' is not a session kind")
    return f"{PREFIX}{pr}" if kind == "main" else f"{PREFIX}{pr}-{kind}"


def parse_name(name: str) -> tuple[str, str] | None:
    """`(pr, kind)` for a session this module owns, or None for anything else."""
    if name.startswith(WORK_PREFIX):
        wid = name[len(WORK_PREFIX) :]
        return (wid, "work") if WORK_ID_RE.match(wid) else None
    if not name.startswith(PREFIX):
        return None
    rest = name[len(PREFIX) :]
    pr, _, kind = rest.partition("-")
    if not pr.isdigit():
        return None
    return pr, (kind or "main")


class Tmux:
    """The tmux server these sessions live on.

    Every call goes through `_run`, so a test can point the whole module at a
    throwaway socket and drive the real tmux rather than a mock of it.
    """

    def __init__(
        self,
        socket: str = SOCKET,
        keep: int | None = None,
        quiet_floor: float | None = None,
    ) -> None:
        self.socket = socket
        # Resolved from the module here rather than taken as a default argument:
        # Python binds defaults once at definition time, so a config applied
        # after import would have been read as if it had never been set — a
        # setting that silently does nothing is worse than not having one.
        self.keep = DEFAULT_KEEP if keep is None else keep
        # How long a session must have been silent before eviction may touch it.
        # Injected so a test can ask for the plain LRU ordering (`0`, nothing
        # counts as working) or for the protection (a floor it can outwait),
        # without either depending on how fast the suite happens to run.
        self.quiet_floor = WORKING_QUIET_SECONDS if quiet_floor is None else quiet_floor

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

    def enable_scrolling(self) -> None:
        """Let the wheel scroll the session's real history.

        The page's terminal only ever holds the visible screen — the PTY
        carries redraws, not a transcript — so the scrollback is tmux's, and
        without mouse mode a wheel never reaches it: it scrolls xterm's own
        near-empty buffer, which reads as the screen twitching a few lines.
        With mouse on, wheeling up enters tmux copy-mode over the pane's
        history and wheeling back down past the bottom leaves it again.

        Global on the server so it also covers sessions that already exist,
        and safe to repeat. The history limit applies to panes created after
        it is set, which is why it is worth setting on every call rather than
        once: the server outlives any one create.
        """
        self._run("set-option", "-g", "mouse", "on", check=False)
        self._run("set-option", "-g", "history-limit", "50000", check=False)
        # A session sizes from `default-size` until its first client attaches
        # (`window-size latest` has nothing to follow yet), and tmux's default
        # is 80x24. A review session starts printing immediately, so its whole
        # opening stretch got hard-wrapped at 80 columns — baked into history,
        # never reflowed, and visible as weirdly narrow text the moment anyone
        # scrolls up. Wide-by-default matches the board terminal's real
        # viewport; an attaching client still resizes to its own size.
        self._run("set-option", "-g", "default-size", "230x50", check=False)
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
        """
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
        # stale 80x24 client pins the session to 80x24 however large the reader's
        # window is — which shows up as a small rectangle of output in the corner
        # of a much bigger terminal. `latest` follows the most recently active
        # client instead, and `aggressive-resize` lets the window follow it.
        self._run("set-option", "-t", name, "window-size", "latest", check=False)
        self._run("set-option", "-w", "-t", name, "aggressive-resize", "on", check=False)
        self._run("respawn-pane", "-k", "-t", f"{name}.0", "-c", str(cwd), command)
        self.touch(name, now)

    def respawn(self, name: str, command: str) -> None:
        """Put the command back in a pane whose process has exited."""
        self._run("respawn-pane", "-k", "-t", f"{name}.0", command, check=False)

    def dead(self, name: str) -> bool:
        """Whether the session's pane is sitting on an exited process."""
        out = self._run("list-panes", "-t", name, "-F", "#{pane_dead}", check=False)
        return out.strip().startswith("1")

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
        """
        return self._run("capture-pane", "-p", "-t", name, "-S", "-3000", check=False)

    def send(self, name: str, text: str) -> None:
        """Type a line into the session, as though the operator had typed it.

        `-l` sends the text literally, so a command with a slash, a quote or a
        brace is not read as a tmux key name. The newline is sent separately for
        the same reason: `Enter` is a key, not a character.

        Copy-mode is left first, and this is the choke point for it because every
        button that types into a session comes through here. A pane the reader
        scrolled up in is in copy-mode, where `-l` text is still delivered to the
        mode rather than to the program: every command the board sends begins
        with a slash, and in copy-mode a slash opens the search prompt. So
        pressing Merge on a scrolled-up pane typed "merge 3174" into a
        "(search down)" box and merged nothing.
        """
        self.leave_copy_mode(name)
        self._run("send-keys", "-t", name, "-l", text)
        # Look before submitting. A program still starting up accepts no
        # keystrokes and silently drops them, so the board could type a whole
        # command into nothing, press Enter on an empty prompt and report the
        # session started — which is exactly how a work session came up blank
        # with its prompt nowhere. Checking the text is actually in the input
        # box turns a silent loss into a retry.
        if not self._echoed(name, text):
            self._run("send-keys", "-t", name, "-l", text)
        self._run("send-keys", "-t", name, "Enter")
        # And look again, because pressing Enter is not the same as the line
        # having been submitted. A prompt left sitting in the box with the
        # session reported as started is the same silent failure one step
        # later, and the operator's only clue is that nothing ever runs.
        if not self._submitted(name, text):
            self._run("send-keys", "-t", name, "Enter")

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
        return self._wait_for(name, lambda pane: probe not in self._input_line(pane))

    def _wait_for(
        self, name: str, done: Callable[[str], bool], timeout: float = SETTLE_TIMEOUT
    ) -> bool:
        """Poll the pane until `done` accepts it, or give up and say so.

        `done` is handed the capture as tmux gave it, rows intact, because one
        caller reads the pane as a whole and the other reads a single row of it.
        """
        deadline = time.time() + timeout
        while True:
            if done(self._run("capture-pane", "-p", "-t", name, check=False)):
                return True
            if time.time() >= deadline:
                return False
            time.sleep(SETTLE_POLL_SECONDS)

    @staticmethod
    def _input_line(pane: str) -> str:
        """The caret row of a captured pane, whitespace collapsed."""
        rows = [row for row in pane.splitlines() if row.strip().startswith(PROMPT_CARET)]
        return " ".join(rows[-1].split()) if rows else ""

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
            pane = self._run("capture-pane", "-p", "-t", name, check=False)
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
                self.respawn(name, command)
                started = True
            self.touch(name)
        else:
            self.create(name, cwd, command)
            self.prune()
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
        self.prune()
        return name

    def working(self, name: str) -> bool:
        """Whether this session is mid-task right now.

        Unknown counts as working. The question is only ever asked to decide
        whether to kill something, so a tmux that will not answer must not be
        read as permission.
        """
        if self.quiet_floor <= 0:
            return False
        quiet = self.quiet_for(name)
        return quiet is None or quiet < self.quiet_floor

    def _evictable(self, live: list[Session]) -> list[Session]:
        """The sessions past the limit that may actually be killed, coldest first.

        `touched` is set when a session is created and when it is opened, and by
        nothing else — so "coldest" means *least recently looked at*, which is
        not the same as least recently useful. A session left running an hour ago
        while its Claude worked is the coldest thing here and the worst possible
        thing to kill, which is exactly what happened: opening anything at a full
        pool destroyed whatever had been grinding away unattended.

        So the order still decides who is asked first, but a session that is
        working is skipped and the next-coldest considered in its place. If
        everything over the limit is working, nothing is killed and the pool is
        allowed over its cap until something finishes. Running one session over
        a soft limit costs a little memory; killing work costs the work.
        """
        excess = len(live) - self.keep
        if excess <= 0:
            return []
        doomed: list[Session] = []
        for session in reversed(live):
            if len(doomed) >= excess:
                break
            if self.working(session.name):
                continue
            doomed.append(session)
        return doomed

    def prune(self) -> list[str]:
        """Kill the coldest idle sessions past the keep-warm limit.

        Returns what was killed, so the caller can say so rather than having a
        session disappear with no account of why.
        """
        live = self.sessions()
        killed = []
        for session in self._evictable(live):
            self.kill(session.name)
            killed.append(session.name)
        return killed

    def reap(
        self,
        *,
        open_prs: set[str] | None = None,
        ttl: float | None = None,
        now: float | None = None,
    ) -> list[str]:
        """Kill what nobody can still want, then bound what is left.

        The count limit alone is not enough to stop these accumulating. It only
        bites when a new session is opened, so twenty sessions left behind by a
        day's work stay live indefinitely, each one a Claude process holding its
        context. Three rules, cheapest and most certain first:

        1. A session whose pull request is no longer open. Merged is done.
        2. A session nobody has opened for `ttl`.
        3. Whatever is still over the keep-warm count, coldest **idle** first.

        Rules 1 and 2 are answers about whether anybody could still want the
        session, so they hold whatever it is doing. Rule 3 is only a resource
        bound, and a bound is never worth interrupting live work for, so it
        skips a session that is mid-task exactly as `prune` does.

        `open_prs` of `None` means *the board could not find out*, which is not
        the same as *no pull requests are open*: a failed GitHub read must never
        be read as licence to kill every session. Rule 1 is skipped entirely
        rather than applied to an empty set.
        """
        now = now if now is not None else time.time()
        killed: list[str] = []
        keep: list[Session] = []
        for session in self.sessions():
            closed = open_prs is not None and session.pr not in open_prs
            abandoned = ttl is not None and session.touched and (now - session.touched) > ttl
            if closed or abandoned:
                self.kill(session.name)
                killed.append(session.name)
            else:
                keep.append(session)
        for session in self._evictable(keep):
            self.kill(session.name)
            killed.append(session.name)
        return killed
