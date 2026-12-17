"""Who the GitHub CLI is logged in as, and its own login, run for a page.

`gh` keeps the login. Pullman only shows the one-time code GitHub asks for.
"""

from __future__ import annotations

import contextlib
import os
import re
import shutil
import signal
import subprocess
import threading

from .providers import CommandFailed, run

MISSING = "missing"
OUT = "out"
WAITING = "waiting"
OK = "ok"
ERROR = "error"

# GitHub drops a code after 15 minutes, and `gh` then gives up by itself.
LOGIN_SECONDS = 1000.0
TOKEN_VARIABLES = ("GH_TOKEN", "GITHUB_TOKEN")
_CODE_RE = re.compile(r"\b([0-9A-Z]{4}-[0-9A-Z]{4})\b")
_URL_RE = re.compile(r"https://github\.com/login/device\S*")


def check() -> dict:
    """Returns `state`, with the `login` when there is one and the `error` when asking failed."""
    if shutil.which("gh") is None:
        return {"state": MISSING}
    try:
        login = run(["gh", "api", "user", "--jq", ".login"]).strip()
    except CommandFailed as exc:
        said = str(exc)
        if "gh auth login" in said or "HTTP 401" in said or "Bad credentials" in said:
            return {"state": OUT}
        return {"state": ERROR, "error": said}
    except RuntimeError as exc:
        return {"state": ERROR, "error": str(exc)}
    return {"state": OK, "login": login} if login else {"state": OUT}


class Login:
    """One `gh auth login`, which the user finishes on GitHub's page."""

    def __init__(self) -> None:
        self.code = ""
        self.url = ""
        self.error = ""
        self._cancelled = False
        self._proc: subprocess.Popen | None = None

    def run(self) -> bool:
        """Runs the login until it ended. Returns whether somebody logged in."""
        # `gh` refuses to log in over a token from the environment.
        held = next((name for name in TOKEN_VARIABLES if os.environ.get(name)), None)
        if held:
            self.error = (
                f"{held} is set to a token GitHub does not take. Unset it and start Pullman again."
            )
            return False
        said: list[str] = []
        try:
            self._proc = subprocess.Popen(  # noqa: S603 - fixed argv
                ["gh", "auth", "login", "--hostname", "github.com"]
                + ["--git-protocol", "https", "--web"],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.PIPE,
                text=True,
                start_new_session=True,
            )
        except OSError as exc:
            self.error = f"gh could not be started: {exc}"
            return False
        stop = threading.Timer(LOGIN_SECONDS, self._stop)
        stop.daemon = True
        stop.start()
        try:
            for line in self._proc.stderr:
                said.append(line.strip())
                self._read(line)
            code = self._proc.wait()
        finally:
            stop.cancel()
            self._stop()
        if code == 0 or self._cancelled:
            return code == 0
        self.error = next((line for line in reversed(said) if line), f"gh exited with {code}")
        return False

    def _read(self, line: str) -> None:
        code = _CODE_RE.search(line)
        if code and not self.code:
            self.code = code.group(1)
        url = _URL_RE.search(line)
        if url and not self.url:
            self.url = url.group(0)

    def cancel(self) -> None:
        self._cancelled = True
        self._stop()

    def _stop(self) -> None:
        proc = self._proc
        if proc is not None and proc.poll() is None:
            with contextlib.suppress(OSError):
                os.killpg(proc.pid, signal.SIGTERM)
