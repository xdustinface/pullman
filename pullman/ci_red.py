"""The trunk-red script a repo gets when `[trunk_red]` names none: claims read from GitHub CI.

Each workflow whose latest finished push run on the trunk failed is one open claim.
The claim closes by itself once a later run of that workflow passes, so it keeps no
record and nothing needs resolving. A cancelled or skipped run decides nothing.
A re-run still going counts as the attempt it repeats, so starting one keeps the claim open.

A single failed run is `suspected`, since it may be a flake. It is `confirmed` once
two runs in a row failed, or a re-run of the failed jobs failed again.

Runs as `python3 ci_red.py --repo <checkout> list --json`, the contract every
trunk-red script answers, and needs only `gh` signed in to the repo.
"""

from __future__ import annotations

import argparse
import json
import re
import subprocess
import sys
from datetime import datetime

RED = ("failure", "timed_out", "startup_failure")
GREEN = ("success", "neutral")
RUN_FIELDS = "databaseId,workflowName,status,conclusion,attempt,createdAt,updatedAt,url,headSha"
RUN_LIMIT = 100


class GhError(Exception):
    pass


def gh(repo: str, *args: str) -> str:
    try:
        proc = subprocess.run(  # noqa: S603 - an argv list, never a shell
            ["gh", *args], cwd=repo, capture_output=True, text=True, check=False
        )
    except FileNotFoundError as exc:
        raise GhError("gh is not on PATH") from exc
    if proc.returncode != 0:
        detail = (proc.stderr or proc.stdout or "").strip().splitlines()
        raise GhError(f"gh {' '.join(args[:2])}: {detail[0] if detail else proc.returncode}")
    return proc.stdout


def _epoch(stamp: str) -> float:
    return datetime.fromisoformat(stamp.replace("Z", "+00:00")).timestamp()


def claim_id(workflow: str) -> str:
    return "ci-" + (re.sub(r"[^a-z0-9]+", "-", workflow.lower()).strip("-") or "workflow")


def finished_attempt(repo: str, run: dict) -> dict:
    """The run as of its last finished attempt. `gh run list` shows only the latest one."""
    attempt = int(run.get("attempt") or 1)
    if run.get("status") == "completed" or attempt < 2:
        return run
    path = f"repos/{{owner}}/{{repo}}/actions/runs/{run['databaseId']}/attempts/{attempt - 1}"
    prior = json.loads(gh(repo, "api", path))
    return {
        **run,
        "status": prior.get("status"),
        "conclusion": prior.get("conclusion"),
        "attempt": attempt - 1,
        "updatedAt": prior.get("updated_at") or run.get("updatedAt"),
    }


def red_streaks(runs: list[dict]) -> dict[str, list[dict]]:
    """Maps each red workflow to its failed runs since it last passed, newest first."""
    streaks: dict[str, list[dict]] = {}
    settled: set[str] = set()
    for run in sorted(runs, key=lambda r: r.get("createdAt") or "", reverse=True):
        workflow = str(run.get("workflowName") or "")
        conclusion = run.get("conclusion")
        if workflow in settled or run.get("status") != "completed":
            continue
        if conclusion in RED:
            streaks.setdefault(workflow, []).append(run)
        elif conclusion in GREEN:
            settled.add(workflow)
    return streaks


def claim(workflow: str, streak: list[dict], failed_jobs: list[str]) -> dict:
    """The claim for one red workflow, in the shape the board reads."""
    latest = streak[0]
    rerun = int(latest.get("attempt") or 1) > 1
    confirmed_at = None
    if len(streak) > 1:
        confirmed_at = _epoch(streak[-2]["updatedAt"])
    elif rerun:
        confirmed_at = _epoch(latest["updatedAt"])
    return {
        "id": claim_id(workflow),
        "status": "confirmed" if confirmed_at is not None else "suspected",
        "half": workflow,
        "targets": [{"kind": "job", "target": name} for name in failed_jobs],
        "created_at": _epoch(streak[-1]["createdAt"]),
        "confirmed_at": confirmed_at,
        "failed_runs": len(streak),
        "run": latest["databaseId"],
        "url": latest.get("url"),
        "sha": latest.get("headSha"),
        # The head of the first failed run. A later push may only have repeated the failure.
        "broke_sha": streak[-1].get("headSha"),
    }


def read_claims(repo: str) -> tuple[str, list[dict]]:
    """Returns the trunk and its open claims."""
    trunk = gh(repo, "repo", "view", "--json", "defaultBranchRef", "-q", ".defaultBranchRef.name")
    trunk = trunk.strip()
    # Read per workflow, so a workflow that runs rarely is not crowded out by busier ones.
    runs = []
    for workflow in json.loads(gh(repo, "workflow", "list", "--json", "id")):
        raw = gh(
            repo,
            "run",
            "list",
            "--workflow",
            str(workflow["id"]),
            "--branch",
            trunk,
            "--event",
            "push",
            "--limit",
            str(RUN_LIMIT),
            "--json",
            RUN_FIELDS,
        )
        runs += [finished_attempt(repo, run) for run in json.loads(raw)]
    claims = []
    for workflow, streak in sorted(red_streaks(runs).items()):
        latest = streak[0]
        jobs = json.loads(
            gh(
                repo,
                "run",
                "view",
                str(latest["databaseId"]),
                "--attempt",
                str(latest.get("attempt") or 1),
                "--json",
                "jobs",
            )
        )
        failed = [j["name"] for j in jobs.get("jobs") or [] if j.get("conclusion") in RED]
        claims.append(claim(workflow, streak, failed))
    return trunk, claims


def _find(claims: list[dict], wanted: str) -> dict:
    for c in claims:
        if c["id"] == wanted:
            return c
    raise GhError(
        f"no open claim {wanted}: open are {', '.join(c['id'] for c in claims) or 'none'}"
    )


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="ci_red.py",
        description=(
            "Open claims on the trunk, read from GitHub CI. A claim closes by itself once its "
            "workflow passes on the trunk, so there is nothing to record, take over or resolve."
        ),
    )
    parser.add_argument("--repo", default=".", help="the checkout gh reads the repo from")
    commands = parser.add_subparsers(dest="command", required=True)
    listing = commands.add_parser("list", help="the open claims")
    listing.add_argument("--json", action="store_true", help="print them as JSON")
    show = commands.add_parser("show", help="one claim, with its run and failed jobs")
    show.add_argument("id")
    release = commands.add_parser(
        "release", help="re-run the failed jobs of a claim that does not reproduce on the trunk"
    )
    release.add_argument("id")
    args = parser.parse_args(argv)

    try:
        trunk, claims = read_claims(args.repo)
        if args.command == "list" and args.json:
            print(json.dumps(claims))
        elif args.command == "list":
            for c in claims:
                jobs = ", ".join(t["target"] for t in c["targets"])
                print(f"{c['id']}  {c['status']}  {c['half']}: {jobs}  {c['url']}")
            if not claims:
                print(f"{trunk} is green")
        elif args.command == "show":
            c = _find(claims, args.id)
            print(json.dumps(c, indent=2))
            print(f"Failed logs: gh run view {c['run']} --log-failed")
        else:
            c = _find(claims, args.id)
            gh(args.repo, "run", "rerun", str(c["run"]), "--failed")
            print(f"Re-running the failed jobs of run {c['run']}. {c['id']} closes if they pass.")
    except (GhError, ValueError, KeyError) as exc:
        print(f"ci_red: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
