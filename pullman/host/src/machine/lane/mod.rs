//! `pullman-lane`: runs a command in a lane of a machine pool, queueing for the lane first.
//!
//! It writes the files a slots pool's lane script writes, by the same rules, so a script
//! and this runner can share one pool directory, and the host and the boards read both.

pub(super) mod cap;
mod guard;
mod lock;
mod pool;
mod run;
mod status;
pub(super) mod stop;

use std::env;
use std::io;
use std::mem;
use std::os::unix::process::CommandExt;
use std::path::PathBuf;
use std::process::Command;
use std::time::{SystemTime, UNIX_EPOCH};

use crate::machine::config::{self, Kind, PoolConfig};
use crate::machine::{Refusal, picks};
use crate::{MACHINE_CONFIG, home, state_root};

const USAGE: &str = "usage: pullman-lane run --pool NAME [--label TEXT] [--priority high|normal] \
[--wait SECONDS] [--lanes N] [--supersede] -- COMMAND...
       pullman-lane status [--pool NAME] [--history [LINES]]
       pullman-lane reprioritize --pool NAME --pid PID --arrival EPOCH --priority high|normal";

// The runner's own exit codes. After any of them but `EXIT_STOPPED` the command did not run.
const EXIT_USAGE: i32 = 64;
// A pool file is in a newer format than this runner reads.
const EXIT_FORMAT: i32 = 65;
// The runner could not queue or claim, such as a pool lock wedged by a live holder.
const EXIT_FAILED: i32 = 70;
const EXIT_SUPERSEDED: i32 = 71;
// The command was stopped on request. It did not fail, so it can be run again.
const EXIT_STOPPED: i32 = 75;
const EXIT_TIMEOUT: i32 = 76;

/// Runs `pullman-lane` with `args`, the words after the program, and returns its exit code.
pub fn main(args: &[String]) -> i32 {
    let Some((command, rest)) = args.split_first() else {
        say(USAGE);
        return EXIT_USAGE;
    };
    match command.as_str() {
        "run" => run::main(rest),
        "status" => status::status(rest),
        "reprioritize" => status::reprioritize(rest),
        guard::COMMAND => guard::main(),
        "-h" | "--help" => {
            println!("{USAGE}");
            0
        }
        other => {
            say(&format!("{other} is not a command\n{USAGE}"));
            EXIT_USAGE
        }
    }
}

fn say(message: &str) {
    eprintln!("pullman-lane: {message}");
}

fn epoch() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64())
}

fn whole_epoch() -> i64 {
    epoch() as i64
}

/// The local time as `history.log` stamps it, `%Y-%m-%dT%H:%M:%S`.
fn stamp() -> String {
    let now: libc::time_t = whole_epoch() as libc::time_t;
    let mut tm: libc::tm = unsafe { mem::zeroed() };
    let mut out: [u8; 32] = [0; 32];
    let format = c"%Y-%m-%dT%H:%M:%S";
    let written = unsafe {
        if libc::localtime_r(&now, &mut tm).is_null() {
            return String::new();
        }
        libc::strftime(out.as_mut_ptr().cast(), out.len(), format.as_ptr(), &tm)
    };
    String::from_utf8_lossy(&out[..written]).into_owned()
}

/// Whether the caller is an agent, which may not use a pool's reserved lanes.
fn is_agent() -> bool {
    env::var_os("CLAUDECODE").is_some_and(|v| !v.is_empty())
}

/// A pool the runner acts on, with where its number of lanes came from.
struct Pool {
    cfg: PoolConfig,
    source: &'static str,
}

impl Pool {
    /// How many lanes the pool has and where that number came from: "3 lanes from --lanes".
    fn lanes(&self) -> String {
        let total = self.cfg.total;
        let noun = if total == 1 { "lane" } else { "lanes" };
        format!("{total} {noun} {}", self.source)
    }
}

/// Finds pool `name` in `machine.toml`. A pool the file does not declare has `lanes` lanes,
/// or one, in its own directory under the state root.
fn find_pool(name: &str, lanes: Option<i64>) -> Result<Pool, String> {
    if name.is_empty() || name.starts_with('.') || name.contains('/') {
        return Err(format!(
            "--pool {name:?} is not a pool name: no '/' and no leading '.'"
        ));
    }
    let (machine, root) = machine_paths()?;
    let declared = config::load(&machine, &root)?
        .map(|cfg| cfg.pools)
        .unwrap_or_default()
        .into_iter()
        .find(|p| p.name == name);
    match declared {
        Some(cfg) if cfg.kind == Kind::Slots => Ok(Pool {
            cfg,
            source: "from machine.toml",
        }),
        Some(_) => Err(format!(
            "pool '{name}' in {} is a leases pool, which leases devices, not lanes",
            machine.display()
        )),
        None => {
            let dir = root.join(config::LANES_DIR).join(name);
            Ok(Pool {
                cfg: PoolConfig::slots(name.to_string(), dir, lanes.unwrap_or(1)),
                source: if lanes.is_some() {
                    "from --lanes"
                } else {
                    "by default, since machine.toml does not declare the pool"
                },
            })
        }
    }
}

/// Every slots pool `machine.toml` declares.
fn declared_pools() -> Result<Vec<Pool>, String> {
    let (machine, root) = machine_paths()?;
    Ok(config::load(&machine, &root)?
        .map(|cfg| cfg.pools)
        .unwrap_or_default()
        .into_iter()
        .filter(|p| p.kind == Kind::Slots)
        .map(|cfg| Pool {
            cfg,
            source: "from machine.toml",
        })
        .collect())
}

fn machine_paths() -> Result<(PathBuf, PathBuf), String> {
    let home = home()?;
    Ok((home.join(MACHINE_CONFIG), state_root(&home)))
}

/// Moves waiter `pid` of the slots pool `cfg` to `priority`, for the host. The error says
/// whether the request itself was wrong, or the move failed.
pub(super) fn reprioritize(
    cfg: PoolConfig,
    pid: &str,
    arrival: &str,
    priority: &str,
) -> Result<String, Refusal> {
    let pool = Pool {
        cfg,
        source: "from machine.toml",
    };
    status::move_waiter(&pool, pid, arrival, priority).map_err(|r| {
        if r.code == EXIT_USAGE {
            Refusal::Invalid(r.why)
        } else {
            Refusal::Failed(r.why)
        }
    })
}

/// Replaces the picks of the slots pool `cfg` with `worktrees`, in order, for the host.
pub(super) fn set_next(cfg: PoolConfig, worktrees: &[String]) -> Result<String, Refusal> {
    if let Some(why) = picks::fault(worktrees) {
        return Err(Refusal::Invalid(why));
    }
    let pool = Pool {
        cfg,
        source: "from machine.toml",
    };
    if picks::read(pool.dir()).is_none() {
        return Err(Refusal::Failed(format!(
            "the lane script of {} does not let its queue be ordered",
            pool.cfg.name
        )));
    }
    pool.set_next(worktrees).map_err(Refusal::Failed)?;
    Ok(match worktrees.len() {
        0 => "nothing is picked to build next".to_string(),
        1 => "1 worktree is picked to build next".to_string(),
        n => format!("{n} worktrees are picked to build next"),
    })
}

/// Takes `worktree` out of the picks of the slots pool `cfg`, if it is one.
fn drop_pick(cfg: &PoolConfig, worktree: &str) -> Result<(), String> {
    let pool = Pool {
        cfg: cfg.clone(),
        source: "from machine.toml",
    };
    pool.drop_pick(worktree)
}

/// Replaces this process with `command`, returning only when it could not be started.
fn exec(command: &[String]) -> i32 {
    let err = Command::new(&command[0]).args(&command[1..]).exec();
    say(&format!("cannot run {}: {err}", command[0]));
    start_failure(&err)
}

/// The shell's exit code for a command it could not start.
fn start_failure(err: &io::Error) -> i32 {
    if err.kind() == io::ErrorKind::NotFound {
        127
    } else {
        126
    }
}

/// A label kept to one line, since each field of a pool file is a line.
fn one_line(text: &str) -> String {
    text.replace(['\n', '\r'], " ")
}
