"""Preferences set on the page: session model and effort, permission prompts, session view, lane
count, editor, mode, palette, shortcuts, what the Tasks tab shows and its categories.

Those in `SHARED` belong to the person or the machine. Once a host has run on the machine they
sit in one file that every board reads and writes, whether or not a host runs. The rest belong
to the repo and stay in its board's own file, as they all do where no host ever ran.

Stored server-side, not in `localStorage`, because the server builds each session's
launch command, the native shell and browser tabs must all see one value, and the
app window forgets its `localStorage` on every launch.
"""

from __future__ import annotations

import contextlib
import functools
import json
import re
import threading
import uuid
from collections.abc import Callable
from pathlib import Path

from . import accounts, agents, backends, efforts, lanes, platforms, state, todos
from .providers import UnreadableState, read_state, write_json

# Claude CLI model aliases. An allow-list because the chosen value is interpolated
# into a command that reaches `bash -lc`.
MODELS = ("fable", "opus", "sonnet", "haiku")

# An exact model id as a transcript records it, so a relaunch keeps the same model.
# Matched in full against a closed alphabet because the value reaches `bash -lc`.
_MODEL_ID = re.compile(r"claude-(?:fable|opus|sonnet|haiku)(?:-[0-9]+)+")


SETTINGS_FILE = "settings.json"
# The host's `settings.rs` names the same keys, file and lock.
SHARED = ("mode", "keys", "editor", "model", "effort", "session_view")
SHARED_LOCK = "settings.lock"
# Where each shared value came from, until it is next changed.
MOVED = "moved"


def _path() -> Path:
    return todos.state_dir() / SETTINGS_FILE


def _shared_path() -> Path:
    return state.state_root() / state.HOST_DIR / SETTINGS_FILE


def shared() -> tuple[str, ...]:
    """Returns the settings every repo shares, or none where no host has made their file."""
    return SHARED if _shared_path().exists() else ()


def clean_model(value: object) -> str | None:
    """Returns an allowed Claude alias or model id, or a Codex model value, else `None`."""
    text = str(value or "").strip().lower()
    if text in MODELS or _MODEL_ID.fullmatch(text):
        return text
    return agents.clean_codex_model(text)


def work_model(value: object) -> str | None:
    """Accept Neon for explicit task and Converge picks. The board default stays separate."""
    return agents.NEON if value == agents.NEON else clean_model(value)


def model_choices(labels: dict[str, str] | None = None) -> list[dict]:
    """Returns the models the pickers offer: Claude's always, and Codex's when it is installed.

    Each names its agent, which the pickers group by. Claude is never dropped, because the
    board's PATH can miss a `claude` the login shell finds.
    """
    labels = labels or {}
    choices = [
        {"id": m, "label": labels.get(m, m.capitalize()), "agent": agents.CLAUDE} for m in MODELS
    ]
    if agents.CODEX in agents.installed():
        codex = [(agents.CODEX, "Codex default"), *agents.codex_models()]
        choices += [{"id": m, "label": label, "agent": agents.CODEX} for m, label in codex]
    if agents.ANTIGRAVITY in agents.installed():
        try:
            linked = accounts.in_use(agents.ANTIGRAVITY)
        except UnreadableState:
            linked = None
        if linked:
            choices.append(
                {
                    "id": agents.NEON,
                    "label": "Gemini 4 Neon",
                    "agent": agents.ANTIGRAVITY,
                    "work_only": True,
                }
            )
    return choices


def model_label(model: str | None, labels: dict[str, str] | None = None) -> str:
    """Returns the name the pickers show for `model`, or the default's name for none."""
    if not model:
        return default_label()
    if agents.of_model(model) == agents.CLAUDE:
        return agents.claude_label(model, (labels or {}).get(model, ""))
    return next((c["label"] for c in model_choices() if c["id"] == model), model)


def default_label() -> str:
    """Names what a session runs on when nothing picks a model."""
    return "Codex default" if agents.of_model(None) == agents.CODEX else "Claude default"


def _read(locate: Callable[[], Path]) -> dict:
    """Returns the object in the file `locate` names, or `{}` when it cannot be read."""
    try:
        raw = json.loads(locate().read_text("utf-8"))
    except (OSError, ValueError, RuntimeError):
        return {}
    return raw if isinstance(raw, dict) else {}


def load() -> dict:
    """Returns every stored preference, the shared ones from the shared file once it exists.

    Never raises: a session's launch command is built from this. A file that cannot be read
    counts as empty.
    """
    values = _read(_path)
    if not shared():
        return values
    own = {key: value for key, value in values.items() if key not in SHARED}
    return own | {key: value for key, value in _read(_shared_path).items() if key in SHARED}


def moved() -> dict[str, dict]:
    """Returns where the host took each shared value from, for those not changed since.

    Each is `{"from": board, "others": {board: value}}`. A null `from` means the boards
    disagreed and the default was taken.
    """
    found = _read(_shared_path).get(MOVED)
    return found if isinstance(found, dict) else {}


# Held from read to write, so two changes at once keep each other's value.
_STORE_LOCK = threading.Lock()


def save(values: dict, path: Path | None = None) -> None:
    """Replaces the board's own file, or the one at `path`, with `values`."""
    write_json(path or _path(), values, pretty=True)


def store(key: str, value: object) -> None:
    """Writes one preference, or removes it for `None`, keeping every other one.

    Every setter goes through here with a value its `clean_*` check already passed. Raises
    `UnreadableState` when the shared file is damaged, since every repo's settings are in it.
    """
    with _STORE_LOCK, _shared_turn(key):
        if key in shared():
            path, values = _shared_path(), read_state(_shared_path(), dict)
            if isinstance(values.get(MOVED), dict):
                values[MOVED].pop(key, None)
        else:
            path, values = _path(), _read(_path)
        if value is None:
            values.pop(key, None)
        else:
            values[key] = value
        save(values, path)


def _shared_turn(key: str) -> contextlib.AbstractContextManager[None]:
    """Holds the shared file for a shared `key`, against other boards and a host creating it."""
    directory = _shared_path().parent
    if key not in SHARED or not directory.is_dir():
        return contextlib.nullcontext()
    return state.locked(directory / SHARED_LOCK)


def model() -> str | None:
    """The board's default model, or `None` to leave the flag off."""
    return clean_model(load().get("model"))


def set_model(value: object) -> str | None:
    chosen = clean_model(value)
    store("model", chosen)
    return chosen


def effort() -> str | None:
    """The board's default effort level, or `None` to leave it to the agent.

    A session whose model does not take the level starts without it.
    """
    value = load().get("effort")
    return value if isinstance(value, str) and efforts.LEVEL_RE.fullmatch(value) else None


def set_effort(value: str | None) -> None:
    """Stores a level that `efforts.known` accepts, or none."""
    store("effort", value)


# Whether sessions ask before acting. Overrides `[claude] permission_mode` once set.
PROMPTS = ("on", "off")


def prompts() -> str | None:
    """Returns the stored `on` or `off`, or None to use the config's mode."""
    value = load().get("prompts")
    return value if value in PROMPTS else None


def set_prompts(value: object) -> str:
    if value not in PROMPTS:
        raise ValueError(f"prompts must be one of {', '.join(PROMPTS)}")
    store("prompts", value)
    return value


# Whether the coordinator merges the merge queue itself. Overrides `[coordinator] merge` once set.
def coordinator_merge() -> bool | None:
    """Returns the stored choice, or None to use the config's."""
    value = load().get("coordinator_merge")
    return value if isinstance(value, bool) else None


def set_coordinator_merge(value: object) -> bool:
    if not isinstance(value, bool):
        raise ValueError("coordinator_merge must be true or false")
    store("coordinator_merge", value)
    return value


# How a session shows: its agent's own terminal, or the agent view the board draws from the
# agent's events.
SESSION_VIEWS = ("terminal", "agent")


def _default_session_view() -> str:
    """Returns `terminal` where `zmx` can hold one, else `agent`, which needs no `zmx`."""
    return "terminal" if backends.current().available() else "agent"


def session_view() -> str:
    """Returns how new sessions show: the view chosen, or the one that works here."""
    value = load().get("session_view")
    return value if value in SESSION_VIEWS else _default_session_view()


def set_session_view(value: object) -> str:
    if value not in SESSION_VIEWS:
        raise ValueError(f"session view must be one of {', '.join(SESSION_VIEWS)}")
    # The default changes with `zmx`, so `agent` is always stored. Otherwise installing `zmx`
    # would turn a chosen agent view into the terminal.
    unset = value == "terminal" and _default_session_view() == "terminal"
    store("session_view", None if unset else value)
    return value


def clean_lanes(value: object, pool_total: int) -> int | None:
    """Returns a lane count between `lanes.MIN_LANES` and `pool_total`, or `None`."""
    try:
        wanted = int(str(value).strip())
    except (TypeError, ValueError):
        return None
    if wanted < lanes.MIN_LANES or wanted > pool_total:
        return None
    return wanted


def lane_total(pool_total: int) -> int:
    """Returns the chosen lane count, or the pool's own total."""
    chosen = clean_lanes(load().get("lanes"), pool_total)
    return pool_total if chosen is None else chosen


def set_lane_total(value: object, pool_total: int) -> int | None:
    chosen = clean_lanes(value, pool_total)
    # Storing the default would pin the count if the pool were resized.
    store("lanes", None if chosen == pool_total else chosen)
    return chosen


# The editors a worktree can be opened in: id, label and the macOS app `open -a`
# names, `None` for the system default. An allow-list because the app reaches a
# command line. The first one installed is the default.
EDITORS = (
    ("zed", "Zed", "Zed"),
    ("cursor", "Cursor", "Cursor"),
    ("vscode", "VS Code", "Visual Studio Code"),
    ("sublime", "Sublime Text", "Sublime Text"),
    ("default", "System default", None),
)


def editor_app(editor_id: object) -> tuple[str, str | None] | None:
    """Returns the label and app of an allowed editor id, or `None` for any other value."""
    for known, label, app in EDITORS:
        if known == editor_id:
            return label, app
    return None


def installed_editors() -> list[dict]:
    """Returns the editors this machine has, as `{"id", "label"}` in table order."""
    return [
        {"id": known, "label": label}
        for known, label, app in EDITORS
        if platforms.app_installed(app)
    ]


def editor() -> str | None:
    """Returns the chosen editor while it is installed, else the first installed one."""
    installed = [e["id"] for e in installed_editors()]
    chosen = load().get("editor")
    if chosen in installed:
        return chosen
    return installed[0] if installed else None


def set_editor(value: object) -> str | None:
    """Stores an installed editor, or clears the choice for `None` or an empty value."""
    if value:
        found = editor_app(value)
        if found is None:
            raise ValueError(f"{value!r} is not an editor the board can open")
        if not platforms.app_installed(found[1]):
            raise ValueError(f"{found[0]} is not installed on this machine")
    store("editor", value or None)
    return editor()


# Day, night, or `system` to follow the machine's appearance. `system` is the
# default, so it is never stored.
MODES = ("system", "day", "night")


def clean_mode(value: object) -> str | None:
    """Returns an allowed mode, or `None`."""
    return value if value in MODES else None


def mode() -> str:
    """Returns the board's mode, `system` when none is chosen."""
    return clean_mode(preference("mode")) or "system"


def set_mode(value: object) -> str:
    chosen = clean_mode(value)
    if chosen is None:
        raise ValueError(f"mode must be one of {', '.join(MODES)}")
    store("mode", None if chosen == "system" else chosen)
    return chosen


_STYLESHEET = Path(__file__).parent / "web" / "board.css"


@functools.cache
def palettes() -> tuple[str, ...]:
    """Returns the page's colour palettes, the default first, as `board.css` declares them.

    A palette is its blocks in the stylesheet and its entry in `PALETTES` in `web/js/theme.js`,
    so the board reads the ids from the page instead of keeping a list of its own.
    """
    try:
        found = re.findall(r'\[data-palette="(\w+)"\] \{', _STYLESHEET.read_text("utf-8"))
    except OSError:
        found = []
    return tuple(dict.fromkeys(found)) or ("pullman",)


def clean_palette(value: object) -> str | None:
    """Returns an allowed palette, or `None`."""
    return value if value in palettes() else None


def palette() -> str:
    """Returns the board's palette, the first one when none is chosen."""
    return clean_palette(preference("palette")) or palettes()[0]


def set_palette(value: object) -> str:
    chosen = clean_palette(value)
    if chosen is None:
        raise ValueError(f"palette must be one of {', '.join(palettes())}")
    # Kept even when it is the default, so a later All repos theme does not replace it.
    store("palette", chosen)
    return chosen


# Preferences that can follow a person across boards or be set for just one repo.
# Separate from the host's migration file: choosing a font on a standalone board
# must not opt all boards into sharing their existing settings.
SIZES = {
    "ui_size": (12, 20),
    "reading_size": (12, 24),
    "code_size": (10, 22),
    "term_size": (10, 24),
}
# Days the board keeps a dropped file for each choice, the default first. None keeps it forever.
DROP_DAYS = {"week": 7, "month": 30, "quarter": 90, "year": 365, "forever": None}
OPTIONS = {
    "labels": ("github", "themed", "flat"),
    "density": ("compact", "roomy"),
    "font": ("system", "humanist", "serif", "mono"),
    "heading": ("system", "Georgia", "Optima", "Arial"),
    "mono": ("system", "Menlo", "Monaco", "Consolas"),
    "mode": MODES,
    "keep_drops": tuple(DROP_DAYS),
}
JOBS = ("work", "main", "converge", "merge", "trunkred")
# Jobs that run without a session. A configured button may still use one of these ids.
BACKGROUND_JOBS = ("titles", "filing", "remaining")
CLAUDE_JOBS = ("chat-question", "coordinator", *BACKGROUND_JOBS)


def _defaults_path() -> Path:
    return _shared_path().with_name("preferences.json")


def _valid_pick(key: str, value: object) -> bool:
    if key in SIZES:
        low, high = SIZES[key]
        return isinstance(value, (int, float)) and low <= value <= high and value * 2 % 1 == 0
    if not isinstance(value, str):
        return False
    if key in OPTIONS:
        return value in OPTIONS[key]
    if key == "palette":
        return value in palettes()
    if key in ("accent_day", "accent_night"):
        return bool(re.fullmatch(r"#[0-9a-fA-F]{6}", value))
    if key.startswith("job_"):
        job = key[4:]
        check = work_model if job in ("work", "converge", "trunkred") else clean_model
        return check(value) == value and (
            job in JOBS or job in CLAUDE_JOBS and agents.of_model(value) == agents.CLAUDE
        )
    return False


def personal() -> dict[str, dict]:
    """Return only validated choices. Old board palettes remain local overrides."""
    local = _read(_path)
    overrides = local.get("personal")
    here = dict(overrides) if isinstance(overrides, dict) else {}
    defaults = _read(_defaults_path)
    if "palette" in local:
        here["palette"] = local["palette"]
    if shared():
        defaults["mode"] = _read(_shared_path).get("mode")
    elif "mode" in local and "mode" not in here:
        here["mode"] = local["mode"]
    return {
        scope: {key: value for key, value in values.items() if _valid_pick(key, value)}
        for scope, values in (("all", defaults), ("repo", here))
    }


def preference(key: str) -> object:
    choices = personal()
    return choices["repo"].get(key, choices["all"].get(key))


def drop_ttl() -> int | None:
    """Returns how many seconds a dropped file is kept, or None to delete none.

    With damaged preferences or an unknown choice it is also None, since the user may have asked
    for a longer time.
    """
    try:
        chosen = read_state(_defaults_path(), dict).get("keep_drops", next(iter(DROP_DAYS)))
    except UnreadableState:
        return None
    days = DROP_DAYS[chosen] if _valid_pick("keep_drops", chosen) else None
    return None if days is None else days * 24 * 3600


def job_model(kind: str) -> str | None:
    """An explicit job choice. With none, PR actions follow PR sessions."""
    if kind not in JOBS and kind not in CLAUDE_JOBS:
        return None
    choices = personal()
    picks = choices["all"] | choices["repo"]
    chosen = picks.get(f"job_{kind}")
    if chosen is None and kind in ("converge", "merge"):
        return picks.get("job_main")
    return chosen


def session_model(kind: str) -> str | None:
    """Returns the job choice for a session of this kind, or None for a background job's id."""
    return None if kind in BACKGROUND_JOBS else job_model(kind)


def converge_model(configured: str | None) -> str | None:
    """Returns the model picked for Converge, else the `configured` one from `[converge] model`."""
    # Not `job_model`, whose PR sessions fallback would win over `[converge] model`.
    return preference("job_converge") or configured


def set_personal(scope: str, changes: dict) -> None:
    """Patch one layer without replacing other windows' changes. Null means inherit."""
    if scope not in ("all", "repo") or not isinstance(changes, dict) or not changes:
        raise ValueError("Choose a preference and where it applies")
    known = set(SIZES) | set(OPTIONS) | {"palette", "accent_day", "accent_night"}
    known.update(f"job_{kind}" for kind in (*JOBS, *CLAUDE_JOBS))
    if scope == "repo":
        # `drop_ttl` reads only the choice for all repos.
        known.remove("keep_drops")
    for key, value in changes.items():
        if key not in known or (value is not None and not _valid_pick(key, value)):
            raise ValueError(f"Invalid preference for {key}")
    shares_mode = scope == "all" and "mode" in changes
    if shares_mode:
        # `_shared_turn` takes no lock without the directory.
        state.private_dir(_shared_path().parent)
    with _STORE_LOCK, _shared_turn("mode") if shares_mode else contextlib.nullcontext():
        # A host starting now takes the mode from `preferences.json` under the same lock.
        if not (shares_mode and shared()):
            _patch_layer(scope, changes)
            return
    if len(changes) != 1:
        raise ValueError("Save the shared mode separately")
    set_mode(changes["mode"] or "system")


def _patch_layer(scope: str, changes: dict) -> None:
    """Writes checked `changes` to the file that holds `scope`. Needs `_STORE_LOCK` held."""
    path = _defaults_path() if scope == "all" else _path()
    with state.locked(path.with_suffix(".lock")):
        values = read_state(path, dict)
        picks = values if scope == "all" else values.setdefault("personal", {})
        if not isinstance(picks, dict):
            raise UnreadableState(
                f"the board cannot read {path} (`personal` is not a JSON object). "
                "Fix the file or move it aside."
            )
        for key, value in changes.items():
            target = picks
            if scope == "repo" and key == "mode":
                # Keep new local mode picks out of the host's one-off import.
                values.pop("mode", None)
            if scope == "repo" and key == "palette":
                target = values
            if value is None:
                target.pop(key, None)
            else:
                target[key] = value
        save(values, path)


# The commands a shortcut can be moved to other keys for. The page's keymap holds
# their labels and default keys. Only keys moved off their default are stored.
SHORTCUTS = (
    "ask",
    "aside",
    "runpr",
    "new",
    "close",
    "undo",
    "start",
    "save",
    "queue",
    "settings",
    *(f"repo{n}" for n in range(1, 10)),
    *(f"board{n}" for n in range(1, 9)),
)

_MODIFIERS = ("mod", "meta", "ctrl", "alt", "shift")
_KEY = re.compile(
    r"[a-z0-9]|f(?:[1-9]|1[0-2])|enter|space|tab|backspace|delete|escape"
    r"|arrow(?:up|down|left|right)|[,./;'\[\]\\`=-]"
)


def clean_key(value: object) -> str | None:
    """Returns a shortcut such as `mod+shift+k` when it is well formed and safe, else `None`.

    `mod` is ⌘ or Ctrl, `meta` is ⌘ alone and `ctrl` is Ctrl alone. A shortcut needs
    one of them or Alt, or a function key, so it is never typed into a text box. Ctrl
    with a letter and nothing else is refused, because a terminal session reads it.
    """
    *mods, key = str(value or "").strip().lower().split("+")
    held = set(mods)
    if not _KEY.fullmatch(key) or len(held) != len(mods) or not held <= set(_MODIFIERS):
        return None
    if not held & {"mod", "meta", "ctrl", "alt"} and not re.fullmatch(r"f\d+", key):
        return None
    if held & {"ctrl"} and not held & {"mod", "meta", "alt"} and re.fullmatch(r"[a-z]", key):
        return None
    return "+".join([m for m in _MODIFIERS if m in held] + [key])


def clean_keys(value: object) -> dict[str, str] | None:
    """Returns the shortcut overrides as `{command: key}`, or `None` when any is not allowed."""
    if not isinstance(value, dict):
        return None
    cleaned = {}
    for command, key in value.items():
        chosen = clean_key(key)
        if command not in SHORTCUTS or chosen is None:
            return None
        cleaned[command] = chosen
    return cleaned


def keys() -> dict[str, str]:
    """Returns the shortcuts moved off their default keys, as `{command: key}`."""
    return clean_keys(load().get("keys")) or {}


def set_keys(value: object) -> dict[str, str]:
    """Replaces every shortcut override. An empty map puts each one back on its default."""
    chosen = clean_keys(value)
    if chosen is None:
        raise ValueError("a shortcut names an unknown command or keys the board cannot use")
    store("keys", chosen or None)
    return chosen


# What the Tasks tab's columns can stand for, the default first.
WORK_COLUMNS = ("stage", "category", "time", "created")
# The parts of a task card that can be turned on and off.
WORK_PARTS = frozenset(
    (
        "prompt",
        "prs",
        "said",
        "branch",
        "model",
        "gone",
        "context",
        "turns",
        "subagents",
        "files",
    )
)
# Parts a task card no longer has. A view that still names one keeps its other parts.
RETIRED_WORK_PARTS = frozenset(("stage",))


# The parts of a pull request's card that can be turned on and off, its task session's included.
QUEUE_PARTS = frozenset(
    (
        "branch",
        "size",
        "labels",
        "model",
        "title",
        "prompt",
        "said",
        "started",
        "context",
        "turns",
    )
)


def _clean_show(value: dict, parts: frozenset[str]) -> dict[str, bool] | None:
    """Returns which card parts `value["show"]` turns on or off, or `None` when one is unknown."""
    show = value.get("show")
    if not isinstance(show, dict) or not parts.issuperset(show):
        return None
    return {part: bool(on) for part, on in show.items()}


def clean_work_view(value: object) -> dict | None:
    """Returns `{by, show}` as the Tasks tab sends it, or `None` when it is not one."""
    if not isinstance(value, dict) or value.get("by") not in WORK_COLUMNS:
        return None
    show = value.get("show")
    if isinstance(show, dict):
        value = {**value, "show": {k: on for k, on in show.items() if k not in RETIRED_WORK_PARTS}}
    show = _clean_show(value, WORK_PARTS)
    return None if show is None else {"by": value["by"], "show": show}


def work_view() -> dict:
    """Returns the Tasks tab's columns and the card parts moved off their default."""
    return clean_work_view(load().get("work_view")) or {"by": WORK_COLUMNS[0], "show": {}}


def set_work_view(value: object) -> dict:
    chosen = clean_work_view(value)
    if chosen is None:
        raise ValueError("the Tasks tab has no such column or card part")
    store("work_view", chosen)
    return chosen


def clean_queue_view(value: object) -> dict | None:
    """Returns `{show}` as the merge queue sends it, or `None` when it is not one."""
    show = _clean_show(value, QUEUE_PARTS) if isinstance(value, dict) else None
    return None if show is None else {"show": show}


def queue_view() -> dict:
    """Returns the parts of the merge queue's cards moved off their default."""
    return clean_queue_view(load().get("queue_view")) or {"show": {}}


def set_queue_view(value: object) -> dict:
    chosen = clean_queue_view(value)
    if chosen is None:
        raise ValueError("the merge queue's cards have no such part")
    store("queue_view", chosen)
    return chosen


MAX_CATEGORIES = 24
MAX_CATEGORY_NAME = 40
MAX_CATEGORY_NOTE = 200
_CATEGORY_ID = re.compile(r"[a-z0-9]{4,32}")


def clean_categories(value: object) -> list[dict] | None:
    """Returns the task categories as `{id, name, note}` in their order, or `None` if malformed.

    One without an id gets a new one. Two of the same name are refused, since Claude files a
    card by name.
    """
    if not isinstance(value, list) or len(value) > MAX_CATEGORIES:
        return None
    out = []
    for entry in value:
        if not isinstance(entry, dict):
            return None
        chosen = entry.get("id") or uuid.uuid4().hex[:12]
        name = " ".join(str(entry.get("name") or "").split())
        note = " ".join(str(entry.get("note") or "").split())[:MAX_CATEGORY_NOTE]
        if not name or len(name) > MAX_CATEGORY_NAME or not _CATEGORY_ID.fullmatch(str(chosen)):
            return None
        out.append({"id": str(chosen), "name": name, "note": note})
    names = {c["name"].casefold() for c in out}
    ids = {c["id"] for c in out}
    # "none" is how Claude says that no category fits.
    return out if len(names) == len(ids) == len(out) and "none" not in names else None


def categories() -> list[dict]:
    return clean_categories(load().get("categories")) or []


def set_categories(value: object) -> list[dict]:
    """Replaces the task categories, which adds, renames, reorders and removes them."""
    chosen = clean_categories(value)
    if chosen is None:
        raise ValueError(
            f"a category needs a name of its own, at most {MAX_CATEGORY_NAME} characters long, "
            f"and there can be {MAX_CATEGORIES}"
        )
    store("categories", chosen or None)
    return chosen


def filing() -> bool:
    """Whether Claude files new task cards into the categories."""
    return load().get("filing") != "off"


def set_filing(value: object) -> bool:
    if value not in ("on", "off"):
        raise ValueError("filing must be on or off")
    store("filing", "off" if value == "off" else None)
    return value == "on"
