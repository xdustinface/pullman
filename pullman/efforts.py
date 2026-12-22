"""The effort levels each model takes, as its agent lists them.

Neither Claude nor Codex refuses a level it does not know: Claude ignores it and Codex passes it
on. So a pick is checked here before it reaches one. Codex lists its levels in its catalog on disk.
Claude only tells them when asked, so `actions/claude_levels.py` asks it and its answer is kept
here. Antigravity has no levels to pick.
"""

from __future__ import annotations

import json
import re
import time
from pathlib import Path

from . import agents, todos
from .providers import UnreadableState, read_state, write_json

# Matched in full because a level reaches `bash -lc`.
LEVEL_RE = re.compile(r"[a-z][a-z0-9_-]{0,31}")
# A line of a Codex config that names a model, in any table.
_CODEX_MODEL_RE = re.compile(rb"""^[ \t]*["']?model["']?[ \t]*=""", re.MULTILINE)
# Stands in a launch for a picked "agent's own level", which the board default must not replace.
# `LEVEL_RE` never matches it, so it cannot reach an agent as a level.
OWN = "<own>"
CLAUDE_FILE = "claude-efforts.json"
# A launcher such as `npx` can run an updated Claude while no file the board checks changes.
ASK_AGAIN_SECONDS = 86400.0
# The project's main checkout, whose config can name the model of a session that names none.
_ROOT: Path | None = None


def adopt(root: Path) -> None:
    """Leaves the default level open where the project in `root` picks the default model."""
    global _ROOT
    _ROOT = root


def levels(value: object) -> list[str]:
    """Returns the levels in an agent's list, in its order, without any the board cannot pass on."""
    found = value if isinstance(value, list) else []
    return [x for x in found if isinstance(x, str) and LEVEL_RE.fullmatch(x)]


def offered() -> dict[str, list[str]]:
    """Returns the levels of every model its agent lists, by the board's name for the model.

    The list is empty for a model without levels. The empty name is Claude's own default model,
    and `codex` is Codex's. Claude's models are missing until it has answered once on this board.
    """
    return {name: levels(value) for name, value in _answers().items()}


def listed(model: str | None) -> list[str] | None:
    """Returns the levels of `model`, or of Claude's default model for None.

    None when the agent has not listed the model, so nothing is known about its levels. An empty
    list when it listed the model without any.
    """
    found, name = _answers(), model or ""
    return levels(found[name]) if name in found else None


def defaults() -> dict[str, str]:
    """Returns the level each model runs at when nothing picks one, by the names of `offered`.

    A model is missing while its agent has not named one of the model's levels. An agent's default
    model is missing too where the project's config names another, whose level is not known. Every
    Claude model is missing where the project sets `CLAUDE_CODE_EFFORT_LEVEL`.
    """
    held = _claude().get("defaults")
    named = dict(held) if isinstance(held, dict) else {}
    if agents.CODEX in agents.installed():
        named |= agents.codex_default_efforts()
    pinned = _project_picks()
    return {
        name: named[name]
        for name, found in offered().items()
        if name not in pinned and named.get(name) in found
    }


def _project_picks() -> set[str]:
    """Returns the models, as `offered` names them, whose default level the project changes.

    That is an agent's default model where the config names another. It is every Claude model where
    Claude's settings set `CLAUDE_CODE_EFFORT_LEVEL`, which overrides even a level it is sent. A
    config the board refuses to read counts as changing every default level it could.
    """
    if _ROOT is None:
        return set()
    found = set()
    claude = {x for x in offered() if agents.of_model(x) == agents.CLAUDE}
    # A pull request can bring this file, and parsing a small one can exhaust the memory.
    codex = agents.config_bytes(_ROOT / ".codex" / "config.toml")
    if codex is None or _CODEX_MODEL_RE.search(codex):
        found.add(agents.CODEX)
    for path in (".claude/settings.json", ".claude/settings.local.json"):
        data = agents.config_bytes(_ROOT / path)
        if data is None:
            found |= claude
            continue
        try:
            held = json.loads(data)
        except (ValueError, RecursionError):
            continue
        if not isinstance(held, dict):
            continue
        # Claude also takes its model and level from variables, which its settings can set.
        env = held.get("env")
        env = env if isinstance(env, dict) else {}
        if held.get("model") or env.get("ANTHROPIC_MODEL"):
            found.add("")
        if env.get("CLAUDE_CODE_EFFORT_LEVEL"):
            found |= claude
    return found


def known(value: object) -> bool:
    """Returns whether any model its agent lists takes the level `value`."""
    return any(value in found for found in offered().values())


def clean(value: object, model: str | None) -> str | None:
    """Returns the level `value` when `model`, or Claude's default model for None, takes it."""
    text = str(value or "").strip().lower()
    return text if text in (listed(model) or ()) else None


def kept(value: object, model: str | None) -> str | None:
    """Returns the level `value`, unless `model` is listed without it.

    A model its agent does not list keeps any level the board can pass on.
    """
    if listed(model) is None:
        return value if isinstance(value, str) and LEVEL_RE.fullmatch(value) else None
    return clean(value, model)


def claude_source() -> list | None:
    """Returns which installed Claude the kept levels came from, as `remember_claude` was told.

    None when Claude's last answer is older than `ASK_AGAIN_SECONDS`, when there is none, or when
    it came without the default levels.
    """
    held = _claude()
    fresh = "defaults" in held and time.time() - held.get("asked", 0) < ASK_AGAIN_SECONDS
    return held.get("source") if fresh else None


def remember_claude(
    source: list, efforts: dict[str, list[str]], defaults: dict[str, str] | None = None
) -> None:
    """Keeps what the Claude `source` answered, and when, until a later answer replaces it.

    `efforts` holds the levels of each model and `defaults` the one it runs at by itself. Without
    `defaults` the answer is incomplete, and `claude_source` returns None for it. The default
    levels kept from the same `source` then stay.
    """
    held: dict[str, object] = {"source": source, "asked": time.time(), "efforts": efforts}
    if defaults is None:
        # Too old from the start, so the default levels are asked for again.
        held["asked"] = 0
        last = _claude()
        defaults = last.get("defaults") if last.get("source") == source else None
    if defaults is not None:
        held["defaults"] = defaults
    write_json(todos.state_dir() / CLAUDE_FILE, held)


def _answers() -> dict[str, object]:
    """Returns what each agent listed, by the board's name for the model."""
    found = {agents.NEON: [], **_claude().get("efforts", {})}
    if agents.CODEX in agents.installed():
        found |= agents.codex_efforts()
    return found


def _claude() -> dict:
    try:
        held = read_state(todos.state_dir() / CLAUDE_FILE, dict)
    except UnreadableState:
        return {}
    return held if isinstance(held.get("efforts"), dict) else {}
