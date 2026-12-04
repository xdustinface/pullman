#!/usr/bin/env bash
# The rename from ops-board to Pullman (state.py, config.py, cli.py).
#
# A board set up under the old names keeps its state, its config and its
# environment. Every old name read here goes before publication.
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK="$PULLMAN_TEST_HOME/rename"
mkdir -p "$WORK"

# Runs the Python on stdin under the default state root, which is the only one a
# board moves out of. HOME is <home>, inside the sandbox, so both roots are too.
# `old` and `new` are the two roots. A subshell, so its `exec` leaves the test running.
default_root_py() (
    home="$1"
    shift
    mkdir -p "$home"
    assert_isolated
    _pullman_within "$home" "$PULLMAN_TEST_HOME" || _pullman_abort "$home is outside the sandbox"
    script="import os, pathlib, subprocess, sys
from pullman import state
old = pathlib.Path(os.path.expanduser(state.LEGACY_ROOT))
new = state.state_root()
$(cat)"
    exec env -u PULLMAN_STATE_ROOT HOME="$home" PYTHONPATH="$BOARD" "$@" python3 -c "$script" 2>&1
)

# Passes <what> when <got> is <want>.
expect() {
    local what="$1" want="$2" got="$3"
    [ "$got" = "$want" ] && pass "$what" || fail "$what (want: $want, got: $got)"
}

section "a fresh board starts under the new root"

OUT=$(default_root_py "$WORK/fresh" <<'PY'
moved = state.hold_pool("rocket")
print(moved, (new / "rocket" / state.POOL_LOCK_FILE).is_file(), old.exists())
PY
)
expect "nothing is moved and nothing is made under the old root" "None True False" "$OUT"

section "a board from before the rename is moved across once"

MOVE_HOME="$WORK/move"
OUT=$(default_root_py "$MOVE_HOME" <<'PY'
(old / "rocket" / "workflow").mkdir(parents=True)
(old / "rocket" / "todos.json").write_text('[{"id": "a1", "prompt": "kept"}]')
(old / "rocket" / "workflow" / "pr-7.json").write_text("{}")
# A stopped board leaves its lock file behind, unlocked.
(old / "rocket" / state.LOCK_FILE).write_text('{"pid": 1}')
moved = state.hold_pool("rocket")
print("moved", moved == old / "rocket")
print("data", (new / "rocket" / "todos.json").read_text() == '[{"id": "a1", "prompt": "kept"}]',
      (new / "rocket" / "workflow" / "pr-7.json").is_file())
print("link", (old / "rocket").is_symlink(), (old / "rocket").resolve() == (new / "rocket").resolve())
# A second board, of either layout, still finds the pool held after the move.
second = subprocess.run(
    [sys.executable, "-c",
     "from pullman import state\n"
     "try:\n    state.hold_pool('rocket'); print('ACCEPTED')\n"
     "except state.AlreadyRunning as exc: print(exc.explain())"],
    capture_output=True, text=True,
).stdout
print("second", "holds rocket's sessions" in second)
old_layout = subprocess.run(
    [sys.executable, "-c",
     "import fcntl, os, sys\n"
     "fd = os.open(sys.argv[1], os.O_RDWR)\n"
     "try:\n    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB); print('ACCEPTED')\n"
     "except OSError: print('refused')",
     str(old / "rocket" / state.POOL_LOCK_FILE)],
    capture_output=True, text=True,
).stdout.strip()
print("old-layout", old_layout)
PY
)
expect "the start reports the directory it moved" "moved True" "$(sed -n 1p <<<"$OUT")"
expect "the saved prompts and workflow records arrive under the new root" "data True True" \
    "$(sed -n 2p <<<"$OUT")"
expect "and a link at the old path points at them" "link True True" "$(sed -n 3p <<<"$OUT")"
expect "the moved pool stays held against a second board" "second True" "$(sed -n 4p <<<"$OUT")"
expect "and against one reaching it through the old path" "old-layout refused" "$(sed -n 5p <<<"$OUT")"

OUT=$(default_root_py "$MOVE_HOME" <<'PY'
moved = state.hold_pool("rocket")
print(moved, (old / "rocket").is_symlink(), (new / "rocket" / "todos.json").is_file())
PY
)
expect "a board already moved starts in place and keeps the link" "None True True" "$OUT"

section "a board from before the rename that is still running is never moved"

RUN_HOME="$WORK/running"
mkdir -p "$RUN_HOME"
printf 'name = "rocket"\n' >"$RUN_HOME/board.toml"
default_root_py "$RUN_HOME" >"$WORK/holder.out" 2>&1 <<'PY' &
import fcntl, json, time
(old / "rocket").mkdir(parents=True)
fd = os.open(old / "rocket" / state.LOCK_FILE, os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
os.write(fd, json.dumps({"pid": os.getpid(), "started_at": time.time(),
                         "url": "http://127.0.0.1:8786/"}).encode())
print("held", os.getpid(), flush=True)
time.sleep(30)
PY
HOLDER_JOB=$!
# Off the job table, so stopping it prints nothing.
disown "$HOLDER_JOB" 2>/dev/null || true
for _ in $(seq 50); do
    grep -q held "$WORK/holder.out" 2>/dev/null && break
    perl -e 'select undef, undef, undef, 0.1'
done
HOLDER_PID=$(awk '/^held/ {print $2}' "$WORK/holder.out")
if [ -n "$HOLDER_PID" ]; then
    on_exit "kill $HOLDER_PID 2>/dev/null"
else
    fail "the stand-in for the old board never took its lock: $(cat "$WORK/holder.out")"
fi

# Bounded, so a board that wrongly starts fails the test rather than serving forever.
assert_isolated
OUT=$(env -u PULLMAN_STATE_ROOT HOME="$RUN_HOME" perl -e 'alarm shift; exec @ARGV' 30 \
    python3 "$BOARD" --config "$RUN_HOME/board.toml" --no-open --port 0 2>&1)
RC=$?
expect "the board refuses to start, with the exit of a board already running" 3 "$RC"
case "$OUT" in
*"before the rename to Pullman is still running"*"pid $HOLDER_PID"*"127.0.0.1:8786"*"Quit the running board first"*)
    pass "and says plainly which board holds it, where it is, and what to do" ;;
*) fail "the refusal does not explain itself: $OUT" ;;
esac

OUT=$(default_root_py "$RUN_HOME" <<'PY'
print((old / "rocket").is_dir() and not (old / "rocket").is_symlink(), (new / "rocket").exists())
PY
)
expect "the old directory is left where it was, and nothing is made under the new root" \
    "True False" "$OUT"

[ -n "$HOLDER_PID" ] && kill "$HOLDER_PID" 2>/dev/null
for _ in $(seq 50); do
    kill -0 "$HOLDER_PID" 2>/dev/null || break
    perl -e 'select undef, undef, undef, 0.1'
done
OUT=$(default_root_py "$RUN_HOME" <<'PY'
print(state.hold_pool("rocket") == old / "rocket", (old / "rocket").is_symlink())
PY
)
expect "once that board stops, the next start moves it" "True True" "$OUT"

section "the config is found under the new names first, then the old ones"

REPO="$WORK/repo"
git init -q "$REPO" && git -C "$REPO" commit -q --allow-empty -m init
git -C "$REPO" worktree add -q "$WORK/repo-wt" -b side
OUT=$(default_root_py "$WORK/config-home" REPO="$REPO" WT="$WORK/repo-wt" \
    PULLMAN_CONFIG="$WORK/env-new.toml" OPS_BOARD_CONFIG="$WORK/env-old.toml" <<'PY'
from pullman import config
repo = pathlib.Path(os.environ["REPO"]).resolve()
home = pathlib.Path.home()
files = [
    ("PULLMAN_CONFIG", pathlib.Path(os.environ["PULLMAN_CONFIG"])),
    ("OPS_BOARD_CONFIG", pathlib.Path(os.environ["OPS_BOARD_CONFIG"])),
    ("pullman-file", repo / ".pullman.toml"),
    ("board-file", repo / ".board.toml"),
    ("pullman-personal", home / ".config" / "pullman" / "repo.toml"),
    ("ops-board-personal", home / ".config" / "ops-board" / "repo.toml"),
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
    if label.endswith("CONFIG"):
        del os.environ[label]
    else:
        path.unlink()
print("order", " ".join(order))
# Only the personal file is left, so a repo that holds no file of its own still runs.
files[5][1].write_text('name = "personal"\n')
for cwd in (repo, pathlib.Path(os.environ["WT"])):
    cfg = config.load(cwd=cwd)
    print("personal", cfg.name, cfg.repo_root == repo)
files[5][1].write_text('name = "personal"\nrepo_root = "/elsewhere"\n')
print("named", config.load(cwd=repo).repo_root)
files[5][1].unlink()
try:
    config.load(cwd=repo)
except config.ConfigError as exc:
    print("none", ".pullman.toml" in str(exc).split("Tried:")[1].split("Copy")[0],
          f"root as {config.DEFAULT_FILENAME}" in str(exc))
PY
)
expect "--config wins over everything" "explicit explicit" "$(sed -n 1p <<<"$OUT")"
expect "then PULLMAN_CONFIG, OPS_BOARD_CONFIG, .pullman.toml, .board.toml and the two personal files" \
    "order PULLMAN_CONFIG OPS_BOARD_CONFIG pullman-file board-file pullman-personal ops-board-personal" \
    "$(sed -n 2p <<<"$OUT")"
expect "a personal file alone configures the repo it is named after" "personal personal True" \
    "$(sed -n 3p <<<"$OUT")"
expect "and is found from a linked worktree of that repo too" "personal personal True" \
    "$(sed -n 4p <<<"$OUT")"
expect "a personal file that names its repo_root keeps it" "named /elsewhere" "$(sed -n 5p <<<"$OUT")"
expect "with no config, the error lists where it looked and names .pullman.toml" "none True True" \
    "$(sed -n 6p <<<"$OUT")"

section "the old environment names are still read, and the new ones win"

OUT=$(PYTHONPATH="$BOARD" python3 - 2>&1 <<'PY'
import os, subprocess, sys
from pullman import cli
got = []
for env in ({"PATCHLY_BOARD_TOKEN": "o" * 16}, {"PULLMAN_TOKEN": "n" * 16},
            {"PATCHLY_BOARD_TOKEN": "o" * 16, "PULLMAN_TOKEN": "n" * 16}):
    os.environ.pop("PATCHLY_BOARD_TOKEN", None)
    os.environ.pop("PULLMAN_TOKEN", None)
    os.environ.update(env)
    got.append(cli._configured_token()[0])
print("token", "".join(got))
ttl = "from pullman import workflow_poll; print(workflow_poll.SESSION_TTL)"
got = [subprocess.run([sys.executable, "-c", ttl], env=dict(os.environ, **env), text=True,
                      capture_output=True).stdout.strip()
       for env in ({"PATCHLY_BOARD_SESSION_TTL": "30"}, {"PULLMAN_SESSION_TTL": "60"},
                   {"PATCHLY_BOARD_SESSION_TTL": "30", "PULLMAN_SESSION_TTL": "60"})]
print("ttl", " ".join(got))
PY
)
expect "PULLMAN_TOKEN, and PATCHLY_BOARD_TOKEN when it is unset" "token onn" "$(sed -n 1p <<<"$OUT")"
expect "PULLMAN_SESSION_TTL, and PATCHLY_BOARD_SESSION_TTL when it is unset" "ttl 30.0 60.0 60.0" \
    "$(sed -n 2p <<<"$OUT")"

finish
