#!/usr/bin/env bash
# Build the board's native shell for one project into a double-clickable .app.
#
#   pullman/shell/build.sh [--dry-run] [<repo>]
#
# <repo> and `PULLMAN_APP_BUNDLE_ID` are described in `app.sh`, which resolves
# what the app is. `--dry-run` prints what would be built and stops before compiling.
#
# One `swiftc` invocation and a hand-written Info.plist rather than an Xcode
# project or a SwiftPM manifest: the whole app is a single source file with no
# dependencies.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if ! command -v swiftc >/dev/null 2>&1; then
    echo "board-app: swiftc not found. Install the Xcode command line tools." >&2
    exit 1
fi

# shellcheck source=app.sh
source "$here/app.sh"
board_app_resolve "$here/build" "$@" || exit
app="$out_dir/$app_name.app"
macos_dir="$app/Contents/MacOS"
binary="$macos_dir/Pullman"

if [ -n "$dry_run" ]; then
    board_app_describe "$app"
    exit 0
fi

# What this build would produce, as one hash: the source, the scripts, the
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
        cat "$here/BoardShell.swift" "$here/build.sh" "$here/app.sh"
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
