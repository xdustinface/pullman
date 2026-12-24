"""`pullman stamp`: records what a branch's PR or converge run is doing, for its card.

Writes the run record `providers/prruns.py` reads, rewritten whole on every stamp. A work
session's own card gets the phase too (`work_stage.py`), which needs no worktree.
"""

from __future__ import annotations

import argparse
import datetime as dt
import json
import os
import re
import subprocess
import sys
import time
from pathlib import Path

from . import sessions, state, work_stage
from .providers import prruns, write_json
from .providers.worktrees import tree_hash

STAGES = {
    "planning": "plan",
    "awaiting-approval": "plan",
    "implementing": "implement",
    "review": "converge",
    "fix": "converge",
    "gate": "converge",
    "verdict": "converge",
    "pushing": "publish",
    "done": "publish",
}
# A stamp from these phases arrives before review, and may arrive late. Written over a
# record a converge has filled, it would erase the verdict and name a finished run live.
EARLY_PHASES = ("planning", "awaiting-approval", "implementing", "pushing")
# What a workflow result sets. A later stamp in the same run keeps them, and a new result
# replaces them all.
EMPTY_RESULT = {
    "classification": None,
    "verdict": None,
    "summary": None,
    "what_this_does": None,
    "versions": None,
    "what_to_test": None,
    "blockers": [],
    "pending": [],
    "history": [],
    "gate": None,
    "needs_input": [],
    "commits": [],
    "skipped": [],
}
GATE_KINDS = ("ci", "local")
DETACHED = "detached-"
# Within a run, a field this stamp does not set keeps its recorded value.
CARRIED = ("cycle", "review_scope", "areas_reviewed", "result_error", *EMPTY_RESULT)
# A blocker's leading `path:line`, or a bare path. A path has a slash or a file extension.
BLOCKER_AT = re.compile(r"^(?P<file>[^\s:]*(?:/[^\s:]*|\.[A-Za-z]{1,5}))(?::(?P<line>\d+))?$")


def add_parser(sub: argparse._SubParsersAction) -> None:
    parser = sub.add_parser("stamp", help="record a run's progress for the board's card")
    parser.add_argument(
        "--root",
        help="the worktree the run works in. Without one, only the task card of the board "
        "session this runs in hears of it",
    )
    parser.add_argument(
        "--phase", help=f"where the run is: {', '.join(STAGES)}, or another name (required)"
    )
    parser.add_argument(
        "--stage",
        help="plan, implement, converge or publish (default: the one --phase belongs to)",
    )
    parser.add_argument("--cycle", type=int, help="the converge cycle the run is in")
    parser.add_argument(
        "--budget", type=int, help="the cycle budget (default: the one already recorded)"
    )
    parser.add_argument(
        "--gate-kind",
        choices=GATE_KINDS,
        help="ci when the gate is the pull request's CI, else local "
        "(default: the one already recorded)",
    )
    parser.add_argument(
        "--pid",
        type=int,
        help="the process whose death means the run died (default: the caller)",
    )
    parser.add_argument("--scope", help="what the run reviews, in words")
    parser.add_argument("--areas", help="the areas it reviews, comma-separated")
    parser.add_argument("--stop", help="why the run stopped. A stop marks the run over")
    parser.add_argument("--result", help="a JSON file holding the workflow's result")
    parser.add_argument(
        "--clear", action="store_true", help="remove the branch's record instead of writing it"
    )


def run(args: argparse.Namespace) -> int:
    root = Path(args.root) if args.root else None
    if root and not root.is_dir():
        _say(f"no such worktree: {root}")
        return 2
    if not args.phase and not args.clear:
        _say("--phase is required unless --clear")
        return 2
    branch = checked_out(root) if root else None
    told = _stamp_card(args, branch)
    if root is None or branch is None:
        if not told:
            _say("no --root, and this is no task session of a board, so nothing was recorded")
        return 0
    return write_record(args, root, branch)


def write_record(
    args: argparse.Namespace, root: Path, branch: str, *, result: dict | None = None
) -> int:
    """Writes or clears the run record of `branch` in `root`, and returns the exit code.

    `result` is the workflow's result when the caller holds it rather than a file.
    """
    paths = prruns.record_paths(root, branch)
    # A branch can commit its run directory as a symlink to anywhere the board can write.
    if paths[0].parent.is_symlink():
        _say(f"{paths[0].parent} is a symlink, not stamping")
        return 1
    paths = [path for path in paths if not path.parent.is_symlink()]
    if args.clear:
        try:
            for path in paths:
                path.unlink(missing_ok=True)
        except OSError as exc:
            _say(f"cannot remove the run record: {exc}")
            return 1
        return 0

    digest = tree_hash(root)
    if digest is None:
        _say(f"could not hash the tree in {root}, not stamping")
        return 0
    target = paths[0]
    previous = _previous(paths)
    early = args.phase in EARLY_PHASES or args.stop == "pr-opened"
    if early and _converged(previous):
        _say(
            f"{target} already records a converge, so this '{args.phase}' stamp from before it "
            "is not written (--clear first to start a new run)"
        )
        return 0

    record = _record(args, root, branch, digest, previous)
    if result is not None:
        _apply_result(record, result)
    elif args.result:
        _merge_result(record, Path(args.result))
    try:
        target.parent.mkdir(exist_ok=True)
    except OSError as exc:
        _say(f"cannot write {target}: {exc}")
        return 1
    # The exclude only keeps the worktree clean. A common git dir the run cannot write
    # must not cost the record.
    try:
        _exclude(root, target)
    except OSError as exc:
        _say(f"cannot add {target.parent.name}/ to info/exclude: {exc}")
    try:
        write_json(target, record, pretty=True)
    except OSError as exc:
        _say(f"cannot write {target}: {exc}")
        return 1
    return 0


def write_converge(
    run_args: dict,
    root: Path,
    phase: str,
    *,
    pid: object,
    cycle: int | None = None,
    scope: str | None = None,
    areas: str | None = None,
    result: dict | None = None,
) -> int:
    """Writes the run record of a converge the board follows, and returns the exit code.

    `run_args` are the arguments its workflow was started with. Unlike `run`, this stamps no task
    card, since that adopts the board the environment names.
    """
    cap = _int(run_args.get("cycleCap"))
    opts = argparse.Namespace(
        root=str(root),
        phase=phase,
        stage="converge",
        cycle=cycle,
        budget=None if cap is None else cap + (_int(run_args.get("approvedCycles")) or 0),
        gate_kind="ci" if run_args.get("gate") == "ci" else "local",
        pid=_int(pid),
        scope=scope,
        areas=areas,
        clear=False,
        stop=result and result["stop"],
        result=None,
    )
    return write_record(opts, root, checked_out(root), result=result)


def _stamp_card(args: argparse.Namespace, branch: str | None) -> bool:
    """Records the phase on the task card whose session this runs in. Returns whether it has one."""
    board, state_dir = os.environ.get("PULLMAN_BOARD"), os.environ.get("PULLMAN_STATE_DIR")
    if not board or not state_dir:
        return False
    try:
        sessions.adopt(board)
    except sessions.SessionError:
        return False
    card_id, kind = sessions.parse_name(sessions.own_session()) or ("", "")
    if kind != sessions.WORK_KIND:
        return False
    path = work_stage.stamp_path(Path(state_dir) / state.WORKFLOW_SUBDIR, card_id)
    try:
        if args.clear:
            path.unlink(missing_ok=True)
            return True
        path.parent.mkdir(parents=True, exist_ok=True)
        write_json(
            path,
            {
                "phase": args.phase,
                "stop": args.stop or None,
                "branch": None if (branch or "").startswith(DETACHED) else branch,
                "owner_pid": args.pid if args.pid is not None else os.getppid(),
                "at": time.time(),
            },
        )
    except OSError as exc:
        _say(f"cannot write {path}: {exc}")
    return True


def _say(message: str) -> None:
    print(f"pullman stamp: {message}", file=sys.stderr)


def _git(root: Path, *args: str) -> str | None:
    try:
        proc = subprocess.run(  # noqa: S603 - an argv list, never a shell
            ["git", "-C", str(root), *args], capture_output=True, text=True, timeout=30, check=False
        )
    except (OSError, subprocess.SubprocessError):
        return None
    return proc.stdout.strip() if proc.returncode == 0 else None


def checked_out(root: Path) -> str:
    """The checked-out branch, or `detached-<short sha>` without one."""
    branch = _git(root, "rev-parse", "--abbrev-ref", "HEAD")
    if branch and branch != "HEAD":
        return branch
    return f"{DETACHED}{_git(root, 'rev-parse', '--short', 'HEAD') or 'unknown'}"


def _previous(paths: list[Path]) -> dict:
    """The record the board shows: the first of `paths` that reads, or `{}`."""
    for path in paths:
        try:
            value = json.loads(path.read_text("utf-8"))
        except (OSError, ValueError):
            continue
        return value if isinstance(value, dict) else {}
    return {}


def _converged(record: dict) -> bool:
    return (
        record.get("stage") == "converge"
        or record.get("cycle") is not None
        or bool(record.get("verdict") or record.get("history") or record.get("review_scope"))
    )


def _now() -> str:
    return dt.datetime.now(dt.UTC).strftime("%Y-%m-%dT%H:%M:%SZ")


def _int(value: object) -> int | None:
    if isinstance(value, bool):
        return None
    try:
        return int(value)
    except (TypeError, ValueError):
        return None


def _record(args: argparse.Namespace, root: Path, branch: str, digest: str, previous: dict) -> dict:
    now = _now()
    budget = args.budget if args.budget is not None else _int(previous.get("budget"))
    gate_kind = args.gate_kind or previous.get("gate_kind")
    pid = args.pid if args.pid is not None else os.getppid()
    record = {
        "schema": prruns.SCHEMA,
        "branch": branch,
        "head_sha": _git(root, "rev-parse", "HEAD"),
        "tree_hash": digest,
        "stage": args.stage or STAGES.get(args.phase, "unknown"),
        "phase": args.phase,
        "cycle": None,
        "budget": budget,
        "gate_kind": gate_kind if gate_kind in GATE_KINDS else None,
        "stop": args.stop or None,
        "owner_pid": pid,
        "started_at": previous.get("started_at") or now,
        "updated_at": now,
        "finished_at": now if args.stop else None,
        "review_scope": None,
        "areas_reviewed": [],
        **EMPTY_RESULT,
    }
    if _same_run(previous, pid):
        record.update({key: previous[key] for key in CARRIED if key in previous})
    if args.cycle is not None:
        record["cycle"] = args.cycle
    if args.scope is not None:
        record["review_scope"] = args.scope or None
    if args.areas is not None:
        record["areas_reviewed"] = [a for a in args.areas.split(",") if a]
    return record


def _same_run(previous: dict, pid: int) -> bool:
    """Whether a stamp by `pid` continues the run `previous` records.

    The board reads a record with a `stop` as finished, and a live one as owned by its
    `owner_pid`. So a stop, or another owner, means this stamp starts a new run.
    """
    return (
        previous.get("schema") == prruns.SCHEMA
        and not previous.get("stop")
        and previous.get("owner_pid") == pid
    )


def _merge_result(record: dict, path: Path) -> None:
    """Merges the workflow result in `path` into `record`, noting a result it cannot read."""
    try:
        result = json.loads(path.read_text("utf-8"))
    except (OSError, ValueError) as exc:
        record["result_error"] = f"could not read the workflow result: {exc}"
        return
    if not isinstance(result, dict):
        record["result_error"] = "the workflow result is not a JSON object"
        return
    _apply_result(record, result)


def _apply_result(record: dict, result: dict) -> None:
    record.update(EMPTY_RESULT)
    record.pop("result_error", None)
    verdict = result.get("verdict") if isinstance(result.get("verdict"), dict) else {}
    record["verdict"] = verdict.get("verdict")
    record["summary"] = verdict.get("summary")
    record["what_this_does"] = verdict.get("whatThisDoes")
    record["versions"] = verdict.get("versions")
    record["what_to_test"] = verdict.get("whatToTest")
    blockers = verdict.get("blockers")
    record["blockers"] = [_blocker(b) for b in blockers] if isinstance(blockers, list) else []

    if result.get("reviewScope"):
        record["review_scope"] = result["reviewScope"]
    classification = result.get("classification")
    if isinstance(classification, dict):
        areas = [a for a in classification.get("areas") or [] if isinstance(a, dict)]
        record["classification"] = {
            "source": "classifier",
            "reviewed": [a.get("key") for a in areas if a.get("include")],
            "skipped": [
                {"key": a.get("key"), "why": a.get("why")} for a in areas if not a.get("include")
            ],
            "paired_correctness": bool(classification.get("pairCorrectness")),
            "summary": classification.get("summary"),
        }
        if record["classification"]["reviewed"]:
            record["areas_reviewed"] = record["classification"]["reviewed"]
    elif result.get("reviewScope"):
        record["classification"] = {"source": "unclassified", "reviewed": [], "skipped": []}
    # Only a classified run names its areas in `classification`. Any other run lists them here.
    classified = bool((record["classification"] or {}).get("reviewed"))
    if isinstance(result.get("areasReviewed"), list) and not classified:
        record["areas_reviewed"] = [a for a in result["areasReviewed"] if isinstance(a, str)]

    for key, source in (
        ("pending", "pending"),
        ("history", "history"),
        ("needs_input", "needsInput"),
        ("commits", "commits"),
        ("skipped", "skipped"),
    ):
        record[key] = result.get(source) or []
    if result.get("cycles") is not None:
        record["cycle"] = result["cycles"]
    if result.get("budget") is not None:
        record["budget"] = result["budget"]
    if result.get("gateKind") in GATE_KINDS:
        record["gate_kind"] = result["gateKind"]
    gate = result.get("gate")
    if isinstance(gate, dict):
        claims = [c for c in prruns.gate_claims(gate) if isinstance(c, str)]
        record["gate"] = {
            "passed": bool(gate.get("passed")),
            "summary": gate.get("summary"),
            "failures": gate.get("failures") or [],
            "trunkRedClaims": claims,
            # The older name, which contract version 1 keeps.
            "devRedClaims": claims,
        }


def _blocker(blocker: object) -> dict:
    """A verdict blocker as `{summary, file, line}`, reading a leading `path:line` from prose."""
    if isinstance(blocker, dict):
        return {
            "summary": blocker.get("summary") or blocker.get("title") or "",
            "file": blocker.get("file"),
            "line": _int(blocker.get("line")),
        }
    text = str(blocker)
    match = BLOCKER_AT.match(text.split(" ", 1)[0].rstrip(":,"))
    if match is None:
        return {"summary": text, "file": None, "line": None}
    return {"summary": text, "file": match["file"], "line": _int(match["line"])}


def _exclude(root: Path, target: Path) -> None:
    """Adds the record's directory to the repo's `info/exclude` unless git already ignores it.

    Otherwise the record would leave every worktree it is written in dirty.
    """
    if _git(root, "check-ignore", "-q", str(target)) is not None:
        return
    common = _git(root, "rev-parse", "--git-common-dir")
    if common is None:
        return
    exclude = (root / common).resolve() / "info" / "exclude"
    pattern = f"{target.parent.name}/"
    try:
        text = exclude.read_text("utf-8")
    except FileNotFoundError:
        text = ""
    if pattern in text.splitlines():
        return
    exclude.parent.mkdir(parents=True, exist_ok=True)
    with exclude.open("a", encoding="utf-8") as out:
        out.write(("\n" if text and not text.endswith("\n") else "") + pattern + "\n")
