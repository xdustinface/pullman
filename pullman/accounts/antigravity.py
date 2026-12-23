"""One explicit link to the Google login shared by Antigravity's local apps.

Only agy talks to Google's keyring. Pin the reported email when adding the link. If
another app changes accounts, refuse to use that login until the operator links it.
"""

from __future__ import annotations

import json
import re
import subprocess
import time
import webbrowser
from datetime import datetime
from pathlib import Path

from .. import agents
from ..agent_driver import JsonLines, Pipe, is_number
from .base import BrowserSignIn, Limit, Login, Provider, ProviderError, Usage, neutral_dir, running

WINDOWS = {"gemini-5h": ("five_hour", "5 hours"), "gemini-weekly": ("seven_day", "Weekly")}
SIGNED_IN = re.compile(r"Signed in as ([^\s@]+@[^\s@]+) \(([^()]+)\)\.?")
TIMEOUT = 15


class AntigravityAccounts(Provider):
    id = agents.ANTIGRAVITY
    label = "Google Antigravity"
    # Only marks the process so the board can refuse removal while a session runs.
    home_env = "PULLMAN_ANTIGRAVITY_ACCOUNT"
    login_env = (
        "GEMINI_API_KEY",
        "GOOGLE_API_KEY",
        "GOOGLE_GEMINI_BASE_URL",
        "AGY_ADC_AUTH",
        "GOOGLE_APPLICATION_CREDENTIALS",
        "GOOGLE_GENAI_USE_VERTEXAI",
    )

    def command(self) -> list[str]:
        return [agents.command(self.id)]

    def prepare(self, home: Path) -> None:
        """No shared files to link. The CLI keeps its own profile."""

    def sign_out_argv(self) -> list[str]:
        # Never run agy logout, even on cancellation or a duplicate add.
        return []

    def sign_in_argv(self, _email: str = "", _api: bool = False) -> list[str]:
        return [*self.command(), "login"]

    def sign_in(self, home: Path, email: str, browser: BrowserSignIn, _api: bool = False) -> None:
        if self.login(home).signed_in:
            return
        try:
            argv = [*self.sign_in_argv(email), "--no-browser"]
            with running(argv, self.env(home), stderr=subprocess.STDOUT) as proc:
                lines = JsonLines(Pipe(proc))
                while (line := browser.next_line(lines)) is not None:
                    url = line.strip()
                    if not browser.url and url.startswith("https://accounts.google.com/"):
                        browser.show(url, takes_code=True)
                        if browser.url:
                            webbrowser.open(browser.url)
                if proc.wait(timeout=TIMEOUT) != 0 or browser.cancelled():
                    raise ProviderError("Google sign-in did not finish")
        except (OSError, subprocess.SubprocessError, UnicodeError) as exc:
            raise ProviderError("Google sign-in did not finish") from exc

    def _run(self, home: Path, *args: str) -> subprocess.CompletedProcess:
        try:
            return subprocess.run(  # noqa: S603 - known agy subcommands
                [*self.command(), *args],
                env=self.env(home),
                cwd=neutral_dir(),
                stdin=subprocess.DEVNULL,
                capture_output=True,
                text=True,
                errors="replace",
                timeout=TIMEOUT,
                check=False,
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise ProviderError(
                "Could not run agy. Check your Antigravity CLI installation."
            ) from exc

    def login(self, home: Path) -> Login:
        status = self._run(home, "login", "--status")
        if status.returncode == 1:
            return Login(False)
        if status.returncode != 0:
            raise ProviderError(
                f"agy login --status failed with exit status {status.returncode}. "
                "Check your Antigravity CLI installation."
            )
        for line in (status.stdout + "\n" + status.stderr).splitlines():
            if match := SIGNED_IN.fullmatch(line.strip()):
                email, method = match.groups()
                if method.lower() in ("google oauth", "oauth-personal", "consumer", "google"):
                    return Login(True, email, email.lower(), "Google OAuth")
        raise ProviderError("Choose your personal Google subscription in agy login.")

    def usage(self, home: Path) -> Usage:
        result = self._run(home, "usage", "--json")
        try:
            if result.returncode:
                raise ValueError
            data = json.loads(result.stdout)
        except ValueError as exc:
            raise ProviderError("Could not read agy usage --json") from exc
        return usage_of(data, time.time())


def usage_of(data: dict, now: float) -> Usage:
    """Returns the Gemini limits in an `agy usage --json` answer. Raises `ProviderError`."""
    limits = []
    try:
        if data["status"] != "SUCCESS":
            raise ValueError
        for group in data["command"]["data"]["groups"]:
            buckets = group.get("buckets") if isinstance(group, dict) else None
            for bucket in buckets if isinstance(buckets, list) else ():
                if not isinstance(bucket, dict) or not isinstance(bucket.get("id"), str):
                    continue
                window = WINDOWS.get(bucket["id"])
                left = bucket.get("remaining_fraction")
                if not window or not is_number(left) or not 0 <= left <= 1:
                    continue
                try:
                    reset = datetime.fromisoformat(bucket.get("reset_time")).timestamp()
                except (TypeError, ValueError, OSError, OverflowError):
                    reset = 0
                limits.append(Limit(*window, 100 * (1 - left), reset if reset > 0 else None))
    except (ValueError, TypeError, KeyError) as exc:
        raise ProviderError("Could not read agy usage --json") from exc
    if not limits:
        raise ProviderError("Antigravity did not report Gemini limits")
    return Usage(tuple(limits), now)
