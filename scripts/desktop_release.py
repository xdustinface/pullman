"""Prepare a Tauri release overlay and assemble its two signed update artifacts."""

from __future__ import annotations

import base64
import hashlib
import json
import os
import shutil
import sys
import tomllib
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SHELL = ROOT / "pullman/shell/tauri"
RELEASES = "https://github.com/xdustinface/pullman/releases"
ASSETS = {
    "darwin-aarch64": "Pullman-macOS-arm64.app.tar.gz",
    "linux-x86_64": "Pullman-linux-x86_64.AppImage",
}


def version(channel: str, run: str, attempt: str) -> str:
    base = tomllib.loads((ROOT / "pyproject.toml").read_text())["project"]["version"]
    if channel == "stable":
        return base
    if channel != "nightly":
        raise ValueError(channel)
    return f"{base}-nightly.{int(run)}.{int(attempt)}"


def config(v: str, key: str) -> dict:
    if not key.strip():
        raise ValueError("Set TAURI_SIGNING_PUBLIC_KEY")
    nightly = "-nightly." in v
    feed = "download/nightly" if nightly else "latest/download"
    return {
        "version": v,
        "identifier": "dev.pullman.nightly" if nightly else "dev.pullman.host",
        "productName": "Pullman Nightly" if nightly else "Pullman",
        "bundle": {
            "resources": {"build/runtime": "runtime"},
            "createUpdaterArtifacts": True,
            "macOS": {"hardenedRuntime": True, "bundleVersion": v.split("-")[0]},
        },
        "plugins": {
            "updater": {
                "pubkey": key.strip(),
                "requireSignedVersion": True,
                "endpoints": [f"{RELEASES}/{feed}/latest.json"],
            }
        },
    }


def stage_board(dest: Path) -> None:
    shutil.copytree(
        ROOT / "pullman",
        dest / "pullman",
        ignore=shutil.ignore_patterns("tauri", "host", "__pycache__", "*.pyc"),
    )
    for folder in ("skills/converge", "scripts"):
        shutil.copytree(ROOT / "plugin" / folder, dest / "pullman/plugin" / folder)
    for name in ("__main__.py", "LICENSE", "pyproject.toml"):
        shutil.copy2(ROOT / name, dest)


def manifest(folder: Path, v: str, notes: str) -> dict:
    tag = "nightly" if "-nightly." in v else f"v{v}"
    platforms = {}
    for target, asset in ASSETS.items():
        if not (folder / asset).stat().st_size:
            raise ValueError(f"empty {asset}")
        signature = (folder / f"{asset}.sig").read_text().strip()
        lines = base64.b64decode(signature, validate=True).decode().splitlines()
        if len(lines) != 4 or not lines[2].endswith(f"\tversion:{v}"):
            raise ValueError(f"{asset} was not signed for {v}")
        platforms[target] = {"signature": signature, "url": f"{RELEASES}/download/{tag}/{asset}"}
    return {"version": v, "notes": notes.strip(), "platforms": platforms}


def main() -> None:
    action, channel, *args = sys.argv[1:]
    v = version(channel, os.environ["GITHUB_RUN_NUMBER"], os.environ["GITHUB_RUN_ATTEMPT"])
    if action == "stage":
        runtime = SHELL / "build/runtime"
        stage_board(runtime / "board")
        overlay = config(v, os.environ["TAURI_SIGNING_PUBLIC_KEY"])
        (SHELL / "build/release.json").write_text(json.dumps(overlay))
    elif action == "manifest":
        folder, notes = map(Path, args)
        feed = manifest(folder, v, notes.read_text())
        (folder / "latest.json").write_text(json.dumps(feed, indent=2))
        with (folder / "SHA256SUMS").open("w") as sums:
            for path in sorted(folder.iterdir()):
                if path.name != "SHA256SUMS":
                    with path.open("rb") as stream:
                        digest = hashlib.file_digest(stream, "sha256").hexdigest()
                    print(f"{digest}  {path.name}", file=sums)
    else:
        raise ValueError(action)


if __name__ == "__main__":
    main()
