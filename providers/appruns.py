"""What is installed on each physical device, and how the current run is going.

Nothing here talks to a device. `/ios-run` and `/android-run` record what they
resolved and installed (scripts/lib/app-run-status.sh) and this reads it back,
so the answer survives the phone being unplugged and the app being killed: it
reports what was last *installed*, which is the question actually being asked.

Progress comes from the run's own log. The build tools already print a line per
step; the only thing that was ever missing was somewhere discoverable to put it,
so the log is tailed incrementally rather than re-read, keeping a poll cheap
however long a run gets.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path

from . import as_float, as_int, pid_alive, read_lines

# Line order written by patchly_app_run_begin. Keep in lockstep with that
# function: both sides address these by position, so a field inserted in the
# middle silently reinterprets every later one.
FIELDS = ("pid", "epoch", "pr", "sha", "branch", "device", "worktree", "config", "phase", "step")

# A phase the run script sets explicitly when the run is over. Anything else is
# shown verbatim rather than being coerced into one of these, so a new phase
# name reaches the page instead of being swallowed. `closed` is how the device
# reports the app being quit: the run streams the app's own log, so the stream
# ending is the only signal that happened. `running` is deliberately NOT here:
# the runner stays attached, streaming the app's log, until the app closes —
# a run in that state is live (it can be stopped, its log is still moving),
# not finished.
TERMINAL = ("failed", "closed", "stopped")

# Only the tail of a log is worth holding: the page shows a scrollback, not the
# whole build. Bounded so a runaway log cannot grow the snapshot without limit.
MAX_LINES = 400
# The most of a log that is read in one poll. Everything kept comes from the end
# of what is unread, so the rest is skipped rather than read: a board starting
# against a log a day-long run had grown to 3 GB read the whole of it into one
# string and split it into lines, which peaked at 60 GB and had to be killed.
MAX_READ_BYTES = 4 << 20
# How much of a skipped stretch is held at once while it is scanned for the
# marker below.
SCAN_CHUNK_BYTES = 1 << 20
# The line the runner prints once it stops building and starts relaying the
# app's own output. Everything after it belongs to the app rather than the
# build, and the page used to find it by searching the tail it was given — which
# works only until the app has written MAX_LINES and pushed it out. Past that
# the search failed, the whole tail was classed as build, and the App view sat
# empty saying the app had written nothing while its output scrolled by next
# door. So the boundary is resolved here, where the log is read incrementally
# and the line is seen as it arrives, and survives being dropped from the tail.
APP_LOG_MARKER = "app-run: streaming"
# What the app's own vitals sampler prints, twice a second-ish, in a Debug build:
#
#   vitals cpu=75.5 mem=66.3 avail=1840 threads=27 thermal=nominal
#
# Read here rather than on the page because the page only ever holds the bounded
# tail above, and a chart built from that would lose its history the moment the
# app logged anything else — which on a busy launch is seconds. Accumulated as
# the log is tailed, where each line is seen exactly once.
VITALS_PREFIX = "vitals "
# How many samples to keep. At the app's two-second interval this is about ten
# minutes, which is the span a memory climb or a leak is actually read over. A
# run that outlives it loses the oldest end rather than growing the snapshot.
MAX_VITALS = 300
# The fields worth charting, and the type each is read as. Anything else the app
# starts emitting is ignored rather than guessed at, so adding a field there is
# additive here rather than a break.
VITALS_FIELDS = {
    "cpu": float,
    "mem": float,
    "avail": float,
    "threads": int,
    "thermal": str,
}


def parse_vitals(line: str) -> dict | None:
    """One sample from one log line, or None when the line is not one.

    Tolerant on purpose: the app omits a field the kernel would not answer for
    (a simulator reports no memory headroom), so a missing key is absent from
    the sample rather than zero — the difference between "not measured" and
    "measured as nothing", which a chart would otherwise draw as a cliff.
    """
    at = line.find(VITALS_PREFIX)
    if at < 0:
        return None
    sample: dict = {}
    for token in line[at + len(VITALS_PREFIX) :].split():
        key, _, raw = token.partition("=")
        cast = VITALS_FIELDS.get(key)
        if cast is None or not raw:
            continue
        try:
            sample[key] = cast(raw)
        except ValueError:
            continue
    return sample or None


def _marker_within(fh, length: int, at_line_start: bool) -> bool:
    """Whether the next `length` bytes of `fh` hold the marker at a line start.

    Read a bounded piece at a time, so a stretch of gigabytes costs the scan
    and nothing else. Looks one marker past `length`, so a marker the stretch
    cuts through is not lost to the fragment the caller drops.
    """
    marker = APP_LOG_MARKER.encode("utf-8")
    at_newline = b"\n" + marker
    carry = b""
    left = length + len(at_newline)
    while left > 0:
        piece = fh.read(min(SCAN_CHUNK_BYTES, left))
        if not piece:
            return False
        left -= len(piece)
        window = carry + piece
        if at_newline in window or (at_line_start and not carry and window.startswith(marker)):
            return True
        carry = window[-len(marker) :]
    return False


@dataclass
class DeviceRun:
    platform: str
    pr: str | None = None
    sha: str | None = None
    branch: str | None = None
    device: str | None = None
    worktree: str | None = None
    config: str | None = None
    phase: str = "idle"
    step: str = ""
    since: float | None = None
    owner: int | None = None
    live: bool = False
    log: list[str] = field(default_factory=list)
    # Where the app's own output starts within `log`. `None` means the runner has
    # not reached that point, which is a different thing from an app that has run
    # and said nothing, and the page says so differently.
    app_from: int | None = None
    log_path: str | None = None
    # What the app said it was costing, oldest first. Empty for a build that
    # never reached the app, and for a Release build, which emits none.
    vitals: list[dict] = field(default_factory=list)
    history: list[dict] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)


class AppRunProvider:
    """Reads one run-status directory: one current run + history per platform."""

    kind = "appruns"

    def __init__(self, cfg) -> None:
        self.cfg = cfg
        self.name = getattr(cfg, "name", "app runs")
        self.dir = Path(cfg.dir).expanduser()
        self.platforms = tuple(getattr(cfg, "platforms", ()) or ("ios", "android"))
        # Tail offsets, kept per path so a poll reads only what was appended.
        self._offsets: dict[str, tuple[int, int]] = {}
        self._lines: dict[str, list[str]] = {}
        # Whether this log has reached the point where the runner hands over to
        # the app's own output. Held per log rather than derived from the tail,
        # which is exactly what the tail can no longer answer once it has moved
        # past the line that says so.
        self._app_seen: dict[str, bool] = {}
        # Samples accumulated as the log is tailed, so the series outlives the
        # bounded tail the page is handed.
        self._vitals: dict[str, list[dict]] = {}

    def _tail(self, path: Path) -> tuple[list[str], int | None]:
        """Incremental read, and where the app's own output starts within it.

        Re-reads whole on truncation or a new inode.

        The boundary is tracked rather than searched for. Once the marker has
        been seen, every later line is the app's, so a marker that has since
        been trimmed out of the tail means the whole tail is the app's — not,
        as a search of the tail would conclude, that none of it is.
        """
        key = str(path)
        try:
            st = path.stat()
        except OSError:
            self._offsets.pop(key, None)
            self._app_seen.pop(key, None)
            self._vitals.pop(key, None)
            return self._lines.pop(key, []), None

        prev_inode, prev_size = self._offsets.get(key, (0, 0))
        buffered = self._lines.get(key, [])
        # A new run truncates the log in place, so a smaller file is a restart
        # rather than a corruption: start over instead of reporting the tail of
        # something that no longer exists.
        if st.st_ino != prev_inode or st.st_size < prev_size:
            buffered, prev_size = [], 0
            self._app_seen.pop(key, None)
            # A new run's numbers are not a continuation of the last run's, and
            # charting them as one would draw a step where a relaunch was.
            self._vitals.pop(key, None)

        if st.st_size > prev_size:
            # Past the bound, only the end of the unread stretch becomes lines.
            # The rest is skipped, scanned only for the marker: a board starting
            # against a run that handed over long ago would otherwise class the
            # whole tail as build output.
            skipped = max(0, st.st_size - prev_size - MAX_READ_BYTES)
            try:
                with path.open("rb") as fh:
                    fh.seek(prev_size)
                    if skipped and not self._app_seen.get(key):
                        at_line_start = prev_size == 0
                        if _marker_within(fh, skipped, at_line_start):
                            self._app_seen[key] = True
                    fh.seek(prev_size + skipped)
                    chunk = fh.read(st.st_size - prev_size - skipped)
            except OSError:
                return buffered, self._app_from(key, buffered)
            if skipped:
                # The read lands mid-line, and a fragment is not a line.
                chunk = chunk.partition(b"\n")[2]
            text = chunk.decode("utf-8", errors="replace")
            fresh = [ln for ln in text.split("\n") if ln.strip()]
            if not self._app_seen.get(key) and any(ln.startswith(APP_LOG_MARKER) for ln in fresh):
                self._app_seen[key] = True
            samples = self._vitals.get(key, [])
            for ln in fresh:
                sample = parse_vitals(ln)
                if sample is not None:
                    samples.append(sample)
            self._vitals[key] = samples[-MAX_VITALS:]
            buffered = buffered + fresh
            buffered = buffered[-MAX_LINES:]

        self._offsets[key] = (st.st_ino, st.st_size)
        self._lines[key] = buffered
        return buffered, self._app_from(key, buffered)

    def _app_from(self, key: str, buffered: list[str]) -> int | None:
        """The index the app's own output starts at, or None if it has not begun."""
        if not self._app_seen.get(key):
            return None
        for i, line in enumerate(buffered):
            if line.startswith(APP_LOG_MARKER):
                return i + 1
        # Seen, but since trimmed away: the whole tail is past it.
        return 0

    def _history(self, platform: str) -> list[dict]:
        path = self.dir / f"history-{platform}"
        try:
            raw = path.read_text("utf-8", errors="replace")
        except OSError:
            return []
        out: list[dict] = []
        # Newest last on disk, newest first on the page. One row per thing that
        # was run: running the same PR five times says nothing five times, and
        # crowds out what else was on the device. The newest run of each wins,
        # so its outcome and age are the current ones.
        seen: set[str] = set()
        for line in reversed([ln for ln in raw.split("\n") if ln.strip()]):
            parts = line.split("|")
            if len(parts) < 5:
                continue
            key = parts[1] or parts[2] or line
            if key in seen:
                continue
            seen.add(key)
            out.append(
                {
                    "at": as_float(parts[0]),
                    "pr": parts[1] or None,
                    "sha": parts[2] or None,
                    "branch": parts[3] or None,
                    "ok": parts[4] == "1",
                }
            )
        return out[:8]

    def _run(self, platform: str) -> DeviceRun:
        run = DeviceRun(platform=platform)
        run.history = self._history(platform)

        path = self.dir / f"run-{platform}"
        lines = read_lines(path, len(FIELDS))
        if lines is None:
            # No status file is the normal resting state, not a fault: nothing
            # has been run on this device since the machine last cleared /tmp.
            # History still stands, so the slot can say what was on it last.
            if run.history:
                last = run.history[0]
                run.pr, run.sha, run.branch = last["pr"], last["sha"], last["branch"]
                run.step = "not running"
            return run

        values = dict(zip(FIELDS, lines, strict=False))
        run.owner = as_int(values.get("pid", ""))
        run.since = as_float(values.get("epoch", ""))
        for key in ("pr", "sha", "branch", "device", "worktree", "config"):
            raw = values.get(key, "")
            setattr(run, key, raw if raw and raw != "-" else None)
        run.phase = values.get("phase") or "idle"
        run.step = values.get("step") or ""
        log_file = self.dir / f"run-{platform}.log"
        run.log, run.app_from = self._tail(log_file)
        run.vitals = list(self._vitals.get(str(log_file), ()))
        # The whole log, not the bounded tail the page holds. Handing over the
        # path is what makes the untruncated thing reachable at all.
        run.log_path = str(log_file)

        alive = pid_alive(run.owner)
        run.live = bool(alive) and run.phase not in TERMINAL
        if alive is False and run.phase not in TERMINAL and run.phase != "running":
            # The runner died mid-build. Saying so is the point: the alternative
            # is a slot that reads "building" forever and a person waiting on it.
            # A dead runner in `running` is not that: the app was put on the
            # device, only the log attachment is gone, so the run reads as done
            # rather than abandoned.
            run.notes.append("the run exited without finishing")
            run.phase = "abandoned"
        if run.owner is None:
            run.notes.append("the run recorded no owner pid")
        return run

    def read(self) -> dict:
        runs = [self._run(p) for p in self.platforms]
        return {
            "dir": str(self.dir),
            "runs": [
                {
                    "platform": r.platform,
                    "pr": r.pr,
                    "sha": r.sha,
                    "branch": r.branch,
                    "device": r.device,
                    "worktree": r.worktree,
                    "config": r.config,
                    "phase": r.phase,
                    "step": r.step,
                    "since": r.since,
                    "owner": r.owner,
                    "live": r.live,
                    "log": r.log,
                    "app_from": r.app_from,
                    "log_path": r.log_path,
                    "vitals": r.vitals,
                    "history": r.history,
                    "notes": r.notes,
                }
                for r in runs
            ],
        }
