"""Asks Claude which effort levels its models take and which one each runs at by itself.

Once a day, after an update and after a change of its command, settings or account.
"""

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
    """Asks Claude when something its answer depends on changed or the last one is too old.

    False when that failed, or when Claude listed the levels but not the default ones.
    """
    command = shlex.split(agents.command(agents.CLAUDE))
    path = shutil.which(command[0])
    if path is None:
        return True
    try:
        # The command can be a wrapper, which stays the same when the `claude` it runs is updated.
        found = [path, shutil.which("claude") or path]
        source = [[name, Path(name).resolve().stat().st_mtime_ns] for name in found]
        # An option such as `--effort` decides the default levels.
        source.append(command[1:])
        used = accounts.in_use(agents.CLAUDE)
        if used is None:
            return True
        # The default levels depend on the account's plan and the user's settings.
        own = used.account.home / "settings.json"
        source.append([str(own), own.stat().st_mtime_ns if own.exists() else None])
        if efforts.claude_source() == source:
            return True
        unset = [word for name in CLAUDE_ENV_UNSET for word in ("-u", name)]
        # `--safe-mode` keeps the user's hooks and MCP servers from starting for this. Only the
        # user's settings are read, since a project's must not decide the default levels.
        flags = ["--safe-mode", "--setting-sources", "user"]
        asked = ["env", *unset, *account_words(), *command, *flags]
        listed, defaults = list_efforts(asked)
        efforts.remember_claude(source, listed, defaults)
    except (ActionError, AgentError, OSError, UnreadableState) as exc:
        # The exception's text can hold the whole command, so only its kind is printed.
        print(f"pullman: Claude's effort levels are unknown: {type(exc).__name__}", file=sys.stderr)
        return False
    if defaults is None:
        print("pullman: Claude's default effort levels are unknown", file=sys.stderr)
        return False
    return True
