"""Codex accounts. Each one is a `CODEX_HOME`, asked through a short-lived `codex app-server`."""

from __future__ import annotations

import contextlib
import json
import shlex
import subprocess
import time
import webbrowser
from collections.abc import Iterator
from dataclasses import replace
from pathlib import Path

from .. import agents
from ..agent_driver import LIMIT_WINDOWS, AgentError, JsonLines, Pipe, is_number
from ..codex_driver import WebSocket, client_info
from . import store
from .base import (
    AlreadyAdded,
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

# How long a question may take before its `codex app-server` is killed.
ASK_SECONDS = 20.0
# Where OpenAI makes an API key.
KEYS_URL = "https://platform.openai.com/api-keys"
API_KEY = "API key"
# What Codex writes in place of the middle of a key.
KEY_MASK = "***"
# What a message shows in place of a key that Codex repeats.
HIDDEN_KEY = "[API key]"

PLANS = {
    "free": "Free",
    "go": "Go",
    "plus": "Plus",
    "pro": "Pro",
    "prolite": "Pro Lite",
    "promax": "Pro Max",
    "team": "Team",
    "business": "Business",
    "enterprise": "Enterprise",
    "edu": "Edu",
}
# The limit that holds for every model. Any other id is a meter of its own.
MAIN_LIMIT = "codex"
DAY_MINUTES = 1440


# What every account shares, made if missing, or Codex would give an account one of its own. Codex
# locks a conversation in `thread-writer-locks`, so two accounts never write one at a time.
SHARED_DIRS = (
    "archived_sessions",
    "plugins",
    "rules",
    "sessions",
    "shell_snapshots",
    "skills",
    "thread-writer-locks",
)
# What stays an account's own: the login, the models its plan offers, and the shared server, whose
# socket would run a session on the other login.
PRIVATE = ("log", "memories", "tmp")
PRIVATE_STARTS = (".", "app-server", "auth", "models_cache")
# SQLite finds these beside the database's real path by itself.
PRIVATE_ENDS = ("-shm", "-wal")


class NoDaemon(ProviderError):
    """No daemon runs the account's sessions, or this Codex has none to join."""


def _private(name: str) -> bool:
    return name in PRIVATE or name.startswith(PRIVATE_STARTS) or name.endswith(PRIVATE_ENDS)


class AppServer:
    """The questions Pullman asks a running `codex app-server`, once it introduced itself."""

    def __init__(self, lines: JsonLines | WebSocket, timeout: float) -> None:
        self._lines = lines
        self._timeout = timeout
        self._deadline = time.monotonic() + timeout
        self._last_id = 0
        self.request("initialize", {"clientInfo": client_info()})
        self.notify("initialized")

    def notify(self, method: str) -> None:
        self._lines.send(json.dumps({"method": method}))

    def request(self, method: str, params: dict | None = None) -> dict:
        """Returns the result of `method`, skipping notifications. Raises `ProviderError`."""
        self._last_id += 1
        message = {"id": self._last_id, "method": method}
        if params is not None:
            message["params"] = params
        self._lines.send(json.dumps(message))
        while True:
            reply = self._next()
            if reply.get("id") != self._last_id:
                continue
            if "error" in reply:
                error = reply["error"]
                text = error.get("message") if isinstance(error, dict) else error
                raise ProviderError(f"Codex refused: {text}")
            result = reply.get("result")
            return result if isinstance(result, dict) else {}

    def sign_in(self, browser: BrowserSignIn) -> None:
        """Opens ChatGPT's sign-in and returns once it finished. Raises `ProviderError`."""
        started = self.request("account/login/start", {"type": "chatgpt"})
        browser.url = str(started.get("authUrl") or "")
        if not browser.url.startswith("https://"):
            raise ProviderError("Codex gave no page to sign in on")
        webbrowser.open(browser.url)
        while (line := browser.next_line(self._lines)) is not None:
            with contextlib.suppress(ValueError):
                message = json.loads(line)
                if message.get("method") == "account/login/completed":
                    ended = message.get("params") or {}
                    if ended.get("success"):
                        return
                    raise ProviderError(str(ended.get("error") or "Codex's sign-in did not finish"))
        raise ProviderError("Codex exited before the sign-in finished")

    def _next(self) -> dict:
        while True:
            try:
                text = self._lines.recv(self._deadline)
            except TimeoutError:
                raise ProviderError(
                    f"Codex did not answer within {self._timeout:.0f} seconds"
                ) from None
            if text is None:
                raise ProviderError("Codex exited before it answered")
            try:
                message = json.loads(text)
            except ValueError:
                continue
            if isinstance(message, dict):
                return message


@contextlib.contextmanager
def app_server(
    command: list[str], env: dict[str, str], timeout: float = ASK_SECONDS
) -> Iterator[AppServer]:
    """Runs a `codex app-server` ready for requests. It runs no turn, so it spends no usage."""
    try:
        with conversation([*command, "app-server"], env) as lines:
            yield AppServer(lines, timeout)
    except OSError as exc:
        raise ProviderError(f"Codex could not be asked: {exc}") from exc


@contextlib.contextmanager
def daemon(
    command: list[str], env: dict[str, str], timeout: float = ASK_SECONDS
) -> Iterator[AppServer]:
    """Joins the daemon that runs the account's sessions.

    Raises `NoDaemon` when none does, and another `ProviderError` when it does not answer as one.
    """
    try:
        with running([*command, "app-server", "proxy"], env) as proc:
            channel = WebSocket(Pipe(proc))
            try:
                channel.handshake(time.monotonic() + timeout)
            except (EOFError, BrokenPipeError) as exc:
                # The proxy exits at once when it has no daemon to connect to.
                raise NoDaemon("no Codex daemon is running") from exc
            yield AppServer(channel, timeout)
    except (AgentError, EOFError, OSError, ValueError) as exc:
        raise ProviderError(f"Codex's daemon could not be asked: {exc}") from exc


class CodexAccounts(Provider):
    id = agents.CODEX
    label = "Codex"
    home_env = "CODEX_HOME"
    api_plan = API_KEY
    takes_key = True
    login_env = (
        "CODEX_ACCESS_TOKEN",
        "OPENAI_FEDERATION_RULE_ID",
        "OPENAI_IDENTITY_TOKEN_FILE",
        "OPENAI_IDENTITY_TOKEN_SOURCE",
        "OPENAI_SPIFFE_AUDIENCE",
        "OPENAI_SPIFFE_ID",
        "OPENAI_WORKLOAD_IDENTITY_CONTEXT",
    )

    def command(self) -> list[str]:
        return shlex.split(agents.command(agents.CODEX))

    def sign_in_argv(self, email: str = "", api: bool = False) -> list[str]:  # noqa: ARG002 - Codex takes no email
        return [*self.command(), "login"]

    def sign_in(self, home: Path, email: str, browser: BrowserSignIn, api: bool = False) -> None:  # noqa: ARG002 - Codex takes no email
        if api:
            self.store_key(home, browser.ask_key(KEYS_URL))
            return
        with app_server(self.command(), self.env(home)) as server:
            server.sign_in(browser)

    def store_key(self, home: Path, key: str) -> None:
        # Before the key is stored, since storing it takes the place of the one `home` has.
        for other in store.added():
            if other.provider == self.id and other.home != home and _shown_as(key, other.identity):
                raise AlreadyAdded(f"{other.email} is already added")
        command, env = self.command(), self.env(home)
        with contextlib.ExitStack() as servers:
            try:
                # It sends the key it holds in memory, so one stored past it would reach no session.
                server = servers.enter_context(daemon(command, env))
            except NoDaemon:
                server = servers.enter_context(app_server(command, env))
            try:
                # Codex stores it unchecked. A session's first request finds out whether it works.
                server.request("account/login/start", {"type": "apiKey", "apiKey": key})
            except ProviderError as exc:
                raise ProviderError(str(exc).replace(key, HIDDEN_KEY)) from None

    def sign_out_argv(self) -> list[str]:
        return [*self.command(), "logout"]

    def prepare(self, home: Path) -> None:
        for name in SHARED_DIRS:
            (agents.CODEX_HOME / name).mkdir(parents=True, exist_ok=True)
        link_shared(agents.CODEX_HOME, home, _private)

    def login(self, home: Path) -> Login:
        with app_server(self.command(), self.env(home)) as server:
            login = login_of(server.request("account/read", {}))
        if login.plan != self.api_plan:
            return login
        shown = self._shown_key(home)
        return replace(login, email=shown, identity=shown)

    def _shown_key(self, home: Path) -> str:
        """Returns the API key of `home` as Codex shows it, such as `sk-proj-***wxyz1`.

        Empty when Codex does not say. Of a short key it shows only the mask, which names nothing.
        """
        try:
            said = subprocess.run(  # noqa: S603 - the program is the configured Codex
                [*self.command(), "login", "status"],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                errors="replace",
                timeout=ASK_SECONDS,
                check=False,
                stdin=subprocess.DEVNULL,
                cwd=neutral_dir(),
                env=self.env(home),
            ).stdout
        except (OSError, subprocess.SubprocessError):
            return ""
        shown = (word for word in said.split() if KEY_MASK in word)
        return next((word for word in shown if not word.startswith(KEY_MASK)), "")

    def usage(self, home: Path) -> Usage:
        with app_server(self.command(), self.env(home)) as server:
            return usage_of(server.request("account/rateLimits/read"), time.time())


def _shown_as(key: str, shown: str) -> bool:
    """Whether Codex shows `key` as `shown`, such as `sk-proj-***wxyz1`."""
    start, _, end = shown.partition(KEY_MASK)
    return bool(start and end) and key.startswith(start) and key.endswith(end)


def login_of(result: dict) -> Login:
    """Returns who an `account/read` result names. It has no name for an API key."""
    account = result.get("account")
    if not isinstance(account, dict):
        return Login(signed_in=False)
    email = account.get("email") if isinstance(account.get("email"), str) else ""
    plan = account.get("planType") if isinstance(account.get("planType"), str) else ""
    routing = result.get("workspaceRouting")
    workspace = routing.get("chatgptAccountId") if isinstance(routing, dict) else None
    return Login(
        signed_in=True,
        email=email,
        identity=f"{workspace or ''}:{email}" if email else "",
        plan=PLANS.get(plan, plan) if account.get("type") == "chatgpt" else API_KEY,
    )


def usage_of(result: dict, now: float) -> Usage:
    """Returns the limits an `account/rateLimits/read` result holds. Raises `ProviderError`."""
    by_id = result.get("rateLimitsByLimitId")
    if not isinstance(by_id, dict) or not by_id:
        by_id = {MAIN_LIMIT: result.get("rateLimits")}
    found = []
    for limit_id, snapshot in sorted(by_id.items(), key=lambda item: item[0] != MAIN_LIMIT):
        if isinstance(snapshot, dict):
            found += _limits(limit_id, snapshot)
    if not found:
        raise ProviderError("Codex answered without any limits")
    credits = result.get("rateLimitResetCredits")
    credits = credits if isinstance(credits, dict) else {}
    count = credits.get("availableCount")
    rows = credits.get("credits")
    ends = [
        row["expiresAt"]
        for row in (rows if isinstance(rows, list) else ())
        if isinstance(row, dict)
        and row.get("status") == "available"
        and is_number(row.get("expiresAt"))
    ]
    return Usage(
        limits=tuple(found),
        updated_at=now,
        reset_credits=int(count) if is_number(count) else 0,
        credits_expire_at=min(ends, default=None),
    )


def _limits(limit_id: str, snapshot: dict) -> list[Limit]:
    """Returns a snapshot's windows, named by their length, since which slot holds one varies."""
    main = limit_id == MAIN_LIMIT
    named = snapshot.get("limitName") or snapshot.get("normalModelSlug") or limit_id
    found = []
    for slot in ("primary", "secondary"):
        window = snapshot.get(slot)
        if not isinstance(window, dict) or not is_number(window.get("usedPercent")):
            continue
        minutes = window.get("windowDurationMins")
        length = _length(minutes)
        name = LIMIT_WINDOWS.get(minutes, f"{minutes}m")
        resets = window.get("resetsAt")
        found.append(
            Limit(
                id=name if main else f"{name}:{limit_id}",
                label=length if main else f"{length}, {named}",
                used_percentage=float(window["usedPercent"]),
                resets_at=float(resets) if is_number(resets) else None,
                model=None if main else str(named),
            )
        )
    return found


def _length(minutes: object) -> str:
    if not is_number(minutes):
        return "Usage"
    if minutes == 7 * DAY_MINUTES:
        return "Weekly"
    if minutes % DAY_MINUTES == 0:
        return f"{minutes // DAY_MINUTES} days"
    return f"{minutes / 60:g} hours"
