"""Bring a merged or closed PR's conversation back where it ran, without reviving its branch."""

from __future__ import annotations

import contextlib
import os
import re
import threading
from pathlib import Path

from .. import agents, backends, sessions, todos, workflow
from ..agent_driver import AgentError
from ..providers import CommandFailed, run
from ..providers.worktrees import list_worktrees, local_branch
from .claude import launched_conversation, recorded_cwd
from .common import ActionError, PermanentRefusal
from .pr_sessions import end_and_wait, ending_reason, session_ended, worktree_holders

# Two simultaneous replies must not both try to create the same checkout. The lock is
# per path because a fetch and a checkout can take minutes.
_locks: dict[Path, threading.Lock] = {}


def _lock_for(path: Path) -> threading.Lock:
    return _locks.setdefault(path, threading.Lock())


def _under_worktrees(home: Path, path: Path) -> bool:
    """Only recreate a direct child of this checkout's worktree directory."""
    return (
        path.parent == home / ".claude" / "worktrees"
        and path.name != ".."
        and not path.is_symlink()
        and path.resolve() == path
    )


def _private_dir(path: Path) -> Path:
    return Path(run(["git", "-C", str(path), "rev-parse", "--absolute-git-dir"]).strip())


def _marker(path: Path, number: str) -> Path:
    """Returns the file that marks the worktree at `path` as rebuilt for the PR."""
    return _private_dir(path) / f"pullman-merged-{number}"


def _read_pull(board, number: str, *, fresh: bool = False) -> dict:
    """Returns the PR's fields as the snapshot names them, plus GitHub's `mergeCommit`.

    The snapshot answers for a listed open or merged PR unless `fresh` asks GitHub first.
    `lookup` is not used, since its cached closed state would outlive a reopen and a merge.
    `error` says why GitHub could not be read.
    """
    held = board.pull(number) or {}
    raw = None
    if board.github and (fresh or held.get("state") not in ("OPEN", "MERGED")):
        try:
            raw = board.github.view(number)
        except (OSError, RuntimeError) as exc:
            return {**held, "error": str(exc)}
    if not raw:
        return held
    return {
        "state": raw.get("state"),
        "branch": raw.get("headRefName"),
        "fork": raw.get("isCrossRepository"),
        "head_sha": raw.get("headRefOid"),
        "mergeCommit": raw.get("mergeCommit"),
    }


def _because(pull: dict) -> str:
    """Returns the GitHub error in `pull` as the end of a refusal, or an empty string."""
    return f". {pull['error']}" if pull.get("error") else ""


def _on_pull(number: str, path: Path, tree: dict, pull: dict) -> bool:
    """Whether the checkout is on the PR's head commit or branch, or was rebuilt for it."""
    # Match detached and manually named fork checkouts as the open card does.
    # Shared ancestry alone would match unrelated branches after the merge.
    head = pull.get("head_sha")
    if head and tree.get("head") == head:
        return True
    # Merged cards have no attached worktree. The original branch can still
    # be here, including a fork's local pr-N branch.
    branch = local_branch(number, pull.get("branch"), bool(pull.get("fork")))
    if branch and tree.get("branch") == branch:
        return True
    return _marker(path, number).is_file()


def _check_owner(board, number: str, path: Path, tree: dict, pull: dict) -> None:
    """Refuses a worktree at `path` that no longer belongs to the PR."""
    if _on_pull(number, path, tree, pull):
        return
    # A checkout moved off the PR's branch still has the PR's head in its own HEAD log.
    # Git deletes that log with the worktree, so a replacement does not match.
    head = pull.get("head_sha")
    log = run(["git", "-C", str(path), "log", "-g", "--format=%H", "HEAD"]).split()
    if head and head in log:
        return
    if not pull.get("state"):
        raise ActionError(f"Could not verify #{number}'s worktree at {path}{_because(pull)}", 409)
    # The final head may never have reached this checkout, such as after "Update branch"
    # on GitHub. Ancestry would not do, since every newer branch contains the merge.
    if board.github and not set(log).isdisjoint(board.github.commits(number)):
        return
    raise PermanentRefusal(f"Another worktree now occupies {path}", 409)


def _fetch(home: Path, oid: str) -> None:
    """Fetches the commit `oid` unless the repo already has it."""
    git = ["git", "-C", str(home)]
    try:
        run([*git, "cat-file", "-e", f"{oid}^{{commit}}"])
    except CommandFailed:
        run([*git, "fetch", "--quiet", "--no-tags", "origin", oid], timeout=120)


def _move_record(path: Path) -> Path:
    """Returns the file that names the commit an unfinished `_catch_up` moves `path` to."""
    return _private_dir(path) / "pullman-moving"


def _settle_move(path: Path) -> None:
    """Drops the record of a move of the worktree at `path` that finished or changed no file.

    Refuses while files of both commits may be there. An agent would take them for local work.
    """
    record = _move_record(path)
    if not record.is_file():
        return
    git = ["git", "-C", str(path)]
    # Git moves `HEAD` only after the files.
    moved = run([*git, "rev-parse", "HEAD"]).strip() == record.read_text("ascii")
    if not moved and run([*git, "status", "--porcelain"]):
        raise ActionError(
            f"An update of the worktree at {path} was interrupted. "
            "Discard its changes, then try again",
            409,
        )
    record.unlink()


def _movable(board, number: str, kind: str, home: Path, path: Path, engine: object) -> bool:
    """Whether the rebuilt worktree at `path` is outdated and no work or agent is in the way."""
    if not outdated(board, number, path):
        return False
    if worktree_holders(number, kind, engine, path, home, board.drivers):
        return False
    name = sessions.session_name(number, kind)
    # An exited terminal keeps its last screen, which can read as busy.
    ended = session_ended(name, engine, board.drivers)
    return ended or ending_reason(number, kind, engine, board.drivers) is None


def _catch_up(board, number: str, kind: str, home: Path, path: Path, tree: dict) -> None:
    """Moves a rebuilt worktree to the open PR's current head, so no agent resumes on old code.

    One that holds work, is on a branch or has another session of the PR in it stays as it is.
    So does one whose own session is busy or still runs something in the background, which an
    earlier conversation can be asked to replace.
    An idle session is ended before the move, so no agent runs on files of both commits.
    """
    marker = _marker(path, number)
    engine = backends.current()
    if not tree.get("detached") or not marker.is_file():
        return
    if not _movable(board, number, kind, home, path, engine):
        return
    # The snapshot can be older than the checkout.
    pull = _read_pull(board, number, fresh=True)
    oid = pull.get("head_sha") or ""
    if pull.get("error") or not re.fullmatch("[0-9a-f]{40}", oid):
        raise ActionError(
            f"#{number} has newer commits than its worktree at {path}, and the board could not "
            f"read them{_because(pull)}",
            409,
        )
    if oid == tree.get("head"):
        return
    _fetch(home, oid)
    # A message can start a turn during the fetch.
    if not _movable(board, number, kind, home, path, engine):
        return
    name = sessions.session_name(number, kind)
    if not session_ended(name, engine, board.drivers):
        try:
            end_and_wait(engine, name, board.drivers)
        except (sessions.SessionError, AgentError) as exc:
            raise ActionError(
                f"The worktree at {path} was not updated, since its session did not end. {exc}",
                409,
            ) from exc
    # Without the option, git replaces ignored files the new commit tracks.
    move = ["checkout", "--quiet", "--detach", "--no-overwrite-ignore", oid]
    _move_record(path).write_text(oid, "ascii")
    try:
        run(["git", "-C", str(path), *move], timeout=600)
    except RuntimeError as exc:
        # A failing `post-checkout` hook leaves the commit checked out.
        if not isinstance(exc, CommandFailed) or not _checked_out(home, path, oid):
            with contextlib.suppress(ActionError, OSError, RuntimeError):
                # A timeout kills git, which leaves its lock behind. A lock found after git
                # failed by itself, or once `HEAD` moved, can belong to another git.
                if not isinstance(exc, CommandFailed) and not _checked_out(home, path, oid):
                    (_private_dir(path) / "index.lock").unlink(missing_ok=True)
                _settle_move(path)
            raise
    marker.write_text(oid, "ascii")
    _settle_move(path)
    board.cache.expire("worktrees")


def _unmerged_folder(
    board, number: str, path: Path, tree: dict | None, pull: dict, movable: bool
) -> Path | None:
    """Returns an open or closed PR's folder at `path`, or None for normal launch planning.

    Refuses a worktree that no longer belongs to the PR, unless the conversation is `movable`
    and so resumes in another folder.
    """
    if tree and _on_pull(number, path, tree, pull):
        return path
    if tree and not movable:
        _check_owner(board, number, path, tree, pull)
    return None


def for_reply(
    board,
    number: str,
    kind: str,
    *,
    starting: bool = False,
    rebuild: bool = False,
    cid: str | None = None,
    current: Path | None = None,
) -> Path | None:
    """Returns the worktree for a saved reply, or None for normal launch planning.

    Every agent leaves a record of the original working directory. A missing
    worktree is recoverable only once GitHub can identify the commit that landed.
    An open or closed PR gets its folder only while that is on the PR's head or branch. One
    another worktree took over raises `PermanentRefusal`, except for a start of Antigravity,
    which runs in the PR's current worktree instead. If the folder is gone, a reply is
    refused, but with `starting` it gets None, since a start can begin a new conversation.
    `rebuild` checks out that PR's head commit there instead, so its conversation can resume.
    An Antigravity one gets None when the PR has a `current` worktree, where it resumes. A
    rebuilt folder that holds no work moves to an open PR's newer head first. One where such a
    move was interrupted is refused until its changes are discarded.
    A fork's head is refused with `PermanentRefusal`, since nobody here may have reviewed it.
    An existing folder outside this repo's worktrees gets None, or with `rebuild` the folder
    itself. A missing one is never recreated, so `rebuild` raises `PermanentRefusal` for it.
    `cid` names an earlier conversation to bring back, and one the session never replaced
    gets None.
    """
    if cid:
        cid = cid if cid in workflow.superseded_ids(number, kind) else None
    # A Codex launch still waiting for its id is newer than the recorded conversation.
    elif launch := workflow.codex_launch(number, kind):
        cid = launched_conversation(number, kind, launch)
    else:
        cid = workflow.claude_id(number, kind)
    path = recorded_cwd(number, kind, cid) if cid else None
    if path is None:
        return None
    home = todos.main_checkout(board.cfg.repo_root)
    if path.is_dir() and path.parent != home / ".claude" / "worktrees":
        return path if rebuild else None
    try:
        with _lock_for(path):
            exists = path.exists()
            # `git worktree add` accepts an empty folder, so one counts as missing.
            missing = not exists or (path.is_dir() and not any(path.iterdir()))
            pull = _read_pull(board, number, fresh=missing)
            state = pull.get("state")
            unmerged = state in ("OPEN", "CLOSED")
            movable = starting and agents.of_conversation(cid) == agents.ANTIGRAVITY
            if unmerged and missing and movable and current and current.is_dir():
                return None
            at_head = rebuild and missing and unmerged and _under_worktrees(home, path)
            if at_head and pull.get("fork"):
                raise PermanentRefusal(
                    f"#{number}'s worktree is gone, and its code comes from a fork. "
                    "Review the pull request before checking it out again",
                    409,
                )
            unmerged = unmerged and not at_head
            if unmerged and not exists and not rebuild:
                if starting:
                    return None
                raise ActionError(
                    f"#{number}'s worktree is gone, so this conversation cannot continue. "
                    "Start a new session from its card",
                    409,
                )
            tree = None
            if not missing and (path / ".git").is_file():
                tree = next((t for t in list_worktrees(home) if t["path"] == str(path)), None)
            if unmerged and exists:
                folder = _unmerged_folder(board, number, path, tree, pull, movable)
                if folder:
                    _settle_move(path)
                    _catch_up(board, number, kind, home, path, tree)
                return folder
            if not _under_worktrees(home, path):
                # Without GitHub's answer the PR's state is unknown, so a retry may still help.
                refusal = PermanentRefusal if state else ActionError
                raise refusal(
                    f"Cannot reopen #{number} at {path} outside this repo's worktrees. "
                    "Start a new session from its card",
                    409,
                )
            if not missing:
                if tree is None:
                    raise PermanentRefusal(f"{path} is no longer a worktree of this repo", 409)
                _check_owner(board, number, path, tree, pull)
                _settle_move(path)
                return path
            oid = pull.get("head_sha") if at_head else (pull.get("mergeCommit") or {}).get("oid")
            if not (at_head or state == "MERGED") or not re.fullmatch("[0-9a-f]{40}", oid or ""):
                commit = "its head commit" if at_head else "a merge commit"
                raise ActionError(
                    f"#{number}'s worktree is gone and the board could not verify {commit}"
                    f"{_because(pull)}",
                    409,
                )
            _fetch(home, oid)
            git = ["git", "-C", str(home)]
            # A folder deleted by hand is still registered, and only `--force` replaces that.
            add = [*git, "worktree", "add", "--force", "--quiet", "--detach", str(path), oid]
            try:
                run(add, timeout=600)
            except CommandFailed:
                # A failing `post-checkout` hook leaves a complete worktree. Git cleans up after
                # any other failure, and the path may then belong to someone else.
                if not _checked_out(home, path, oid):
                    raise
            except RuntimeError:
                # A timeout kills git, which leaves a partial and locked worktree.
                with contextlib.suppress(RuntimeError):
                    run([*git, "worktree", "remove", "--force", "--force", str(path)], timeout=60)
                raise
            # Keep ownership in Git's private directory for this worktree. Removing
            # and replacing the checkout at the same path loses the marker.
            try:
                _marker(path, number).write_text(oid, "ascii")
            except (OSError, RuntimeError):
                # Leave the path available for a retry unless local work appeared.
                _remove_unchanged(home, path, oid)
                raise
            board.cache.expire("worktrees")
            return path
    except (OSError, RuntimeError) as exc:
        raise ActionError(f"Could not restore #{number}'s worktree at {path}. {exc}", 409) from exc


def _checked_out(home: Path, path: Path, oid: str) -> bool:
    """Whether `path` is a worktree with `oid` checked out and no branch."""
    # A folder deleted by hand can still be registered at the same commit.
    if not (path / ".git").is_file():
        return False
    tree = next((t for t in list_worktrees(home) if t["path"] == str(path)), {})
    return bool(tree.get("detached")) and tree.get("head") == oid


def _remove_unchanged(home: Path, path: Path, oid: str, private: Path | None = None) -> bool:
    tree = next((t for t in list_worktrees(home) if t["path"] == str(path)), {})
    git = ["git", "-C", str(path)]
    if (
        tree.get("head") != oid
        or not tree.get("detached")
        or tree.get("branch")
        or tree.get("locked")
        or (private is not None and _private_dir(path) != private)
        or run([*git, "status", "--porcelain", "--ignored", "--untracked-files=all"])
    ):
        return False
    run(["git", "-C", str(home), "worktree", "remove", str(path)], timeout=60)
    return True


def _markers(home: Path, number: str) -> list[Path]:
    """Returns the marker files of the worktrees rebuilt for the PR."""
    # `.git` is a file in a submodule or with a separate git directory.
    find = ["git", "-C", str(home), "rev-parse", "--path-format=absolute", "--git-common-dir"]
    try:
        shared = Path(run(find).strip())
    except RuntimeError:
        return []
    return list((shared / "worktrees").glob(f"*/pullman-merged-{number}"))


def _marked_path(marker: Path) -> Path:
    # Git writes a relative path with `worktree.useRelativePaths`. `resolve` would follow
    # a symlink that `_under_worktrees` has to see.
    text = (marker.parent / "gitdir").read_text().strip()
    return Path(os.path.normpath(marker.parent / text)).parent


def rebuilt(board, number: str) -> Path | None:
    """Returns the existing worktree the board rebuilt for the PR, or None."""
    home = todos.main_checkout(board.cfg.repo_root)
    for marker in _markers(home, number):
        with contextlib.suppress(OSError, ValueError):
            path = _marked_path(marker)
            if _under_worktrees(home, path) and path.is_dir():
                return path
    return None


def outdated(board, number: str, path: Path) -> bool:
    """Whether the open PR moved on from the rebuilt worktree at `path`, which holds no work.

    Changes and unpushed commits made there count as work, commits the PR has do not. When
    GitHub cannot tell whether a commit was pushed, it counts as work.
    """
    pull = _read_pull(board, number)
    git = ["git", "-C", str(path)]
    head = run([*git, "rev-parse", "HEAD"]).strip()
    if pull.get("state") != "OPEN" or pull.get("head_sha") in (None, "", head):
        return False
    made_at = _marker(path, number).read_text("ascii")
    if run([*git, "status", "--porcelain"]):
        return False
    if head == made_at:
        return True
    try:
        return board.github is not None and head in board.github.commits(number)
    except (OSError, RuntimeError):
        return False


def remove_clean(board, number: str) -> list[str]:
    """Removes only our unchanged checkouts, once Remove has ended the PR's sessions."""
    home = todos.main_checkout(board.cfg.repo_root)
    kept = []
    for marker in _markers(home, number):
        try:
            path = _marked_path(marker)
            if not _under_worktrees(home, path):
                continue
            with _lock_for(path):
                if not path.exists():
                    # Deleted by hand. Git refuses this for a locked entry, which then stays.
                    with contextlib.suppress(RuntimeError):
                        run(["git", "-C", str(home), "worktree", "remove", "--force", str(path)])
                        board.cache.expire("worktrees")
                    continue
                oid = marker.read_text("ascii")
                if not _remove_unchanged(home, path, oid, marker.parent):
                    kept.append(str(path))
                    continue
            board.cache.expire("worktrees")
        except (OSError, RuntimeError, ValueError):
            kept.append(marker.parent.name)
    return kept
