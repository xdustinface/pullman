"""Worktrees, their distance from trunk, and the gate artifacts recorded in them.

Three rules keep this cheap enough to poll on a fleet of ninety-odd worktrees.

One fork lists the whole fleet (`git worktree list --porcelain` carries path,
HEAD, branch and detachment), and one more gets ahead/behind for every local
branch at once, so nothing is ever asked per worktree that can be asked once.

A gate artifact is keyed by the worktree's tree hash, and recomputing that hash
properly means hashing every changed file. It never has to be: a clean worktree's
hash is the sha256 of its HEAD sha and a newline, and a worktree that is not
clean can never be verified anyway, because the gates refuse to run on one. So a
clean tree costs one hash and a dirty tree costs nothing.

Cleanliness itself is the one genuinely per-worktree cost, so it runs off the
request thread and is scoped to the worktrees something else already cares about.
"""

from __future__ import annotations

import hashlib
import json
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from config import GateConfig, WorktreeConfig
from model import VERDICT_ORDER, GateRun, Worktree

from . import run

# `git status --porcelain` prefixes an untracked path with this.
UNTRACKED = "??"
MEMO_LIMIT = 512
CLEAN_WORKERS = 8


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
        # Read and written from whichever request thread composes a snapshot, so
        # it needs the lock even though each individual dict operation is atomic.
        self._distance_lock = threading.Lock()
        self._distance: dict[tuple[str, str, str], int | None] = {}
        self._tier_lock = threading.Lock()
        self._tier: dict[tuple[str, str], dict[str, tuple[str | None, str]]] = {}

    # -- the fleet ---------------------------------------------------------

    def path_of(self, branch: str) -> str | None:
        """The worktree checked out on `branch`, read from git now rather than the cache."""
        raw = run(["git", "-C", str(self.root), "worktree", "list", "--porcelain"], timeout=30)
        trees = parse_worktree_list(raw)
        return next((t["path"] for t in trees if t.get("branch") == branch), None)

    def read(self) -> dict:
        raw = run(["git", "-C", str(self.root), "worktree", "list", "--porcelain"], timeout=30)
        trees = parse_worktree_list(raw)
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
        """Ahead/behind against the trunk for every local branch, in one call."""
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
        """Seconds since the last `git fetch`, read from FETCH_HEAD's mtime.

        The board never fetches. A behind-count is only as trustworthy as the
        last fetch, so the age is displayed beside it rather than hidden.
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

    def cleanliness(self, paths: list[str]) -> dict[str, dict]:
        """Per-worktree cleanliness, one fork each, run in parallel.

        This is the only unavoidably per-worktree cost on the board, and a fleet
        of ninety worktrees serialised is half a minute. Each call is mostly
        waiting on the filesystem, so a small pool collapses it to a second or
        two. It runs off the request thread either way.
        """
        if not paths:
            return {}
        workers = min(CLEAN_WORKERS, len(paths))
        with ThreadPoolExecutor(max_workers=workers, thread_name_prefix="board-status") as pool:
            return dict(zip(paths, pool.map(self._clean_one, paths), strict=True))

    def _clean_one(self, path: str) -> dict:
        try:
            status = run(
                ["git", "-C", path, "status", "--porcelain", "--untracked-files=all"],
                timeout=60,
            )
        except RuntimeError as exc:
            return {"clean": None, "dirty": None, "untracked": None, "error": str(exc)}
        lines = [ln for ln in status.splitlines() if ln.strip()]
        return {
            "clean": not lines,
            "dirty": any(not ln.startswith(UNTRACKED) for ln in lines),
            "untracked": any(ln.startswith(UNTRACKED) for ln in lines),
            "error": None,
        }

    # -- gate artifacts ----------------------------------------------------

    def _commits_since(self, path: str, artifact_sha: str, head: str) -> int | None:
        """How many commits HEAD is ahead of the commit a gate ran on."""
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
        """The tier this worktree's diff requires of <label>, and why, or None and the error.

        Keyed on HEAD: the merge-base with trunk only moves when HEAD does, so the
        answer for one commit never changes. Asked only of a fast pass, which is
        the one verdict the answer can overturn. The script is run from the
        main checkout, so a worktree branched before tiers existed is still
        judged by the current rule.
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
        """How a detail asks for a fresh gate run."""
        return f"run `{self.gate.run}`" if self.gate.run else "re-run the gate"

    def judge(self, tree: dict, clean: dict | None) -> Worktree:
        """Attach the tree hash, the gate verdict and the distance from trunk."""
        path = tree["path"]
        head = tree.get("head")
        name = Path(path).name
        tree_hash = None
        if clean and clean.get("clean") and head:
            tree_hash = clean_tree_hash(head)

        gates, verdict, detail = self._gates(path, head, tree_hash, clean)
        return Worktree(
            path=path,
            name=name,
            head=head,
            branch=tree.get("branch"),
            detached=bool(tree.get("detached")),
            dirty=None if clean is None else clean.get("dirty"),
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
        if tree_hash is None:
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

        art = exact[0]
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
            # An artifact from before tiers ran the full gate.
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
        # Read before the exit code, the order gate-verify.sh and
        # gate_artifact_green use: gate-run.sh leaves a blocked run's exit
        # non-zero on purpose, so judging the code first would report a busy
        # machine as a red branch and this state could never be reached.
        if bool(art.get("could_not_run")):
            return GateRun(
                verdict="blocked",
                detail=(
                    f"the `{label}` gate never got a device, so nothing was compiled "
                    "or tested. Re-run it; this is not a verdict on the branch"
                ),
                **common,
            )
        # Beside the blocked arm and for the same reason: a superseded run left
        # the queue because something newer arrived for the same work, so its
        # non-zero exit is a report of what it did not do. Judging the code
        # would paint a branch red for having been overtaken (#4845).
        if art.get("outcome") == "superseded":
            return GateRun(
                verdict="superseded",
                detail=(
                    f"the `{label}` gate stood down for a newer revision, so nothing was "
                    "compiled or tested. This is not a verdict on the branch"
                ),
                **common,
            )
        if common["exit_code"] not in (0, None):
            return GateRun(
                verdict="failed",
                detail=f"the `{label}` gate exited {common['exit_code']}",
                **common,
            )
        # A push runs only the `pre-push` stage, which leaves out every hook
        # that compiles, so a push's artifact vouches for the fast subset only.
        if label == self.gate.push_subset_label and "--hook-stage pre-push" in str(
            art.get("command") or ""
        ):
            return GateRun(
                verdict="unverified",
                detail=(
                    f"the `{label}` artifact was recorded by a push, which skips the compile "
                    f"and test hooks; {self._rerun()}"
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
        # A fast pass is green only where the diff asks no more, which mirrors
        # gate-verify.sh: the requirement comes from the diff, never the artifact,
        # and one that cannot be worked out is not assumed to be fast.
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
        # A hook that matched no file is a caveat on a pass, not a skip. Every
        # real `hooks` artifact lists a dozen of them (the yaml, json and toml
        # checks on a branch that touched none), and `gate-verify.sh` reports
        # those as OK with the names listed. Ranking them as SKIPPED would empty
        # the green bucket on every branch.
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


def clean_tree_hash(head: str) -> str:
    """The gate tree hash of a clean worktree, without hashing the tree.

    `gate_tree_hash` digests HEAD, then the porcelain status, then the content of
    every changed or untracked file. On a clean tree the last two contribute
    nothing, so the whole digest is the sha256 of the HEAD sha and a newline.
    """
    return hashlib.sha256(f"{head}\n".encode()).hexdigest()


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
    """Every gate artifact in a worktree, grouped by label."""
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
