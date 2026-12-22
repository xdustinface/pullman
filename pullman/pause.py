"""A persistent pause for one board, overlaid by the machine's Pause all switch.

Each server watches the switches even without a page. Only its worker changes the recovery
journal. HTTP requests can therefore report progress while an agent call blocks.
"""

from __future__ import annotations

import contextlib
import os
import signal
import subprocess
import threading
import time
from pathlib import Path

from . import account_moves, backends, state, todos
from .actions import categories, titles
from .actions.common import ActionError, stop_builds
from .agent_driver import AgentError
from .providers import read_state, write_json
from .providers.processes import subtree_pids

CONTINUE = (
    "Pullman paused this session and has now resumed it. Check where the interrupted "
    "turn left off and continue the existing task. Do not repeat completed actions. "
    "Keep all existing approval requirements and ask again if a decision is pending."
)


def switches(root: Path) -> tuple[Path, Path]:
    return root / "paused", state.state_root() / state.HOST_DIR / "paused"


def requested(root: Path) -> bool:
    return any(p.exists() for p in switches(root))


# Card titles and filing can run on threads outside the HTTP request that started them.
_card_requests = set()


@contextlib.contextmanager
def card_request():
    request = object()
    _card_requests.add(request)
    try:
        yield not requested(todos.state_dir())
    finally:
        _card_requests.remove(request)


class Controller:
    def __init__(self, server):
        self.server = server
        self.root = todos.state_dir()
        self.local, self.master = switches(self.root)
        self.path = self.root / "pause.json"
        self.phase = (
            "pausing" if requested(self.root) else ("resuming" if self.path.exists() else "running")
        )
        self.detail = ""
        self.wake = threading.Event()
        self.lock = threading.Lock()
        self.active = 0
        self.saved = None
        self.manual = threading.Event()
        # The error of each session's continuation prompt, or "" when it was sent.
        self.sent = {}
        self.stopping = set()
        self.started = time.monotonic()

    def blocked(self):
        return self.phase != "running" or requested(self.root)

    @contextlib.contextmanager
    def activity(self):
        """A request already admitted must drain before the pause can be confirmed."""
        with self.lock:
            admitted = not self.blocked()
            if admitted:
                self.active += 1
        try:
            yield admitted
        finally:
            if admitted:
                with self.lock:
                    self.active -= 1

    def interrupted(self) -> set[str]:
        """Returns the sessions whose turn this pause interrupted and has not continued yet."""
        saved = self.saved
        return set(saved["turns"]) if saved else set()

    def finish_manually(self):
        """Explicitly leave unconfirmed agent turns to the user. Never skip terminal recovery."""
        if not self.report()["manual"]:
            raise ActionError("No agent needs manual recovery", 409)
        self.manual.set()
        self.wake.set()

    def set(self, scope, value):
        if scope not in ("repo", "all") or type(value) is not bool:
            raise ActionError("expected scope repo or all and a boolean paused")
        path = self.master if scope == "all" else self.local
        with self.lock:
            if value:
                state.private_dir(path.parent)
                path.touch(mode=0o600)
            else:
                path.unlink(missing_ok=True)
            self.wake.set()

    def report(self):
        local, master = self.local.exists(), self.master.exists()
        phase = self.phase
        if local or master:
            if phase != "paused":
                phase = "pausing"
        elif phase != "running":
            phase = "resuming"
        # Until the worker enters the reported phase, `started` belongs to the previous one.
        overdue = phase == self.phase and time.monotonic() - self.started >= 20
        saved = self.saved
        manual = bool(phase == "resuming" and overdue and saved and saved["turns"])
        return {
            "repo": local,
            "all": master,
            "resuming_all": bool(phase == "resuming" and saved and saved.get("master")),
            "phase": phase,
            "detail": self.detail,
            "manual": manual,
            "delayed": overdue and phase in ("pausing", "resuming"),
        }

    def watch(self):
        logged = ""
        while not self.server.closed.is_set():
            self.wake.clear()
            try:
                self.tick()
                logged = ""
            except Exception as exc:  # noqa: BLE001 - keep watching after a failed agent call
                self.phase = "pausing" if requested(self.root) else "resuming"
                self.detail = str(exc) or type(exc).__name__
                error = f"{type(exc).__name__}: {exc}"
                if error != logged:
                    print(f"board: pause failed: {error}", flush=True)
                    logged = error
            self.wake.wait(0.5 if self.phase in ("pausing", "resuming") else 1)

    def save(self):
        write_json(self.path, self.saved)

    def keep_queues(self, queues):
        """Saves which countdowns restart on resume, without those cancelled meanwhile."""
        queues = sorted(set(queues) - self.server.autosend.cancelled())
        if queues != self.saved["queues"]:
            self.saved["queues"] = queues
            self.save()

    def tick(self):
        held = requested(self.root)
        if not held and self.phase == "running":
            return
        if self.saved is None:
            self.saved = {"turns": {}, "terminals": {}, "queues": [], **read_state(self.path, dict)}
        if held:
            self.pause()
        else:
            self.resume()

    def pause(self):
        if self.phase in ("running", "resuming"):
            # Set before `phase`, so `report` never pairs the new phase with the old time.
            self.started = time.monotonic()
            self.phase = "pausing"
            self.sent.clear()
            self.manual.clear()
        master = self.master.exists()
        if self.saved.get("master") != master or not self.path.exists():
            self.saved["master"] = master
            self.save()
        # Suspended first, so a countdown cancelled in between is dropped too.
        self.keep_queues(self.server.autosend.suspend().union(self.saved["queues"]))
        pending = []
        # Read `active` first, since a move is claimed inside an admitted request.
        draining = bool(self.active or account_moves.in_progress())
        board = self.server.board
        if draining or board.cache.busy() or (board.issues and board.issues.busy()):
            pending.append("finishing requests")
        if self.server.autosend.sending() or _card_requests:
            pending.append("finishing prompts")
        if self.server.drivers.unjoined():
            pending.append("reconnecting to sessions")
        if stop_builds():
            pending.append("stopping builds")
        self.agents(pending)
        # A request or a move can still be typing a prompt, which a stopped terminal would lose.
        if not draining:
            self.terminals(pending)
        self.detail = ", ".join(dict.fromkeys(pending))
        if pending and self.phase == "paused":
            self.started = time.monotonic()
        self.phase = "pausing" if pending else "paused"

    def agents(self, pending):
        drivers = self.server.drivers
        turns = self.saved["turns"]
        for name, (status, _) in drivers.facts(time.time()).items():
            if status == "starting":
                pending.append(name)
                continue
            driver = drivers.running(name)
            if not driver:
                continue
            try:
                if drivers.interrupt_children(name, self.stopping):
                    pending.append(f"{name} subagent")
            except AgentError as exc:
                pending.append(f"{name}: {exc}")
            turn, end, tasks = drivers.pause_facts(name)
            for item in tasks:
                pending.append(f"{name} background task")
                if item and (name, item) not in self.stopping:
                    try:
                        driver.stop_task(item)
                        self.stopping.add((name, item))
                    except AgentError as exc:
                        pending.append(f"{name}: {exc}")
            if status != "working" and not drivers.main_working(name):
                try:
                    if drivers.stop_commands(name, self.stopping):
                        pending.append(f"{name} background task")
                except AgentError as exc:
                    pending.append(f"{name}: {exc}")
                if name in turns and turns[name] == turn and not end:
                    pending.append(f"{name} finishing turn")
                continue
            pending.append(name)
            if not turn or end:
                # Its logged start lets the next tick interrupt it and a resume continue it.
                try:
                    drivers.adopt_turn(name)
                except AgentError as exc:
                    pending.append(f"{name}: {exc}")
                continue
            if (name, turn) in self.stopping:
                continue
            turns[name] = turn
            self.save()
            # `interrupt` can do nothing before the driver has adopted the turn, so try again then.
            adopted = getattr(driver, "turn", turn)
            try:
                driver.interrupt()
                if adopted:
                    self.stopping.add((name, turn))
            except AgentError as exc:
                pending.append(f"{name}: {exc}")

    def resume(self):
        if self.phase != "resuming":
            self.started = time.monotonic()
            self.phase = "resuming"
            self.stopping.clear()
        pending = []
        self.wake_terminals(pending)
        drivers = self.server.drivers
        turns = self.saved["turns"]
        if self.manual.is_set():
            turns.clear()
            self.save()
            self.manual.clear()
        for name, original in list(turns.items()):
            if requested(self.root):
                return
            if drivers.rejoining(name):
                pending.append(name)
                continue
            driver = drivers.running(name)
            if not driver:
                pending.append(f"{name} disconnected")
                continue
            turn, end, _ = drivers.pause_facts(name)
            if (turn and turn != original and end != "failed") or end == "completed":
                del turns[name]
                self.save()
                continue
            if (
                turn == original
                and end == "interrupted"
                and name not in self.sent
                and driver.state() == "idle"
            ):
                # A timeout does not prove the message was lost. Never send it twice.
                self.sent[name] = ""
                try:
                    driver.send(CONTINUE)
                except AgentError as exc:
                    self.sent[name] = str(exc)
                    print(f"board: could not continue {name}: {exc}", flush=True)
            error = self.sent.get(name)
            if end == "failed" and not error:
                error = drivers.turn_error(name) or "its turn failed"
            pending.append(f"{name}: {error}" if error else name)
        self.detail = ", ".join(pending)
        self.keep_queues(self.saved["queues"])
        if pending or requested(self.root):
            return
        self.server.board.forget_snapshot()
        self.path.unlink(missing_ok=True)
        queues = self.saved["queues"]
        self.saved = None
        self.sent.clear()
        self.manual.clear()
        self.detail = ""
        self.phase = "running"
        # Unblock before draining deferred timers so none can slip past the drain.
        self.server.autosend.resume(queues)
        # Startup and individual title requests can both be skipped during a pause.
        titles.backfill()
        categories.resume(self.root)

    def terminals(self, pending):
        """Stops only the terminal shell and its children, never the zmx daemon.

        Remembers their start times first, so `wake_terminals` resumes only these processes.
        Leaves shells already stopped by job control alone.
        """
        saved = self.saved["terminals"]
        engine = backends.current()
        roots = {
            s.name: engine.launched(s.name)[1] for s in engine.live() if not engine.exited(s.name)
        }
        if not roots:
            return
        rows = process_tree()
        if rows is None:
            pending.append("cannot read terminal processes")
            return
        for name, root in roots.items():
            if not root or root <= 1 or root not in rows:
                # A session can end between listing it and taking the process snapshot.
                pending.append(name)
                continue
            children = subtree_pids(list(rows.values()), root)
            if os.getpid() in children:
                pending.append(f"{name} contains the board")
                continue
            # Sending SIGSTOP does not mean the shell has stopped yet. Wait for the
            # next snapshot before stopping its job, or it can report the job as ended.
            if not rows[root]["stopped"]:
                children = {root}
            targets = [p for p in children if not rows[p]["stopped"] and not rows[p]["dead"]]
            if not targets:
                continue
            saved.update({str(p): [name, rows[p]["start"]] for p in targets})
            self.save()
            pending.append(name)
            for pid in targets:
                if not signal_process(name, pid, signal.SIGSTOP, pending):
                    del saved[str(pid)]
                    self.save()

    def wake_terminals(self, pending):
        """Resumes the processes `terminals` stopped, even if zmx no longer lists them.

        Drops them from the journal once none is stopped.
        """
        saved = self.saved["terminals"]
        if not saved:
            return
        rows = process_tree()
        if rows is None:
            pending.append("cannot read terminal processes")
            return
        alive, stopped = {}, {}
        for key, (name, start) in saved.items():
            row = rows.get(int(key))
            if row and row["start"] == start and not row["dead"]:
                alive[key] = name
                if row["stopped"]:
                    stopped.setdefault(name, set()).add(int(key))
        if not stopped:
            # A SIGSTOP sent just before the pause was cancelled can still be pending, and
            # SIGCONT discards it. A process already running ignores the signal.
            self.saved["terminals"] = {
                key: saved[key]
                for key, name in alive.items()
                if not signal_process(name, int(key), signal.SIGCONT, [])
            }
            self.save()
            return
        table = list(rows.values())
        for name, pids in stopped.items():
            pending.append(name)
            below = {pid: (subtree_pids(table, pid) & pids) - {pid} for pid in pids}
            for pid in pids:
                # Wait until the foreground job is running before waking the shell above it.
                shell = not any(pid in others for others in below.values())
                if not (shell and below[pid]):
                    signal_process(name, pid, signal.SIGCONT, pending)


def signal_process(name: str, pid: int, sig: signal.Signals, pending: list) -> bool:
    """Signals one process of session `name`. Returns False when the board may not."""
    try:
        os.kill(pid, sig)
    except ProcessLookupError:
        pass
    except PermissionError:
        pending.append(f"{name}: cannot signal process {pid}")
        return False
    return True


def start_ticks(pid: int) -> str | None:
    """Returns when a Linux process started, in clock ticks since boot, or None without `/proc`.

    The start time `ps` prints there moves whenever the wall clock is set.
    """
    try:
        stat = Path(f"/proc/{pid}/stat").read_text("utf-8", errors="replace")
    except OSError:
        return None
    # The command name before the last parenthesis can hold spaces and parentheses itself.
    fields = stat.rpartition(")")[2].split()
    return fields[19] if len(fields) > 19 else None


def process_tree() -> dict[int, dict] | None:
    try:
        out = subprocess.run(
            ["ps", "-Ao", "pid=,ppid=,stat=,lstart="],
            check=True,
            text=True,
            capture_output=True,
            timeout=5,
            # The start times are compared after a restart, which can be in another time zone.
            env={**os.environ, "LC_ALL": "C", "TZ": "UTC0"},
        )
    except (OSError, subprocess.SubprocessError):
        return None
    rows = {}
    for line in out.stdout.splitlines():
        fields = line.split(None, 3)
        if len(fields) != 4 or not fields[0].isdecimal() or not fields[1].isdecimal():
            continue
        pid, parent, flags, start = fields
        rows[int(pid)] = {
            "pid": int(pid),
            "ppid": int(parent),
            "start": start_ticks(int(pid)) or start.strip(),
            "stopped": "T" in flags,
            "dead": "Z" in flags,
        }
    return rows or None
