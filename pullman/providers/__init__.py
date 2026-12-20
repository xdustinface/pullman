"""State providers, plus the few helpers they and the rest of the board share.

Each provider is optional. One the config does not name is reported absent and
drawn as nothing, never as an empty section.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
from pathlib import Path

from .. import github_app


def pid_alive(pid: int | None) -> bool | None:
    """Whether `pid` names a live process, or None when there is no pid.

    `PermissionError` means another user's process, which is still alive.
    """
    if pid is None:
        return None
    if pid <= 0:
        return False
    try:
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except PermissionError:
        return True
    except OSError:
        return True
    return True


def file_stamp(path: Path) -> str:
    """Returns the size and modification time of `path` as one string, or "" when it is missing.

    Cheap enough to take on every poll, where a content hash is not.
    """
    try:
        st = path.stat()
    except OSError:
        return ""
    return f"{st.st_mtime_ns}-{st.st_size}"


def read_lines(path: Path, count: int) -> list[str] | None:
    """Returns up to `count` stripped lines, padded with empties, or None when unreadable.

    Readers skip the writers' lock, so a half-written file must parse, never raise.
    """
    try:
        text = path.read_text("utf-8", errors="replace")
    except (OSError, ValueError):
        return None
    lines = text.split("\n")
    lines = [line.strip() for line in lines[:count]]
    lines += [""] * (count - len(lines))
    return lines


def write_json(path: Path, value: object, *, pretty: bool = False) -> None:
    """Atomically replaces `path` with `value` as JSON, indented when `pretty`.

    The temp name is unique because two threads can write one store at once.
    """
    text = json.dumps(value, indent=2) + "\n" if pretty else json.dumps(value)
    fd, tmp = tempfile.mkstemp(dir=path.parent, prefix=f".{path.name}.", suffix=".tmp")
    try:
        with os.fdopen(fd, "w", encoding="utf-8") as out:
            out.write(text)
            out.flush()
            os.fsync(out.fileno())
        os.replace(tmp, path)
    except BaseException:
        Path(tmp).unlink(missing_ok=True)
        raise


class UnreadableState(Exception):
    """A state file that exists but cannot be read or parsed."""


def read_state(path: Path, shape: type) -> object:
    """Returns the JSON in `path`, or an empty `shape` when the file does not exist.

    Raises `UnreadableState` when the file exists but cannot be read or does not hold a
    `shape`. Read as empty, it would reap what its entries keep alive, and the next save
    would overwrite them.
    """
    try:
        value = json.loads(path.read_text("utf-8"))
    except FileNotFoundError:
        return shape()
    except OSError as exc:
        why = exc.strerror or type(exc).__name__
    except ValueError:
        why = "it is not valid JSON"
    else:
        if isinstance(value, shape):
            return value
        why = f"it does not hold a JSON {'list' if shape is list else 'object'}"
    raise UnreadableState(
        f"the board cannot read {path} ({why}). Fix the file or move it aside. "
        "Until then the board will not overwrite it."
    )


def as_int(value: str) -> int | None:
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def as_float(value: str) -> float | None:
    try:
        return float(value)
    except (TypeError, ValueError):
        return None


class CommandFailed(RuntimeError):
    """A command that exited non-zero. `stdout` keeps what it printed there."""

    def __init__(self, message: str, stdout: str = "") -> None:
        super().__init__(message)
        self.stdout = stdout


def run(
    argv: list[str],
    *,
    cwd: Path | None = None,
    timeout: float = 30.0,
    check: bool = True,
    stdin: str | None = None,
    env: dict[str, str] | None = None,
    exact: bool = False,
    github_auth: bool = False,
) -> str:
    """Run a command and return stdout, raising a readable error on failure.

    `check` false returns stdout whatever the exit status, for a command that says
    more there than in its status. `stdin` is written to the command's input, and
    `env` is added to the environment. `exact` keeps the line endings of stdout and
    replaces bytes that are not UTF-8, for output that quotes file contents.
    Only built-in commands which invoke gh indirectly should set github_auth.
    """
    proc = _execute(
        argv,
        timeout,
        cwd=str(cwd) if cwd else None,
        input=stdin.encode() if exact and stdin is not None else stdin,
        env={**os.environ, **env} if env else None,
        github_auth=github_auth,
        text=not exact,
    )
    out, err = proc.stdout, proc.stderr
    if exact:
        out, err = out.decode("utf-8", "replace"), err.decode("utf-8", "replace")
    if check and proc.returncode != 0:
        raise _failure(argv, proc.returncode, out, err)
    return out


def run_bytes(argv: list[str], *, timeout: float = 30.0) -> bytes:
    """Run a command and return its stdout undecoded, raising as `run` does."""
    proc = _execute(argv, timeout)
    if proc.returncode != 0:
        out, err = (s.decode("utf-8", "replace") for s in (proc.stdout, proc.stderr))
        raise _failure(argv, proc.returncode, out, err)
    return proc.stdout


def _execute(
    argv: list[str], timeout: float, *, github_auth: bool = False, **options
) -> subprocess.CompletedProcess:
    if argv[0] == "gh" or github_auth:
        options["env"] = github_app.environment(options.get("env"))
    try:
        return subprocess.run(  # noqa: S603 - an argv list, never a shell
            argv, capture_output=True, timeout=timeout, check=False, **options
        )
    except FileNotFoundError as exc:
        raise RuntimeError(f"{argv[0]} is not on PATH") from exc
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"{' '.join(argv[:3])} timed out after {timeout:g}s") from exc


def _failure(argv: list[str], status: int, out: str, err: str) -> CommandFailed:
    detail = (err or out or "").strip().splitlines()
    first = detail[0] if detail else f"exit {status}"
    return CommandFailed(f"{' '.join(argv[:3])}: {first}", out or "")
