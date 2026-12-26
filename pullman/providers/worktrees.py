"""Worktrees, their distance from trunk, and the gate artifacts recorded in them.

The fleet and every branch's ahead/behind each take one git call. Only cleanliness
costs a call per worktree, so it runs off the request thread.
"""

from __future__ import annotations

import dataclasses
import hashlib
import json
import os
import subprocess
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from ..config import GateConfig, WorktreeConfig
from ..model import VERDICT_ORDER, GateRun, Worktree
from . import prruns, run

# A plain `git status` holds the index lock, which fails a commit made meanwhile.
STATUS = ("--no-optional-locks", "status", "--porcelain", "--untracked-files=all")
# `git status --porcelain` prefixes an untracked path with this.
UNTRACKED = "??"
MEMO_LIMIT = 512
# The verdicts that say what a gate found on a tree. Any other leaves that open.
SETTLED = ("mutated", "failed", "verified")
CLEAN_WORKERS = 8
# How long a clean worktree is not read again, unless git, a run or a gate writes to it.
CLEAN_SECONDS = 300
# Bounds what a gate's own words can put on a card.
REASON_MAX = 200


class WorktreeProvider:
    """Reads the worktree fleet, its gate artifacts and its distance from trunk."""

    kind = "worktrees"
    name = "worktrees"

    def __init__(
        self, repo_root: Path, cfg: WorktreeConfig, trunk: str, gate: GateConfig | None = None
    ) -> None:
        self.root = repo_root
        self.cfg = cfg
        # No gate means no labels are required, so nothing is ever called gated.
        self.gate = gate or GateConfig()
        self.trunk = trunk
        self._distance_lock = threading.Lock()
        self._distance: dict[tuple[str, str, str], int | None] = {}
        self._tier_lock = threading.Lock()
        self._tier: dict[tuple[str, str], dict[str, tuple[str | None, str]]] = {}

    # -- the fleet ---------------------------------------------------------

    def path_of(self, branch: str) -> str | None:
        """Returns the worktree checked out on `branch`, read from git rather than the cache."""
        trees = list_worktrees(self.root)
        return next((t["path"] for t in trees if t.get("branch") == branch), None)

    def add_for_pull(
        self, number: int, branch: str, fork: bool, under: Path, suffix: str = ""
    ) -> str:
        """Checks a pull request's head out into a worktree under `under`, and returns its path.

        A branch already checked out somewhere is returned as it is. A fork's head goes to a
        local `pr-<number>` branch, since its name can match one of ours. An existing local
        branch is only fast-forwarded, so a local commit is never thrown away. `suffix` goes on
        the folder's name.
        """
        local = local_branch(number, branch, fork)
        existing = self.path_of(local)
        if existing:
            return existing
        path = under / (local.replace("/", "-") + suffix)
        if path.exists():
            raise RuntimeError(f"{path} already exists and is not {local}'s worktree")
        git = ["git", "-C", str(self.root)]
        source, head = (
            (f"refs/pull/{number}/head", f"refs/remotes/origin/pr/{number}")
            if fork
            else (f"refs/heads/{branch}", f"refs/remotes/origin/{branch}")
        )
        run([*git, "fetch", "--quiet", "origin", f"+{source}:{head}"], timeout=120)
        try:
            run([*git, "rev-parse", "--verify", "--quiet", f"refs/heads/{local}"])
        except RuntimeError:
            run([*git, "branch", "--quiet", local, head])
        else:
            try:
                run([*git, "merge-base", "--is-ancestor", local, head])
            except RuntimeError as exc:
                raise RuntimeError(
                    f"the local branch {local} has commits the pull request lacks, "
                    "so it was left alone"
                ) from exc
            run([*git, "branch", "--quiet", "--force", local, head])
        if not fork:
            run([*git, "branch", "--quiet", "--set-upstream-to", f"origin/{branch}", branch])
        run([*git, "worktree", "add", "--quiet", str(path), local], timeout=60)
        return str(path.resolve())

    def read(self) -> dict:
        trees = list_worktrees(self.root)
        ahead_behind, ab_error = self._ahead_behind()
        return {
            "worktrees": trees,
            "ahead_behind": ahead_behind,
            "ahead_behind_error": ab_error,
            "trunk_ref": f"origin/{self.trunk}",
            "fetch_age": self._fetch_age(),
            "gate_dir": self.gate.dir,
            "gates": list(self.gate.labels),
        }

    def _ahead_behind(self) -> tuple[dict[str, tuple[int, int]], str | None]:
        """Returns ahead/behind against the trunk for every local branch, and any error."""
        ref = f"origin/{self.trunk}"
        try:
            run(["git", "-C", str(self.root), "rev-parse", "--verify", "--quiet", ref], timeout=10)
        except RuntimeError:
            return {}, f"{ref} does not exist locally, so distance from trunk is unknown"
        try:
            out = run(
                [
                    "git",
                    "-C",
                    str(self.root),
                    "for-each-ref",
                    f"--format=%(refname:short)%09%(ahead-behind:{ref})",
                    "refs/heads/",
                ],
                timeout=60,
            )
        except RuntimeError as exc:
            return {}, str(exc)
        result: dict[str, tuple[int, int]] = {}
        for line in out.splitlines():
            branch, _, counts = line.partition("\t")
            parts = counts.split()
            if len(parts) != 2 or not all(p.isdigit() for p in parts):
                continue
            result[branch] = (int(parts[0]), int(parts[1]))
        if not result:
            return {}, "git reported no ahead/behind counts (needs git 2.41 or newer)"
        return result, None

    def _fetch_age(self) -> float | None:
        """Returns seconds since the last `git fetch`, from FETCH_HEAD's mtime.

        The board never fetches, so a behind-count is only as fresh as this.
        """
        try:
            common = run(
                ["git", "-C", str(self.root), "rev-parse", "--git-common-dir"], timeout=10
            ).strip()
        except RuntimeError:
            return None
        path = Path(common)
        if not path.is_absolute():
            path = self.root / path
        try:
            return max(0.0, time.time() - (path / "FETCH_HEAD").stat().st_mtime)
        except OSError:
            return None

    # -- cleanliness -------------------------------------------------------

    def cleanliness(self, paths: list[str], last: dict[str, dict] | None = None) -> dict[str, dict]:
        """Returns each worktree's cleanliness, one `git status` each, run in parallel.

        `last` is the previous answer. A worktree it found clean is read again only once git,
        a run record or a gate record was written in it, or after `CLEAN_SECONDS`, which is
        when an edit alone shows up.
        """
        if not paths:
            return {}
        last = last or {}
        workers = min(CLEAN_WORKERS, len(paths))
        with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="board-status") as pool:
            answers = pool.map(lambda path: self._clean_one(path, last.get(path)), paths)
            return dict(zip(paths, answers, strict=True))

    def _clean_one(self, path: str, last: dict | None) -> dict:
        now = time.time()
        # Taken before the read, so a write during it counts as a later one.
        written = _last_written(path, self.gate.dir)
        recent = last and last["clean"] and now - last["at"] < CLEAN_SECONDS
        if recent and written and last["written"] == written:
            return last
        try:
            # `exact`, since git's error can quote a damaged `.git` file that is not UTF-8.
            status = run(["git", "-C", path, *STATUS], timeout=60, exact=True)
        except RuntimeError as exc:
            return {"clean": None, "dirty": None, "untracked": None, "error": str(exc)}
        lines = [ln for ln in status.splitlines() if ln.strip()]
        return {
            "clean": not lines,
            "dirty": any(not ln.startswith(UNTRACKED) for ln in lines),
            "untracked": any(ln.startswith(UNTRACKED) for ln in lines),
            "error": None,
            # A clean tree's hash comes from its HEAD alone. A dirty tree's costs a few git
            # calls, so it is taken only where a run record waits to be compared with it.
            "tree_hash": tree_hash(path) if lines and _run_records(path) else None,
            "written": written,
            "at": now,
        }

    # -- gate artifacts ----------------------------------------------------

    def _commits_since(self, path: str, artifact_sha: str, head: str) -> int | None:
        """Returns how many commits `head` is ahead of the commit a gate ran on."""
        key = (path, artifact_sha, head)
        with self._distance_lock:
            if key in self._distance:
                return self._distance[key]
        value: int | None = None
        try:
            out = run(
                ["git", "-C", path, "rev-list", "--count", f"{artifact_sha}..{head}"], timeout=15
            )
            value = int(out.strip())
        except (RuntimeError, ValueError):
            value = None
        with self._distance_lock:
            if len(self._distance) >= MEMO_LIMIT:
                self._distance.clear()
            self._distance[key] = value
        return value

    def _required_tier(self, path: str, head: str | None, label: str) -> tuple[str | None, str]:
        """Returns the tier this worktree's diff requires of `label` and why, or None and the error.

        Cached by HEAD, since the merge-base with trunk moves only when HEAD does.
        """
        key = (path, head or "")
        with self._tier_lock:
            answers = self._tier.get(key)
        if answers is None:
            answers = {}
            try:
                if self.gate.tier_script is None:
                    raise RuntimeError("no [gate] tier_script names the tier a tree requires")
                out = run(["bash", str(self.gate.tier_script), "--dir", path], timeout=30)
                for line in out.splitlines():
                    half, _, rest = line.partition("\t")
                    tier, _, reason = rest.partition("\t")
                    if tier in ("fast", "full"):
                        answers[half] = (tier, reason)
            except RuntimeError as exc:
                answers["error"] = (None, str(exc))
            with self._tier_lock:
                if len(self._tier) >= MEMO_LIMIT:
                    self._tier.clear()
                self._tier[key] = answers
        if label in answers:
            return answers[label]
        return answers.get("error", (None, f"the tier script named no tier for `{label}`"))

    def _rerun(self) -> str:
        return f"run `{self.gate.run}`" if self.gate.run else "re-run the gate"

    def _partial(self, label: str, art: dict) -> bool:
        """Whether the artifact covers only part of the gate.

        An artifact without a `partial` field is judged by its command, since a push hook
        runs only the `pre-push` stage of what `push_subset_label` stands for.
        """
        if isinstance(art.get("partial"), bool):
            return art["partial"]
        command = str(art.get("command") or "")
        return label == self.gate.push_subset_label and "--hook-stage pre-push" in command

    def judge(self, tree: dict, clean: dict | None) -> Worktree:
        """Returns a `Worktree` for `tree`, with its tree hash and gate verdict."""
        path = tree["path"]
        head = tree.get("head")
        name = Path(path).name
        tree_hash = None
        if clean and clean.get("clean") and head:
            tree_hash = clean_tree_hash(head)
        elif clean:
            tree_hash = clean.get("tree_hash")

        gates, verdict, detail = self._gates(path, head, tree_hash, clean)
        return Worktree(
            path=path,
            name=name,
            head=head,
            branch=tree.get("branch"),
            detached=bool(tree.get("detached")),
            dirty=None if clean is None else clean.get("dirty"),
            untracked=None if clean is None else clean.get("untracked"),
            tree_hash=tree_hash,
            gates=tuple(gates),
            verdict=verdict,
            verdict_detail=detail,
        )

    def _gates(
        self, path: str, head: str | None, tree_hash: str | None, clean: dict | None
    ) -> tuple[list[GateRun], str, str]:
        required = self.gate.labels
        if not required:
            return [], "unverified", "no gate labels are required by the board config"
        if clean is None:
            return [], "unverified", "the worktree's cleanliness has not been read yet"
        if clean.get("error"):
            return [], "unverified", f"the worktree could not be inspected: {clean['error']}"
        if clean.get("dirty"):
            return (
                [],
                "unverified",
                "the worktree has uncommitted changes, and the gates refuse a dirty tree",
            )
        if tree_hash is None or not clean.get("clean"):
            return (
                [],
                "unverified",
                "untracked files are present, so the tree the gate ran on "
                "cannot be confirmed cheaply",
            )

        found = load_artifacts(Path(path) / self.gate.dir)
        runs: list[GateRun] = []
        for label in required:
            candidates = found.get(label, [])
            runs.append(self._judge_label(path, label, candidates, tree_hash, head))
        worst = worst_verdict([r.verdict for r in runs])
        detail = next((r.detail for r in runs if r.verdict == worst), "")
        return runs, worst, detail

    def _judge_label(
        self,
        path: str,
        label: str,
        candidates: list[dict],
        tree_hash: str,
        head: str | None,
    ) -> GateRun:
        if not candidates:
            return GateRun(
                label=label, verdict="unverified", detail=f"no `{label}` gate has been recorded"
            )
        exact = [c for c in candidates if c.get("tree_hash") == tree_hash]
        if not exact:
            newest = max(candidates, key=lambda c: str(c.get("end_ts") or ""))
            artifact_sha = str(newest.get("head_sha") or "")
            distance = None
            if artifact_sha and head and artifact_sha != head:
                distance = self._commits_since(path, artifact_sha, head)
            if artifact_sha and head and artifact_sha == head:
                why = "it ran on this commit, but the tree has since been modified"
            elif distance is not None:
                why = f"it ran {distance} commit{'' if distance == 1 else 's'} ago"
            else:
                why = "it ran on a different tree"
            return GateRun(
                label=label,
                verdict="stale",
                detail=f"the `{label}` gate is stale: {why}",
                tree_hash=newest.get("tree_hash"),
                head_sha=newest.get("head_sha"),
                end_ts=newest.get("end_ts"),
                exit_code=_int(newest.get("exit_code")),
                behind_commits=distance,
            )

        # A newer record that settles nothing, such as a push's partial pass or a blocked
        # rerun, must not hide an older real result. The one exception is an older failure
        # of the same partial or fast run, which its newer pass clears.
        exact.sort(key=lambda c: str(c.get("end_ts") or ""), reverse=True)
        newest_run = None
        passed = set()
        for art in exact:
            judged = self._judge_artifact(path, label, art, tree_hash, head)
            tier = str(art.get("gate_tier") or "full")
            covers = (self._partial(label, art), tier, str(art.get("command")))
            # A `skipped` record checked nothing, and one without a `command` does not say
            # what it checked, so neither clears anything.
            if judged.verdict == "unverified" and not judged.skipped and art.get("command"):
                passed.add(covers)
            elif judged.verdict in SETTLED and covers not in passed:
                if newest_run and newest_run.verdict in ("blocked", "superseded"):
                    detail = f"{judged.detail}. Since then, {newest_run.detail}"
                    return dataclasses.replace(judged, detail=detail, since=newest_run.detail)
                return judged
            newest_run = newest_run or judged
        return newest_run

    def _judge_artifact(
        self, path: str, label: str, art: dict, tree_hash: str, head: str | None
    ) -> GateRun:
        """Returns the verdict of one artifact recorded for the tree `tree_hash`."""
        hooks = tuple(str(h) for h in art.get("skipped_hooks") or ())
        common = {
            "label": label,
            "tree_hash": art.get("tree_hash"),
            "post_run_tree_hash": art.get("post_run_tree_hash"),
            "head_sha": art.get("head_sha"),
            "end_ts": art.get("end_ts"),
            "exit_code": _int(art.get("exit_code")),
            "skipped": bool(art.get("skipped")),
            "skipped_hooks": hooks,
            # An artifact without `gate_tier` ran the full gate.
            "tier": (str(art.get("gate_tier") or "full"))
            if label in self.gate.tiered_labels
            else None,
        }
        post = art.get("post_run_tree_hash")
        if post and post != tree_hash:
            return GateRun(
                verdict="mutated",
                detail=(
                    f"the `{label}` gate changed the tree while it ran, "
                    "so it attested a tree it did not test"
                ),
                **common,
            )
        # Checked before the exit code, which a blocked run leaves non-zero on purpose.
        if bool(art.get("could_not_run")):
            return GateRun(
                verdict="blocked",
                detail=(
                    f"the `{label}` gate could not run{_reason(art)}. "
                    "This is not a verdict on the branch, so run it again"
                ),
                **common,
            )
        # Also checked before the exit code: a superseded run exits non-zero
        # without having tested anything.
        if art.get("outcome") == "superseded":
            return GateRun(
                verdict="superseded",
                detail=(
                    f"the `{label}` gate was replaced by a newer run{_reason(art)}. "
                    "This is not a verdict on the branch"
                ),
                **common,
            )
        if common["exit_code"] not in (0, None):
            return GateRun(
                verdict="failed",
                detail=f"the `{label}` gate exited {common['exit_code']}",
                **common,
            )
        if self._partial(label, art):
            return GateRun(
                verdict="unverified",
                detail=(
                    f"the `{label}` artifact covers only part of the gate. "
                    f"To cover all of it, {self._rerun()}"
                ),
                **common,
            )
        if common["skipped"]:
            return GateRun(
                verdict="skipped",
                detail=(
                    f"the `{label}` gate ran but had nothing in scope to check, which is not a pass"
                ),
                **common,
            )
        # A fast pass is green only when the diff requires no more. The requirement
        # comes from the diff, never the artifact, and an unknown one is not fast.
        if common["tier"] == "fast":
            required, why = self._required_tier(path, head, label)
            if required != "fast":
                passed = f"the `{label}` gate passed (fast), but"
                if required == "full":
                    detail = f"{passed} this tree requires the full tier ({why}); {self._rerun()}"
                else:
                    detail = f"{passed} the tier this tree requires is unknown: {why}"
                return GateRun(verdict="unverified", detail=detail, **common)
            return GateRun(
                verdict="verified",
                detail=f"the `{label}` gate passed (fast) on this exact tree",
                **common,
            )
        # A hook that matched no file is a caveat on a pass, not a skip. Most
        # branches have some, so ranking them as skipped would leave nothing green.
        if hooks:
            listed = ", ".join(hooks[:3]) + (
                f" and {len(hooks) - 3} more" if len(hooks) > 3 else ""
            )
            return GateRun(
                verdict="verified",
                detail=(
                    f"the `{label}` gate passed on this exact tree, "
                    f"with {len(hooks)} hook(s) that matched no file: {listed}"
                ),
                **common,
            )
        return GateRun(
            verdict="verified", detail=f"the `{label}` gate passed on this exact tree", **common
        )


def _reason(art: dict) -> str:
    """Returns the artifact's own `reason` as `: <reason>`, or an empty string without one."""
    reason = art.get("reason")
    text = " ".join(reason.split()).rstrip(".") if isinstance(reason, str) else ""
    return f": {text[:REASON_MAX]}" if text else ""


def clean_tree_hash(head: str) -> str:
    """Returns the gate tree hash of a clean worktree without hashing the tree.

    The gate digests HEAD, the porcelain status and every changed file. On a clean
    tree only HEAD remains, so the digest is the sha256 of the HEAD sha and a newline.
    """
    return hashlib.sha256(f"{head}\n".encode()).hexdigest()


def tree_hash(path: str | Path) -> str | None:
    """Returns the gate tree hash of the worktree at `path`, or None when git cannot read it.

    The sha256 of the HEAD sha, the sorted porcelain status and one line per changed or
    untracked path: its blob id, or its target for a symlink. Gitignored paths are left
    out, so build output never moves it. A clean tree hashes to `clean_tree_hash(HEAD)`.
    """
    root = Path(path)
    try:
        head = _git_bytes(root, "rev-parse", "HEAD")
        status = _git_bytes(root, *STATUS)
        records = _git_bytes(root, *STATUS, "-z")
        dirty = _dirty_lines(root, records) if status else []
    except RuntimeError:
        return None
    if not status:
        return clean_tree_hash(head.decode().strip())
    digest = hashlib.sha256(head)
    digest.update(b"".join(line + b"\n" for line in sorted(status.split(b"\n")) if line))
    digest.update(b"".join(dirty))
    return digest.hexdigest()


def _dirty_lines(root: Path, records: bytes) -> list[bytes]:
    """One line per changed or untracked path in `status -z` output, sorted by path.

    A rename or copy is two records, destination first, so its source is skipped. A
    deleted path has no file, and its status line already carries it.
    """
    paths: set[bytes] = set()
    fields = iter(records.split(b"\0"))
    for record in fields:
        if record[3:]:
            paths.add(record[3:])
        if b"R" in record[:2] or b"C" in record[:2]:
            next(fields, None)
    entries: list[tuple[bytes, bytes | None]] = []
    for rel in sorted(paths):
        full = os.fsencode(root) + b"/" + rel
        if os.path.islink(full):
            entries.append((rel, os.readlink(full)))
        elif os.path.isfile(full):
            entries.append((rel, None))
    # Paths go as arguments, which git takes literally. `--stdin-paths` would C-unquote
    # a leading `"` and drop a trailing CR. Chunks keep the argv under ARG_MAX.
    files = [rel for rel, target in entries if target is None]
    hashed: list[bytes] = []
    for start in range(0, len(files), 500):
        hashed += _git_bytes(root, "hash-object", "--", *files[start : start + 500]).split()
    blobs = iter(hashed)
    return [
        (b"symlink " + target if target is not None else next(blobs)) + b" " + rel + b"\n"
        for rel, target in entries
    ]


def _git_bytes(root: Path, *args: str | bytes) -> bytes:
    """Runs git in `root` and returns its raw stdout, raising `RuntimeError` on failure.

    Raw bytes, because the digest covers paths exactly as git prints them.
    """
    try:
        proc = subprocess.run(  # noqa: S603 - an argv list, never a shell
            ["git", "-C", str(root), *args],
            capture_output=True,
            timeout=30,
            check=False,
        )
    except (OSError, subprocess.TimeoutExpired) as exc:
        raise RuntimeError(f"git {args[0]}: {exc}") from exc
    if proc.returncode != 0:
        raise RuntimeError(f"git {args[0]}: exit {proc.returncode}")
    return proc.stdout


def _run_records(path: str) -> list[Path]:
    return [record for d in prruns.RUN_DIRS for record in (Path(path) / d).glob("*.json")]


def local_branch(number: int | str, branch: str | None, fork: bool) -> str | None:
    """Returns the local branch a pull request's head belongs on.

    That is `pr-<number>` for a fork, since its own branch name can match one of ours.
    """
    return f"pr-{number}" if fork else branch


def list_worktrees(root: Path) -> list[dict]:
    """Returns git's worktree list for `root`, naming the branch a stopped rebase works on.

    Git reports a worktree mid-rebase as detached, so without this its branch would have
    no worktree until the rebase finished.
    """
    raw = run(["git", "-C", str(root), "worktree", "list", "--porcelain"], timeout=30)
    trees = parse_worktree_list(raw)
    for tree in trees:
        if tree.get("detached") and not tree.get("branch"):
            branch = rebasing_branch(Path(tree["path"]))
            if branch:
                tree["branch"] = branch
    return trees


def git_dir_of(path: Path) -> Path:
    """Returns the folder git keeps its state for the worktree at `path` in."""
    dot_git = path / ".git"
    if not dot_git.is_file():
        return dot_git
    # Joining an absolute path replaces the first one.
    return path / dot_git.read_text("utf-8").strip().removeprefix("gitdir:").strip()


def _last_written(path: str, gate_dir: str) -> tuple[int, int, int] | None:
    """Returns when the index, HEAD's log and the newest run or gate record were last written.

    Both kinds of record hold the hash of the tree they were written on, so an older answer
    about the worktree at `path` would make a new record look stale.
    """
    try:
        git_dir = git_dir_of(Path(path))
        records = [*_run_records(path), *(Path(path) / gate_dir).glob("*.json")]
        return (
            (git_dir / "index").stat().st_mtime_ns,
            (git_dir / "logs/HEAD").stat().st_mtime_ns,
            max((record.stat().st_mtime_ns for record in records), default=0),
        )
    except (OSError, ValueError):
        return None


def rebasing_branch(path: Path) -> str | None:
    """Returns the branch a rebase in the worktree at `path` is rewriting, or None."""
    try:
        git_dir = git_dir_of(path)
        for state in ("rebase-merge", "rebase-apply"):
            head = git_dir / state / "head-name"
            if head.is_file():
                name = head.read_text("utf-8").strip()
                return name.removeprefix("refs/heads/") if name.startswith("refs/heads/") else None
    except OSError:
        return None
    return None


def parse_worktree_list(raw: str) -> list[dict]:
    trees: list[dict] = []
    current: dict = {}
    for line in raw.splitlines():
        if not line.strip():
            if current.get("path"):
                trees.append(current)
            current = {}
            continue
        key, _, value = line.partition(" ")
        if key == "worktree":
            current = {"path": value}
        elif key == "HEAD":
            current["head"] = value
        elif key == "branch":
            current["branch"] = value.removeprefix("refs/heads/")
        elif key in ("detached", "bare", "locked", "prunable"):
            current[key] = value or True
    if current.get("path"):
        trees.append(current)
    return trees


def load_artifacts(gate_dir: Path) -> dict[str, list[dict]]:
    """Returns every gate artifact in `gate_dir`, grouped by label."""
    out: dict[str, list[dict]] = {}
    try:
        paths = sorted(gate_dir.glob("*.json"))
    except OSError:
        return out
    for path in paths:
        try:
            blob = json.loads(path.read_text("utf-8"))
        except (OSError, ValueError):
            continue
        if not isinstance(blob, dict):
            continue
        label = blob.get("label")
        if not isinstance(label, str):
            continue
        out.setdefault(label, []).append(blob)
    return out


def worst_verdict(verdicts: list[str]) -> str:
    for candidate in VERDICT_ORDER:
        if candidate in verdicts:
            return candidate
    return "unverified"


def _int(value: object) -> int | None:
    if isinstance(value, bool):
        return int(value)
    if isinstance(value, int):
        return value
    if isinstance(value, str) and value.lstrip("-").isdigit():
        return int(value)
    return None
