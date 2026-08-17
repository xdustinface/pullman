"""The board's only write.

Everything else the board does is a read. Reordering the build queue is the one
exception, and it is deliberately narrow: a fixed argv, no shell, every argument
validated against a pattern or a literal set before the process is created, and
the control script itself doing the compare-and-swap that decides whether the
call names the waiter the caller thought it did.

A pid that fails validation never reaches `subprocess`, so a malformed request
cannot become an argument at all, let alone a command.
"""

from __future__ import annotations

import contextlib
import os
import re
import shutil
import signal
import subprocess
import tempfile
import time
import uuid
from dataclasses import dataclass
from pathlib import Path

import sessions
import todos
import workflow

PID_RE = re.compile(r"^[0-9]{1,7}$")
ARRIVAL_RE = re.compile(r"^[0-9]{1,12}$")
PRIORITIES = ("high", "normal")
# A pool name reaches argv, so it is held to the same standard as every other
# argument even though it comes from the operator's own config file.
POOL_ARG_RE = re.compile(r"^[A-Za-z0-9._-]{1,32}$")
TIMEOUT_SECONDS = 20.0


class ActionError(Exception):
    """A request the board refuses before running anything."""

    def __init__(self, message: str, status: int = 400) -> None:
        super().__init__(message)
        self.status = status


@dataclass(frozen=True)
class ActionResult:
    ok: bool
    exit_code: int
    message: str
    command: list[str]


PLATFORMS = ("ios", "android")
PR_RE = re.compile(r"^[0-9]{1,7}$")
# What a git ref may be built from. Deliberately the same set `app-run.sh`
# already refuses anything outside, so a ref the runner would reject is refused
# here with something to read rather than dying inside a detached build.
REF_RE = re.compile(r"^[A-Za-z0-9._/-]{1,120}$")
# iOS runs target the phone or one of the pinned simulator profiles; Android
# targets an adb serial, whose alphabet includes a wireless serial's dots,
# colons and dashes.
IOS_DEVICES = ("phone", "latest", "se", "ios18", "ios17", "ios16", "ios15")
ANDROID_SERIAL_RE = re.compile(r"^[A-Za-z0-9._:-]{1,64}$")


def list_devices() -> dict:
    """What a run can target, per platform.

    The iOS side is the pinned set — the phone plus the pool's simulator
    profiles — because those are the only targets the runner accepts. The
    Android side is read live from adb, so the picker never offers a phone
    that is not actually attached.
    """
    ios = [
        {"id": "phone", "label": "iPhone (None)"},
        # Resolved at run time rather than pinned, so this row keeps naming the
        # current OS after the next one ships.
        {"id": "latest", "label": "iPhone · newest iOS · simulator"},
        {"id": "se", "label": "iPhone SE · iOS 26 · simulator"},
        {"id": "ios18", "label": "iPhone Xs · iOS 18 · simulator"},
        # Unpinned, and labelled as such: the deployment floor is iOS 17, so any
        # iPhone on it is the point rather than one particular handset.
        {"id": "ios17", "label": "iPhone · iOS 17 · simulator"},
        {"id": "ios16", "label": "iPhone Xs · iOS 16 · simulator"},
        {"id": "ios15", "label": "iPhone 7 · iOS 15 · simulator"},
    ]
    android = []
    adb = shutil.which("adb") or "/opt/homebrew/share/android-commandlinetools/platform-tools/adb"
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv
            [adb, "devices", "-l"], capture_output=True, text=True, timeout=10
        )
        for line in proc.stdout.splitlines()[1:]:
            parts = line.split()
            if len(parts) < 2 or parts[1] != "device":
                continue
            serial = parts[0]
            if serial.startswith("emulator-") or not ANDROID_SERIAL_RE.match(serial):
                continue
            model = next((p.split(":", 1)[1] for p in parts if p.startswith("model:")), "")
            android.append({"id": serial, "label": f"{model or 'phone'} ({serial[:24]})"})
    except (OSError, subprocess.TimeoutExpired):
        pass
    return {"ios": ios, "android": android}


def set_clipboard(payload: dict) -> ActionResult:
    """Put text on this machine's clipboard.

    The browser cannot do this itself for a terminal selection: the write lands
    long after the mouse gesture that caused it, and Safari refuses one that far
    from a user action. The board is same-machine by design, so it hands the
    text to `pbcopy`, which needs no browser and no gesture.

    tmux was already configured to pipe its own copies to `pbcopy`, but that
    binding only fires when tmux owns the drag — and it does not when the
    program in the pane has mouse reporting on, which Claude does. The selection
    then belongs to that program, which publishes it as an escape sequence
    instead, and this is what makes that route land somewhere real.
    """
    text = payload.get("text")
    if not isinstance(text, str) or not text:
        raise ActionError("there is nothing to copy")
    if len(text) > 1_000_000:
        raise ActionError("that is too much to put on the clipboard at once")
    copier = shutil.which("pbcopy")
    if copier is None:
        raise ActionError("this machine has no pbcopy, so the board cannot set the clipboard", 409)
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv, text on stdin
            [copier], input=text, text=True, capture_output=True, timeout=10
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ActionError(f"the clipboard could not be set: {exc}", 409) from exc
    if proc.returncode != 0:
        raise ActionError((proc.stderr or "pbcopy failed").strip(), 409)
    return ActionResult(ok=True, exit_code=0, message=f"copied {len(text)} characters", command=[])


def reveal_path(payload: dict) -> ActionResult:
    """Show a path in Finder, the way Cmd-clicking one in iTerm does.

    A path in terminal output is not a link and cannot become one the browser
    understands: a page served over http may not navigate to `file://`, and no
    web API reveals a file. The board is same-machine by design, so it hands the
    path to `open -R` for the same reason the clipboard goes to `pbcopy`.

    `-R` is load-bearing, not a nicety. Bare `open` would *launch* the path with
    whatever application claims it, so clicking a path in a log could run
    something; `-R` only selects it in Finder and can never execute it. Anything
    that changes this call must keep that property.

    Symlinks are resolved before the existence check so a link into a deleted
    worktree reports as missing rather than opening its stale parent.
    """
    raw = payload.get("path")
    if not isinstance(raw, str) or not raw.strip():
        raise ActionError("there is no path to show")
    candidate = Path(raw.strip())
    if not candidate.is_absolute():
        raise ActionError(
            "only absolute paths can be shown, since the board cannot know the pane's directory"
        )
    try:
        resolved = candidate.resolve()
    except OSError as exc:
        raise ActionError(f"that path could not be resolved: {exc}") from exc
    if not resolved.exists():
        raise ActionError(f"{resolved} does not exist", 404)
    opener = shutil.which("open")
    if opener is None:
        raise ActionError("this machine has no `open`, so the board cannot show a path", 409)
    try:
        proc = subprocess.run(  # noqa: S603 - fixed argv, -R can only reveal, never launch
            [opener, "-R", str(resolved)], capture_output=True, text=True, timeout=10
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise ActionError(f"that path could not be shown: {exc}", 409) from exc
    if proc.returncode != 0:
        raise ActionError((proc.stderr or "open failed").strip(), 409)
    return ActionResult(ok=True, exit_code=0, message=f"showed {resolved.name}", command=[])


def start_run(runner: Path | None, repo_root: Path, run_dir: Path, payload: dict) -> ActionResult:
    """Build a pull request, or a bare ref, and put it on the user's own device.

    Unlike the queue rewrite above this cannot be awaited: a build runs for
    minutes, so the child is detached and the caller is told it started, not
    how it went. Progress is reported the same way it is for a run started from
    the command line — through the run-status files the board already reads —
    so there is one answer to "how is it going", not two.
    """
    platform = str(payload.get("platform", "")).strip()
    pr = str(payload.get("pr", "")).strip()
    ref = str(payload.get("ref", "")).strip()

    if platform not in PLATFORMS:
        raise ActionError(f"platform must be one of {', '.join(PLATFORMS)}")
    # A run names a pull request or a ref, never both: `app-run.sh` takes one or
    # the other and silently prefers one if handed two, so the ambiguity is
    # refused here rather than resolved by whichever the script happens to read.
    if pr and ref:
        raise ActionError("a run names either a pull request or a ref, not both")
    if not pr and not ref:
        raise ActionError("a run must name a pull request or a ref")
    if pr and not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    if ref and not REF_RE.match(ref):
        raise ActionError("ref must be a branch name or commit")
    device = str(payload.get("device", "")).strip()
    if device:
        if platform == "ios" and device not in IOS_DEVICES:
            raise ActionError(f"an ios device must be one of {', '.join(IOS_DEVICES)}")
        if platform == "android" and not ANDROID_SERIAL_RE.match(device):
            raise ActionError("an android device must be an adb serial")
    if runner is None:
        raise ActionError("no runner script is configured", 409)
    if not runner.is_file():
        raise ActionError(f"the runner script {runner} does not exist", 409)

    # Run a snapshot, not the script in the tree. Bash reads a script
    # incrementally as it executes, so editing the file while a run is in flight
    # shifts it underneath and the running instance dies on a syntax error it
    # never had. Copying costs nothing and makes that impossible.
    try:
        snapshot = Path(tempfile.mkdtemp(prefix="patchly-app-run-")) / runner.name
        shutil.copy2(runner, snapshot)
    except OSError as exc:
        raise ActionError(f"the runner could not be staged: {exc}", 409) from exc

    _end_previous_run(run_dir, platform)

    argv = [str(snapshot), "--platform", platform, *(["--pr", pr] if pr else ["--ref", ref])]
    if device:
        argv += ["--device", device]
    # The snapshot is not beside its `lib/` and is not inside the repo, so the
    # runner is told where its real home is. Without this it cannot source its
    # status helpers, and the run dies before it can name — let alone write —
    # the log that would have said so.
    env = {
        **os.environ,
        "PATCHLY_APP_RUN_HOME": str(runner.parent),
        # Its stdout is this run's log, so it must not tee into the same file.
        "PATCHLY_APP_RUN_LOG_ATTACHED": "1",
    }

    # Anything the runner says before it redirects its own output belongs in the
    # run log too. Sending it to DEVNULL instead is what turned a broken start
    # into a button that reported success and did nothing.
    log_path = run_dir / f"run-{platform}.log"
    try:
        run_dir.mkdir(parents=True, exist_ok=True)
        # Appended, never truncated: the runner truncates this log itself once it
        # is far enough along to own it, and O_APPEND keeps both writers honest.
        log = log_path.open("ab")
    except OSError as exc:
        raise ActionError(f"the run log could not be opened: {exc}", 409) from exc

    try:
        # Detached into its own session so it outlives this request.
        with log:
            subprocess.Popen(  # noqa: S603 - fixed argv, both arguments pattern-checked above
                ["/bin/bash", *argv],
                cwd=str(repo_root),
                stdin=subprocess.DEVNULL,
                stdout=log,
                stderr=subprocess.STDOUT,
                start_new_session=True,
                env=env,
            )
    except OSError as exc:
        raise ActionError(f"the runner could not be started: {exc}", 409) from exc

    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"started {('#' + pr) if pr else ref} on {platform} — watch the log",
        command=argv,
    )


# What each button sends into the pull request's session. `open` sends nothing:
# it is the session itself that was asked for.
#
# `review` is the one that replaces rather than resumes. A second review has to
# judge the current diff, and it cannot do that from a conversation that already
# holds the last review's findings. `fix` then lands in that same review session
# on purpose, because `/fix` acts on what `/check` found earlier in the
# conversation — put it anywhere else and it has nothing to work from.
SESSION_ACTIONS = {
    "open": {"kind": "main", "send": None, "fresh": False},
    "review": {"kind": "review", "send": "/check {pr}", "fresh": True},
    "fix": {"kind": "review", "send": "/fix", "fresh": False},
    # The review-and-fix loop. It runs in its own session (interaction happens
    # there — escalations ask real questions), always in the branch's worktree:
    # /converge will not create one, and running it in the main checkout would
    # converge whatever branch happens to be checked out there.
    "converge": {"kind": "converge", "send": "/converge", "fresh": True, "needs_worktree": True},
    "rebase": {"kind": "main", "send": "/rebase dev", "fresh": False},
    # Merge runs the /merge skill — merge, worktree teardown, branch deletion —
    # not a bare `gh pr merge`. Its session lives in the main checkout rather
    # than the pull request's worktree, because tearing down the directory you
    # are standing in is exactly the kind of thing /merge does.
    "merge": {"kind": "merge", "send": "/merge {pr}", "fresh": True, "home": "repo"},
    # Bringing a reclaimed session back: `open`, but for a kind other than
    # `main`. Nothing is sent and no id is minted, so the conversation reopens
    # where it stopped instead of being replaced. `review` and `converge` are
    # exactly the two whose own buttons mint a fresh id, which is what otherwise
    # leaves a finished conversation on disk with no way back to it — its output
    # is kept and readable, but there is no way to ask it anything.
    "reopen-review": {"kind": "review", "send": None, "fresh": False},
    "reopen-converge": {"kind": "converge", "send": None, "fresh": False, "needs_worktree": True},
}
# The actions above that only ever reopen. They must refuse when there is
# nothing to reopen, rather than quietly minting an id and opening an empty
# session: a button called "Bring back" that starts a blank conversation is
# worse than no button, because the output it appeared beside is still on screen.
REOPEN_ACTIONS = ("reopen-review", "reopen-converge")
# Bypass rather than auto: the classifier's per-command round trip is a token
# cost on sessions that are almost entirely shell, and deny rules still apply in
# this mode, which is where the guardrails live.
CLAUDE_CMD = "claude --permission-mode bypassPermissions"


def _conversation_on_disk(cwd: Path, cid: str) -> bool:
    """Whether Claude holds a stored conversation for this id in this tree.

    Claude keeps each conversation under a per-directory store whose name is
    the directory's path with every non-alphanumeric collapsed to a dash.
    Checking before resuming is what keeps the choice deterministic: a stored
    conversation is resumed, an absent one is started fresh, and the pane never
    opens on a resume error for a conversation the OS has since cleaned away.
    """
    project = re.sub(r"[^A-Za-z0-9]", "-", str(cwd))
    return (Path.home() / ".claude" / "projects" / project / f"{cid}.jsonl").is_file()


def resumable_conversation(pr: str, kind: str, cwd: Path) -> bool:
    """Whether this kind's conversation could actually be reopened.

    Both halves have to hold: the board must still remember an id for the kind
    (a fresh review mints a new one and forgets its predecessor), and Claude
    must still have that conversation on disk. Offering to bring back something
    that would open empty is the failure this exists to prevent, so the page
    asks this before drawing the button and the action asks it again before
    acting on one.
    """
    cid = workflow.claude_id(pr, kind)
    return bool(cid) and _conversation_on_disk(cwd, cid)


def _claude_command(pr: str, kind: str, cwd: Path, fresh: bool) -> str:
    """The command a session speaks Claude with, keyed to a durable conversation.

    Every session gets a conversation id the board chose and remembered, so the
    keep-warm bound can reclaim the process while the conversation survives on
    disk: reopening the pull request resumes it where it stopped. `fresh` mints
    a new id, which is how a review replaces its predecessor's conversation
    rather than resuming it.
    """
    cid = None if fresh else workflow.claude_id(pr, kind)
    if not cid:
        cid = str(uuid.uuid4())
        workflow.set_claude_id(pr, kind, cid)
        return f"{CLAUDE_CMD} --session-id {cid}"
    if _conversation_on_disk(cwd, cid):
        return f"{CLAUDE_CMD} --resume {cid}"
    return f"{CLAUDE_CMD} --session-id {cid}"


# How long to wait for Claude to draw its prompt before typing into it anyway.
#
# A ceiling, not a delay: `wait_until_ready` returns the moment the prompt is
# there, so an idle machine pays under two seconds. It replaced a flat 4-second
# sleep, which was measured on an idle machine and then held on a machine that
# runs parallel builds — so the budget was usually generous and ran out exactly
# when the machine was busiest. A work session came up blank that way: the whole
# `/pr` line was typed into a program that was not listening yet, Enter was
# pressed on an empty prompt, and the board reported it started.
CLAUDE_BOOT_TIMEOUT = 30.0


def session_action(
    repo_root: Path, payload: dict, cwd: Path | None = None, tmux: object | None = None
) -> ActionResult:
    """Open a pull request's Claude session, or type a command into it.

    `cwd` is the pull request's own worktree when the board knows of one, and it
    matters more than it looks: a session opened in the wrong tree would have
    `/rebase` rebase whichever branch happens to be checked out there, and
    `/check` read a diff belonging to something else. Falling back to the main
    checkout is the honest default — wrong branch, but not a *different* branch's
    work.
    """
    pr = str(payload.get("pr", "")).strip().lstrip("#")
    action = str(payload.get("action", "open")).strip()
    if not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    if action not in SESSION_ACTIONS:
        raise ActionError(f"action must be one of {', '.join(SESSION_ACTIONS)}")

    spec = SESSION_ACTIONS[action]
    engine = tmux if tmux is not None else sessions.Tmux()
    if not engine.available():
        raise ActionError("tmux is not installed, so the board cannot hold sessions", 409)
    if action == "merge" and engine.exists(sessions.session_name(pr, "review")):
        # A live review session already holds the whole pull request — /merge
        # even falls back to "the PR /check reviewed in this conversation" — so
        # the merge runs there rather than in a third Claude. Safe because
        # /merge tears the worktree down as its final chained act, after
        # everything that needs a working shell has run.
        spec = {"kind": "review", "send": spec["send"], "fresh": False}
    if spec.get("needs_worktree") and not (cwd and cwd.is_dir()):
        raise ActionError(
            "converge needs the branch's worktree and this pull request has none — "
            "it will not create one",
            409,
        )
    at_home = spec.get("home") == "repo"
    where = repo_root if at_home or not (cwd and cwd.is_dir()) else cwd

    if action in REOPEN_ACTIONS and not resumable_conversation(pr, spec["kind"], where):
        raise ActionError("there is no saved conversation to bring back", 409)

    command = _claude_command(pr, spec["kind"], where, spec["fresh"])
    try:
        if spec["fresh"]:
            # The recorded verdict describes the review being replaced, so it
            # goes before the new one starts — a queue still coloured by the
            # old review while a new one runs would be answering the wrong
            # question.
            workflow.clear_review(pr)
            name = engine.restart(pr, where, command, spec["kind"])
            started = True
        else:
            name, started = engine.ensure(pr, where, command, spec["kind"])
        if spec["send"]:
            # Claude has to have drawn its prompt before it can be typed into.
            # Keystrokes sent to a program still starting up are dropped, which
            # showed up as a command sitting in the input with its Enter lost.
            if started:
                engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
            engine.send(name, spec["send"].format(pr=pr))
    except sessions.SessionError as exc:
        raise ActionError(f"the session could not be prepared: {exc}", 409) from exc

    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"{action} on #{pr}",
        command=[name, spec["send"].format(pr=pr) if spec["send"] else "(attach only)"],
    )


def todo_action(repo_root: Path, payload: dict) -> tuple[ActionResult, str | None]:
    """The board's saved-prompt list: add, remove, start.

    Returns the result plus the work session's name when one was started, so
    the page can open its terminal straight away. Starting spawns a fresh
    session in the main checkout running `/pr <prompt>`: /create makes its own
    worktree off the trunk, so the main checkout is the right place to stand,
    and the session is interactive so the plan approval happens in the page's
    terminal like every other session.
    """
    action = str(payload.get("action", "")).strip()
    if action == "add":
        prompt = str(payload.get("prompt", "")).strip()
        if not prompt:
            raise ActionError("the prompt is empty")
        if len(prompt) > todos.MAX_PROMPT:
            raise ActionError("that prompt is too long to save")
        item = todos.add(prompt)
        if payload.get("start"):
            return _todo_start(repo_root, item)
        return ActionResult(True, 0, "saved", []), None
    if action == "remove":
        removed = todos.remove(str(payload.get("id", "")))
        # The id rides back so the page can offer an undo, and the message
        # names the prompt: "removed" alone gives a misclick nothing to
        # recognise, which is how one went missing without being noticed.
        if removed is None:
            # "Already gone" is the truth for a second press of Remove, and a
            # lie for a call that never named a saved prompt: it reported a
            # removal that could not have happened, which is how a caller
            # passing the wrong key stayed hidden. The trash is what tells the
            # two apart.
            if todos.was_removed(str(payload.get("id", ""))):
                return ActionResult(True, 0, "already gone", []), None
            raise ActionError("no saved prompt with that id")
        short = removed["prompt"][:48] + ("…" if len(removed["prompt"]) > 48 else "")
        return ActionResult(True, 0, f"removed “{short}”", [removed["id"]]), None
    if action == "restore":
        item = todos.restore(str(payload.get("id", "")))
        return ActionResult(bool(item), 0, "restored" if item else "nothing to restore", []), None
    if action == "start":
        wanted = str(payload.get("id", ""))
        item = next((i for i in todos.load() if i["id"] == wanted), None)
        if item is None:
            raise ActionError("no saved prompt with that id")
        return _todo_start(repo_root, item)
    raise ActionError("action must be add, remove, restore or start")


def _todo_start(repo_root: Path, item: dict) -> tuple[ActionResult, str]:
    """Start this prompt's `/pr` session, or bring an existing one back.

    Never `fresh`: the conversation id is remembered, so a work session whose
    Claude has exited resumes where it stopped rather than starting the same
    work over from an empty context. The prompt is typed only the first time
    for the same reason — a resumed conversation already has it.
    """
    engine = sessions.Tmux()
    if not engine.available():
        raise ActionError("tmux is not installed, so the board cannot hold sessions", 409)
    first_time = not item.get("started_at")
    # Whether there is really a conversation to come back to, asked before the
    # session is made. `_claude_command` falls back to a fresh id when there is
    # not, which is right — resuming a conversation the OS has cleaned away
    # would leave a dead pane — but it is silent, and "its conversation resumed"
    # was reported either way. A conversation goes missing under a remembered id
    # more easily than it looks: they are filed by the directory Claude ran in,
    # so moving the board to a different checkout strands every earlier one.
    # Anchored on the main checkout, never on whichever tree this board happens
    # to run from. A work session has no worktree of its own — unlike a pull
    # request's, which must run in its branch — so there is nothing to gain from
    # the board's own root and a great deal to lose: a session started from a
    # worktree files its transcript under that directory, and every other board
    # then looks in the right place, finds nothing, and starts an empty
    # conversation under the same id. The work survives on disk and is
    # unreachable, which to the person looking at it is indistinguishable from
    # destroyed.
    home = todos.main_checkout(repo_root)
    resuming = resumable_conversation(item["id"], "work", home)
    try:
        name, started = engine.ensure(
            item["id"],
            home,
            _claude_command(item["id"], "work", home, fresh=False),
            "work",
        )
        # Typed whenever the conversation behind the session is empty, not only
        # the very first time. A prompt whose conversation could not be found
        # otherwise opened a blank Claude that was never told what to work on —
        # the session looked brought back and could do nothing.
        typed = True
        if started and (first_time or not resuming):
            typed = engine.wait_until_ready(name, CLAUDE_BOOT_TIMEOUT)
            # One line: an embedded newline would submit the prompt early,
            # since Enter is how the input is sent.
            engine.send(name, "/pr " + " ".join(item["prompt"].split()))
        todos.mark_started(item["id"], name)
        if started and first_time and not typed:
            # Typed anyway — a prompt a second from being drawn is worth the
            # attempt — but never reported as started when the board could not
            # confirm Claude was listening. A session that silently swallowed
            # its prompt looks identical to one working on it, which is what
            # made the empty session so puzzling to find.
            message = "started, but Claude was slow to wake — check the prompt landed"
        elif started and first_time:
            message = "started — /pr is planning"
        elif started and resuming:
            message = "brought back — its conversation resumed"
        elif started:
            message = "its earlier conversation is gone — started again from the prompt"
        else:
            message = "already running — attaching"
        return ActionResult(True, 0, message, [name]), name
    except sessions.SessionError as exc:
        raise ActionError(f"the work session could not be prepared: {exc}", 409) from exc


ATTACH_SCRIPT = Path(__file__).resolve().parent / "attach-session.sh"


def attach_terminal(name: str) -> None:
    """Open a real terminal window on a session.

    Deliberately the operator's own terminal rather than something rendered in
    the page: a terminal is the one thing a browser is worst at and a terminal
    emulator is best at, so the session gets full keyboard handling, scrollback
    and copy-paste from the first version.

    The window is opened on a wrapper script rather than on `tmux attach`
    itself. A GUI-launched application runs its command with a minimal PATH that
    does not include Homebrew, so naming `tmux` produced "command not found",
    the command exited, and the terminal closed the window it had just opened —
    a red flash and nothing else. tmux's real path is resolved here, where the
    PATH is a real one, and handed over.
    """
    tmux_bin = shutil.which("tmux") or ""
    argv = f"/bin/bash {ATTACH_SCRIPT} {name} {tmux_bin}".strip()
    script = (
        f'tell application "iTerm"\n'
        f"  activate\n"
        f'  create window with default profile command "{argv}"\n'
        f"end tell"
    )
    with contextlib.suppress(OSError, subprocess.SubprocessError):
        subprocess.run(  # noqa: S603 - fixed argv, name built by sessions.session_name
            ["osascript", "-e", script], capture_output=True, timeout=20, check=False
        )


def start_gate(payload: dict, cwd: Path | None = None) -> ActionResult:
    """Start `just gate` for a pull request, detached, with a status record.

    The gate is the expensive half of the workflow and the whole point is that
    the operator chooses when to pay it, so this only ever runs when the
    button is pressed. It runs in the pull request's own worktree for the same
    reason the sessions do: a gate in the wrong tree attests the wrong branch.
    """
    pr = str(payload.get("pr", "")).strip().lstrip("#")
    sha = str(payload.get("sha", "")).strip()
    if not PR_RE.match(pr):
        raise ActionError("pr must be a pull request number")
    where = cwd if cwd and cwd.is_dir() else None
    if where is None:
        raise ActionError(
            "this pull request has no local worktree, so there is nowhere to run its gate", 409
        )

    record = workflow._load(pr)  # noqa: SLF001 - same package, shared store
    gate = record.get("gate") or {}
    if gate and workflow._gate_state(gate) == "running":  # noqa: SLF001
        raise ActionError("a gate is already running for this pull request", 409)

    workflow.directory().mkdir(parents=True, exist_ok=True)
    log = workflow.directory() / f"gate-{pr}.log"
    exit_file = workflow.directory() / f"gate-{pr}.exit"
    with contextlib.suppress(OSError):
        exit_file.unlink()

    # The exit file is written as the wrapper's last act, so "file exists" is
    # exactly "the run finished", with the code saying how.
    script = f'cd "{where}" && just gate; echo $? > "{exit_file}"'
    try:
        with log.open("wb") as sink:
            proc = subprocess.Popen(  # noqa: S603 - fixed template, pr/paths validated above
                ["/bin/bash", "-lc", script],
                stdin=subprocess.DEVNULL,
                stdout=sink,
                stderr=subprocess.STDOUT,
                start_new_session=True,
            )
    except OSError as exc:
        raise ActionError(f"the gate could not be started: {exc}", 409) from exc

    workflow.record_gate(pr, proc.pid, sha, str(log), str(exit_file))
    return ActionResult(
        ok=True,
        exit_code=0,
        message=f"gate started for #{pr} — the queue shows it while it runs",
        command=["just", "gate", str(where)],
    )


def _recorded_owner(run_dir: Path, platform: str) -> int | None:
    """The pid a run recorded for itself, or None when no run file is readable."""
    try:
        text = (run_dir / f"run-{platform}").read_text("utf-8", errors="replace")
        return int(text.split("\n", 1)[0].strip())
    except (OSError, ValueError):
        return None


def _end_previous_run(run_dir: Path, platform: str) -> None:
    """Stop whatever still holds this device before a new run takes it.

    A run outlives its own build: the log stream stays attached until the app is
    closed. It writes the same per-platform status file and log as its
    replacement, so left running it sees the incoming install terminate the old
    app, calls that the end of *its* run, and stamps a terminal phase over the
    run that has just started. The new build then reads as finished while it is
    still going.
    """
    owner = _recorded_owner(run_dir, platform)
    if owner is None:
        return
    try:
        group = os.getpgid(owner)
    except OSError:
        return
    with contextlib.suppress(OSError):
        os.killpg(group, signal.SIGTERM)
    # Wait for it to actually go, so the two never write the same file at once.
    for _ in range(20):
        try:
            os.killpg(group, 0)
        except OSError:
            return
        time.sleep(0.1)


def stop_run(run_dir: Path, platforms: tuple, payload: dict) -> ActionResult:
    """Stop a run: its build, its install, and its log stream.

    The runner is started in its own session, so signalling the group reaches
    every child it spawned — the compiler and the attached log alike. Killing
    only the script would leave a build running with nothing watching it.

    The pid is never taken from the request. It is read from the run this board
    itself recorded, so the endpoint can only ever stop a run it knows about.
    """
    platform = str(payload.get("platform", "")).strip()
    if platform not in platforms:
        raise ActionError(f"platform must be one of {', '.join(platforms)}")

    status = run_dir / f"run-{platform}"
    owner = _recorded_owner(run_dir, platform)
    if owner is None:
        raise ActionError("there is no run recorded for that device", 409)

    try:
        os.killpg(os.getpgid(owner), signal.SIGTERM)
    except ProcessLookupError as exc:
        raise ActionError("that run has already finished", 409) from exc
    except PermissionError as exc:
        raise ActionError("that run belongs to another user", 409) from exc
    except OSError as exc:
        raise ActionError(f"the run could not be stopped: {exc}", 409) from exc

    # Record the outcome here rather than leaving it to the runner's signal
    # handler. Bash defers a trap until the current child returns, and the same
    # signal killed that child, so the handler is not dependable — and a stopped
    # run that still reads "running" is worse than no Stop button.
    try:
        lines = status.read_text("utf-8", errors="replace").split("\n")
        while len(lines) < 10:
            lines.append("")
        lines[8], lines[9] = "stopped", "stopped from the board"
        status.write_text("\n".join(lines[:10]) + "\n", encoding="utf-8")
    except OSError:
        # The signal landed, which is the part that matters. A status file that
        # could not be rewritten is reported by the next poll as an abandoned
        # run, which is not wrong.
        pass

    return ActionResult(ok=True, exit_code=0, message=f"stopped the {platform} run", command=[])


def reprioritize_capability(
    control: Path | None, pool_arg: str | None = None, *, needs_pool_arg: bool = False
) -> str | None:
    """None when this control script can reorder the queue, else why it cannot.

    Detected by reading the resolved script rather than assumed from the config,
    so a checkout that predates the subcommand hides the control and refuses the
    call rather than shelling a command that does not exist. One helper answers
    for both, so what the page offers and what the endpoint accepts cannot drift.
    """
    if control is None:
        return "no control script is configured for this pool"
    if not control.is_file():
        return f"the control script {control} does not exist"
    try:
        text = control.read_text("utf-8", errors="replace")
    except OSError as exc:
        return f"the control script could not be read: {exc}"
    if "reprioritize" not in text:
        return (
            "this control script has no `reprioritize` subcommand, "
            "so queue order cannot be changed from here"
        )
    # A machine with one pool needs no selector: the script's own default is the
    # pool. With more than one, a rewrite that cannot name its queue would land
    # in whichever pool the script defaults to, which is the wrong one by
    # definition, so the control is withheld rather than aimed at a guess.
    if needs_pool_arg:
        if not pool_arg:
            return (
                "this pool is not the control script's default and the board has not "
                "been told how to name it (`control_pool`)"
            )
        if "--pool" not in text:
            return (
                "this control script takes no `--pool` argument, so it has no way to "
                "reorder a queue other than its default one"
            )
    return None


def reprioritize(
    control: Path | None, repo_root: Path, payload: dict, pool_arg: str | None = None
) -> ActionResult:
    """Move one queued build up or down the queue.

    `arrival` is a compare-and-swap, not a convenience: pids are recycled, so a
    board acting on a queue it read two seconds ago could otherwise reorder a
    waiter that no longer exists.
    """
    # Input first, capability second: a malformed request is rejected on its own
    # terms whether or not the machine could have carried it out.
    pid = str(payload.get("pid", "")).strip()
    arrival = str(payload.get("arrival", "")).strip()
    priority = str(payload.get("priority", "")).strip()

    if not PID_RE.match(pid):
        raise ActionError("pid must be a process id (up to seven digits)")
    if not ARRIVAL_RE.match(arrival):
        raise ActionError("arrival must be the waiter's arrival time, as a whole number of seconds")
    if priority not in PRIORITIES:
        raise ActionError(f"priority must be one of {', '.join(PRIORITIES)}")

    refused = reprioritize_capability(control, pool_arg, needs_pool_arg=pool_arg is not None)
    if refused is not None:
        raise ActionError(refused, 409)

    argv = [str(control), "reprioritize"]
    # The pool comes from the board's own config, never from the request, so a
    # caller cannot aim a rewrite at a queue the operator never configured.
    if pool_arg:
        if not POOL_ARG_RE.match(pool_arg):
            raise ActionError("the configured control_pool is not a plain name", 500)
        argv += ["--pool", pool_arg]
    argv += ["--pid", pid, "--arrival", arrival, "--priority", priority]
    try:
        proc = subprocess.run(
            argv,
            cwd=str(repo_root),
            capture_output=True,
            text=True,
            timeout=TIMEOUT_SECONDS,
            check=False,
            shell=False,
        )
    except FileNotFoundError as exc:
        raise ActionError(f"the control script could not be run: {exc}", 409) from exc
    except subprocess.TimeoutExpired as exc:
        raise ActionError(
            f"the control script did not finish within {TIMEOUT_SECONDS:g}s", 504
        ) from exc

    output = (proc.stderr or proc.stdout or "").strip()
    message = output.splitlines()[-1] if output else f"exit {proc.returncode}"
    return ActionResult(
        ok=proc.returncode == 0,
        exit_code=proc.returncode,
        message=message,
        command=argv,
    )
