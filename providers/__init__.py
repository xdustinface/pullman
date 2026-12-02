"""State providers, plus the few helpers they and the rest of the board share.

Every provider is independently optional. The board asks for the ones the config
names and renders an explicit "not configured" panel for the ones it does not,
so a project that has build lanes but no device pools shows a board missing a
pool panel rather than a pool panel claiming every device is free.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
from pathlib import Path


def pid_alive(pid: int | None) -> bool | None:
    """Whether `pid` names a live process, or None when there is no pid to ask about.

    A pid owned by another user answers `PermissionError`, which is still proof
    the process exists. Only `ProcessLookupError` means gone.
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


def read_lines(path: Path, count: int) -> list[str] | None:
    """Read up to `count` lines, padded with empties. None when unreadable.

    Files here are written by shell scripts under a lock but read without one, so
    a half-written file is normal rather than exceptional: it must parse into a
    short list, never raise.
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
    """Replace `path` with `value` as JSON, so a reader sees the old file or the new one.

    The temp name is unique because two threads can write one store at once, and
    a shared name lets one rename the other's half-written file into place.
    `pretty` indents for the stores a person is expected to read by hand.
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


def run(argv: list[str], *, cwd: Path | None = None, timeout: float = 30.0) -> str:
    """Run a command and return stdout, raising a readable error on failure."""
    try:
        proc = subprocess.run(  # noqa: S603 - an argv list, never a shell
            argv,
            cwd=str(cwd) if cwd else None,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
        )
    except FileNotFoundError as exc:
        raise RuntimeError(f"{argv[0]} is not on PATH") from exc
    except subprocess.TimeoutExpired as exc:
        raise RuntimeError(f"{' '.join(argv[:3])} timed out after {timeout:g}s") from exc
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip().splitlines()
        first = detail[0] if detail else f"exit {proc.returncode}"
        raise RuntimeError(f"{' '.join(argv[:3])}: {first}")
    return proc.stdout
