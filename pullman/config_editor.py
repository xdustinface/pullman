"""Field-level edits to the current board configuration.

The browser supplies keys and typed values only. Paths come from the running
board. A preview covers a single file and expires when either layer changes.
"""

from __future__ import annotations

import difflib
import hashlib
import json
import os
import re
import stat
import tempfile
import tomllib
from dataclasses import dataclass
from pathlib import Path

from . import config, state


@dataclass(frozen=True)
class Field:
    default: object
    choices: tuple[str, ...] = ()
    private: bool = False


# Never include authentication, arbitrary environment tables or provider arguments.
FIELDS = {
    "github.repo": Field(""),
    "github.trunk": Field("main"),
    "github.trunk_patterns": Field([]),
    "github.required_checks": Field([]),
    "github.required_approvers": Field([]),
    "github.verdict": Field("checks", config.VERDICTS),
    "github.author": Field("", private=True),
    "github.check_noise_seconds": Field(5.0),
    "github.stale_days": Field(30),
    "github.behind_warn": Field(25),
    "github.limit": Field(100, private=True),
    "github.cache_seconds": Field(120, private=True),
    "github.probe_seconds": Field(5.0, private=True),
    "worktrees.dirty_check": Field("background", ("background", "off"), private=True),
    "worktrees.cache_seconds": Field(15.0, private=True),
    "gate.labels": Field([]),
    "gate.run": Field(""),
    "actions.preset": Field("", tuple(config.ACTION_PRESETS)),
    "work.prefix": Field(""),
    "converge.push": Field("each-fix", config.CONVERGE_PUSHES),
    "coordinator.every_minutes": Field(30.0, private=True),
    "coordinator.heartbeat_minutes": Field(120.0, private=True),
    "coordinator.health_every_minutes": Field(60.0, private=True),
    "coordinator.disk_alarm_gb": Field(50.0, private=True),
    "coordinator.swap_alarm_gb": Field(16.0, private=True),
    "coordinator.fresh_above_tokens": Field(100000, private=True),
    "coordinator.fresh_when_idle_tokens": Field(80000, private=True),
    "trunk_red.lead": Field(False, private=True),
    "accounts.enabled": Field(True, private=True),
    "appruns.runner": Field(""),
    "appruns.ttl": Field(3.0, private=True),
    "review.ttl": Field(300.0, private=True),
    "processes.alert_unslotted": Field(3, private=True),
    "processes.alarm_rss_gb": Field(8.0, private=True),
    "processes.wedge_cpu_percent": Field(1.0, private=True),
}


def _check(key: str, field: Field, value: object) -> None:
    if value is None:
        return
    valid = type(value) is type(field.default)
    if isinstance(field.default, float):
        valid = type(value) in (int, float)
    if not valid or (field.choices and value not in field.choices):
        raise ValueError(f"Invalid value for {key}")
    if isinstance(value, (int, float)) and not isinstance(value, bool):
        minimum = 0 if key in ("github.probe_seconds", "github.check_noise_seconds") else 0.001
        if not minimum <= value <= 1_000_000_000:
            raise ValueError(f"Number out of range for {key}")
    if isinstance(value, list) and not all(isinstance(s, str) and s.strip() for s in value):
        raise ValueError(f"Enter a list of names for {key}")
    if isinstance(value, str):
        if not value.strip() and key not in ("work.prefix", "gate.run"):
            raise ValueError(f"Enter a value for {key}")
        if key == "github.repo" and not re.fullmatch(r"[\w.-]+/[\w.-]+", value):
            raise ValueError("Use owner/repository for github.repo")
        if "\n" in value or "\r" in value:
            raise ValueError(f"Use one line for {key}")


def _get(table: dict, key: str) -> object:
    value = table
    for step in key.split("."):
        value = value.get(step) if isinstance(value, dict) else None
    return value


def _statements(lines: list[str]):
    """Identify complete statements so tables inside strings are never mistaken for headers."""
    start = 0
    for end in range(1, len(lines) + 1):
        text = "".join(lines[start:end])
        try:
            parsed = tomllib.loads(text)
        except tomllib.TOMLDecodeError:
            if len(text) > 65536:
                raise ValueError("This TOML statement is too large to edit here") from None
            continue
        yield start, end, parsed
        start = end
    if start != len(lines):
        raise ValueError("Cannot locate every TOML statement safely")


def _replace(raw: str, key: str, setting: object) -> str:
    # Patch a simple assignment only. For unfamiliar syntax keep the user's bytes intact.
    lines = raw.splitlines(keepends=True)
    newline = "\r\n" if "\r\n" in raw else "\n"
    section, _, name = key.rpartition(".")
    literal = json.dumps(setting, ensure_ascii=False).replace("\x7f", "\\u007f")
    current = ""
    insert = None
    for start, end, parsed in _statements(lines):
        line = lines[start]
        if line.lstrip().startswith("["):
            header = re.match(r"\s*\[([\w.-]+)\]", line)
            current = header[1] if header else None
            if current == section:
                insert = end
            continue
        if current is None or not parsed:
            continue
        relative = key.removeprefix(current + ".") if current else key
        if current and not key.startswith(current + "."):
            continue
        match = re.match(rf"(\s*{re.escape(relative)}\s*=\s*)", line)
        if match is None:
            continue
        if end != start + 1:
            statement = "".join(lines[start:end])
            if "#" in statement:
                raise ValueError(f"Edit the multi-line {key} in the file to preserve its comments")
            lines[start:end] = [(match[1] + literal if setting is not None else "") + newline]
            return "".join(lines)
        # Only a # after a complete assignment begins a comment.
        comment = len(line.rstrip())
        for marker in re.finditer("#", line):
            try:
                tomllib.loads(line[: marker.start()])
            except tomllib.TOMLDecodeError:
                continue
            comment = len(line[: marker.start()].rstrip())
            break
        lines[start] = (match[1] + literal if setting is not None else "") + line[comment:]
        return "".join(lines)
    if setting is None:
        raise ValueError(f"Cannot remove {key} in this form. Edit it in the file.")
    entry = f"{name} = {literal}{newline}"
    if insert is not None:
        if not lines[insert - 1].endswith("\n"):
            entry = newline + entry
        lines.insert(insert, entry)
        return "".join(lines)
    return raw + (newline if raw else "") + f"[{section}]{newline}{entry}"


def patch(raw: bytes, changes: dict) -> bytes:
    """Require the parsed result to differ by exactly the requested keys."""
    text = raw.decode()
    expected = tomllib.loads(text)
    for key, value in changes.items():
        text = _replace(text, key, value)
        table = expected
        *steps, name = key.split(".")
        for step in steps:
            table = table.setdefault(step, {})
        if value is None:
            table.pop(name, None)
        else:
            table[name] = value
    if tomllib.loads(text) != expected:
        raise ValueError("Cannot preserve the rest of this file. Edit the setting in TOML.")
    return text.encode()


def _paths(cfg: config.BoardConfig) -> dict[str, Path]:
    if not cfg.source:
        raise ValueError("This board has no configuration file")
    directory = config.machine_path().parent
    source = cfg.source.absolute()
    if source.parent.resolve() == directory.resolve() and len(cfg.sources) < 2:
        return {"personal": source}
    personal = cfg.sources[1] if len(cfg.sources) > 1 else directory / f"{cfg.name}.toml"
    return {"project": source, "personal": personal}


def _read(paths: dict[str, Path]) -> dict[str, bytes]:
    if not paths.get("project", paths["personal"]).is_file():
        raise ValueError("The board configuration is missing. Restart the board.")
    if len({path.resolve() for path in paths.values()}) < len(paths):
        raise ValueError("The project and personal paths are the same file. Edit it directly.")
    result = {}
    for scope, path in paths.items():
        if path.exists() and not path.is_file():
            raise ValueError(f"Edit {path.name} directly because it is not a regular file")
        result[scope] = path.read_bytes() if path.exists() else b""
    return result


def _replace_file(path: Path, data: bytes, paths: dict, original: dict) -> None:
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, tmp = tempfile.mkstemp(prefix=".pullman-", dir=path.parent)
    try:
        with os.fdopen(fd, "wb") as out:
            out.write(data)
            if path.exists():
                os.fchmod(out.fileno(), stat.S_IMODE(path.stat().st_mode) & 0o777)
            out.flush()
            os.fsync(out.fileno())
        if _read(paths) != original:
            raise ValueError("Configuration changed. Reload it before saving.")
        os.replace(tmp, path)
    finally:
        Path(tmp).unlink(missing_ok=True)


def fields_for(cfg: config.BoardConfig) -> dict[str, Field]:
    fields = dict(FIELDS)
    if cfg.appruns:
        for lane in cfg.appruns.lanes:
            if re.fullmatch(r"[A-Za-z0-9_-]+", lane.id):
                prefix = f"appruns.lanes.{lane.id}."
                fields[prefix + "preferred"] = Field("", private=True)
                fields[prefix + "platform"] = Field(lane.id)
                fields[prefix + "pr_labels"] = Field([])
    optional = (
        "github",
        "worktrees",
        "gate",
        "coordinator",
        "trunk_red",
        "review",
        "appruns",
        "processes",
    )
    return {
        k: field
        for k, field in fields.items()
        if k.split(".")[0] not in optional or getattr(cfg, k.split(".")[0])
    }


def _validate(cfg: config.BoardConfig, paths: dict, files: dict) -> tuple[dict, dict]:
    base = config._decode(files.get("project", b""), paths.get("project"))
    user = config._decode(files["personal"], paths["personal"])
    source = paths.get("project", paths["personal"])
    if "project" in paths:
        if any(k in user for k in config.PROJECT_ONLY_KEYS):
            raise ValueError("Board identity can only be set in the project file")
        root = None
        combined = config._merge(base, user)
    else:
        root = cfg.repo_root
        combined = user
    parsed = config._build(combined, source, cfg.repo_root, root)
    if parsed.name != cfg.name or parsed.repo_root != cfg.repo_root:
        raise ValueError("Board identity changed. Restart the board first.")
    return base, user


def _view(paths: dict, fields: dict, files: dict, base: dict, user: dict) -> dict:
    def values(table):
        return {key: _get(table, key) for key in fields if _get(table, key) is not None}

    labels = _get(user, "gate.labels")
    if labels is None:
        labels = _get(base, "gate.labels")
    enabled = _get(user, "gate.enabled")
    if enabled is None:
        enabled = _get(base, "gate.enabled")
    if labels and enabled is not False and "github.verdict" in fields:
        fields = {**fields, "github.verdict": Field("artifacts", config.VERDICTS)}
    return {
        "paths": {k: str(v) for k, v in paths.items()},
        "revision": hashlib.sha256(repr(files).encode()).hexdigest(),
        "project": values(base),
        "personal": values(user),
        "fields": {
            k: {"default": f.default, "choices": f.choices, "private": f.private}
            for k, f in fields.items()
        },
    }


def edit(cfg: config.BoardConfig, payload: dict) -> dict:
    """Read, review or apply one reviewed patch. No client-provided paths."""
    paths = _paths(cfg)
    with state.locked(state.state_root() / state.HOST_DIR / "config-editor.lock"):
        files = _read(paths)
        original, user = _validate(cfg, paths, files)
        fields = fields_for(cfg)
        view = _view(paths, fields, files, original, user)
        action = payload.get("action")
        if action == "read":
            return view
        if payload.get("revision") != view["revision"]:
            raise ValueError("Configuration changed. Reload it before saving.")
        scope, changes = payload.get("scope"), payload.get("changes")
        if scope not in paths or not isinstance(changes, dict) or not changes:
            raise ValueError("Choose one configuration file and at least one change")
        # Saving replaces the path, which would turn a link into a plain file.
        if paths[scope].is_symlink():
            raise ValueError(f"Edit {paths[scope].name} directly because it is a symlink")
        for key, value in changes.items():
            field = fields.get(key)
            if not field or field.private and scope == "project":
                raise ValueError(f"{key} cannot be changed here")
            _check(key, field, value)
        data = patch(files[scope], changes)
        updated = {**files, scope: data}
        base, user = _validate(cfg, paths, updated)
        if scope == "project":
            try:
                config._build(original, paths[scope], cfg.repo_root, None)
            except config.ConfigError:
                pass  # The project file already needs the personal one to complete it.
            else:
                config._build(base, paths[scope], cfg.repo_root, None)
        confirmation = hashlib.sha256(view["revision"].encode() + scope.encode() + data).hexdigest()
        if action == "review":
            diff = difflib.unified_diff(
                files[scope].decode().splitlines(), data.decode().splitlines(), n=0, lineterm=""
            )
            return {"diff": list(diff)[2:], "confirmation": confirmation}
        if action != "save" or payload.get("confirmation") != confirmation:
            raise ValueError("Review the changes before saving")
        _replace_file(paths[scope], data, paths, files)
        return _view(paths, fields, updated, base, user)
