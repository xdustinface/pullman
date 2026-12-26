#!/usr/bin/env bash
# Guard `platforms`, the one module that knows which operating system it is on.
#
# Every Linux path is driven against fixture `/proc` files and stand-in tools,
# so it runs the same on macOS as on Linux, and every macOS path against fake
# `sysctl`, `open` and `pbcopy`. The system is chosen by setting
# `platforms.SYSTEM`, never by where the suite happens to run.
#
# Run standalone:
#
#   bash tests/board-platform-test.sh
set -uo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

WORK="$PULLMAN_TEST_HOME/platform"
mkdir -p "$WORK"

OUT=$(cd "$WORK" && PYTHONPATH="$BOARD" WORK="$WORK" python3 - <<'PY' 2>&1
import json
import os
import stat
import time
from pathlib import Path
from unittest.mock import patch

from pullman import config
from pullman import platforms, server, state
from pullman.actions import desktop
from pullman.actions.common import ActionError

WORK = Path(os.environ["WORK"])
BIN = WORK / "bin"
BIN.mkdir()
BASE_PATH = os.environ["PATH"]


def check(what, ok):
    print(("ok   " if ok else "FAIL ") + what)


def tool(name, body):
    path = BIN / name
    path.write_text("#!/bin/sh\nPATH=/usr/bin:/bin\n" + body + "\n")
    path.chmod(path.stat().st_mode | stat.S_IXUSR)
    return path


def only_bin():
    """PATH holding the stand-ins alone, so no tool of the machine's is found instead."""
    os.environ["PATH"] = str(BIN)


def proc(name, files):
    root = WORK / name
    for rel, text in files.items():
        (root / rel).parent.mkdir(parents=True, exist_ok=True)
        (root / rel).write_text(text)
    return root


def raises(call, kind):
    try:
        call()
    except kind as exc:
        return str(exc)
    return None


# -- memory pressure ----------------------------------------------------------

platforms.SYSTEM = "linux"


def psi(some, full):
    return (
        f"some avg10={some:.2f} avg60=0.00 avg300=0.00 total=1\n"
        f"full avg10={full:.2f} avg60=0.00 avg300=0.00 total=1\n"
    )


levels = []
for name, text in {
    "calm": psi(0.4, 0.0),
    "warn": psi(12.0, 1.0),
    "some": psi(45.0, 2.0),
    "full": psi(15.0, 11.0),
}.items():
    platforms.PROC = proc(f"proc-{name}", {"pressure/memory": text})
    levels.append(platforms.memory_pressure())
check(
    "Linux pressure maps the stall share onto normal, warning and critical",
    levels == [platforms.NORMAL, platforms.WARNING, platforms.CRITICAL, platforms.CRITICAL],
)
platforms.PROC = proc("proc-bare", {"meminfo": ""})
check("a kernel without pressure stall information claims nothing", platforms.memory_pressure() is None)
check("nor does a reading with no `some` line", platforms.psi_level("full avg10=50.00") is None)

platforms.SYSTEM = "darwin"
only_bin()
tool("sysctl", 'case "$2" in kern.*) echo 4 ;; vm.*) echo "total = 2048.00M  used = 1012.50M  free = 1035.50M  (encrypted)" ;; esac')
check("macOS pressure comes from sysctl", platforms.memory_pressure() == platforms.CRITICAL)
check("and macOS swap too, in GB", platforms.swap_gb() == 1012.5 / 1024)
tool("sysctl", "echo 3")
check("a level sysctl does not define is not guessed at", platforms.memory_pressure() is None)
tool("sysctl", "exit 1")
check("and a sysctl that fails says nothing", platforms.memory_pressure() is None)
check(
    "sysctl swap reads either unit and nothing else",
    [platforms.sysctl_swap_gb("used = 3.50G"), platforms.sysctl_swap_gb("nothing")] == [3.5, None],
)

# -- the cores ----------------------------------------------------------------

platforms.SYSTEM = "linux"
ticks = []
for name, text in {
    # Waiting on a disk is idle time, and guest time is in user already.
    "full": "cpu  100 20 30 800 50 4 3 2 60 5\ncpu0 50 10 15 400 25 0 0 0 0 0\n",
    "old-kernel": "cpu 100 20 30 800\n",
    "empty": "",
    "short": "cpu 1 2 3\n",
    "words": "cpu a b c d\n",
    "other-line": "intr 1 2 3 4 5\n",
}.items():
    platforms.PROC = proc(f"proc-stat-{name}", {"stat": text})
    ticks.append(platforms.cpu_ticks())
check(
    "Linux core time is the `cpu` line of /proc/stat as busy and idle ticks, or nothing",
    ticks == [(159, 850), (150, 800), None, None, None, None],
)
platforms.PROC = WORK / "nowhere"
check("an unreadable /proc/stat says nothing", platforms.cpu_ticks() is None)
platforms.SYSTEM = "darwin"
read = platforms.cpu_ticks()
check(
    "macOS core time comes from the kernel, and a system without the call says nothing",
    (read is not None and min(read) >= 0 and sum(read) > 0) if os.uname().sysname == "Darwin" else read is None,
)

# -- swap ---------------------------------------------------------------------

platforms.SYSTEM = "linux"
platforms.PROC = proc(
    "proc-swap",
    {"meminfo": "MemTotal:  16000000 kB\nSwapTotal:  8388608 kB\nSwapFree:   6291456 kB\n"},
)
check("Linux swap in use is total less free", platforms.swap_gb() == 2.0)
platforms.PROC = proc("proc-noswap", {"meminfo": "SwapTotal: 0 kB\nSwapFree: 0 kB\n"})
check("a machine with no swap uses none", platforms.swap_gb() == 0.0)
platforms.PROC = WORK / "nowhere"
check("an unreadable meminfo says nothing", platforms.swap_gb() is None)

# -- orphans ------------------------------------------------------------------

platforms.PROC = proc("proc-pids", {"777/status": "", "999/status": ""})
rows = [
    {"pid": 777, "ppid": 1, "command": "/usr/lib/systemd/systemd --user"},
    # Another user's manager, which has no directory this user owns here.
    {"pid": 888, "ppid": 1, "command": "/lib/systemd/systemd --user"},
    {"pid": 999, "ppid": 1, "command": "/usr/lib/systemd/systemd --system"},
]
check(
    "on Linux the user's own systemd --user is an orphan's parent, beside init",
    platforms.orphan_parents(rows) == {0, 1, 777},
)
platforms.SYSTEM = "darwin"
check("on macOS only launchd is", platforms.orphan_parents(rows) == {0, 1})

# -- the clipboard ------------------------------------------------------------

platforms.SYSTEM = "linux"
only_bin()
copied = WORK / "copied"
# Forks a child that keeps the outputs open, as `xclip` and `wl-copy` do.
tool("wl-copy", f'cat >"{copied}.wl"; sleep 30 & exit 0')
tool("xclip", f'echo "$@" >"{copied}.xargs"; cat >"{copied}.x"; sleep 30 & exit 0')
os.environ.pop("WAYLAND_DISPLAY", None)
os.environ.pop("DISPLAY", None)
check("with no display there is no clipboard to offer", platforms.clipboard_argv() is None)
check(
    "and a copy says so rather than pretending",
    "no clipboard tool" in (raises(lambda: platforms.copy_text("x"), platforms.NotSupported) or ""),
)
os.environ["DISPLAY"] = ":0"
started = time.monotonic()
platforms.copy_text("on x")
check("an X session copies through xclip", (WORK / "copied.x").read_text() == "on x")
check("to the clipboard selection", (WORK / "copied.xargs").read_text().strip() == "-selection clipboard")
check("without waiting on the child it leaves serving", time.monotonic() - started < 10)
os.environ["WAYLAND_DISPLAY"] = "wayland-0"
platforms.copy_text("on wayland")
check("a Wayland session prefers wl-copy", (WORK / "copied.wl").read_text() == "on wayland")
tool("wl-copy", 'echo "no seat" >&2; exit 1')
check(
    "a copy that fails says what the tool said",
    raises(lambda: platforms.copy_text("x"), platforms.PlatformError) == "no seat",
)
os.environ.pop("WAYLAND_DISPLAY")
os.environ.pop("DISPLAY")
check("there is no pasteboard to read off macOS", platforms.read_clipboard() == ([], None))

platforms.SYSTEM = "darwin"
tool("pbcopy", f'cat >"{copied}.mac"')
platforms.copy_text("on mac")
check("macOS copies through pbcopy", (WORK / "copied.mac").read_text() == "on mac")

# The script's last argument is where it writes an image, less the suffix.
shot = WORK / "shot.txt"
shot.write_text("a file")
answer = WORK / "answer.json"
answer.write_text(json.dumps({"files": [str(shot), str(WORK / "gone.txt")]}))
tool("osascript", f'echo "$@" >"{copied}.osa"; cat "{answer}"')
check(
    "copied files are named as they are, leaving out any that no longer exist",
    platforms.read_clipboard() == ([str(shot)], None),
)
check(
    "in one call that reads the pasteboard from JavaScript",
    (WORK / "copied.osa").read_text().startswith("-l JavaScript -e"),
)
state.adopt(WORK / "board")
other = WORK / "notes one.txt"
other.write_bytes(b"second")
originals = [str(shot), str(other)]
answer.write_text(json.dumps({"files": originals}))

def clipboard_request(method, params):
    handler = object.__new__(server.BoardHandler)
    handler.command = method
    reply = {}
    handler._json = lambda status, body: reply.update(body)
    handler._clipboard_files(params)
    return reply["paths"]


check("GET and HEAD cannot request stored Finder copies",
      all(clipboard_request(method, {"store": ["1"]}) == originals for method in ("GET", "HEAD"))
      and not state.DROPS_DIR.exists())
check("ordinary pastes keep Finder paths", clipboard_request("POST", {"store": False}) == originals)
stored = [state.stored_drop(path) for path in clipboard_request("POST", {"store": True})]
shot.write_bytes(b"edited")
check("Chat gets independent copies of every Finder file in order",
      [p.read_bytes() for p in stored] == [b"a file", b"second"])
empty = WORK / "empty.log"
empty.touch()
answer.write_text(json.dumps({"files": [str(shot), str(empty), str(other)]}))
mixed = [state.stored_drop(path) for path in clipboard_request("POST", {"store": True})]
check("an empty Finder file keeps its name and position in a mixed paste",
      mixed[1].name == empty.name and [p.read_bytes() for p in mixed] == [b"edited", b"", b"second"])
answer.write_text(json.dumps({"files": [str(other)] * (desktop.MAX_CLIPBOARD_FILES + 1)}))
check("Chat limits the number of files per paste",
      "at most" in (raises(lambda: desktop.clipboard_files(store=True), ActionError) or ""))
answer.write_text(json.dumps({"files": originals}))
before = set(state.DROPS_DIR.iterdir())
with other.open("wb") as large:
    large.truncate(desktop.MAX_DROP_BYTES)
check("Finder copies share one upload budget per paste",
      "more than" in (raises(lambda: desktop.clipboard_files(store=True), ActionError) or ""))
check("a failed batch removes its earlier copies and leaves previous pastes alone",
      set(state.DROPS_DIR.iterdir()) == before and all(p.is_file() for p in stored))
with other.open("wb") as large:
    large.truncate(desktop.MAX_DROP_BYTES + 1)
answer.write_text(json.dumps({"files": [str(other)]}))
check("Finder copies obey the upload size limit",
      "more than" in (raises(lambda: desktop.clipboard_files(store=True), ActionError) or ""))
tool("osascript", 'for out; do :; done; case "$out" in */clipboard) printf "png bytes" >"$out.png";; esac; echo "{}"')
before = set(state.DROPS_DIR.iterdir())
check("GET and HEAD leave no clipboard image in the drops directory",
      all(clipboard_request(method, {}) == [] for method in ("GET", "HEAD"))
      and set(state.DROPS_DIR.iterdir()) == before)
with patch.object(desktop, "MAX_DROP_BYTES", 8), patch.object(Path, "read_bytes") as read:
    check("the board rejects oversized images before reading their bytes",
          "size limit" in (raises(lambda: clipboard_request("POST", {"store": True}), ActionError) or "")
          and not read.called)
stale = state.store_drop("old.txt", [b"old"])
os.utime(stale.parent, (0, 0))
for store in (False, True):
    image, = clipboard_request("POST", {"store": store})
    check("a pasted image sweeps the old drops too", not stale.exists())
    check(f"paste stores the clipboard image with store={store}", state.stored_drop(image).read_bytes() == b"png bytes")
check("an image comes back as its bytes and suffix", platforms.read_clipboard() == ([], (b"png bytes", "png")))
tool("osascript", 'for out; do :; done; : >"$out.png"; echo "{}"')
check("an empty image is no image", platforms.read_clipboard() == ([], None))
tool("osascript", 'echo "{}"')
check("a pasteboard holding neither answers nothing", platforms.read_clipboard() == ([], None))
tool("osascript", 'for out; do :; done; printf "half" >"$out.png"; echo "timed out" >&2; exit 1')
check("a script that fails answers nothing, even with an image half written", platforms.read_clipboard() == ([], None))
tool("osascript", 'echo "not json"')
check("nor does one that answers garbage", platforms.read_clipboard() == ([], None))

# -- revealing a path ---------------------------------------------------------

shown = WORK / "shown"
target = WORK / "folder" / "script.sh"
target.parent.mkdir()
target.write_text("echo never run\n")
tool("xdg-open", f'echo "$@" >"{shown}"')
tool("open", f'echo "$@" >"{shown}"')
platforms.SYSTEM = "linux"
platforms.reveal(target)
check(
    "Linux opens the parent folder, never the file, so a path can never execute",
    shown.read_text().strip() == str(target.parent),
)
platforms.reveal(target.parent)
check("Linux opens a folder itself, not its parent", shown.read_text().strip() == str(target.parent))
platforms.SYSTEM = "darwin"
platforms.reveal(target)
check("macOS selects the file itself with open -R", shown.read_text().strip() == f"-R {target}")
(BIN / "xdg-open").unlink()
platforms.SYSTEM = "linux"
check(
    "with no xdg-open there is nothing to reveal with",
    raises(lambda: platforms.reveal(target), platforms.NotSupported) is not None,
)

# -- an editor ----------------------------------------------------------------

from pullman import settings, state
from pullman.actions.common import ActionError
from pullman.actions.desktop import open_in_editor
from pullman.actions.preferences import settings_action

state.adopt(WORK / "state")
apps, home_apps = WORK / "Applications", WORK / "home" / "Applications"
apps.mkdir()
home_apps.mkdir(parents=True)
platforms.APPLICATION_DIRS = (str(apps), str(home_apps))


def editors():
    return [e["id"] for e in settings.installed_editors()]


platforms.SYSTEM = "linux"
check("off macOS no editor is offered", editors() == [] and settings.editor() is None)
platforms.SYSTEM = "darwin"
check("with no editor app only the system default is offered", editors() == ["default"])
(apps / "Cursor.app").mkdir()
(home_apps / "Visual Studio Code.app").mkdir()
check("an app in either applications folder is offered", editors() == ["cursor", "vscode", "default"])
check("without Zed the first installed editor is the default", settings.editor() == "cursor")
(apps / "Zed.app").mkdir()
check("Zed is the default once installed", settings.editor() == "zed")

said = settings_action({"editor": "vscode"}).message
check(
    "a chosen editor is stored and read back",
    said == "worktrees will open in VS Code"
    and settings.editor() == "vscode"
    and settings.load()["editor"] == "vscode",
)
for bad, why in (("zed; rm -rf /", "is not an editor"), ("sublime", "Sublime Text is not installed")):
    refused = raises(lambda b=bad: settings_action({"editor": b}), ActionError)
    check(
        f"{bad!r} is refused and the choice stands",
        refused is not None and why in refused and settings.editor() == "vscode",
    )
(home_apps / "Visual Studio Code.app").rmdir()
check("a chosen editor that was removed falls back to the default", settings.editor() == "zed")
settings_action({"editor": "cursor"})
settings_action({"editor": None})
check("clearing the choice goes back to the default", settings.editor() == "zed")

tree = (WORK / "worktree").resolve()
tree.mkdir()
check(
    "the command is an argv list naming the app",
    platforms.open_in_argv(tree, "Zed") == [str(BIN / "open"), "-a", "Zed", str(tree)]
    and platforms.open_in_argv(tree, None) == [str(BIN / "open"), str(tree)],
)
shown.unlink(missing_ok=True)
said = open_in_editor({"path": str(tree)}).message
check(
    "a worktree opens in the chosen editor",
    said == "opened worktree in Zed" and shown.read_text().strip() == f"-a Zed {tree}",
)
settings_action({"editor": "default"})
open_in_editor({"path": str(tree)})
check("the system default opens the folder with no app named", shown.read_text().strip() == str(tree))
shown.unlink()
for what, bad, why in (
    ("a relative path", "worktree", "only absolute paths"),
    ("a missing path", str(WORK / "gone"), "does not exist"),
    ("a file", str(target), "not a folder"),
    ("an app bundle", str(apps / "Cursor.app"), "not a folder"),
):
    refused = raises(lambda b=bad: open_in_editor({"path": b}), ActionError)
    check(f"{what} is refused", refused is not None and why in refused)
check("and nothing was opened for any of them", not shown.exists())
platforms.SYSTEM = "linux"
refused = raises(lambda: open_in_editor({"path": str(tree)}), ActionError)
check("a machine with no editor says so", refused is not None and "no editor" in refused)

# -- a terminal window --------------------------------------------------------

session = ["/bin/bash", "/opt/attach-session.sh", "demo-pr-1", "/usr/bin/zmx"]
check(
    "a template's {command} is replaced by the command's own words",
    platforms.terminal_argv(("kitty", "--hold", "{command}"), session)
    == ["kitty", "--hold", *session],
)
opened = WORK / "opened"
# Renamed into place, so the poll below never reads the file half written.
emulator = tool("fake-term", f'echo "$@" >"{opened}.tmp" && mv "{opened}.tmp" "{opened}"')
platforms.open_terminal((str(emulator), "-e", "{command}"), session)
for _ in range(100):
    if opened.exists():
        break
    time.sleep(0.05)
check(
    "a configured emulator is started on the session's command",
    opened.exists() and opened.read_text().strip() == "-e " + " ".join(session),
)
check("`none` offers no terminal", not platforms.can_open_terminal("none"))
check(
    "and opening one says so",
    raises(lambda: platforms.open_terminal("none", session), platforms.NotSupported) is not None,
)
check("iTerm is never offered off macOS", not platforms.can_open_terminal("iterm"))
check("nor an emulator that is not installed", not platforms.can_open_terminal(("nope", "{command}")))
check("Linux opens none by default", platforms.default_terminal() == "none")
platforms.SYSTEM = "darwin"
check("macOS defaults to iTerm", platforms.default_terminal() == "iterm")

# -- the Android SDK ----------------------------------------------------------

sdk = WORK / "sdk"
(sdk / "platform-tools").mkdir(parents=True)
adb = sdk / "platform-tools" / "adb"
adb.write_text("#!/bin/sh\n")
adb.chmod(0o755)
tool("adb", "exit 0")
os.environ["ANDROID_HOME"] = str(sdk)
check("the SDK ANDROID_HOME names comes first", platforms.android_tool("platform-tools/adb") == str(adb))
os.environ.pop("ANDROID_HOME")
os.environ["ANDROID_SDK_ROOT"] = str(sdk)
check("then ANDROID_SDK_ROOT", platforms.android_tool("platform-tools/adb") == str(adb))
os.environ.pop("ANDROID_SDK_ROOT")
check("then PATH", platforms.android_tool("platform-tools/adb") == str(BIN / "adb"))
platforms.SYSTEM = "linux"
check("and nothing at all is None", platforms.android_tool("emulator/emulator") is None)

# -- what the page is told ----------------------------------------------------

only_bin()
for name in ("xdg-open", "open", "pbcopy", "wl-copy", "xclip"):
    (BIN / name).unlink(missing_ok=True)
platforms.SYSTEM = "linux"
check(
    "a bare Linux machine offers no desktop control at all",
    platforms.capabilities("none") == {"clipboard": False, "reveal": False, "terminal": False},
)
tool("xdg-open", "exit 0")
tool("xclip", "exit 0")
os.environ["DISPLAY"] = ":0"
check(
    "and each one it can serve is offered",
    platforms.capabilities((str(emulator), "{command}"))
    == {"clipboard": True, "reveal": True, "terminal": True},
)
platforms.SYSTEM = "sunos5"
check(
    "a system nobody wrote a path for offers nothing and reads nothing",
    platforms.capabilities("iterm") == {"clipboard": False, "reveal": False, "terminal": False}
    and platforms.memory_pressure() is None
    and platforms.cpu_ticks() is None
    and platforms.swap_gb() is None,
)
os.environ["PATH"] = BASE_PATH

# -- `[sessions] terminal` ----------------------------------------------------


def terminal(body):
    return config.parse(f'name = "demo"\n{body}'.encode(), None, WORK).terminal


platforms.SYSTEM = "linux"
check("a config naming no terminal gets the system's default", terminal("") == "none")
check("`none` is kept", terminal('[sessions]\nterminal = "none"') == "none")
check(
    "an argv template is kept as given",
    terminal('[sessions]\nterminal = ["kitty", "{command}"]') == ("kitty", "{command}"),
)
for body in (
    '[sessions]\nterminal = ["kitty"]',
    '[sessions]\nterminal = ["{command}"]',
    '[sessions]\nterminal = ["kitty", "{command}", "{command}"]',
    '[sessions]\nterminal = "konsole"',
):
    check(
        f"a template that cannot run a session is refused: {body.splitlines()[1]}",
        raises(lambda b=body: terminal(b), config.ConfigError) is not None,
    )
PY
)
while IFS= read -r line; do
    case "$line" in
    "ok   "*) pass "${line#ok   }" ;;
    "FAIL "*) fail "${line#FAIL }" ;;
    *) [ -n "$line" ] && fail "unexpected output: $line" ;;
    esac
done <<<"$OUT"

section "the page hides what the machine cannot do"

# A path in a terminal is only a link where the board can show it, and a copy
# button only where it can copy. Elsewhere the control is absent, not an error.
grep -q 'if (!TERM || !desktopCan("reveal")) return undefined;' "$PAGE_SRC" &&
    grep -q 'classList.toggle("no-copy", !desktopCan("clipboard"))' "$PAGE_SRC" &&
    grep -q '^\.no-copy \[data-copy\]:not(\.prnum) { display: none; }' "$PAGE_SRC" &&
    grep -q '^\.no-copy \.prnum\[data-copy\] { pointer-events: none; }' "$PAGE_SRC" \
    && pass "path links and copy buttons follow the board's desktop capabilities" \
    || fail "a desktop control is drawn whether or not the machine can serve it"

# The editor picker lists what the board found installed, and the pull request
# view offers its button only for a branch with a worktree.
if have node "the editor picker cannot be driven"; then
    OUT=$(page_js - 2>&1 <<'JS'
const check = (name, ok) => console.log((ok ? "ok   " : "FAIL ") + name);
el("settings").hidden = true;
STATE = { settings: { editor: null, editors: [] } };
openSettings("sessions");
check("a machine with no editor offers no picker and says why",
  !el("settings-pane").innerHTML.includes("data-setting=\"editor\"")
    && el("settings-pane").innerHTML.includes("No editor the board can open") && boardEditor() === null);
STATE = { settings: { editor: "cursor", editors: [{ id: "zed", label: "Zed" }, { id: "cursor", label: "Cursor" }] } };
renderSettings();
const picker = /data-setting="editor">.*?<\/select>/.exec(el("settings-pane").innerHTML)[0];
check(
  "the picker offers each installed editor and shows the chosen one",
  (picker.match(/<option/g) || []).length === 2 && picker.includes('value="cursor" selected')
    && boardEditor().label === "Cursor",
);
const pull = { number: 7, branch: "feat/x", state: "OPEN" };
PRVIEW = "7";
STATE.pulls = [pull];
check("a listed pull request with no worktree offers Open in, and says it checks the branch out first",
  pullBranchRow(pull).includes('id="pv-editor"') && pullBranchRow(pull).includes("Checks the branch out into a new worktree first"));
pull.worktree = "/w/x";
check("one with a worktree names it", pullBranchRow(pull).includes("Opens /w/x to read its code"));
STATE.pulls = [];
check("one the board does not list has no button", !pullBranchRow(pull).includes("pv-editor"));
STATE.worktrees = [{ branch: "feat/task", path: "/w/task" }];
WORK_CARDS.t1 = { branch: "feat/task" };
WORK_CARDS.t2 = { branch: "feat/other" };
check("a task offers the worktree of its branch, and nothing while it has none",
  taskFacts({ id: "t1" }).includes("Opens /w/task to read its code") && !taskFacts({ id: "t2" }).includes("pv-editor"));
JS
)
    while IFS= read -r line; do
        case "$line" in
        "ok   "*) pass "${line#ok   }" ;;
        "FAIL "*) fail "${line#FAIL }" ;;
        *) [ -n "$line" ] && fail "unexpected output: $line" ;;
        esac
    done <<<"$OUT"
fi

finish
