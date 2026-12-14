"""Asks Claude Haiku one question, outside any session, on the account in use."""

from __future__ import annotations

import os
import shlex
import shutil
import subprocess

from .. import agents, state
from .claude import CLAUDE_ENV_SET, CLAUDE_ENV_UNSET, account_words

TIMEOUT = 60.0


def ask(system_prompt: str, text: str, *, tools: str = "", timeout: float = TIMEOUT) -> str | None:
    """Returns Haiku's answer to `text`, or None on a machine without Claude.

    Raises `OSError` or `subprocess.SubprocessError` when the call fails, and `ActionError` when
    the account in use cannot be read. It runs in the folder of pasted screenshots, the only one
    `tools` such as `Read` may reach by default.
    """
    claude = shlex.split(agents.command(agents.CLAUDE))
    if shutil.which(claude[0]) is None or state.DROPS_DIR is None:
        return None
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
        *("--model", "haiku"),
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
