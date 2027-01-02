"""Launching an agent: the command line, the conversation it resumes, and its brief.

Claude runs every session unless a Codex model is picked. The board's own sessions (ask,
coordinator and trunk-red lead) always run Claude, since their briefs are written for it.
"""

from __future__ import annotations

import json
import re
import shlex
import shutil
import time
import uuid
from collections.abc import Callable
from dataclasses import dataclass
from functools import partial
from pathlib import Path

from .. import (
    account_moves,
    accounts,
    agents,
    efforts,
    extra_rules,
    session_outputs,
    sessions,
    settings,
    todos,
    workflow,
)
from ..agent_driver import (
    AgentDriver,
    AgentError,
    board_env_pairs,
    deliver,
    load_meta,
    log_path,
)
from ..antigravity_driver import conversation_missing
from ..cache import Cache
from ..claude_driver import ALLOW_NEVER_ASKING, list_models
from ..config import PROMPTS_OFF_MODE, ClaudeConfig, CodexConfig
from ..drivers import Starting
from ..providers import UnreadableState
from .common import ActionError

_CLAUDE = ClaudeConfig()
_CODEX = CodexConfig()
# `[trunk_red] session_env` as `(NAME, value)` pairs.
_LEAD_ENV: tuple[tuple[str, str], ...] = ()
# The board's repo, whose main checkout can hold extra rules for a brief.
_REPO: Path | None = None


def adopt(
    claude: ClaudeConfig,
    lead_env: tuple[tuple[str, str], ...] = (),
    codex: CodexConfig | None = None,
    repo: Path | None = None,
) -> None:
    """Launches later sessions as `claude` and `codex` say, the trunk-red lead with `lead_env`."""
    global _CLAUDE, _CODEX, _LEAD_ENV, _REPO
    _REPO = repo
    _CLAUDE = claude
    _CODEX = codex or CodexConfig()
    _LEAD_ENV = tuple(lead_env)
    agents.adopt(_CLAUDE.command, _CODEX.command)


def permission_mode() -> str | None:
    """Returns the `--permission-mode` sessions start with, or None for Claude's default.

    The operator's switch beats the config. Switching prompts on drops only a
    configured mode that never asks.
    """
    chosen = settings.prompts()
    if chosen == "off":
        return PROMPTS_OFF_MODE
    if chosen == "on" and _CLAUDE.permission_mode == PROMPTS_OFF_MODE:
        return None
    return _CLAUDE.permission_mode


def claude_cmd(mode: dict | None = None) -> str:
    """Returns the Claude command with its permission flags.

    `mode` is the mode the session keeps, or None for the board's prompts setting.
    """
    chosen = permission_mode() if mode is None else mode.get("permission_mode")
    flags = [*_allow_never_asking(mode), *(["--permission-mode", chosen] if chosen else [])]
    return " ".join([_CLAUDE.command, *flags])


def _allow_never_asking(mode: dict | None) -> list[str]:
    """Returns the flag that lets a terminal session kept in `mode` go back to never asking.

    Claude refuses a later switch to `bypassPermissions` unless it was allowed at the start. The
    flag is needed only with prompts off and a session that starts in another mode.
    """
    off = permission_mode() == PROMPTS_OFF_MODE
    allow = off and mode is not None and mode.get("permission_mode") != PROMPTS_OFF_MODE
    return [ALLOW_NEVER_ASKING] if allow else []


def never_asks(mode: dict) -> bool:
    """Whether an agent in `mode` runs anything without asking, as prompts off starts it."""
    if mode.get("permission_mode") == PROMPTS_OFF_MODE:
        return True
    return (mode.get("approval_policy"), mode.get("sandbox")) == ("never", "danger-full-access")


# Applied to every Claude launch, because sessions inherit the zmx daemon's
# environment, not the board's. An inherited CLAUDE_CODE_CHILD_SESSION turns off
# transcript saving, so the conversation could never be resumed.
#
# The fullscreen renderer keeps its own history. An inherited
# CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN overrides every other renderer switch, so
# it is unset. Full repaint is forced because the bytes pass through a trimmed
# backlog and a filter, and a missed incremental update would never be corrected.
#
# A conversation resumed under another login stops on Claude's "This session belongs
# to another account" dialog. The board resumes its sessions after every account
# switch, so it turns the dialog off rather than leave each one waiting on it.
SESSION_ENV_UNSET = (
    "CLAUDE_CODE_CHILD_SESSION",
    "CLAUDE_CODE_SESSION_ID",
    "CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN",
)
# The last two pick the account, and every launch picks it again.
CLAUDE_ENV_UNSET = (*SESSION_ENV_UNSET, "ANTHROPIC_CONFIG_DIR", "CLAUDE_CONFIG_DIR")
CLAUDE_ENV_SET = (
    ("CLAUDE_CODE_FORCE_SESSION_PERSISTENCE", "1"),
    ("CLAUDE_CODE_NO_FLICKER", "1"),
    ("CLAUDE_CODE_ALT_SCREEN_FULL_REPAINT", "1"),
    ("CLAUDE_CODE_DISABLE_ACCOUNT_DIALOG", "1"),
)


def _conversation_path(cwd: Path, cid: str) -> Path:
    """Returns the transcript path Claude uses for this conversation in `cwd`."""
    project = re.sub(r"[^A-Za-z0-9]", "-", str(cwd))
    return Path.home() / ".claude" / "projects" / project / f"{cid}.jsonl"


def conversation_home(
    cid: str, cwd: Path, home: Path | None = None, *, existing_only: bool = True
) -> Path | None:
    """Returns the directory Claude filed this conversation under, or None.

    Claude files a conversation under the directory it was launched in. A
    session launched in the main checkout `home` and working in a worktree is
    filed under `home`. Missing it would open an empty conversation under the
    same id. Falls back to the directory recorded in the transcript.
    """
    if agents.of_conversation(cid) == agents.CODEX:
        return conversation_cwd(cid, existing_only=existing_only)
    for directory in (cwd, home):
        if directory and _conversation_path(directory, cid).is_file():
            return directory
    return conversation_cwd(cid, existing_only=existing_only)


# Records read looking for a `cwd`. The first record carries none, and the
# files can be large.
CONVERSATION_CWD_SCAN = 64


def conversation_cwd(cid: str, existing_only: bool = True) -> Path | None:
    """Returns the directory a stored conversation ran in, read from its transcript.

    Read from the file because the store's folder names cannot be unmangled.
    `existing_only=False` also returns a directory that is gone, so the board
    can display the transcript before rebuilding a merged worktree on reply.
    """
    if not cid or "/" in cid:
        return None
    if agents.of_conversation(cid) == agents.CODEX:
        rollout = agents.codex_rollout(cid)
        where = rollout and agents.rollout_cwd(rollout)
        return where if where and (where.is_dir() or not existing_only) else None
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


def recorded_cwd(pr: str, kind: str, cid: str) -> Path | None:
    """Returns the directory this kind's conversation ran in, even one that is gone, or None."""
    if agents.of_conversation(cid) != agents.ANTIGRAVITY:
        return conversation_cwd(cid, existing_only=False)
    # Google keeps the transcript, so only the session's own record names the directory.
    try:
        meta = load_meta(sessions.session_name(pr, kind))
    except AgentError:
        return None
    current = meta.get("conversation") == cid
    where = meta.get("cwd") if current else (meta.get("earlier") or {}).get(cid)
    return Path(where) if where else None


def conversation_exists(cid: str) -> bool:
    """Whether Claude holds a conversation under this id in any directory."""
    if not cid or "/" in cid:
        return False
    if agents.of_conversation(cid) == agents.CODEX:
        return agents.codex_rollout(cid) is not None
    try:
        return any((Path.home() / ".claude" / "projects").glob(f"*/{cid}.jsonl"))
    except OSError:
        return False


def launched_conversation(pr: str, kind: str, launch: dict) -> str | None:
    """Returns the id of the conversation this kind's waiting Codex launch started, or None."""
    return agents.find_launched(launch, workflow.codex_ids(), workflow.codex_probes(pr, kind))


def resumable_conversation(
    pr: str, kind: str, cwd: Path, home: Path | None = None, cid: str | None = None
) -> bool:
    """Whether a launch of this kind resumes a conversation its agent still has.

    A Codex launch still waiting for its id decides first, as `_record_conversation` does.
    """
    try:
        launch = None if cid else workflow.codex_launch(pr, kind)
    except UnreadableState as exc:
        raise ActionError(str(exc), 409) from exc
    if launch is not None:
        found = launched_conversation(pr, kind, launch)
        # Without its folder, the launch starts a new conversation.
        return found is not None and conversation_cwd(found) is not None
    # Only the ACP server can tell whether a conversation still exists. Any other failed resume
    # may be temporary, so it never counts as missing.
    held = cid or workflow.claude_id(pr, kind)
    if agents.of_conversation(held) == agents.ANTIGRAVITY:
        return not conversation_missing(sessions.session_name(pr, kind), held)
    return conversation_age(pr, kind, cwd, home, cid) is not None


def conversation_age(
    pr: str,
    kind: str,
    cwd: Path,
    home: Path | None = None,
    cid: str | None = None,
    *,
    read_only: bool = False,
) -> float | None:
    """Returns seconds since this kind's conversation was last written, or None."""
    cid = cid or workflow.claude_id(pr, kind)
    if not cid:
        return None
    if agents.of_conversation(cid) == agents.CODEX:
        path = agents.codex_rollout(cid)
    elif agents.of_conversation(cid) == agents.ANTIGRAVITY:
        # Google keeps the transcript, so the session's own log tells the age.
        name = sessions.session_name(pr, kind)
        path = None if conversation_missing(name, cid) else log_path(name)
    else:
        found = conversation_home(cid, cwd, home, existing_only=not read_only)
        path = None if found is None else _conversation_path(found, cid)
    if path is None:
        return None
    agent = agents.of_conversation(cid)
    # Antigravity resumes in the PR's current worktree, wherever it ran before.
    movable = agent == agents.ANTIGRAVITY and cwd != home and cwd.is_dir()
    # `conversation_home` already checked the folder of a Claude conversation.
    if not read_only and agent != agents.CLAUDE and not movable:
        ran_in = recorded_cwd(pr, kind, cid)
        if ran_in and not ran_in.is_dir():
            return None
    try:
        return max(0.0, time.time() - path.stat().st_mtime)
    except OSError:
        return None


def _chosen_model(model: object) -> str | None:
    """Returns the model a new conversation starts on, of either agent.

    The card wins, then the board default, then `[claude] model`. The value
    reaches a shell, so only an allow-listed model is used.
    """
    return settings.clean_model(model) or settings.model() or _CLAUDE.model


def new_agent(kind: str, model: object) -> str:
    """Returns the agent a new conversation of this kind starts in."""
    if kind in sessions.FIXED or kind == sessions.QUESTION_KIND:
        return agents.CLAUDE
    model = model or settings.session_model(kind)
    if kind in (sessions.WORK_KIND, "converge") and model == agents.NEON:
        return agents.ANTIGRAVITY
    return agents.of_model(_chosen_model(model))


def _model_flag(model: object) -> str:
    """Returns the ` --model` flag a Claude session launches with, or an empty string.

    A Codex model falls back to `[claude] model`, for the sessions that always run Claude.
    """
    chosen = _claude_model(model)
    return f" --model {chosen}" if chosen else ""


def _claude_model(model: object) -> str | None:
    """Returns the Claude model a session launches on, or None for Claude's default."""
    chosen = _chosen_model(model)
    return chosen if agents.of_model(chosen) == agents.CLAUDE else _CLAUDE.model


def _chosen_effort(effort: object, model: str | None, resumed: bool = False) -> str | None:
    """Returns the level a session on `model` starts at, or None to leave it to the agent.

    Without a level from the card or the board it is the model's default. The pickers name that
    one, so it is sent for the session to run at it whatever the project's own config says. A
    resumed conversation is left to the agent instead, since the pickers name no level for it.
    """
    if effort == efforts.OWN:
        return None
    level = _requested_effort(effort, model)
    return level if level or resumed else efforts.defaults().get(model or "")


def _requested_effort(effort: object, model: str | None) -> str | None:
    """Returns the level the card or else the board sets for a session on `model`, or None.

    Only a level the model takes is used, since the value reaches a shell and neither Claude nor
    Codex refuses another one. A model its agent does not list keeps the level given, such as the
    one a resumed conversation ran at, and never takes the board's. `efforts.OWN` never takes it
    either.
    """
    if effort == efforts.OWN:
        return None
    return efforts.kept(effort, model) or efforts.clean(settings.effort(), model)


def _codex_picks(model: object, effort: object, resumed: bool) -> tuple[str | None, str | None]:
    """Returns the model and effort level Codex runs on.

    A resumed thread keeps its own in place of a None. An empty level asks for the one Codex
    would start a thread at. A thread on a model the board cannot name keeps both its own.
    """
    if not resumed:
        chosen = _chosen_model(model)
        return chosen, _chosen_effort(effort, chosen)
    chosen = settings.clean_model(model)
    # Codex restores the saved model only when the launch names no level either.
    if model and chosen != model:
        return None, None
    if effort is None:
        return chosen, None
    return chosen, _requested_effort(effort, chosen or agents.CODEX) or ""


def session_agent(pr: str, kind: str) -> str:
    """Returns the agent this kind's session runs, from its last launch or its conversation."""
    try:
        if workflow.codex_launch(pr, kind) is not None:
            return agents.CODEX
        return agents.of_conversation(workflow.claude_id(pr, kind))
    except UnreadableState as exc:
        raise ActionError(str(exc), 409) from exc


def next_agent(pr: str, kind: str, model: object) -> str:
    """Returns the agent a launch of this kind starts when it resumes nothing.

    A waiting Codex launch is resumed once Codex wrote its conversation, and otherwise
    started again only while a Codex model is still picked.
    """
    try:
        launch = workflow.codex_launch(pr, kind)
    except UnreadableState as exc:
        raise ActionError(str(exc), 409) from exc
    if launch is not None and launched_conversation(pr, kind, launch) is not None:
        return agents.CODEX
    return new_agent(kind, model)


def _codex_mode_flags(mode: dict | None) -> list[str]:
    """Returns the approval and sandbox flags for `mode`, or for the prompts setting when None.

    Codex's own config decides what the mode does not name.
    """
    mode = driver_mode(agents.CODEX) if mode is None else mode
    if never_asks(mode):
        return ["--dangerously-bypass-approvals-and-sandbox"]
    policy, sandbox = mode.get("approval_policy"), mode.get("sandbox")
    # Codex's command line refuses `untrusted`. `on-request` is the strictest policy it takes.
    policy = "on-request" if policy == "untrusted" else policy
    return [
        *(["--ask-for-approval", policy] if policy else []),
        *(["--sandbox", sandbox] if sandbox else []),
    ]


def _codex_launch(
    model: object = None,
    resume: str | None = None,
    mode: dict | None = None,
    brief: Path | None = None,
    before: str = "",
    effort: object = None,
    folder: Path | None = None,
    cwd: Path = Path(),
) -> str:
    """Returns the Codex launch line, resuming the thread `resume` when given.

    `mode` is the mode the session keeps or was picked for it, or None for the board's prompts
    setting. Prompts off skips Codex's approvals and sandbox, as it skips Claude's permission
    prompts. Otherwise Codex's own config decides. A resumed thread keeps its model and effort
    unless `model` or `effort` names another. An empty `effort` asks for Codex's default level. The
    thread keeps its last one when neither Codex's default model nor a level in its config is known.
    Codex runs inline, as Claude does, because the page shows the saved conversation only above a
    normal screen. A `brief` becomes the new thread's developer instructions, read from its file to
    keep the line short. `before` runs first, once `board_env` has exported the board's environment.
    A workspace sandbox may also write to `folder`, unless a project or system config that applies
    in `cwd` sets the folders it may write to.
    """
    home = _account_home(agents.CODEX)
    account = agents.account_words(agents.CODEX, home)
    words = [shlex.join(account), _CODEX.command]
    if resume:
        words.append("resume")
    words.append("--no-alt-screen")
    # The shared background server can differ in version or features from this CLI, and then
    # Codex stops on a menu before the session starts.
    words.append("--no-daemon")
    words += _codex_mode_flags(mode)
    model, level = _codex_picks(model, effort, bool(resume))
    chosen = agents.codex_model(model)
    if resume and level == "" and chosen is None:
        # Codex restores a thread's saved model and level together unless the line names a model.
        chosen = agents.codex_default_model()
        if chosen is None:
            # A level of its own on the line keeps Codex from restoring the saved one too.
            level = next(iter(efforts.levels([agents.codex_default_effort()])), "")
    if chosen:
        words += ["-m", chosen]
    if level:
        words += ["-c", f"model_reasoning_effort={level}"]
    own_roots = agents.codex_writable_roots(home, cwd) if folder else None
    if folder and own_roots is not None:
        # `--add-dir` ends Codex at once in a read-only sandbox, and this key does nothing there.
        # The key replaces the list in Codex's config, so the line repeats that list.
        # A long list would push the typed line past the terminal's 1024-byte limit.
        roots = json.dumps([*own_roots, str(folder)], ensure_ascii=False)
        path = _state_word(_save_prompt(f"{folder.name}-roots", roots, BRIEFS_SUBDIR))
        words.append(f'-c "sandbox_workspace_write.writable_roots=$(cat {path})"')
    if brief:
        words.append(f'-c "developer_instructions=$(cat {_state_word(brief)})"')
    if resume:
        words.append(resume)
    return f"{board_env()} {before}{' '.join(words)}"


def _claude_launch(
    kind: str,
    model: object = None,
    brief: Path | None = None,
    mode: dict | None = None,
    before: str = "",
    effort: object = None,
    folder: Path | None = None,
    resumed: bool = False,
) -> str:
    """Returns the Claude launch line for a session, before any conversation flag.

    `mode` is the mode it keeps, or None for the board's prompts setting. `before` runs
    first, once `board_env` has exported the board's environment. A `resumed` conversation is not
    sent the model's default level.

    A `brief` is passed by file on every launch, a resume included. Inlined, it
    could push the typed line past the terminal's 1024-byte limit. Claude may also work in `folder`.
    `claude-session.sh` applies `SESSION_ENV_UNSET` and `CLAUDE_ENV_SET`, for the same reason.
    """
    extra = shlex.join(_claude_args(kind, None))
    if folder:
        extra = f"--add-dir {_state_word(folder)} {extra}".rstrip()
    if brief:
        extra = f"--append-system-prompt-file {_state_word(brief)} {extra}".rstrip()
    env = "".join(f"{name}={shlex.quote(value)} " for name, value in _session_env(kind))
    env += shlex.join(agents.account_words(agents.CLAUDE, _account_home(agents.CLAUDE), "session"))
    level = _chosen_effort(effort, _claude_model(model), resumed)
    flags = _model_flag(model) + (f" --effort {level}" if level else "")
    return f"{board_env()} {before}{env} {claude_cmd(mode)}{flags}{' ' + extra if extra else ''}"


def chat_directory(session: str) -> Path:
    """The extra directory visible to one restricted chat, including on resume."""
    return todos.state_dir() / "chat-files" / session


def claude_argv(
    kind: str, brief: Path | None, session: str, folder: Path | None = None
) -> list[str]:
    """Returns the command a driver runs Claude with for `session`, as `_claude_launch` does.

    The model, the effort, the permission mode and the conversation are the driver's to add.
    """
    env = [*CLAUDE_ENV_SET, *board_env_pairs(session), *_session_env(kind)]
    directory = chat_directory(session) if kind == sessions.QUESTION_KIND else folder
    return [
        "env",
        *(word for name in CLAUDE_ENV_UNSET for word in ("-u", name)),
        *(f"{name}={value}" for name, value in env),
        *account_words(),
        *shlex.split(_CLAUDE.command),
        *_claude_args(kind, brief),
        *(["--add-dir", str(directory)] if directory else []),
    ]


def _claude_args(kind: str, brief: Path | None) -> list[str]:
    """Returns the brief and name flags of a session's Claude.

    A fixed `--name` lets other sessions message this one by the name its brief gives.
    """
    args = ["--append-system-prompt-file", str(brief)] if brief else []
    if kind == sessions.QUESTION_KIND:
        # Never inherit the operator's MCP servers, slash commands, hooks or broad task
        # permissions. Only `WebSearch` is pre-approved. Reads in the working directories need
        # no approval, and a bare `Read` rule would also approve reads outside them.
        return [
            *args,
            "--restricted",
            "--strict-mcp-config",
            "--disable-slash-commands",
            "--disallowedTools",
            "mcp__*",
            "--tools",
            "Read,Glob,Grep,WebSearch",
            "--allowedTools",
            "WebSearch",
        ]
    name = _fixed_name(kind)
    return args + ["--name", name] if name else args


def _session_env(kind: str) -> tuple[tuple[str, str], ...]:
    """Returns the extra environment a session of this kind runs in."""
    # Applied to every launch line, so an account-switch relaunch keeps it too.
    return _LEAD_ENV if kind == sessions.TRUNK_RED_KIND else ()


MODEL_LABELS_TTL = 3600
MODEL_LABELS_RETRY_SECONDS = 600
MODEL_LABELS_TIMEOUT = 10


@dataclass(frozen=True)
class _ModelLabels:
    labels: dict[str, str]
    ttl: int = MODEL_LABELS_RETRY_SECONDS


def model_labels(cache: Cache) -> dict[str, str]:
    """Read the current account's model names without making a page poll wait for Claude."""
    try:
        account = accounts.current(agents.CLAUDE)
    except (accounts.ProviderError, UnreadableState):
        return {}

    key = f"claude-models:{account.id}"
    held = cache.peek(key)
    previous = held.value if held and held.value else _ModelLabels({})

    def read() -> _ModelLabels:
        # Keep the last good names while retrying a failed lookup.
        fallback = _ModelLabels(previous.labels)
        try:
            command = shlex.split(_CLAUDE.command)
            if not command or not shutil.which(command[0]):
                return fallback
            # The selected account can change after we choose the cache key.
            words = account_words(account)
            unset = [word for name in CLAUDE_ENV_UNSET for word in ("-u", name)]
            models = list_models(
                ["env", *unset, *words, *command, "--safe-mode"], timeout=MODEL_LABELS_TIMEOUT
            )
        except (ActionError, AgentError, OSError, ValueError):
            return fallback
        if not models:
            return fallback
        return _ModelLabels({m["id"]: m["label"] for m in models}, ttl=MODEL_LABELS_TTL)

    result = cache.get(key, previous.ttl, read, background=True).value
    return result.labels if result else {}


def account_words(account: accounts.Account | None = None) -> list[str]:
    """Returns the words that launch Claude on `account`, defaulting to the account in use.

    Raises `ActionError`.
    """
    home = _account_home(agents.CLAUDE, account)
    return accounts.PROVIDERS[agents.CLAUDE].launch_words(home)


def _account_home(agent: str, account: accounts.Account | None = None) -> Path:
    """Prepares and returns the folder of the given account or the one in use.

    Raises `ActionError`, also when the agent has no account.
    """
    try:
        if account is None:
            account = accounts.current(agent)
        accounts.prepare(account)
    except (accounts.ProviderError, UnreadableState) as exc:
        raise ActionError(str(exc), 409) from exc
    return account.home


def board_env() -> str:
    """Returns the command that exports which board started a session and where its state is.

    It opens every launch line, so later words name state files through `_state_word`.
    """
    pairs = " ".join(f"{name}={shlex.quote(value)}" for name, value in board_env_pairs())
    return f"export {pairs};"


def _state_word(path: Path) -> str:
    """Returns `path` as a shell word, through `$PULLMAN_STATE_DIR` when it is in the state dir.

    Naming the state dir once keeps the launch line under the terminal's 1024-byte limit.
    """
    try:
        rest = path.resolve().relative_to(todos.state_dir().resolve())
    except ValueError:
        return shlex.quote(str(path))
    return f'"$PULLMAN_STATE_DIR"/{shlex.quote(str(rest))}'


def _fixed_name(kind: str) -> str | None:
    """Returns the fixed name of one of the board's own sessions, or None."""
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
    prompt: str | None = None,
) -> tuple[str, Path]:
    """Returns the Claude command for a session and the directory to run it in.

    `fresh` mints a new conversation id. The directory can differ from `cwd`,
    because Claude resumes a conversation only from the directory it ran in.
    A `prompt` is Claude's first message, submitted as it starts. An unreadable
    record or an unwritable prompt file raises `ActionError`, like any other refusal.
    """
    command, where, record = _launch_command(pr, kind, cwd, fresh, home, model, cid, brief, prompt)
    record_launch(record)
    return command, where


def _launch_command(
    pr: str,
    kind: str,
    cwd: Path,
    fresh: bool,
    home: Path | None = None,
    model: object = None,
    cid: str | None = None,
    brief: Path | None = None,
    prompt: str | None = None,
    effort: object = None,
) -> tuple[str, Path, Callable[[], None] | None]:
    """Returns `_claude_command`'s command and directory, and what to record once it runs.

    A caller that may attach to a running session instead passes the record to
    `record_launch` only when the command starts. A line that never ran must not
    decide which agent or conversation the session holds.
    """
    launch = plan_launch(pr, kind, cwd, fresh, home, model, cid, brief, prompt, effort)
    return _terminal_line(launch), launch.cwd, launch.record


@dataclass(frozen=True)
class Launch:
    """What a session's launch starts, before it becomes a terminal line or a driver's `open`.

    `conversation` is the id resumed, or the id a new Claude conversation starts under. A new
    Codex conversation has none until Codex names it. `model` is the card's model, or the one
    a resumed conversation already ran on, and `effort` goes with it. An empty `effort` asks for
    the default level instead of the one a resumed conversation ran at, and `efforts.OWN` for the
    agent's own level whatever the board default is. `mode` is the permission mode it opens in, kept
    or picked, or None for the board's prompts setting. `record` is what to record once it runs.
    """

    pr: str
    kind: str
    agent: str
    cwd: Path
    conversation: str | None = None
    resume: bool = False
    model: object = None
    effort: object = None
    brief: Path | None = None
    prompt: str | None = None
    record: Callable[[], None] | None = None
    mode: dict | None = None


def plan_launch(
    pr: str,
    kind: str,
    cwd: Path,
    fresh: bool,
    home: Path | None = None,
    model: object = None,
    cid: str | None = None,
    brief: Path | None = None,
    prompt: str | None = None,
    effort: object = None,
) -> Launch:
    """Decides which agent and conversation a launch of this kind starts, and where.

    An unreadable record raises `ActionError`, like any other refusal. So does an account no
    agent can start on, since callers end the running session before they start the launch.
    """
    try:
        launch = _plan_conversation(pr, kind, cwd, fresh, home, model, cid, brief, prompt, effort)
        _account_home(launch.agent)
        return launch
    except UnreadableState as exc:
        raise ActionError(str(exc), 409) from exc


def saved_conversation(pr: str, kind: str, cwd: Path, home: Path | None = None) -> Launch | None:
    """Returns the launch that would resume this kind's conversation, or None without one.

    Records nothing, and leaves the launch without a brief, which would be written to a file.
    """
    try:
        launch = _plan_conversation(
            pr, kind, cwd, False, home, None, None, None, None, None, read_only=True
        )
    except UnreadableState as exc:
        raise ActionError(str(exc), 409) from exc
    return launch if launch.resume else None


def record_launch(record: Callable[[], None] | None) -> None:
    """Records what a launch line from `_launch_command` started, once it ran."""
    if record is None:
        return
    try:
        record()
    except UnreadableState as exc:
        raise ActionError(str(exc), 409) from exc


LAUNCH_PROMPTS_SUBDIR = "launch-prompts"
# Short, because a brief's path rides on a launch line beside the prompt's.
BRIEFS_SUBDIR = "briefs"


def _prompt_words(pr: str, kind: str, prompt: str | None) -> str:
    """Returns the launch words that start the agent on `prompt`, or an empty string.

    Typed into the screen instead, a prompt is lost when Claude is slow to start.
    It is read from a file, so the command stays under the terminal's 1024-byte limit.
    """
    if not prompt:
        return ""
    path = _save_prompt(f"{pr}-{kind}", prompt)
    # `--` keeps a prompt that starts with a dash from being read as a flag.
    return f' -- "$(cat {_state_word(path)})"'


def _save_prompt(name: str, prompt: str, folder: str = LAUNCH_PROMPTS_SUBDIR) -> Path:
    """Writes a first prompt or a brief to the file `name` in `folder` and returns its path."""
    path = todos.state_dir() / folder / f"{name}.txt"
    try:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(prompt, "utf-8")
    except OSError as exc:
        raise ActionError(f"the session's launch file could not be saved: {exc}", 409) from exc
    return path


def _read_once(pr: str, kind: str, prompt: str | None) -> str:
    """Returns the shell words that make `prompt` the arguments `"$@"`, or an empty string.

    The line stays in the shell's history. So it reads the prompt from a file of this
    launch's own and removes it, and a replay never sends the prompt again.
    """
    if not prompt:
        return ""
    path = _state_word(_save_prompt(f"{pr}-{kind}-{uuid.uuid4().hex[:12]}", prompt))
    # Named once, which keeps the line under the terminal's 1024-byte limit.
    return f'p={path}; if [ -e "$p" ]; then set -- -- "$(cat "$p")"; rm -f "$p"; else set --; fi; '


def _plan_conversation(
    pr: str,
    kind: str,
    cwd: Path,
    fresh: bool,
    home: Path | None,
    model: object,
    cid: str | None,
    brief: Path | None,
    prompt: str | None,
    effort: object,
    read_only: bool = False,
) -> Launch:
    if not read_only:
        brief = brief or _brief(kind, pr)
    plan = partial(Launch, pr, kind, brief=brief, prompt=prompt)
    # A caller's `cid` reaches a shell, so only an id the board recorded as superseded is used.
    if cid and cid not in workflow.superseded_ids(pr, kind):
        cid = None
    # A Codex launch still waiting for its id is newer than the recorded conversation.
    launch = None if cid or fresh else workflow.codex_launch(pr, kind)
    if launch is not None:
        found = launched_conversation(pr, kind, launch)
        if found is not None:
            cid = found
            if not read_only:
                workflow.set_claude_id(pr, kind, found)
        elif new_agent(kind, model) == agents.CODEX:
            # Codex never wrote it, so it starts again under the same launch record.
            picked = model or settings.session_model(kind)
            return plan(agents.CODEX, cwd, model=picked, effort=effort)
        else:
            # Claude is picked now. The id recorded before that launch is older than the
            # launch, so a new Claude conversation starts instead of resuming it.
            fresh = True
    cid = cid or (None if fresh else workflow.claude_id(pr, kind))
    forget_launch = partial(workflow.clear_codex_launch, pr, kind)
    # A conversation resumes in the agent that holds it, whatever is picked now.
    if agents.of_conversation(cid) == agents.ANTIGRAVITY:
        if kind not in (sessions.WORK_KIND, "converge"):
            raise ActionError("Google Antigravity supports tasks and Converge only", 409)
        return plan(agents.ANTIGRAVITY, cwd, cid, resume=True, model=agents.NEON)
    if agents.codex_id(cid):
        found = conversation_cwd(cid, existing_only=not read_only)
        if found is not None:
            rollout = agents.codex_rollout(cid)
            kept, level = account_moves.conversation_model(rollout) if rollout else (None, None)
            kept = agents.CODEX_PREFIX + kept if kept else None
            return plan(agents.CODEX, found, cid, True, kept, level, record=forget_launch)
    elif cid:
        found = conversation_home(cid, cwd, home, existing_only=not read_only)
        if found is not None:
            # A resumed conversation keeps its model and effort. The card's and the job's only
            # start one, or stand in when no reply named a model yet.
            kept, level = account_moves.conversation_model(_conversation_path(found, cid))
            picks = (model, settings.session_model(kind))
            # Another agent's model would hide the board's default Claude model.
            stand_in = next((m for m in picks if m and agents.of_model(m) == agents.CLAUDE), None)
            chosen = (kept or stand_in, level or effort)
            return plan(agents.CLAUDE, found, cid, True, *chosen, record=forget_launch)
    model = model or settings.session_model(kind)
    if new_agent(kind, model) == agents.ANTIGRAVITY:
        return plan(agents.ANTIGRAVITY, cwd, model=agents.NEON)
    if new_agent(kind, model) == agents.CODEX:
        # Codex names its conversation only once it runs, so the launch is recorded for
        # `conversations.follow` to find the id. The prompt's opening tells two launches apart.
        probe = " ".join((prompt or "").split())[: agents.PROMPT_PROBE]
        record = partial(workflow.set_codex_launch, pr, kind, time.time(), cwd, probe)
        return plan(agents.CODEX, cwd, model=model, effort=effort, record=record)
    record = forget_launch
    # Claude refuses `--session-id` for an id it already holds, so such an id is
    # replaced. The old id stays recorded as superseded. A Codex id is never reused.
    if not cid or agents.of_conversation(cid) == agents.CODEX or conversation_exists(cid):
        cid = str(uuid.uuid4())
        # Recording the new id also forgets a Codex launch it replaces.
        record = partial(workflow.set_claude_id, pr, kind, cid)
    return plan(agents.CLAUDE, cwd, cid, model=model, effort=effort, record=record)


def driver_mode(agent: str) -> dict:
    """Returns the mode a driver opens a conversation in, from the board's prompts setting.

    Prompts off never asks, as in the terminal. Otherwise Codex's own config decides.
    """
    mode = permission_mode()
    if agent == agents.ANTIGRAVITY:
        return {}
    if agent == agents.CODEX:
        off = mode == PROMPTS_OFF_MODE
        return {"approval_policy": "never", "sandbox": "danger-full-access"} if off else {}
    return {"permission_mode": mode} if mode else {}


def opening_mode(launch: Launch) -> dict:
    """Returns the mode a driver opens `launch` in: its own, or else the prompts setting's."""
    if launch.kind == sessions.QUESTION_KIND:
        return {"permission_mode": "dontAsk"}
    return driver_mode(launch.agent) if launch.mode is None else launch.mode


def launch_driver(drivers, launch: Launch, after=None) -> Starting:
    """Starts `launch` through a driver of the board's `drivers`, and returns while it starts.

    The driver gets what the terminal line carries: the board's environment, Claude's brief,
    the model, the effort and the prompts setting. Once the agent runs, the launch is recorded,
    the driver is sent its prompt, and `after(driver)` runs. Refusals raise `ActionError`, and a
    start that fails later is logged in the session's events.
    """
    name = sessions.session_name(launch.pr, launch.kind)
    if launch.kind == sessions.QUESTION_KIND and launch.agent != agents.CLAUDE:
        raise ActionError("That provider does not support restricted questions", 409)
    folder = session_outputs.artifact_folder(launch.kind, launch.pr)
    args: dict
    if launch.agent == agents.ANTIGRAVITY:
        model, effort, args = agents.NEON, None, {"folder": folder}
    elif launch.agent == agents.CODEX:
        model, effort = _codex_picks(launch.model, launch.effort, bool(launch.conversation))
        home = _account_home(agents.CODEX)
        args = {"env": dict(board_env_pairs(name)), "home": str(home), "folder": folder}
    else:
        model = _claude_model(launch.model)
        effort = _chosen_effort(launch.effort, model, launch.resume)
        args = {"claude": claude_argv(launch.kind, launch.brief, name, folder)}
    # Only new threads need the instructions. Claude takes its file on every launch.
    if (
        launch.agent in (agents.CODEX, agents.ANTIGRAVITY)
        and launch.brief
        and not launch.conversation
    ):
        args["instructions"] = _read_brief(launch.brief)

    def started(driver: AgentDriver, cid: str) -> None:
        record = launch.record
        if not launch.conversation:
            # Codex names a new conversation as it opens, so its id is recorded at once.
            record = partial(workflow.set_claude_id, launch.pr, launch.kind, cid)
        record_launch(record)
        if launch.prompt:
            deliver(driver, launch.prompt)
        if after is not None:
            after(driver)

    try:
        return drivers.launch(
            name,
            launch.agent,
            launch.cwd,
            launch.conversation,
            model,
            opening_mode(launch),
            then=started,
            prompt=launch.prompt,
            effort=effort,
            **args,
        )
    except AgentError as exc:
        raise ActionError(f"the session could not be started: {exc}", 409) from exc


def _terminal_line(launch: Launch) -> str:
    """Returns the line that runs `launch` in a terminal."""
    pr, kind, cid, prompt = launch.pr, launch.kind, launch.conversation, launch.prompt
    folder = session_outputs.artifact_folder(kind, pr)
    if launch.agent == agents.ANTIGRAVITY:
        raise ActionError("Google Antigravity runs in Agent view only", 409)
    if launch.agent == agents.CODEX or launch.resume:
        before = _read_once(pr, kind, prompt)
        args = ' "$@"' if before else ""
        if launch.agent == agents.CODEX:
            # A resumed thread already holds its developer instructions.
            brief = None if cid else launch.brief
            thread = agents.codex_id(cid)
            line = _codex_launch(
                launch.model,
                thread,
                launch.mode,
                brief,
                before,
                launch.effort,
                folder,
                launch.cwd,
            )
            return f"{line}{args}"
        cmd = _claude_launch(
            kind,
            launch.model,
            launch.brief,
            launch.mode,
            before,
            launch.effort,
            folder,
            resumed=True,
        )
        return f"{cmd} --resume {cid}{args}"
    # The line stays in the shell's history, so a replay after Claude exits must
    # resume rather than reuse `--session-id` or send the first prompt again. Only
    # the arguments branch, keeping the line under the terminal's 1024-byte limit.
    # The transcript is found by its id, since its folder is named after the working directory,
    # which can be long. A glob would end the line in zsh when it matches nothing.
    first = _prompt_words(pr, kind, prompt)
    before = (
        f'if [ "$(find ~/.claude/projects/ -maxdepth 2 -name {cid}.jsonl 2>/dev/null)" ]; '
        f"then set -- --resume {cid}; else set -- --session-id {cid}{first}; fi; "
    )
    cmd = _claude_launch(
        kind, launch.model, launch.brief, launch.mode, before, launch.effort, folder
    )
    return f'{cmd} "$@"'


# Upper bound only: wait_until_ready returns as soon as the prompt appears.
CLAUDE_BOOT_TIMEOUT = 30.0


# Sessions launched moments ago, by name. A new Claude reprints its whole
# conversation, so a rendered transcript beside it would show it twice. The TTL
# drops a marker nobody collected.
FRESH_REPLAY: dict[str, float] = {}


FRESH_REPLAY_TTL = 180.0


def mark_fresh(name: str) -> None:
    FRESH_REPLAY[name] = time.time()


def is_fresh(name: str) -> bool:
    """Whether this session's pane was just launched and `consume_fresh` has not reported it."""
    return time.time() - FRESH_REPLAY.get(name, 0.0) <= FRESH_REPLAY_TTL


def consume_fresh(name: str) -> bool:
    """Whether this session's pane was just launched. True once per launch."""
    now = time.time()
    for stale in [n for n, at in FRESH_REPLAY.items() if now - at > FRESH_REPLAY_TTL]:
        del FRESH_REPLAY[stale]
    return FRESH_REPLAY.pop(name, None) is not None


PROMPTS_DIR = Path(__file__).resolve().parent.parent / "prompts"


def brief_file(name: str) -> Path:
    """Returns the brief `name` from `[claude] brief_dir` when present, else the board's own."""
    if _CLAUDE.brief_dir is not None and (_CLAUDE.brief_dir / name).is_file():
        return _CLAUDE.brief_dir / name
    return PROMPTS_DIR / name


ASK_BRIEF = "ask.md"
COORD_BRIEF = "coordinator.md"
TRUNK_RED_BRIEF = "trunk-red-lead.md"
PR_BRIEF = "pr-session.md"
TASK_BRIEF = "task.md"


def _brief(kind: str, pr: str = "") -> Path | None:
    """Returns the system-prompt file a session of this kind launches with, or None.

    A session on a pull request's card gets `PR_BRIEF` with the number filled in, so
    "this PR" means that pull request. A system prompt survives compaction, unlike a
    first message. Every brief is saved in the state dir, which `_state_word` names briefly.
    """
    name = {
        sessions.QUESTION_KIND: ASK_BRIEF,
        sessions.ASK_KIND: ASK_BRIEF,
        sessions.COORD_KIND: COORD_BRIEF,
        sessions.TRUNK_RED_KIND: TRUNK_RED_BRIEF,
    }.get(kind)
    if name:
        return saved_brief(name)
    if kind in sessions.FIXED or not pr:
        return None
    source = TASK_BRIEF if kind == sessions.WORK_KIND else PR_BRIEF
    text = _briefed(source).replace("{pr}", pr) + "\n\n"
    folder = session_outputs.artifact_folder(kind, pr)
    if folder:
        text += session_outputs.instructions(folder)
    name = pr if kind == "main" else f"{pr}-{kind}"
    return _save_prompt(name, text, BRIEFS_SUBDIR)


def saved_brief(name: str) -> Path:
    """Saves the brief `name` with its extra rules and returns the file."""
    return _save_prompt(Path(name).stem, _briefed(name), BRIEFS_SUBDIR)


def _briefed(name: str) -> str:
    """Returns the brief `name` with the extra rules the repo or the operator adds to it."""
    brief = _read_brief(brief_file(name))
    if _REPO is None:
        return brief
    try:
        rules = extra_rules.text(Path(name).stem, _REPO, sessions.board())
    except (OSError, UnicodeDecodeError) as exc:
        raise ActionError(f"the extra rules for {name} could not be read: {exc}", 409) from exc
    return f"{brief.rstrip()}\n\n{rules}\n" if rules else brief


def _read_brief(path: Path) -> str:
    """Returns the text of the brief at `path`. An unreadable one raises `ActionError`."""
    try:
        return path.read_text("utf-8")
    except (OSError, UnicodeDecodeError) as exc:
        raise ActionError(f"the session's brief could not be read: {exc}", 409) from exc
