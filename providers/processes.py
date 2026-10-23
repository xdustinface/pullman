"""Build work running outside the build lanes.

The lane pool only bounds what asks it for permission. Everything else compiles
freely: a bare `cargo clippy` from an agent loop, a release benchmark, a
`tippecanoe` run, an orphaned `rustc` whose parent died. On a machine showing
three calm lanes that is invisible, and it is what actually drives the load
average into the hundreds and fills swap.

So this reads the whole process table, matches the build tooling, and asks two
questions of each. Does its ancestry reach a process that currently holds a lane?
If it does, the cap already knows about it. And what is it actually doing: a
build that is running, a daemon parked between builds, or a leftover nobody
reaped? Answering only the first question reports five problems where there is
one, and a reader who learns that stops reading the number.

Three decisions keep the number meaningful.

A build is reported once, at its **root**: the topmost matched process with no
matched ancestor. One `cargo test` is hundreds of `rustc`, and what an operator
needs is how many independent builds are running, not how many processes they
forked. The root carries its whole subtree's CPU and memory.

Resident memory is summed across the subtree, which double counts pages shared
between a parent and its children. It is an approximation, labelled as one, and
still the right order of magnitude for "is this what ate the machine".

Weight is only ever claimed from measurement. What a pattern matched says what a
process is, never what it costs, so an idle corpse is never called a heavy build:
the headline counts what is measurably running and says what it is using, and the
parked and the left-over get their own lines and their own words.
"""

from __future__ import annotations

import os
import re
from collections.abc import Callable
from typing import NamedTuple

from config import ProcessConfig
from model import HeavyProcess, InteractiveBuild, LaneActivity

from . import run

# `-ww` because macOS `ps` truncates a command to the terminal width otherwise,
# and a truncated `rustc` line loses both the pattern and the worktree path.
# `etime` is wall-clock age, which is what separates a build that started a
# minute ago from a corpse that has been sitting there since this morning.
PS_ARGV = ("ps", "-Aww", "-o", "pid,ppid,pcpu,etime,time,rss,command")
# Darwin's memory-pressure level. Absent on other systems, in which case nothing
# is claimed about pressure at all rather than assuming it is fine.
PRESSURE_ARGV = ("sysctl", "-n", "kern.memorystatus_vm_pressure_level")
PRESSURE_NAMES = {1: "normal", 2: "warning", 4: "critical"}

COMMAND_CHARS = 160
# How many space-separated tokens an executable path is allowed to span while
# recovering one that contains spaces. Four covers "Android Studio.app" and
# anything like it without walking a long argument list.
MAX_PATH_TOKENS = 4
WORKTREE_RE = re.compile(r"worktrees/([^/\s]+)")

# A process using less than this is not doing anything. `%CPU` on macOS is a
# decaying average, so a whole process tree under it has been quiet for a while,
# not merely between two bursts.
IDLE_PERCENT = 0.5

# What a matched process is actually doing, which is a different question from
# what it is. Reporting five things outside the cap when two are daemons that
# live there by design and two are corpses nobody reaped reads as five problems,
# and the reader learns to discount the number.
ACTIVE = "active"
DAEMON = "daemon"
REMNANT = "remnant"
# A build daemon doing the work of a build that *is* admitted. The client and
# its daemon are separate process trees, so no ancestry joins them; what stands
# in for the join is the presence of a slotted gradle client on the machine.
SERVING = "serving"


class ProcessProvider:
    """Reads the process table. The `ps` call is injectable so tests can feed it one."""

    kind = "processes"
    name = "processes"

    def __init__(
        self,
        cfg: ProcessConfig,
        reader: Callable[[], str] | None = None,
        pressure_reader: Callable[[], str] | None = None,
    ) -> None:
        self.cfg = cfg
        self._read_ps = reader or (lambda: run(list(PS_ARGV), timeout=30))
        self._read_pressure = pressure_reader or _read_pressure

    def read(self) -> dict:
        cores = os.cpu_count() or 1
        load = list(os.getloadavg())
        return {
            "rows": parse_ps(self._read_ps()),
            "load": load,
            "cores": cores,
            "load_per_core": round(load[0] / cores, 2),
            "pressure": self._read_pressure(),
            "patterns": list(self.cfg.patterns),
        }


def _read_pressure() -> str | None:
    """The memory-pressure level as a word, or None where it cannot be read."""
    try:
        return pressure_name(run(list(PRESSURE_ARGV), timeout=10))
    except RuntimeError:
        return None


def pressure_name(raw: str | None) -> str | None:
    if raw is None:
        return None
    try:
        return PRESSURE_NAMES.get(int(raw.strip()))
    except ValueError:
        return None


def pressure_rank(name: str | None) -> int:
    """The numeric level a name maps back to, or 0 when nothing is known."""
    for level, label in PRESSURE_NAMES.items():
        if label == name:
            return level
    return 0


def cores_used(cpu_percent: float | None) -> float | None:
    """CPU percent expressed as cores, so it compares with a load average."""
    return None if cpu_percent is None else cpu_percent / 100.0


def _cores_phrase(cpu_percent: float, cores: int | None) -> str | None:
    """ "about 4 of the 12 cores", the uncapped set's share in the machine's own unit."""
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
) -> tuple[str, str | None]:
    """How loudly to report unslotted work, and why.

    Three states, because there are three different things to say. `quiet` is
    nothing running outside the cap. `informational` is work outside the cap on
    a machine that is coping, which is worth seeing and not worth shouting
    about. `alarm` is work outside the cap while the machine is actually in
    trouble, or an unslotted footprint big enough to put it there.

    Count alone never reaches `alarm`. Seventeen small incremental compiles on
    an idle machine and nine cross-compiles in a swap storm are not the same
    event, and colouring them alike is how a reader learns to ignore the colour.

    The wording separates the machine's condition from what the uncapped builds
    account for, and names that subject every time. "Machine overloaded: load 61
    on 12 cores. Uncapped builds are using about 4 of the 12 cores." says both
    that the machine is in trouble and that most of the trouble is somewhere
    else, which a single blended sentence hides.
    """
    if count <= 0:
        return "quiet", None

    overloaded = load_per_core is not None and load_per_core >= cfg.alarm_load_per_core
    starved = pressure is not None and pressure_rank(pressure) >= cfg.alarm_pressure_level
    heavy_cpu = cpu_percent >= cfg.alarm_cpu_percent
    heavy_rss = rss_mb / 1024.0 >= cfg.alarm_rss_gb
    triggered = overloaded or starved or heavy_cpu or heavy_rss

    # The count is a floor on the alarm, never a cause of it: one uncapped build
    # is normal even on a struggling machine, and is usually the operator's own.
    if triggered and count >= cfg.alert_unslotted:
        return "alarm", _alarm_sentence(
            overloaded=overloaded,
            starved=starved,
            heavy_cpu=heavy_cpu,
            heavy_rss=heavy_rss,
            cpu_percent=cpu_percent,
            rss_mb=rss_mb,
            load=load,
            cores=cores,
            pressure=pressure,
        )
    if triggered:
        # Distress is real but too little is outside the cap to account for it,
        # so say that rather than call a struggling machine healthy.
        builds = "build" if count == 1 else "builds"
        return (
            "informational",
            f"Machine is under strain, but only {count} uncapped {builds} to account for it.",
        )

    if load is None:
        # Nothing was measured, so nothing is claimed. "Machine healthy" with no
        # reading behind it is the kind of unearned reassurance this board exists
        # to avoid.
        return "informational", "Machine health could not be read."
    calm = f"Machine healthy: load {load:.0f}"
    calm += f" on {cores} cores" if cores else ""
    calm += f", memory {pressure}" if pressure else ""
    return "informational", calm + "."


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
    """The machine's condition, then what the uncapped builds account for."""
    share = _cores_phrase(cpu_percent, cores)
    held = f"{rss_mb / 1024.0:.1f} GB"

    condition = []
    if overloaded:
        seen = f"load {load:.0f}" if load is not None else "load is high"
        condition.append(f"{seen} on {cores} cores" if cores else seen)
    if starved:
        # Reads after either head without repeating the word in "low on memory".
        condition.append(
            f"memory pressure is {pressure}" if overloaded else f"pressure is {pressure}"
        )
    if condition:
        head = "Machine overloaded" if overloaded else "Machine low on memory"
        sentences = [f"{head}: {' and '.join(condition)}."]
        # Always attribute, even when the machine-level signal is what fired.
        # Naming the uncapped share is what tells the reader whether these
        # builds are the cause or a bystander.
        attributed = []
        if share:
            attributed.append(f"using {share}")
        if heavy_rss or not share:
            attributed.append(f"holding {held}")
        if attributed:
            sentences.append(f"Uncapped builds are {' and '.join(attributed)}.")
        return " ".join(sentences)

    # Nothing is wrong with the machine as a whole, so the uncapped set's own
    # footprint is the whole story.
    own = []
    if heavy_cpu and share:
        own.append(f"using {share}")
    if heavy_rss:
        own.append(f"holding {held}")
    if not own:
        own.append(f"holding {held}")
    return f"Uncapped builds are {' and '.join(own)}."


def parse_duration(value: str) -> float | None:
    """Seconds from a `ps` duration, either accumulated CPU time or wall-clock age.

    Both fields share the format `[[DD-]HH:]MM:SS[.ss]`, and the leading unit is
    not bounded: `ps` reports a long-lived daemon's CPU time as `1076:01.65`,
    which is 1076 minutes.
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
    """Parse `pid ppid pcpu etime time rss command` rows, skipping the header and any junk."""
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
        rows.append(row)
    return rows


def exe_name(command: str) -> str:
    """The executable's basename.

    `ps` joins argv with spaces and argv[0] may itself contain one, so the first
    space is not reliably the end of the path: Android Studio's bundled JVM is
    `/Applications/Android Studio.app/.../bin/java`, and reading only up to the
    first space named it `Android` and matched no pattern at all. That is why a
    Studio build appeared nowhere on this board, in any panel.

    There is no unambiguous parse of a space-joined argv, so where the naive
    first token looks like a path and does not exist, successive tokens are
    folded in until one does. The probe is bounded and only runs for that case,
    which is rare: almost every executable path has no space in it.

    `ps` reports a process whose arguments it cannot read as `(name)`, so the
    parentheses are stripped rather than becoming part of the name.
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
    """The first pattern this command matches, or None.

    A pattern's **first** term names the executable: it must equal the
    executable's basename, unless it contains a `/`, in which case it is matched
    as a path substring. Every remaining term must appear somewhere in the
    command line.

    The first term is deliberately not a substring match. A shell running
    `zsh -c "... cargo test ..."` mentions cargo in its arguments, and matching
    on that reported the wrapper as the build and hid the real `cargo` beneath
    it, which is exactly the kind of confident wrong answer this board must not
    give.
    """
    for pattern in patterns:
        terms = pattern.split()
        if not terms:
            continue
        head = terms[0]
        head_found = head in command if "/" in head else head == name
        if head_found and all(term in command for term in terms[1:]):
            return pattern
    return None


def worktree_of(command: str) -> str | None:
    found = WORKTREE_RE.search(command)
    return found.group(1) if found else None


def is_daemon(command: str, patterns: tuple[str, ...]) -> bool:
    """Whether this command is one of the build daemons that live between builds.

    Matched as a substring on the whole command line, because what marks a
    daemon is a distinctive argument (`--start-server`) or main class
    (`GradleDaemon`) rather than the executable, which is a bare `java`.
    """
    return any(pattern in command for pattern in patterns)


def serves_slotted_gradle(
    rows: list[dict], slot_owners: dict[int, int], cfg: ProcessConfig
) -> bool:
    """Whether any lane is currently held by a gradle-class invocation.

    Gradle does not compile in its client's process tree: the client hands the
    work to a long-lived daemon that is detached from it, so a daemon burning
    two cores for an admitted build looks exactly like uncapped work and was
    reported as such beside a footer counting the very build it was serving.

    No ancestry can join the two, so this is the presumption that stands in for
    one: while a gradle client holds a lane, a busy build daemon is presumed to
    be working for it. It is a presumption and not a proof, and one daemon
    serving both an admitted build and an unadmitted one cannot be split at all
    — the whole daemon reads as serving. With no gradle client holding a lane
    there is nothing to presume and a busy daemon is counted as what it plainly
    is: work outside the cap.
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
) -> str:
    """What this process is doing: building, parked, or left over.

    Order matters. Measured CPU decides first, so a daemon that is genuinely
    compiling reads as building rather than as parked. A daemon that is not
    working is named as a daemon, because that is what it is doing between
    builds and reaping it would only make the next build slower. What is left
    is judged by whether anyone is still waiting on it: a process reparented to
    launchd has lost the caller that wanted its output, and one that has been
    idle for a long time has stopped producing any.

    Anything too new to have burned CPU yet, anything still burning some, and
    any quiet process that still has a living parent and has not been idle long
    enough, all get the benefit of the doubt: calling a developer's live build a
    leftover is the worse of the two mistakes.
    """
    # The daemon question comes before the CPU one, because a busy daemon has
    # two different answers depending on whether anything admitted is waiting
    # on it, and only one of them is "work outside the cap".
    if is_daemon(command, cfg.daemon_patterns):
        if cpu_percent < cfg.active_cpu_percent:
            return DAEMON
        return SERVING if gradle_slotted else ACTIVE
    if cpu_percent >= cfg.active_cpu_percent:
        return ACTIVE
    if age_seconds is not None and age_seconds < cfg.young_seconds:
        return ACTIVE
    # Only a tree that is doing nothing at all can be a leftover. Below the
    # active floor but above idle is a build working lightly, and `%CPU` is a
    # decaying average, so a few percent means it was busy recently.
    if cpu_percent > cfg.wedge_cpu_percent:
        return ACTIVE
    if ppid <= 1 or (age_seconds is not None and age_seconds >= cfg.remnant_idle_seconds):
        return REMNANT
    return ACTIVE


def classify(
    rows: list[dict],
    cfg: ProcessConfig,
    slot_owners: dict[int, int],
    *,
    gradle_slotted: bool = False,
) -> list[HeavyProcess]:
    """Roll matched processes up to their roots and mark each slotted or not.

    `slot_owners` maps a lane holder's pid to its lane number. A root inherits
    the lane of the nearest ancestor holding one, so everything a slotted build
    forks is counted as slotted however deep it goes.
    """
    by_pid = {row["pid"]: row for row in rows}
    matched: dict[int, str] = {}
    for row in rows:
        found = matches(row["command"], exe_name(row["command"]), cfg.patterns)
        if found is not None:
            matched[row["pid"]] = found

    def ancestors(pid: int):
        """Walk to the root, stopping on a cycle or a pid that is not in the table."""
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

    heavy: list[HeavyProcess] = []
    for pid in roots:
        row = by_pid[pid]
        tree = subtree(pid)
        lane = slot_owners.get(pid)
        if lane is None:
            lane = next(
                (slot_owners[a["pid"]] for a in ancestors(pid) if a["pid"] in slot_owners), None
            )
        worktree = next((w for w in (worktree_of(r["command"]) for r in tree) if w), None)
        cpu = round(sum(r["cpu"] for r in tree), 1)
        # The age of the oldest process in the tree: a build's root can be
        # younger than the daemon it re-exec'd, and what is being asked is how
        # long this work has been sitting here.
        ages = [r["age_seconds"] for r in tree if r.get("age_seconds") is not None]
        age = max(ages) if ages else None
        heavy.append(
            HeavyProcess(
                pid=pid,
                ppid=row["ppid"],
                name=exe_name(row["command"]),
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
                ),
            )
        )
    # Active work first, so the panel's row budget can never be spent on parked
    # daemons and corpses while a real build outside the cap goes unlisted.
    order = {ACTIVE: 0, SERVING: 1, DAEMON: 2, REMNANT: 3}
    heavy.sort(key=lambda h: (order.get(h.activity, 3), -h.cpu, -h.rss_mb, h.pid))
    return heavy


# The build services Xcode and `xcodebuild` share. Which of the two asked for
# one is not written on the service, so the name alone proves nothing.
XCODE_BUILD_SERVICES = ("XCBBuildService", "SWBBuildService")


def _ancestor_reaching(rows_by_pid: dict[int, dict], pid: int, marker: str) -> bool:
    """Whether this process's parent chain reaches a command containing `marker`."""
    seen = {pid}
    current = rows_by_pid.get(pid)
    while current is not None:
        parent = current["ppid"]
        if parent in seen or parent <= 0:
            return False
        seen.add(parent)
        current = rows_by_pid.get(parent)
        if current is None:
            return False
        if marker in current["command"]:
            return True
    return False


def subtree_pids(rows: list[dict], root: int) -> set[int]:
    """Every pid under `root`, inclusive. Used to keep one build from being counted twice."""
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

    `ide_pid` is the identity a build has beyond its own process tree: one IDE
    build owns several sibling trees, so it is what says two of them are the
    same build. A terminal build has none, because a terminal build is one tree.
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
    """Whose build this is, from its ancestry, or None when it cannot be told.

    The order is the whole of it, and it is not interchangeable. An agent's
    shell hangs off `claude`, which itself hangs off the user's login shell, so
    a terminal ancestor is true of every agent build as well and means nothing
    until `claude` has been ruled out. Measured on this machine, an agent's
    chain reads `zsh -> claude -> -zsh -> login -fpl kevin -> iTerm2`.

    `claude` is matched as an executable **name**, never as a substring of the
    command: every worktree on this machine lives under `.claude/worktrees/`,
    so a substring test would call the user's own build an agent's.

    An app ancestor is what attributes to an IDE, not the JVM a process runs
    on. A live false positive proved the difference: two Gradle processes on
    Android Studio's bundled JBR were claimed as Studio builds while Studio was
    not running at all, because an agent's `just` had used that JBR as its
    JAVA_HOME. The path a binary lives at says nothing about who asked for it.

    What has no traceable client is left alone: a detached daemon reparented to
    launchd, and by construction a build the user runs **inside** a claude
    session's own shell, which is indistinguishable from the agent's work.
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

    if any(exe_name(row["command"]) == cfg.agent_process for row in chain):
        return None
    # A marker is decided against the whole chain before the next is tried, so
    # the order of the two is the order they are checked in, exactly as before.
    for marker, kind, label in (
        # Studio runs Gradle on its own, for a sync nobody clicked, so what is
        # known is that it is working, not that someone asked it to build.
        (cfg.studio_app_marker, "studio", "Android Studio is running Gradle work"),
        (cfg.xcode_app_marker, "xcode", "Xcode build"),
    ):
        for row in chain:
            if marker in row["command"]:
                return Attribution(kind, label, row["pid"])
    if any(marker in row["command"] for marker in cfg.terminal_markers for row in chain):
        return Attribution("terminal", "Your build from the terminal", None)
    return None


def interactive_builds(
    rows: list[dict], heavy: list[HeavyProcess], cfg: ProcessConfig
) -> list[InteractiveBuild]:
    """The builds among `heavy` that are provably a person's, plus Xcode's own.

    Candidates are the same rolled-up roots the outside-the-lanes panel counts,
    so anything shown in a reserved lane is exactly something that would
    otherwise have been reported there, and the two can never disagree about
    what a build is. Xcode's build service is added on top because it carries
    no build-tool name of its own and so matches no pattern.

    Trees are folded by the IDE instance they hang off, because one build
    legitimately owns several of them: a live Xcode build had its FFI pre-action
    shell and its `SWBBuildService` as separate children of the same Xcode
    process, and claiming each root on its own drew the one build as two lane
    rows. Two IDE windows are two pids and stay two rows, which is the
    distinction the pid carries and a name or a marker cannot.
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
    for row in rows:
        if exe_name(row["command"]) in XCODE_BUILD_SERVICES and row["pid"] not in known:
            cpu, rss, count = rollup(row["pid"])
            candidates.append((row["pid"], cpu, rss, count, row["command"]))

    # Keyed by the IDE instance the tree belongs to, falling back to the tree
    # itself for a terminal build, which belongs to no instance. The kind is in
    # the key so a terminal root can never collide with an IDE's pid.
    groups: dict[tuple[str, int], list[Claim]] = {}
    for pid, cpu, rss_mb, processes, command in candidates:
        # Idle is the resting state of a daemon and of a build service alike.
        # Only work in progress is worth a lane row.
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
        # The busiest tree names the row, so the pid and command shown are the
        # ones a reader would go looking at first.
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
    """The compile unit a rustc command line builds, as (metadata, out-dir).

    The metadata hash names the unit within a target dir and the out-dir names
    the target dir, so the pair is unique on the machine: cargo locks a target
    dir, so no two builds compile into one at once. The same key
    `build-slot.sh`'s wedge watchdog matches on.
    """
    metadata = _UNIT_METADATA.search(command)
    out_dir = _UNIT_OUT_DIR.search(command)
    if metadata is None or out_dir is None:
        return None
    return metadata.group(1), out_dir.group(1)


def lane_activity(rows: list[dict], holder_pid: int | None) -> LaneActivity:
    """Sum what the lane holder's whole process tree is doing, plus the
    compiles the shared sccache server runs on its behalf.

    `found` false means the holder is not in the process table at all, so
    nothing can be said about it. That is not the same as an idle tree, and the
    caller must not treat it as one.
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
        # Deepest first, then the most recently spawned at that depth, which is
        # the end of the chain a wedge stalls on.
        if row["cpu"] <= IDLE_PERCENT and (
            deepest is None or (depth, pid) > (deepest[0], deepest[1]["pid"])
        ):
            deepest = (depth, row)
        queue.extend((child, depth + 1) for child in children.get(pid, []))

    # The compile an sccache client in the tree waits on runs as a rustc child of
    # the machine-wide server, outside every build tree, so the client sits at
    # no CPU for the whole compile and the tree alone reads as idle while it
    # works. Its unit finds that child among the server's, and the child's own
    # descendants (the linker) ride along. A server that is dead or jammed has
    # no such child, so a build blocked on it still reads as idle.
    wanted = {
        unit
        for pid in visited
        if (row := by_pid.get(pid)) is not None
        and exe_name(row["command"]) == "sccache"
        and (unit := compile_unit(row["command"])) is not None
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
        and exe_name(parent["command"]) == "sccache"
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
        idle_name=exe_name(idle["command"]) if idle else None,
        idle_command=idle["command"][:COMMAND_CHARS] if idle else None,
        idle_depth=deepest[0] if deepest else 0,
    )
