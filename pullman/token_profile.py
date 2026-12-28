"""On-demand local transcript accounting. Never send prompts or tool output to the board."""

from __future__ import annotations

import argparse
import itertools
import json
import math
import time
from datetime import datetime
from pathlib import Path

from . import agent_driver, agents, conversations, opened_prs, sessions, state, workflow


def options(parser: argparse.ArgumentParser) -> None:
    target = parser.add_mutually_exclusive_group()
    target.add_argument("session", nargs="?", help="board session name or conversation ID")
    target.add_argument("--pr", type=int, help="all retained conversations on this card")
    parser.add_argument(
        "--since", type=timestamp, help="inclusive ISO time, default five hours back"
    )
    parser.add_argument("--until", type=timestamp, help="exclusive ISO time, default now")
    parser.add_argument("--provider", choices=["claude", "codex", "antigravity"])
    parser.add_argument("--json", action="store_true")
    parser.add_argument(
        "--weights",
        nargs=3,
        type=float,
        metavar=("NEW", "READ", "OUT"),
        help="optional Claude estimate in allowance points per million tokens",
    )


def timestamp(value: str) -> float:
    try:
        return datetime.fromisoformat(value).timestamp()
    except (OverflowError, OSError) as exc:
        raise ValueError("timestamp outside supported date range") from exc


def record(path: Path) -> dict:
    try:
        obj = json.loads(path.read_bytes())
    except (ValueError, OSError):
        return {}
    return obj if isinstance(obj, dict) else {}


def index_roles(folder, result):
    roles = {}
    index = folder / workflow.ROLE_INDEX
    if index.is_file():
        with index.open("rb") as handle:
            for line in handle:
                item = decode(line)
                cid, parent, name = (item.get(k) for k in ("role", "parent", "session"))
                if (
                    isinstance(cid, str)
                    and agents.codex_id(cid)
                    and isinstance(parent, str)
                    and agents.codex_id(parent)
                    and isinstance(name, str)
                    and agent_driver.SESSION_RE.fullmatch(name)
                ):
                    roles[cid] = (parent, known_stage(item.get("stage")))
                    result.setdefault(parent, name)
    # The older registry has no session or stage. Report its workers separately.
    orphaned = set()
    registry = folder / "codex-roles.txt"
    if registry.is_file():
        for cid in registry.read_text(encoding="utf-8", errors="replace").split():
            if agents.codex_id(cid) and cid not in roles and cid not in result:
                orphaned.add(cid)
                result[cid] = "unassigned-codex-role"
    return roles, orphaned


def inventory(root: Path, pr: int | None):
    result = {}
    for path in (root / agent_driver.AGENTS_SUBDIR).glob("*.json"):
        cid = record(path).get("conversation")
        if isinstance(cid, str):
            result[cid] = path.stem
    selected = set()
    folder = root / state.WORKFLOW_SUBDIR
    linked = set()
    task_ids = set()
    if pr is not None:
        # This offline index has creation command spans, but no GitHub creation times.
        # Keep these candidate task sessions distinguishable from direct PR work.
        for key, value in record(folder / opened_prs.STATE_FILE).items():
            spans = value.get("prs") if isinstance(value, dict) else None
            if (
                sessions.WORK_ID_RE.fullmatch(key)
                and isinstance(spans, dict)
                and spans.get(str(pr))
            ):
                linked.add(key)
        task_ids.update(
            cid for cid, name in result.items() if any(name.endswith(f"-work-{k}") for k in linked)
        )
    for path in folder.glob("pr-*.json"):
        card = path.stem.removeprefix("pr-")
        if pr is not None and card != str(pr) and card not in linked:
            continue
        card_state = record(path)
        for field in ("claude", "superseded"):
            entries = card_state.get(field)
            if isinstance(entries, dict):
                for role, ids in entries.items():
                    if pr is not None and card != str(pr) and role != sessions.WORK_KIND:
                        continue
                    try:
                        name = sessions.session_name(card, role)
                    except sessions.SessionError:
                        name = None
                    for cid in ids if isinstance(ids, list) else [ids]:
                        if isinstance(cid, str):
                            if name:
                                result[cid] = name
                            else:
                                result.setdefault(cid, f"{path.stem}/{role}")
                            selected.add(cid)
                            if card in linked and role == sessions.WORK_KIND:
                                task_ids.add(cid)
    roles, orphaned = index_roles(folder, result)
    if pr is not None:
        result = {
            cid: name
            for cid, name in result.items()
            if cid in selected
            or cid in task_ids
            or f"-pr-{pr}-" in name
            or name.endswith(f"-pr-{pr}")
        }
        if not result:
            raise ValueError("no retained conversations for this pull request")
    return result, roles, orphaned, task_ids


def streams(ids: dict, start: float, roles: dict):
    # Index once per board. A parent can be silent for the entire window.
    claude = {cid for cid in ids if conversations.CONVERSATION_RE.fullmatch(cid)}
    if claude:
        for path in conversations.PROJECTS_DIR.glob("*/*.jsonl"):
            if path.stem not in claude:
                continue
            yield path.stem, path, "main"
            for child in (path.with_suffix("") / "subagents").rglob("agent-*.jsonl"):
                yield path.stem, child, child.stem
    codex = {agents.codex_id(cid): cid for cid in ids if agents.codex_id(cid)}
    role_threads = {
        agents.codex_id(cid): parent for cid, (parent, _) in roles.items() if parent in ids
    }
    codex.update(role_threads)
    if codex:
        active = (agents.CODEX_HOME / "sessions").glob("*/*/*/rollout-*.jsonl")
        archived = (agents.CODEX_HOME / "archived_sessions").glob("rollout-*.jsonl")
        for path in itertools.chain(active, archived):
            try:
                if path.stat().st_mtime < start:
                    continue
                thread = path.stem[-36:]
                if thread in codex:
                    yield codex[thread], path, thread if thread in role_threads else "main"
                    continue
                with path.open("rb") as handle:
                    meta = decode(handle.readline()).get("payload")
            except OSError:
                # The rollout may have moved to the archive during discovery.
                yield None, path, None
                continue
            if isinstance(meta, dict):
                for parent in (meta.get("parent_thread_id"), meta.get("session_id")):
                    if isinstance(parent, str) and parent in codex:
                        yield codex[parent], path, thread
                        break


def decode(line: bytes) -> dict:
    try:
        obj = json.loads(line)
    except ValueError:
        return {}
    return obj if isinstance(obj, dict) else {}


def stage(path: Path, worker: str) -> str:
    if worker == "main":
        return "main"
    meta = record(path.with_suffix(".meta.json"))
    # Only emit known workflow labels. General agent descriptions can contain the user's text.
    name = str(meta.get("description", "")).split(":")[0]
    return known_stage(name) if meta.get("inWorkflowRun") else "worker"


def known_stage(name):
    if isinstance(name, str) and name in {
        "verify",
        "compare",
        "bot",
        "scan",
        "triage",
        "judge",
        "verdict",
        "gate",
        "fix",
        "trim",
        "classify",
        "refute",
        "review",
    }:
        return name
    return "worker"


def count(usage: dict, key: str) -> int:
    n = usage.get(key)
    return n if type(n) is int and n > 0 else 0


def quantities(usage: dict, codex: bool) -> tuple[int, int, int, int]:
    fresh = count(usage, "input_tokens")
    read = count(usage, "cached_input_tokens" if codex else "cache_read_input_tokens")
    if codex:
        fresh = max(0, fresh - read)
    return fresh, count(usage, "cache_creation_input_tokens"), read, count(usage, "output_tokens")


def size(value) -> int:
    if isinstance(value, str):
        return len(value)
    if isinstance(value, list):
        return sum(
            len(x["text"]) for x in value if isinstance(x, dict) and isinstance(x.get("text"), str)
        )
    return 0


def inspect_stream(path: Path, codex: bool, start: float, end: float, seen: set) -> dict:
    requests = {}
    largest = []
    tools = {}
    previous = None
    malformed = 0
    with path.open("rb") as handle:
        for line_number, line in enumerate(handle):
            if codex:
                if b'"token_count"' not in line:
                    continue
            elif line.startswith(b'{"type":"api-request-blob"') or (
                b'"usage"' not in line and b'"tool_result"' not in line
            ):
                continue
            event = decode(line)
            if event and not codex and event.get("type") not in ("assistant", "user"):
                continue
            try:
                at = timestamp(event["timestamp"])
            except (KeyError, ValueError, TypeError, OverflowError, OSError):
                malformed += 1
                continue
            if codex:
                payload = event.get("payload") or {}
                if not isinstance(payload, dict) or payload.get("type") != "token_count":
                    continue
                info = payload.get("info") or {}
                if not isinstance(info, dict):
                    continue
                cumulative = info.get("total_token_usage")
                if cumulative and previous == cumulative:
                    continue
                previous = cumulative or previous
                usage = info.get("last_token_usage")
                key = (path.name, line_number)
            else:
                msg = event.get("message")
                if not isinstance(msg, dict) or at >= end:
                    continue
                blocks = msg.get("content")
                for block in blocks if isinstance(blocks, list) else []:
                    if not isinstance(block, dict):
                        continue
                    if block.get("type") == "tool_use":
                        name = block.get("name")
                        tools[str(block.get("id"))] = (
                            name
                            if name in ("Bash", "Read", "Grep", "Glob", "WebFetch", "Agent")
                            else "other"
                        )
                    if block.get("type") == "tool_result" and at >= start:
                        largest.append(
                            (
                                size(block.get("content")),
                                at,
                                tools.get(str(block.get("tool_use_id")), "other"),
                            )
                        )
                if event.get("type") != "assistant" or msg.get("model") == "<synthetic>":
                    continue
                key = msg.get("id") or event.get("requestId")
                if not isinstance(key, str) or not key:
                    continue
                usage = msg.get("usage")
            if not start <= at < end or not isinstance(usage, dict) or key in seen:
                continue
            values = quantities(usage, codex)
            if sum(values) and (key not in requests or sum(values) > sum(requests[key][1])):
                requests[key] = (at, values)
    seen.update(requests)
    rows = sorted(requests.values())
    contexts = [sum(v[:3]) for _, v in rows]
    return dict(
        requests=len(rows),
        skipped=malformed,
        first=rows[0][0] if rows else None,
        last=rows[-1][0] if rows else None,
        initial_context=contexts[0] if contexts else 0,
        peak_context=max(contexts, default=0),
        final_context=contexts[-1] if contexts else 0,
        **dict(zip(FIELDS, [sum(v[i] for _, v in rows) for i in range(4)], strict=True)),
        largest_results=[
            dict(chars=n, at=at, tool=name) for n, at, name in sorted(largest, reverse=True)[:5]
        ],
    )


FIELDS = ("fresh", "writes", "reads", "output")


def select_sessions(ids, args):
    if args.session:
        ids = {
            cid: name
            for cid, name in ids.items()
            if args.session in (cid, name, agents.codex_id(cid))
        }
        if not ids and (
            conversations.CONVERSATION_RE.fullmatch(args.session) or agents.codex_id(args.session)
        ):
            ids[args.session] = args.session
            # A UUID alone can identify either provider.
            if conversations.CONVERSATION_RE.fullmatch(args.session):
                ids[agents.CODEX_PREFIX + args.session] = args.session
        if not ids:
            raise ValueError("unknown session")
    if args.provider:
        ids = {
            cid: name for cid, name in ids.items() if agents.of_conversation(cid) == args.provider
        }
    return ids


def profile(root: Path, args: argparse.Namespace) -> dict:
    end = args.until if args.until is not None else time.time()
    start = args.since if args.since is not None else end - 18000
    if start >= end:
        raise ValueError("--since must precede --until")
    if args.weights and not all(math.isfinite(x) and x >= 0 for x in args.weights):
        raise ValueError("weights must be finite and nonnegative")
    ids, roles, orphaned, task_ids = inventory(root, args.pr)
    ids = select_sessions(ids, args)
    reports = {}
    seen = set()
    missing = 0
    scan_ids = ids.copy()
    if args.provider in (None, agents.CODEX) and any(agents.codex_id(cid) for cid in ids):
        scan_ids.update(dict.fromkeys(orphaned, "unassigned-codex-role"))
    unmatched = set()
    for cid, path, worker in streams(scan_ids, start, roles):
        if cid is None:
            missing += 1
            continue
        provider = agents.of_conversation(cid)
        try:
            if path.stat().st_mtime < start:
                continue
            row = inspect_stream(path, provider == agents.CODEX, start, end, seen)
        except OSError:
            missing += 1
            continue
        if not row["requests"] and not row["skipped"]:
            continue
        if cid in orphaned and row["requests"]:
            unmatched.add(cid)
        if cid not in ids:
            continue
        session = reports.setdefault(
            cid, dict(session=ids[cid], conversation=cid, provider=provider, workers=[])
        )
        if cid in task_ids:
            session["candidate_task"] = True
        role = roles.get(agents.CODEX_PREFIX + worker) if provider == agents.CODEX else None
        row.update(worker=worker, stage=role[1] if role else stage(path, worker))
        session["workers"].append(row)
    for session in reports.values():
        workers = session["workers"]
        for key in (*FIELDS, "requests", "skipped"):
            session[key] = sum(w[key] for w in workers)
        session["total"] = sum(session[k] for k in FIELDS)
        session["last"] = max((w["last"] or 0 for w in workers), default=0)
        if args.weights and session["provider"] == agents.CLAUDE:
            a, b, c = args.weights
            session["estimated_points"] = round(
                (
                    (session["fresh"] + session["writes"]) * a
                    + session["reads"] * b
                    + session["output"] * c
                )
                / 1e6,
                3,
            )
    by_stage = {}
    for session in reports.values():
        for worker in session["workers"]:
            key = (session["provider"], worker["stage"])
            totals = by_stage.setdefault(key, dict(provider=key[0], stage=key[1]))
            for field in (*FIELDS, "requests"):
                totals[field] = totals.get(field, 0) + worker[field]
    return dict(
        stages=list(by_stage.values()),
        since=start,
        until=end,
        unreadable=missing,
        unlinked_codex_roles=len(unmatched),
        weights=args.weights,
        unsupported=sorted(
            {
                agents.of_conversation(cid)
                for cid in ids
                if agents.of_conversation(cid) == agents.ANTIGRAVITY
            }
        ),
        sessions=sorted(reports.values(), key=lambda x: -x["total"]),
    )


def run(root: Path, args: argparse.Namespace) -> int:
    report = profile(root, args)
    if args.json:
        print(json.dumps(report, indent=2))
        return 0
    print("Local transcripts across accounts. Raw tokens include cache reads.")
    print("Last local  Provider    Requests      Fresh     Writes        Reads     Output  Session")
    for s in report["sessions"]:
        last = datetime.fromtimestamp(s["last"]).strftime("%H:%M:%S") if s["last"] else "unknown"
        estimate = f"  ~{s['estimated_points']:.2f} pts" if "estimated_points" in s else ""
        print(
            f"{last}    {s['provider']:10} {s['requests']:8,} {s['fresh']:10,}"
            f" {s['writes']:10,} {s['reads']:12,} {s['output']:10,}  {s['session']}{estimate}"
        )
        if args.session:
            for w in s["workers"]:
                print(
                    f"  {w['stage']:10} {w['worker']}  context {w['initial_context']:,}"
                    f" -> {w['final_context']:,} (peak {w['peak_context']:,})"
                    f" writes {w['writes']:,}, output {w['output']:,}"
                )
    if args.pr is not None or args.session:
        for stage_row in report["stages"]:
            print(
                f"  {stage_row['provider']} {stage_row['stage']}: "
                f"{stage_row['requests']:,} requests, {stage_row['writes']:,} writes, "
                f"{stage_row['reads']:,} reads, {stage_row['output']:,} output"
            )
    if not report["sessions"]:
        print("No matching token records found.")
    for provider in report["unsupported"]:
        print(f"{provider} does not expose token counts.")
    if any(s.get("candidate_task") for s in report["sessions"]):
        print(
            "Includes candidate work sessions from the local PR index. "
            "Creation times are unverified and tasks may span multiple PRs."
        )
    if report["unlinked_codex_roles"]:
        print("Some historical Codex roles lack a parent. Session and PR totals can be partial.")
    if report["unreadable"] or any(s["skipped"] for s in report["sessions"]):
        print("Partial data. Some files or records could not be read.")
    return 0
