"""Launching Claude: the command line, the conversation it resumes, and its brief."""

from __future__ import annotations

import json
import re
import shlex
import time
import uuid
from pathlib import Path

import account_moves
import sessions
import settings
import workflow
from config import ClaudeConfig

# How this board launches Claude, from its `[claude]` section. Adopted by the
# board at start, like the session names, because every launch path reads it.
_CLAUDE = ClaudeConfig()
# What `[trunk_red] session_env` puts before the trunk-red lead's Claude, as
# ` NAME=value` words, each value shell-quoted.
_LEAD_ENV = ""

# What the board's prompts switch puts in place of the configured mode.
PROMPTS_OFF_MODE = "bypassPermissions"


def adopt(claude: ClaudeConfig, lead_env: tuple[tuple[str, str], ...] = ()) -> None:
    """Launch every session from now on as `claude` says, the trunk-red lead with `lead_env`."""
    global _CLAUDE, _LEAD_ENV
    _CLAUDE = claude
    _LEAD_ENV = "".join(f" {name}={shlex.quote(value)}" for name, value in lead_env)


def permission_mode() -> str | None:
    """The `--permission-mode` sessions start with, or None for Claude's own prompting.

    The operator's switch beats the config. Switching prompts on drops only a
    configured mode that never asks, and keeps any other one.
    """
    chosen = settings.prompts()
    if chosen == "off":
        return PROMPTS_OFF_MODE
    if chosen == "on" and _CLAUDE.permission_mode == PROMPTS_OFF_MODE:
        return None
    return _CLAUDE.permission_mode


def claude_cmd() -> str:
    """Claude and its permission flag, as a session's launch line starts it."""
    mode = permission_mode()
    return f"{_CLAUDE.command} --permission-mode {mode}" if mode else _CLAUDE.command


# Scrubbed onto the front of every Claude the board launches. The sessions run
# under the zmx daemon, so they inherit *its* environment, not the board's — and
# a daemon that happened to be started from an agent's shell carries
# CLAUDE_CODE_CHILD_SESSION, which makes every Claude born under it silently
# stop saving transcripts ("Transcript saving is off — inherited ... marker").
# A conversation without a transcript cannot be resumed, so the next open finds
# nothing to bring back: to the reader, the session was simply lost. Scrubbing
# in the command itself makes it irrelevant who started the daemon or the board.
#
# The renderer is pinned here for the same reason: per launch, so it binds the
# board's own sessions and leaves the operator's terminal ones alone. Claude's
# classic renderer draws into the terminal's normal buffer and repaints its tail
# region in place, which is the root of the whole history seam — a scrollback
# holding only what scrolled off the top, never the middles of long messages, so
# the board had to rebuild the conversation from the record beside it. The
# fullscreen renderer draws on the alternate screen buffer instead and keeps its
# own history, which it can write back into the scrollback on request.
#
# `CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN` is dropped because it is exported from
# the operator's shell profile to hold their terminal sessions on the classic
# renderer, it is inherited all the way down through the zmx daemon, and it beats
# every other switch wherever it survives — measured: with it inherited neither
# `CLAUDE_CODE_NO_FLICKER=1` nor `--settings '{"tui":"fullscreen"}'` changes the
# renderer, and with it dropped the session enters the alternate screen.
#
# `CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT=1` is the last of them, and it is here
# because the fullscreen renderer sends only the cells that changed between
# frames. That is an incremental update against a model of what the terminal
# already shows, and this terminal is not the one it is talking to: the bytes
# cross a pty, a bounded backlog that can trim, a resume offset, and a filter
# that removes the mouse-mode escapes — so a terminal that falls a frame behind
# is never corrected, and the fragments simply stay. On screen that reads as
# Claude's floating "Jump to bottom" button drawn nine times down the middle of
# a conversation while the session's own renderer holds exactly one. Repainting
# every cell costs bandwidth on a local socket and buys a screen that cannot
# drift.
CLAUDE_ENV_GUARD = (
    "env -u CLAUDE_CODE_CHILD_SESSION -u CLAUDE_CODE_SESSION_ID "
    "-u CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN "
    "CLAUDE_CODE_FORCE_SESSION_PERSISTENCE=1 CLAUDE_CODE_NO_FLICKER=1 "
    "CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT=1"
)


def _conversation_path(cwd: Path, cid: str) -> Path:
    """Where Claude files this conversation for work done in this tree.

    Claude keeps each conversation under a per-directory store whose name is
    the directory's path with every non-alphanumeric collapsed to a dash.
    """
    project = re.sub(r"[^A-Za-z0-9]", "-", str(cwd))
    return Path.home() / ".claude" / "projects" / project / f"{cid}.jsonl"


def conversation_home(cid: str, cwd: Path, home: Path | None = None) -> Path | None:
    """The directory Claude actually filed this conversation under, or None.

    Two candidates, and the second one is not optional. Claude files a
    conversation under the directory the session was *launched* in, and a `/pr`
    run launches in the main checkout (`todos.main_checkout` guarantees it) and
    only then works inside the branch's worktree. So a pull request's own
    conversation routinely lives under the main checkout while the board asks
    about the worktree.

    Looking in one place is not a near miss, it is the worst outcome available:
    the id resolves to nothing, `_claude_command` falls through to `--session-id`,
    and Claude opens an *empty* conversation under that id in the other
    directory. On screen that is indistinguishable from a resume that found
    nothing — and the real conversation, still on disk and often still running,
    now has a second thing wearing its name. That is how a live 5 MB session was
    replaced on screen by a 2 KB blank one.
    """
    for directory in (cwd, home):
        if directory and _conversation_path(directory, cid).is_file():
            return directory
    # Neither, so ask the conversation where it lives. A session launched
    # somewhere the board no longer asks about is otherwise indistinguishable
    # from one that never existed, and the fallback for that is an id Claude
    # refuses.
    return conversation_cwd(cid)


# How much of a transcript to read looking for the directory it was held in.
# The first record carries none, and these files reach tens of megabytes, so it
# is a few records rather than the file.
CONVERSATION_CWD_SCAN = 64


def conversation_cwd(cid: str, existing_only: bool = True) -> Path | None:
    """Where a stored conversation was held, read out of the conversation itself.

    The last resort behind `conversation_home`, and the one that cannot be
    fooled by a session having been launched somewhere the board no longer
    looks: Claude files a conversation under the directory it ran in, and
    records that directory in the transcript. The store is searched for the id
    and the answer read from the file, rather than unmangling a directory name
    whose dashes stand for several characters.

    `existing_only=False` also answers for a directory that is gone, which is
    what a restore needs to put one back: Claude resumes a conversation only
    from the directory it ran in, so that path is the one thing a recreated
    folder has to match.
    """
    if not cid or "/" in cid:
        return None
    root = Path.home() / ".claude" / "projects"
    try:
        found = sorted(root.glob(f"*/{cid}.jsonl"))
    except OSError:
        return None
    for path in found:
        try:
            with path.open("r", encoding="utf-8", errors="replace") as handle:
                for _, line in zip(range(CONVERSATION_CWD_SCAN), handle, strict=False):
                    try:
                        where = json.loads(line).get("cwd")
                    except ValueError:
                        continue
                    if where and (Path(where).is_dir() or not existing_only):
                        return Path(where)
        except OSError:
            continue
    return None


def conversation_exists(cid: str) -> bool:
    """Whether Claude holds a conversation under this id anywhere at all.

    Asked before minting one: `--session-id` on an id Claude already knows is
    refused outright, which leaves the session dead at a shell prompt.
    """
    if not cid or "/" in cid:
        return False
    try:
        return any((Path.home() / ".claude" / "projects").glob(f"*/{cid}.jsonl"))
    except OSError:
        return False


def resumable_conversation(
    pr: str, kind: str, cwd: Path, home: Path | None = None, cid: str | None = None
) -> bool:
    """Whether this kind's conversation could actually be reopened.

    Both halves have to hold: the board must still remember an id for the kind
    (a fresh review mints a new one and forgets its predecessor), and Claude
    must still have that conversation on disk. Offering to bring back something
    that would open empty is the failure this exists to prevent, so the page
    asks this before drawing the button and the action asks it again before
    acting on one.
    """
    return conversation_age(pr, kind, cwd, home, cid) is not None


def conversation_age(
    pr: str, kind: str, cwd: Path, home: Path | None = None, cid: str | None = None
) -> float | None:
    """Seconds since this kind's conversation was last written, or None.

    The page needs the age and not merely the fact, because opening a pull
    request brings a *recent* conversation back on its own and leaves an old one
    behind a button. Both halves of that matter: work put down an hour ago is
    what the reader means to carry on with, and a pull request last touched in
    March is one they are looking at — reviving those on sight is how browsing a
    handful of pull requests would leave a Claude running behind each of them.

    The file's mtime rather than anything the board records, because Claude
    writes it on every turn and the board only learns about a session when it
    acts on one.
    """
    cid = cid or workflow.claude_id(pr, kind)
    if not cid:
        return None
    found = conversation_home(cid, cwd, home)
    if found is None:
        return None
    try:
        return max(0.0, time.time() - _conversation_path(found, cid).stat().st_mtime)
    except OSError:
        return None


def _model_flag(model: object) -> str:
    """The `--model` this session launches with, or nothing at all.

    Resolution order is the card, then the board's default, then `[claude]
    model`, then no flag, which leaves the operator's own Claude configuration
    to choose. A card is asked first so that
    picking a model for one prompt does not become a standing change, and the
    board default is read *here*, at launch, rather than copied onto the card
    when it was written: changing the default is meant to reach the prompts
    still waiting to start.

    The value is checked against the allow-list on the way past, because what
    comes back is interpolated into a command string that reaches `bash -lc`.
    Anything not on the list leaves the flag off rather than raising, so a
    retired alias on an old card costs the default, never the session.
    """
    chosen = settings.clean_model(model) or settings.model() or _CLAUDE.model
    return f" --model {chosen}" if chosen else ""


def _claude_launch(kind: str, model: object = None, brief: Path | None = None) -> str:
    """Claude as every board session starts it, before any conversation flag.

    A `brief` rides along as an appended system prompt on every launch, a resume
    included, since the flag holds for one process and not for the conversation.
    Named by its file, never inlined: the line is typed into a shell, whose
    terminal cuts a line past 1024 bytes, and a brief inlined there was cut
    mid-word, leaving an unclosed quote and no Claude.

    A `name` is what other sessions message this one by. Without it Claude
    derives one from the directory, a different one on every start, so a reply
    addressed to the name a brief hands out reached nobody.
    """
    extra = f" --append-system-prompt-file {shlex.quote(str(brief))}" if brief else ""
    name = _fixed_name(kind)
    if name:
        extra += f" --name {shlex.quote(name)}"
    # `[trunk_red] session_env` marks everything the lead runs, in whichever
    # worktree, so a repo's own tooling can tell its work apart. Here rather than
    # at its first start, since an account switch relaunches it through this line.
    env = _LEAD_ENV if kind == sessions.TRUNK_RED_KIND else ""
    return f"{CLAUDE_ENV_GUARD}{env} {claude_cmd()}{_model_flag(model)}{extra}"


def _fixed_name(kind: str) -> str | None:
    """The name one of the board's own sessions answers to, which its brief hands out."""
    return sessions.fixed_name(kind) if kind in sessions.FIXED else None


def _claude_command(
    pr: str,
    kind: str,
    cwd: Path,
    fresh: bool,
    home: Path | None = None,
    model: object = None,
    cid: str | None = None,
    brief: Path | None = None,
) -> tuple[str, Path]:
    """The command a session speaks Claude with, and where to run it.

    Every session gets a conversation id the board chose and remembered, so the
    keep-warm bound can reclaim the process while the conversation survives on
    disk: reopening the pull request resumes it where it stopped. `fresh` mints
    a new id, which is how a review replaces its predecessor's conversation
    rather than resuming it.

    The directory comes back with the command because it is not a free choice.
    Claude resolves `--resume` against the directory it is launched in, so a
    conversation filed under the main checkout can only be resumed from there —
    starting it in the worktree finds nothing and quietly opens an empty one
    instead. Resuming where it lives also reproduces the `/pr` run's own layout,
    which launched in the main checkout and worked in the worktree from there.
    """
    cmd = _claude_launch(kind, model, brief)
    # A caller may name one of the conversations this kind has replaced, to
    # reach it rather than the current one. Never trusted from the payload: the
    # id reaches a shell command, so the caller's is checked against the list the
    # board itself wrote before it is used.
    if cid and cid not in workflow.superseded_ids(pr, kind):
        cid = None
    cid = cid or (None if fresh else workflow.claude_id(pr, kind))
    if cid:
        found = conversation_home(cid, cwd, home)
        if found is not None:
            # A resumed conversation keeps the model it was on. The card's pick
            # and the board default are for starting one, and applying either
            # here changed the model of a conversation under the operator.
            kept = account_moves.conversation_model(_conversation_path(found, cid))
            return f"{_claude_launch(kind, kept or model, brief)} --resume {cid}", found
    # A brand new conversation, or one whose id cannot be resumed from anywhere.
    # Never the remembered id once Claude holds a conversation under it: it
    # refuses `--session-id` for an id it already knows, and the session is left
    # sitting at a shell prompt with the reader locked out of the run. A fresh
    # id opens an empty conversation, which is the same outcome the unresumable
    # id was reaching for and actually works; the old one stays recorded as
    # superseded, so it is still reachable from the card.
    if not cid or conversation_exists(cid):
        cid = str(uuid.uuid4())
        workflow.set_claude_id(pr, kind, cid)
    # The line outlives its first run. A session whose Claude exits, by a crash
    # or a stop, leaves a shell holding this line in its history, and Up and
    # Enter there replayed `--session-id` on an id Claude by then held, which it
    # refuses. Guarded, a replay resumes the conversation instead. Only the flags
    # sit in the branches, because the line is typed into a shell whose terminal
    # cuts it past 1024 bytes, and the whole launch written twice crossed that.
    path = shlex.quote(str(_conversation_path(cwd, cid)))
    return (
        f'if [ -e {path} ]; then flags="--resume {cid}"; '
        f'else flags="--session-id {cid}"; fi; {cmd} $flags',
        cwd,
    )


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


# Sessions whose pane was launched moments ago, by name. A freshly launched
# Claude — resumed or brand new — reprints its whole conversation into the new
# pty, so the terminal's backlog IS the complete history and serving a rendered
# transcript beside it would paint the same conversation twice. Consumed by the
# history endpoint; the TTL only covers a marker the page never collected.
FRESH_REPLAY: dict[str, float] = {}


FRESH_REPLAY_TTL = 180.0


def mark_fresh(name: str) -> None:
    FRESH_REPLAY[name] = time.time()


def consume_fresh(name: str) -> bool:
    """Whether this session's pane was just launched, said once per launch."""
    now = time.time()
    for stale in [n for n, at in FRESH_REPLAY.items() if now - at > FRESH_REPLAY_TTL]:
        del FRESH_REPLAY[stale]
    return FRESH_REPLAY.pop(name, None) is not None


PROMPTS_DIR = Path(__file__).resolve().parent.parent / "prompts"


def brief_file(name: str) -> Path:
    """The brief called `name`: from `[claude] brief_dir` when it has one, else the board's."""
    if _CLAUDE.brief_dir is not None and (_CLAUDE.brief_dir / name).is_file():
        return _CLAUDE.brief_dir / name
    return PROMPTS_DIR / name


ASK_BRIEF = "ask.md"
COORD_BRIEF = "coordinator.md"
TRUNK_RED_BRIEF = "trunk-red-lead.md"


def _brief(kind: str) -> Path | None:
    """The file of the system prompt a session of this kind launches with, or None.

    A system prompt rather than a first message for the sessions that live for
    days, because a conversation that long is compacted, and a brief typed into
    it would be summarised away with everything else.
    """
    name = {sessions.ASK_KIND: ASK_BRIEF, sessions.COORD_KIND: COORD_BRIEF}.get(kind)
    return brief_file(name) if name else None
