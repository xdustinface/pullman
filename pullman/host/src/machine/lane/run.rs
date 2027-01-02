//! `pullman-lane run`: queues for a lane, runs the command in it and gives the lane back.

use std::env;
use std::fs;
use std::io::{self, PipeReader, pipe};
use std::mem;
use std::os::fd::{AsRawFd, IntoRawFd};
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{self, Command};
use std::ptr;
use std::sync::atomic::{AtomicI32, Ordering};
use std::time::Duration;

use crate::machine::lane::guard::Guard;
use crate::machine::lane::lock;
use crate::machine::lane::pool::{Me, pick, place, priority_digit};
use crate::machine::lane::stop::take_marker;
use crate::machine::lane::{
    EXIT_FAILED, EXIT_FORMAT, EXIT_STOPPED, EXIT_SUPERSEDED, EXIT_TIMEOUT, EXIT_USAGE, Pool, USAGE,
    epoch, exec, find_pool, is_agent, one_line, say, start_failure, whole_epoch,
};
use crate::machine::platform::cores;
use crate::machine::slots::{self, Lanes, PICKS_MARK, SUPERSEDE_MARK};
use crate::machine::{files_with_prefix, picks};

/// Set for the command, naming the pool and lane it holds. A run that finds it set runs
/// straight through, so a run inside another can never wait on its own lane.
const HELD_ENV: &str = "PULLMAN_LANE_HELD";
/// How often a waiter looks at the queue, in seconds.
const POLL_ENV: &str = "PULLMAN_LANE_POLL_SECONDS";
const POLL_SECONDS: f64 = 2.0;
const ANNOUNCE_SECONDS: f64 = 30.0;

// Written by the signal handler, so only atomics.
static SIGNALLED: AtomicI32 = AtomicI32::new(0);
static GROUP: AtomicI32 = AtomicI32::new(0);
static WAKE: AtomicI32 = AtomicI32::new(-1);
const SIGNALS: [libc::c_int; 3] = [libc::SIGINT, libc::SIGTERM, libc::SIGHUP];

#[derive(Debug, PartialEq)]
struct Options {
    pool: String,
    label: Option<String>,
    priority: u8,
    wait: Option<f64>,
    lanes: Option<i64>,
    supersede: bool,
    command: Vec<String>,
}

fn parse(args: &[String]) -> Result<Options, String> {
    let mut options = Options {
        pool: String::new(),
        label: None,
        priority: 0,
        wait: None,
        lanes: None,
        supersede: false,
        command: Vec::new(),
    };
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        let mut value = || args.next().cloned().ok_or(format!("{arg} needs a value"));
        match arg.as_str() {
            "--pool" => options.pool = value()?,
            "--label" => options.label = Some(value()?),
            "--priority" => {
                options.priority = match value()?.as_str() {
                    "high" => 1,
                    "normal" => 0,
                    other => {
                        return Err(format!("--priority must be high or normal (got '{other}')"));
                    }
                }
            }
            "--wait" => {
                let raw = value()?;
                let seconds = raw
                    .parse::<u64>()
                    .map_err(|_| format!("--wait must be whole seconds (got '{raw}')"))?;
                options.wait = Some(seconds as f64);
            }
            "--lanes" => {
                let raw = value()?;
                let lanes = raw.parse::<i64>().ok().filter(|&n| n >= 1);
                options.lanes =
                    Some(lanes.ok_or(format!("--lanes must be a number from 1 (got '{raw}')"))?);
            }
            "--supersede" => options.supersede = true,
            "--" => {
                options.command = args.cloned().collect();
                break;
            }
            other => return Err(format!("{other} is not an option of run")),
        }
    }
    if options.pool.is_empty() {
        return Err("run needs --pool".to_string());
    }
    if options.command.is_empty() {
        return Err("run needs a command after --".to_string());
    }
    Ok(options)
}

pub(super) fn main(args: &[String]) -> i32 {
    let options = match parse(args) {
        Ok(options) => options,
        Err(why) => {
            say(&format!("{why}\n{USAGE}"));
            return EXIT_USAGE;
        }
    };
    if env::var_os(HELD_ENV).is_some_and(|v| !v.is_empty()) {
        return exec(&options.command);
    }
    let pool = match find_pool(&options.pool, options.lanes) {
        Ok(pool) => pool,
        Err(why) => {
            say(&why);
            return EXIT_USAGE;
        }
    };
    if let Err(e) = fs::create_dir_all(pool.dir()) {
        say(&format!(
            "cannot make the pool's directory {}: {e}",
            pool.dir().display()
        ));
        return EXIT_FAILED;
    }
    // Without the file the queue is only not ordered, and the run is none the worse.
    let _ = picks::offer(pool.dir());
    let wake = match listen() {
        Ok(wake) => wake,
        Err(e) => {
            say(&format!("cannot watch for signals: {e}"));
            return EXIT_FAILED;
        }
    };
    let runner = Runner::new(pool, options);
    match runner.queue(&wake) {
        Ok(lane) => runner.run(lane),
        Err(code) => code,
    }
}

/// Where the run comes from: its worktree, branch and commit, when it runs inside one.
struct Origin {
    worktree: String,
    branch: String,
    head: Option<String>,
}

impl Origin {
    /// Reads the worktree and branch, and the commit only when `supersede` compares it.
    fn here(supersede: bool) -> Self {
        let words = git(&["rev-parse", "--show-toplevel", "--abbrev-ref", "HEAD"]);
        let mut lines = words.as_deref().unwrap_or("").lines();
        Self {
            worktree: lines.next().unwrap_or("").to_string(),
            branch: lines.next().unwrap_or("").to_string(),
            head: if supersede { head() } else { None },
        }
    }
}

fn head() -> Option<String> {
    git(&["rev-parse", "HEAD"]).map(|h| h.trim().to_string())
}

fn git(args: &[&str]) -> Option<String> {
    // A relative or empty entry leads into the worktree, which can hold an outside branch's `git`.
    let path = env::var_os("PATH").unwrap_or_else(|| "/usr/bin:/bin".into());
    let out = env::split_paths(&path)
        .filter(|dir| dir.is_absolute())
        .find_map(|dir| Command::new(dir.join("git")).args(args).output().ok())?;
    out.status
        .success()
        .then(|| String::from_utf8_lossy(&out.stdout).into_owned())
}

fn short(sha: &str) -> &str {
    &sha[..sha.len().min(7)]
}

struct Runner {
    pool: Pool,
    options: Options,
    label: String,
    origin: Origin,
    pid: u32,
    cap: i64,
    agent: bool,
    arrival: i64,
}

/// Why a waiting run leaves the queue for good.
enum Leave {
    Superseded(String),
    Failed(String),
    Format(String),
}

impl Runner {
    fn new(pool: Pool, options: Options) -> Self {
        let agent = is_agent();
        let total = pool.cfg.total;
        let cap = if agent {
            (total - pool.cfg.reserve).max(1)
        } else {
            total
        };
        let label = one_line(options.label.as_deref().unwrap_or_else(|| {
            let first = options.command[0].as_str();
            first.rsplit('/').next().unwrap_or(first)
        }));
        Self {
            pool,
            label,
            origin: Origin::here(options.supersede),
            pid: process::id(),
            cap,
            agent,
            arrival: whole_epoch(),
            options,
        }
    }

    fn lanes_note(&self) -> String {
        let mut note = self.pool.lanes();
        if self.cap < self.pool.cfg.total {
            note += &format!(", {} for agents", self.cap);
        }
        note
    }

    /// Waits for a lane by the queue's order and takes it. Returns the lane, or the exit code
    /// of a run that left the queue.
    fn queue(&self, wake: &PipeReader) -> Result<i64, i32> {
        let poll = env::var(POLL_ENV)
            .ok()
            .and_then(|v| v.parse::<f64>().ok())
            .filter(|&s| s > 0.0)
            .unwrap_or(POLL_SECONDS);
        let mut priority = self.options.priority;
        let mut rank_epoch = self.arrival as f64;
        let mut announced: Option<f64> = None;
        let started = epoch();
        loop {
            if let Some(code) = self.signalled() {
                let _ = fs::remove_file(self.pool.ticket(self.pid));
                return Err(code);
            }
            let step = self.step(&mut priority, &mut rank_epoch);
            let position = match step {
                Ok(Step::Claimed(lane)) => {
                    self.say_claimed(lane, epoch() - started);
                    return Ok(lane);
                }
                Ok(Step::Wait(position)) => position,
                Err(leave) => return Err(self.leave(leave, epoch() - started)),
            };
            let waited = epoch() - started;
            if announced.is_none_or(|at| epoch() - at >= ANNOUNCE_SECONDS) {
                self.say_waiting(announced.is_none(), waited, position, priority);
                announced = Some(epoch());
            }
            if let Some(moved) = self.head_moved() {
                return Err(self.leave(Leave::Superseded(moved), waited));
            }
            if self.options.wait.is_some_and(|max| waited >= max) {
                return Err(self.give_up(waited, position, priority));
            }
            nap(wake, poll);
        }
    }

    /// One look at the queue under the pool's lock: claims a lane when it is this run's turn.
    fn step(&self, priority: &mut u8, rank_epoch: &mut f64) -> Result<Step, Leave> {
        let _held = lock::acquire(self.pool.dir(), lock::WAIT_MAX).map_err(Leave::Failed)?;
        self.pool.reap();
        let ticket = self.pool.ticket(self.pid);
        if !ticket.exists() {
            self.write_ticket(*priority, *rank_epoch)?;
        }
        let lanes = self.pool.read().map_err(Leave::Format)?;
        // The ticket is what every waiter ranks this one from, and `reprioritize` rewrites it.
        if let Some(mine) = lanes.waiters.iter().find(|w| w.pid == i64::from(self.pid))
            && mine.priority != "unknown"
        {
            *priority = priority_digit(mine.priority);
        }
        if self.options.supersede && self.replace_older(&lanes, rank_epoch)? {
            self.write_ticket(*priority, *rank_epoch)?;
        }
        let worktree = &self.origin.worktree;
        let next = lanes.next.as_deref().unwrap_or_default();
        let picked = next.iter().position(|w| w == worktree);
        if picked.is_some() {
            self.pool.renew_pick(worktree);
        }
        let me = Me {
            pid: i64::from(self.pid),
            priority: *priority,
            pick: picked,
            rank_epoch: *rank_epoch,
            cap: self.cap,
        };
        let free_within = |cap: i64| (1..=cap).filter(|&n| self.pool.free(n)).count();
        let place = place(&me, &lanes.waiters, free_within);
        if place.rank > free_within(self.cap) {
            return Ok(Step::Wait(place.position));
        }
        let Some(lane) = pick(self.cap, place.narrower_ahead, |n| self.pool.free(n)) else {
            return Ok(Step::Wait(place.position));
        };
        // Once more before the command starts: git chose the commit before the queue.
        if let Some(moved) = self.head_moved() {
            return Err(Leave::Superseded(moved));
        }
        self.claim(lane, *priority, epoch() - self.arrival as f64)?;
        Ok(Step::Claimed(lane))
    }

    /// With `--supersede`, leaves for a newer run of the same work, or takes the place of an
    /// older one. Returns whether this run's rank epoch moved up.
    fn replace_older(&self, lanes: &Lanes, rank_epoch: &mut f64) -> Result<bool, Leave> {
        if self.origin.worktree.is_empty() {
            return Ok(false);
        }
        let mine = (self.arrival as f64, i64::from(self.pid));
        let same_work = lanes.waiters.iter().filter(|w| {
            w.alive
                && w.supersede
                && w.pid != i64::from(self.pid)
                && w.worktree.as_deref() == Some(self.origin.worktree.as_str())
                && w.label.as_deref() == Some(self.label.as_str())
        });
        let mut earliest = *rank_epoch;
        for w in same_work {
            let theirs = (w.arrival.unwrap_or(0.0), w.pid);
            if theirs > mine {
                return Err(Leave::Superseded(format!(
                    "a newer run of the same work is waiting (pid {})",
                    w.pid
                )));
            }
            earliest = earliest.min(w.rank_arrival.unwrap_or(earliest));
        }
        let moved = earliest < *rank_epoch;
        *rank_epoch = earliest;
        Ok(moved)
    }

    /// Why the worktree's commit is not the one this run joined the queue for, if it moved.
    fn head_moved(&self) -> Option<String> {
        if !self.options.supersede {
            return None;
        }
        let joined = self.origin.head.as_deref()?;
        let now = head()?;
        (now != joined).then(|| {
            format!(
                "HEAD moved from {} to {} while waiting, so the run would test other files \
                 than it was started for. Run it again, for a push by pushing again: the new \
                 commit stays local until then",
                short(joined),
                short(&now)
            )
        })
    }

    fn write_ticket(&self, priority: u8, rank_epoch: f64) -> Result<(), Leave> {
        let supersede = if self.options.supersede {
            SUPERSEDE_MARK
        } else {
            ""
        };
        let lines = [
            self.pid.to_string(),
            self.arrival.to_string(),
            self.label.clone(),
            priority.to_string(),
            self.origin.worktree.clone(),
            self.origin.branch.clone(),
            self.cap.to_string(),
            "v=2".to_string(),
            (rank_epoch as i64).to_string(),
            supersede.to_string(),
            PICKS_MARK.to_string(),
        ];
        self.pool
            .publish(&self.pool.ticket(self.pid), &lines)
            .map_err(|e| Leave::Failed(format!("cannot write the queue ticket: {e}")))
    }

    /// Writes lane `lane`'s file and leaves the queue. Runs under the lock.
    fn claim(&self, lane: i64, priority: u8, waited: f64) -> Result<(), Leave> {
        let kind = if self.agent { "agent" } else { "human" };
        let jobs = cores();
        let lines = [
            self.pid.to_string(),
            whole_epoch().to_string(),
            self.label.clone(),
            self.origin.worktree.clone(),
            self.origin.branch.clone(),
            jobs.to_string(),
            kind.to_string(),
        ];
        // One left for an earlier process with this pid says nothing about this run.
        take_marker(self.pool.dir(), self.pid);
        self.pool
            .publish(&self.pool.slot(lane), &lines)
            .map_err(|e| Leave::Failed(format!("cannot write lane {lane}'s file: {e}")))?;
        let _ = fs::remove_file(self.pool.ticket(self.pid));
        let branch = if self.origin.branch.is_empty() {
            "?"
        } else {
            &self.origin.branch
        };
        self.pool.note(&format!(
            "acquire pid={} slot={lane} prio={priority} jobs={jobs} wait={}s label={} branch={branch}",
            self.pid, waited as i64, self.label
        ));
        self.pool.trim_history();
        Ok(())
    }

    /// Takes this run out of the queue for good and returns its exit code.
    fn leave(&self, why: Leave, waited: f64) -> i32 {
        let _ = fs::remove_file(self.pool.ticket(self.pid));
        match why {
            Leave::Superseded(why) => {
                self.pool.note(&format!(
                    "superseded pid={} waited={}s label={}",
                    self.pid, waited as i64, self.label
                ));
                say(&format!("{} is superseded: {why}", self.label));
                say("  nothing ran, and this is no verdict on the code");
                EXIT_SUPERSEDED
            }
            Leave::Failed(why) => {
                say(&why);
                EXIT_FAILED
            }
            Leave::Format(why) => {
                say(&why);
                EXIT_FORMAT
            }
        }
    }

    fn give_up(&self, waited: f64, position: usize, priority: u8) -> i32 {
        let _ = fs::remove_file(self.pool.ticket(self.pid));
        self.pool.note(&format!(
            "giveup pid={} prio={priority} waited={}s pos={position} label={}",
            self.pid, waited as i64, self.label
        ));
        say(&format!(
            "gave up after {}s waiting for a lane of pool '{}' ({}), so nothing ran",
            waited as i64, self.options.pool, self.label
        ));
        say(&format!(
            "  it was position {position} of {}",
            self.waiting()
        ));
        say(&format!("  held by: {}", self.holders()));
        EXIT_TIMEOUT
    }

    fn say_claimed(&self, lane: i64, waited: f64) {
        say(&format!(
            "{} takes lane {lane} of pool '{}' ({}) after {}s",
            self.label,
            self.options.pool,
            self.lanes_note(),
            waited as i64
        ));
    }

    fn say_waiting(&self, first: bool, waited: f64, position: usize, priority: u8) {
        if first {
            say(&format!(
                "{} waits for a lane of pool '{}' ({}). See `pullman lane status --pool {}`",
                self.label,
                self.options.pool,
                self.lanes_note(),
                self.options.pool
            ));
        } else {
            say(&format!(
                "{} still waits after {}s",
                self.label, waited as i64
            ));
        }
        let priority = ["normal", "high", "trunk-red"][usize::from(priority.min(2))];
        say(&format!(
            "  position {position} of {}, priority {priority}",
            self.waiting()
        ));
        say(&format!("  held by: {}", self.holders()));
    }

    fn waiting(&self) -> usize {
        files_with_prefix(self.pool.dir(), "wait-").len()
    }

    /// Who holds each lane and for how long, with the worktree that names its repo.
    fn holders(&self) -> String {
        let lanes = slots::read(&self.pool.cfg);
        let now = epoch();
        let held: Vec<String> = lanes
            .slots
            .iter()
            .filter(|s| s.occupied)
            .map(|s| {
                let age = s
                    .since
                    .map_or("?".to_string(), |t| format!("{}s", (now - t) as i64));
                let pid = s.pid.map_or("?".to_string(), |p| p.to_string());
                let mut text = format!(
                    "{}=pid {pid} {age} {}",
                    s.n,
                    s.label.as_deref().unwrap_or("?")
                );
                if let Some(worktree) = &s.worktree {
                    text += &format!(" ({})", home_relative(worktree));
                }
                text
            })
            .collect();
        if held.is_empty() {
            "none".to_string()
        } else {
            held.join(", ")
        }
    }

    /// The exit code for a signal that arrived, after which the run goes no further.
    fn signalled(&self) -> Option<i32> {
        let signal = SIGNALLED.load(Ordering::SeqCst);
        (signal != 0).then_some(128 + signal)
    }

    /// Runs the command in `lane`, gives the lane back once it has exited, and returns its code.
    fn run(&self, lane: i64) -> i32 {
        if let Some(code) = self.signalled() {
            self.release("release", lane, 0.0);
            return code;
        }
        let mut guard = match Guard::start() {
            Ok(guard) => guard,
            Err(e) => {
                self.release("release", lane, 0.0);
                say(&format!(
                    "cannot start the guard that stops the command if this run dies: {e}"
                ));
                return EXIT_FAILED;
            }
        };
        let started = epoch();
        let command = &self.options.command;
        let spawned = Command::new(&command[0])
            .args(&command[1..])
            .env(HELD_ENV, format!("{}:{lane}", self.options.pool))
            .process_group(0)
            .spawn();
        let mut child = match spawned {
            Ok(child) => child,
            Err(e) => {
                guard.done();
                self.release("release", lane, 0.0);
                say(&format!("cannot run {}: {e}", command[0]));
                return start_failure(&e);
            }
        };
        let group = i32::try_from(child.id()).unwrap_or(0);
        GROUP.store(group, Ordering::SeqCst);
        // A signal that came before the group was known found nothing to pass on to.
        let early = SIGNALLED.load(Ordering::SeqCst);
        if early != 0 {
            unsafe { libc::kill(-group, early) };
        }
        let watched = guard.watch(child.id());
        if let Err(e) = watched {
            say(&format!("the guard is not watching the command: {e}"));
        }
        // `wait` goes on through a signal, which the handler has passed on to the command.
        let status = child.wait();
        GROUP.store(0, Ordering::SeqCst);
        let stopped = take_marker(self.pool.dir(), self.pid);
        // A stopped hold is logged apart, since it says nothing about how long the work takes.
        let event = if stopped.is_some() {
            "preempted"
        } else {
            "release"
        };
        self.release(event, lane, epoch() - started);
        guard.done();
        if let Some(why) = stopped {
            say(&format!(
                "{} {why} while it ran, so it neither passed nor failed. Run it again",
                self.label
            ));
            return EXIT_STOPPED;
        }
        let code = match status {
            Ok(status) => status
                .code()
                .or_else(|| status.signal().map(|s| 128 + s))
                .unwrap_or(1),
            Err(e) => {
                say(&format!("lost the command: {e}"));
                EXIT_FAILED
            }
        };
        if self.options.supersede
            && let (Some(joined), Some(now)) = (self.origin.head.as_deref(), head())
            && now != joined
        {
            say(&format!(
                "HEAD moved from {} to {} while {} ran, so its result is for {}",
                short(joined),
                short(&now),
                self.label,
                short(joined)
            ));
        }
        code
    }

    /// Removes lane `lane`'s file if it is still this run's, and logs that as `event`.
    fn release(&self, event: &str, lane: i64, held: f64) {
        let path = self.pool.slot(lane);
        let owner = fs::read_to_string(&path).unwrap_or_default();
        if owner.lines().next().map(str::trim) != Some(self.pid.to_string().as_str()) {
            return;
        }
        let _ = fs::remove_file(&path);
        self.pool.note(&format!(
            "{event} pid={} slot={lane} hold={}s label={}",
            self.pid, held as i64, self.label
        ));
    }
}

enum Step {
    Claimed(i64),
    Wait(usize),
}

fn home_relative(path: &str) -> String {
    match env::var("HOME") {
        Ok(home) if !home.is_empty() && path.starts_with(&home) => {
            format!("~{}", &path[home.len()..])
        }
        _ => path.to_string(),
    }
}

extern "C" fn on_signal(signal: libc::c_int) {
    SIGNALLED.store(signal, Ordering::SeqCst);
    let group = GROUP.load(Ordering::SeqCst);
    if group > 0 {
        unsafe { libc::kill(-group, signal) };
    }
    let wake = WAKE.load(Ordering::SeqCst);
    if wake >= 0 {
        let byte: u8 = 1;
        unsafe { libc::write(wake, (&raw const byte).cast(), 1) };
    }
}

/// Catches the signals a run passes on, and returns the pipe a signal wakes a waiting run on.
fn listen() -> io::Result<PipeReader> {
    let (reader, writer) = pipe()?;
    let fd = writer.into_raw_fd();
    unsafe { libc::fcntl(fd, libc::F_SETFL, libc::O_NONBLOCK) };
    WAKE.store(fd, Ordering::SeqCst);
    for signal in SIGNALS {
        unsafe {
            let mut action: libc::sigaction = mem::zeroed();
            action.sa_sigaction = on_signal as extern "C" fn(libc::c_int) as libc::sighandler_t;
            libc::sigemptyset(&mut action.sa_mask);
            if libc::sigaction(signal, &action, ptr::null_mut()) != 0 {
                return Err(io::Error::last_os_error());
            }
        }
    }
    Ok(reader)
}

/// Sleeps `seconds`, or less when a signal arrives.
fn nap(wake: &PipeReader, seconds: f64) {
    let mut fd = libc::pollfd {
        fd: wake.as_raw_fd(),
        events: libc::POLLIN,
        revents: 0,
    };
    let millis = Duration::from_secs_f64(seconds).as_millis();
    unsafe { libc::poll(&mut fd, 1, i32::try_from(millis).unwrap_or(i32::MAX)) };
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Result<Options, String> {
        parse(&list.iter().map(|s| s.to_string()).collect::<Vec<_>>())
    }

    #[test]
    fn run_takes_a_pool_options_and_a_command() {
        let parsed = args(&[
            "--pool",
            "test",
            "--label",
            "suite",
            "--priority",
            "high",
            "--wait",
            "5",
            "--lanes",
            "3",
            "--supersede",
            "--",
            "bash",
            "--pool",
            "x",
        ])
        .unwrap();
        assert_eq!(
            parsed,
            Options {
                pool: "test".to_string(),
                label: Some("suite".to_string()),
                priority: 1,
                wait: Some(5.0),
                lanes: Some(3),
                supersede: true,
                command: ["bash", "--pool", "x"].map(String::from).to_vec(),
            }
        );
        let refused = |list: &[&str]| args(list).unwrap_err();
        assert!(refused(&["--", "x"]).contains("needs --pool"));
        assert!(refused(&["--pool", "t"]).contains("needs a command"));
        assert!(
            refused(&["--pool", "t", "--priority", "dev-red", "--", "x"])
                .contains("high or normal")
        );
        assert!(refused(&["--pool", "t", "--wait", "5s", "--", "x"]).contains("whole seconds"));
        assert!(refused(&["--pool", "t", "--lanes", "0", "--", "x"]).contains("from 1"));
        assert!(refused(&["--pool"]).contains("needs a value"));
        assert!(refused(&["--nope"]).contains("not an option"));
    }
}
