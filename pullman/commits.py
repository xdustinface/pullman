"""Reads a pull request's own commits from the local repository."""

from __future__ import annotations

import subprocess

HISTORY_LIMIT = 30


def branch_history(root, pull: dict, remote: str = "origin") -> list[dict] | None:
    """Returns a pull request's own commits, newest first, or None when the head is unknown.

    Walks from the local head when there is one, so unpushed commits are listed and
    flagged, and stops at the base branch's remote ref.
    """
    local = (pull.get("local_head") or {}).get("sha")
    pushed = (pull.get("remote_head") or {}).get("sha")
    tip = local or pushed
    if not tip:
        return None
    stop = [f"^{remote}/{pull['base']}"] if pull.get("base") else []

    def git(*args: str) -> list[str] | None:
        try:
            proc = subprocess.run(  # noqa: S603 - fixed argv, shas come from the snapshot
                ["git", "-C", str(root), *args],
                capture_output=True,
                text=True,
                timeout=15,
                check=False,
            )
        except (OSError, subprocess.TimeoutExpired):
            return None
        return proc.stdout.splitlines() if proc.returncode == 0 else None

    lines = git("log", f"-n{HISTORY_LIMIT}", "--format=%H%x09%ct%x09%s", tip, *stop, "--")
    if lines is None:
        return None
    unpushed: set[str] = set()
    if local and pushed and local != pushed:
        # An unfetched remote head yields nothing here rather than flagging every
        # commit as unpushed.
        unpushed = set(git("rev-list", local, f"^{pushed}", *stop, "--") or [])
    commits = []
    for line in lines:
        sha, _, rest = line.partition("\t")
        stamp, _, subject = rest.partition("\t")
        commits.append(
            {
                "sha": sha,
                "subject": subject,
                "ts": float(stamp) if stamp.isdigit() else None,
                "unpushed": sha in unpushed,
            }
        )
    return commits
