"""Build work running outside the build lanes, read from the process table.

Each build is reported once, at its root (the topmost matched process), carrying
its subtree's CPU and memory. Memory double counts shared pages, so it is approximate.
Cost is claimed only from measured CPU, never from which pattern matched.
"""

from __future__ import annotations

import os
import re
import time
from collections.abc import Callable
from typing import NamedTuple

from .. import platforms
from ..config import ProcessConfig
from ..model import HeavyProcess, InteractiveBuild, LaneActivity
from . import run

# `-ww` stops macOS `ps` truncating a command to the terminal width.
PS_ARGV = ("ps", "-Aww", "-o", "pid,ppid,pcpu,etime,time,rss,command")
PRESSURE_NAMES = {
    platforms.NORMAL: "normal",
    platforms.WARNING: "warning",
    platforms.CRITICAL: "critical",
}

COMMAND_CHARS = 160
# How many space-separated tokens an executable path with spaces may span.
MAX_PATH_TOKENS = 4
WORKTREE_RE = re.compile(r"worktrees/([^/\s]+)")
# A pattern's word, or an option with the word after it.
PHRASE_RE = re.compile(r"-\S* \S+|\S+")

# `%CPU` on macOS is a decaying average, so a process under this has been quiet a while.
IDLE_PERCENT = 0.5

# The agents a board can start, by executable name.
AGENTS = ("claude", "codex", "agy")

ACTIVE = "active"
DAEMON = "daemon"
REMNANT = "remnant"
# A build daemon working for an admitted build, presumed while a gradle client holds a lane.
SERVING = "serving"

# How many refreshes old the last CPU reading may be and still be compared with the next.
# Past that the share would average a stretch nobody watched, not the machine as it is.
CPU_BASELINE_REFRESHES = 6


class ProcessProvider:
    """Reads the process table. The `ps` call is injectable so tests can feed it one."""

    kind = "processes"
    name = "processes"

    def __init__(
        self,
        cfg: ProcessConfig,
        reader: Callable[[], str] | None = None,
        pressure_reader: Callable[[], str] | None = None,
        ticks_reader: Callable[[], tuple[int, int] | None] | None = None,
        clock: Callable[[], float] = time.monotonic,
    ) -> None:
        self.cfg = cfg
        self._read_ps = reader or (lambda: run(list(PS_ARGV), timeout=30))
        self._read_pressure = pressure_reader or _read_pressure
        self._read_ticks = ticks_reader or platforms.cpu_ticks
        self._clock = clock
        self._ticks: tuple[tuple[int, int], float] | None = None

    def read(self) -> dict:
        cores = os.cpu_count() or 1
        load = list(os.getloadavg())
        return {
            "rows": parse_ps(self._read_ps()),
            "load": load,
            "cores": cores,
            "load_per_core": round(load[0] / cores, 2),
            "cpu_busy": self._cpu_busy(),
            "pressure": self._read_pressure(),
            "patterns": list(self.cfg.patterns),
        }

    def _cpu_busy(self) -> float | None:
        """Returns the percent of core time spent busy since the last reading, or None.

        The first reading has nothing to compare with, and neither has one that follows
        an unreadable or a long past reading.
        """
        before, self._ticks = self._ticks, None
        ticks = self._read_ticks()
        if ticks is None:
            return None
        now = self._clock()
        self._ticks = (ticks, now)
        if before is None or now - before[1] > CPU_BASELINE_REFRESHES * self.cfg.ttl:
            return None
        return busy_share(before[0], ticks)


def _read_pressure() -> str | None:
    return PRESSURE_NAMES.get(platforms.memory_pressure())


def busy_share(before: tuple[int, int], after: tuple[int, int]) -> float | None:
    """Returns the percent of core time spent busy between two `platforms.cpu_ticks` readings.

    None when a counter went backwards, as the 32-bit counters of macOS do when they wrap.
    """
    busy, idle = after[0] - before[0], after[1] - before[1]
    if busy < 0 or idle < 0 or busy + idle == 0:
        return None
    return round(100.0 * busy / (busy + idle), 1)


def pressure_rank(name: str | None) -> int:
    """Returns the numeric level of a pressure name, or 0 when it is unknown."""
    for level, label in PRESSURE_NAMES.items():
        if label == name:
            return level
    return 0


def cores_used(cpu_percent: float | None) -> float | None:
    """Returns CPU percent as cores, comparable with a load average."""
    return None if cpu_percent is None else cpu_percent / 100.0


def _cores_phrase(cpu_percent: float, cores: int | None) -> str | None:
    """Returns a phrase such as "about 4 of the 12 cores", or None."""
    used = cores_used(cpu_percent)
    if used is None or not cores:
        return None
    if used < 1:
        return f"less than one of the {cores} cores"
    return f"about {used:.0f} of the {cores} cores"


def alarm_state(
    *,
    count: int,
    cpu_percent: float,
    rss_mb: float,
    load_per_core: float | None,
    load: float | None,
    cores: int | None,
    pressure: str | None,
    cfg: ProcessConfig,
) -> tuple[str, str | None, str]:
    """Returns how loudly to report unslotted work (`quiet`, `informational` or `alarm`), why,
    and the machine's condition outside the lanes (`calm`, `strained` or `unread`).

    `alarm` needs a machine in trouble or a large unslotted footprint. Count alone
    never reaches it. The condition tells a calm `informational` from a strained or unread one.
    """
    if count <= 0:
        return "quiet", None, "calm"

    overloaded = load_per_core is not None and load_per_core >= cfg.alarm_load_per_core
    starved = pressure is not None and pressure_rank(pressure) >= cfg.alarm_pressure_level
    heavy_cpu = cpu_percent >= cfg.alarm_cpu_percent
    heavy_rss = rss_mb / 1024.0 >= cfg.alarm_rss_gb
    triggered = overloaded or starved or heavy_cpu or heavy_rss

    # The count is a floor on the alarm, never a cause of it.
    if triggered and count >= cfg.alert_unslotted:
        return (
            "alarm",
            _alarm_sentence(
                overloaded=overloaded,
                starved=starved,
                heavy_cpu=heavy_cpu,
                heavy_rss=heavy_rss,
                cpu_percent=cpu_percent,
                rss_mb=rss_mb,
                load=load,
                cores=cores,
                pressure=pressure,
            ),
            "strained",
        )
    if triggered:
        builds = "build" if count == 1 else "builds"
        return (
            "informational",
            f"Machine is under strain, but only {count} uncapped {builds} to account for it.",
            "strained",
        )

    if load is None:
        return "informational", "Machine health could not be read.", "unread"
    calm = f"Machine healthy: load {load:.0f}"
    calm += f" on {cores} cores" if cores else ""
    calm += f", memory {pressure}" if pressure else ""
    return "informational", calm + ".", "calm"


def _alarm_sentence(
    *,
    overloaded: bool,
    starved: bool,
    heavy_cpu: bool,
    heavy_rss: bool,
    cpu_percent: float,
    rss_mb: float,
    load: float | None,
    cores: int | None,
    pressure: str | None,
) -> str:
    """Returns the machine's condition, then what the uncapped builds account for."""
    share = _cores_phrase(cpu_percent, cores)
    held = f"{rss_mb / 1024.0:.1f} GB"

    condition = []
    if overloaded:
        seen = f"load {load:.0f}" if load is not None else "load is high"
        condition.append(f"{seen} on {cores} cores" if cores else seen)
    if starved:
        condition.append(
            f"memory pressure is {pressure}" if overloaded else f"pressure is {pressure}"
        )
    if condition:
        head = "Machine overloaded" if overloaded else "Machine low on memory"
        sentences = [f"{head}: {' and '.join(condition)}."]
        # Always name the uncapped share, so the reader sees whether these builds are the cause.
        attributed = []
        if share:
            attributed.append(f"using {share}")
        if heavy_rss or not share:
            attributed.append(f"holding {held}")
        if attributed:
            sentences.append(f"Uncapped builds are {' and '.join(attributed)}.")
        return " ".join(sentences)

    own = []
    if heavy_cpu and share:
        own.append(f"using {share}")
    if heavy_rss:
        own.append(f"holding {held}")
    if not own:
        own.append(f"holding {held}")
    return f"Uncapped builds are {' and '.join(own)}."


def parse_duration(value: str) -> float | None:
    """Returns seconds from a `ps` duration `[[DD-]HH:]MM:SS[.ss]`, or None.

    The leading unit is unbounded: `1076:01.65` is 1076 minutes.
    """
    days = 0.0
    if "-" in value:
        head, _, value = value.partition("-")
        try:
            days = float(head)
        except ValueError:
            return None
    parts = value.split(":")
    if not 1 <= len(parts) <= 3:
        return None
    total = 0.0
    for part in parts:
        try:
            total = total * 60 + float(part)
        except ValueError:
            return None
    return days * 86400 + total


def parse_ps(raw: str) -> list[dict]:
    """Parse `pid ppid pcpu etime time rss command` rows, skipping the header and any junk.

    Each row also names its executable as `exe`. Finding it asks the disk about the path, so it
    is done once per reading rather than by each build that classifies the rows.
    """
    rows: list[dict] = []
    for line in raw.splitlines():
        parts = line.split(None, 6)
        if len(parts) < 7 or not parts[0].isdigit():
            continue
        try:
            row = {
                "pid": int(parts[0]),
                "ppid": int(parts[1]),
                "cpu": float(parts[2]),
                "rss": float(parts[5]),
                "command": parts[6],
            }
        except ValueError:
            continue
        row["age_seconds"] = parse_duration(parts[3])
        row["cpu_seconds"] = parse_duration(parts[4])
        row["exe"] = exe_name(row["command"])
        rows.append(row)
    return rows


def exe_name(command: str) -> str:
    """Returns the executable's basename from a `ps` command line.

    `ps` joins argv with spaces, so a first token that is a missing path is
    extended token by token until it exists. `(name)` loses its parentheses.
    """
    first = command.split(" ", 1)[0].strip()
    if first.startswith("(") and first.endswith(")"):
        first = first[1:-1]
    elif first.startswith("/") and not os.path.exists(first):
        tokens = command.split(" ")
        for count in range(2, min(len(tokens), MAX_PATH_TOKENS) + 1):
            candidate = " ".join(tokens[:count])
            if os.path.exists(candidate):
                first = candidate
                break
    return first.rsplit("/", 1)[-1] or first


def matches(command: str, name: str, patterns: tuple[str, ...]) -> str | None:
    """Returns the first pattern this command matches, or None.

    A pattern's first term must equal the executable `name`, or with a `/` appear in
    the command. One ending in `*` must start the name, in any case, as `python*` does
    for `Python` and `python3.14`. Each other term must appear in the command, one starting
    with `-` together with the term after it. The first term is not a substring match, so a
    `zsh -c "cargo test"` wrapper is not taken for `cargo`.
    """
    for pattern in patterns:
        terms = pattern.split()
        if not terms:
            continue
        head = terms[0]
        if "/" in head:
            head_found = head in command
        elif head.endswith("*"):
            head_found = name.lower().startswith(head[:-1].lower())
        else:
            head_found = head == name
        phrases = PHRASE_RE.findall(" ".join(terms[1:]))
        if head_found and all(phrase in command for phrase in phrases):
            return pattern
    return None


def worktree_of(command: str) -> str | None:
    found = WORKTREE_RE.search(command)
    return found.group(1) if found else None


def is_daemon(command: str, patterns: tuple[str, ...]) -> bool:
    """Whether this is a build daemon, marked by an argument or main class anywhere in it."""
    return any(pattern in command for pattern in patterns)


def serves_slotted_gradle(
    rows: list[dict], slot_owners: dict[int, int], cfg: ProcessConfig
) -> bool:
    """Whether any lane is currently held by a gradle client.

    Gradle compiles in a detached daemon that no ancestry links to its client.
    While a gradle client holds a lane, a busy daemon is presumed to serve it.
    """
    by_pid = {row["pid"]: row for row in rows}
    for owner in slot_owners:
        for member in subtree_pids(rows, owner):
            row = by_pid.get(member)
            if row is None:
                continue
            if any(marker in row["command"].lower() for marker in cfg.gradle_markers):
                return True
    return False


def activity_class(
    *,
    cpu_percent: float,
    age_seconds: float | None,
    ppid: int,
    command: str,
    cfg: ProcessConfig,
    gradle_slotted: bool = False,
    orphan_parents: frozenset[int] = frozenset({0, 1}),
) -> str:
    """Returns what this process is doing: ACTIVE, SERVING, DAEMON or REMNANT.

    A remnant is quiet and either orphaned (reparented to one of `orphan_parents`)
    or idle past `remnant_idle_seconds`. Any doubt reads as active, since calling a
    live build a leftover is the worse mistake.
    """
    if is_daemon(command, cfg.daemon_patterns):
        if cpu_percent < cfg.active_cpu_percent:
            return DAEMON
        return SERVING if gradle_slotted else ACTIVE
    if cpu_percent >= cfg.active_cpu_percent:
        return ACTIVE
    if age_seconds is not None and age_seconds < cfg.young_seconds:
        return ACTIVE
    # A few percent of decaying `%CPU` means the tree was busy recently.
    if cpu_percent > cfg.wedge_cpu_percent:
        return ACTIVE
    orphaned = ppid in orphan_parents or ppid <= 1
    if orphaned or (age_seconds is not None and age_seconds >= cfg.remnant_idle_seconds):
        return REMNANT
    return ACTIVE


def classify(
    rows: list[dict],
    cfg: ProcessConfig,
    slot_owners: dict[int, int],
    *,
    gradle_slotted: bool = False,
) -> list[HeavyProcess]:
    """Rolls matched processes up to their roots and marks each slotted or not.

    `slot_owners` maps a lane holder's pid to its lane. A root takes the lane of its
    nearest ancestor holding one, or of the sccache client it compiles for.
    """
    by_pid = {row["pid"]: row for row in rows}
    orphans = platforms.orphan_parents(rows)
    matched: dict[int, str] = {}
    for row in rows:
        found = matches(row["command"], row["exe"], cfg.patterns)
        if found is not None:
            matched[row["pid"]] = found

    def ancestors(pid: int):
        """Yields each ancestor, stopping on a cycle or a pid missing from the table."""
        seen = {pid}
        current = by_pid.get(pid)
        while current is not None:
            parent = current["ppid"]
            if parent in seen or parent <= 0:
                return
            seen.add(parent)
            current = by_pid.get(parent)
            if current is None:
                return
            yield current

    # A matched process with a matched ancestor is part of that build, not its own.
    roots = [
        pid for pid in matched if not any(parent["pid"] in matched for parent in ancestors(pid))
    ]

    children: dict[int, list[int]] = {}
    for row in rows:
        children.setdefault(row["ppid"], []).append(row["pid"])

    def subtree(pid: int) -> list[dict]:
        out: list[dict] = []
        stack = [pid]
        seen: set[int] = set()
        while stack:
            current = stack.pop()
            if current in seen:
                continue
            seen.add(current)
            row = by_pid.get(current)
            if row is not None:
                out.append(row)
            stack.extend(children.get(current, []))
        return out

    def lane_of(pid: int) -> int | None:
        if pid in slot_owners:
            return slot_owners[pid]
        return next(
            (slot_owners[a["pid"]] for a in ancestors(pid) if a["pid"] in slot_owners), None
        )

    handed_over = {
        unit: lane
        for row in rows
        if (unit := client_unit(row)) is not None and (lane := lane_of(row["pid"])) is not None
    }

    heavy: list[HeavyProcess] = []
    for pid in roots:
        row = by_pid[pid]
        tree = subtree(pid)
        lane = lane_of(pid)
        if lane is None:
            lane = handed_over.get(compile_unit(row["command"]))
        worktree = next((w for w in (worktree_of(r["command"]) for r in tree) if w), None)
        cpu = round(sum(r["cpu"] for r in tree), 1)
        # The oldest process's age, since a root can be younger than what it re-exec'd.
        ages = [r["age_seconds"] for r in tree if r.get("age_seconds") is not None]
        age = max(ages) if ages else None
        heavy.append(
            HeavyProcess(
                pid=pid,
                ppid=row["ppid"],
                name=row["exe"],
                command=row["command"][:COMMAND_CHARS],
                cpu=cpu,
                rss_mb=round(sum(r["rss"] for r in tree) / 1024.0, 1),
                own_cpu=round(row["cpu"], 1),
                processes=len(tree),
                slotted=lane is not None,
                slot=lane,
                worktree=worktree,
                matched=matched[pid],
                age_seconds=age,
                activity=activity_class(
                    cpu_percent=cpu,
                    age_seconds=age,
                    ppid=row["ppid"],
                    command=row["command"],
                    cfg=cfg,
                    gradle_slotted=gradle_slotted,
                    orphan_parents=orphans,
                ),
            )
        )
    # Active work first, so the panel's row budget is never spent on idle processes.
    order = {ACTIVE: 0, SERVING: 1, DAEMON: 2, REMNANT: 3}
    heavy.sort(key=lambda h: (order.get(h.activity, 3), -h.cpu, -h.rss_mb, h.pid))
    return heavy


def subtree_pids(rows: list[dict], root: int) -> set[int]:
    """Returns every pid under `root`, inclusive."""
    children: dict[int, list[int]] = {}
    for row in rows:
        children.setdefault(row["ppid"], []).append(row["pid"])
    out: set[int] = set()
    stack = [root]
    while stack:
        current = stack.pop()
        if current in out:
            continue
        out.add(current)
        stack.extend(children.get(current, []))
    return out


class Attribution(NamedTuple):
    """Whose build a tree is, and which IDE instance it belongs to.

    One IDE build owns several sibling trees, which `ide_pid` joins. A terminal build has none.
    """

    kind: str
    label: str
    ide_pid: int | None


class Claim(NamedTuple):
    """One busy tree that was attributed, and what it is burning."""

    attribution: Attribution
    pid: int
    cpu: float
    rss_mb: float
    processes: int
    command: str


def attribute(by_pid: dict[int, dict], pid: int, cfg: ProcessConfig) -> Attribution | None:
    """Returns whose build this is from its ancestry, or None when it cannot be told.

    The agent check comes first, since every agent also has a terminal ancestor,
    as in `zsh -> claude -> -zsh -> login -fpl dev -> iTerm2`. The agent is matched
    by executable name, because worktrees can live under `.claude/worktrees/`.
    An IDE is matched by an app ancestor, never by the JVM a process runs on.
    """
    chain: list[dict] = []
    seen = {pid}
    current = by_pid.get(pid)
    while current is not None:
        parent = current["ppid"]
        if parent in seen or parent <= 0:
            break
        seen.add(parent)
        current = by_pid.get(parent)
        if current is None:
            break
        chain.append(current)

    if any(row["exe"] in (cfg.agent_process, *AGENTS) for row in chain):
        return None
    # Each app is checked against the whole chain in configured order.
    for app in cfg.interactive_apps:
        for row in chain:
            if any(marker in row["command"] for marker in app.match):
                return Attribution(app.name, app.label, row["pid"])
    if any(marker in row["command"] for marker in cfg.terminal_markers for row in chain):
        return Attribution("terminal", "Your build from the terminal", None)
    return None


def interactive_builds(
    rows: list[dict], heavy: list[HeavyProcess], cfg: ProcessConfig
) -> list[InteractiveBuild]:
    """Returns the busy builds in `heavy` and the apps' `services` that are provably a person's.

    `services` match no build pattern, so they are added as candidates. Trees are
    grouped by IDE pid, so one build spread over sibling trees shows as one row.
    """
    by_pid = {row["pid"]: row for row in rows}
    children: dict[int, list[int]] = {}
    for row in rows:
        children.setdefault(row["ppid"], []).append(row["pid"])

    def rollup(pid: int) -> tuple[float, float, int]:
        cpu = rss = 0.0
        count = 0
        for member in subtree_pids(rows, pid):
            row = by_pid.get(member)
            if row is None:
                continue
            cpu += row["cpu"]
            rss += row["rss"]
            count += 1
        return round(cpu, 1), round(rss / 1024.0, 1), count

    candidates: list[tuple[int, float, float, int, str]] = [
        (h.pid, h.cpu, h.rss_mb, h.processes, h.command) for h in heavy
    ]
    known = {h.pid for h in heavy}
    # A service is only a candidate: its ancestry still decides.
    services = {name for app in cfg.interactive_apps for name in app.services}
    for row in rows:
        if row["exe"] in services and row["pid"] not in known:
            cpu, rss, count = rollup(row["pid"])
            candidates.append((row["pid"], cpu, rss, count, row["command"]))

    # Keyed by IDE pid, or the root pid for a terminal build. The kind keeps the two apart.
    groups: dict[tuple[str, int], list[Claim]] = {}
    for pid, cpu, rss_mb, processes, command in candidates:
        if cpu < cfg.active_cpu_percent:
            continue
        attributed = attribute(by_pid, pid, cfg)
        if attributed is None:
            continue
        key = (attributed.kind, attributed.ide_pid if attributed.ide_pid is not None else pid)
        claim = Claim(attributed, pid, cpu, rss_mb, processes, command)
        groups.setdefault(key, []).append(claim)

    found: list[InteractiveBuild] = []
    for group in groups.values():
        head = max(group, key=lambda claim: (claim.cpu, -claim.pid))
        found.append(
            InteractiveBuild(
                kind=head.attribution.kind,
                label=head.attribution.label,
                pid=head.pid,
                cpu=round(sum(claim.cpu for claim in group), 1),
                rss_mb=round(sum(claim.rss_mb for claim in group), 1),
                processes=sum(claim.processes for claim in group),
                command=head.command[:COMMAND_CHARS],
                pids=tuple(claim.pid for claim in group),
            )
        )
    found.sort(key=lambda b: (-b.cpu, b.pid))
    return found


_UNIT_METADATA = re.compile(r"metadata=(\S+)")
_UNIT_OUT_DIR = re.compile(r"--out-dir[ =](\S+)")


def compile_unit(command: str) -> tuple[str, str] | None:
    """Returns the compile unit a rustc command line builds, as (metadata, out-dir), or None.

    The pair is unique on the machine, since cargo locks a target dir.
    """
    metadata = _UNIT_METADATA.search(command)
    out_dir = _UNIT_OUT_DIR.search(command)
    if metadata is None or out_dir is None:
        return None
    return metadata.group(1), out_dir.group(1)


def client_unit(row: dict) -> tuple[str, str] | None:
    """Returns the compile unit an sccache client waits for, or None.

    Its compile runs as a rustc child of the shared server, outside the client's tree,
    and only the unit links the two.
    """
    return compile_unit(row["command"]) if row["exe"] == "sccache" else None


def lane_activity(rows: list[dict], holder_pid: int | None) -> LaneActivity:
    """Sums what the lane holder's process tree is doing, plus its sccache server compiles.

    `found` False means the holder is not in the process table, which is not an idle tree.
    """
    if holder_pid is None:
        return LaneActivity(found=False)
    by_pid = {row["pid"]: row for row in rows}
    if holder_pid not in by_pid:
        return LaneActivity(found=False)

    children: dict[int, list[int]] = {}
    for row in rows:
        children.setdefault(row["ppid"], []).append(row["pid"])

    cpu_percent = 0.0
    cpu_seconds = 0.0
    seen_cpu_seconds = False
    count = 0
    deepest: tuple[int, dict] | None = None
    queue: list[tuple[int, int]] = [(holder_pid, 0)]
    visited: set[int] = set()
    while queue:
        pid, depth = queue.pop(0)
        if pid in visited:
            continue
        visited.add(pid)
        row = by_pid.get(pid)
        if row is None:
            continue
        count += 1
        cpu_percent += row["cpu"]
        if row.get("cpu_seconds") is not None:
            cpu_seconds += row["cpu_seconds"]
            seen_cpu_seconds = True
        # The deepest idle process, highest pid first, is where a wedged chain stalls.
        if row["cpu"] <= IDLE_PERCENT and (
            deepest is None or (depth, pid) > (deepest[0], deepest[1]["pid"])
        ):
            deepest = (depth, row)
        queue.extend((child, depth + 1) for child in children.get(pid, []))

    # The compiles handed to the sccache server, whose descendants are counted too.
    wanted = {
        unit
        for pid in visited
        if (row := by_pid.get(pid)) is not None and (unit := client_unit(row)) is not None
    }
    delegated = [
        row["pid"]
        for row in rows
        if wanted and row["pid"] not in visited and compile_unit(row["command"]) in wanted
    ]
    while delegated:
        pid = delegated.pop()
        if pid in visited:
            continue
        visited.add(pid)
        row = by_pid[pid]
        count += 1
        cpu_percent += row["cpu"]
        if row.get("cpu_seconds") is not None:
            cpu_seconds += row["cpu_seconds"]
            seen_cpu_seconds = True
        delegated.extend(children.get(pid, []))

    served = bool(wanted) and any(
        compile_unit(row["command"]) is not None
        and (parent := by_pid.get(row["ppid"])) is not None
        and parent["exe"] == "sccache"
        and " " not in parent["command"].strip()
        for row in rows
    )

    idle = deepest[1] if deepest else None
    return LaneActivity(
        found=True,
        served=served,
        processes=count,
        cpu_percent=round(cpu_percent, 1),
        cpu_seconds=round(cpu_seconds, 2) if seen_cpu_seconds else None,
        idle_pid=idle["pid"] if idle else None,
        idle_name=idle["exe"] if idle else None,
        idle_command=idle["command"][:COMMAND_CHARS] if idle else None,
        idle_depth=deepest[0] if deepest else 0,
    )
