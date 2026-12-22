"""Asks Claude which effort levels its models take, once a day and after an update."""

from __future__ import annotations

import shlex
import shutil
import sys
import threading
from pathlib import Path

from .. import accounts, agents, efforts
from ..agent_driver import AgentError
from ..claude_driver import list_efforts
from ..providers import UnreadableState
from .claude import CLAUDE_ENV_UNSET, account_words
from .common import ActionError

CHECK_SECONDS = 60.0
# A Claude that gave no answer is left alone for longer, since each try starts it again.
RETRY_SECONDS = 600.0


def watch(closed: threading.Event) -> None:
    """Keeps the levels those of the installed Claude until `closed`."""
    while True:
        if closed.wait(CHECK_SECONDS if refresh() else RETRY_SECONDS):
            return


def refresh() -> bool:
    """Asks Claude when it was updated or its last answer is too old. False when that failed."""
    command = shlex.split(agents.command(agents.CLAUDE))
    path = shutil.which(command[0])
    if path is None:
        return True
    try:
        # The command can be a wrapper, which stays the same when the `claude` it runs is updated.
        found = [path, shutil.which("claude") or path]
        source = [[name, Path(name).resolve().stat().st_mtime_ns] for name in found]
        if efforts.claude_source() == source:
            return True
        if accounts.in_use(agents.CLAUDE) is None:
            return True
        unset = [word for name in CLAUDE_ENV_UNSET for word in ("-u", name)]
        # `--safe-mode` keeps the user's hooks and MCP servers from starting for this.
        asked = ["env", *unset, *account_words(), *command, "--safe-mode"]
        efforts.remember_claude(source, list_efforts(asked))
    except (ActionError, AgentError, OSError, UnreadableState) as exc:
        # The exception's text can hold the whole command, so only its kind is printed.
        print(f"pullman: Claude's effort levels are unknown: {type(exc).__name__}", file=sys.stderr)
        return False
    return True
