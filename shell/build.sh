#!/usr/bin/env bash
# Build the ops board's native shell into a double-clickable .app.
#
# One `swiftc` invocation and a hand-written Info.plist rather than an Xcode
# project or a SwiftPM manifest: the whole app is a single source file with no
# dependencies, and this repo already pays for one hand-maintained .pbxproj
# without wanting a second.
#
# The repo root is baked into the bundle because a double-clicked .app gets no
# arguments and no useful working directory. A shell therefore belongs to the
# checkout that built it, which is what you want from a developer tool pointed
# at a specific tree.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo_root="$(cd "$here/../../.." && pwd)"

app_name="Patchly Board"
bundle_id="gold.patchly.board"
out_dir="${PATCHLY_BOARD_APP_OUT:-$here/build}"
app="$out_dir/$app_name.app"
macos_dir="$app/Contents/MacOS"
binary="$macos_dir/PatchlyBoard"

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
python_bin="${PATCHLY_BOARD_PYTHON:-$(command -v python3 || true)}"
if [ -z "$python_bin" ]; then
    echo "board-app: no python3 found. The board needs one with tomllib (3.11+)." >&2
    exit 1
fi
python_bin="$(cd "$(dirname "$python_bin")" && pwd)/$(basename "$python_bin")"
if ! "$python_bin" -c 'import tomllib' >/dev/null 2>&1; then
    echo "board-app: $python_bin ($("$python_bin" -V 2>&1)) has no tomllib, which the board needs." >&2
    echo "board-app: point PATCHLY_BOARD_PYTHON at a 3.11+ interpreter and rebuild." >&2
    exit 1
fi

# Bake this shell's PATH in for the same reason, one layer out: the interpreter
# is only the first thing launchd's PATH hides. The board itself shells out to
# `tmux` (the sessions), `gh` (the pull requests and the merge queue) and `just`
# (the build lanes), all of which live in Homebrew and none of which launchd's
# PATH can reach. A shell-launched board finds them and a Finder-launched one
# does not, so the app showed a board whose sessions refused with "tmux is not
# installed" while the rest of the page quietly rendered as though the machine
# had nothing on it. Baking the building shell's PATH means the app runs the
# board with the tools `just board` would have found, which is the whole promise
# of tying a built shell to the checkout that built it.
board_path="$PATH"
missing=""
for tool in tmux gh just; do
    command -v "$tool" >/dev/null 2>&1 || missing="$missing $tool"
done
if [ -n "$missing" ]; then
    echo "board-app: not on this shell's PATH:$missing. The board will run without them." >&2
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
    <string>PatchlyBoard</string>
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
    <key>PatchlyBoardRepoRoot</key>
    <string>$repo_root</string>
    <key>PatchlyBoardPython</key>
    <string>$python_bin</string>
</dict>
</plist>
PLIST

# Written with `plutil` rather than into the heredoc above: a PATH is a joined
# list of whatever directories this machine has accumulated, so it is the one
# baked value likely to carry an `&` or a `<` and turn the plist into garbage.
plutil -replace PatchlyBoardPath -string "$board_path" "$app/Contents/Info.plist"

plutil -lint "$app/Contents/Info.plist" >/dev/null

# Ad-hoc signing so macOS treats it as a stable identity across rebuilds rather
# than prompting about an unsigned binary on every launch.
codesign --force --sign - "$app" >/dev/null 2>&1 || {
    echo "board-app: codesign failed; the app will still run but macOS may prompt." >&2
}

echo "board-app: built $app"
echo "board-app: repo root baked in: $repo_root"
echo "board-app: python baked in:    $python_bin ($("$python_bin" -V 2>&1))"
echo "board-app: PATH baked in:      $board_path"
