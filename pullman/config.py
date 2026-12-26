"""`.pullman.toml` loading.

Nothing about a project is compiled in. An unset key falls back to a safe default, and a pool
the file does not mention is absent, never empty.
"""

from __future__ import annotations

import difflib
import fnmatch
import functools
import itertools
import json
import os
import re
import shlex
import string
import subprocess
import tomllib
from collections.abc import Iterator
from dataclasses import dataclass, field
from pathlib import Path

from . import agents, cache, platforms, sessions, settings, state, todos

# Patterns are matched against the whole command line, so these are chosen to be
# specific enough not to catch an editor or a shell that merely mentions them.
DEFAULT_PATTERNS = (
    "rustc",
    "clippy-driver",
    "cargo",
    "swift-frontend",
    "swiftc",
    "xcodebuild",
    "kotlinc",
    "java GradleDaemon",
    "java KotlinCompileDaemon",
    # A test or benchmark binary run directly carries no toolchain name.
    "/target/release/deps/",
    "/target/debug/deps/",
)


# Build daemons that idle between builds by design. Matched as substrings of the command line,
# since the executable is often a bare `java`. `--start-server` excludes `sccache rustc` clients.
DEFAULT_DAEMON_PATTERNS = (
    "GradleDaemon",
    "KotlinCompileDaemon",
    "sccache --start-server",
)


# `[theme]` font keys and the stylesheet token each one sets.
FONT_TOKENS = {"font_ui": "ui", "font_mono": "mono", "font_display": "disp"}
# A `[theme.day]` or `[theme.night]` key: a stylesheet custom property without its `--`.
THEME_TOKEN_RE = re.compile(r"[a-z][a-z0-9-]*")
# The status colours whose wash, the tint behind them, each palette fixes on its own.
WASHED_TONES = ("ok", "warn", "bad", "merged")
# How much of a project's own status colour its wash takes, in percent.
WASH_SHARES = {"day": 13, "night": 16}
# The board writes `[theme]` values into a stylesheet, where these would end a declaration or rule.
CSS_VALUE_BREAKS = frozenset(";{}")

DEFAULT_FILENAME = ".pullman.toml"
# A personal file, `<repo>.toml`, configures a repo that holds no file of its own. Over a
# project file it is `<name>.toml`, after the board's name, and adds to that file.
USER_CONFIG_DIR = Path("~/.config/pullman")
# The machine's own file beside the personal ones, so no board may take its name.
MACHINE_FILE = "machine.toml"
MACHINE_NAME = "machine"
# Where a lane pool the machine's file names no directory for keeps its files, under the state
# root. A board's name never starts with a dot, so this never meets a board's directory.
LANES_DIR = ".lanes"
# Keys a personal file over a project file cannot set: `name` is how that personal file is
# found, and `repo_root` is the checkout the project file belongs to.
PROJECT_ONLY_KEYS = ("name", "repo_root")
# The lists of tables a personal file adds to instead of replacing, and the key that tells
# one entry from another.
LIST_KEYS = {
    "actions.buttons": "id",
    "github.steps": "name",
    "pools": "name",
    "providers": "name",
    "processes.interactive_apps": "name",
    "appruns.lanes.*.devices": "id",
}
# Keys of a button that exclude each other, so setting one replaces the project's other.
EXCLUSIVE_KEYS = {"command": "run", "run": "command"}
CONFIG_ENV = "PULLMAN_CONFIG"
# The most bytes the settings of one file may take as JSON. The page sends them all back in one
# request, which `server.MAX_BODY_BYTES` limits.
SETTINGS_MAX = 48 * 1024
# The most bytes of a repo's config, and dots in one line of it, that `untrusted_bytes` takes.
UNTRUSTED_MAX = 64 * 1024
UNTRUSTED_LINE_DOTS = 200


class ConfigError(Exception):
    """A config file that is missing, unreadable, or internally inconsistent."""


class NoConfig(ConfigError):
    """Nothing configures the folder, and no file was asked for by name either."""


# Where a pull request's verdict comes from. `artifacts` reads the local gate
# artifacts `[gate] labels` name, `checks` reads the pull request's GitHub checks,
# and `none` gives no verdict, so the board sorts by review state alone.
VERDICTS = ("artifacts", "checks", "none")


@dataclass(frozen=True)
class StepConfig:
    """A step of the repo's own on every pull request card, shown beside Review and Checks.

    It reads the GitHub check `check`. `waiting_label` on a pull request means the step waits on
    its author, and `done_label` means it is done whatever the check says. `buttons` names
    `[[actions.buttons]]` run buttons, and the card offers the first whose `when` fits.
    `in_verdict = False` keeps the check out of the checks verdict unless it failed. A pull
    request with nothing else left to do then waits on its author for the step.
    """

    name: str
    check: str
    waiting_label: str = ""
    done_label: str = ""
    buttons: tuple[str, ...] = ()
    in_verdict: bool = True


# A card has room for this many steps of the repo's own beside the board's four.
MAX_STEPS = 3


@dataclass(frozen=True)
class ReviewBotConfig:
    """A bot on GitHub that reviews every pull request, which converge follows instead of reviewing.

    `login` is the bot's GitHub login and `check` the check run it gives its verdict through.
    `also` names bots read when they have spoken but never waited for. `ci_skip` names checks
    the CI gate leaves out besides `check`, such as one that waits on a human. `request` is the
    comment that asks the bot to review, posted when it has not reviewed the head on its own.
    """

    login: str
    check: str
    also: tuple[str, ...] = ()
    ci_skip: tuple[str, ...] = ()
    request: str | None = None


@dataclass(frozen=True)
class GitHubConfig:
    repo: str
    trunk: str = "main"
    # Further branches a pull request may target without counting as stacked,
    # as globs such as `v*-dev`, with `*` and `?` as the only wildcards.
    trunk_patterns: tuple[str, ...] = ()
    # `gh pr list --author`, such as "@me". None lists every author's.
    author: str | None = None
    # One of `VERDICTS`.
    verdict: str = "checks"
    # With `verdict = "checks"`, the check names that must pass. Empty means
    # every check on the head commit counts.
    required_checks: tuple[str, ...] = ()
    required_approvers: tuple[str, ...] = ()
    cache_seconds: int = 120
    # How often to ask GitHub, free of rate limit, whether the open list changed.
    # 0 leaves the list to `cache_seconds` alone.
    probe_seconds: float = 5.0
    stale_days: int = 30
    behind_warn: int = 25
    limit: int = 100
    # A GitHub check that fails in under this many seconds is infrastructure
    # noise (a workflow that could not start), not a test result.
    check_noise_seconds: float = 5.0
    review_bot: ReviewBotConfig | None = None
    steps: tuple[StepConfig, ...] = ()

    def is_trunk(self, branch: str | None) -> bool:
        """Whether `branch` is the trunk or matches one of `trunk_patterns`."""
        return on_trunk(branch, self.trunk, self.trunk_patterns)


def on_trunk(branch: str | None, trunk: str, patterns: tuple[str, ...] = ()) -> bool:
    """Whether `branch` is `trunk` or matches one of `patterns`."""
    if not branch:
        return False
    return branch == trunk or any(fnmatch.fnmatchcase(branch, p) for p in patterns)


@dataclass(frozen=True)
class PoolConfig:
    kind: str
    name: str
    dir: Path
    total: int = 0
    # Lanes held back for interactive builds. The control script fills from the lowest lane,
    # so the reserve is always the top `reserve` lanes.
    reserve: int = 0
    control: Path | None = None
    # How the control script names this pool. `None` means it cannot, and the board offers
    # no queue controls for the pool.
    control_pool: str | None = None
    key: str = "key"
    fields: tuple[str, ...] = ()
    # Where callers wait for a lease, one `wait-<pid>` or `urgent-<pid>` file each.
    queue_dir: Path | None = None
    queue_fields: tuple[str, ...] = ()
    # Keeps only waiters whose `kind` line matches, for a queue several pools share.
    queue_kind: str | None = None
    long_hold_seconds: float = 1800.0
    # How many recent holds of a label make up its typical duration, and how many log lines
    # to search for them. The window is a line count, not a span, so on a busy pool it must
    # be deep enough for a label that does not run daily to have samples.
    typical_samples: int = 8
    history_lines: int = 5000
    ttl: float = 1.0
    history_ttl: float = 5.0


@dataclass(frozen=True)
class WorktreeConfig:
    dirty_check: str = "background"
    ttl: float = 15.0
    dirty_ttl: float = 60.0


@dataclass(frozen=True)
class GateConfig:
    """The project's gate: the command that runs it and the artifacts it records.

    A worktree is gated when it holds a passing artifact under `dir` for every one of
    `labels`. `run` is what the Run gate button runs, and the button is hidden when unset.

    The rest are off when unset. A label in `tiered_labels` may pass on a fast tier, which
    counts only when `tier_script` says the diff asks no more. A push-recorded artifact under
    `push_subset_label` covers only part of the gate. A run exiting `blocked_exit` tested
    nothing and one exiting `superseded_exit` was replaced by a newer run: neither is a red.
    """

    run: str | None = None
    dir: str = ".gate-runs"
    labels: tuple[str, ...] = ()
    tier_script: Path | None = None
    tiered_labels: tuple[str, ...] = ()
    push_subset_label: str | None = None
    blocked_exit: int | None = None
    superseded_exit: int | None = None


@dataclass(frozen=True)
class InteractiveApp:
    """An app a person builds from, so a build hanging off it is theirs.

    `match` is matched against each ancestor's whole command line, and should
    name the running application itself, never a toolchain it bundles.
    `services` are process names the app builds through that match no build
    pattern of their own, so they are looked at as well.
    """

    name: str
    match: tuple[str, ...]
    label: str
    services: tuple[str, ...] = ()


@dataclass(frozen=True)
class ProcessConfig:
    ttl: float = 10.0
    patterns: tuple[str, ...] = ()
    # How many unslotted builds it takes before the board calls it a problem. One is often
    # deliberate, such as a developer's own terminal build.
    alert_unslotted: int = 3
    # Rows shown in the panel. The counts and totals cover everything.
    top: int = 8
    # A lane past its long-hold mark whose process tree is under this CPU is reported wedged.
    # `%CPU` is a decaying average, so this means quiet for a while, not between bursts.
    wedge_cpu_percent: float = 1.0
    # What turns unslotted work from a fact into an alarm. Count alone never does, since many
    # small compiles on an idle machine are no emergency.
    alarm_load_per_core: float = 4.0
    alarm_cpu_percent: float = 400.0
    alarm_rss_gb: float = 8.0
    # macOS reports 2 (warning) readily under ordinary load, so the default
    # alarms only on 4 (critical). Set it to 2 to include warning.
    alarm_pressure_level: int = 4
    # Where a matched process stops counting as a running build. Low, since a parked daemon
    # sits near zero while a compile between files still shows several percent.
    active_cpu_percent: float = 5.0
    # How long a process is too new to judge by its CPU. A build that has just started is
    # resolving dependencies, not compiling.
    young_seconds: float = 180.0
    # How long a quiet process with a living parent may idle before it is called a leftover.
    remnant_idle_seconds: float = 600.0
    # The part of `patterns` the config adds to the base set.
    extra_patterns: tuple[str, ...] = ()
    daemon_patterns: tuple[str, ...] = DEFAULT_DAEMON_PATTERNS
    # What a lane holder's process tree must mention for a busy build daemon to count as
    # working for it. Matched lowercase against the lowercased command.
    gradle_markers: tuple[str, ...] = ("gradle",)
    # Whose build a process is comes from its ancestry: an agent's, an `interactive_apps`
    # entry's, or a terminal's. The agent is checked first, since its shell hangs off a terminal.
    agent_process: str = "claude"
    interactive_apps: tuple[InteractiveApp, ...] = ()
    # How a login shell reaches a terminal: `/usr/bin/login` on most of macOS, the emulator
    # itself on Linux.
    terminal_markers: tuple[str, ...] = (
        "/usr/bin/login",
        "iTerm.app",
        "Terminal.app",
        "Ghostty",
        "WezTerm",
        "Alacritty",
        "gnome-terminal-server",
        "konsole",
        "kitty",
        "ghostty",
        "wezterm-gui",
        "alacritty",
        "xfce4-terminal",
        "tilix",
    )


@dataclass(frozen=True)
class ReviewConfig:
    """The command that names the open pull requests waiting on the operator's review.

    It prints a JSON list of `{"number": <int>, "why": "<reason>"}`.
    """

    command: tuple[str, ...]
    ttl: float = 300.0


@dataclass(frozen=True)
class ExecProviderConfig:
    name: str
    command: tuple[str, ...]
    ttl: float = 300.0
    title: str | None = None


# Where a lane's devices come from, beside the ones it lists itself: the runner
# answering `devices --json`, or adb's attached phones and this machine's AVDs.
DEVICE_SOURCES = ("runner", "adb")
# The alphabet of an adb serial, an AVD and a simulator name. It reaches the runner as an argv.
DEVICE_ID_RE = re.compile(r"^[A-Za-z0-9._:-]{1,64}$")
# A lane id names the run's status, history and log files.
LANE_ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,31}$")


@dataclass(frozen=True)
class AppRunDevice:
    """A device a lane always offers, named in the config."""

    id: str
    name: str
    virtual: bool = False
    # Read this device's state from `xcrun devicectl list devices`, by the name
    # the device has there. Unset means the board takes it as available.
    devicectl: str | None = None


@dataclass(frozen=True)
class AppRunLane:
    """One thing that can run at once, with its own status, history and log."""

    id: str
    label: str
    # What the runner is told to build, as `--platform`. Two lanes may share one.
    platform: str
    source: str | None = None
    devices: tuple[AppRunDevice, ...] = ()
    # The pull request labels that point a run at this lane, and whether it is
    # where a run goes when the labels point nowhere or at several lanes.
    pr_labels: tuple[str, ...] = ()
    default: bool = False
    # Offer to pair a phone over wireless adb. Only an adb lane can.
    pair: bool = False
    # Part of a device id to offer first, before the lane has run anywhere.
    preferred: str | None = None
    hide_avd_prefixes: tuple[str, ...] = ()
    # What the runner shows when the app has written nothing yet.
    empty_log_note: str | None = None


@dataclass(frozen=True)
class AppRunConfig:
    """The lanes a run can go to, and where the runner records each one."""

    lanes: tuple[AppRunLane, ...]
    # Where the runner writes each lane's status, history and log.
    dir: Path
    ttl: float = 3.0
    # The script the Run button starts. Unset, runs are shown read-only and cannot start.
    runner: Path | None = None

    @property
    def lane_ids(self) -> tuple[str, ...]:
        return tuple(lane.id for lane in self.lanes)

    def lane(self, lane_id: str) -> AppRunLane | None:
        return next((lane for lane in self.lanes if lane.id == lane_id), None)


@dataclass(frozen=True)
class AccountsConfig:
    """Whether the board shows the agent accounts of this machine, which every board shares.

    `ignored` names the keys of an older board's table. They set up the external tool Pullman
    used to switch accounts with, and do nothing.
    """

    enabled: bool = True
    ignored: tuple[str, ...] = ()


@dataclass(frozen=True)
class TrunkRedConfig:
    """The repo's record of breakages on the trunk itself, and the session that fixes them.

    `script` answers `list --json` and is read from the main checkout, so a board on an older
    branch still sees the current record. Unset, it is `ci_red.py`, which reads GitHub CI.
    `lead` lets the board spawn the session owning every open claim and restart converges that
    waited on one. It is off by default, so a board a test starts never spawns a real session.
    `session_env` is set on the lead's launch line.
    """

    script: str
    lead: bool = False
    ttl: float = 15.0
    session_env: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True)
class CoordinatorConfig:
    """The always-running session that steers every open pull request towards merge.

    The session is woken when a pull request enters a state with something to do, at most
    every `every_minutes`, or after `heartbeat_minutes` with nothing to do. `model` defaults
    to the board's own.

    The board checks memory pressure, swap past `swap_alarm_gb` and free disk under
    `disk_alarm_gb` on every tick for the button, and every `health_every_minutes` hands a
    new alarm to the session, the same one at most once a day. A wake after the conversation
    passes `fresh_above_tokens` starts a fresh one, and so does a wake after an hour of
    silence once it passes `fresh_when_idle_tokens`. `merge` lets the
    session merge what the board's merge queue holds, instead of leaving it to the operator.
    """

    every_minutes: float = 30.0
    heartbeat_minutes: float = 120.0
    model: str | None = None
    health_every_minutes: float = 60.0
    swap_alarm_gb: float = 16.0
    disk_alarm_gb: float = 50.0
    fresh_above_tokens: float = 100_000.0
    fresh_when_idle_tokens: float = 80_000.0
    merge: bool = False


# The PR buttons that type a command into the pull request's session. A button
# whose command is unset is not drawn and its action is refused.
ACTION_KEYS = ("review", "fix", "converge", "rebase", "merge")

# Commands named by `[actions] preset`, for a machine that has the matching Claude
# commands installed. A key set beside the preset overrides it. `pullman` types the
# skills of the Claude Code plugin in the repo's `plugin/`.
ACTION_PRESETS = {
    "claude-toolbox": {
        "review": "/check {pr}",
        "fix": "/fix",
        "converge": "/converge",
        "rebase": "/rebase {base}",
        "merge": "/merge {pr}",
    },
    "pullman": {
        "review": "/pullman:check {pr}",
        "fix": "/pullman:fix",
        "converge": "/pullman:converge",
        "rebase": "/pullman:rebase {base}",
        "merge": "/pullman:merge {pr}",
    },
}
PLUGIN_PRESET = "pullman"

# What a command template may name: the pull request's number, its base branch
# and its own branch.
TEMPLATE_FIELDS = ("pr", "base", "branch")
# A command the board runs may also name the pull request's head commit.
RUN_FIELDS = (*TEMPLATE_FIELDS, "head")
# The states a button's `when` limits it to.
BUTTON_WHEN = ("draft", "ready", "waiting")
_TEMPLATE_RE = re.compile(r"\{([a-z_]+)\}")


def template_fields(command: str) -> set[str]:
    """The `{field}` names a command template uses."""
    return set(_TEMPLATE_RE.findall(command))


def expand(command: str, values: dict[str, str]) -> str:
    """`command` with each known `{field}` replaced, and nothing else touched."""
    return _TEMPLATE_RE.sub(lambda m: values.get(m.group(1), m.group(0)), command)


@dataclass(frozen=True)
class ActionButton:
    """A PR button the config adds. `id` names its action and its session kind.

    A button with `run` runs that shell command itself instead of typing into a session.
    `when` limits it to a "draft" or a "ready" pull request, or to one of the reader's own whose
    step that names the button is "waiting" on its author. `confirm` is asked first.
    """

    id: str
    label: str
    hint: str = ""
    run: str = ""
    when: str = ""
    confirm: str = ""


@dataclass(frozen=True)
class ActionsConfig:
    """The command each PR button types, by `ACTION_KEYS` key or `ActionButton` id."""

    commands: dict[str, str] = field(default_factory=dict)
    buttons: tuple[ActionButton, ...] = ()
    preset: str | None = None

    def command(self, key: str) -> str | None:
        return self.commands.get(key)

    def button(self, key: str) -> ActionButton | None:
        return next((b for b in self.buttons if b.id == key), None)


@dataclass(frozen=True)
class WorkConfig:
    """New tasks. `prefix` goes before a prompt typed into a new task session.

    Unset, every prompt is typed verbatim and the page offers no prefix switch.
    """

    prefix: str | None = None


# When converge publishes its fix commits: after each fixer, or once the run is ready.
CONVERGE_PUSHES = ("each-fix", "ready")


@dataclass(frozen=True)
class ConvergeConfig:
    """How converge runs on this repo. `push` is one of `CONVERGE_PUSHES`.

    `ready` holds the fix commits locally until the verdict is READY and the gate passed, for a
    repo whose push hooks are too slow to run after every fix.

    `territories` names the top-level directories that hold one deliverable per subdirectory.
    Converge asks before a fix reaches one the branch does not cover.
    """

    push: str = "each-fix"
    model: str | None = None
    territories: tuple[str, ...] = ()


PROMPTS_OFF_MODE = "bypassPermissions"

# The `--permission-mode` values Claude takes. An allow-list, because the value
# reaches the shell line a session is launched with.
PERMISSION_MODES = ("default", "acceptEdits", "plan", "auto", "dontAsk", PROMPTS_OFF_MODE)


@dataclass(frozen=True)
class CodexConfig:
    """How the board launches Codex, for sessions whose model is a Codex one."""

    command: str = "codex"


@dataclass(frozen=True)
class ClaudeConfig:
    """How the board launches Claude.

    `permission_mode` unset passes no flag, so Claude prompts as it normally
    does. The board's own settings can switch prompts off or on over it.
    `model` is the default when neither a card nor the board's dropdown picks
    one. `brief_dir` is where the chat, coordinator and trunk-red lead briefs are
    looked for first, before the board's own `prompts/`.
    """

    command: str = "claude"
    permission_mode: str | None = None
    model: str | None = None
    brief_dir: Path | None = None


@dataclass(frozen=True)
class ThemeConfig:
    """The stylesheet tokens `[theme]` sets over the page's own, per theme.

    Each is a custom property name without its `--`, so `bg` sets `--bg`. The
    fonts are in both, since a face does not change with the theme.
    """

    day: tuple[tuple[str, str], ...] = ()
    night: tuple[tuple[str, str], ...] = ()


@dataclass(frozen=True)
class BoardConfig:
    name: str
    repo_root: Path
    # Everything the board must not lose, in one named directory independent of where the
    # board was started.
    state_dir: Path = Path()
    source: Path | None = None
    # Every file read, in merge order: `source` first, then the personal file over it.
    sources: tuple[Path, ...] = ()
    # What `pullman doctor` says of settings from older versions that were read as newer ones.
    notes: tuple[str, ...] = ()
    # None derives the port from `name`.
    port: int | None = None
    # `None` leaves the accent to the palette.
    accent_day: str | None = None
    accent_night: str | None = None
    theme: ThemeConfig = ThemeConfig()
    # The window `[sessions] terminal` opens a session in: `platforms.ITERM`,
    # `platforms.NO_TERMINAL`, or an argv template holding `platforms.COMMAND`.
    terminal: str | tuple[str, ...] = field(default_factory=platforms.default_terminal)
    github: GitHubConfig | None = None
    pools: tuple[PoolConfig, ...] = ()
    worktrees: WorktreeConfig | None = None
    gate: GateConfig | None = None
    processes: ProcessConfig | None = None
    appruns: AppRunConfig | None = None
    accounts: AccountsConfig = AccountsConfig()
    trunk_red: TrunkRedConfig | None = None
    coordinator: CoordinatorConfig | None = None
    providers: tuple[ExecProviderConfig, ...] = field(default_factory=tuple)
    review: ReviewConfig | None = None
    actions: ActionsConfig = field(default_factory=ActionsConfig)
    work: WorkConfig = field(default_factory=WorkConfig)
    converge: ConvergeConfig = field(default_factory=ConvergeConfig)
    claude: ClaudeConfig = field(default_factory=ClaudeConfig)
    codex: CodexConfig = field(default_factory=CodexConfig)

    @property
    def trunk(self) -> str:
        """The trunk's branch name, or "trunk" on a board that reads no repo."""
        return self.github.trunk if self.github is not None else "trunk"

    @property
    def verdict(self) -> str:
        """Where a pull request's verdict comes from, one of `VERDICTS`.

        Without `[github]` there are no pull requests, and a worktree is judged
        by its gate artifacts whenever `[gate]` names labels.
        """
        if self.github is not None:
            return self.github.verdict
        return "artifacts" if self.gate is not None and self.gate.labels else "none"

    def pool(self, kind: str) -> PoolConfig | None:
        for pool in self.pools:
            if pool.kind == kind:
                return pool
        return None

    def pools_of(self, kind: str) -> tuple[PoolConfig, ...]:
        """Returns every pool of a kind, in config order, since a machine can run several."""
        return tuple(pool for pool in self.pools if pool.kind == kind)


def _expand(value: str) -> str:
    return os.path.expanduser(os.path.expandvars(value))


def _resolve(value: str, base: Path) -> Path:
    path = Path(_expand(value))
    return path if path.is_absolute() else (base / path)


def _require(table: dict, key: str, where: str) -> object:
    if key not in table:
        raise ConfigError(f"{where}: missing required key '{key}'")
    return table[key]


def git_root(start: Path) -> Path:
    """The repo `start` sits in, or `start` itself when it is not a checkout."""
    try:
        out = subprocess.run(  # noqa: S603 - fixed argv
            ["git", "-C", str(start), "rev-parse", "--show-toplevel"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
    except (OSError, subprocess.SubprocessError):
        return start
    if out.returncode != 0:
        return start
    root = out.stdout.strip()
    return Path(root) if root else start


def candidate_paths(explicit: str | None, cwd: Path) -> list[tuple[Path, Path | None]]:
    """Config locations in resolution order, most specific first.

    Each comes with the repo a file outside the repo configures, which is its
    `repo_root` unless it names one.
    """
    if explicit:
        return [(Path(_expand(explicit)), None)]
    paths: list[tuple[Path, Path | None]] = []
    env = os.environ.get(CONFIG_ENV)
    if env:
        paths.append((Path(_expand(env)), None))
    # The main checkout's, so a linked worktree finds the same files.
    main = todos.main_checkout(git_root(cwd)).resolve()
    paths.append((main / DEFAULT_FILENAME, None))
    # `machine.toml` is the machine's own file, never the config of a checkout with that name.
    if main.name.casefold() != MACHINE_NAME:
        paths.append((Path(_expand(str(USER_CONFIG_DIR))) / f"{main.name}.toml", main))
    return paths


def named_path(explicit: str | None) -> Path | None:
    """Returns the file `--config` or `PULLMAN_CONFIG` names, or None when neither names one."""
    name = explicit or os.environ.get(CONFIG_ENV)
    path = Path(_expand(name)).absolute() if name else None
    return path if path and path.is_file() else None


def load(explicit: str | None = None, cwd: Path | None = None) -> BoardConfig:
    """Reads the first config that exists, or raises with the paths that were tried.

    A personal file found for a repo is the whole config. Any other file gets the
    personal file named after its board merged over it.
    """
    cwd = (cwd or Path.cwd()).resolve()
    tried = candidate_paths(explicit, cwd)
    for path, repo in tried:
        if path.is_file():
            table = _decode(path.read_bytes(), path)
            if repo is not None:
                return _build(table, path, cwd, repo)
            return _overlaid(table, path, cwd)
    listed = "\n  ".join(str(path) for path, _ in tried)
    kind = ConfigError if explicit or os.environ.get(CONFIG_ENV) else NoConfig
    raise kind(
        "no board config found. Tried:\n  "
        + listed
        + "\n\nRun `pullman setup` to be guided through it, `pullman init` to write one, or copy "
        f"{Path(__file__).resolve().parent / 'board.example.toml'} to the repo "
        f"root as {DEFAULT_FILENAME} and edit it, or point at one with --config."
    )


def _overlaid(table: dict, source: Path, cwd: Path) -> BoardConfig:
    """Builds the config from `table` with the personal file of its board's name over it."""
    _, name = _identity(table, source, cwd, None)
    personal = Path(_expand(str(USER_CONFIG_DIR))) / f"{name}.toml"
    if not personal.is_file() or personal.resolve() == source.resolve():
        return _build(table, source, cwd, None)
    overlay = _decode(personal.read_bytes(), personal)
    for key in PROJECT_ONLY_KEYS:
        if key in overlay:
            raise ConfigError(f"{personal}: {key} can only be set in {source}")
    try:
        return _build(_merge(table, overlay), source, cwd, None, personal)
    except ConfigError as exc:
        merged = str(exc)
    try:
        _build(table, source, cwd, None)
    except ConfigError as exc:
        if str(exc) == merged:
            raise
    # The project file alone builds, or fails differently, so the personal file's keys broke it.
    owned = merged.removeprefix(str(source))
    raise ConfigError(f"{personal}{owned}" if owned != merged else f"{personal}: {merged}")


def _merge(base: dict, over: dict, path: tuple[str, ...] = ()) -> dict:
    """Returns `base` with `over` on top.

    Tables merge key by key, and so do the entries of a list in `LIST_KEYS` that share an
    identity. Any other value is replaced, and an empty list replaces every list. What only
    switches off entries `base` lacks is left out, since a section's presence turns it on.
    """
    merged = dict(base)
    for key, value in over.items():
        at = (*path, key)
        below = merged.get(key)
        identity = _list_key(at) if value and isinstance(value, list) else ""
        if identity:
            _refuse_repeats(value, identity, at)
        if isinstance(value, dict) and isinstance(below, dict):
            merged[key] = _merge(below, value, at)
        elif value and isinstance(value, dict) and key not in base:
            if table := _merge({}, value, at):
                merged[key] = table
        elif identity and isinstance(below, list):
            exclusive = EXCLUSIVE_KEYS if at == ("actions", "buttons") else {}
            merged[key] = _combine(below, value, identity, exclusive)
        elif identity and key not in base:
            if entries := [entry for entry in value if not _only_drops(entry, identity)]:
                merged[key] = entries
        else:
            merged[key] = value
    return merged


def _named(entry: object, identity: str) -> object:
    return entry.get(identity) if isinstance(entry, dict) else None


def _refuse_repeats(entries: list, identity: str, path: tuple[str, ...]) -> None:
    """Raises when two entries share an identity, since only one could merge into the project's."""
    seen: list[object] = []  # Not a set, since a wrong value may be unhashable.
    for entry in entries:
        name = _named(entry, identity)
        if name is not None and name in seen:
            raise ConfigError(f"[[{'.'.join(path)}]] names {name!r} twice")
        seen.append(name)


def _only_drops(entry: object, identity: str) -> bool:
    """Whether a list's entry says nothing but `enabled = false`."""
    return (
        isinstance(entry, dict)
        and entry.keys() == {identity, "enabled"}
        and entry["enabled"] is False
    )


def _list_key(path: tuple[str, ...]) -> str:
    """The key that tells apart the entries of the list at `path`, or "" when it is replaced."""
    dotted = ".".join(path)
    return next((k for p, k in LIST_KEYS.items() if fnmatch.fnmatchcase(dotted, p)), "")


def _combine(base: list, over: list, identity: str, exclusive: dict[str, str]) -> list:
    """Returns `base` with each entry of `over` merged into its namesake, or appended.

    A key set in `over` drops the one `exclusive` maps it to from the namesake. When `base` has
    both a live and a switched-off entry of a name, the live one is the namesake.
    """
    merged = list(base)
    names = [_named(entry, identity) for entry in base]
    live = [
        None if isinstance(entry, dict) and entry.get("enabled") is False else name
        for entry, name in zip(base, names, strict=True)
    ]
    for entry in over:
        name = _named(entry, identity)
        if name is None or name not in names:
            merged.append(entry)
            continue
        at = (live if name in live else names).index(name)
        replaced = {other for key, other in exclusive.items() if entry.get(key)}
        merged[at] = _merge({k: v for k, v in base[at].items() if k not in replaced}, entry)
    return merged


class _Noted(dict):
    """A table that notes every key looked up in it, so the parser itself says which it knows.

    `known` maps a table's path to those keys. The entries of a list share one path. Iterating
    a table notes nothing, so the parser finds keys it only refuses that way.
    """

    def __init__(self, table: dict, known: dict, path: tuple[str, ...] = ()):
        self._keys = known.setdefault(path, set())
        super().__init__((k, self._wrap(v, known, (*path, k))) for k, v in table.items())

    @classmethod
    def _wrap(cls, value: object, known: dict, path: tuple[str, ...]) -> object:
        if isinstance(value, dict):
            return cls(value, known, path)
        if isinstance(value, list):
            return [cls._wrap(entry, known, path) for entry in value]
        return value

    def get(self, key, default=None):
        self._keys.add(key)
        return super().get(key, default)

    def __getitem__(self, key):
        self._keys.add(key)
        return super().__getitem__(key)

    def __contains__(self, key):
        self._keys.add(key)
        return super().__contains__(key)

    def items(self):
        self._keys.update(self)
        return super().items()

    def __or__(self, other):
        """Keeps noting in the same place, so a table the parser rewrites still counts."""
        merged = _Noted({}, {})
        merged._keys = self._keys
        merged.update({**self, **other})
        return merged


def known_keys(table: dict, source: Path | None, repo: Path) -> dict[tuple[str, ...], set[str]]:
    """The keys the parser looks up while it reads `table`, by the path of the table they are in."""
    known: dict[tuple[str, ...], set[str]] = {}
    _build(_Noted(table, known), source, repo, repo)
    return known


def unused_keys(cfg: BoardConfig) -> list[tuple[Path, list[str]]]:
    """The keys nothing reads, for each file of `cfg` and the machine's file that has some.

    A personal file's entries that switch off nothing are listed with its keys.
    """
    tables = [(path, _decode(path.read_bytes(), path)) for path in cfg.sources]
    merged = functools.reduce(_merge, (table for _, table in tables))
    known = known_keys(merged, cfg.source, cfg.repo_root)
    found = [(path, _unread(table, known)) for path, table in tables]
    if len(tables) > 1:
        (_, project), (_, personal) = tables
        found[-1][1].extend(_unmatched(project, personal))
    path = machine_path()
    if path.is_file():
        try:
            table = _decode(path.read_bytes(), path)
            known = {}
            noted = _Noted(table, known)
            _machine(noted, path)
            _desktop_only(noted)
            found.append((path, _unread(table, known)))
        except ConfigError:
            pass  # `load_machine` reports it.
    return [(path, list(dict.fromkeys(keys))) for path, keys in found if keys]


def _unread(table: dict, known: dict, path: tuple[str, ...] = (), where: str = "") -> list[str]:
    """Each key of `table` that is not in `known`, with its section and the closest known key."""
    names = known.get(path, set())
    # Only `enabled` and the key that names an entry were looked up, so it is switched off.
    if path and names <= {"enabled", *LIST_KEYS.values()}:
        return []
    found = []
    for key, value in table.items():
        at = (*path, key)
        listed = isinstance(value, list) and any(isinstance(entry, dict) for entry in value)
        header = ".".join(at)
        header = f"[[{header}]]" if listed else f"[{header}]" if isinstance(value, dict) else ""
        if key not in names:
            found.append((header or f"{where} {key}".strip()) + _hint(key, names))
            continue
        for entry in value if listed else [value]:
            if isinstance(entry, dict):
                found += _unread(entry, known, at, header)
    return found


def _unmatched(base: dict, over: dict, path: tuple[str, ...] = ()) -> list[str]:
    """Each entry of `over` that only switches one of `base` off, but matches none there.

    An entry with other keys is the user's own, switched off on purpose.
    """
    if over.get("enabled", base.get("enabled")) is False:
        return []
    found = []
    for key, value in over.items():
        at = (*path, key)
        below = base.get(key)
        if isinstance(value, dict):
            found += _unmatched(below if isinstance(below, dict) else {}, value, at)
        elif isinstance(value, list) and (identity := _list_key(at)):
            entries = below if isinstance(below, list) else []
            names = {str(e[identity]) for e in entries if isinstance(e, dict) and identity in e}
            for entry in value:
                if _only_drops(entry, identity) and (name := str(entry[identity])) not in names:
                    found.append(f"[[{'.'.join(at)}]] {name}{_hint(name, names)}")
    return found


def _hint(name: str, known: set[str]) -> str:
    """Names the closest of `known` to a mistyped `name`, when one is close."""
    close = difflib.get_close_matches(name, sorted(known), 1, 0.75)
    return f" (did you mean {close[0]}?)" if close else ""


def parse(raw: bytes, source: Path | None, cwd: Path, repo: Path | None = None) -> BoardConfig:
    """Builds the config. With no `repo_root` key, the repo is `repo`, else the file's folder."""
    return _build(_decode(raw, source), source, cwd, repo)


@dataclass(frozen=True)
class MachineConfig:
    """What the host reads the machine by: `machine.toml`'s pools and process rules."""

    source: Path
    pools: tuple[PoolConfig, ...]
    processes: ProcessConfig | None


def machine_path() -> Path:
    return Path(_expand(str(USER_CONFIG_DIR))) / MACHINE_FILE


def load_machine(path: Path | None = None) -> MachineConfig | None:
    """Reads the machine's file, or returns None when there is none.

    Its `[[pools]]` and `[processes]` take a board's keys. A pool is a lane pool unless it says
    otherwise, and a lane pool without a `dir` lives under the state root.
    """
    path = path or machine_path()
    if not path.is_file():
        return None
    return _machine(_decode(path.read_bytes(), path), path)


def _machine(table: dict, path: Path) -> MachineConfig:
    entries = table.get("pools", [])
    if not isinstance(entries, list):
        raise ConfigError(f"{path} [[pools]] must be a list of tables")
    pools = []
    for index, entry in enumerate(entries):
        if isinstance(entry, dict):
            entry.setdefault("kind", "slots")
            if entry["kind"] == "slots" and "name" in entry:
                entry.setdefault("dir", str(state.state_root() / LANES_DIR / str(entry["name"])))
        pools.append(_pool(entry, path.parent, index, path))
    processes = _processes(_switched(table.get("processes"), "processes", path))
    return MachineConfig(source=path, pools=tuple(pools), processes=processes)


def machine_gaps(cfg: BoardConfig, machine: MachineConfig) -> list[str]:
    """What the board's own config says about the machine that `machine.toml` does not.

    Lanes are compared for the pools both read from one directory. The machine's file serves
    every repo, so a pattern only it has is no gap.
    """
    gaps = []
    declared = {p.dir.resolve(): p for p in machine.pools if p.kind == "slots"}
    for pool in cfg.pools:
        other = declared.get(pool.dir.resolve()) if pool.kind == "slots" else None
        for key in ("total", "reserve") if other else ():
            mine, theirs = getattr(pool, key), getattr(other, key)
            if mine != theirs:
                gaps.append(f"[[pools]] {pool.name}: {key} is {mine} here and {theirs} there")
    if cfg.processes and machine.processes:
        for key, read in (("gradle_markers", "gradle_markers"), ("extra_patterns", "patterns")):
            mine, theirs = getattr(cfg.processes, key), getattr(machine.processes, key)
            missing = [name for name in mine if name not in getattr(machine.processes, read)]
            if missing:
                gaps.append(
                    f"[processes] {key} is {json.dumps(mine)} here and {json.dumps(theirs)} there, "
                    f"which lacks {', '.join(missing)}"
                )
    return gaps


def desktop_only(path: Path | None = None) -> bool:
    """Whether the machine's file keeps the page to the desktop app, with `[desktop] only`.

    A missing file, or one that is not TOML, leaves it off, so a typo never locks a browser
    user out.
    """
    try:
        table = tomllib.loads((path or machine_path()).read_text("utf-8"))
    except (OSError, UnicodeDecodeError, tomllib.TOMLDecodeError):
        return False
    return _desktop_only(table)


def _desktop_only(table: dict) -> bool:
    desktop = table.get("desktop")
    return isinstance(desktop, dict) and desktop.get("only") is True


def _decode(raw: bytes, source: Path | None) -> dict:
    try:
        return tomllib.loads(raw.decode("utf-8"))
    except ValueError as exc:  # also a number with too many digits
        raise ConfigError(f"{source or '<config>'}: {exc}") from exc


def _identity(table: dict, source: Path | None, cwd: Path, repo: Path | None) -> tuple[Path, str]:
    """Returns the repo the config describes and the board's name."""
    base = source.parent.resolve() if source else cwd
    if repo is not None and "repo_root" not in table:
        repo_root = repo
    else:
        repo_root = _resolve(str(table.get("repo_root", ".")), base).resolve()
    name = str(table.get("name") or repo_root.name)
    # Session names carry the board's name, and the session backend lists every board's sessions.
    if not sessions.BOARD_NAME_RE.fullmatch(name):
        raise ConfigError(
            f"{source or '<config>'}: name '{name}' must be 1 to 32 lowercase letters, "
            "digits or hyphens, starting with a letter or digit. Set `name` to one."
        )
    if name == MACHINE_NAME:
        raise ConfigError(
            f"{source or '<config>'}: no board may be called '{MACHINE_NAME}', since "
            f"{USER_CONFIG_DIR / MACHINE_FILE} is the machine's own file. Set `name` to another."
        )
    return repo_root, name


def _build(
    table: dict, source: Path | None, cwd: Path, repo: Path | None, overlay: Path | None = None
) -> BoardConfig:
    repo_root, name = _identity(table, source, cwd, repo)
    port = table.get("port")
    if port is not None and (type(port) is not int or not 0 <= port <= 65535):
        raise ConfigError(f"{source or '<config>'}: port must be a whole number from 0 to 65535")

    table, notes, added, self_review = _self_review_as_step(table, source)
    theme = table.get("theme") or {}
    # Not resolved against `repo_root`, so the state directory never lands inside a checkout.
    stored = table.get("state") or {}
    if not isinstance(stored, dict):
        raise ConfigError(f"{source or '<config>'}: [state] must be a table")
    state_dir = Path(_expand(str(stored["dir"]))) if stored.get("dir") else state.default_dir(name)
    on = {key: _switched(table.get(key), key, source) for key in SECTIONS}
    gate = _gate(on["gate"], repo_root, source)
    github = _github(on["github"], gate, source, added, self_review)
    pools = tuple(
        _pool(entry, repo_root, i, source)
        for i, entry in enumerate(table.get("pools", []))
        if _switched(entry, _nth("[[pools]]", i, entry), source) is not None
    )
    worktrees = _worktrees(on["worktrees"], source)
    processes = _processes(on["processes"])
    appruns = _appruns(on["appruns"], repo_root, name)
    accounts = _accounts(table.get("accounts"), source)
    trunk_red = _trunk_red(on["trunk_red"], source)
    coordinator = _coordinator(on["coordinator"])
    review = _review(on["review"], github, source)
    providers = tuple(
        _exec_provider(entry, i, source)
        for i, entry in enumerate(table.get("providers", []))
        if _switched(entry, _nth("[[providers]]", i, entry), source) is not None
    )

    actions = _actions(table.get("actions"), source)
    for step in github.steps if github else ():
        for bid in step.buttons:
            button = actions.button(bid)
            if button is None or not button.run:
                raise ConfigError(
                    f"{source or '<config>'} [github] steps: {step.name} names {bid!r}, "
                    "which is not an [[actions.buttons]] button with run"
                )
    waiting = [step for step in github.steps if step.waiting_label] if github else []
    offered = {bid for step in waiting for bid in step.buttons}
    for button in actions.buttons if github else ():
        if button.when == "waiting" and button.id not in offered:
            raise ConfigError(
                f'{source or "<config>"} [actions]: button {button.id} has when = "waiting", '
                "but no [[github.steps]] step with a waiting_label names it in buttons"
            )

    seen: set[str] = set()
    for pool in pools:
        if pool.name in seen:
            raise ConfigError(f"{source or '<config>'}: two pools are both named '{pool.name}'")
        seen.add(pool.name)
    if len({provider.name for provider in providers}) != len(providers):
        raise ConfigError(f"{source or '<config>'}: [[providers]] names two providers the same")

    return BoardConfig(
        name=name,
        repo_root=repo_root,
        state_dir=state_dir,
        source=source,
        sources=tuple(path for path in (source, overlay) if path is not None),
        notes=notes,
        port=port,
        accent_day=str(theme["accent_day"]) if "accent_day" in theme else None,
        accent_night=str(theme["accent_night"]) if "accent_night" in theme else None,
        theme=_theme(theme, source),
        terminal=_terminal(table.get("sessions"), source),
        github=github,
        pools=pools,
        worktrees=worktrees,
        gate=gate,
        processes=processes,
        appruns=appruns,
        accounts=accounts,
        trunk_red=trunk_red,
        coordinator=coordinator,
        providers=providers,
        review=review,
        actions=actions,
        work=_work(table.get("work"), source),
        converge=_converge(table.get("converge"), source),
        claude=_claude(table.get("claude"), repo_root, source),
        codex=_codex(table.get("codex"), source),
    )


def _theme(table: dict, source: Path | None) -> ThemeConfig:
    """`[theme]`'s fonts and its `[theme.day]` and `[theme.night]` token tables."""
    where = f"{source or '<config>'}: [theme]"
    for key in ("accent_day", "accent_night"):
        if key in table and not _css_value(table[key]):
            raise ConfigError(f"{where} {key} must be a CSS colour")
    fonts = []
    for key, token in FONT_TOKENS.items():
        value = table.get(key)
        if value is None:
            continue
        if not _css_value(value):
            raise ConfigError(f"{where} {key} must be a CSS font-family list")
        fonts.append((token, value))
    tokens = {}
    for which in ("day", "night"):
        entries = table.get(which) or {}
        if not isinstance(entries, dict):
            raise ConfigError(f"{where}.{which} must be a table of token = value")
        for name, value in entries.items():
            if not THEME_TOKEN_RE.fullmatch(name) or name == "accent":
                raise ConfigError(
                    f"{where}.{which}: '{name}' is not a token it can set. Name a "
                    "stylesheet custom property without its `--`, and the accent "
                    "through accent_day and accent_night"
                )
            if not _css_value(value):
                raise ConfigError(f"{where}.{which}: {name} must be a CSS value")
        # Without this, a project's own status colour would sit on the palette's tint.
        washes = {
            f"{tone}-wash": f"color-mix(in srgb, var(--{tone}) {WASH_SHARES[which]}%, transparent)"
            for tone in WASHED_TONES
            if tone in entries
        }
        tokens[which] = tuple(fonts) + tuple({**washes, **entries}.items())
    return ThemeConfig(day=tokens["day"], night=tokens["night"])


def _css_value(value: object) -> bool:
    return isinstance(value, str) and bool(value.strip()) and not CSS_VALUE_BREAKS & set(value)


def _terminal(table: object, source: Path | None) -> str | tuple[str, ...]:
    """`[sessions] terminal`: "iterm", "none", or an argv list with one "{command}" in it."""
    value = table.get("terminal") if isinstance(table, dict) else None
    if value is None:
        return platforms.default_terminal()
    if value in (platforms.ITERM, platforms.NO_TERMINAL):
        return value
    if (
        isinstance(value, list)
        and value
        and all(isinstance(word, str) and word for word in value)
        and value.count(platforms.COMMAND) == 1
        and value[0] != platforms.COMMAND
    ):
        return tuple(value)
    raise ConfigError(
        f'{source or "<config>"}: [sessions] terminal must be "iterm", "none", or a '
        f'list of arguments naming the emulator first and holding "{platforms.COMMAND}" once'
    )


# The sections a board reads as features. Each is on when present and off when
# absent or `enabled = false`, so switching one off never means deleting it.
SECTIONS = (
    "github",
    "worktrees",
    "gate",
    "processes",
    "appruns",
    "accounts",
    "trunk_red",
    "coordinator",
    "review",
)


def _switched(value: object, key: str, source: Path | None) -> object:
    """`value`, or None when it is a table that says `enabled = false`."""
    if not isinstance(value, dict):
        return value
    name = key if key.startswith("[") else f"[{key}]"
    return value if _enabled(value, f"{source or '<config>'} {name}") else None


def _nth(header: str, index: int, entry: object, identity: str = "name") -> str:
    """Names an entry of a list in an error. Its place alone counts the entries of both files."""
    name = entry.get(identity) if isinstance(entry, dict) else None
    return f"{header} #{index + 1}" + (f" ({name})" if name else "")


def _enabled(table: dict, where: str) -> bool:
    enabled = table.get("enabled", True)
    if not isinstance(enabled, bool):
        raise ConfigError(f"{where}: enabled must be true or false")
    return enabled


def _whole(table: dict, key: str, default: int, where: str) -> int:
    value = table.get(key, default)
    if type(value) is not int:
        raise ConfigError(f"{where}: {key} must be a whole number")
    return value


def _actions(table: object, source: Path | None) -> ActionsConfig:
    where = f"{source or '<config>'} [actions]"
    if table is None:
        return ActionsConfig()
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")
    commands: dict[str, str] = {}
    preset = table.get("preset")
    if preset is not None:
        if preset not in ACTION_PRESETS:
            known = ", ".join(sorted(ACTION_PRESETS))
            raise ConfigError(f"{where}: preset must be one of {known} (got {preset!r})")
        commands.update(ACTION_PRESETS[preset])
    for key in ACTION_KEYS:
        if key not in table:
            continue
        value = table[key]
        if not isinstance(value, str):
            raise ConfigError(f"{where}: {key} must be a command string")
        # An empty string switches off a button the preset would draw.
        if not value.strip():
            commands.pop(key, None)
            continue
        commands[key] = _typed_command(where, key, value)
    buttons = _buttons(table.get("buttons", []), where)
    commands.update({b.id: command for b, command in buttons if command is not None})
    return ActionsConfig(commands=commands, buttons=tuple(b for b, _ in buttons), preset=preset)


def _typed_command(where: str, key: str, value: str) -> str:
    """`value` as a command a button may type, or a `ConfigError` saying why not."""
    return _template(where, key, value, TEMPLATE_FIELDS)


def _template(where: str, key: str, value: str, fields: tuple[str, ...]) -> str:
    """`value` as one line naming only `fields`, or a `ConfigError` saying why not."""
    unknown = template_fields(value) - set(fields)
    if unknown:
        raise ConfigError(
            f"{where}: {key} names {{{sorted(unknown)[0]}}}, but a command can only use "
            + ", ".join(f"{{{f}}}" for f in fields)
        )
    if "\n" in value or "\r" in value:
        raise ConfigError(f"{where}: {key} must be one line")
    return value


def _buttons(entries: object, where: str) -> list[tuple[ActionButton, str | None]]:
    """The `[[actions.buttons]]` entries, each with the command it types, or None for a run."""
    if not isinstance(entries, list):
        raise ConfigError(f"{where}: buttons must be a list of [[actions.buttons]] tables")
    taken = {*ACTION_KEYS, "open"}
    buttons: list[tuple[ActionButton, str | None]] = []
    for entry in entries:
        if not isinstance(entry, dict):
            raise ConfigError(f"{where}: each button must be a [[actions.buttons]] table")
        if not _enabled(entry, f"{where} buttons"):
            continue
        values = {}
        for key in ("id", "label", "command", "run", "hint", "when", "confirm"):
            optional = key not in ("id", "label")
            value = entry.get(key, "" if optional else None)
            if not isinstance(value, str) or (not optional and not value.strip()):
                wanted = "a string" if optional else "a non-empty string"
                raise ConfigError(f"{where}: a button's {key} must be {wanted}")
            values[key] = value.strip()
        bid = values["id"]
        # The id names the button's session too, so it obeys the session name rules.
        if not sessions.is_pr_kind(bid):
            raise ConfigError(
                f"{where}: button id {bid!r} must be 1 to 12 lowercase letters, "
                "and not main, work or a board session's name"
            )
        if bid in taken:
            raise ConfigError(f"{where}: button id {bid!r} names another button already")
        taken.add(bid)
        if bool(values["command"]) == bool(values["run"]):
            raise ConfigError(f"{where}: button {bid} needs either a command or a run, not both")
        if values["when"] and values["when"] not in BUTTON_WHEN:
            raise ConfigError(f"{where}: button {bid}'s when must be {' or '.join(BUTTON_WHEN)}")
        if values["when"] == "waiting" and not values["run"]:
            raise ConfigError(f'{where}: button {bid} has when = "waiting", which needs a run')
        for key in ("run", "confirm"):
            _template(where, f"button {bid}'s {key}", values[key], RUN_FIELDS)
        command = (
            _typed_command(where, f"button {bid}", values["command"]) if values["command"] else None
        )
        button = ActionButton(
            bid, values["label"], values["hint"], values["run"], values["when"], values["confirm"]
        )
        buttons.append((button, command))
    return buttons


def _claude(table: object, repo_root: Path, source: Path | None) -> ClaudeConfig:
    where = f"{source or '<config>'} [claude]"
    if table is None:
        return ClaudeConfig()
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")
    command = _agent_command(table, "claude", where)
    mode = table.get("permission_mode")
    if mode is not None and mode not in PERMISSION_MODES:
        raise ConfigError(f"{where}: permission_mode must be one of {', '.join(PERMISSION_MODES)}")
    model = table.get("model")
    if model is not None and (
        not settings.clean_model(model)
        or agents.of_model(settings.clean_model(model)) != agents.CLAUDE
    ):
        raise ConfigError(f"{where}: model {model!r} is not a Claude model the board can launch")
    brief_dir = table.get("brief_dir")
    if brief_dir is not None and (not isinstance(brief_dir, str) or not brief_dir):
        raise ConfigError(f"{where}: brief_dir must name a directory")
    return ClaudeConfig(
        command=command,
        permission_mode=mode,
        model=settings.clean_model(model) if model else None,
        brief_dir=_resolve(brief_dir, repo_root) if brief_dir else None,
    )


def _agent_command(table: dict, default: str, where: str) -> str:
    command = table.get("command", default)
    if not isinstance(command, str) or not command.strip() or "\n" in command:
        raise ConfigError(f"{where}: command must be one line naming {default}")
    return command.strip()


def _codex(table: object, source: Path | None) -> CodexConfig:
    where = f"{source or '<config>'} [codex]"
    if table is None:
        return CodexConfig()
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")
    return CodexConfig(command=_agent_command(table, "codex", where))


def _work(table: object, source: Path | None) -> WorkConfig:
    if table is None:
        return WorkConfig()
    if not isinstance(table, dict):
        raise ConfigError(f"{source or '<config>'} [work] must be a table")
    prefix = table.get("prefix")
    if prefix is not None and (not isinstance(prefix, str) or "\n" in prefix):
        raise ConfigError(f"{source or '<config>'} [work] prefix must be one line of text")
    return WorkConfig(prefix=prefix or None)


def _converge(table: object, source: Path | None) -> ConvergeConfig:
    if table is None:
        return ConvergeConfig()
    if not isinstance(table, dict):
        raise ConfigError(f"{source or '<config>'} [converge] must be a table")
    push = table.get("push", "each-fix")
    if push not in CONVERGE_PUSHES:
        wanted = " or ".join(f'"{p}"' for p in CONVERGE_PUSHES)
        raise ConfigError(f"{source or '<config>'} [converge] push must be {wanted}")
    model = settings.work_model(table.get("model"))
    if "model" in table and not model:
        raise ConfigError(f"{source or '<config>'} [converge] model is unknown")
    where = f"{source or '<config>'} [converge] territories"
    territories = _strings(table.get("territories", []), where)
    if any("/" in name for name in territories):
        raise ConfigError(f"{where} must be top-level directory names, with no slash")
    return ConvergeConfig(push=push, model=model, territories=territories)


def _github(
    table: object,
    gate: GateConfig | None,
    source: Path | None,
    added_steps: int,
    self_review: str | None,
) -> GitHubConfig | None:
    """The `[github]` table. `self_review` is the check an older `[github.self_review]` named."""
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError(f"{source or '<config>'}: [github] must be a table")
    where = f"{source or '<config>'} [github]"

    def names(key: str) -> tuple[str, ...]:
        value = table.get(key, [])
        if not isinstance(value, list) or not all(isinstance(x, str) and x for x in value):
            raise ConfigError(f"{where}: {key} must be a list of names")
        return tuple(value)

    patterns = names("trunk_patterns")
    # The page matches these too, with only `*` and `?`, so a `[` class would read two ways.
    if any("[" in pattern for pattern in patterns):
        raise ConfigError(f"{where}: trunk_patterns take only * and ? as wildcards")
    labelled = gate is not None and bool(gate.labels)
    verdict = table.get("verdict", "artifacts" if labelled else "checks")
    if verdict not in VERDICTS:
        raise ConfigError(
            f"{where}: verdict must be one of {', '.join(VERDICTS)} (got {verdict!r})"
        )
    if verdict == "artifacts" and not labelled:
        raise ConfigError(
            f'{where}: verdict = "artifacts" needs [gate] labels, '
            "the artifacts that make the verdict"
        )
    author = table.get("author")
    if author is not None and (not isinstance(author, str) or not author.strip()):
        raise ConfigError(f'{where}: author must name a GitHub login, such as "@me"')
    required = names("required_checks")
    probe = table.get("probe_seconds", 5.0)
    if isinstance(probe, bool) or not isinstance(probe, (int, float)) or probe < 0:
        raise ConfigError(f"{where}: probe_seconds must be a number of seconds, 0 to turn it off")
    steps = _steps(table.get("steps", []), where, added_steps)
    for step in steps:
        if step.in_verdict:
            continue
        # A converted step has no `in_verdict` in the file, so its errors name `self_review`.
        converted = step.check == self_review
        if verdict != "checks":
            if converted:
                raise ConfigError(f'{where}: self_review applies only under verdict = "checks"')
            raise ConfigError(
                f"{where} steps: {step.name}'s in_verdict = false applies only under "
                'verdict = "checks"'
            )
        if step.check in required:
            if converted:
                raise ConfigError(f"{where}: the self_review check cannot also be a required check")
            raise ConfigError(
                f"{where} steps: {step.name} has in_verdict = false, so its check cannot also be "
                "a required check"
            )
    return GitHubConfig(
        repo=str(_require(table, "repo", where)),
        trunk=str(table.get("trunk", "main")),
        trunk_patterns=patterns,
        author=author.strip() if author else None,
        verdict=verdict,
        required_checks=required,
        required_approvers=names("required_approvers"),
        cache_seconds=int(table.get("cache_seconds", 120)),
        probe_seconds=float(probe),
        stale_days=int(table.get("stale_days", 30)),
        behind_warn=int(table.get("behind_warn", 25)),
        limit=int(table.get("limit", 100)),
        check_noise_seconds=float(table.get("check_noise_seconds", 5.0)),
        review_bot=_review_bot(table.get("review_bot"), where),
        steps=steps,
    )


def _steps(entries: object, where: str, added: int) -> tuple[StepConfig, ...]:
    """The `[[github.steps]]` entries. The limit leaves out the `added` ones no user wrote."""
    if not isinstance(entries, list) or not all(isinstance(e, dict) for e in entries):
        raise ConfigError(f"{where}: steps must be a list of [[github.steps]] tables")
    entries = [entry for entry in entries if _enabled(entry, f"{where} steps")]
    own = len(entries) - added
    if own > MAX_STEPS:
        raise ConfigError(f"{where}: a card has room for {MAX_STEPS} steps, not {own}")
    steps: list[StepConfig] = []
    for entry in entries:
        values = {}
        for key in ("name", "check", "waiting_label", "done_label"):
            required = key in ("name", "check")
            value = entry.get(key, None if required else "")
            if not isinstance(value, str) or (required and not value.strip()) or "\n" in value:
                wanted = "one line of text" if required else "a label name"
                raise ConfigError(f"{where} steps: {key} must be {wanted}")
            values[key] = value.strip()
        if len(values["name"]) > 16:
            raise ConfigError(
                f"{where} steps: name {values['name']!r} is longer than 16 characters"
            )
        if any(s.name.lower() == values["name"].lower() for s in steps) or values[
            "name"
        ].lower() in ("review", "gate", "checks", "merge"):
            raise ConfigError(f"{where} steps: {values['name']!r} names another step already")
        buttons = entry.get("buttons", [])
        if not isinstance(buttons, list) or not all(isinstance(b, str) and b for b in buttons):
            raise ConfigError(
                f"{where} steps: {values['name']}'s buttons must be a list of button ids"
            )
        in_verdict = entry.get("in_verdict", True)
        if not isinstance(in_verdict, bool):
            raise ConfigError(f"{where} steps: {values['name']}'s in_verdict must be true or false")
        # Only the label tells a step its author owes from a check that is merely unfinished.
        if not in_verdict and not values["waiting_label"]:
            raise ConfigError(
                f"{where} steps: {values['name']} has in_verdict = false, "
                "so it needs a waiting_label"
            )
        steps.append(StepConfig(**values, buttons=tuple(buttons), in_verdict=in_verdict))
    return tuple(steps)


def _self_review_as_step(
    table: dict, source: Path | None
) -> tuple[dict, tuple[str, ...], int, str | None]:
    """Returns `table` with an older `[github.self_review]` as a step and a button, and a note.

    The step that already reads the check takes it over. Without one a step is added, and the
    third value counts it. The last value is the check the table named.
    """
    github = table.get("github")
    if not isinstance(github, dict) or "self_review" not in github:
        return table, (), 0, None
    old = github["self_review"]
    where = f"{source or '<config>'} [github]"
    if not isinstance(old, dict):
        raise ConfigError(f"{where}: self_review must be a table")
    values = {}
    for key in ("check", "comment", "waiting_label"):
        value = old.get(key)
        if not isinstance(value, str) or not value.strip() or "\n" in value:
            raise ConfigError(f"{where} self_review: {key} must be one line of text")
        values[key] = value.strip()
    check, comment, label = values["check"], values["comment"], values["waiting_label"]
    actions = table.get("actions", {})
    steps = github.get("steps", [])
    buttons = actions.get("buttons", []) if isinstance(actions, dict) else None
    lists = isinstance(steps, list) and isinstance(buttons, list)
    if not lists or not all(isinstance(entry, dict) for entry in [*steps, *buttons]):
        # `_steps` and `_actions` say what is wrong with them.
        return table, (), 0, check
    own = steps = [s for s in steps if s.get("enabled") is not False]
    buttons = [b for b in buttons if b.get("enabled") is not False]
    by_id = {str(b.get("id")).strip(): b for b in buttons}

    def usable(bid: str) -> bool:
        button = by_id.get(bid)
        return button is None or (bool(button.get("run")) and button.get("when") == "waiting")

    ids = ("selfreviewed", *(f"selfreview{letter}" for letter in string.ascii_lowercase))
    bid = next(i for i in ids if usable(i))
    held = {"waiting_label": label, "in_verdict": False}
    at = next((i for i, s in enumerate(steps) if str(s.get("check")).strip() == check), None)
    if at is None:
        taken = {str(s.get("name")).strip().lower() for s in steps}
        names = itertools.chain(["Self-review"], (f"Self-review {n}" for n in itertools.count(2)))
        name = next(n for n in names if n.lower() not in taken)
        offered = [bid]
        steps = [*steps, {"name": name, "check": check, **held, "buttons": offered}]
    else:
        offered = steps[at].get("buttons", [])
        if isinstance(offered, list) and bid not in offered:
            offered = [*offered, bid]
        steps = [*steps[:at], steps[at] | held | {"buttons": offered}, *steps[at + 1 :]]
    if bid not in by_id:
        # The empty quotes keep a brace in the comment from reading as a template field.
        body = shlex.quote(comment).replace("{", "{''")
        said = "the self-review comment" if template_fields(comment) else comment
        button = {
            "id": bid,
            "label": "Self-reviewed",
            "run": f"gh pr comment {{pr}} --body {body}",
            "when": "waiting",
            "confirm": f"Post {said} on #{{pr}}? It goes out under your GitHub name.",
        }
        buttons = [*buttons, button]
    full = at is None and len(own) >= MAX_STEPS
    room = f". A card has room for {MAX_STEPS} steps, so remove one of yours first" if full else ""
    note = (
        f'[github.self_review] is an older setting. Replace it with waiting_label = "{label}", '
        f"in_verdict = false and buttons = {json.dumps(offered, default=str)} on the "
        f'[[github.steps]] step for "{check}", and an [[actions.buttons]] button with '
        f'id = "{bid}", when = "waiting" and a run that posts "{comment}"{room}'
    )
    changed = {"github": github | {"steps": steps}, "actions": actions | {"buttons": buttons}}
    return table | changed, (note,), int(at is None), check


def _review_bot(table: object, where: str) -> ReviewBotConfig | None:
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError(f"{where}: review_bot must be a table")

    # Converge puts these in shell commands inside single quotes.
    def word(value: object) -> bool:
        return isinstance(value, str) and bool(value.strip()) and not set(value) & {"'", "\n"}

    for key in ("login", "check"):
        if not word(table.get(key)):
            raise ConfigError(f"{where} review_bot: {key} must be one line of text with no quote")
    lists = {}
    for key in ("also", "ci_skip"):
        value = table.get(key, [])
        if not isinstance(value, list) or not all(word(v) for v in value):
            raise ConfigError(f"{where} review_bot: {key} must be a list of names with no quote")
        lists[key] = tuple(v.strip() for v in value)
    request = table.get("request")
    if request is not None and not word(request):
        raise ConfigError(f"{where} review_bot: request must be one line of text with no quote")
    return ReviewBotConfig(
        login=table["login"].strip(),
        check=table["check"].strip(),
        request=request.strip() if request else None,
        **lists,
    )


def _pool(table: object, repo_root: Path, index: int, source: Path | None) -> PoolConfig:
    where = _nth(f"{source or '<config>'} [[pools]]", index, table)
    if not isinstance(table, dict):
        raise ConfigError(f"{where}: must be a table")
    kind = str(_require(table, "kind", where))
    if kind not in ("slots", "leases"):
        raise ConfigError(f"{where}: kind must be 'slots' or 'leases' (got '{kind}')")
    control = table.get("control")
    queue_dir = table.get("queue_dir")
    if queue_dir and kind != "leases":
        raise ConfigError(f"{where}: queue_dir belongs to a leases pool")
    total = _whole(table, "total", 0, where)
    reserve = _whole(table, "reserve", 0, where)
    if kind == "slots" and total < 1:
        raise ConfigError(f"{where}: a slots pool needs total >= 1")
    if reserve < 0 or reserve >= max(total, 1):
        raise ConfigError(f"{where}: reserve must be between 0 and total - 1")
    return PoolConfig(
        kind=kind,
        name=str(_require(table, "name", where)),
        dir=_resolve(str(_require(table, "dir", where)), repo_root),
        total=total,
        reserve=reserve,
        control=_resolve(str(control), repo_root) if control else None,
        control_pool=str(table["control_pool"]) if table.get("control_pool") else None,
        key=str(table.get("key", "key")),
        fields=tuple(str(f) for f in table.get("fields", [])),
        queue_dir=_resolve(str(queue_dir), repo_root) if queue_dir else None,
        queue_fields=tuple(str(f) for f in table.get("queue_fields", [])),
        queue_kind=str(table["queue_kind"]) if table.get("queue_kind") else None,
        # `release_command` is ignored if set. This note can go before publication.
        long_hold_seconds=float(table.get("long_hold_seconds", 1800)),
        typical_samples=_whole(table, "typical_samples", 8, where),
        history_lines=_whole(table, "history_lines", 5000, where),
    )


def _worktrees(table: object, source: Path | None) -> WorktreeConfig | None:
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError("[worktrees] must be a table")
    moved = [
        f"{key} is now [gate] {_WORKTREE_GATE_KEYS[key]}"
        for key in table
        if key in _WORKTREE_GATE_KEYS
    ]
    if moved:
        raise ConfigError(f"{source or '<config>'} [worktrees]: " + ", ".join(moved))
    dirty_check = str(table.get("dirty_check", "background"))
    if dirty_check not in ("background", "off"):
        raise ConfigError("[worktrees] dirty_check must be 'background' or 'off'")
    return WorktreeConfig(
        dirty_check=dirty_check,
        ttl=float(table.get("cache_seconds", 15)),
        dirty_ttl=float(table.get("dirty_cache_seconds", 60)),
    )


# Old `[worktrees]` gate keys and their `[gate]` names. Refused, so the gate is never dropped.
_WORKTREE_GATE_KEYS = {
    "gate_dir": "dir",
    "gates": "labels",
}


def _gate(table: object, repo_root: Path, source: Path | None) -> GateConfig | None:
    where = f"{source or '<config>'} [gate]"
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")

    def text(key: str) -> str | None:
        value = table.get(key)
        if value is None or value == "":
            return None
        if not isinstance(value, str) or "\n" in value:
            raise ConfigError(f"{where}: {key} must be one line of text")
        return value

    def labels(key: str) -> tuple[str, ...]:
        value = table.get(key, [])
        if not isinstance(value, list) or not all(isinstance(x, str) for x in value):
            raise ConfigError(f"{where}: {key} must be a list of labels")
        return tuple(value)

    def code(key: str) -> int | None:
        value = table.get(key)
        if value is None:
            return None
        if isinstance(value, bool) or not isinstance(value, int) or not 1 <= value <= 255:
            raise ConfigError(f"{where}: {key} must be an exit code from 1 to 255")
        return value

    # `copy_command` and `verify_command` are ignored if set. This note can go before publication.
    tier_script = text("tier_script")
    return GateConfig(
        run=text("run"),
        dir=text("dir") or ".gate-runs",
        labels=labels("labels"),
        tier_script=_resolve(tier_script, repo_root) if tier_script else None,
        tiered_labels=labels("tiered_labels"),
        push_subset_label=text("push_subset_label"),
        blocked_exit=code("blocked_exit"),
        superseded_exit=code("superseded_exit"),
    )


def _appruns(table: object, repo_root: Path, name: str) -> AppRunConfig | None:
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError("[appruns] must be a table")
    moved = [key for key in table if key in ("platforms", "labels", "preferred")]
    if moved:
        raise ConfigError(
            f"[appruns] {', '.join(moved)} moved into [appruns.lanes.<id>], one table per "
            "lane with its label, platform, devices and preferred device"
        )
    runner = _resolve(str(table["runner"]), repo_root) if table.get("runner") else None
    lanes = table.get("lanes")
    if not isinstance(lanes, dict) or not lanes:
        raise ConfigError("[appruns] needs at least one lane, as [appruns.lanes.<id>]")
    parsed = tuple(_apprun_lane(lane_id, entry, runner) for lane_id, entry in lanes.items())
    if sum(lane.default for lane in parsed) > 1:
        raise ConfigError("[appruns] only one lane can be the default")
    if table.get("dir"):
        directory = _resolve(str(table["dir"]), repo_root)
    else:
        # Private to this user and named for the board, as its cache is.
        try:
            directory = cache.cache_dir(name) / "app-runs"
        except OSError as exc:
            raise ConfigError(f"[appruns] has no dir, and the default is unusable: {exc}") from exc
    return AppRunConfig(
        lanes=parsed,
        dir=directory,
        ttl=float(table.get("ttl", 3.0)),
        runner=runner,
    )


def _apprun_lane(lane_id: str, table: object, runner: Path | None) -> AppRunLane:
    where = f"[appruns.lanes.{lane_id}]"
    if not LANE_ID_RE.fullmatch(lane_id):
        raise ConfigError(f"{where}: a lane id is lowercase letters, digits and hyphens")
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")

    def text(key: str, default: str | None = None) -> str | None:
        value = table.get(key, default)
        if value is not None and (not isinstance(value, str) or not value):
            raise ConfigError(f"{where} {key} must be a string")
        return value

    def flag(key: str) -> bool:
        value = table.get(key, False)
        if not isinstance(value, bool):
            raise ConfigError(f"{where} {key} must be true or false")
        return value

    devices = table.get("devices", [])
    if not isinstance(devices, list):
        raise ConfigError(f"{where} devices must be a list of tables")
    parsed = [
        _apprun_device(entry, _nth(f"{where} devices", i, entry, "id"))
        for i, entry in enumerate(devices)
    ]
    listed = tuple(device for device in parsed if device is not None)
    if len({device.id for device in listed}) != len(listed):
        raise ConfigError(f"{where} devices names two devices the same")
    source = text("source", "runner" if runner is not None and not listed else None)
    if source is not None and source not in DEVICE_SOURCES:
        raise ConfigError(f"{where} source must be one of {', '.join(DEVICE_SOURCES)}")
    if source == "runner" and runner is None:
        raise ConfigError(f"{where} reads its devices from the runner, but [appruns] has no runner")
    lane = AppRunLane(
        id=lane_id,
        label=text("label", lane_id),
        platform=text("platform", lane_id),
        source=source,
        devices=listed,
        pr_labels=_strings(table.get("pr_labels", []), f"{where} pr_labels"),
        default=flag("default"),
        pair=flag("pair"),
        preferred=text("preferred"),
        hide_avd_prefixes=_strings(
            table.get("hide_avd_prefixes", []), f"{where} hide_avd_prefixes"
        ),
        empty_log_note=text("empty_log_note"),
    )
    if (lane.pair or lane.hide_avd_prefixes) and lane.source != "adb":
        raise ConfigError(f'{where} pair and hide_avd_prefixes need source = "adb"')
    return lane


def _apprun_device(table: object, where: str) -> AppRunDevice | None:
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")
    if not _enabled(table, where):
        return None
    device_id = table.get("id")
    if not isinstance(device_id, str) or not DEVICE_ID_RE.fullmatch(device_id):
        raise ConfigError(f"{where} id must be 1 to 64 letters, digits or . _ : -")
    name = table.get("name", device_id)
    devicectl = table.get("devicectl")
    virtual = table.get("virtual", False)
    if not isinstance(name, str) or not name:
        raise ConfigError(f"{where} name must be a string")
    if devicectl is not None and (not isinstance(devicectl, str) or not devicectl):
        raise ConfigError(f"{where} devicectl must name the device as devicectl lists it")
    if not isinstance(virtual, bool):
        raise ConfigError(f"{where} virtual must be true or false")
    return AppRunDevice(id=device_id, name=name, virtual=virtual, devicectl=devicectl)


# Keys of `[accounts]` that set up the external account tool of older boards.
OLD_ACCOUNT_KEYS = ("command", "switch_at", "ttl")


def _accounts(table: object, source: Path | None) -> AccountsConfig:
    """Returns `[accounts]`, which is on unless it says `enabled = false`."""
    if table is None:
        return AccountsConfig()
    if not isinstance(table, dict):
        raise ConfigError("[accounts] must be a table")
    return AccountsConfig(
        enabled=_switched(table, "accounts", source) is not None,
        ignored=tuple(key for key in OLD_ACCOUNT_KEYS if key in table),
    )


CI_RED_SCRIPT = str(Path(__file__).with_name("ci_red.py"))

# A name `session_env` may set: a shell variable, since it goes on a launch line.
ENV_NAME_RE = re.compile(r"[A-Za-z_][A-Za-z0-9_]*")


def _trunk_red(table: object, source: Path | None) -> TrunkRedConfig | None:
    where = f"{source or '<config>'} [trunk_red]"
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")
    builtin = "script" not in table
    script = table.get("script", CI_RED_SCRIPT)
    if not isinstance(script, str) or not script:
        raise ConfigError(
            f"{where}: script must name the record's script that answers `list --json`"
        )
    env = table.get("session_env", {})
    if not isinstance(env, dict) or not all(
        ENV_NAME_RE.fullmatch(name) and isinstance(value, str) for name, value in env.items()
    ):
        raise ConfigError(f'{where}: session_env must be a table of NAME = "value"')
    return TrunkRedConfig(
        script=script,
        lead=bool(table.get("lead", False)),
        ttl=float(table.get("ttl", 60.0 if builtin else 15.0)),
        session_env=tuple(env.items()),
    )


def _coordinator(table: object) -> CoordinatorConfig | None:
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError("[coordinator] must be a table")
    model = table.get("model")
    if model is not None and (not isinstance(model, str) or not model):
        raise ConfigError("[coordinator] model must name a model")
    merge = table.get("merge", False)
    if not isinstance(merge, bool):
        raise ConfigError("[coordinator] merge must be true or false")
    numbers = {}
    for key, default in (
        ("every_minutes", 30.0),
        ("heartbeat_minutes", 120.0),
        ("health_every_minutes", 60.0),
        ("swap_alarm_gb", 16.0),
        ("disk_alarm_gb", 50.0),
        ("fresh_above_tokens", 100_000.0),
        ("fresh_when_idle_tokens", 80_000.0),
    ):
        try:
            numbers[key] = float(table.get(key, default))
        except (TypeError, ValueError) as exc:
            raise ConfigError(f"[coordinator] {key} must be a number") from exc
        if numbers[key] <= 0:
            raise ConfigError(f"[coordinator] {key} must be above zero")
    if numbers["heartbeat_minutes"] < numbers["every_minutes"]:
        raise ConfigError("[coordinator] needs every_minutes <= heartbeat_minutes")
    return CoordinatorConfig(model=model, merge=merge, **numbers)


def _processes(table: object) -> ProcessConfig | None:
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError("[processes] must be a table")
    patterns = table.get("patterns")
    if patterns is None:
        base = DEFAULT_PATTERNS
    elif isinstance(patterns, list) and all(isinstance(x, str) for x in patterns):
        base = tuple(patterns)
    else:
        raise ConfigError("[processes] patterns must be a list of strings")
    extra = table.get("extra_patterns", [])
    if not isinstance(extra, list) or not all(isinstance(x, str) for x in extra):
        raise ConfigError("[processes] extra_patterns must be a list of strings")
    daemon_patterns = table.get("daemon_patterns")
    if daemon_patterns is None:
        daemons = DEFAULT_DAEMON_PATTERNS
    elif isinstance(daemon_patterns, list) and all(isinstance(x, str) for x in daemon_patterns):
        daemons = tuple(daemon_patterns)
    else:
        raise ConfigError("[processes] daemon_patterns must be a list of strings")
    moved = [key for key in table if key in ("studio_app_marker", "xcode_app_marker")]
    if moved:
        raise ConfigError(
            f"[processes] {' and '.join(moved)} moved to [[processes.interactive_apps]], "
            "one entry per app with its name and match patterns"
        )
    markers = table.get("gradle_markers", list(ProcessConfig.gradle_markers))
    if not isinstance(markers, list) or not all(isinstance(x, str) and x for x in markers):
        raise ConfigError("[processes] gradle_markers must be a list of strings")
    return ProcessConfig(
        ttl=float(table.get("cache_seconds", 10)),
        patterns=base + tuple(extra),
        extra_patterns=tuple(extra),
        alert_unslotted=_whole(table, "alert_unslotted", 3, "[processes]"),
        top=_whole(table, "top", 8, "[processes]"),
        wedge_cpu_percent=float(table.get("wedge_cpu_percent", 1.0)),
        alarm_load_per_core=float(table.get("alarm_load_per_core", 4.0)),
        alarm_cpu_percent=float(table.get("alarm_cpu_percent", 400.0)),
        alarm_rss_gb=float(table.get("alarm_rss_gb", 8.0)),
        alarm_pressure_level=_whole(table, "alarm_pressure_level", 4, "[processes]"),
        active_cpu_percent=float(table.get("active_cpu_percent", 5.0)),
        young_seconds=float(table.get("young_seconds", 180)),
        remnant_idle_seconds=float(table.get("remnant_idle_seconds", 600)),
        daemon_patterns=daemons,
        agent_process=str(table.get("agent_process", "claude")),
        gradle_markers=tuple(m.lower() for m in markers),
        interactive_apps=_interactive_apps(table.get("interactive_apps", [])),
        terminal_markers=tuple(str(m) for m in table["terminal_markers"])
        if isinstance(table.get("terminal_markers"), list)
        else ProcessConfig.terminal_markers,
    )


def _strings(value: object, where: str, *, required: bool = False) -> tuple[str, ...]:
    """A list of non-empty strings, or a ConfigError naming `where`."""
    if not isinstance(value, list) or not all(isinstance(x, str) and x for x in value):
        raise ConfigError(f"{where} must be a list of strings")
    if required and not value:
        raise ConfigError(f"{where} must name at least one")
    return tuple(value)


def _interactive_apps(entries: object) -> tuple[InteractiveApp, ...]:
    if not isinstance(entries, list):
        raise ConfigError("[[processes.interactive_apps]] must be a list of tables")
    apps = []
    for i, entry in enumerate(entries):
        where = _nth("[[processes.interactive_apps]]", i, entry)
        if not isinstance(entry, dict):
            raise ConfigError(f"{where} must be a table")
        if not _enabled(entry, where):
            continue
        name = entry.get("name")
        # "terminal" is the kind a build from a terminal is reported under.
        if not isinstance(name, str) or not name or name == "terminal":
            raise ConfigError(f"{where} needs a name, other than 'terminal'")
        label = entry.get("label", f"{name} build")
        if not isinstance(label, str) or not label:
            raise ConfigError(f"{where} label must be a string")
        apps.append(
            InteractiveApp(
                name=name,
                match=_strings(entry.get("match"), f"{where} match", required=True),
                label=label,
                services=_strings(entry.get("services", []), f"{where} services"),
            )
        )
    if len({app.name for app in apps}) != len(apps):
        raise ConfigError("[[processes.interactive_apps]] names two apps the same")
    return tuple(apps)


def too_large(path: Path) -> ConfigError:
    """Returns the error for a config at `path` that is too large to show."""
    return ConfigError(f"{path} is too large to show. Run `pullman` in {path.parent} instead")


def untrusted_bytes(path: Path) -> bytes | None:
    """Returns the bytes of a config a repo brings, empty when it is missing or unreadable.

    Returns None for one that is not safe to parse. In some Python versions the memory `tomllib`
    takes grows with the square of the parts in a dotted key, so a small file can exhaust it.
    """
    data = agents.config_bytes(path)
    if data is None or len(data) > UNTRUSTED_MAX:
        return None
    if any(line.count(b".") > UNTRUSTED_LINE_DOTS for line in data.splitlines()):
        return None
    return data


def settings_in(path: Path) -> list[dict[str, str]]:
    """Returns every setting in the file at `path`, each with its `name` and value as `note`.

    Raises `ConfigError` when the file cannot be shown.
    """

    # JSON spells out line breaks and invisible characters, which could hide a command.
    def rows(value: object, where: str) -> Iterator[dict[str, str]]:
        entries: list = []
        if isinstance(value, dict):
            entries = [
                (key if re.fullmatch(r"[A-Za-z0-9_-]+", key) else json.dumps(key), inner)
                for key, inner in value.items()
            ]
        elif isinstance(value, list) and any(isinstance(entry, dict) for entry in value):
            entries = list(enumerate(value, 1))
        for name, inner in entries:
            # Before the longer name is built, since every setting below repeats it.
            if len(where) + len(str(name)) > SETTINGS_MAX:
                raise too_large(path)
            yield from rows(inner, f"{where}.{name}" if where else str(name))
        if not entries:
            yield {"name": where, "note": json.dumps(value, default=str)}

    raw = untrusted_bytes(path)
    if raw is None:
        raise too_large(path)
    found, size = [], 0
    try:
        for row in rows(_decode(raw, path), ""):
            size += len(json.dumps(row)) + len(", ")
            if size > SETTINGS_MAX:
                raise too_large(path)
            found.append(row)
    except RecursionError as exc:
        raise ConfigError(f"{path} nests its settings too deeply to show") from exc
    except ValueError as exc:  # a hex number with too many digits to write as a decimal
        raise ConfigError(f"{path}: {exc}") from exc
    return found


def _command(table: dict, where: str) -> tuple[str, ...]:
    """A table's `command`: a non-empty argv list, each word with `$VAR` and `~` expanded."""
    command = _require(table, "command", where)
    if not isinstance(command, list) or not command or not all(isinstance(c, str) for c in command):
        raise ConfigError(f"{where}: command must be a non-empty list of strings")
    return tuple(_expand(c) for c in command)


def _review(table: object, github: GitHubConfig | None, source: Path | None) -> ReviewConfig | None:
    where = f"{source or '<config>'} [review]"
    if table is None:
        return None
    if not isinstance(table, dict):
        raise ConfigError(f"{where} must be a table")
    if github is None:
        raise ConfigError(f"{where} needs [github], which reads the pull requests it names")
    return ReviewConfig(command=_command(table, where), ttl=float(table.get("ttl", 300)))


def _exec_provider(table: object, index: int, source: Path | None) -> ExecProviderConfig:
    where = _nth(f"{source or '<config>'} [[providers]]", index, table)
    if not isinstance(table, dict):
        raise ConfigError(f"{where}: must be a table")
    return ExecProviderConfig(
        name=str(_require(table, "name", where)),
        command=_command(table, where),
        ttl=float(table.get("ttl", 300)),
        title=str(table["title"]) if table.get("title") else None,
    )
