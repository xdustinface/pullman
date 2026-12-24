"""The agents a session can run, which are installed, and their files.

A model value names its agent. Claude takes its aliases and model ids. Codex takes `codex` for
its own default model, or `codex:<model>`. A Codex conversation id is stored as `codex:<id>`, so a
resume finds the agent that holds it.
"""

from __future__ import annotations

import calendar
import json
import math
import os
import re
import shlex
import shutil
import stat
import subprocess
import time
import tomllib
from collections.abc import Sequence
from pathlib import Path

CLAUDE = "claude"
CODEX = "codex"
CODEX_PREFIX = "codex:"
ANTIGRAVITY = "antigravity"
ANTIGRAVITY_PREFIX = "antigravity:"
NEON = ANTIGRAVITY_PREFIX + "neon"

# A Codex model as its catalog names it. Matched in full because it reaches `bash -lc`.
CODEX_MODEL_RE = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
# A model the user's own Codex config names, such as another provider's `openai/gpt-oss-120b`.
CONFIG_MODEL_RE = re.compile(r"[A-Za-z0-9][A-Za-z0-9._:/@-]{0,127}")
CODEX_ID_RE = re.compile(r"[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12}")
# A skill's name and nothing else, so a path such as `/var/log/run.log` is none.
SKILL_CALL_RE = re.compile(r"[/$][^\W_][\w:-]*(?!\S)")
SHELL_DIR = Path(__file__).parent / "shell"


def accounts_root() -> Path:
    """Returns the folder of the added accounts' list and folders.

    It must not move: macOS files a Claude login under its folder's path.
    """
    return Path.home() / ".local" / "share" / "pullman"


def account_home(value: str | os.PathLike) -> bool:
    """Whether `value` names the folder of an added account, or something in it."""
    return Path(value).is_relative_to(accounts_root() / "accounts")


def account_words(agent: str, home: str | os.PathLike, script: str = "account") -> list[str]:
    """Returns the words that run `agent`'s command on the added account in `home`.

    `script` names which of the agent's scripts in `SHELL_DIR` runs it.
    """
    return ["sh", str(SHELL_DIR / f"{agent}-{script}.sh"), Path(home).name]


def _own_codex_home() -> Path:
    # A board started in a session on an added account inherits that account's folder.
    value = os.environ.get("CODEX_HOME")
    return Path(value) if value and not account_home(value) else Path.home() / ".codex"


# Codex's own files, where `CODEX_HOME` puts them. A module global so tests can repoint it.
CODEX_HOME = _own_codex_home()
CODEX_SYSTEM = Path("/etc/codex")
# The most bytes read of an agent's config, since a pull request can bring one of any size.
CONFIG_MAX = 1024 * 1024
# Stands for the `writable_roots` of a config the board refused to read.
_UNREAD = object()

_COMMANDS = {CLAUDE: "claude", CODEX: "codex", ANTIGRAVITY: "agy"}

# `installed` and `_catalog` run on every snapshot, and neither answer changes often.
CACHE_SECONDS = 60.0
_CACHE: dict[str, tuple[float, object]] = {}


def _cached(key: str, compute):
    now = time.time()
    held = _CACHE.get(key)
    if held is None or now - held[0] > CACHE_SECONDS:
        held = (now, compute())
        _CACHE[key] = held
    return held[1]


def adopt(claude_command: str, codex_command: str) -> None:
    """Checks the agents' configured commands when telling which are installed."""
    _COMMANDS[CLAUDE] = claude_command
    _COMMANDS[CODEX] = codex_command
    _CACHE.clear()


def forget() -> None:
    """Makes the next `installed` look again, such as after the user installed an agent."""
    _CACHE.clear()


def command(agent: str) -> str:
    """Returns the command the board runs `agent` with."""
    return _COMMANDS[agent]


def installed() -> tuple[str, ...]:
    """Returns the agents whose command is on the board's PATH.

    Claude too when neither Claude nor Codex is found, because a board started outside a login
    shell can miss both.
    """
    return _cached("installed", _find_installed)


def _find_installed() -> tuple[str, ...]:
    found = tuple(agent for agent, command in _COMMANDS.items() if shutil.which(command.split()[0]))
    if CLAUDE not in found and CODEX not in found:
        found = (CLAUDE, *found)
    return found


def of_model(model: str | None) -> str:
    """Returns the agent a model runs on. No model means Claude, so Codex runs only when picked."""
    if not model:
        return CLAUDE
    if model == NEON:
        return ANTIGRAVITY
    return CODEX if model == CODEX or model.startswith(CODEX_PREFIX) else CLAUDE


def codex_model(model: str | None) -> str | None:
    """Returns the model a Codex value names, or None for Codex's own default."""
    if not model or not model.startswith(CODEX_PREFIX):
        return None
    slug = model[len(CODEX_PREFIX) :]
    return slug if CODEX_MODEL_RE.fullmatch(slug) else None


def clean_codex_model(text: str) -> str | None:
    """Returns `text` when it is a Codex model value the board can launch, else None."""
    if text == CODEX:
        return text
    return text if codex_model(text) else None


def claude_label(value: str, display: str = "", resolved: str = "") -> str:
    """Keeps the version Claude names, omitting a release date after it."""
    if display and re.search(r"\d", display):
        return display
    match = re.fullmatch(r"claude-([a-z]+)((?:-\d{1,2})+)(?:-\d{8})?", resolved or value)
    if match:
        return f"{match[1].capitalize()} {match[2][1:].replace('-', '.')}"
    return display or (value.capitalize() if value.isalpha() else value)


def codex_label(slug: str, display: str) -> str:
    """Keep the slug when the catalog name would hide its version."""
    if re.search(r"\d", slug) and not re.search(r"\d", display):
        return slug
    return display or slug


def codex_models() -> list[tuple[str, str]]:
    """Returns the Codex models its catalog lists, as model values and labels."""
    return [
        (CODEX_PREFIX + m["slug"], codex_label(m["slug"], str(m.get("display_name") or "")))
        for m in _catalog()
    ]


def codex_default_model() -> str | None:
    """Returns the name of the model Codex starts a thread on by itself, or None when unknown.

    The user's own pick in Codex's config, else the first model of `_catalog`.
    """
    own = _codex_config().get("model")
    if own:
        return own if isinstance(own, str) and CONFIG_MODEL_RE.fullmatch(own) else None
    return next((model["slug"] for model in _catalog()), None)


def codex_default_effort() -> object:
    """Returns the effort level Codex's own config names, unchecked, or None without one."""
    return _codex_config().get("model_reasoning_effort")


def codex_writable_roots(home: Path, cwd: Path) -> list[str] | None:
    """Returns the extra folders the Codex config in `home` lets its workspace sandbox write to.

    Returns None when `command` selects a profile, which can hold a list of its own, or when
    `command` or a project config for a session in `cwd` mentions `writable_roots`. Also None when
    Codex would use the system's list, or when the board refused to read a config that may hold
    one. A project's config beats the one in `home`, which beats the system's.
    """
    words = shlex.split(command(CODEX))
    if any("writable_roots" in word or _CODEX_PROFILE_RE.match(word) for word in words):
        return None
    above = [cwd, *cwd.parents]
    # Codex reads project configs from the git root down to `cwd`, or only in `cwd` outside git.
    depth = next((n for n, path in enumerate(above) if (path / ".git").exists()), 0)
    for path in above[: depth + 1]:
        data = config_bytes(path / ".codex" / "config.toml")
        # A pull request can bring this file, and parsing a small one can exhaust the memory.
        # A mention in a comment only leaves the artifacts folder off the launch line.
        if data is None or b"writable_roots" in data:
            return None
    roots = _writable_roots(home)
    if roots is _UNREAD:
        return None
    if roots is None and _writable_roots(CODEX_SYSTEM) is not None:
        return None
    # Codex reads a relative path in its config from the folder the config is in.
    return [
        str(home / os.path.expanduser(root))
        for root in (roots if isinstance(roots, list) else [])
        if isinstance(root, str)
    ]


def _writable_roots(folder: Path) -> object:
    """Returns the `writable_roots` of the Codex config in `folder`, or None when it has none.

    Returns `_UNREAD` when the board refused to read that config.
    """
    config = _read_codex_config(folder)
    if config is None:
        return _UNREAD
    table = config.get("sandbox_workspace_write")
    return table.get("writable_roots") if isinstance(table, dict) else None


def codex_efforts() -> dict[str, list]:
    """Returns the effort levels the catalog lists, by model value.

    `codex` holds those of Codex's default model, and is missing when the catalog does not list
    that model.
    """
    return _cached("codex_efforts", _read_codex_efforts)


def _read_codex_efforts() -> dict[str, list]:
    found = {}
    for model in _catalog():
        listed = model.get("supported_reasoning_levels")
        listed = listed if isinstance(listed, list) else []
        found[CODEX_PREFIX + model["slug"]] = [
            level.get("effort") for level in listed if isinstance(level, dict)
        ]
    own = f"{CODEX_PREFIX}{codex_default_model()}"
    return {CODEX: found[own], **found} if own in found else found


def codex_default_efforts() -> dict[str, object]:
    """Returns the level Codex runs each model at by itself, unchecked, by model value.

    The one its config names, else the model's own. `codex` stands for Codex's default model.
    Empty when a profile is selected, or when `command` sets a level or a model.
    """
    return _cached("codex_default_efforts", _read_codex_default_efforts)


# A word of `command` that selects a profile. The value of a separate `-c` or `--config` is a word
# of its own.
_CODEX_PROFILE_RE = re.compile(r"-p|--profile|(-c=?|--config=)?profile\s*=")
# A word of `command` that selects a profile or sets a level or a model.
_CODEX_PICK_RE = re.compile(
    _CODEX_PROFILE_RE.pattern + r"|-m|--model|(-c=?|--config=)?(model|model_reasoning_effort)\s*="
)


def _read_codex_default_efforts() -> dict[str, object]:
    # A level sent by the board would replace the one a profile or `command` sets.
    words = shlex.split(command(CODEX))
    if _codex_config().get("profile") or any(_CODEX_PICK_RE.match(word) for word in words):
        return {}
    named = codex_default_effort()
    found = {
        CODEX_PREFIX + model["slug"]: named or model.get("default_reasoning_level")
        for model in _catalog()
    }
    return {CODEX: found.get(f"{CODEX_PREFIX}{codex_default_model()}"), **found}


def _catalog() -> list[dict]:
    """Returns the catalog entries of the models Codex offers.

    Read from Codex's own cache of the catalog, so the list follows Codex without a board
    release. An unreadable cache offers only Codex's default. A cache a newer Codex wrote
    offers only the models the launched CLI ships.
    """
    return _cached("codex_catalog", _read_catalog)


def _read_catalog() -> list[dict]:
    try:
        catalog = json.loads((CODEX_HOME / "models_cache.json").read_text("utf-8"))
    except (OSError, ValueError):
        return []
    if not isinstance(catalog, dict):
        return []
    written_by = _version(str(catalog.get("client_version") or ""))
    running = _codex_version()
    shipped = None
    if written_by and running and written_by > running:
        # A newer Codex on this machine (the desktop app, its background server) wrote the
        # catalog. Its new models are refused for the older CLI the board launches.
        shipped = _ask_codex(("debug", "models", "--bundled"), _slugs)
        if shipped is None:
            return []
    models = catalog.get("models")
    found = []
    for entry in models if isinstance(models, list) else []:
        if not isinstance(entry, dict) or entry.get("visibility") != "list":
            continue
        slug = entry.get("slug")
        if not isinstance(slug, str) or not CODEX_MODEL_RE.fullmatch(slug):
            continue
        if shipped is None or slug in shipped:
            found.append(entry)
    # Codex defaults to the listed model with the lowest priority, whatever the file's order.
    return sorted(found, key=_priority)


def _priority(entry: dict) -> float:
    """Returns the catalog entry's priority, or infinity when it names no whole number."""
    priority = entry.get("priority")
    return priority if isinstance(priority, int) else math.inf


def _slugs(text: str) -> frozenset[str] | None:
    """Returns the slug of every model in a Codex catalog, or None when `text` is not one."""
    catalog = json.loads(text)
    models = catalog.get("models") if isinstance(catalog, dict) else None
    if not isinstance(models, list):
        return None
    return frozenset(
        entry["slug"]
        for entry in models
        if isinstance(entry, dict) and isinstance(entry.get("slug"), str)
    )


_VERSION_RE = re.compile(r"(\d+)\.(\d+)\.(\d+)")
_CLI_ANSWERS: dict[tuple, object] = {}


def _version(text: str) -> tuple[int, ...] | None:
    found = _VERSION_RE.search(text)
    return tuple(int(part) for part in found.groups()) if found else None


def _ask_codex(args: tuple[str, ...], parse):
    """Returns `parse` of what the Codex CLI the board launches prints for `args`, or None.

    Asked once per installed binary, so an upgrade is noticed without running it on every poll.
    """
    path = shutil.which(_COMMANDS[CODEX].split()[0])
    if path is None:
        return None
    try:
        key = (path, Path(path).resolve().stat().st_mtime_ns, args)
    except OSError:
        return None
    if key not in _CLI_ANSWERS:
        try:
            done = subprocess.run(  # noqa: S603 - fixed argv
                [path, *args], capture_output=True, text=True, timeout=10, check=False
            )
            _CLI_ANSWERS[key] = parse(done.stdout) if done.returncode == 0 else None
        except (OSError, ValueError, subprocess.SubprocessError):
            _CLI_ANSWERS[key] = None
    return _CLI_ANSWERS[key]


def _codex_version() -> tuple[int, ...] | None:
    """Returns the version of the Codex CLI the board launches, or None when unknown."""
    return _ask_codex(("--version",), _version)


# The other name `ps` can show for an MCP server's command.
_SHOWN_AS = {"npx": "npm", "python3": "python"}


def codex_helper(command: str) -> bool:
    """Whether a child of Codex is one of its own helpers, such as a configured MCP server.

    `command` is the child's line in the process table. A server that is not in Codex's own
    `config.toml`, or that cannot be recognised there, does not count.
    """
    words = command.split()
    if words and os.path.basename(words[0]) == "codex-code-mode-host":
        return True
    shown = {*words, *(os.path.basename(word).lower() for word in words)}
    for server in _mcp_servers():
        program = os.path.basename(str(server["command"])).lower()
        args = " ".join(map(str, server.get("args", ()))).split()
        # `npm exec` leaves its own flags out of the line.
        named = {arg for arg in args if not arg.startswith("-")}
        if named <= shown and {program, _SHOWN_AS.get(program)} & shown:
            return True
    return False


def _codex_config() -> dict:
    """Returns the user's own Codex config, or an empty one when it cannot be read."""
    return _read_codex_config(CODEX_HOME) or {}


def _read_codex_config(folder: Path) -> dict | None:
    """Returns the Codex config in `folder`, or an empty one when it is missing or invalid.

    Returns None for one that `config_bytes` refuses or that nests too deeply. Only for
    trusted configs, because parsing a small one can exhaust the memory.
    """
    data = config_bytes(folder / "config.toml")
    if data is None:
        return None
    try:
        return tomllib.loads(data.decode("utf-8"))
    except RecursionError:
        return None
    except ValueError:
        return {}


def config_bytes(path: Path) -> bytes | None:
    """Returns the bytes of the agent config at `path`, empty when it is missing or unreadable.

    Returns None for one that is no regular file or is over `CONFIG_MAX`.
    """
    try:
        # Opening a named pipe would otherwise wait for a writer.
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        try:
            if not stat.S_ISREG(os.fstat(fd).st_mode):
                return None
            with open(fd, "rb", closefd=False) as file:
                data = file.read(CONFIG_MAX + 1)
        finally:
            os.close(fd)
    except OSError:
        return b""
    return data if len(data) <= CONFIG_MAX else None


def _mcp_servers() -> list[dict]:
    """Returns the MCP servers Codex's config starts as a process of their own."""
    servers = _codex_config().get("mcp_servers")
    if not isinstance(servers, dict):
        return []
    return [s for s in servers.values() if isinstance(s, dict) and s.get("command")]


def of_conversation(cid: str | None) -> str:
    if cid and cid.startswith(ANTIGRAVITY_PREFIX):
        return ANTIGRAVITY
    return CODEX if cid and cid.startswith(CODEX_PREFIX) else CLAUDE


def codex_id(cid: str | None) -> str | None:
    """Returns the Codex thread id a stored conversation id holds, or None."""
    if not cid or not cid.startswith(CODEX_PREFIX):
        return None
    thread = cid[len(CODEX_PREFIX) :]
    return thread if CODEX_ID_RE.fullmatch(thread) else None


def receipt_id(value: object) -> bool:
    """Whether a turn or prompt ID can be kept with a sent backlog entry."""
    return (
        isinstance(value, str)
        and 0 < len(value) <= 256
        and value.isprintable()
        and bool(value.strip())
    )


def skill_call(text: str, agent: str) -> str:
    """Returns `text` with a leading skill call written the way `agent` calls skills.

    Both agents read the same skills. Claude calls one as `/name` and Codex as `$name`. Text
    that starts with neither, or with a file's path, is a plain prompt and is returned unchanged.
    """
    if not SKILL_CALL_RE.match(text):
        return text
    return ("$" if agent == CODEX else "/") + text[1:]


def _sessions_dir() -> Path:
    return CODEX_HOME / "sessions"


def codex_rollout(cid: str | None) -> Path | None:
    """Returns the file Codex keeps a conversation in, or None when it has none."""
    thread = codex_id(cid)
    if thread is None:
        return None
    try:
        return next(iter(_sessions_dir().glob(f"*/*/*/rollout-*-{thread}.jsonl")), None)
    except OSError:
        return None


def codex_subagent_rollouts(cid: str | None, since: float) -> list[Path]:
    """Returns the files of the subagents a Codex conversation started, written after `since`."""
    thread = codex_id(cid)
    if thread is None:
        return []
    try:
        paths = list(_sessions_dir().glob("*/*/*/rollout-*.jsonl"))
    except OSError:
        return []
    return [p for p in paths if _written_since(p, since) and _started_by(p, thread)]


def _written_since(path: Path, since: float) -> bool:
    try:
        return path.stat().st_mtime > since
    except OSError:
        return False


def _started_by(path: Path, thread: str) -> bool:
    """Whether the Codex conversation in the file `path` is a subagent `thread` started."""
    try:
        # Only the first record, since a subagent's file can repeat its parent's after its own.
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            entry = json.loads(handle.readline())
    except (OSError, ValueError):
        return False
    meta = entry.get("payload") if isinstance(entry, dict) else None
    if not isinstance(meta, dict) or meta.get("id") == thread:
        return False
    return thread in (meta.get("session_id"), meta.get("parent_thread_id"))


# Records read looking for the first prompt. Codex files its own context messages first.
ROLLOUT_SCAN = 32


def _read_rollout(path: Path) -> tuple[dict, list[str]] | None:
    """Returns a rollout's session record and the text of its first user messages."""
    meta = None
    said: list[str] = []
    try:
        with path.open("r", encoding="utf-8", errors="replace") as handle:
            for _, line in zip(range(ROLLOUT_SCAN), handle, strict=False):
                try:
                    entry = json.loads(line)
                except ValueError:
                    continue
                payload = entry.get("payload") if isinstance(entry, dict) else None
                if not isinstance(payload, dict):
                    continue
                if entry.get("type") == "session_meta":
                    meta = payload
                elif payload.get("type") == "message" and payload.get("role") == "user":
                    for part in payload.get("content") or []:
                        if isinstance(part, dict) and isinstance(part.get("text"), str):
                            said.append(" ".join(part["text"].split()))
    except OSError:
        return None
    return (meta, said) if meta else None


def rollout_cwd(path: Path) -> Path | None:
    """Returns the directory a Codex conversation ran in."""
    read = _read_rollout(path)
    where = read[0].get("cwd") if read else None
    return Path(where) if isinstance(where, str) and where else None


def _started(meta: dict) -> float | None:
    stamp = str(meta.get("timestamp") or "")
    try:
        return calendar.timegm(time.strptime(stamp[:19], "%Y-%m-%dT%H:%M:%S"))
    except ValueError:
        return None


# How much of a first prompt is kept to recognise the conversation it started.
PROMPT_PROBE = 64
# Codex stamps a conversation when its first message is sent, so a little before the launch
# is allowed for clocks that disagree.
LAUNCH_SKEW = 5.0
# How long a launch waits for a conversation holding its first prompt before it takes the
# oldest new one in its directory.
PROMPT_MATCH_GRACE = 60.0


def find_codex_conversation(
    cwd: Path,
    since: float,
    probe: str = "",
    claimed: set[str] = frozenset(),
    now: float = 0.0,
    others: Sequence[str] = (),
) -> str | None:
    """Returns the stored id of the Codex conversation a launch in `cwd` at `since` started.

    Codex names its conversation only once it runs, so the board looks for the oldest
    unclaimed one started in that directory after the launch. With a `probe` (the opening of
    the first prompt), one holding it is preferred, so two launches in one directory are not
    swapped. Past `PROMPT_MATCH_GRACE` any new one is taken, in case Codex stored the prompt
    rewritten. A conversation holding one of `others`, the probes of other waiting launches,
    is taken only on this launch's own probe.
    """
    now = now or time.time()
    days = {
        time.strftime("%Y/%m/%d", convert(at))
        for at in (since, now)
        for convert in (time.localtime, time.gmtime)
    }
    want = str(cwd.resolve())
    found = []
    for day in sorted(days):
        try:
            paths = list((_sessions_dir() / day).glob("rollout-*.jsonl"))
        except OSError:
            continue
        for path in paths:
            try:
                if path.stat().st_mtime < since - LAUNCH_SKEW:
                    continue
            except OSError:
                continue
            read = _read_rollout(path)
            if read is None:
                continue
            meta, said = read
            thread = str(meta.get("id") or "")
            started = _started(meta)
            if (
                not CODEX_ID_RE.fullmatch(thread)
                or CODEX_PREFIX + thread in claimed
                or started is None
                or started < since - LAUNCH_SKEW
                or str(Path(str(meta.get("cwd") or "/")).resolve()) != want
            ):
                continue
            theirs = any(other in text for other in others if other for text in said)
            holds = any(probe in text for text in said) if probe else not theirs
            found.append((started, thread, holds, theirs))
    found.sort()
    match = next((thread for _, thread, holds, _ in found if holds), None)
    if match is None and (not probe or now - since >= PROMPT_MATCH_GRACE):
        match = next((thread for _, thread, _, theirs in found if not theirs), None)
    return None if match is None else CODEX_PREFIX + match


def launch_time(launch: dict) -> float:
    at = launch.get("at")
    return float(at) if isinstance(at, (int, float)) else 0.0


def find_launched(
    launch: dict, claimed: set[str] = frozenset(), others: Sequence[str] = ()
) -> str | None:
    """Returns the stored id of the conversation a recorded Codex launch started, or None.

    `launch` is the record `workflow.codex_launch` returns, and `others` is what
    `workflow.codex_probes` returns for it.
    """
    return find_codex_conversation(
        Path(str(launch.get("cwd") or "/")),
        launch_time(launch),
        str(launch.get("probe") or ""),
        claimed,
        others=others,
    )
