"""Claude accounts. Each one is a `CLAUDE_CONFIG_DIR`, as Claude Code's own docs suggest."""

from __future__ import annotations

import json
import shlex
import subprocess
import time
from datetime import datetime
from pathlib import Path

from .. import agents
from ..agent_driver import JsonLines, is_number
from .base import Limit, Login, Provider, ProviderError, Usage, conversation, neutral_dir

STATUS_SECONDS = 30.0
USAGE_SECONDS = 30.0

PLANS = {
    "max_20x": "Max 20x",
    "max_5x": "Max 5x",
    "max": "Max",
    "pro": "Pro",
    "team": "Team",
    "enterprise": "Enterprise",
}
API_BILLING = "API billing"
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

    def sign_in_argv(self, email: str = "") -> list[str]:
        return [*self.command(), "auth", "login", *(("--email", email) if email else ())]

    def sign_out_argv(self) -> list[str]:
        return [*self.command(), "auth", "logout"]

    def env(self, home: Path | None) -> dict[str, str]:
        env = super().env(home)
        if home is not None:
            # A profile in the shared `~/.config/anthropic` signs in a folder that holds no login.
            env["ANTHROPIC_CONFIG_DIR"] = str(home / "anthropic")
        return env

    def login(self, home: Path | None) -> Login:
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
            plan=API_BILLING if billed else PLANS.get(tier, tier),
            expires_at=_epoch(status.get("loginExpiresAt")),
        )

    def usage(self, home: Path | None) -> Usage:
        deadline = time.monotonic() + USAGE_SECONDS
        try:
            with conversation([*self.command(), *USAGE_FLAGS], self.env(home)) as lines:
                answer = _ask_usage(lines, deadline)
        except TimeoutError as exc:
            raise ProviderError("Claude did not report its limits in time") from exc
        except OSError as exc:
            raise ProviderError(f"Claude could not be asked for its limits: {exc}") from exc
        return usage_of(answer, time.time())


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
