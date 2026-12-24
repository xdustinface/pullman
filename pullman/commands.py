"""The `pullman` subcommands, all but `setup`: `init`, `doctor`, `context`, `locate`, `open`,
`stop`, `restart`, `request`, `stamp`, `accounts` and `app`.

Each finds the board the way serving it does, from the same config and state directory.
"""

from __future__ import annotations

import argparse
import fnmatch
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
import urllib.error
import urllib.request
import webbrowser
from pathlib import Path
from urllib.parse import parse_qs, urlsplit

from . import (
    backends,
    checkouts,
    config,
    converge,
    conversations,
    desktop,
    features,
    hosting,
    merge_check,
    platforms,
    server,
    sessions,
    settings,
    stamp,
    state,
    todos,
)
from .accounts import PROVIDERS
from .accounts import command as accounts_command

# `cli` serves `setup` itself, since it is the one command that runs a server.
SETUP = "setup"
NAMES = (
    SETUP,
    "init",
    "doctor",
    "context",
    "merge-check",
    "locate",
    "open",
    "stop",
    "restart",
    "request",
    "stamp",
    "accounts",
    *PROVIDERS,
    "app",
    "host",
    "lane",
)

# How long `stop` waits for the board to let go of its lock.
STOP_WAIT_SECONDS = 10.0
# How long `restart` waits for a board to ask, and for it to come back.
RESTART_WAIT_SECONDS = 60.0
# How long a board that is mid-restart may hold no lock before it counts as not running.
RESTART_GAP_SECONDS = 5.0

MODE_HINTS = {
    "default": "asks before editing files or running commands",
    "acceptEdits": "edits files without asking, asks before commands",
    "plan": "reads and plans, changes nothing",
    "auto": "lets Claude decide which actions to ask about",
    "dontAsk": "never asks, refuses anything not allowed in advance",
    "bypassPermissions": "never asks, runs everything",
}
DEFAULT_MODE = "default"

# What `request` can ask the board to start in a pull request's session.
REQUEST_ACTIONS = ("converge",)
# `request` exits with these when it chose not to ask, or found no board to ask.
SKIPPED = 3
NO_BOARD = 4
# Set in every session a board starts, naming that board's state directory.
STATE_DIR_ENV = "PULLMAN_STATE_DIR"
# Below both, a pull request is the reader's own call rather than a converge.
SMALL_LINES = 20
SMALL_FILES = 3
# Paths that leave a diff documentation only. A renamed file counts when both its paths match.
DOC_PATTERNS = ("*.md", "*.mdx", "*.rst", "docs/*", "*/docs/*", "LICENSE*")
REQUEST_TIMEOUT_SECONDS = 60.0

# The Claude Code plugin in the repo's `plugin/`, and where Claude Code records the
# plugins it installed, under the home directory.
PLUGIN = "pullman"
INSTALLED_PLUGINS = Path(".claude") / "plugins" / "installed_plugins.json"
# The New-work prefix `pullman init` writes beside the plugin's preset: the plugin's
# skill that takes a task to an open pull request.
PLUGIN_WORK_PREFIX = "/pullman:pr "
# Install scopes that hold for one project only, named by an entry's `projectPath`.
PROJECT_SCOPES = ("project", "local")


def add_config_args(parser: argparse.ArgumentParser) -> None:
    """Adds `--config` and `--state-dir`, which pick the board as serving it would."""
    parser.add_argument(
        "--config",
        help="path to a config file (default: $PULLMAN_CONFIG, then .pullman.toml at the repo "
        "root, then ~/.config/pullman/<repo>.toml). A personal ~/.config/pullman/<name>.toml "
        "is merged over a project file or this one. In a board's session, context, doctor and "
        "merge-check read the config that board was started with before $PULLMAN_CONFIG, unless "
        "--state-dir is given",
    )
    parser.add_argument(
        "--state-dir",
        help="where the board keeps saved prompts, conversation ids, verdicts and gate "
        "logs (default: [state] dir in the config, else ~/.local/state/pullman/<name>)",
    )


def state_dir_of(cfg: config.BoardConfig, override: str | None) -> Path:
    """Returns the state directory a board run with `--state-dir override` uses."""
    return Path(os.path.expanduser(override)) if override else cfg.state_dir


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="pullman")
    sub = parser.add_subparsers(dest="command", required=True)

    init = sub.add_parser("init", help="write a config for this repo")
    init.add_argument(
        "--personal",
        action="store_true",
        help="write ~/.config/pullman/<repo>.toml instead of .pullman.toml in the repo",
    )
    init.add_argument("--yes", action="store_true", help="take every default without asking")
    init.add_argument(
        "--permission-mode",
        choices=config.PERMISSION_MODES,
        help=f"how Claude sessions ask before acting (default: {DEFAULT_MODE})",
    )
    init.add_argument(
        "--force", action="store_true", help="write even when a config already exists"
    )

    doctor = sub.add_parser("doctor", help="say which features are on, off or broken")
    add_config_args(doctor)
    doctor.add_argument("--json", action="store_true", help="print the report as JSON")

    context = sub.add_parser("context", help="print what the config says about this repo")
    add_config_args(context)
    context.add_argument("--json", action="store_true", help="print it as JSON")

    merge = sub.add_parser("merge-check", help="check the live merge requirements for a PR head")
    add_config_args(merge)
    merge.add_argument("--repo", required=True, help="expected GitHub owner/repository")
    merge.add_argument("--pr", required=True, help="pull request number")
    merge.add_argument("--head", required=True, help="full expected head SHA")
    merge.add_argument("--json", action="store_true", help="print the result as JSON")

    for name, text in (
        ("locate", "print the running board's URL"),
        ("open", "open the running board in the browser"),
        ("stop", "stop the running board"),
    ):
        command = sub.add_parser(name, help=text)
        add_config_args(command)
        if name == "locate":
            command.add_argument("--json", action="store_true", help="print board.lock as JSON")

    restart = sub.add_parser(
        "restart", help="restart the running board in place, on its own code or a worktree's"
    )
    add_config_args(restart)
    restart.add_argument(
        "--from",
        dest="from_dir",
        help="a worktree of this repo holding the Pullman to run (default: the code the "
        "board was launched with)",
    )

    request = sub.add_parser(
        "request", help="ask the running board to start a pull request's session"
    )
    request.add_argument("action", choices=REQUEST_ACTIONS, help="what to start")
    add_config_args(request)
    request.add_argument("--pr", required=True, help="the pull request's number")
    request.add_argument(
        "--model", help="model for this converge, such as codex or antigravity:neon"
    )
    request.add_argument("--root", help="the pull request's worktree (default: this directory)")
    request.add_argument("--base", help="what it merges into (default: read from the pull request)")
    request.add_argument(
        "--max-lines",
        type=int,
        default=SMALL_LINES,
        help=f"lines changed at or below which it is left to you (default: {SMALL_LINES})",
    )
    request.add_argument(
        "--max-files",
        type=int,
        default=SMALL_FILES,
        help=f"files touched at or below which it is left to you (default: {SMALL_FILES})",
    )
    request.add_argument(
        "--force", action="store_true", help="start it even for a draft or a small diff"
    )
    request.add_argument("--dry-run", action="store_true", help="decide and report, post nothing")
    stamp.add_parser(sub)
    accounts_command.add_parser(sub)
    desktop.add_parser(sub)
    hosting.add_parser(sub)
    return parser


def main(argv: list[str]) -> int:
    # Before argparse, which would take the agent's own flags for Pullman's.
    if argv and argv[0] in PROVIDERS:
        return accounts_command.run_agent(argv[0], argv[1:])
    # `pullman-lane` reads its own arguments, which include the command it runs.
    if argv and argv[0] == "lane":
        return hosting.run_lane(argv[1:])
    args = build_parser().parse_args(argv)
    return {
        "init": init,
        "doctor": doctor,
        "context": context,
        "merge-check": check_merge,
        "locate": locate,
        "open": open_board,
        "stop": stop,
        "restart": restart_board,
        "request": request,
        "stamp": stamp.run,
        "accounts": accounts_command.run,
        "app": desktop.run,
        "host": hosting.run,
    }[args.command](args)


def _say(message: str) -> None:
    print(f"pullman: {message}", file=sys.stderr)


def _output(argv: list[str], cwd: Path) -> str | None:
    """Returns the command's stdout, or None when it cannot run or fails."""
    # Every `gh` call here asks about the repo at `cwd`, which a caller's `GH_REPO` would override.
    env = {k: v for k, v in os.environ.items() if k != "GH_REPO"}
    try:
        proc = subprocess.run(  # noqa: S603 - a fixed argv
            argv, cwd=cwd, env=env, capture_output=True, text=True, timeout=30, check=False
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


# -- init ---------------------------------------------------------------------


def init(args: argparse.Namespace) -> int:
    cwd = Path.cwd().resolve()
    root = config.git_root(cwd)
    if not (root / ".git").exists():
        _say(f"{cwd} is not inside a git checkout, so there is no repo to configure")
        return 2
    main = todos.main_checkout(root).resolve()
    if args.personal:
        target = Path(os.path.expanduser(config.USER_CONFIG_DIR)) / f"{main.name}.toml"
    else:
        target = main / config.DEFAULT_FILENAME
    if target.exists() and not args.force:
        _say(f"{target} already exists. Pass --force to overwrite it.")
        return 1
    current = config_read(cwd)
    if current is not None and current.resolve() != target.resolve() and not args.force:
        _say(f"a board started here already reads {current}. Pass --force to write {target}.")
        return 1

    repo, trunk = github_of(main)
    name = board_name(repo.split("/")[1] if repo else main.name)
    mode = args.permission_mode or (
        DEFAULT_MODE if args.yes or not sys.stdin.isatty() else _ask_mode()
    )
    plugin = plugin_installed(main)
    text = config_text(name, repo, trunk, mode, plugin is True)
    try:
        config.parse(text.encode(), target, cwd, repo=main if args.personal else None)
    except config.ConfigError as exc:
        _say(f"the config it would write does not load: {exc}")
        return 2
    try:
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_text(text)
    except OSError as exc:
        _say(f"cannot write {target}: {exc}")
        return 2

    print(f"pullman: wrote {target}")
    if repo is None:
        print("pullman: found no GitHub repo, so [github] is left commented out")
    read = config_read(cwd)
    if read is None:
        print(f"pullman: a board started in {cwd} does not find it until it is committed")
    elif read.resolve() != target.resolve():
        print(f"pullman: a board started here reads {read} first")
    if plugin is True:
        print(
            "pullman: the Claude Code plugin is installed, so [actions] uses "
            f'preset = "{config.PLUGIN_PRESET}" and [work] uses prefix = "{PLUGIN_WORK_PREFIX}"'
        )
    else:
        why = "is not installed" if plugin is False else "may not be installed"
        print(f"pullman: the Claude Code plugin {why}, so no PR buttons are set")
        print(f"pullman: to use it, run {_plugin_install()}, then set {_PRESET_LINE}")
    print("pullman: run `pullman doctor` to check it, then `pullman` to start the board")
    return 0


def config_read(cwd: Path) -> Path | None:
    """Returns the config file a board started in `cwd` reads, or None when there is none."""
    return next((p for p, _ in config.candidate_paths(None, cwd) if p.is_file()), None)


def github_of(main: Path) -> tuple[str | None, str]:
    """Returns the repo as `owner/name` and its default branch, from `gh` or the remote."""
    raw = _output(["gh", "repo", "view", "--json", "nameWithOwner,defaultBranchRef"], main)
    if raw:
        try:
            data = json.loads(raw)
            repo = str(data["nameWithOwner"])
            return repo, str((data.get("defaultBranchRef") or {}).get("name") or "main")
        except (ValueError, KeyError, TypeError):
            pass
    url = _output(["git", "remote", "get-url", "origin"], main) or ""
    match = checkouts.GITHUB_REMOTE_RE.search(url)
    if match is None:
        return None, "main"
    head = _output(["git", "symbolic-ref", "--short", "refs/remotes/origin/HEAD"], main) or ""
    trunk = head.removeprefix("origin/") or "main"
    return f"{match.group(1)}/{match.group(2)}", trunk


def board_name(source: str) -> str:
    """Returns `source` as a board name: lowercase, with hyphens for anything else."""
    name = re.sub(r"[^a-z0-9-]+", "-", source.lower()).strip("-")[:32].strip("-")
    return name if sessions.BOARD_NAME_RE.fullmatch(name) else "board"


def _ask_mode() -> str:
    print("How should Claude sessions the board starts ask before acting?")
    for i, mode in enumerate(config.PERMISSION_MODES, 1):
        print(f"  {i}) {mode:<18} {MODE_HINTS[mode]}")
    while True:
        try:
            answer = input(f"Permission mode [{DEFAULT_MODE}]: ").strip()
        except EOFError:
            print()
            return DEFAULT_MODE
        if not answer:
            return DEFAULT_MODE
        if answer.isdigit() and 1 <= int(answer) <= len(config.PERMISSION_MODES):
            return config.PERMISSION_MODES[int(answer) - 1]
        if answer in config.PERMISSION_MODES:
            return answer
        print(f"  Pick a number from 1 to {len(config.PERMISSION_MODES)}, or a mode's name.")


def config_text(name: str, repo: str | None, trunk: str, mode: str, plugin: bool) -> str:
    if repo is None:
        github = (
            "# Add the repo to show its pull requests and the merge queue.\n"
            f'# [github]\n# repo = "owner/name"\n# trunk = "{trunk}"\n'
        )
    else:
        github = f'[github]\nrepo = "{repo}"\ntrunk = "{trunk}"\n'
    preset = config.PLUGIN_PRESET
    actions = (
        "\n# The PR buttons and new work type the plugin's skills.\n"
        f'[actions]\npreset = "{preset}"\n'
        f'\n[work]\nprefix = "{PLUGIN_WORK_PREFIX}"\n'
    )
    return (
        "# Every other key, with its default and what it turns on, is in\n"
        "# board.example.toml in the pullman package.\n"
        f'name = "{name}"\n\n'
        f"{github}\n"
        "[claude]\n"
        f"# One of: {', '.join(config.PERMISSION_MODES)}.\n"
        f'permission_mode = "{mode}"\n'
        f"{actions if plugin else ''}"
    )


def plugin_installed(root: Path) -> bool | None:
    """Whether Claude Code has the Pullman plugin for sessions in `root`, or None when unknown.

    `claude plugin list --json` answers first, because it also knows whether the plugin
    is enabled. Without it, Claude Code's record of installed plugins answers.
    """
    listed = _json_output(["claude", "plugin", "list", "--json"], root)
    if isinstance(listed, list):
        return any(
            _plugin_for(entry, root) and entry.get("enabled") is not False
            for entry in listed
            if isinstance(entry, dict)
        )
    try:
        plugins = json.loads((Path.home() / INSTALLED_PLUGINS).read_text())["plugins"]
    except (OSError, ValueError, KeyError, TypeError):
        return None
    if not isinstance(plugins, dict):
        return None
    return any(
        _plugin_for({**entry, "id": pid}, root)
        for pid, entries in plugins.items()
        if isinstance(entries, list)
        for entry in entries
        if isinstance(entry, dict)
    )


_PRESET_LINE = (
    f'preset = "{config.PLUGIN_PRESET}" under [actions] '
    f'and prefix = "{PLUGIN_WORK_PREFIX}" under [work]'
)


def _plugin_install() -> str:
    """The commands that install the plugin, from this clone when Pullman runs from one."""
    clone = Path(__file__).resolve().parent.parent
    marketplace = clone / ".claude-plugin" / "marketplace.json"
    source = str(clone) if marketplace.is_file() else "<a Pullman clone>"
    return f"`claude plugin marketplace add {source}` and `claude plugin install {PLUGIN}@{PLUGIN}`"


def _plugin_for(entry: dict, root: Path) -> bool:
    """Whether an installed-plugin entry is the Pullman plugin and holds for `root`."""
    if str(entry.get("id", "")).split("@")[0] != PLUGIN:
        return False
    if entry.get("scope") not in PROJECT_SCOPES:
        return True
    project = entry.get("projectPath")
    return isinstance(project, str) and Path(project).resolve() == root.resolve()


# -- doctor -------------------------------------------------------------------

# Shell words that run nothing of their own, so a gate command starting with one is not checked.
SHELL_WORDS = frozenset({"cd", "exec", "eval", "source", ".", "if", "for", "while", "!"})


def doctor(args: argparse.Namespace) -> int:
    try:
        cfg = _load_config(args)
    except config.ConfigError as exc:
        if args.json:
            print(json.dumps({"config": None, "ok": False, "error": str(exc)}, indent=2))
        else:
            _say(str(exc))
        return 1

    def check(name: str, problem: str | None, detail: str = "") -> dict:
        status = "broken" if problem else "on"
        return {"name": name, "state": status, "detail": problem or detail}

    zmx = backends.current().available()
    checks = [
        check("git", _program_problem("git")),
        {
            "name": "terminal_view",
            "state": "on" if zmx else "off",
            "detail": "zmx" if zmx else backends.NO_ZMX,
        },
        check(
            "claude",
            _command_problem(cfg.claude.command),
            f"permission mode {_mode_text(cfg.claude.permission_mode)}",
        ),
    ]
    cleanup = conversations.default_cleanup_days()
    checks.append(
        {
            "name": "conversations",
            "state": "off" if cleanup else "on",
            "detail": f"Claude Code deletes conversations not used for {cleanup} days. "
            "Set cleanupPeriodDays in ~/.claude/settings.json to keep them"
            if cleanup
            else "kept as Claude Code's own settings say",
        }
    )
    checks.append(_plugin_check(cfg))
    # A custom command need not read the gate or the review bot.
    if cfg.actions.command("converge") in converge.COMMANDS:
        checks.append(_converge_check(cfg))
    cannot = desktop.build_problem()
    checks.append(
        {"name": "app", "state": "off" if cannot else "on", "detail": cannot or "can be built"}
    )
    cannot = hosting.problem()
    checks.append(
        {"name": "host", "state": "off" if cannot else "on", "detail": cannot or "can be built"}
    )
    checks.append(_config_check(cfg))
    checks.append(_machine_check(cfg))
    problems = _problems(cfg)
    details = {
        "github": ". ".join((f"{cfg.github.repo} on {cfg.trunk}", *cfg.notes))
        if cfg.github
        else "",
        "accounts": f"unused keys under [accounts]: {', '.join(cfg.accounts.ignored)}"
        if cfg.accounts.ignored
        else "",
    }
    for name, on in features.of(cfg).items():
        if on:
            detail = details.get(name, "")
            checks.append(check(name, problems.get(name), detail))
        else:
            detail = details.get(name) or "not configured"
            checks.append({"name": name, "state": "off", "detail": detail})
    ok = all(c["state"] != "broken" for c in checks)
    state_dir = state_dir_of(cfg, args.state_dir)

    if args.json:
        report = {
            "config": str(cfg.source) if cfg.source else None,
            "sources": [str(path) for path in cfg.sources],
            "name": cfg.name,
            "repo_root": str(cfg.repo_root),
            "state_dir": str(state_dir),
            "permission_mode": cfg.claude.permission_mode,
            "ok": ok,
            "checks": checks,
        }
        print(json.dumps(report, indent=2))
    else:
        for i, path in enumerate(cfg.sources):
            print(f"{'config' if i == 0 else 'overlay':<10} {path}")
        print(f"board      {cfg.name}, state in {state_dir}")
        for check in checks:
            line = f"{check['state']:<7}  {check['name']:<14} {check['detail']}"
            print(line.rstrip())
    return 0 if ok else 1


def _config_check(cfg: config.BoardConfig) -> dict:
    """The doctor's line for what `unused_keys` finds. That breaks nothing, so it is always on."""
    unused = [f"Unused keys in {p}: {', '.join(keys)}" for p, keys in config.unused_keys(cfg)]
    return {"name": "config", "state": "on", "detail": ". ".join(unused) or "every key is known"}


def _machine_check(cfg: config.BoardConfig) -> dict:
    """The doctor's line for `machine.toml`, which the host reads the machine by."""
    try:
        machine = config.load_machine()
    except config.ConfigError as exc:
        return {"name": "machine", "state": "broken", "detail": str(exc)}
    if machine is None or not (machine.pools or machine.processes):
        why = f"no {config.machine_path()}" if machine is None else "it lists no pools or processes"
        detail = f"{why}, so under a host each repo still shows its own board's lanes and builds"
        return {"name": "machine", "state": "off", "detail": detail}
    pools = ", ".join(f"{p.name} ({p.kind})" for p in machine.pools) or "no pools"
    outside = "builds outside the lanes" if machine.processes else "no process reporting"
    detail = f"{pools}, {outside}, read by the host"
    if gaps := config.machine_gaps(cfg, machine):
        detail += f". This board's config and {machine.source} differ: {', '.join(gaps)}"
    return {"name": "machine", "state": "on", "detail": detail}


def _plugin_check(cfg: config.BoardConfig) -> dict:
    """The doctor's line for the Claude Code plugin, broken when the buttons need it."""
    installed = plugin_installed(todos.main_checkout(cfg.repo_root))
    needed = cfg.actions.preset == config.PLUGIN_PRESET
    uses = f'[actions] preset = "{config.PLUGIN_PRESET}"'
    if installed is True:
        detail = f"installed, and {uses} types its skills" if needed else "installed"
        return {"name": "plugin", "state": "on", "detail": detail}
    if installed is None:
        detail = (
            "could not tell whether it is installed: neither `claude plugin list --json` "
            "nor Claude Code's plugin record answered"
        )
        return {"name": "plugin", "state": "unknown", "detail": detail}
    if needed:
        detail = f"not installed, but {uses} types its skills. Install it: {_plugin_install()}"
        return {"name": "plugin", "state": "broken", "detail": detail}
    return {"name": "plugin", "state": "off", "detail": "not installed"}


def _converge_check(cfg: config.BoardConfig) -> dict:
    """The doctor's line for what a converge verifies before it calls a branch ready."""
    if cfg.github and cfg.github.review_bot:
        verified = "the pull request's CI, beside the review bot"
    elif cfg.gate and cfg.gate.run:
        verified = cfg.gate.run
    else:
        detail = "no gate, so a branch is called ready on the review alone. Set [gate] run"
        return {"name": "converge_gate", "state": "off", "detail": detail}
    return {"name": "converge_gate", "state": "on", "detail": verified}


def check_merge(args: argparse.Namespace) -> int:
    try:
        cfg = _load_config(args)
    except config.ConfigError as exc:
        _say(str(exc))
        return 2
    if not cfg.github or cfg.github.repo.lower() != args.repo.lower():
        _say("the configured GitHub repository does not match --repo")
        return 2
    if not merge_check.valid_target(args.pr, args.head):
        _say("need a pull request number and its full head SHA")
        return 2
    reasons = merge_check.blockers(cfg.github, args.pr, args.head)
    if args.json:
        print(
            json.dumps(
                {
                    "repo": cfg.github.repo,
                    "pr": args.pr,
                    "head": args.head,
                    "ready": not reasons,
                    "blockers": reasons,
                },
                indent=2,
            )
        )
    elif reasons:
        for reason in reasons:
            _say(reason)
    else:
        print(f"{cfg.github.repo}#{args.pr} meets the merge requirements at {args.head}")
    return int(bool(reasons))


def context(args: argparse.Namespace) -> int:
    try:
        cfg = _load_config(args)
    except config.ConfigError as exc:
        _say(str(exc))
        return 2
    gate = cfg.gate or config.GateConfig()
    bot = cfg.github.review_bot if cfg.github else None
    try:
        found = _session_board(args, cfg.repo_root)
    except OSError as exc:
        _say(f"the board lock could not be read: {exc}")
        found = None
    state_dir = found[0] if found else state_dir_of(cfg, args.state_dir)
    # Not `state.adopt`, which would create the directory. This command only reads.
    todos.STATE_DIR = state_dir
    report = {
        "name": cfg.name,
        "state_dir": str(state_dir),
        "root": str(todos.main_checkout(cfg.repo_root)),
        "trunk": cfg.github.trunk if cfg.github else None,
        "trunk_patterns": list(cfg.github.trunk_patterns) if cfg.github else [],
        "required_checks": list(cfg.github.required_checks) if cfg.github else [],
        "required_approvers": list(cfg.github.required_approvers) if cfg.github else [],
        "gate": {"run": gate.run, "labels": list(gate.labels)},
        "trunk_red": {"script": cfg.trunk_red.script if cfg.trunk_red else None},
        "review_bot": {
            "repo": cfg.github.repo,
            "login": bot.login,
            "check": bot.check,
            "also": list(bot.also),
            "ci_skip": list(bot.ci_skip),
            "request": bot.request,
        }
        if bot
        else None,
        "converge": {
            "model": settings.converge_model(cfg.converge.model)
            or settings.job_model("converge")
            or settings.model()
            or cfg.claude.model,
            "push": cfg.converge.push,
            "territories": list(cfg.converge.territories),
        },
        "sources": [str(path) for path in cfg.sources],
    }
    if args.json:
        print(json.dumps(report, indent=2))
        return 0
    for key, value in report.items():
        fields = value.items() if isinstance(value, dict) else [("", value)]
        for sub_key, item in fields:
            label = f"{key}.{sub_key}" if sub_key else key
            text = ", ".join(item) if isinstance(item, list) else (item or "")
            print(f"{label}: {text}".rstrip())
    return 0


def _mode_text(mode: str | None) -> str:
    if mode is None:
        return "not set, so Claude's own setting applies"
    return f"{mode} ({MODE_HINTS[mode]})"


def _command_problem(command: str, cwd: Path | None = None) -> str | None:
    """Why the program a command line starts cannot be found, or None when it can."""
    try:
        words = [w for w in shlex.split(command) if not re.fullmatch(r"[A-Za-z_]\w*=.*", w)]
    except ValueError:
        return None
    if not words or words[0] in SHELL_WORDS:
        return None
    return _program_problem(words[0], cwd)


def _program_problem(program: str, cwd: Path | None = None) -> str | None:
    if "/" not in program:
        return None if shutil.which(program) else f"{program} is not on PATH"
    path = Path(os.path.expanduser(program))
    if not path.is_absolute() and cwd is not None:
        path = cwd / path
    return None if path.is_file() else f"{path} does not exist"


def _problems(cfg: config.BoardConfig) -> dict[str, str]:
    """Why each configured feature cannot work, by feature name."""
    found: dict[str, str] = {}
    root = cfg.repo_root

    def note(name: str, problem: str | None) -> None:
        if problem and name not in found:
            found[name] = problem

    if cfg.github is not None:
        problem = _program_problem("gh")
        if problem is None and _output(["gh", "auth", "status"], root) is None:
            problem = "gh is not logged in. Run `gh auth login`."
        note("github", problem)
    for pool in cfg.pools:
        if pool.control is not None:
            note("lanes" if pool.kind == "slots" else "leases", _program_problem(str(pool.control)))
    for provider in cfg.providers:
        note("providers", _program_problem(provider.command[0], root))
    if cfg.appruns is not None and cfg.appruns.runner is not None:
        note("app_run", _program_problem(str(cfg.appruns.runner)))
    if features.of(cfg)["app_pair"] and platforms.android_tool("platform-tools/adb") is None:
        note("app_pair", "adb is not installed")
    if cfg.trunk_red is not None:
        script = todos.main_checkout(root) / cfg.trunk_red.script
        problem = None if script.is_file() else f"{script} does not exist"
        note("trunk_red", _program_problem("python3") or problem)
    if cfg.coordinator is not None:
        note("coordinator", _command_problem(cfg.claude.command))
    if cfg.gate is not None and cfg.gate.run is not None:
        note("gate", _command_problem(cfg.gate.run, root))
    if cfg.gate is not None and cfg.gate.tier_script is not None:
        note("gate_verdicts", _program_problem(str(cfg.gate.tier_script)))
    if cfg.review is not None:
        note("to_review", _program_problem(cfg.review.command[0], root))
    return found


# -- locate, open, stop -------------------------------------------------------


def _running(
    args: argparse.Namespace, gap_seconds: float = 0.0, *, need_url: bool = True
) -> tuple[config.BoardConfig, dict] | int:
    """Returns the config and the running board's lock, or the exit code to stop with.

    Waits up to `gap_seconds` for a board that is mid-restart, and with `need_url` for its URL.
    """
    try:
        cfg = config.load(args.config)
    except config.ConfigError as exc:
        _say(str(exc))
        return 2
    state_dir = state_dir_of(cfg, args.state_dir)
    try:
        gap_ends = time.monotonic() + gap_seconds
        held = await_board(state_dir, gap_ends, need_url=need_url) or state.holder(state_dir)
    except OSError as exc:
        _say(f"cannot read {state_dir / state.LOCK_FILE}: {exc}")
        return 2
    if held is None:
        _say(f"no board named {cfg.name} is running (nothing holds {state_dir / state.LOCK_FILE})")
        return 1
    return cfg, held


def _url(cfg: config.BoardConfig, held: dict) -> str | None:
    url = held.get("url")
    if isinstance(url, str) and url:
        return url
    _say(f"the board named {cfg.name} (pid {held.get('pid', 'unknown')}) is starting, no URL yet")
    return None


def locate(args: argparse.Namespace) -> int:
    found = _running(args)
    if isinstance(found, int):
        return found
    cfg, held = found
    url = _url(cfg, held)
    if url is None:
        return 1
    print(json.dumps(held, indent=2, sort_keys=True) if args.json else url)
    return 0


def open_board(args: argparse.Namespace) -> int:
    found = _running(args, RESTART_GAP_SECONDS)
    if isinstance(found, int):
        return found
    url = _url(*found)
    if url is None:
        return 1
    if not webbrowser.open(url):
        _say(f"no browser could be opened. The board is at {url}")
        return 1
    return 0


def stop(args: argparse.Namespace) -> int:
    found = _running(args, RESTART_GAP_SECONDS, need_url=False)
    if isinstance(found, int):
        return found
    cfg, held = found
    pid = held.get("pid")
    if not isinstance(pid, int) or pid <= 0:
        _say(f"the board named {cfg.name} is running, but its lock names no pid to stop")
        return 1
    try:
        os.kill(pid, signal.SIGTERM)
    except ProcessLookupError:
        pass
    except OSError as exc:
        _say(f"cannot stop pid {pid}: {exc}")
        return 1
    state_dir = state_dir_of(cfg, args.state_dir)
    deadline = time.monotonic() + STOP_WAIT_SECONDS
    while state.holder(state_dir) is not None:
        if time.monotonic() > deadline:
            _say(f"pid {pid} still holds the board after {STOP_WAIT_SECONDS:g}s")
            return 1
        time.sleep(0.1)
    print(f"pullman: stopped the board named {cfg.name} (pid {pid})")
    return 0


def restart_board(args: argparse.Namespace) -> int:
    """Asks the running board to restart on `--from`'s Pullman, and waits until it is back.

    Exits 0 once it serves again, 2 when the config does not load, `NO_BOARD` when none
    runs, else 1.
    """
    try:
        cfg = config.load(args.config)
    except config.ConfigError as exc:
        _say(str(exc))
        return 2
    state_dir = state_dir_of(cfg, args.state_dir)
    body = {"home": str(Path(args.from_dir).expanduser().resolve())} if args.from_dir else {}
    deadline = time.monotonic() + RESTART_WAIT_SECONDS
    try:
        # A board in the middle of a restart holds no lock, so it is waited for.
        held = await_board(state_dir, min(deadline, time.monotonic() + RESTART_GAP_SECONDS))
        if held is None:
            _say(f"no board named {cfg.name} is running, so there is nothing to restart")
            return NO_BOARD
        ok, text, _ = _post(held["url"], "/api/restart", body)
        reply = _reply(text)
        if not ok and (reply is None or reply.get("retry") is True):
            # Another restart got there first, and its exec drops a request still in flight
            # without a reply. Ask again once that one is back.
            held = await_board(state_dir, deadline, newer_than=held.get("started_at"))
            if held is not None:
                ok, text, _ = _post(held["url"], "/api/restart", body)
        if not ok:
            _say(f"the board refused to restart: {_reply_field(text, 'error') or text}")
            return 1
        back = await_board(state_dir, deadline, newer_than=held.get("started_at"))
    except OSError as exc:
        _say(f"the board lock could not be read: {exc}")
        return 1
    if back is None:
        _say(
            f"the board did not come back within {RESTART_WAIT_SECONDS:g}s. If its app says "
            "the board stopped, open the app again to start it on its launch code"
        )
        return 1
    _note(f"the board named {cfg.name} runs the Pullman in {back.get('home', 'its launch code')}")
    return 0


def await_board(
    state_dir: Path, deadline: float, newer_than: object = None, *, need_url: bool = True
) -> dict | None:
    """Returns the board's lock once it serves, and started after `newer_than` when given.

    Without `need_url`, a board that holds its lock but has no URL yet is returned too.
    Returns None at `deadline`.
    """
    while True:
        held = state.holder(state_dir)
        fresh = held is not None and held.get("started_at") != newer_than
        if fresh and (not need_url or (isinstance(held.get("url"), str) and held["url"])):
            return held
        if time.monotonic() >= deadline:
            return None
        time.sleep(0.2)


def _reply(text: str) -> dict | None:
    """Returns the board's JSON reply, or None when it sent none."""
    try:
        reply = json.loads(text)
    except ValueError:
        return None
    return reply if isinstance(reply, dict) else None


def _reply_field(text: str, key: str) -> object:
    """Returns `key` from the board's JSON reply, or None."""
    return (_reply(text) or {}).get(key)


# -- request ------------------------------------------------------------------


def _note(message: str) -> None:
    print(f"pullman: {message}")


def request(args: argparse.Namespace) -> int:
    """Asks the running board to start `args.action` on a pull request, as its button does.

    Exits 0 when started (or when it would be, with `--dry-run`), `SKIPPED` when the
    pull request is left alone on purpose, `NO_BOARD` when no board runs, else 1.
    """
    pr = args.pr.removeprefix("#")
    if not (pr.isascii() and pr.isdigit()):
        _say("--pr must be a pull request number")
        return 1
    root = Path(args.root).expanduser() if args.root else Path.cwd()
    if not root.is_dir():
        _say(f"{root} is not a directory")
        return 1
    # The board answers by restarting this session, which would ask again, forever.
    if sessions.own_session().endswith(f"-pr-{pr}-{args.action}"):
        _say(
            f"this is already #{pr}'s board {args.action} session, so the run belongs here. "
            "Asking the board would restart this session and loop"
        )
        return 1
    url = _board_url(args, root)
    if isinstance(url, int):
        return url
    fields = "isDraft,baseRefName,headRefName,isCrossRepository,state"
    meta = _json_output(["gh", "pr", "view", pr, "--json", fields], root)
    if not isinstance(meta, dict):
        _say(f"#{pr} could not be read from GitHub")
        return 1
    refused = _converge_refusal(args, pr, root, meta)
    if refused is not None:
        return refused
    if args.dry_run:
        _note(f"would start a {args.action} on #{pr}")
        return 0
    return _post_session(url, pr, args.action, args.model)


def _json_output(argv: list[str], cwd: Path) -> object:
    """Returns the command's stdout parsed as JSON, or None when it fails or is not JSON."""
    out = _output(argv, cwd)
    try:
        return json.loads(out) if out else None
    except ValueError:
        return None


def _session_dir(args: argparse.Namespace) -> Path | None:
    """Returns the state directory of the board that started this session.

    None outside a session, and when `--config` or `--state-dir` is given.
    """
    env_dir = os.environ.get(STATE_DIR_ENV)
    return Path(env_dir) if env_dir and not args.config and not args.state_dir else None


def _serves(record: dict, root: Path) -> bool:
    """Whether a board's lock record names a checkout of the repo at `root`."""
    held = record.get("root")
    if not isinstance(held, str) or not held:
        return False
    if held == str(todos.main_checkout(root).resolve()):
        return True
    # The worktrees of a submodule or a bare clone cannot find its main checkout.
    shared = todos.common_dir(root)
    return shared is not None and shared == todos.common_dir(Path(held))


def _session_board(
    args: argparse.Namespace, root: Path, gap: float = 0
) -> tuple[Path, dict] | None:
    """Returns the state directory of the board that started this session, and its lock's record.

    None when `--config` or `--state-dir` is given, or when no live board of the repo at `root`
    holds that directory. A board that is restarting holds no lock for a moment, then one without
    a URL, so it gets up to `gap` seconds. Raises `OSError` when the lock cannot be read.
    """
    state_dir = _session_dir(args)
    if state_dir is None:
        return None
    held = await_board(state_dir, time.monotonic() + gap) if gap else None
    held = held or state.holder(state_dir)
    if held is None or not _serves(held, root):
        return None
    return state_dir, held


def _is_checkout(parent: Path) -> bool:
    """Whether `parent`, which holds a `.git` directory, is a checkout of that repo.

    Git reports the parent of a separate git directory named `.git` as a work tree too, but
    every tracked file is missing there.
    """
    top = _output(["git", "rev-parse", "--show-toplevel"], parent)
    if not top or not os.path.samefile(top, parent):
        return False
    tracked = _output(["git", "ls-files"], parent)
    return not tracked or tracked != _output(["git", "ls-files", "--deleted"], parent)


def _refuse_lost_checkout(root: Path) -> None:
    """Raises `ConfigError` when the lookup from `root` may have missed the repo's main checkout.

    That checkout can hold a config the lookup did not see. `todos.main_checkout` takes the
    parent of a shared git directory named `.git` for it. The git directory of a bare clone, or
    a separate one, can have that name too, and then its parent is not the main checkout.
    """
    shared = todos.common_dir(root)
    own = _output(["git", "rev-parse", "--absolute-git-dir"], root)
    if shared is None or own is None:
        return
    parent = shared.parent
    if Path(own).resolve() == shared:
        lost = shared.name == ".git" and not os.path.samefile(root, parent)
    else:
        lost = shared.name != ".git" or not _is_checkout(parent)
    if lost:
        raise config.ConfigError(
            "the main checkout of this worktree cannot be found, so its config may be out of "
            f"reach. Name it with --config or {config.CONFIG_ENV}."
        )


def _load_config(args: argparse.Namespace) -> config.BoardConfig:
    """Loads the config of the board that started this session, or else the repo's own.

    The session cannot find a file that board was given by path from the repo alone. The session
    may outlive its board, so the board need not run. Raises `ConfigError` when the lock cannot
    be read or names a checkout that is gone, since the config found here can have another gate.
    Raises `NoConfig` only when that board, if any, is for another repo, since a board of this
    repo has a config, and never in a worktree whose main checkout cannot be found.
    """
    state_dir = _session_dir(args)
    here = config.git_root(Path.cwd())
    if state_dir is None:
        try:
            return config.load(args.config)
        except config.NoConfig:
            _refuse_lost_checkout(here)
            raise
    try:
        record = state.last_record(state_dir)
    except (OSError, ValueError) as exc:
        raise config.ConfigError(f"the board lock could not be read: {exc}") from exc
    serves = _serves(record, here)
    root = record.get("root")
    # Nothing tells which repo a deleted checkout belonged to, so it can be this one.
    if not serves and isinstance(root, str) and root and not Path(root).is_dir():
        raise config.ConfigError(
            f"the checkout of the board that started this session is gone: {root}. "
            "Name the board's config with --config."
        )
    path = record.get("config")
    if serves and "config" in record and path is None:
        # That board found its config from the repo, so the session's own variable does not count.
        os.environ.pop(config.CONFIG_ENV, None)
    try:
        # The worktrees of a submodule or a bare clone cannot find the checkout with the config.
        return config.load(
            path if serves and isinstance(path, str) else None,
            cwd=Path(root) if serves else None,
            alone=serves and record.get("config_alone") is True,
        )
    except config.NoConfig as exc:
        if root and not serves:
            _refuse_lost_checkout(here)
            raise
        raise config.ConfigError(
            "the config of the board that started this session cannot be found from here. "
            "Name it with --config."
        ) from exc


def _board_url(args: argparse.Namespace, root: Path) -> str | int:
    """Returns the running board's URL, or the exit code to stop with.

    A session the board started names its state directory, which is used unless
    `--config` or `--state-dir` is given or that board serves another repo. Otherwise
    the board is found from the config, as `locate` finds it.
    """
    try:
        explicit = args.config or args.state_dir
        env_dir = os.environ.get(STATE_DIR_ENV)
        found = _session_board(args, root, RESTART_GAP_SECONDS)
        if found is not None:
            held = found[1]
        else:
            cfg = config.load(args.config, cwd=root)
            state_dir = state_dir_of(cfg, args.state_dir)
            waited = not explicit and env_dir == str(state_dir.resolve())
            gap_ends = time.monotonic() + (0 if waited else RESTART_GAP_SECONDS)
            held = await_board(state_dir, gap_ends) or state.holder(state_dir)
            if held is None:
                _say(
                    f"no board named {cfg.name} is running, so there is no board run to start "
                    f"(nothing holds {state_dir / state.LOCK_FILE})"
                )
                return NO_BOARD
    except config.ConfigError as exc:
        _say(f"no board can be found for {root}, so there is no board run to start: {exc}")
        return NO_BOARD
    except OSError as exc:
        _say(f"the board lock could not be read: {exc}")
        return 1
    url = held.get("url")
    if not isinstance(url, str) or not url:
        _say("the board is still starting and has no URL yet, so it cannot be asked")
        return NO_BOARD
    return url


def _converge_refusal(args: argparse.Namespace, pr: str, root: Path, meta: dict) -> int | None:
    """Returns the exit code when the pull request is not to be converged now, else None."""
    if meta.get("state") != "OPEN":
        _note(f"#{pr} is {meta.get('state')}, so there is nothing to converge")
        return SKIPPED
    # The diff is measured in `root`, so a root on another branch would judge the wrong work.
    # A fork's head is checked out as `pr-<n>`, as `WorktreesProvider.add_for_pull` does, since
    # its branch name says nothing about our local branch of that name.
    head = f"pr-{pr}" if meta.get("isCrossRepository") else meta.get("headRefName")
    here = _output(["git", "rev-parse", "--abbrev-ref", "HEAD"], root)
    if head and here != head:
        _say(
            f"{root} is on {here or 'no branch'}, not #{pr}'s branch {head}. Pass "
            f"--root <the worktree of {head}>, or give the pull request a worktree first"
        )
        return 1
    if not args.force and meta.get("isDraft") is True:
        _note(f"#{pr} is a draft, so its work is not finished. Skipping")
        return SKIPPED
    base = args.base or str(meta.get("baseRefName") or "")
    # Not even with --force: the base moves under it until the pull request below merges.
    # `--head` matches the branch name alone, so a fork's branch of that name is dropped.
    listed = _json_output(
        ["gh", "pr", "list", "--head", base, "--state", "open"]
        + ["--json", "number,isCrossRepository"],
        root,
    )
    below = [
        p
        for p in (listed if isinstance(listed, list) else [])
        if isinstance(p, dict) and not p.get("isCrossRepository")
    ]
    if below:
        _note(
            f"#{pr} is stacked on #{below[0].get('number')} ({base}), so it is converged once "
            "it targets the trunk. Skipping"
        )
        return SKIPPED
    if not args.force and _trivial(args, pr, root, base):
        return SKIPPED
    return None


def _trivial(args: argparse.Namespace, pr: str, root: Path, base: str) -> bool:
    """Whether the diff only moves files, only touches docs, or is under the size limits."""
    if _output(["git", "rev-parse", "--verify", "--quiet", f"origin/{base}"], root) is None:
        _note(f"origin/{base} is not here to compare against, so nothing is assumed trivial")
        return False
    # `...` diffs from the merge base, so work that landed on the base meanwhile is not counted.
    stat = _output(
        ["git", "diff", "--find-renames", "--numstat", "-z", f"origin/{base}...HEAD"], root
    )
    if stat is None:
        return False
    if not stat:
        _note(f"the diff against origin/{base} is empty")
        return False
    files = lines = 0
    docs = moved = True
    fields = iter(stat.split("\0"))
    for row in fields:
        added, _, rest = row.partition("\t")
        deleted, _, path = rest.partition("\t")
        # With -z a rename has an empty path here, and its old and new paths follow as fields.
        paths = [path] if path else [next(fields, ""), next(fields, "")]
        if not all(paths):
            continue
        files += 1
        # A binary file has no line counts, and is neither docs, a move nor small.
        if added == "-" or deleted == "-":
            docs = moved = False
            lines += args.max_lines + 1
            continue
        lines += int(added) + int(deleted)
        moved = moved and added == "0" and deleted == "0"
        docs = docs and all(
            any(fnmatch.fnmatchcase(p, pattern) for pattern in DOC_PATTERNS) for p in paths
        )
    if files == 0:
        return False
    if moved:
        _note(f"#{pr} only moves files, with no line changed. Leaving it to you")
        return True
    if docs:
        _note(f"#{pr} only touches documentation. Leaving it to you")
        return True
    if lines <= args.max_lines and files <= args.max_files:
        _note(
            f"#{pr} is {lines} line(s) across {files} file(s), within the "
            f"{args.max_lines}/{args.max_files} limit. Leaving it to you"
        )
        return True
    _note(f"#{pr} changes {lines} line(s) across {files} file(s)")
    return False


def _post(url: str, route: str, body: dict) -> tuple[bool, str, bool]:
    """Posts `body` to the board's `route`.

    Returns whether it answered ok, its reply, and whether the board never took the request,
    which makes it safe to send again.
    """
    parts = urlsplit(url)
    token = (parse_qs(parts.query).get(server.TOKEN_PARAM) or [""])[0]
    req = urllib.request.Request(  # noqa: S310 - the board's own http URL
        f"{parts.scheme}://{parts.netloc}{route}",
        data=json.dumps(body).encode(),
        method="POST",
        headers={"Content-Type": "application/json", server.TOKEN_HEADER: token},
    )
    # The board listens on loopback, which a configured proxy cannot reach.
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    untaken = False
    try:
        with opener.open(req, timeout=REQUEST_TIMEOUT_SECONDS) as res:
            text = res.read().decode("utf-8", "replace")
    except urllib.error.HTTPError as exc:
        text = exc.read().decode("utf-8", "replace")
    except (urllib.error.URLError, OSError) as exc:
        untaken = isinstance(getattr(exc, "reason", exc), ConnectionRefusedError)
        text = str(exc)
    try:
        ok = json.loads(text).get("ok") is True
    except (ValueError, AttributeError):
        ok = False
    return ok, text, untaken


def _post_session(url: str, pr: str, action: str, model: str | None = None) -> int:
    """Posts to the board's `/api/session` as the card's button does."""
    # A session asking from the pull request's worktree is parked to make way, not refused.
    body = {"pr": pr, "action": action, "attach": False, "from": sessions.own_session()}
    if model:
        body["model"] = model
    # A restart keeps the board's URL and token, so the same request works once it is back.
    deadline = time.monotonic() + RESTART_GAP_SECONDS
    ok, text, untaken = _post(url, "/api/session", body)
    while untaken and time.monotonic() < deadline:
        time.sleep(0.2)
        ok, text, untaken = _post(url, "/api/session", body)
    if not ok:
        _say(f"the board refused to start it: {text}")
        return 1
    _note(f"{action} started on #{pr}. It is on the board's card, open it there")
    return 0
