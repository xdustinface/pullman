//! The guard: stops a command whose runner died, so no command runs on in a lane given away.
//!
//! The runner starts it with a pipe on its stdin that only the runner can write to. The runner
//! sends the command's process group, and `done` once the command has exited. When the pipe
//! closes without `done`, the runner was killed, and the guard stops the group.

use std::env;
use std::io::{self, BufRead, PipeWriter, Write, pipe};
use std::os::unix::process::CommandExt;
use std::process::{Child, Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use crate::machine::lane::say;

/// The hidden command the runner starts the guard with.
pub(super) const COMMAND: &str = "guard";
const DONE: &str = "done";
// How long the command gets to stop after TERM before it is killed.
const GRACE: Duration = Duration::from_secs(5);
const POLL: Duration = Duration::from_millis(50);

/// The runner's end of the guard's pipe.
pub(super) struct Guard {
    pipe: PipeWriter,
    child: Child,
}

impl Guard {
    /// Starts the guard in a process group of its own, so a terminal's Ctrl-C reaches only
    /// the runner, which passes it on.
    pub(super) fn start() -> io::Result<Self> {
        let (reader, pipe) = pipe()?;
        let child = Command::new(env::current_exe()?)
            .arg(COMMAND)
            .stdin(Stdio::from(reader))
            .stdout(Stdio::null())
            .process_group(0)
            .spawn()?;
        Ok(Self { pipe, child })
    }

    /// Tells the guard which process group to stop if the runner dies.
    pub(super) fn watch(&mut self, group: u32) -> io::Result<()> {
        writeln!(self.pipe, "{group}")
    }

    /// Tells the guard the command has exited, and waits for it to leave.
    pub(super) fn done(mut self) {
        let _ = writeln!(self.pipe, "{DONE}");
        drop(self.pipe);
        let _ = self.child.wait();
    }
}

/// Runs the guard. Returns once the runner is done or its command has been stopped.
pub(super) fn main() -> i32 {
    for signal in [libc::SIGINT, libc::SIGHUP] {
        unsafe { libc::signal(signal, libc::SIG_IGN) };
    }
    let mut lines = io::stdin().lock().lines();
    let group: Option<libc::pid_t> = lines
        .next()
        .and_then(Result::ok)
        .and_then(|l| l.trim().parse().ok());
    let finished = lines.any(|l| l.is_ok_and(|l| l.trim() == DONE));
    match group.filter(|&g| g > 1) {
        Some(group) if !finished => {
            say(&format!(
                "the runner of process group {group} died, so its command is stopped"
            ));
            stop(group);
        }
        _ => {}
    }
    0
}

/// Stops every process in `group`: TERM, then KILL for whatever outlives the grace.
fn stop(group: libc::pid_t) {
    if unsafe { libc::kill(-group, libc::SIGTERM) } != 0 {
        return;
    }
    let started = Instant::now();
    while started.elapsed() < GRACE {
        if unsafe { libc::kill(-group, 0) } != 0 {
            return;
        }
        thread::sleep(POLL);
    }
    unsafe { libc::kill(-group, libc::SIGKILL) };
}
