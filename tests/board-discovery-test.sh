#!/usr/bin/env bash
# Where the board finds its config (config.py).
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK="$PULLMAN_TEST_HOME/discovery"
mkdir -p "$WORK"

# Runs the Python on stdin with HOME at <home>, inside the sandbox, so the personal
# directory is too. A subshell, so its `exec` leaves the test running.
home_py() (
    home="$1"
    shift
    mkdir -p "$home"
    assert_isolated
    _pullman_within "$home" "$PULLMAN_TEST_HOME" || _pullman_abort "$home is outside the sandbox"
    script="import os, pathlib, sys
$(cat)"
    exec env HOME="$home" PYTHONPATH="$BOARD" "$@" python3 -c "$script" 2>&1
)

# Passes <what> when <got> is <want>.
expect() {
    local what="$1" want="$2" got="$3"
    [ "$got" = "$want" ] && pass "$what" || fail "$what (want: $want, got: $got)"
}

section "the config is found in a fixed order"

REPO="$WORK/repo"
git init -q "$REPO" && git -C "$REPO" commit -q --allow-empty -m init
git -C "$REPO" worktree add -q "$WORK/repo-wt" -b side
OUT=$(home_py "$WORK/config-home" REPO="$REPO" WT="$WORK/repo-wt" \
    PULLMAN_CONFIG="$WORK/env.toml" <<'PY'
from pullman import config
repo = pathlib.Path(os.environ["REPO"]).resolve()
home = pathlib.Path.home()
files = [
    ("PULLMAN_CONFIG", pathlib.Path(os.environ["PULLMAN_CONFIG"])),
    ("project", repo / ".pullman.toml"),
    ("personal", home / ".config" / "pullman" / "repo.toml"),
]
for i, (_, path) in enumerate(files):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(f'name = "found-{i}"\n')
explicit = pathlib.Path(os.environ["REPO"]) / "explicit.toml"
explicit.write_text('name = "explicit"\n')
print("explicit", config.load(str(explicit), cwd=repo).name)
order = []
for label, path in files:
    order.append(label if config.load(cwd=repo).source == path else f"{label}-missed")
    if label == "PULLMAN_CONFIG":
        del os.environ[label]
    else:
        path.unlink()
print("order", " ".join(order))
# Only the personal file is left, so a repo that holds no file of its own still runs.
files[2][1].write_text('name = "personal"\n')
for cwd in (repo, pathlib.Path(os.environ["WT"])):
    cfg = config.load(cwd=cwd)
    print("personal", cfg.name, cfg.repo_root == repo)
files[2][1].write_text('name = "personal"\nrepo_root = "/elsewhere"\n')
print("named", config.load(cwd=repo).repo_root)
files[2][1].unlink()
try:
    config.load(cwd=repo)
except config.ConfigError as exc:
    print("none", ".pullman.toml" in str(exc).split("Tried:")[1].split("Copy")[0],
          f"root as {config.DEFAULT_FILENAME}" in str(exc))
PY
)
expect "--config wins over everything" "explicit explicit" "$(sed -n 1p <<<"$OUT")"
expect "then PULLMAN_CONFIG, .pullman.toml and the personal file" \
    "order PULLMAN_CONFIG project personal" "$(sed -n 2p <<<"$OUT")"
expect "a personal file alone configures the repo it is named after" "personal personal True" \
    "$(sed -n 3p <<<"$OUT")"
expect "and is found from a linked worktree of that repo too" "personal personal True" \
    "$(sed -n 4p <<<"$OUT")"
expect "a personal file that names its repo_root keeps it" "named /elsewhere" "$(sed -n 5p <<<"$OUT")"
expect "with no config, the error lists where it looked and names .pullman.toml" "none True True" \
    "$(sed -n 6p <<<"$OUT")"

finish
