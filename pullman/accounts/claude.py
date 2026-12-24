"""Claude accounts. Each one is a `CLAUDE_CONFIG_DIR`, as Claude Code's own docs suggest."""

from __future__ import annotations

import contextlib
import json
import shlex
import subprocess
import time
from datetime import datetime
from pathlib import Path

from .. import agents
from ..agent_driver import JsonLines, Pipe, is_number
from ..providers import UnreadableState, write_json
from . import store
from .base import (
    BrowserSignIn,
    Limit,
    Login,
    Provider,
    ProviderError,
    Usage,
    conversation,
    link_shared,
    neutral_dir,
    running,
)

STATUS_SECONDS = 30.0
USAGE_SECONDS = 30.0
# How long Claude may take to exit once its sign-in has closed its output.
EXIT_SECONDS = 10.0

# Entries of `~/.claude` that belong to one login or one running Claude. Everything else is
# shared, so conversations, settings and memory are one set whichever account runs.
PRIVATE = frozenset({"backups", "cache", "jobs", "statsig", "stats-cache.json", "telemetry"})
PRIVATE_PREFIXES = (".", "daemon")
# Made when missing, since Claude would otherwise create them in the account's own folder.
SHARED_DIRS = ("projects", "sessions", "tasks", "file-history", "plans", "session-env")

# Claude's state file, beside `~/.claude` and inside any other folder. It also names the login,
# so it is not linked. These keys are copied, or a new account would ask about them again.
STATE_FILE = ".claude.json"
STATE_KEYS = (
    "autoUpdates",
    "autoUpdatesProtectedForNative",
    "hasCompletedOnboarding",
    "installMethod",
    "lastOnboardingVersion",
    "mcpServers",
    "theme",
)
PROJECT_KEYS = (
    "allowedTools",
    "disabledMcpServers",
    "disabledMcpjsonServers",
    "enabledMcpjsonServers",
    "hasClaudeMdExternalIncludesApproved",
    "hasClaudeMdExternalIncludesWarningShown",
    "hasTrustDialogAccepted",
    "mcpServers",
)
# The project keys that list what was refused. Allowing an entry again removes it from its list.
REFUSAL_KEYS = ("disabledMcpServers", "disabledMcpjsonServers")
# The folder Claude holds while it rewrites its state file. Older than this, its maker died.
STATE_LOCK_STALE_SECONDS = 10.0

PLANS = {
    "max_20x": "Max 20x",
    "max_5x": "Max 5x",
    "max": "Max",
    "pro": "Pro",
    "team": "Team",
    "enterprise": "Enterprise",
}
# The windows that hold for every model, by the name Claude gives them.
WINDOWS = {"five_hour": "5 hours", "seven_day": "Weekly"}
# The weekly windows of one model that have a field of their own, beside the `model_scoped` list.
MODEL_WINDOWS = {"seven_day_opus": "Opus", "seven_day_sonnet": "Sonnet"}

# Asks for the usage alone: no settings, so no hooks, and no tools, MCP servers or transcript.
USAGE_FLAGS = (
    "-p",
    *("--input-format", "stream-json"),
    *("--output-format", "stream-json"),
    "--verbose",
    *("--setting-sources", ""),
    *("--tools", ""),
    "--strict-mcp-config",
    "--no-session-persistence",
)
REQUEST_ID = "pullman-usage"


class ClaudeAccounts(Provider):
    id = agents.CLAUDE
    label = "Claude"
    home_env = "CLAUDE_CONFIG_DIR"
    api_plan = "API billing"
    login_env = (
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_FEDERATION_RULE_ID",
        "ANTHROPIC_IDENTITY_TOKEN",
        "ANTHROPIC_IDENTITY_TOKEN_FILE",
        "ANTHROPIC_PROFILE",
        "CLAUDE_CODE_API_KEY_FILE_DESCRIPTOR",
        "CLAUDE_CODE_OAUTH_REFRESH_TOKEN",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_OAUTH_TOKEN_FILE_DESCRIPTOR",
        "CLAUDE_CODE_USE_ANTHROPIC_AWS",
        "CLAUDE_CODE_USE_ANTHROPIC_GOOGLE_CLOUD",
        "CLAUDE_CODE_USE_BEDROCK",
        "CLAUDE_CODE_USE_FOUNDRY",
        "CLAUDE_CODE_USE_MANTLE",
        "CLAUDE_CODE_USE_VERTEX",
        "CLAUDE_SECURESTORAGE_CONFIG_DIR",
    )

    def command(self) -> list[str]:
        return shlex.split(agents.command(agents.CLAUDE))

    def sign_in_argv(self, email: str = "", api: bool = False) -> list[str]:
        words = [*self.command(), "auth", "login", *(("--console",) if api else ())]
        return [*words, *(("--email", email) if email else ())]

    def sign_in(self, home: Path, email: str, browser: BrowserSignIn, api: bool = False) -> None:
        # Claude opens the page itself. The address it prints is for a browser that cannot
        # reach this machine, and ends in a code to paste back.
        said = ""
        try:
            argv, env = self.sign_in_argv(email, api), self.env(home)
            with running(argv, env, stderr=subprocess.STDOUT) as proc:
                lines = JsonLines(Pipe(proc))
                while (line := browser.next_line(lines)) is not None:
                    # Claude's prompt for the code ends no line, so what it says next follows it.
                    said = line.rpartition("> ")[2].strip()
                    if said.startswith("https://"):
                        browser.show(said, takes_code=True)
                failed = proc.wait(timeout=EXIT_SECONDS) != 0
        except (OSError, subprocess.SubprocessError) as exc:
            raise ProviderError(f"Claude's sign-in could not run: {exc}") from exc
        if failed:
            why = said.partition("log in: ")[2]
            raise ProviderError(why or "Claude's sign-in did not finish")

    def sign_out_argv(self) -> list[str]:
        return [*self.command(), "auth", "logout"]

    def selection(self, home: Path) -> dict[str, str | None]:
        # A profile in the shared `~/.config/anthropic` signs in a folder that holds no login.
        return {**super().selection(home), "ANTHROPIC_CONFIG_DIR": str(home / "anthropic")}

    def prepare(self, home: Path) -> None:
        own = own_folder()
        for name in SHARED_DIRS:
            (own / name).mkdir(parents=True, exist_ok=True)
        link_shared(own, home, _private)
        _share_state(home)

    def login(self, home: Path) -> Login:
        try:
            # Exits 1 when signed out, and still prints the status.
            out = subprocess.run(  # noqa: S603 - the program is the configured Claude
                [*self.command(), "auth", "status", "--json"],
                capture_output=True,
                text=True,
                timeout=STATUS_SECONDS,
                check=False,
                stdin=subprocess.DEVNULL,
                cwd=neutral_dir(),
                env=self.env(home),
            ).stdout
            status = json.loads(out)
        except (OSError, subprocess.SubprocessError, ValueError) as exc:
            raise ProviderError("Claude did not say who is signed in") from exc
        if not isinstance(status, dict) or not isinstance(status.get("loggedIn"), bool):
            raise ProviderError("Claude did not say who is signed in")
        if not status["loggedIn"]:
            return Login(signed_in=False)
        email = _text(status.get("email"))
        tier = _text(status.get("planTier")) or _text(status.get("subscriptionType"))
        # Only a claude.ai login has a plan. Any other one is billed by use.
        billed = not tier and status.get("authMethod") != "claude.ai"
        return Login(
            signed_in=True,
            email=email,
            identity=f"{_text(status.get('orgId'))}:{email}" if email else "",
            plan=self.api_plan if billed else PLANS.get(tier, tier),
            expires_at=_epoch(status.get("loginExpiresAt")),
            subscribed_at=_subscribed_at(home),
        )

    def usage(self, home: Path) -> Usage:
        deadline = time.monotonic() + USAGE_SECONDS
        try:
            with conversation([*self.command(), *USAGE_FLAGS], self.env(home)) as lines:
                answer = _ask_usage(lines, deadline)
        except TimeoutError as exc:
            raise ProviderError("Claude did not report its limits in time") from exc
        except OSError as exc:
            raise ProviderError(f"Claude could not be asked for its limits: {exc}") from exc
        return usage_of(answer, time.time())


def own_folder() -> Path:
    """Returns the folder Claude uses without an account of Pullman's."""
    return Path.home() / ".claude"


def _private(name: str) -> bool:
    return name in PRIVATE or name.startswith(PRIVATE_PREFIXES)


def _state_path(home: Path | None) -> Path:
    return (home or Path.home()) / STATE_FILE


def _state(home: Path | None) -> dict:
    """Returns Claude's state for an account's folder, or the operator's own for None.

    Empty when it cannot be read.
    """
    try:
        state = json.loads(_state_path(home).read_text("utf-8"))
    except (OSError, ValueError):
        return {}
    return state if isinstance(state, dict) else {}


def runs_mcp_server(command: str) -> bool:
    """Whether `command`, a line of the process table, starts an MCP server Claude is set up with.

    Only an exact match counts, so a server whose arguments use variables is not recognised.
    """
    states = [_state(None)]
    # A session on an added account keeps its servers in that account's folder.
    with contextlib.suppress(UnreadableState):
        states += [_state(a.home) for a in store.added() if a.provider == agents.CLAUDE]
    projects = [(state.get("projects") or {}).items() for state in states]
    entries = [entry for held in projects for entry in held]
    configs = [*states, *(entry for _, entry in entries)]
    for folder in {folder for folder, _ in entries}:
        # A pull request can bring this file.
        data = agents.config_bytes(Path(folder) / ".mcp.json")
        with contextlib.suppress(ValueError, RecursionError):
            configs.append(json.loads(data or b"null"))
    held = [c.get("mcpServers") for c in configs if isinstance(c, dict)]
    servers = [s for named in held if isinstance(named, dict) for s in named.values()]
    return any(_starts(server, command) for server in servers)


def _starts(server: object, command: str) -> bool:
    if not isinstance(server, dict) or not server.get("command"):
        return False
    args = server.get("args")
    line = [Path(str(server["command"])).name, *(args if isinstance(args, list) else [])]
    program, *rest = command.split() or [""]
    return " ".join(map(str, line)).split() == [Path(program).name, *rest]


def _share_state(home: Path) -> None:
    """Copies the operator's answers and MCP servers into `home`'s state. Never a login.

    Trust, tool permissions and MCP servers the account already holds are kept. Skipped while a
    running Claude rewrites the file, since the next launch tries again.
    """
    own = _state(None)
    wanted = {key: own[key] for key in STATE_KEYS if key in own}
    projects = {
        folder: {key: entry[key] for key in PROJECT_KEYS if key in entry}
        for folder, entry in (own.get("projects") or {}).items()
        if isinstance(entry, dict)
    }
    lock = home / f"{STATE_FILE}.lock"
    if not _take(lock):
        return
    try:
        held = _state(home)
        if not held and _state_path(home).exists():
            return
        kept = held.get("projects") or {}
        merged = {name: _filled(kept.get(name, {}), entry) for name, entry in projects.items()}
        if "mcpServers" in wanted:
            wanted["mcpServers"] = _combined(held.get("mcpServers"), wanted["mcpServers"])
        state = {**held, **wanted, "projects": {**kept, **merged}}
        if state != held:
            write_json(_state_path(home), state, pretty=True)
    finally:
        with contextlib.suppress(OSError):
            lock.rmdir()


def _filled(held: dict, own: dict) -> dict:
    """Returns the project entry `held` with the answers of `own` added to it.

    A list of refusals is copied only when `held` has none. Merging the two would refuse a server
    again after the account allowed it.
    """
    filled = dict(held)
    for key, value in own.items():
        if key not in REFUSAL_KEYS:
            filled[key] = _combined(held.get(key), value)
        elif key not in held:
            filled[key] = value
            if key == "disabledMcpjsonServers":
                approved = held.get("enabledMcpjsonServers") or ()
                filled[key] = [name for name in value or () if name not in approved]
    return filled


def _combined(held: object, own: object) -> object:
    """Returns the answer `held` with what only `own` has added, or `own` when `held` is unset.

    Claude writes false or an empty value for what was never answered.
    """
    if isinstance(held, dict) and isinstance(own, dict):
        return {**own, **held}
    if isinstance(held, list) and isinstance(own, list):
        return [*held, *(entry for entry in own if entry not in held)]
    return held or own


def _take(lock: Path) -> bool:
    for _ in range(2):
        try:
            lock.mkdir()
            return True
        except FileExistsError:
            with contextlib.suppress(OSError):
                if time.time() - lock.stat().st_mtime > STATE_LOCK_STALE_SECONDS:
                    lock.rmdir()
                    continue
            return False
    return False


def _subscribed_at(home: Path) -> float | None:
    """Returns when the signed-in account's subscription began, from Claude's own notes on it."""
    profile = _state(home).get("oauthAccount")
    return _epoch(profile.get("subscriptionCreatedAt")) if isinstance(profile, dict) else None


def _ask_usage(lines: JsonLines, deadline: float) -> dict:
    """Returns Claude's answer to `get_usage`. It runs no turn, so it spends no usage."""
    for name, request in (
        ("pullman-init", {"subtype": "initialize"}),
        # Without `skip_behaviors` Claude reads every saved conversation first, which takes long.
        (REQUEST_ID, {"subtype": "get_usage", "skip_behaviors": True}),
    ):
        lines.send(json.dumps({"type": "control_request", "request_id": name, "request": request}))
    while (text := lines.recv(deadline)) is not None:
        try:
            message = json.loads(text)
        except ValueError:
            continue
        if not isinstance(message, dict) or message.get("type") != "control_response":
            continue
        answer = message.get("response")
        if not isinstance(answer, dict) or answer.get("request_id") != REQUEST_ID:
            continue
        if answer.get("subtype") != "success" or not isinstance(answer.get("response"), dict):
            raise ProviderError("this Claude Code version does not report its limits")
        return answer["response"]
    raise ProviderError("Claude closed before it reported its limits")


def usage_of(answer: dict, now: float) -> Usage:
    """Returns the limits in a `get_usage` answer. Raises `ProviderError` when it has none.

    The request is experimental in Claude's SDK, so a field that moved is left out rather than
    read as zero.
    """
    rates = answer.get("rate_limits")
    if not isinstance(rates, dict):
        raise ProviderError("Claude reports no limits for this login")
    found = []
    for name, label in WINDOWS.items():
        limit = _limit(name, label, rates.get(name))
        if limit:
            found.append(limit)
    scoped = rates.get("model_scoped")
    for window in scoped if isinstance(scoped, list) else ():
        model = _text(window.get("display_name")) if isinstance(window, dict) else ""
        limit = model and _model_limit(model, window)
        if limit:
            found.append(limit)
    for name, model in MODEL_WINDOWS.items():
        limit = _model_limit(model, rates.get(name))
        if limit and limit.id not in [known.id for known in found]:
            found.append(limit)
    if not found:
        raise ProviderError("Claude answered without any limits")
    return Usage(limits=tuple(found), updated_at=now)


def _limit(name: str, label: str, window: object, model: str | None = None) -> Limit | None:
    if not isinstance(window, dict) or not is_number(window.get("utilization")):
        return None
    return Limit(name, label, float(window["utilization"]), _epoch(window.get("resets_at")), model)


def _model_limit(model: str, window: object) -> Limit | None:
    return _limit(f"seven_day:{model.lower()}", f"Weekly, {model}", window, model)


def _text(value: object) -> str:
    return value if isinstance(value, str) else ""


def _epoch(value: object) -> float | None:
    """Returns an ISO 8601 time in epoch seconds, or None."""
    try:
        return datetime.fromisoformat(value).timestamp() if isinstance(value, str) else None
    except ValueError:
        return None
