"""Reads a pull request's own commits from the local repository."""

from __future__ import annotations

import collections
import re
import secrets
import subprocess
import threading
import time
from contextlib import contextmanager
from contextvars import ContextVar
from pathlib import Path

from .providers import read_capped, read_slot
from .providers.github import BLOB_MAX_BYTES, PATCH_MAX_CHARS, diff_path, unquote_path

HISTORY_LIMIT = 100
# The changed paths listed with one commit, for the page's filter.
PATHS_MAX = 200
# The patches sent with one commit, so a vendored dependency tree cannot stall the page.
COMMIT_MAX_CHARS = 5 * PATCH_MAX_CHARS
# The files listed with one commit, as many as GitHub lists for a pull request.
COMMIT_FILES_MAX = 3000
# The changed lines up to which a commit's patches are read at all.
COMMIT_LINES_MAX = 100_000
# The bytes of a commit's patches held in memory, since a few lines can be huge.
COMMIT_READ_MAX = 4 * COMMIT_MAX_CHARS
# Cap the log, file names and statistics before splitting them into records.
HISTORY_READ_MAX = 8 * 1024 * 1024
SHA = re.compile(r"[0-9a-f]{40}")

# A commit message can hold any byte except NUL, so the separators cannot be guessable.
_MARK = secrets.token_hex(8)
_RECORD, _FIELD = f"\x1e{_MARK}", f"\x1f{_MARK}"
# The author's name only, never an email address.
_LOG_FORMAT = f"--format={_RECORD}%H{_FIELD}%P{_FIELD}%ct{_FIELD}%aN{_FIELD}%s{_FIELD}%b{_FIELD}"
# The user's git config must not change what a diff looks like.
_PLAIN = [
    "--no-show-signature",
    "--no-ext-diff",
    "--no-textconv",
    "--diff-algorithm=myers",
    "--indent-heuristic",
    "-O/dev/null",
    "-M",
]
_ADDRESS = re.compile(r" ?<[^<>\s@]+@[^<>\s]+>")


# All Git commands in one request share this deadline, including merge counts.
_HISTORY_DEADLINE: ContextVar[float | None] = ContextVar("history_deadline", default=None)


class HistoryTimeout(TimeoutError):
    """A Git command or the whole request ran out of time."""


@contextmanager
def history_budget(seconds: float = 45):
    deadline = _HISTORY_DEADLINE.set(time.monotonic() + seconds)
    try:
        yield
    finally:
        _HISTORY_DEADLINE.reset(deadline)


# How many requests may run Git at once. The others are refused rather than queued.
_HISTORY_SLOTS = threading.BoundedSemaphore(4)


def history_slot():
    """Holds one history slot. Never wait for GitHub or write a response inside it."""
    return read_slot(_HISTORY_SLOTS, "Busy reading Git history. Try again.")


class HistoryTooLarge(RuntimeError):
    """The history metadata exceeded the per-command byte limit."""


def _git(root, *args: str, timeout: float = 15.0) -> str | None:
    """Returns bounded git metadata, or None when the command failed."""
    raw = _read_git(root, args, HISTORY_READ_MAX, timeout)
    if raw is None:
        return None
    if len(raw) > HISTORY_READ_MAX:
        raise HistoryTooLarge("This pull request has too much Git history to display.")
    return raw.decode("utf-8", "replace")


def has_commit(root, sha: str) -> bool:
    """Can local history use this exact commit?"""
    return bool(SHA.fullmatch(sha) and _git(root, "cat-file", "-t", sha) == "commit\n")


def history_tip(pull: dict) -> str | None:
    """Prefer the worktree, then the pushed commit, including on a retained card."""
    return (
        (pull.get("local_head") or {}).get("sha")
        or (pull.get("remote_head") or {}).get("sha")
        or pull.get("head_sha")
    )


def target_tip(root, pull: dict, remote: str = "origin") -> str | None:
    """Returns the commit the target branch was last fetched at, or None when it never was."""
    ref = f"refs/remotes/{remote}/{pull.get('base')}^{{commit}}"
    found = _git(root, "rev-parse", "--verify", "--quiet", "--end-of-options", ref)
    return (found or "").strip() or None


def _ends(pull: dict, remote: str) -> tuple[str | None, list[str]]:
    """Returns the head a pull request's commits are walked from and the bases they stop at."""
    tip = history_tip(pull)
    if pull.get("history_bases"):
        return tip, pull["history_bases"]
    # A PR read from GitHub can outlive its target branch or already be on it.
    if SHA.fullmatch(pull.get("base_sha") or ""):
        return tip, [pull["base_sha"]]
    return tip, [f"refs/remotes/{remote}/{pull['base']}"] if pull.get("base") else []


def _own(tip: str, bases: list[str]) -> list[str]:
    """Returns the arguments naming the commits from `tip` that are on none of `bases`."""
    return ["--end-of-options", tip, *_without(bases), "--"]


def _without(bases: list[str]) -> list[str]:
    return [f"^{base}" for base in bases]


def _log(root, revisions: list[str]) -> str | None:
    """Returns the log of `revisions` with each commit's changed files, or None when unreadable.

    A merge lists the files settled by hand in it. Git before 2.36 cannot work those out, so
    there a merge lists none.
    """
    for merges in ("remerge", "off"):
        out = _git(
            root,
            "-c",
            "core.quotePath=false",
            "log",
            "-z",
            f"-n{HISTORY_LIMIT}",
            "--first-parent",
            f"--diff-merges={merges}",
            "--numstat",
            "--no-notes",
            "--encoding=UTF-8",
            *_PLAIN,
            _LOG_FORMAT,
            *revisions,
            timeout=30,
        )
        if out is not None:
            return out
    return None


def _changes(block: str) -> list[tuple[str, int, int]]:
    """Returns `(path, added, removed)` for each entry of a `--numstat -z` block."""
    tokens = block.lstrip("\x00\n").split("\x00")
    changes = []
    at = 0
    while at < len(tokens):
        added, _, rest = tokens[at].partition("\t")
        removed, tab, path = rest.partition("\t")
        at += 1
        if not tab:
            continue
        if not path:
            # A rename names its old and its new path in the two entries after it.
            path = tokens[at + 1] if at + 1 < len(tokens) else ""
            at += 2
        # A binary file counts no lines.
        changes.append(
            (path, int(added) if added.isdigit() else 0, int(removed) if removed.isdigit() else 0)
        )
    return changes


def _folders_only(root, tip: str, tops: set[str]) -> set[str]:
    """Returns the top-level folders in `tops` that hold nothing but folders at `tip`."""
    if not tops:
        return set()
    listed = _git(
        root, "ls-tree", "-z", "--end-of-options", tip, "--", *sorted(f"{top}/" for top in tops)
    )
    kinds: dict[str, set[str]] = collections.defaultdict(set)
    for entry in (listed or "").split("\x00"):
        meta, tab, path = entry.partition("\t")
        if tab and "/" in path:
            kinds[path.split("/", 1)[0]].add(meta.split(" ")[1])
    return {top for top, found in kinds.items() if found == {"tree"}}


def area_of(path: str, folders_only: set[str], project: str) -> str:
    """Returns the part of the code `path` belongs to, or "" for a file at the top level.

    That is the top-level folder, or the folder below it when the top-level one holds only
    folders. A leading project name is dropped, so `crates/rocket-api` reads `api`.
    """
    parts = path.split("/")
    if len(parts) < 2:
        return ""
    name = parts[1] if parts[0] in folders_only and len(parts) > 2 else parts[0]
    for prefix in (f"{project}-", f"{project}_"):
        if project and name.startswith(prefix) and len(name) > len(prefix):
            return name[len(prefix) :]
    return name


def _merged_in(root, parents: list[str], bases: list[str]) -> tuple[int, bool]:
    """Returns how many commits a merge brought in, and whether all of them are on `bases`."""
    others = parents[1:]
    count = _git(root, "rev-list", "--count", "--end-of-options", *others, f"^{parents[0]}", "--")
    brought = int(count) if count and count.strip().isdigit() else 0
    if not bases or not brought:
        return brought, False
    off = _git(
        root,
        "rev-list",
        "--count",
        "--end-of-options",
        *others,
        f"^{parents[0]}",
        *_without(bases),
        "--",
    )
    return brought, bool(off) and off.strip() == "0"


def branch_history(
    root, pull: dict, remote: str = "origin", project: str = ""
) -> list[dict] | None:
    """Returns a pull request's own commits, newest first, or None when the head is unknown.

    Walks the first parents from the local head when there is one, so unpushed commits are
    listed and flagged, and stops at the base branch's remote ref. A commit merged in from
    another branch is counted on its merge, not listed. `project` is the repo's name, which
    `area_of` drops from the parts of the code.
    """
    tip, bases = _ends(pull, remote)
    log = _log(root, _own(tip, bases)) if tip else None
    if log is None:
        return None
    local = (pull.get("local_head") or {}).get("sha")
    pushed = (pull.get("remote_head") or {}).get("sha")
    unpushed: set[str] = set()
    if local and pushed and local != pushed:
        # An unfetched remote head yields nothing here rather than flagging every
        # commit as unpushed.
        ahead = _git(root, "rev-list", f"^{pushed}", *_own(local, bases))
        unpushed = set((ahead or "").split())
    read = []
    for record in log.split(_RECORD)[1:]:
        fields = record.split(_FIELD)
        if len(fields) < 7:
            continue
        sha, parents, stamp, author, subject = fields[:5]
        read.append(
            (
                sha,
                parents.split(),
                stamp,
                author,
                subject,
                _FIELD.join(fields[5:-1]),
                _changes(fields[-1]),
            )
        )
    tops = {path.split("/", 1)[0] for entry in read for path, _, _ in entry[6] if "/" in path}
    folders_only = _folders_only(root, tip, tops)
    commits = []
    for sha, parents, stamp, author, subject, body, changes in read:
        merge = len(parents) > 1
        brought, from_base = _merged_in(root, parents, bases) if merge else (0, False)
        size: collections.Counter[str] = collections.Counter()
        for path, added, removed in changes:
            size[area_of(path, folders_only, project)] += added + removed + 1
        commits.append(
            {
                "sha": sha,
                "subject": subject,
                "body": _ADDRESS.sub("", body).strip(),
                "author": author,
                "ts": float(stamp) if stamp.isdigit() else None,
                "unpushed": sha in unpushed,
                "merge": merge,
                "brought": brought,
                "from_base": from_base,
                "files": len(changes),
                "additions": sum(added for _, added, _ in changes),
                "deletions": sum(removed for _, _, removed in changes),
                # The part with the most changed lines first.
                "areas": [name for name, _ in sorted(size.items(), key=lambda kv: (-kv[1], kv[0]))],
                "paths": [path for path, _, _ in changes[:PATHS_MAX]],
            }
        )
    return commits


def _after(lines: list[str], mark: str) -> str | None:
    """Returns what follows `mark` on the first line that starts with it."""
    return next((line[len(mark) :] for line in lines if line.startswith(mark)), None)


def _file(section: str) -> dict:
    """Returns one file of a commit from its section of a raw git diff."""
    header, found, hunks = section.partition("\n@@ ")
    lines = header.split("\n")
    old, new = _after(lines, "--- "), _after(lines, "+++ ")
    previous, moved = _after(lines, "rename from "), _after(lines, "rename to ")
    if new is not None:
        path = diff_path(old if new == "/dev/null" and old else new)
    elif moved is not None:
        path = unquote_path(moved)
    else:
        # Without hunks only the first line names the file, as `a/<path> b/<path>`.
        path = diff_path(lines[0][: (len(lines[0]) - 1) // 2])
    if _after(lines, "new file mode") is not None:
        status = "added"
    elif _after(lines, "deleted file mode") is not None:
        status = "removed"
    else:
        status = "renamed" if previous else "modified"
    patch = "@@ " + hunks.removesuffix("\n") if found else None
    marks = collections.Counter(line[:1] for line in (patch or "").split("\n"))
    return {
        "path": path,
        "previous": unquote_path(previous) if previous is not None else None,
        "status": status,
        "additions": marks["+"],
        "deletions": marks["-"],
        "patch": patch if patch is None or len(patch) <= PATCH_MAX_CHARS else None,
    }


def _show_args(sha: str, *options: str) -> list[str]:
    """Returns the git arguments that show commit `sha` without its message."""
    return [
        "-c",
        "core.quotePath=false",
        "show",
        "--format=",
        *options,
        "--diff-merges=off",
        *_PLAIN,
        "--end-of-options",
        sha,
        "--",
    ]


def _show(root, sha: str, *options: str) -> str | None:
    """Returns what `git show` printed of commit `sha`, or None when it failed."""
    return _git(root, *_show_args(sha, *options), timeout=30)


def _read_patches(root, sha: str) -> bytes | None:
    """Returns the patches of commit `sha`, or None when git failed.

    Reading stops one byte past `COMMIT_READ_MAX`, so a longer answer means they are too large.
    """
    args = _show_args(
        sha,
        "--patch",
        "--no-color",
        "--submodule=short",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        # Not in `_PLAIN`: `-U3` makes `git log --numstat` print the patches too.
        "-U3",
        "--inter-hunk-context=0",
    )
    return _read_git(root, args, COMMIT_READ_MAX, 30)


def _read_git(root, args, limit: int, timeout: float) -> bytes | None:
    """Returns at most one byte past `limit`, so callers can tell an overflow, or None on failure.

    Raises HistoryTimeout when either the command or the whole request ran out of time.
    """
    deadline = _HISTORY_DEADLINE.get()
    if deadline is not None:
        timeout = min(timeout, deadline - time.monotonic())
        if timeout <= 0:
            raise HistoryTimeout("Git history took too long to read.")
    try:
        status, out, _ = read_capped(["git", "-C", str(root), *args], limit, timeout)
    except OSError:
        return None
    except subprocess.TimeoutExpired as exc:
        raise HistoryTimeout("Git history took too long to read.") from exc
    return out if status == 0 or len(out) > limit else None


def _kinds(block: str) -> dict[str, tuple[str, str | None]]:
    """Returns each path's status and old path from a `--name-status -z` block."""
    kinds: dict[str, tuple[str, str | None]] = {}
    tokens = iter(block.lstrip("\x00\n").split("\x00")[:-1])
    for letter in tokens:
        path, previous = next(tokens, ""), None
        if letter.startswith("R"):
            # A rename names its old path first.
            path, previous = next(tokens, ""), path
        status = {"A": "added", "D": "removed", "R": "renamed"}.get(letter[:1], "modified")
        kinds[path] = status, previous
    return kinds


def _files_without_patches(
    root, sha: str, changes: list[tuple[str, int, int]]
) -> list[dict] | None:
    """Returns the first files of commit `sha` from its `changes`, or None when git failed."""
    named = _show(root, sha, "-z", "--name-status")
    if named is None:
        return None
    kinds = _kinds(named)
    files = []
    for path, added, removed in changes[:COMMIT_FILES_MAX]:
        status, previous = kinds.get(path, ("modified", None))
        files.append(
            {
                "path": path,
                "previous": previous,
                "status": status,
                "additions": added,
                "deletions": removed,
                "patch": None,
            }
        )
    return files


def _lists(root, pull: dict, sha: str, remote: str) -> bool:
    """Whether `branch_history` lists commit `sha` for `pull`."""
    if not SHA.fullmatch(sha):
        return False
    tip, bases = _ends(pull, remote)
    if not tip:
        return False
    own = _git(root, "rev-list", f"-n{HISTORY_LIMIT}", "--first-parent", *_own(tip, bases))
    return own is not None and sha in own.split()


def commit_files(root, pull: dict, sha: str, remote: str = "origin") -> list[dict] | None:
    """Returns the files commit `sha` changed with their patches, or None when it cannot be read.

    Only a commit `branch_history` lists for `pull` is read, so no other object in the
    repository can be asked for. A merge has no files of its own. A file without a patch is
    binary, only renamed, too large, or past `COMMIT_MAX_CHARS` for the whole commit. A commit
    past `COMMIT_FILES_MAX`, `COMMIT_LINES_MAX` or `COMMIT_READ_MAX` lists its first files, all
    without patches.
    """
    if not _lists(root, pull, sha, remote):
        return None
    counts = _show(root, sha, "-z", "--numstat")
    if counts is None:
        return None
    changes = _changes(counts)
    changed_lines = sum(added + removed for _, added, removed in changes)
    if len(changes) > COMMIT_FILES_MAX or changed_lines > COMMIT_LINES_MAX:
        return _files_without_patches(root, sha, changes)
    raw = _read_patches(root, sha)
    if raw is None:
        return None
    if len(raw) > COMMIT_READ_MAX:
        return _files_without_patches(root, sha, changes)
    diff = raw.decode("utf-8", "replace")
    files = [_file(section) for section in ("\n" + diff).split("\ndiff --git ")[1:]]
    left = COMMIT_MAX_CHARS
    for file in files:
        size = len(file["patch"] or "")
        if size > left:
            file["patch"] = None
        else:
            left -= size
    return files


def commit_file(root, pull: dict, sha: str, path: str, remote: str = "origin") -> bytes | None:
    """Returns the contents of `path` after commit `sha`, or None when it cannot be read.

    Only a commit `branch_history` lists for `pull` is read, and no file over `BLOB_MAX_BYTES`.
    """
    if not _lists(root, pull, sha, remote):
        return None
    data = _read_git(root, ["cat-file", "blob", f"{sha}:{path}"], BLOB_MAX_BYTES, 30)
    return data if data is not None and len(data) <= BLOB_MAX_BYTES else None


def project_name(repo: str | None, root) -> str:
    """Returns the repo's own name, from `owner/name` or else from its folder."""
    return (repo or "").rpartition("/")[2] or Path(root).name
