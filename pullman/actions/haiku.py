"""Asks Claude one question, outside any session, on the account in use. Haiku by default."""

from __future__ import annotations

import os
import shlex
import shutil
import subprocess

from .. import agents, pause, state
from .claude import CLAUDE_ENV_SET, CLAUDE_ENV_UNSET, account_words
from .common import ActionError

TIMEOUT = 60.0


class Paused(ActionError):
    """A request refused before Claude was called."""


def installed() -> bool:
    """Whether this machine has Claude to ask."""
    claude = shlex.split(agents.command(agents.CLAUDE))[0]
    return shutil.which(claude) is not None and state.DROPS_DIR is not None


def ask(
    system_prompt: str,
    text: str,
    *,
    tools: str = "",
    timeout: float = TIMEOUT,
    model: str = "haiku",
) -> str | None:
    """Returns the model's answer to `text`, or None on a machine without Claude.

    Raises `OSError` or `subprocess.SubprocessError` when the call fails, and `ActionError` when
    the account in use cannot be read. It runs in the folder of pasted screenshots, the only one
    `tools` such as `Read` may reach by default.
    """
    if not installed():
        return None
    with pause.card_request() as admitted:
        if not admitted:
            raise Paused("This repo is paused. Resume it to continue.", 409)
        return _ask(system_prompt, text, tools, timeout, model)


def _ask(system_prompt, text, tools, timeout, model):
    claude = shlex.split(agents.command(agents.CLAUDE))
    # The folder is only made by the first pasted file.
    state.DROPS_DIR.mkdir(parents=True, exist_ok=True)
    session_only = {*CLAUDE_ENV_UNSET, *dict(CLAUDE_ENV_SET)}
    # `--safe-mode` leaves out hooks, skills, MCP servers and CLAUDE.md but keeps the login. The
    # default permission mode limits Read to the folder the call runs in, unless the user's own
    # permission settings allow more. `--restricted` would enforce the limit, but it also ignores
    # a login set in the user's settings (`apiKeyHelper`, `env`).
    flags = (
        "-p",
        "--safe-mode",
        "--strict-mcp-config",
        "--no-session-persistence",
        *("--permission-mode", "default"),
        *("--tools", tools),
        *("--model", model),
        *("--system-prompt", system_prompt),
    )
    done = subprocess.run(  # noqa: S603 - the program is the board's configured Claude
        ["env", *account_words(), *claude, *flags],
        input=text,
        capture_output=True,
        text=True,
        encoding="utf-8",
        timeout=timeout,
        check=True,
        cwd=state.DROPS_DIR,
        env={k: v for k, v in os.environ.items() if k not in session_only},
    )
    return done.stdout.strip()
