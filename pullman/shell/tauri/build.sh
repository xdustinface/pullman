#!/usr/bin/env bash
# Build the board's Tauri shell for one project, or with `--host` the one app
# for every repo: a double-clickable .app on macOS, a .deb and an AppImage on Linux.
#
#   pullman/shell/tauri/build.sh [--dry-run] [--host | <repo>]
#
# <repo>, `--host` and `PULLMAN_APP_BUNDLE_ID` are described in `../app.sh`, which
# resolves what the app is. `--dry-run` prints what would be built and stops before compiling.
# `PULLMAN_APP_DISABLE_DMABUF=1` bakes `WEBKIT_DISABLE_DMABUF_RENDERER=1` into a
# Linux build, for the blank window some NVIDIA drivers give.
#
# Needs the Tauri CLI (`cargo install tauri-cli --version '^2' --locked`), and on
# Linux the WebKitGTK 4.1 development packages.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# shellcheck source=../app.sh
source "$here/../app.sh"
board_app_resolve "$here/build" "$@" || exit
target_dir="${CARGO_TARGET_DIR:-$here/target}"

case "$(uname -s)" in
Darwin)
    bundles=app
    app="$out_dir/$app_name.app"
    products=("$app")
    ;;
Linux)
    bundles=deb,appimage
    app="$out_dir/$binary.deb"
    products=("$app" "$out_dir/$binary.AppImage")
    ;;
*)
    echo "board-app: the Tauri shell builds on macOS and Linux only." >&2
    exit 1
    ;;
esac

if [ -n "$dry_run" ]; then
    board_app_describe "$app"
    exit 0
fi

if ! (cd "$here" && cargo tauri --version) >/dev/null 2>&1; then
    echo "board-app: the Tauri CLI is missing. Install it with: cargo install tauri-cli --version '^2' --locked" >&2
    exit 1
fi

# What this build would produce, as one hash: the sources, the scripts, the
# values baked in and the toolchain. Unchanged means the app on disk is already
# the app that would be built, so its signature and every permission granted to
# it stay put. Kept beside the app, never inside it, so it cannot break the seal.
dmabuf="${PULLMAN_APP_DISABLE_DMABUF:-}"
stamp_file="$out_dir/.$binary.build-stamp"
stamp=$(
    {
        cd "$here"
        # The app compiles the host in, so the host's sources are the app's too.
        find build.rs build.sh Cargo.toml Cargo.lock Info.plist tauri.conf.json icons src ../../host/Cargo.toml ../../host/src -type f | sort | xargs cat
        # The host embeds the splash and its theme before a board is available.
        cat ../../web/board.css ../../web/js/theme.js ../../web/js/launch.js
        cat "$here/../app.sh" "$here/../signing.sh"
        printf '%s\0' "$repo_root" "$pullman_home" "$python_bin" "$board_path" "$bundle_id" "$app_name" "$dmabuf" "$host"
        printf '%s\0' "${PULLMAN_SIGN_NAME:-}" "${PULLMAN_SIGN_KEYCHAIN:-}" "${PULLMAN_SIGN_PASS_FILE:-}"
        rustc --version
        cargo tauri --version
    } | shasum -a 256 | cut -d' ' -f1
)
fresh=1
for product in "${products[@]}"; do
    [ -e "$product" ] || fresh=""
done
if [ -n "$fresh" ] && [ -f "$stamp_file" ] && [ "$(cat "$stamp_file")" = "$stamp" ]; then
    echo "board-app: unchanged, keeping $app"
    echo "board-app: (its signature, and every permission granted to it, stays put)"
    exit 0
fi

# Signed with a stable local identity from `signing.sh`, so macOS keeps its
# permission grants across rebuilds. Ad-hoc signing (`-`) is the fallback,
# because a board that will not build is far worse than a board that prompts.
identity=""
if [ "$(uname -s)" = Darwin ]; then
    # shellcheck source=../signing.sh
    if source "$here/../signing.sh" && identity=$(board_signing_identity); then
        :
    else
        echo "board-app: no local signing identity; ad-hoc signing instead." >&2
        echo "board-app: macOS will ask for its permissions again after each rebuild." >&2
        identity="-"
    fi
fi

overlay="$(mktemp "${TMPDIR:-/tmp}/pullman-tauri.XXXXXX")"
trap 'rm -f "$overlay"' EXIT
"$python_bin" - "$app_name" "$binary" "$bundle_id" "$identity" >"$overlay" <<'PY'
import json
import sys

app_name, binary, bundle_id, identity = sys.argv[1:]
config = {"productName": app_name, "mainBinaryName": binary, "identifier": bundle_id}
if identity:
    config["bundle"] = {"macOS": {"signingIdentity": identity}}
print(json.dumps(config))
PY

echo "board-app: building $bundles for $(uname -m)"
(
    cd "$here"
    PULLMAN_SHELL_HOST="$host" \
        PULLMAN_SHELL_REPO_ROOT="$repo_root" \
        PULLMAN_SHELL_HOME="$pullman_home" \
        PULLMAN_SHELL_PYTHON="$python_bin" \
        PULLMAN_SHELL_PATH="$board_path" \
        PULLMAN_SHELL_DISABLE_DMABUF="$dmabuf" \
        CARGO_TARGET_DIR="$target_dir" \
        cargo tauri build --bundles "$bundles" --config "$overlay"
)

bundle_dir="$target_dir/release/bundle"
mkdir -p "$out_dir"
if [ "$(uname -s)" = Darwin ]; then
    rm -rf "$app"
    ditto "$bundle_dir/macos/$app_name.app" "$app"
    # macOS caches an app's icon per bundle and misses a rebuild at the same path,
    # so the Dock and the app switcher keep the old icon. A newer bundle date and a
    # fresh registration make it read the icon again.
    lsregister=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister
    touch "$app"
    "$lsregister" -f "$app" ||
        echo "board-app: could not register $app with macOS, so it may show the old icon." >&2
    # The seal is checked rather than assumed. A signature that does not verify
    # costs a permission prompt every few seconds and says nothing about why.
    if ! codesign --verify --strict "$app" 2>/dev/null; then
        echo "board-app: WARNING: the signature does not verify:" >&2
        codesign --verify --strict --verbose=4 "$app" 2>&1 | sed 's/^/board-app:   /' >&2
        echo "board-app: macOS will re-ask for permissions until this is fixed." >&2
    fi
else
    cp "$bundle_dir/deb/$app_name"_*.deb "$out_dir/$binary.deb"
    cp "$bundle_dir/appimage/$app_name"_*.AppImage "$out_dir/$binary.AppImage"
fi
printf '%s' "$stamp" >"$stamp_file"

for product in "${products[@]}"; do
    echo "board-app: built $product"
done
[ -n "$host" ] || echo "board-app: repo root baked in: $repo_root"
echo "board-app: pullman baked in:   $pullman_home"
echo "board-app: python baked in:    $python_bin ($("$python_bin" -V 2>&1))"
echo "board-app: PATH baked in:      $board_path"
