//! `pullman-lane status` and `pullman-lane reprioritize`.

use std::fs;
use std::process;

use crate::machine::lane::{
    EXIT_FAILED, EXIT_USAGE, Pool, USAGE, declared_pools, epoch, find_pool, lock, say,
};
use crate::machine::slots::{self, TICKET_VERSION};
use crate::machine::{pid_alive, read_lines};

const HISTORY_LINES: usize = 40;
// Field 4 of a ticket, the one line `reprioritize` rewrites.
const PRIORITY_LINE: usize = 3;

/// Prints each pool's lanes and queue, or the tail of one pool's log.
pub(super) fn status(args: &[String]) -> i32 {
    let mut name = None;
    let mut history = None;
    let mut args = args.iter().peekable();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--pool" => match args.next() {
                Some(value) => name = Some(value.clone()),
                None => return usage("--pool needs a value"),
            },
            "--history" => {
                let lines = match args.next_if(|a| !a.starts_with("--")) {
                    Some(raw) => match raw.parse() {
                        Ok(n) => n,
                        Err(_) => {
                            return usage(&format!("--history takes a line count (got '{raw}')"));
                        }
                    },
                    None => HISTORY_LINES,
                };
                history = Some(lines);
            }
            other => return usage(&format!("{other} is not an option of status")),
        }
    }
    let pools = match &name {
        Some(name) => find_pool(name, None).map(|p| vec![p]),
        None => declared_pools(),
    };
    let pools = match pools {
        Ok(pools) => pools,
        Err(why) => {
            say(&why);
            return EXIT_USAGE;
        }
    };
    if pools.is_empty() {
        println!("machine.toml declares no lane pools. Name one with --pool.");
    }
    for pool in &pools {
        match history {
            Some(lines) => print_history(pool, lines),
            None => print_pool(pool),
        }
    }
    0
}

fn print_history(pool: &Pool, lines: usize) {
    let Ok(text) = fs::read_to_string(pool.history()) else {
        println!("no history yet at {}", pool.history().display());
        return;
    };
    let all: Vec<&str> = text.lines().collect();
    for line in &all[all.len().saturating_sub(lines)..] {
        println!("{line}");
    }
}

fn print_pool(pool: &Pool) {
    let lanes = slots::read(&pool.cfg);
    let now = epoch();
    let age =
        |since: Option<f64>| since.map_or("-".to_string(), |t| format!("{}s", (now - t) as i64));
    let tail = |path: Option<&str>| {
        path.map_or("-".to_string(), |p| {
            p.rsplit('/').next().unwrap_or(p).to_string()
        })
    };
    println!(
        "pool '{}': {}, {} reserved, in {}",
        pool.cfg.name,
        pool.lanes(),
        pool.cfg.reserve,
        pool.dir().display()
    );
    println!(
        "{:<5} {:<11} {:<8} {:<22} {:<26} label",
        "lane", "pid", "age", "worktree", "branch"
    );
    for slot in &lanes.slots {
        let mut pid = slot.pid.map_or("-".to_string(), |p| p.to_string());
        if slot.alive == Some(false) {
            pid += "(dead)";
        }
        let mut label = slot.label.clone().unwrap_or_else(|| "-".to_string());
        if slot.reserved {
            label += " (reserved lane)";
        }
        println!(
            "{:<5} {:<11} {:<8} {:<22} {:<26} {label}",
            slot.n,
            pid,
            age(slot.since),
            tail(slot.worktree.as_deref()),
            slot.branch.as_deref().unwrap_or("-"),
        );
    }
    if lanes.waiters.is_empty() {
        println!("\nwaiting: none\n");
        return;
    }
    println!("\nwaiting:");
    println!(
        "{:<4} {:<11} {:<10} {:<8} {:<22} {:<26} label",
        "pos", "pid", "priority", "age", "worktree", "branch"
    );
    for w in &lanes.waiters {
        let pos = w.rank.map_or("-".to_string(), |r| r.to_string());
        let pid = if w.alive {
            w.pid.to_string()
        } else {
            format!("{}(dead)", w.pid)
        };
        println!(
            "{:<4} {:<11} {:<10} {:<8} {:<22} {:<26} {}",
            pos,
            pid,
            w.priority,
            age(w.arrival),
            tail(w.worktree.as_deref()),
            w.branch.as_deref().unwrap_or("-"),
            w.label.as_deref().unwrap_or("-")
        );
    }
    println!();
}

/// Moves a queued run to another priority by rewriting the one line of its ticket every
/// waiter ranks it from. The arrival must match, so a reused pid is never moved.
pub(super) fn reprioritize(args: &[String]) -> i32 {
    let (mut name, mut pid, mut arrival, mut priority) = (None, None, None, None);
    let mut args = args.iter();
    while let Some(arg) = args.next() {
        let Some(value) = args.next() else {
            return usage(&format!("{arg} needs a value"));
        };
        match arg.as_str() {
            "--pool" => name = Some(value.clone()),
            "--pid" => pid = Some(value.clone()),
            "--arrival" => arrival = Some(value.clone()),
            "--priority" => priority = Some(value.clone()),
            other => return usage(&format!("{other} is not an option of reprioritize")),
        }
    }
    let Some(name) = name else {
        return usage("reprioritize needs --pool");
    };
    let pool = match find_pool(&name, None) {
        Ok(pool) => pool,
        Err(why) => {
            say(&why);
            return EXIT_USAGE;
        }
    };
    let moved = move_waiter(
        &pool,
        &pid.unwrap_or_default(),
        &arrival.unwrap_or_default(),
        priority.as_deref().unwrap_or(""),
    );
    match moved {
        Ok(said) => {
            say(&said);
            0
        }
        Err(Refused { code, why }) if code == EXIT_USAGE => usage(&why),
        Err(Refused { code, why }) => {
            say(&why);
            code
        }
    }
}

/// Why a waiter was not moved, with the exit code `reprioritize` gives for it.
pub(super) struct Refused {
    pub(super) code: i32,
    pub(super) why: String,
}

impl Refused {
    fn new(code: i32, why: String) -> Self {
        Self { code, why }
    }
}

/// Moves waiter `pid` of `pool` to `priority`, `high` or `normal`, and returns what it did.
/// `arrival` must be the ticket's own, so a reused pid is never moved.
pub(super) fn move_waiter(
    pool: &Pool,
    pid: &str,
    arrival: &str,
    priority: &str,
) -> Result<String, Refused> {
    if pid.is_empty() || pid.len() > 7 || !pid.bytes().all(|b| b.is_ascii_digit()) {
        return Err(Refused::new(
            EXIT_USAGE,
            format!("--pid must be a pid (got '{pid}')"),
        ));
    }
    if arrival.is_empty() || !arrival.bytes().all(|b| b.is_ascii_digit()) {
        return Err(Refused::new(
            EXIT_USAGE,
            format!("--arrival must be the ticket's arrival epoch (got '{arrival}')"),
        ));
    }
    let wanted: u8 = match priority {
        "high" => 1,
        "normal" => 0,
        "trunk-red" => {
            return Err(Refused::new(
                EXIT_USAGE,
                "trunk-red is set by the waiter itself, never by hand".to_string(),
            ));
        }
        other => {
            return Err(Refused::new(
                EXIT_USAGE,
                format!("--priority must be high or normal (got '{other}')"),
            ));
        }
    };
    let pid: u32 = pid.parse().unwrap_or(0);
    let _held =
        lock::acquire(pool.dir(), lock::WAIT_MAX).map_err(|why| Refused::new(EXIT_FAILED, why))?;
    let from = rewrite(pool, pid, arrival, wanted).map_err(|why| Refused::new(1, why))?;
    let to = ["normal", "high"][usize::from(wanted)];
    pool.note(&format!(
        "reprioritize pid={pid} from={from} to={to} by={}",
        process::id()
    ));
    Ok(format!("pid {pid} reprioritized from {from} to {to}"))
}

/// Rewrites `pid`'s ticket to `wanted` under the lock. Returns the priority it had.
fn rewrite(pool: &Pool, pid: u32, arrival: &str, wanted: u8) -> Result<&'static str, String> {
    pool.reap();
    let alive = pid_alive(Some(i64::from(pid))) == Some(true);
    if !alive {
        return Err(format!("pid {pid} is no longer running"));
    }
    let ticket = pool.ticket(pid);
    let Some(lines) = read_lines(&ticket, 10) else {
        return Err(match pool.held_by(pid) {
            Some(lane) => format!("pid {pid} already holds lane {lane}, nothing to reprioritize"),
            None => format!("pid {pid} is not waiting"),
        });
    };
    if lines[1] != arrival {
        return Err(format!(
            "pid {pid} joined the queue at {}, not {arrival}, so it is not the waiter this call named",
            lines[1]
        ));
    }
    if lines[7] != format!("v={TICKET_VERSION}") {
        return Err(format!(
            "pid {pid} runs an older lane runner and cannot be reprioritized safely"
        ));
    }
    let from = match lines[PRIORITY_LINE].as_str() {
        "2" => {
            return Err(format!(
                "pid {pid} is trunk-red work, whose priority is never changed by hand"
            ));
        }
        "1" => "high",
        _ => "normal",
    };
    let raw =
        fs::read_to_string(&ticket).map_err(|e| format!("cannot read pid {pid}'s ticket: {e}"))?;
    let mut rewritten: Vec<String> = raw.lines().map(str::to_string).collect();
    rewritten[PRIORITY_LINE] = wanted.to_string();
    // Not under `wait-*`, or a scratch file left by a kill would rank as a second ticket.
    let scratch = pool
        .dir()
        .join(format!(".reprioritize-{pid}.{}", process::id()));
    let body = rewritten.join("\n") + "\n";
    let written = fs::write(&scratch, body).is_ok();
    // Checked again just before the rename, so a waiter that left is not written back.
    if !written || !ticket.exists() || fs::rename(&scratch, &ticket).is_err() {
        let _ = fs::remove_file(&scratch);
        return Err(format!(
            "pid {pid} left the queue before its ticket could be rewritten"
        ));
    }
    let still_waiting =
        pid_alive(Some(i64::from(pid))) == Some(true) && pool.held_by(pid).is_none();
    if !still_waiting {
        let _ = fs::remove_file(&ticket);
        return Err(format!(
            "pid {pid} stopped waiting while its ticket was being rewritten, so the ticket was dropped"
        ));
    }
    Ok(from)
}

fn usage(why: &str) -> i32 {
    say(&format!("{why}\n{USAGE}"));
    EXIT_USAGE
}
