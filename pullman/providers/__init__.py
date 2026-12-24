"""State providers, plus the few helpers they and the rest of the board share.

Each provider is optional. One the config does not name is reported absent and
drawn as nothing, never as an empty section.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import threading
from collections.abc import Mapping
from contextlib import contextmanager
from pathlib import Path

# Where `plugin/bin/pullman` keeps each variable it filters as its caller had it: `=<value>`, or
# empty when the caller had none.
CALLER_ENV = {"PATH": "PULLMAN_CALLER_PATH", "PYTHONPATH": "PULLMAN_CALLER_PYTHONPATH"}


def caller_env(env: Mapping[str, str]) -> dict[str, str]:
    """Returns `env` for a command the caller named, with each `CALLER_ENV` variable as they had it.

    Look up Pullman's own programs before using it, since its `PATH` can hold relative entries.
    """
    env = dict(env)
    for name, copy in CALLER_ENV.items():
        value = env.pop(copy, None)
        if value is None:
            continue
        env.pop(name, None)
        if value:
            env[name] = value[1:]
    return env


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


def write_text(path: Path, text: str) -> None:
    """Atomically replaces `path` with `text`.

    The temp name is unique because two threads can write one file at once.
    """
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


def write_json(path: Path, value: object, *, pretty: bool = False) -> None:
    """Atomically replaces `path` with `value` as JSON, indented when `pretty`."""
    write_text(path, json.dumps(value, indent=2) + "\n" if pretty else json.dumps(value))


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


class ReadBusy(RuntimeError):
    """Every slot for this kind of read is taken."""


@contextmanager
def read_slot(slots: threading.Semaphore, busy: str):
    """Holds one of `slots`, or raises ReadBusy with the message `busy` at once."""
    if not slots.acquire(blocking=False):
        raise ReadBusy(busy)
    try:
        yield
    finally:
        slots.release()


def run(
    argv: list[str],
    *,
    cwd: Path | None = None,
    timeout: float = 30.0,
    check: bool = True,
    stdin: str | None = None,
    env: dict[str, str] | None = None,
    exact: bool = False,
    limit: int | None = None,
) -> str:
    """Run a command and return stdout, raising a readable error on failure.

    `check` false returns stdout whatever the exit status, for a command that says
    more there than in its status. `stdin` is written to the command's input, and
    `env` is added to the environment. `exact` keeps the line endings of stdout and
    replaces bytes that are not UTF-8, for output that quotes file contents. `limit`
    fails a command that prints more bytes than that. It needs `exact` and takes no
    `cwd`, `stdin` or `env`.
    """
    proc = _execute(
        argv,
        timeout,
        limit,
        cwd=str(cwd) if cwd else None,
        input=stdin.encode() if exact and stdin is not None else stdin,
        env={**os.environ, **env} if env else None,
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
    argv: list[str], timeout: float, limit: int | None = None, **options
) -> subprocess.CompletedProcess:
    try:
        if limit is not None:
            status, out, err = read_capped(argv, limit, timeout)
            if len(out) > limit:
                raise RuntimeError(f"{' '.join(argv[:3])} answered more than {limit} bytes")
            return subprocess.CompletedProcess(argv, status, out, err)
        return subprocess.run(  # noqa: S603 - an argv list, never a shell
            argv, capture_output=True, timeout=timeout, check=False, **options
        )
    except FileNotFoundError as exc:
        raise RuntimeError(f"{argv[0]} is not on PATH") from exc
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"{' '.join(argv[:3])} timed out after {timeout:g}s") from exc


def read_capped(argv: list[str], limit: int, timeout: float) -> tuple[int, bytes, bytes]:
    """Returns a command's exit status, stdout and stderr, holding at most `limit` + 1 bytes.

    A longer stdout means the command was stopped at the limit. Raises
    subprocess.TimeoutExpired when `timeout` stopped it, and OSError when it cannot start.
    """
    expired = threading.Event()
    with (
        tempfile.TemporaryFile() as err,
        subprocess.Popen(  # noqa: S603 - an argv list, never a shell
            argv, stdout=subprocess.PIPE, stderr=err
        ) as proc,
    ):

        def stop() -> None:
            expired.set()
            proc.kill()

        timer = threading.Timer(timeout, stop)
        timer.start()
        try:
            out = proc.stdout.read(limit + 1)
            if len(out) > limit:
                proc.kill()
            status = proc.wait()
        finally:
            timer.cancel()
        if expired.is_set() and len(out) <= limit:
            raise subprocess.TimeoutExpired(argv, timeout)
        err.seek(0)
        return status, out, err.read(limit)


def _failure(argv: list[str], status: int, out: str, err: str) -> CommandFailed:
    detail = (err or out or "").strip().splitlines()
    first = detail[0] if detail else f"exit {status}"
    return CommandFailed(f"{' '.join(argv[:3])}: {first}", out or "")
