"""The coordinator: one always-running session that steers pull requests to merge.

The board keeps one Claude session, `<board>-coordinator`, in the main checkout,
briefed by `prompts/coordinator.md` to rebase, restart and unstick every open
pull request, answer what a standing ruling decides, and report what is ready to
merge and in which order. It never merges: that stays the operator's, and a red
`dev` stays the dev-red lead's.

The board does the watching and the session only the judging, because a session
asked to re-read every pull request on a timer pays for the same table over and
over. Each tick sorts the open pull requests into one line each, from the
snapshot the board already holds, and the session is woken only when one enters
a state with something to do, and then with just the lines that moved. A
converge running or waiting on a red trunk wakes nobody, so a quiet night costs
nothing past a heartbeat.

It also reads the machine on a slower timer: memory pressure, swap and free
disk. A problem shows on the header button for as long as it lasts, and is
handed to the session once, when it first appears, to find what holds the
memory or the disk, clear what the janitor and snapshot thinning can, and tell
the operator the rest. Never every hour it persists: the
button already says so, and a session re-woken to repeat itself is the cost
this design exists to avoid.

A session that dies is started again with the dev-red lead's backoff, resuming
its conversation so whatever the operator was discussing with it survives. One
whose conversation has grown past `fresh_above_tokens` is started fresh at its
next wake instead, since every reply re-reads the whole of it and almost none
is still needed: what it acts on is rebuilt from the board, and what it must
remember, the operator's rulings among it, it keeps in its `state.json`. It
is keyed by no card, so no teardown or reap reaches it. The supervision runs on
its own timer in the server, never on the page's poll, for the dev-red lead's
reason: the night is when nobody has the page open.
"""

from __future__ import annotations

import contextlib
import json
import re
import shutil
import time
from pathlib import Path

import account_moves
import actions.common
import actions.work
import backends
import conversations
import devred
import sessions
import todos
import workflow
from providers import run, write_json
from providers.processes import PRESSURE_ARGV, pressure_name, pressure_rank

TICK_SECONDS = 60.0
# Older than this a pull request is dormant, and left alone unless it moves.
DORMANT_SECONDS = 7 * 86400

BRIEF = Path(__file__).resolve().parent / "prompts" / "coordinator.md"
DIR = "coordinator"
RECORD = "supervisor.json"
# Written by the session, read by the board for the header.
REPORT = "report.json"


def directory() -> Path:
    return workflow.directory() / DIR


# -- what each pull request is doing --------------------------------------------


# Lines that ask nothing of the session: a converge that is running, or one the
# board restarts by itself once the trunk is fixed. Entering one wakes nobody.
PASSIVE = (" converging", ": the board restarts it once fixed")


def passive(line: str) -> bool:
    return line.endswith(PASSIVE)


def classify(pull: dict, trunk: str, now: float) -> str | None:
    """One line saying what this pull request needs, or None when it is out of scope.

    The head is part of the line, so a push is a change even when the state is
    not. Distance behind the trunk is not, or every merge to it would wake the
    session for every pull request at once. Neither is a running converge's
    phase or head, which move on every step and every fix commit it makes.
    """
    if str(pull.get("state") or "OPEN") != "OPEN" or pull.get("draft"):
        return None
    if not pull.get("worktree"):
        return None
    run = pull.get("pr_run") or {}
    updated = pull.get("updated_ts") or 0.0
    if now - updated > DORMANT_SECONDS and not run.get("running"):
        return None
    head = str(pull.get("head_sha") or "")[:9] or "?"
    tag = f"#{pull.get('number')} @{head}"
    base = pull.get("base") or trunk
    if base != trunk:
        return f"{tag} stacked on {base}: never converge it"
    if pull.get("mergeable") == "CONFLICTING":
        return f"{tag} conflicts with {trunk}: rebase it"
    stop = run.get("stop")
    if run.get("dead"):
        return f"{tag} converge died mid-run: restart it"
    if run.get("running"):
        return f"#{pull.get('number')} converging"
    ready = str(run.get("verdict") or "").upper() == "READY"
    pushed = (pull.get("local_head") or {}).get("sha") == (pull.get("remote_head") or {}).get("sha")
    # Ahead of the stops, so a gate re-run by hand that went green reads as
    # ready even while the card still carries the stop it was blocked on.
    if ready and pull.get("bucket") == "green" and pushed:
        return f"{tag} merge-ready"
    if stop == "base-broken":
        return f"{tag} converge waits on a red {trunk}: the board restarts it once fixed"
    if stop == "needs-input":
        question = (run.get("questions") or ["a decision"])[0]
        return f"{tag} converge asks: {question}"
    if stop == "needs-approval":
        return f"{tag} converge spent its cycle budget short of ready"
    if stop == "not-converging":
        return f"{tag} converge is contested: a blocker came back unchanged"
    if stop == "gate-blocked":
        return f"{tag} converge READY but its gate is blocked ({pull.get('verdict')}): re-gate it"
    if ready:
        if not pushed:
            return f"{tag} converge READY with unpushed commits: push them"
        return f"{tag} converge READY, gate {pull.get('verdict')}"
    if stop:
        return f"{tag} converge stopped {stop}"
    return f"{tag} not converged yet"


def digest(pulls: list[dict], trunk: str, now: float) -> dict[str, str]:
    """Each in-scope pull request's line, by number."""
    lines = {}
    for pull in pulls:
        line = classify(pull, trunk, now)
        if line is not None:
            lines[str(pull.get("number"))] = line
    return lines


def changes(told: dict[str, str], lines: dict[str, str]) -> list[str]:
    """What moved since the session was last told, newest number first.

    Passive lines are among them, so a pass tells the whole story, but only the
    others are worth waking the session for.
    """
    out = [lines[pr] for pr in sorted(lines, key=int, reverse=True) if told.get(pr) != lines[pr]]
    gone = sorted((pr for pr in told if pr not in lines), key=int, reverse=True)
    out += [f"#{pr} left scope: merged, closed, drafted or dormant" for pr in gone]
    return out


# -- the machine ----------------------------------------------------------------

SWAP_ARGV = ("sysctl", "-n", "vm.swapusage")
SWAP_USED_RE = re.compile(r"used = ([\d.]+)([MG])")
GB = 1024**3


def swap_gb(raw: str | None) -> float | None:
    """Swap in use from `sysctl vm.swapusage`, in GB, or None where it says nothing."""
    found = SWAP_USED_RE.search(raw or "")
    if not found:
        return None
    used = float(found.group(1))
    return used / 1024 if found.group(2) == "M" else used


def read_machine() -> dict:
    """Memory pressure, swap and free disk, each None where it could not be read.

    Free disk is what `df` reports for the home volume, never Finder's figure,
    which counts the space Time Machine's local snapshots hold as available.
    """
    reading: dict = {"pressure": None, "swap_gb": None, "disk_free_gb": None}
    with contextlib.suppress(RuntimeError):
        reading["pressure"] = pressure_name(run(list(PRESSURE_ARGV), timeout=10))
    with contextlib.suppress(RuntimeError):
        reading["swap_gb"] = swap_gb(run(list(SWAP_ARGV), timeout=10))
    with contextlib.suppress(OSError):
        reading["disk_free_gb"] = shutil.disk_usage(Path.home()).free / GB
    return reading


def machine_problems(reading: dict, cfg: object) -> list[dict]:
    """What is wrong with the machine, each with the key it is told once under.

    The pressure key carries its level, so a warning that turns critical is
    told again. The others are told once until they clear.
    """
    problems = []
    pressure = reading.get("pressure")
    if pressure_rank(pressure) >= 2:
        problems.append({"key": f"pressure:{pressure}", "text": f"memory pressure is {pressure}"})
    swap = reading.get("swap_gb")
    if swap is not None and swap >= cfg.swap_alarm_gb:
        problems.append({"key": "swap", "text": f"swap holds {swap:.1f} GB"})
    free = reading.get("disk_free_gb")
    if free is not None and free < cfg.disk_alarm_gb:
        problems.append({"key": "disk", "text": f"only {free:.0f} GB free on disk"})
    return problems


# -- what the board remembers between ticks -------------------------------------


def load() -> dict:
    try:
        held = json.loads((directory() / RECORD).read_text("utf-8"))
    except (OSError, ValueError):
        return {}
    return held if isinstance(held, dict) else {}


def store(record: dict) -> None:
    with contextlib.suppress(OSError):
        path = directory() / RECORD
        path.parent.mkdir(parents=True, exist_ok=True)
        write_json(path, record)


def read_report() -> dict | None:
    """What the session last reported, kept to the shape the page draws.

    Written by a model, so every field is checked rather than trusted, and a
    field that is not what it should be is dropped rather than failing the rest.
    """
    try:
        raw = json.loads((directory() / REPORT).read_text("utf-8"))
    except (OSError, ValueError):
        return None
    if not isinstance(raw, dict):
        return None

    def numbers(key: str) -> list[int]:
        value = raw.get(key)
        if not isinstance(value, list):
            return []
        return [int(n) for n in value if isinstance(n, int) and not isinstance(n, bool)]

    needs = []
    for entry in raw.get("needs_you") or []:
        if isinstance(entry, dict) and isinstance(entry.get("question"), str):
            pr = entry.get("pr")
            needs.append({"pr": pr if isinstance(pr, int) else None, "question": entry["question"]})
    at = raw.get("at")
    summary = raw.get("summary")
    return {
        "at": float(at) if isinstance(at, (int, float)) and not isinstance(at, bool) else None,
        "merge_ready": numbers("merge_ready"),
        "merge_order": numbers("merge_order"),
        "needs_you": needs,
        "summary": summary if isinstance(summary, str) else "",
    }


# -- the session ----------------------------------------------------------------


def step(state: str, memory: dict, now: float, every: float, heartbeat: float, moved: bool) -> str:
    """spawn, backoff, pass or wait: what to do about the coordinator this tick.

    `asking` and `moving` wait: a prompt typed at a menu answers it, and a
    session moving accounts is about to be brought back by the move itself.
    """
    spawns = memory.get("spawns") or []
    if state in ("absent", "ended"):
        return "spawn" if now >= devred.next_spawn_at(spawns, now) else "backoff"
    if state != "resting":
        return "wait"
    gap = now - max([memory.get("passed_at") or 0.0, *spawns])
    if gap >= heartbeat or (moved and gap >= every):
        return "pass"
    return "wait"


def _lines(lines: dict[str, str]) -> str:
    return "\n".join(f"- {line}" for line in lines) if lines else "- none"


def _machine(problems: list[str]) -> str:
    if not problems:
        return ""
    return "\nThe machine needs attention (see Machine in your brief):\n" + _lines(problems)


def launch_message(lines: dict[str, str], checkout: Path, machine: list[str] = ()) -> str:
    ordered = [lines[pr] for pr in sorted(lines, key=int, reverse=True)]
    return (
        f"You are the board's coordinator. Your brief is your system prompt ({BRIEF}). "
        f"Main checkout: {checkout}. Your directory: {directory()}. "
        f"Your session name: {sessions.fixed_name(sessions.COORD_KIND)}. "
        "Run a pass now. The board read every pull request in scope as:\n"
        + _lines(ordered)
        + _machine(list(machine))
    )


def pass_message(moved: list[str], total: int, machine: list[str] = ()) -> str:
    if not moved and machine:
        return (
            f"Coordinator machine pass.{_machine(list(machine))}\nNo pull request changed. "
            f"Report it, refresh {directory() / REPORT}, then end your turn."
        )
    unchanged = total - len([m for m in moved if "left scope" not in m])
    head = (
        "Coordinator pass. Changed since your last pass:"
        if moved
        else ("Coordinator heartbeat pass. Nothing changed since your last pass:")
    )
    return (
        f"{head}\n{_lines(moved)}\n{max(unchanged, 0)} other pull requests are as you last saw "
        f"them.{_machine(list(machine))}\nAct on what changed, refresh {directory() / REPORT}, "
        "then end your turn."
    )


def context_full(cfg: object) -> bool:
    """Whether the coordinator's conversation has grown past `fresh_above_tokens`.

    A conversation that cannot be read is not full: starting fresh on no
    evidence would drop one the operator may be mid-way through.
    """
    used = conversations.context_tokens(workflow.claude_id(sessions.COORD_ID, sessions.COORD_KIND))
    return used is not None and used >= cfg.fresh_above_tokens


def supervise(board: object, engine: object | None = None, now: float | None = None) -> dict:
    """Read the pull requests, keep the coordinator alive, and wake it on a change.

    Acts only on a GitHub read that worked: an empty list from a failed read is
    not every pull request merging at once, and telling the session so would
    have it forget the lot.
    """
    now = time.time() if now is None else now
    cfg = board.cfg.coordinator
    memory = load()
    # Read before the pull requests, so a failed GitHub read never stops it.
    machine = memory.get("machine") or {}
    if now - (machine.get("at") or 0.0) >= cfg.health_every_minutes * 60:
        reading = read_machine()
        machine = {**reading, "at": now, "problems": machine_problems(reading, cfg)}
        memory["machine"] = machine
        store(memory)
    problems = machine.get("problems") or []
    keys = [p["key"] for p in problems]
    # A problem that cleared is forgotten, so its return is told again.
    told_machine = [k for k in memory.get("machine_told") or [] if k in keys]
    memory["machine_told"] = told_machine
    fresh = [p["text"] for p in problems if p["key"] not in told_machine]
    snap = board.snapshot()
    gh = (snap.get("panels") or {}).get("github") or {}
    if not gh.get("present") or not gh.get("ok"):
        status = {
            "checked_at": now,
            "error": gh.get("error") or "pull requests not readable",
            "machine": machine,
        }
        board.coordinator_status = status
        return status
    trunk = board.cfg.github.trunk if board.cfg.github else "main"
    lines = digest(snap.get("pulls") or [], trunk, now)
    engine = engine if engine is not None else backends.current()
    told = memory.get("told") or {}
    moved = changes(told, lines)
    actionable = [m for m in moved if not passive(m)]
    name = sessions.fixed_name(sessions.COORD_KIND)
    state = "moving" if account_moves.is_moving(name) else devred.observe_lead(engine, name)
    action = step(
        state,
        memory,
        now,
        cfg.every_minutes * 60,
        cfg.heartbeat_minutes * 60,
        bool(actionable or fresh),
    )
    checkout = todos.main_checkout(board.cfg.repo_root)
    if action == "spawn":
        spawns = [t for t in memory.get("spawns") or [] if now - t < devred.RESPAWN_WINDOW_SECONDS]
        memory.update(spawns=[*spawns, now], told=lines, passed_at=now, machine_told=keys)
        # Counted before it is attempted, as the lead's is, so a start that
        # hangs or fails still pushes the next one back.
        store(memory)
        try:
            actions.work.start_coordinator(
                board.cfg.repo_root,
                launch_message(lines, checkout, [p["text"] for p in problems]),
                model=cfg.model,
                engine=engine,
            )
            memory.pop("error", None)
            state = "working"
            print("board: started the coordinator", flush=True)
        except actions.common.ActionError as exc:
            memory["error"] = str(exc)
    elif action == "pass" and context_full(cfg):
        # Not counted as a spawn: nothing died, so no backoff is owed.
        memory.update(told=lines, passed_at=now, machine_told=keys)
        store(memory)
        try:
            actions.work.start_coordinator(
                board.cfg.repo_root,
                launch_message(lines, checkout, [p["text"] for p in problems]),
                fresh=True,
                model=cfg.model,
                engine=engine,
            )
            memory.pop("error", None)
            state = "working"
            print("board: started the coordinator in a fresh conversation", flush=True)
        except actions.common.ActionError as exc:
            memory["error"] = str(exc)
    elif action == "pass":
        with contextlib.suppress(sessions.SessionError):
            if engine.send_prompt(name, pass_message(moved, len(lines), fresh)):
                memory.update(told=lines, passed_at=now, machine_told=keys)
    store(memory)
    status = {
        "checked_at": now,
        "state": state,
        "step": action,
        "in_scope": len(lines),
        "pending": len(actionable),
        "passed_at": memory.get("passed_at"),
        "next_spawn_at": devred.next_spawn_at(memory.get("spawns") or [], now),
        "error": memory.get("error"),
        "machine": machine,
    }
    board.coordinator_status = status
    return status
