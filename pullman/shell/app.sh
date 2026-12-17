#!/usr/bin/env bash
# What one project's board app, or the one app for every repo, is: its name,
# bundle id, checkout, interpreter and PATH. Sourced by the shell's build script.

# board_app_resolve <default out dir> [--dry-run] [--host | <repo>]
#
# Sets `dry_run`, `host`, `pullman_home`, `python_bin`, `name`, `repo_root`,
# `app_name`, `binary`, `bundle_id`, `out_dir` and `board_path`, or explains
# itself and returns non-zero: 2 for a bad argument, 1 for anything else.
#
# <repo> is any checkout of the project, `$PWD` when omitted. Its config names the
# board, and the app is "Pullman · <name>" with a bundle id of its own, so each
# project keeps its own permission grants, cookies and window position.
# `--host` builds "Pullman" instead, which runs the host and shows every repo, so
# it names no repo. `PULLMAN_APP_BUNDLE_ID` sets the bundle id instead, so an app
# that already holds macOS permissions under another id keeps them.
#
# The project's main checkout and this clone are baked into the app, because a
# double-clicked app gets no arguments and no useful working directory.
board_app_resolve() {
    local default_out="$1"
    shift
    pullman_home="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

    dry_run=""
    if [ "${1:-}" = --dry-run ]; then
        dry_run=1
        shift
    fi
    host=""
    if [ "${1:-}" = --host ]; then
        host=1
        shift
    fi
    local repo="${1:-$PWD}"
    if [ -n "$host" ] && [ $# -gt 0 ]; then
        echo "board-app: --host serves every repo, so it takes no repo." >&2
        return 2
    fi
    if [ ! -d "$repo" ]; then
        echo "board-app: $repo is not a directory. Pass a checkout of the project." >&2
        return 2
    fi

    # Resolve the interpreter now and bake the absolute path in, rather than letting
    # the app find one at launch. An app started from Finder gets launchd's PATH
    # (/usr/bin:/bin:/usr/sbin:/sbin), where `python3` is Xcode's 3.9 — and the board
    # imports `tomllib`, which is 3.11+. So `/usr/bin/env python3` produces a board
    # that runs from a shell and dies from the Dock, which is the worst shape of bug
    # to ship. Prove the candidate can do what the board needs before writing it.
    python_bin="${PULLMAN_PYTHON:-$(command -v python3 || true)}"
    if [ -z "$python_bin" ]; then
        echo "board-app: no python3 found. The board needs one with tomllib (3.11+)." >&2
        return 1
    fi
    python_bin="$(cd "$(dirname "$python_bin")" && pwd)/$(basename "$python_bin")"
    if ! "$python_bin" -c 'import tomllib' >/dev/null 2>&1; then
        echo "board-app: $python_bin ($("$python_bin" -V 2>&1)) has no tomllib, which the board needs." >&2
        echo "board-app: point PULLMAN_PYTHON at a 3.11+ interpreter and rebuild." >&2
        return 1
    fi

    if [ -n "$host" ]; then
        name="" repo_root=""
        app_name="Pullman"
        binary="pullman"
        bundle_id="${PULLMAN_APP_BUNDLE_ID:-dev.pullman.host}"
    else
        # The board's name and the project's main checkout come from the config, read
        # by the board's own loader, so the app runs exactly the board `pullman` would.
        local board
        if ! board=$("$python_bin" - "$pullman_home" "$repo" <<'PY'
import sys
from pathlib import Path

sys.path.insert(0, sys.argv[1])
from pullman import config, todos

try:
    cfg = config.load(None, Path(sys.argv[2]))
except config.ConfigError as exc:
    sys.exit(f"board-app: {exc}")
print(cfg.name)
print(todos.main_checkout(cfg.repo_root).resolve())
PY
        ); then
            return 1
        fi
        name="$(sed -n 1p <<<"$board")"
        repo_root="$(sed -n 2p <<<"$board")"
        app_name="Pullman · $name"
        binary="pullman-$name"
        bundle_id="${PULLMAN_APP_BUNDLE_ID:-dev.pullman.board.$name}"
    fi
    if ! [[ "$bundle_id" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
        echo "board-app: '$bundle_id' is not a bundle id. Use reverse-DNS letters, digits and hyphens." >&2
        return 2
    fi
    out_dir="${PULLMAN_APP_OUT:-$default_out}"

    # Bake this shell's PATH in for the same reason, one layer out: the interpreter
    # is only the first thing launchd's PATH hides. The board itself shells out to
    # `zmx` (the sessions), `gh` (the pull requests and the merge queue) and `just`
    # (the build lanes), all of which live in Homebrew and none of which launchd's
    # PATH can reach. A shell-launched board finds them and a Finder-launched one
    # does not, so the app showed a board whose sessions refused with "zmx is not
    # installed" while the rest of the page quietly rendered as though the machine
    # had nothing on it. Baking the building shell's PATH means the app runs the
    # board with the tools `just board` would have found, which is the whole promise
    # of tying a built shell to the checkout that built it.
    board_path="$PATH"
    if [ -z "$dry_run" ]; then
        local tool missing=""
        for tool in zmx gh just; do
            command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
        done
        if [ -n "$missing" ]; then
            echo "board-app: not on this shell's PATH:$missing. The board will run without them." >&2
        fi
    fi
}

# What `--dry-run` reports: the app that would be built and what it would run.
board_app_describe() {
    echo "app:       $1"
    echo "bundle id: $bundle_id"
    echo "repo root: ${repo_root:-every repo, through the host}"
    echo "pullman:   $pullman_home"
    echo "python:    $python_bin"
}
