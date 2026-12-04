"""What was last installed on each physical device, and how the current run is going.

Reads the status file and log the runner writes per lane, never the device, so the
answer survives an unplugged device. Logs are tailed incrementally to keep polls cheap.
"""

from __future__ import annotations

from dataclasses import dataclass, field
from pathlib import Path

from . import as_float, as_int, pid_alive, read_lines

# The lines of the `run-<lane>` status file. Both sides read them by position, so
# a field inserted in the middle shifts every later one.
FIELDS = ("pid", "epoch", "pr", "sha", "branch", "device", "worktree", "config", "phase", "step")

# Phases that end a run. `closed` means the app's log stream ended. `running` is
# live, not finished: the runner stays attached to the app's log until it closes.
TERMINAL = ("failed", "closed", "stopped")

# The tail the page shows, bounded so a runaway log cannot grow the snapshot.
MAX_LINES = 400
# The most of a log read in one poll. Older unread bytes are skipped, never
# loaded, so a multi-gigabyte log stays cheap.
MAX_READ_BYTES = 4 << 20
SCAN_CHUNK_BYTES = 1 << 20
# The runner's line where build output ends and the app's own output starts.
# It is tracked while tailing, because it soon scrolls out of the bounded tail.
APP_LOG_MARKER = "app-run: streaming"
# A debug build's vitals line, for example:
#
#   vitals cpu=75.5 mem=66.3 avail=1840 threads=27 thermal=nominal
#
# Samples are collected while tailing, because the bounded tail soon loses them.
VITALS_PREFIX = "vitals "
# About ten minutes at a two-second sample interval. The oldest samples drop first.
MAX_VITALS = 300
# Fields kept, and the type each is read as. Other fields are ignored.
VITALS_FIELDS = {
    "cpu": float,
    "mem": float,
    "avail": float,
    "threads": int,
    "thermal": str,
}


def parse_vitals(line: str) -> dict | None:
    """Returns the vitals sample in `line`, or None when it holds none.

    A field the app omits stays absent rather than zero, so a chart shows a gap, not a drop.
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
    """Whether the next `length` bytes of `fh` hold APP_LOG_MARKER at a line start.

    Reads in bounded chunks. It reads one marker past `length`, so a marker cut
    at the end of the stretch is still found.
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
    # Index in `log` where the app's output starts. None means the runner has not
    # reached the app yet, which differs from an app that has said nothing.
    app_from: int | None = None
    log_path: str | None = None
    # Oldest first. Empty when the run never reached the app, or for a Release build.
    vitals: list[dict] = field(default_factory=list)
    history: list[dict] = field(default_factory=list)
    notes: list[str] = field(default_factory=list)


class AppRunProvider:
    """Reads one run-status directory: one current run + history per lane."""

    kind = "appruns"

    def __init__(self, cfg) -> None:
        self.cfg = cfg
        self.name = getattr(cfg, "name", "app runs")
        self.dir = Path(cfg.dir).expanduser()
        self.platforms = cfg.lane_ids
        # Per log path: the (inode, size) already read.
        self._offsets: dict[str, tuple[int, int]] = {}
        self._lines: dict[str, list[str]] = {}
        self._app_seen: dict[str, bool] = {}
        self._vitals: dict[str, list[dict]] = {}

    def _tail(self, path: Path) -> tuple[list[str], int | None]:
        """Reads what was appended to `path`, returning the bounded tail and `_app_from`.

        Starts over on truncation or a new inode.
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
        # A new run truncates the log in place, so a smaller file is a restart.
        if st.st_ino != prev_inode or st.st_size < prev_size:
            buffered, prev_size = [], 0
            self._app_seen.pop(key, None)
            self._vitals.pop(key, None)

        if st.st_size > prev_size:
            # Past MAX_READ_BYTES only the end becomes lines. The skipped part is
            # still scanned for the marker.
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
                # The read starts mid-line, so drop the partial first line.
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
        """Returns the index in `buffered` where the app's output starts, or None before it."""
        if not self._app_seen.get(key):
            return None
        for i, line in enumerate(buffered):
            if line.startswith(APP_LOG_MARKER):
                return i + 1
        # The marker was trimmed from the tail, so the whole tail is the app's.
        return 0

    def _history(self, platform: str) -> list[dict]:
        path = self.dir / f"history-{platform}"
        try:
            raw = path.read_text("utf-8", errors="replace")
        except OSError:
            return []
        out: list[dict] = []
        # Newest last on disk, newest first here, one row per PR or sha with its newest run.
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
            # No status file is the normal idle state. History still says what was last run.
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
        run.log_path = str(log_file)

        alive = pid_alive(run.owner)
        run.live = bool(alive) and run.phase not in TERMINAL
        if alive is False and run.phase not in TERMINAL and run.phase != "running":
            # The runner died mid-build. A dead runner in `running` is not abandoned:
            # the app is installed and only the log stream is gone.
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
