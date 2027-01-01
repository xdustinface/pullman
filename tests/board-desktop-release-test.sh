#!/usr/bin/env bash
set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

PYTHONPATH="$SCRIPTS" python3 - "$TMPDIR" <<'PY'
import base64
import sys
from pathlib import Path

from desktop_release import ASSETS, config, manifest, stage_board, version

folder = Path(sys.argv[1])
stable = version("stable", "17", "1")
nightly = version("nightly", "17", "2")
assert nightly == f"{stable}-nightly.17.2"
for v, path in [(stable, "latest/download"), (nightly, "download/nightly")]:
    overlay = config(v, "public key")
    updater = overlay["plugins"]["updater"]
    assert updater["endpoints"] == [f"https://github.com/xdustinface/pullman/releases/{path}/latest.json"]
    assert updater["requireSignedVersion"] and updater["pubkey"] == "public key"
    assert overlay["bundle"]["createUpdaterArtifacts"]

def write_assets(v):
    for name in ASSETS.values():
        (folder / name).write_bytes(b"payload")
        (folder / (name + ".sig")).write_bytes(base64.b64encode(
            f"untrusted comment: signature\nbody\ntrusted comment: timestamp:1\tversion:{v}\nsig".encode()
        ))

write_assets(stable)
release = manifest(folder, stable, "changes")
assert release["version"] == stable and release["notes"] == "changes"
assert set(release["platforms"]) == {"darwin-aarch64", "linux-x86_64"}
for platform, asset in ASSETS.items():
    assert release["platforms"][platform]["url"].endswith(f"/download/v{stable}/{asset}")
try:
    manifest(folder, nightly, "changes")
except ValueError:
    pass
else:
    raise AssertionError("signed for another version")
write_assets(nightly)
release = manifest(folder, nightly, "changes")
assert "/download/nightly/" in release["platforms"]["linux-x86_64"]["url"]
(folder / ASSETS["darwin-aarch64"]).unlink()
try:
    manifest(folder, nightly, "changes")
except FileNotFoundError:
    pass
else:
    raise AssertionError("missing Mac update")
stage_board(folder / "board")
package = folder / "board/pullman"
assert (package / "converge.mjs").is_file()
assert (package / "plugin/skills/converge/loop.js").is_file()
assert (package / "plugin/scripts/converge-ci").is_file()
PY
pass "stable and nightly feeds require both platforms and matching signed versions"
(cd "$TMPDIR" && python3 -I board --help >/dev/null && python3 -I board setup --help >/dev/null)
pass "the staged board and setup start independently of the checkout"
PYTHONHOME="$TMPDIR/missing" python3 -I - "$TMPDIR/board" <<'PY'
import subprocess
import sys

sys.path.insert(0, sys.argv[1])  # -I ignores PYTHONPATH
from pullman import claude_driver, restart, repo_setup

for launch in (repo_setup.launcher(), restart.launcher(restart.home())):
    assert launch[1] == "-I", launch
    subprocess.run([*launch, "--help"], check=True, stdout=subprocess.DEVNULL)
subprocess.run(
    [*claude_driver.ClaudeDriver("rocket-cl-1").host_argv, "--help"],
    env=claude_driver._host_env(), check=True, stdout=subprocess.DEVNULL,
)
PY
pass "setup, worktree restarts and the agent host keep bundled Python isolated from PYTHONHOME"
finish
