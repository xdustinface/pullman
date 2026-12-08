"""The `pullman` subcommands: `init`, `doctor`, `context`, `locate`, `open` and `stop`.

Each finds the board the way serving it does, from the same config and state directory.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import time
import webbrowser
from pathlib import Path

from . import backends, config, features, platforms, sessions, state, todos

NAMES = ("init", "doctor", "context", "locate", "open", "stop")

# How long `stop` waits for the board to let go of its lock.
STOP_WAIT_SECONDS = 10.0

MODE_HINTS = {
    "default": "asks before editing files or running commands",
    "acceptEdits": "edits files without asking, asks before commands",
    "plan": "reads and plans, changes nothing",
    "auto": "lets Claude decide which actions to ask about",
    "dontAsk": "never asks, refuses anything not allowed in advance",
    "bypassPermissions": "never asks, runs everything",
}
DEFAULT_MODE = "default"

GITHUB_REMOTE_RE = re.compile(r"github\.com[:/]([^/\s]+)/([^/\s]+?)(?:\.git)?/?$")


def add_config_args(parser: argparse.ArgumentParser) -> None:
    """Adds `--config` and `--state-dir`, which pick the board as serving it would."""
    parser.add_argument(
        "--config",
        help="path to a config file (default: $PULLMAN_CONFIG, then .pullman.toml at the repo "
        "root, then ~/.config/pullman/<repo>.toml). A personal ~/.config/pullman/<name>.toml "
        "is merged over a project file or this one",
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

    for name, text in (
        ("locate", "print the running board's URL"),
        ("open", "open the running board in the browser"),
        ("stop", "stop the running board"),
    ):
        command = sub.add_parser(name, help=text)
        add_config_args(command)
        if name == "locate":
            command.add_argument("--json", action="store_true", help="print board.lock as JSON")
    return parser


def main(argv: list[str]) -> int:
    args = build_parser().parse_args(argv)
    return {
        "init": init,
        "doctor": doctor,
        "context": context,
        "locate": locate,
        "open": open_board,
        "stop": stop,
    }[args.command](args)


def _say(message: str) -> None:
    print(f"pullman: {message}", file=sys.stderr)


def _output(argv: list[str], cwd: Path) -> str | None:
    """Returns the command's stdout, or None when it cannot run or fails."""
    try:
        proc = subprocess.run(  # noqa: S603 - a fixed argv
            argv, cwd=cwd, capture_output=True, text=True, timeout=30, check=False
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
    current = _config_read(cwd)
    if current is not None and current.resolve() != target.resolve() and not args.force:
        _say(f"a board started here already reads {current}. Pass --force to write {target}.")
        return 1

    repo, trunk = _github_of(main)
    name = _board_name(repo.split("/")[1] if repo else main.name)
    mode = args.permission_mode or (
        DEFAULT_MODE if args.yes or not sys.stdin.isatty() else _ask_mode()
    )
    text = _config_text(name, repo, trunk, mode)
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
    read = _config_read(cwd)
    if read is None:
        print(f"pullman: a board started in {cwd} does not find it until it is committed")
    elif read.resolve() != target.resolve():
        print(f"pullman: a board started here reads {read} first")
    print("pullman: run `pullman doctor` to check it, then `pullman` to start the board")
    return 0


def _config_read(cwd: Path) -> Path | None:
    """Returns the config file a board started in `cwd` reads, or None when there is none."""
    return next((p for p, _ in config.candidate_paths(None, cwd) if p.is_file()), None)


def _github_of(main: Path) -> tuple[str | None, str]:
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
    match = GITHUB_REMOTE_RE.search(url)
    if match is None:
        return None, "main"
    head = _output(["git", "symbolic-ref", "--short", "refs/remotes/origin/HEAD"], main) or ""
    trunk = head.removeprefix("origin/") or "main"
    return f"{match.group(1)}/{match.group(2)}", trunk


def _board_name(source: str) -> str:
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


def _config_text(name: str, repo: str | None, trunk: str, mode: str) -> str:
    if repo is None:
        github = (
            "# Add the repo to show its pull requests and the merge queue.\n"
            f'# [github]\n# repo = "owner/name"\n# trunk = "{trunk}"\n'
        )
    else:
        github = f'[github]\nrepo = "{repo}"\ntrunk = "{trunk}"\n'
    return (
        "# Every other key, with its default and what it turns on, is in\n"
        "# board.example.toml in the pullman package.\n"
        f'name = "{name}"\n\n'
        f"{github}\n"
        "[claude]\n"
        f"# One of: {', '.join(config.PERMISSION_MODES)}.\n"
        f'permission_mode = "{mode}"\n'
    )


# -- doctor -------------------------------------------------------------------

# Shell words that run nothing of their own, so a gate command starting with one is not checked.
SHELL_WORDS = frozenset({"cd", "exec", "eval", "source", ".", "if", "for", "while", "!"})


def doctor(args: argparse.Namespace) -> int:
    try:
        cfg = config.load(args.config)
    except config.ConfigError as exc:
        if args.json:
            print(json.dumps({"config": None, "ok": False, "error": str(exc)}, indent=2))
        else:
            _say(str(exc))
        return 1

    def check(name: str, problem: str | None, detail: str = "") -> dict:
        status = "broken" if problem else "on"
        return {"name": name, "state": status, "detail": problem or detail}

    sessions_problem = None if backends.current().available() else "zmx is not on PATH"
    checks = [
        check("git", _program_problem("git")),
        check("sessions", sessions_problem, "zmx"),
        check(
            "claude",
            _command_problem(cfg.claude.command),
            f"permission mode {_mode_text(cfg.claude.permission_mode)}",
        ),
    ]
    problems = _problems(cfg)
    for name, on in features.of(cfg).items():
        if on:
            detail = f"{cfg.github.repo} on {cfg.trunk}" if name == "github" and cfg.github else ""
            checks.append(check(name, problems.get(name), detail))
        else:
            checks.append({"name": name, "state": "off", "detail": "not configured"})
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


def context(args: argparse.Namespace) -> int:
    try:
        cfg = config.load(args.config)
    except config.ConfigError as exc:
        _say(str(exc))
        return 2
    gate = cfg.gate or config.GateConfig()
    report = {
        "name": cfg.name,
        "state_dir": str(state_dir_of(cfg, args.state_dir)),
        "root": str(todos.main_checkout(cfg.repo_root)),
        "trunk": cfg.github.trunk if cfg.github else None,
        "trunk_patterns": list(cfg.github.trunk_patterns) if cfg.github else [],
        "gate": {"run": gate.run, "labels": list(gate.labels)},
        "trunk_red": {"script": cfg.trunk_red.script if cfg.trunk_red else None},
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
    if cfg.accounts is not None:
        note("accounts", _program_problem(str(cfg.accounts.command)))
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


def _running(args: argparse.Namespace) -> tuple[config.BoardConfig, dict] | int:
    """Returns the config and the running board's lock, or the exit code to stop with."""
    try:
        cfg = config.load(args.config)
    except config.ConfigError as exc:
        _say(str(exc))
        return 2
    state_dir = state_dir_of(cfg, args.state_dir)
    try:
        held = state.holder(state_dir)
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
    found = _running(args)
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
    found = _running(args)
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
