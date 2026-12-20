"""GitHub.com App sign-in for this user's boards. Never changes the shared gh login."""

from __future__ import annotations

import fcntl
import json
import os
import re
import subprocess
import sys
import threading
import time
from contextlib import contextmanager
from http.client import HTTPException
from pathlib import Path
from typing import NamedTuple
from urllib.parse import urlencode
from urllib.request import HTTPRedirectHandler, Request, build_opener

# Public slug and client ID only. Never take these from a checkout.
DEFAULT_APP = ""
SERVICE = "pullman.github"
RECONNECT = "Run pullman setup to reconnect the GitHub App."
STORE_ERROR = "Unlock your login keychain or Secret Service (secret-tool) and try again."


class Registration(NamedTuple):
    slug: str
    client: str


def folder() -> Path:
    return Path.home() / ".local/share/pullman/github"


def _selected() -> str | None:
    try:
        return (folder() / "active").read_text("ascii").strip()
    except FileNotFoundError:
        return None
    except (OSError, UnicodeError) as exc:
        raise RuntimeError(RECONNECT) from exc


def active() -> bool:
    return _selected() is not None


def registration() -> Registration | None:
    selected = _selected()
    value = os.environ.get("PULLMAN_GITHUB_APP", DEFAULT_APP) if selected is None else selected
    if not value and selected is None:
        return None
    match = re.fullmatch(r"([a-z0-9][a-z0-9-]{0,99}):([A-Za-z0-9][A-Za-z0-9._-]{0,99})", value)
    if not match:
        raise RuntimeError("Expected a GitHub App slug and public client ID separated by ':'.")
    return Registration(*match.groups())


@contextmanager
def _locked():
    # The same single-use refresh token may be due on several boards at once.
    try:
        folder().mkdir(mode=0o700, parents=True, exist_ok=True)
        with (folder() / "lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            yield
    except OSError as exc:
        raise RuntimeError("Could not access Pullman’s GitHub login folder.") from exc


def _vault(client: str, value: str | None = None) -> str:
    """Store a JSON record. Inputs containing secrets go over stdin, never argv."""

    def invoke(argv: list[str], data: str | None = None) -> str:
        try:
            result = subprocess.run(  # noqa: S603 - fixed credential tool and validated client
                argv, input=data, capture_output=True, text=True, timeout=30, check=False
            )
        except (OSError, subprocess.SubprocessError) as exc:
            raise RuntimeError(STORE_ERROR) from exc
        if result.returncode:
            raise RuntimeError(STORE_ERROR)
        return result.stdout.strip()

    if sys.platform == "darwin":
        security = "/usr/bin/security"
        attrs = ["-s", SERVICE, "-a", client]
        if value is not None:
            command = "add-generic-password -U " + " ".join(attrs)
            invoke([security, "-i"], f"{command} -X {value.encode().hex()}\n")
        saved = invoke([security, "find-generic-password", *attrs, "-w"])
    else:
        attrs = ["service", SERVICE, "client", client]
        if value is not None:
            invoke(["secret-tool", "store", "--label=Pullman GitHub", *attrs], value)
        saved = invoke(["secret-tool", "lookup", *attrs])
    if not saved or (value is not None and saved != value):
        raise RuntimeError(STORE_ERROR)
    return saved


class _NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, *_args, **_kwargs):
        return None


def _post(endpoint: str, fields: dict) -> dict:
    request = Request(
        "https://github.com/login/" + endpoint,
        data=urlencode(fields).encode(),
        headers={"Accept": "application/json", "User-Agent": "Pullman"},
    )
    try:
        with build_opener(_NoRedirect()).open(request, timeout=20) as response:
            result = json.load(response)
        if isinstance(result, dict):
            return result
    except (OSError, ValueError, HTTPException):
        pass
    raise RuntimeError("Could not reach GitHub for sign-in. Try again.")


def _save(app: Registration, response: dict) -> str:
    access = response.get("access_token")
    refresh = response.get("refresh_token")
    ttl = response.get("expires_in")
    if not (
        isinstance(access, str)
        and access
        and isinstance(refresh, str)
        and refresh
        and isinstance(ttl, int)
        and ttl > 60
    ):
        raise RuntimeError("Expected expiring GitHub App user tokens. " + RECONNECT)
    record = {"access": access, "refresh": refresh, "expires": time.time() + ttl}
    _vault(app.client, json.dumps(record))
    return access


def _token(app: Registration) -> str:
    with _locked():
        try:
            record = json.loads(_vault(app.client))
            if record["expires"] > time.time() + 60:
                if isinstance(record["access"], str) and record["access"]:
                    return record["access"]
                raise RuntimeError(RECONNECT)
            result = _post(
                "oauth/access_token",
                {
                    "grant_type": "refresh_token",
                    "client_id": app.client,
                    "refresh_token": record["refresh"],
                },
            )
        except (ValueError, KeyError, TypeError) as exc:
            raise RuntimeError(RECONNECT) from exc
        if "error" in result:
            raise RuntimeError(RECONNECT)
        return _save(app, result)


def environment(base: dict | None = None) -> dict | None:
    """Give only a board-owned GitHub command the app token, or keep CLI mode."""
    if not active():
        return base
    app = registration()
    if app is None:
        raise RuntimeError(RECONNECT)
    env = dict(os.environ if base is None else base)
    for name in ("GITHUB_TOKEN", "GH_ENTERPRISE_TOKEN", "GITHUB_ENTERPRISE_TOKEN", "GH_DEBUG"):
        env.pop(name, None)
    env.update(GH_HOST="github.com", GH_TOKEN=_token(app), GH_CONFIG_DIR=str(folder() / "gh"))
    return env


class Login:
    """Exchange a device code directly with GitHub. Only the user code reaches the page."""

    def __init__(self, app: Registration):
        self.app = app
        self.code = self.url = self.error = ""
        self.cancelled = threading.Event()

    def cancel(self) -> None:
        self.cancelled.set()

    def run(self) -> bool:
        try:
            return self._authorize()
        except RuntimeError as exc:
            self.error = str(exc)
        except (ValueError, KeyError, TypeError, OverflowError):
            self.error = "GitHub did not return a usable device code. Check the app registration."
        return False

    def _authorize(self) -> bool:
        data = _post("device/code", {"client_id": self.app.client})
        if not re.fullmatch(r"[A-Z0-9]{4}-[A-Z0-9]{4}", data["user_code"]):
            raise ValueError
        self.code = data["user_code"]
        self.url = "https://github.com/login/device"
        interval = max(1, int(data.get("interval", 5)))
        deadline = time.monotonic() + min(1000, int(data["expires_in"]))
        while time.monotonic() + interval < deadline:
            if self.cancelled.wait(interval):
                return False
            response = _post(
                "oauth/access_token",
                {
                    "client_id": self.app.client,
                    "device_code": data["device_code"],
                    "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
                },
            )
            error = response.get("error")
            if error == "authorization_pending":
                continue
            if error == "slow_down":
                interval = max(interval + 5, int(response.get("interval", 0)))
                continue
            if error:
                raise RuntimeError("GitHub sign-in was declined or the code expired. Try again.")
            with _locked():
                if self.cancelled.is_set():
                    return False
                _save(self.app, response)
                temporary = folder() / "selecting"
                temporary.write_text(":".join(self.app), encoding="ascii")
                temporary.replace(folder() / "active")
            return True
        raise RuntimeError("The GitHub code expired. Try again.")
