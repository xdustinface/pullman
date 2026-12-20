#!/usr/bin/env bash
# Used on fresh release runners only. Local builds still use shell/tauri/build.sh.
set -euo pipefail
channel=${1:?stable or nightly}
root=$(cd "$(dirname "$0")/.." && pwd)
cd "$root/pullman/shell/tauri"
runtime=$PWD/build/runtime
out=$root/desktop
mkdir -p "$runtime" "$out"
case "$(uname -s)-$(uname -m)" in
Darwin-arm64)
    target=aarch64-apple-darwin
    digest=d48c41b0e03bb060c3a87e18b00e4b1947671fb0286fa6c9066e1637f40c82c8
    bundles=app,dmg
    ;;
Linux-x86_64)
    target=x86_64-unknown-linux-gnu
    digest=ff74eb4cbfedf13968cb04545b4626bbcd1c05bf976f7dbaa625cb5143ef44b7
    bundles=appimage
    ;;
*) echo "Unsupported release runner" >&2; exit 1 ;;
esac

archive=cpython-3.13.18%2B20261215-$target-install_only_stripped.tar.gz
curl --fail --location --retry 3 -o build/python.tar.gz \
    "https://github.com/astral-sh/python-build-standalone/releases/download/20261215/$archive"
echo "$digest  build/python.tar.gz" | shasum -a 256 -c -
tar -xzf build/python.tar.gz -C "$runtime"
echo "python-$digest" >"$runtime/python-id"
python3 "$root/scripts/desktop_release.py" stage "$channel"

# Tauri signs the app. Import our Developer ID early so its nested code is
# already signed with the same identity when the outer bundle is sealed.
if [[ $target == *darwin ]]; then
    : "${APPLE_SIGNING_IDENTITY:?}" "${APPLE_ID:?}" "${APPLE_PASSWORD:?}" "${APPLE_TEAM_ID:?}"
    keychain="$RUNNER_TEMP/desktop.keychain-db"
    password=$(openssl rand -hex 32)
    security create-keychain -p "$password" "$keychain"
    security set-keychain-settings -lut 7200 "$keychain"
    security unlock-keychain -p "$password" "$keychain"
    security list-keychains -d user -s "$keychain" login.keychain-db
    printf '%s' "$DEVELOPER_ID_P12" | base64 -D >"$RUNNER_TEMP/developer.p12"
    security import "$RUNNER_TEMP/developer.p12" -k "$keychain" -P "$P12_PASSWORD" -T /usr/bin/codesign
    rm "$RUNNER_TEMP/developer.p12"
    security set-key-partition-list -S apple-tool:,apple:,codesign: -s -k "$password" "$keychain"
    unset DEVELOPER_ID_P12 P12_PASSWORD password
    while IFS= read -r -d '' file; do
        if [[ $(file -b "$file") == Mach-O* ]]; then
            codesign --force --options runtime --timestamp --sign "$APPLE_SIGNING_IDENTITY" "$file"
        fi
    done < <(find "$runtime/python" -type f -print0)
fi

cargo tauri build --ci --features distribution --bundles "$bundles" --config build/release.json -- --locked
bundle="$PWD/target/release/bundle"
if [[ $target == *darwin ]]; then
    apps=("$bundle"/macos/*.app)
    codesign --verify --deep --strict "${apps[0]}"
    xcrun stapler validate "${apps[0]}"
    cp "$bundle"/dmg/*.dmg "$out/Pullman-macOS-arm64.dmg"
    cp "$bundle"/macos/*.app.tar.gz "$out/Pullman-macOS-arm64.app.tar.gz"
    cp "$bundle"/macos/*.app.tar.gz.sig "$out/Pullman-macOS-arm64.app.tar.gz.sig"
    shipped="${apps[0]}/Contents/Resources/runtime"
else
    cp "$bundle"/appimage/*.AppImage "$out/Pullman-linux-x86_64.AppImage"
    cp "$bundle"/appimage/*.AppImage.sig "$out/Pullman-linux-x86_64.AppImage.sig"
    cd "$RUNNER_TEMP"
    "$out/Pullman-linux-x86_64.AppImage" --appimage-extract >/dev/null
    shipped=$(find "$PWD/squashfs-root/usr/lib" -mindepth 2 -maxdepth 2 -type d -name runtime)
    test -n "$shipped"
fi
# Exercise what the user downloads, including its relocated interpreter.
cd "$RUNNER_TEMP"
"$shipped/python/bin/python3.13" -IB "$shipped/board" setup --help
test -s "$shipped/board/pullman/web/index.html"
