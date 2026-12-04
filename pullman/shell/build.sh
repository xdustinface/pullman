#!/usr/bin/env bash
# Build the board's native shell for one project into a double-clickable .app.
#
#   pullman/shell/build.sh [--dry-run] [<repo>]
#
# <repo> is any checkout of the project, `$PWD` when omitted. Its config names the
# board, and the app is "Pullman · <name>" with a bundle id of its own, so each
# project keeps its own permission grants, cookies and window position.
# `PULLMAN_APP_BUNDLE_ID` sets the bundle id instead, so an app that already holds
# macOS permissions under another id keeps them.
# `--dry-run` prints what would be built and stops before compiling.
#
# One `swiftc` invocation and a hand-written Info.plist rather than an Xcode
# project or a SwiftPM manifest: the whole app is a single source file with no
# dependencies.
#
# The project's main checkout and this clone are baked into the bundle, because
# a double-clicked .app gets no arguments and no useful working directory.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
pullman_home="$(cd "$here/../.." && pwd)"

dry_run=""
if [ "${1:-}" = --dry-run ]; then
    dry_run=1
    shift
fi
repo="${1:-$PWD}"
if [ ! -d "$repo" ]; then
    echo "board-app: $repo is not a directory. Pass a checkout of the project." >&2
    exit 2
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "board-app: swiftc not found. Install the Xcode command line tools." >&2
    exit 1
fi

# Resolve the interpreter now and bake the absolute path in, rather than letting
# the app find one at launch. An app started from Finder gets launchd's PATH
# (/usr/bin:/bin:/usr/sbin:/sbin), where `python3` is Xcode's 3.9 — and the board
# imports `tomllib`, which is 3.11+. So `/usr/bin/env python3` produces a board
# that runs from a shell and dies from the Dock, which is the worst shape of bug
# to ship. Prove the candidate can do what the board needs before writing it.
python_bin="${PULLMAN_PYTHON:-${PATCHLY_BOARD_PYTHON:-$(command -v python3 || true)}}"
if [ -z "$python_bin" ]; then
    echo "board-app: no python3 found. The board needs one with tomllib (3.11+)." >&2
    exit 1
fi
python_bin="$(cd "$(dirname "$python_bin")" && pwd)/$(basename "$python_bin")"
if ! "$python_bin" -c 'import tomllib' >/dev/null 2>&1; then
    echo "board-app: $python_bin ($("$python_bin" -V 2>&1)) has no tomllib, which the board needs." >&2
    echo "board-app: point PULLMAN_PYTHON at a 3.11+ interpreter and rebuild." >&2
    exit 1
fi

# The board's name and the project's main checkout come from the config, read by
# the board's own loader, so the app runs exactly the board `pullman` would.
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
    exit 1
fi
name="$(sed -n 1p <<<"$board")"
repo_root="$(sed -n 2p <<<"$board")"

app_name="Pullman · $name"
bundle_id="${PULLMAN_APP_BUNDLE_ID:-dev.pullman.board.$name}"
if ! [[ "$bundle_id" =~ ^[A-Za-z0-9-]+(\.[A-Za-z0-9-]+)+$ ]]; then
    echo "board-app: '$bundle_id' is not a bundle id. Use reverse-DNS letters, digits and hyphens." >&2
    exit 2
fi
# Compatibility: the PATCHLY_BOARD_* names are still read. They go before publication.
out_dir="${PULLMAN_APP_OUT:-${PATCHLY_BOARD_APP_OUT:-$here/build}}"
app="$out_dir/$app_name.app"
macos_dir="$app/Contents/MacOS"
binary="$macos_dir/Pullman"

if [ -n "$dry_run" ]; then
    echo "app:       $app"
    echo "bundle id: $bundle_id"
    echo "repo root: $repo_root"
    echo "pullman:   $pullman_home"
    echo "python:    $python_bin"
    exit 0
fi

if ! command -v swiftc >/dev/null 2>&1; then
    echo "board-app: swiftc not found. Install the Xcode command line tools." >&2
    exit 1
fi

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
missing=""
for tool in zmx gh just; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if [ -n "$missing" ]; then
    echo "board-app: not on this shell's PATH:$missing. The board will run without them." >&2
fi

# What this build would produce, as one hash: the source, this script, the
# values baked into the bundle, and the compiler. Unchanged means the app on
# disk is already the app that would be built.
#
# Rebuilding regardless is what made macOS ask for permission every time. A
# signature is an identity, macOS records a grant against it, and a rebuild
# produces a new one — so an unnecessary rebuild silently threw away every
# answer given to every prompt.
stamp_file="$app/Contents/Resources/build-stamp"
stamp=$(
    {
        cat "$here/BoardShell.swift" "$here/build.sh"
        printf '%s\0%s\0%s\0%s\0%s\n' "$repo_root" "$pullman_home" "$python_bin" "$board_path" "$(swiftc --version 2>&1)"
    } | shasum -a 256 | cut -d' ' -f1
)
if [ -x "$binary" ] && [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$stamp" ]; then
    echo "board-app: unchanged, keeping $app"
    echo "board-app: (its signature — and every permission granted to it — stays put)"
    exit 0
fi

rm -rf "$app"
mkdir -p "$macos_dir" "$app/Contents/Resources"

echo "board-app: compiling for $(uname -m)"
swiftc -O \
    -target "$(uname -m)-apple-macos13.0" \
    -framework AppKit -framework WebKit \
    -o "$binary" \
    "$here/BoardShell.swift"

# NSAllowsLocalNetworking is required: the board serves plain HTTP on loopback,
# which App Transport Security blocks by default.
#
# NSLocalNetworkUsageDescription is what lets macOS ask for Local Network access
# at all. Without it the app is refused silently, and so is everything it starts:
# an adb server the device list starts can then reach no phone, every phone reads
# as gone, and pairing fails with "No route to host".
cat >"$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleName</key>
    <string>$app_name</string>
    <key>CFBundleDisplayName</key>
    <string>$app_name</string>
    <key>CFBundleIdentifier</key>
    <string>$bundle_id</string>
    <key>CFBundleExecutable</key>
    <string>Pullman</string>
    <key>CFBundlePackageType</key>
    <string>APPL</string>
    <key>CFBundleInfoDictionaryVersion</key>
    <string>6.0</string>
    <key>CFBundleShortVersionString</key>
    <string>1.0</string>
    <key>LSMinimumSystemVersion</key>
    <string>13.0</string>
    <key>NSHighResolutionCapable</key>
    <true/>
    <key>NSAppTransportSecurity</key>
    <dict>
        <key>NSAllowsLocalNetworking</key>
        <true/>
    </dict>
    <key>NSLocalNetworkUsageDescription</key>
    <string>The board lists, pairs and runs builds on the Android phones on this network.</string>
    <key>NSBonjourServices</key>
    <array>
        <string>_adb-tls-pairing._tcp</string>
        <string>_adb-tls-connect._tcp</string>
    </array>
    <key>PullmanRepoRoot</key>
    <string>$repo_root</string>
    <key>PullmanHome</key>
    <string>$pullman_home</string>
    <key>PullmanPython</key>
    <string>$python_bin</string>
</dict>
</plist>
PLIST

# Written with `plutil` rather than into the heredoc above: a PATH is a joined
# list of whatever directories this machine has accumulated, so it is the one
# baked value likely to carry an `&` or a `<` and turn the plist into garbage.
plutil -replace PullmanPath -string "$board_path" "$app/Contents/Info.plist"

plutil -lint "$app/Contents/Info.plist" >/dev/null

# Stamped before signing, not after. The signature seals every file in the
# bundle, so a file written afterwards is one `codesign --verify` reports as
# "a sealed resource is missing or invalid" — and an app whose signature does
# not verify has no identity for macOS to match a grant against. That put the
# App Data prompt back on a loop: the board polls Claude's transcripts every
# couple of seconds, and each read asked again, which is exactly the symptom
# the stable identity below was added to cure.
printf '%s' "$stamp" >"$stamp_file"

# Signed with a stable local identity, created once on this machine.
#
# Ad-hoc signing (`--sign -`) was the reason every permission prompt came back:
# it has no identity at all, so each build produced a different signature and
# macOS saw a brand-new app with nothing granted to it. The board reads Claude's
# own transcripts to decide whether a session can be resumed, so the App Data
# prompt it raises is one that has to be answered yes — and answered once.
#
# Falling back rather than failing: a board that will not build is far worse
# than a board that prompts.
# shellcheck source=signing.sh
if source "$here/signing.sh" && identity=$(board_signing_identity); then
    codesign --force --sign "$identity" "$app" >/dev/null 2>&1 || {
        echo "board-app: signing with $identity failed; falling back to ad-hoc." >&2
        codesign --force --sign - "$app" >/dev/null 2>&1 || true
    }
else
    echo "board-app: no local signing identity; ad-hoc signing instead." >&2
    echo "board-app: macOS will ask for its permissions again after each rebuild." >&2
    codesign --force --sign - "$app" >/dev/null 2>&1 || true
fi

# The seal is checked rather than assumed. A signature that does not verify
# costs a permission prompt every few seconds and says nothing about why, which
# is a long way to walk back from — and the only way it breaks is a file written
# into the bundle after the line above, which is easy to add and invisible until
# somebody wonders why macOS keeps asking.
if ! codesign --verify --strict "$app" 2>/dev/null; then
    echo "board-app: WARNING — the signature does not verify:" >&2
    codesign --verify --strict --verbose=4 "$app" 2>&1 | sed 's/^/board-app:   /' >&2
    echo "board-app: macOS will re-ask for permissions until this is fixed." >&2
fi

echo "board-app: built $app"
echo "board-app: repo root baked in: $repo_root"
echo "board-app: pullman baked in:   $pullman_home"
echo "board-app: python baked in:    $python_bin ($("$python_bin" -V 2>&1))"
echo "board-app: PATH baked in:      $board_path"
