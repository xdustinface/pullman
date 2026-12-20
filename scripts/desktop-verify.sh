#!/usr/bin/env bash
# Verify both signatures independently before publishing either platform.
set -euo pipefail
channel=${1:?stable or nightly}
notes=${2:?release notes}
sudo apt-get update
sudo apt-get install -y minisign
printf '%s' "${TAURI_SIGNING_PUBLIC_KEY:?}" | base64 -d >"$RUNNER_TEMP/updater.pub"
for asset in desktop/Pullman-linux-x86_64.AppImage desktop/Pullman-macOS-arm64.app.tar.gz; do
    base64 -d "$asset.sig" >"$RUNNER_TEMP/update.minisig"
    minisign -Vm "$asset" -p "$RUNNER_TEMP/updater.pub" -x "$RUNNER_TEMP/update.minisig"
done
test -s desktop/Pullman-macOS-arm64.dmg
python3 scripts/desktop_release.py manifest "$channel" desktop "$notes"
