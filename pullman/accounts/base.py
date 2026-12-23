"""What every account provider answers, and the shapes it answers in.

A provider is one agent vendor, such as Claude. Each of its accounts has a folder of its own,
holding that account's state. Claude and Codex sign in separately. Antigravity uses an explicit
link to the shared login. Pullman never reads, copies or passes on a stored login. An API key the
operator pastes goes straight to the vendor's CLI, which stores it.
"""

from __future__ import annotations

import contextlib
import os
import queue
import re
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
# What a message shows in place of a pasted code.
MASKED = "[sign-in code]"
# The shortest half of a `code#state` pair masked by itself. A shorter one is no secret, and
# masking it would garble ordinary words.
HALF_MIN = 8
# What stands for the part a page leaves out of a key it no longer shows whole.
KEY_GAPS = ("...", "…", "*")


class ProviderError(RuntimeError):
    """A provider's CLI could not be run, or did not answer in a shape Pullman knows."""


class AlreadyAdded(ProviderError):
    """The sign-in named an account that is in the list already."""


def check_key(key: str) -> None:
    """Raises `ProviderError` when `key` cannot be a whole API key."""
    if any(gap in key for gap in KEY_GAPS):
        raise ProviderError(
            "that key is shortened. The whole key is shown only once, when you make it"
        )
    if not re.fullmatch("[!-~]+", key):
        raise ProviderError("that is not an API key")


class BrowserSignIn:
    """A vendor's own sign-in that the operator finishes in the browser.

    `url` is the vendor's page once it is known. With `takes_code`, that page can end in a code to
    hand back through `paste`. With `takes_key` as well, it makes an API key to hand back instead.
    `key_taken` says that one was accepted, after which nothing takes it back.
    """

    def __init__(self) -> None:
        self.url = ""
        self.takes_code = False
        self.takes_key = False
        self.key_taken = False
        self._codes: queue.SimpleQueue[str] = queue.SimpleQueue()
        # Every code pasted, kept as long as the sign-in so that none reaches the page again.
        self._pasted: list[str] = []
        self._cancelled = threading.Event()
        self._deadline = time.monotonic() + SIGN_IN_SECONDS

    def show(self, url: str, takes_code: bool) -> None:
        """Shows the vendor's page at `url`, and whether it can end in a code.

        An address that holds a pasted code is the CLI repeating it, and is not shown.
        """
        if not any(code in url for code in self._pasted):
            self.url, self.takes_code = url, takes_code

    def paste(self, code: str) -> None:
        """Hands over what the operator pasted. Raises `ProviderError` when it cannot be a key."""
        if self.takes_key:
            check_key(code)
            # Before the sign-in picks it up, so the page offers no Cancel in between.
            self.takes_code = self.takes_key = False
            self.key_taken = True
        self._pasted.append(code)
        self._codes.put(code)

    def without_codes(self, text: str) -> str:
        """Returns `text` with every pasted code masked, whole or as either half of `code#state`."""
        halves = [
            half for code in self._pasted for half in code.split("#") if len(half) >= HALF_MIN
        ]
        # The longest first, so a whole code is never left half masked.
        for secret in sorted([*self._pasted, *halves], key=len, reverse=True):
            text = text.replace(secret, MASKED)
        return text

    def cancel(self) -> None:
        self._cancelled.set()

    def cancelled(self) -> bool:
        return self._cancelled.is_set()

    def next_line(self, lines: JsonLines) -> str | None:
        """Returns the CLI's next line, or None once it exited, and hands it any pasted code.

        Raises `ProviderError` once the sign-in is cancelled or out of time.
        """
        while True:
            self._raise_if_over()
            with contextlib.suppress(queue.Empty):
                lines.send(self._codes.get_nowait())
            with contextlib.suppress(TimeoutError):
                return lines.recv(time.monotonic() + SIGN_IN_POLL_SECONDS)

    def ask_key(self, url: str) -> str:
        """Returns the API key the operator pastes. The page at `url` makes one.

        Raises `ProviderError` as `next_line` does.
        """
        # Before `takes_code`, which lets a paste in, so no key is taken unchecked.
        self.takes_key = True
        self.show(url, takes_code=True)
        while True:
            self._raise_if_over()
            with contextlib.suppress(queue.Empty):
                return self._codes.get(timeout=SIGN_IN_POLL_SECONDS)

    def _raise_if_over(self) -> None:
        if self.cancelled():
            raise ProviderError("the sign-in was cancelled")
        if time.monotonic() > self._deadline:
            raise ProviderError("nobody finished the sign-in in time")


@dataclass(frozen=True)
class Login:
    """Who an account folder is signed in as. Everything else is empty when it is not."""

    signed_in: bool
    # Or what the vendor shows of the API key the folder is signed in with.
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
    """One agent vendor's accounts. `home` is an account's folder."""

    id: str
    label: str
    # The variable that points the CLI at an account's folder.
    home_env: str
    # Variables that sign the CLI in by themselves, or point it at another folder's login,
    # whatever the folder in `home_env` holds.
    login_env: tuple[str, ...] = ()
    # The plan of an account that pays by API usage and so has no limits. Empty when the vendor
    # offers none.
    api_plan: str = ""
    # Whether such an account signs in with an API key, which the operator pastes.
    takes_key: bool = False

    @abstractmethod
    def command(self) -> list[str]:
        """Returns the words that run the vendor's CLI."""

    @abstractmethod
    def login(self, home: Path) -> Login:
        """Returns who `home` is signed in as. Raises `ProviderError`."""

    @abstractmethod
    def usage(self, home: Path) -> Usage:
        """Returns the limits of the account in `home`. Raises `ProviderError`.

        Asking must not use any of them up.
        """

    @abstractmethod
    def sign_in_argv(self, email: str = "", api: bool = False) -> list[str]:
        """Returns the command that runs the vendor's own sign-in, filled in with `email`.

        With `api` it signs in to an account that pays by API usage. A vendor that `takes_key`
        gets one through `store_key` instead.
        """

    @abstractmethod
    def sign_in(self, home: Path, email: str, browser: BrowserSignIn, api: bool = False) -> None:
        """Runs the vendor's own sign-in until the operator finished it in the browser.

        Opens the vendor's page, or with `api` asks for an API key when the vendor `takes_key`.
        Raises `ProviderError` when it did not finish.
        """

    def store_key(self, home: Path, key: str) -> None:  # noqa: ARG002 - only for a vendor that `takes_key`
        """Signs `home` in with an API key. Raises `ProviderError`, without the key in it.

        Raises `AlreadyAdded`, and stores nothing, when another account has that key.
        """
        raise ProviderError(f"{self.label} takes no API key")

    @abstractmethod
    def sign_out_argv(self) -> list[str]:
        """Returns the command that drops a folder's login."""

    @abstractmethod
    def prepare(self, home: Path) -> None:
        """Links `home` to the conversations and settings of the CLI's own folder.

        Runs before every launch, so it picks up what the own folder gained since. Only the
        login stays apart. Raises `OSError`.
        """

    def selection(self, home: Path) -> dict[str, str | None]:
        """Returns the variables that pick the account in `home`. None is one to unset."""
        return {**dict.fromkeys(self.login_env), self.home_env: str(home)}

    def launch_words(self, home: Path) -> list[str]:
        """Returns the words between `env` and the CLI that run it on the account in `home`."""
        return agents.account_words(self.id, home)

    def env(self, home: Path) -> dict[str, str]:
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
