"""What every account provider answers, and the shapes it answers in.

A provider is one agent vendor, such as Claude. Each of its accounts has a folder of its own,
holding that account's login. Pullman hands the folder to the vendor's CLI and never reads,
copies or passes on the login in it.
"""

from __future__ import annotations

import contextlib
import os
import signal
import subprocess
from abc import ABC, abstractmethod
from collections.abc import Iterator
from dataclasses import dataclass
from pathlib import Path

from ..agent_driver import JsonLines, Pipe
from ..cache import cache_dir

# Environment a session gives the commands it runs. A CLI started with it would take itself for
# part of that session.
SESSION_ENV = (
    "CLAUDECODE",
    "CLAUDE_CODE_CHILD_SESSION",
    "CLAUDE_CODE_ENTRYPOINT",
    "CLAUDE_CODE_MESSAGING_SOCKET",
    "CLAUDE_CODE_MESSAGING_TOKEN",
    "CLAUDE_CODE_SESSION_ID",
    "CLAUDE_CODE_SSE_PORT",
)


class ProviderError(RuntimeError):
    """A provider's CLI could not be run, or did not answer in a shape Pullman knows."""


@dataclass(frozen=True)
class Login:
    """Who an account folder is signed in as. Everything else is empty when it is not."""

    signed_in: bool
    email: str = ""
    # Tells two accounts apart. One email can belong to several organizations.
    identity: str = ""
    # Empty when the account has no paid plan.
    plan: str = ""
    # When the sign-in ends however much it is used, in epoch seconds, or None when unknown.
    expires_at: float | None = None


@dataclass(frozen=True)
class Limit:
    """One usage limit the provider reports."""

    id: str
    label: str
    used_percentage: float
    resets_at: float | None = None
    # The model the limit holds for, or None for a limit on everything.
    model: str | None = None


@dataclass(frozen=True)
class Usage:
    """An account's limits, read at `updated_at`."""

    limits: tuple[Limit, ...]
    updated_at: float
    # Unused credits that reset a limit early, and when the first of them expires.
    reset_credits: int = 0
    credits_expire_at: float | None = None


class Provider(ABC):
    """One agent vendor's accounts. `home` is an account's folder, None for the CLI's own."""

    id: str
    label: str
    # The variable that points the CLI at an account's folder.
    home_env: str
    # Variables that sign the CLI in by themselves, or point it at another folder's login,
    # whatever the folder in `home_env` holds.
    login_env: tuple[str, ...] = ()

    @abstractmethod
    def command(self) -> list[str]:
        """Returns the words that run the vendor's CLI."""

    @abstractmethod
    def login(self, home: Path | None) -> Login:
        """Returns who `home` is signed in as. Raises `ProviderError`."""

    @abstractmethod
    def usage(self, home: Path | None) -> Usage:
        """Returns the limits of the account in `home`. Raises `ProviderError`.

        Asking must not use any of them up.
        """

    @abstractmethod
    def sign_in_argv(self, email: str = "") -> list[str]:
        """Returns the command that runs the vendor's own sign-in, filled in with `email`."""

    @abstractmethod
    def sign_out_argv(self) -> list[str]:
        """Returns the command that drops a folder's login."""

    def env(self, home: Path | None) -> dict[str, str]:
        """Returns the environment the CLI runs in to use the account in `home`."""
        env = {k: v for k, v in os.environ.items() if k not in SESSION_ENV}
        if home is not None:
            for name in self.login_env:
                env.pop(name, None)
            env[self.home_env] = str(home)
        return env


def neutral_dir() -> Path:
    """Returns an empty private folder to run a CLI in, so no project's own settings apply.

    The temp folder itself can be shared, and another user could put settings there. Raises
    `PermissionError` as `cache_dir` does.
    """
    return cache_dir("neutral")


@contextlib.contextmanager
def conversation(argv: list[str], env: dict[str, str]) -> Iterator[JsonLines]:
    """Runs a CLI that talks JSON lines, for a few questions. Raises `OSError` when it cannot.

    It is always killed with its whole process group, since an npm install runs the real
    binary as a child.
    """
    with subprocess.Popen(  # noqa: S603 - the program is the board's configured agent
        argv,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        bufsize=0,
        start_new_session=True,
        cwd=neutral_dir(),
        env=env,
    ) as proc:
        try:
            yield JsonLines(Pipe(proc))
        finally:
            with contextlib.suppress(OSError):
                os.killpg(proc.pid, signal.SIGKILL)
