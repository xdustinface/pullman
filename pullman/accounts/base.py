"""What every account provider answers, and the shapes it answers in.

A provider is one agent vendor, such as Claude. Each of its accounts has a folder of its own,
holding that account's login. Pullman hands the folder to the vendor's CLI and never reads,
copies or passes on the login in it.
"""

from __future__ import annotations

import contextlib
import os
import queue
import signal
import subprocess
import threading
import time
from abc import ABC, abstractmethod
from collections.abc import Callable, Iterator
from dataclasses import dataclass
from pathlib import Path

from .. import agents
from ..agent_driver import JsonLines, Pipe
from ..cache import cache_dir
from . import store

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


# How long a sign-in in the browser may take, and how often it looks for a cancel or a code.
SIGN_IN_SECONDS = 900.0
SIGN_IN_POLL_SECONDS = 0.3


class ProviderError(RuntimeError):
    """A provider's CLI could not be run, or did not answer in a shape Pullman knows."""


class AlreadyAdded(ProviderError):
    """The sign-in named an account that is in the list already."""


class BrowserSignIn:
    """A vendor's own sign-in that the operator finishes in the browser.

    `url` is the vendor's page once it is known. With `takes_code`, that page can end in a code to
    hand back through `paste`.
    """

    def __init__(self) -> None:
        self.url = ""
        self.takes_code = False
        self._codes: queue.SimpleQueue[str] = queue.SimpleQueue()
        self._cancelled = threading.Event()
        self._deadline = time.monotonic() + SIGN_IN_SECONDS

    def paste(self, code: str) -> None:
        self._codes.put(code)

    def cancel(self) -> None:
        self._cancelled.set()

    def cancelled(self) -> bool:
        return self._cancelled.is_set()

    def next_line(self, lines: JsonLines) -> str | None:
        """Returns the CLI's next line, or None once it exited, and hands it any pasted code.

        Raises `ProviderError` once the sign-in is cancelled or out of time.
        """
        while not self.cancelled():
            if time.monotonic() > self._deadline:
                raise ProviderError("nobody finished the sign-in in time")
            with contextlib.suppress(queue.Empty):
                lines.send(self._codes.get_nowait())
            with contextlib.suppress(TimeoutError):
                return lines.recv(time.monotonic() + SIGN_IN_POLL_SECONDS)
        raise ProviderError("the sign-in was cancelled")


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
    # When the subscription began, in epoch seconds. It bills again every month from then.
    subscribed_at: float | None = None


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
    # Whether sessions can run on the CLI's own login, outside any account added to Pullman.
    own_login: bool = True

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
    def sign_in(self, home: Path | None, email: str, browser: BrowserSignIn) -> None:
        """Runs the vendor's own sign-in until the operator finished it in the browser.

        Opens the vendor's page. Raises `ProviderError` when it did not finish.
        """

    @abstractmethod
    def sign_out_argv(self) -> list[str]:
        """Returns the command that drops a folder's login."""

    @abstractmethod
    def prepare(self, home: Path) -> None:
        """Links `home` to the conversations and settings of the CLI's own folder.

        Runs before every launch, so it picks up what the own folder gained since. Only the
        login stays apart. Raises `OSError`.
        """

    def own_home(self) -> str | None:
        """Returns the folder the operator's environment picks for the CLI's own login, if any.

        A board started from one of its own sessions inherits that session's account folder,
        which is never the operator's pick.
        """
        return store.not_ours(os.environ.get(self.home_env))

    def selection(self, home: Path | None) -> dict[str, str | None]:
        """Returns the variables that pick the account in `home`. None is one to unset."""
        if home is None:
            return {self.home_env: self.own_home()}
        return {**dict.fromkeys(self.login_env), self.home_env: str(home)}

    def launch_words(self, home: Path | None) -> list[str]:
        """Returns the words that go between `env` and the CLI to run it on the account in `home`.

        For the CLI's own login, that `env` has to drop the variables of `selection` itself.
        """
        if home is not None:
            return agents.account_words(self.id, home)
        return [f"{name}={value}" for name, value in self.selection(home).items() if value]

    def env(self, home: Path | None) -> dict[str, str]:
        """Returns the environment the CLI runs in to use the account in `home`."""
        selected = self.selection(home)
        env = {k: v for k, v in os.environ.items() if k not in SESSION_ENV and k not in selected}
        return env | {name: value for name, value in selected.items() if value is not None}


def link_shared(own: Path, home: Path, private: Callable[[str], bool]) -> None:
    """Links every entry of `own` into `home`, except those `private` names.

    An entry `home` already has for itself is left alone, since it may be the only copy.
    """
    for entry in own.iterdir():
        link = home / entry.name
        if private(entry.name) or (link.exists() and not link.is_symlink()):
            continue
        if link.is_symlink():
            if os.readlink(link) == str(entry):
                continue
            link.unlink()
        # Another launch can link it at the same moment.
        with contextlib.suppress(FileExistsError):
            link.symlink_to(entry)


def neutral_dir() -> Path:
    """Returns an empty private folder to run a CLI in, so no project's own settings apply.

    The temp folder itself can be shared, and another user could put settings there. Raises
    `PermissionError` as `cache_dir` does.
    """
    return cache_dir("neutral")


@contextlib.contextmanager
def conversation(argv: list[str], env: dict[str, str]) -> Iterator[JsonLines]:
    """Runs a CLI that talks JSON lines, for a few questions. Raises `OSError` when it cannot."""
    with running(argv, env) as proc:
        yield JsonLines(Pipe(proc))


@contextlib.contextmanager
def running(
    argv: list[str], env: dict[str, str], stderr: int = subprocess.DEVNULL
) -> Iterator[subprocess.Popen]:
    """Runs a CLI that Pullman talks to through its stdin and stdout. Raises `OSError`.

    It is always killed with its whole process group, since an npm install runs the real
    binary as a child.
    """
    with subprocess.Popen(  # noqa: S603 - the program is the board's configured agent
        argv,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=stderr,
        bufsize=0,
        start_new_session=True,
        cwd=neutral_dir(),
        env=env,
    ) as proc:
        try:
            yield proc
        finally:
            with contextlib.suppress(OSError):
                os.killpg(proc.pid, signal.SIGKILL)
