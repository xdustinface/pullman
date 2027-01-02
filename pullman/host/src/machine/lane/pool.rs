//! A pool's files as the runner writes them: lanes, tickets and the log, and the queue's order.
//!
//! Every write that changes a lane or a ticket happens under the pool's lock. Readers take no
//! lock, so a file is written whole under a scratch name and then renamed into place.

use std::fs::{self, OpenOptions};
use std::io::{self, Write};
use std::path::{Path, PathBuf};
use std::process;

use crate::machine::lane::stop::sweep_markers;
use crate::machine::lane::{Pool, lock, stamp};
use crate::machine::platform::process_start;
use crate::machine::slots::{self, Lanes, TICKET_VERSION, Waiter, priority_rank, turn};
use crate::machine::{files_with_prefix, picks, pid_alive, read_lines};

// The log is trimmed to its newest lines once it passes the most it may hold.
const HISTORY_MAX_LINES: usize = 20000;
const HISTORY_KEEP_LINES: usize = 10000;
// The scratch name a file is written under before its rename, outside `slot-*` and `wait-*`.
pub(super) const PUBLISH_PREFIX: &str = ".publish-";

impl Pool {
    pub(super) fn dir(&self) -> &Path {
        &self.cfg.dir
    }

    pub(super) fn slot(&self, n: i64) -> PathBuf {
        self.dir().join(format!("slot-{n}"))
    }

    pub(super) fn ticket(&self, pid: u32) -> PathBuf {
        self.dir().join(format!("wait-{pid}"))
    }

    /// Writes `lines` to `dest` in one rename, so no reader sees it half written.
    pub(super) fn publish(&self, dest: &Path, lines: &[String]) -> io::Result<()> {
        let scratch = self
            .dir()
            .join(format!("{PUBLISH_PREFIX}{}", process::id()));
        let body: String = lines.iter().map(|l| format!("{l}\n")).collect();
        fs::write(&scratch, body)?;
        fs::rename(&scratch, dest).inspect_err(|_| {
            let _ = fs::remove_file(&scratch);
        })
    }

    /// Replaces the pool's picks with `worktrees`, in order.
    pub(super) fn set_next(&self, worktrees: &[String]) -> Result<(), String> {
        let _held = lock::acquire(self.dir(), lock::WAIT_MAX)?;
        self.publish_picks(worktrees)
    }

    /// Takes `worktree` out of the picks, if it is one.
    pub(super) fn drop_pick(&self, worktree: &str) -> Result<(), String> {
        let _held = lock::acquire(self.dir(), lock::WAIT_MAX)?;
        let mut next = picks::read(self.dir()).unwrap_or_default();
        let picked = next.len();
        next.retain(|w| w != worktree);
        if next.len() == picked {
            return Ok(());
        }
        self.publish_picks(&next)
    }

    fn publish_picks(&self, worktrees: &[String]) -> Result<(), String> {
        self.publish(&picks::path(self.dir()), &picks::lines(worktrees))
            .map_err(|e| format!("cannot write what {} builds next: {e}", self.cfg.name))
    }

    /// Keeps the pick of `worktree` from going idle while it queues. Runs under the lock.
    pub(super) fn renew_pick(&self, worktree: &str) {
        if let Some(lines) = picks::renewed(self.dir(), worktree) {
            let _ = self.publish(&picks::path(self.dir()), &lines);
        }
    }

    /// Appends one event to `history.log`. One short line is one write, so it takes no lock.
    pub(super) fn note(&self, event: &str) {
        let line = format!("{} {event}\n", stamp());
        if let Ok(mut log) = OpenOptions::new()
            .create(true)
            .append(true)
            .open(self.history())
        {
            let _ = log.write_all(line.as_bytes());
        }
    }

    pub(super) fn history(&self) -> PathBuf {
        self.dir().join("history.log")
    }

    /// Keeps the log bounded. Runs under the lock, since it rewrites the file.
    pub(super) fn trim_history(&self) {
        let Ok(text) = fs::read_to_string(self.history()) else {
            return;
        };
        let lines: Vec<&str> = text.lines().collect();
        if lines.len() <= HISTORY_MAX_LINES {
            return;
        }
        let kept = lines[lines.len() - HISTORY_KEEP_LINES..].join("\n") + "\n";
        let scratch = self.dir().join("history.log.tmp");
        if fs::write(&scratch, kept).is_err() || fs::rename(&scratch, self.history()).is_err() {
            let _ = fs::remove_file(&scratch);
        }
    }

    /// Removes what dead processes left: their lanes, their tickets, the requests to stop them
    /// and their scratch files.
    /// A lane is never taken by age. Runs under the lock.
    pub(super) fn reap(&self) {
        for path in files_with_prefix(self.dir(), "slot-") {
            let lines = read_lines(&path, 2).unwrap_or_default();
            let owner = lines.first().and_then(|l| l.parse().ok());
            let since = lines.get(1).and_then(|l| l.parse().ok());
            if !holder_alive(owner, since) {
                let _ = fs::remove_file(&path);
            }
        }
        for path in files_with_prefix(self.dir(), "wait-") {
            let owner = read_lines(&path, 1).and_then(|l| l[0].parse().ok());
            if pid_alive(owner) != Some(true) {
                let _ = fs::remove_file(&path);
            }
        }
        sweep_markers(self.dir());
        for path in files_with_prefix(self.dir(), PUBLISH_PREFIX) {
            let name = path.file_name().unwrap_or_default().to_string_lossy();
            let owner = name[PUBLISH_PREFIX.len()..].parse().ok();
            if owner.is_some() && pid_alive(owner) != Some(true) {
                let _ = fs::remove_file(&path);
            }
        }
    }

    /// The pool's lanes and queue. Refuses a ticket in a format newer than this runner reads,
    /// since ranking from fields it does not know could break the order every waiter shares.
    pub(super) fn read(&self) -> Result<Lanes, String> {
        let lanes = slots::read(&self.cfg);
        if let Some(w) = lanes
            .waiters
            .iter()
            .find(|w| w.format_version > TICKET_VERSION)
        {
            return Err(format!(
                "{} is written in format v={}, which this pullman-lane does not read. \
                 Build pullman-lane from a newer Pullman",
                self.ticket(u32::try_from(w.pid).unwrap_or(0)).display(),
                w.format_version
            ));
        }
        Ok(lanes)
    }

    /// Whether lane `n` has no lane file.
    pub(super) fn free(&self, n: i64) -> bool {
        !self.slot(n).exists()
    }

    /// The lane `pid` holds, if any.
    pub(super) fn held_by(&self, pid: u32) -> Option<i64> {
        files_with_prefix(self.dir(), "slot-")
            .iter()
            .find_map(|path| {
                let owner = read_lines(path, 1)?;
                let name = path.file_name()?.to_string_lossy();
                (owner[0] == pid.to_string())
                    .then(|| name.strip_prefix("slot-")?.parse().ok())
                    .flatten()
            })
    }
}

/// Whether a lane's holder still runs. A live process that started after the lane was taken
/// reuses a dead holder's pid, so it is not the holder.
pub(super) fn holder_alive(owner: Option<i64>, since: Option<f64>) -> bool {
    if pid_alive(owner) != Some(true) {
        return false;
    }
    let started = owner.and_then(process_start);
    match (started, since) {
        // The lane's epoch is whole seconds, written after its holder started.
        (Some(started), Some(since)) => started <= since + 1.0,
        _ => true,
    }
}

/// A priority as a ticket stores it: 2 for trunk-red, 1 for high, 0 for normal.
pub(super) fn priority_digit(name: &str) -> u8 {
    2 - priority_rank(name)
}

/// The waiter asking for its place.
pub(super) struct Me {
    pub(super) pid: i64,
    pub(super) priority: u8,
    /// The place of our worktree among the picks, from 0.
    pub(super) pick: Option<usize>,
    pub(super) rank_epoch: f64,
    pub(super) cap: i64,
}

/// Where a waiter stands in the queue.
#[derive(Debug, PartialEq)]
pub(super) struct Place {
    /// One more than the waiters ahead that could claim a lane now. A lane is ours to take
    /// when it is at most the number of free lanes we may use.
    pub(super) rank: usize,
    /// One more than every live waiter ahead, which is the place a person means.
    pub(super) position: usize,
    /// Whether a waiter ahead may use fewer lanes than we may, so we leave it the low ones.
    pub(super) narrower_ahead: bool,
}

/// Places `me` among `waiters` as every waiter does, so all agree on one order, see `turn`. A waiter ahead with no free lane in its own cap
/// is passed over, or an agent would keep a person out of the lanes only a person may use.
pub(super) fn place(me: &Me, waiters: &[Waiter], free_within: impl Fn(i64) -> usize) -> Place {
    let mut place = Place {
        rank: 1,
        position: 1,
        narrower_ahead: false,
    };
    let mine = turn(2 - me.priority.min(2), me.pick, me.rank_epoch, me.pid);
    for w in waiters
        .iter()
        .filter(|w| w.alive && w.pid != me.pid && w.arrival.is_some())
        .filter(|w| w.turn() < mine)
    {
        place.position += 1;
        // An unreadable cap counts the waiter as ours does, so a broken ticket never vanishes.
        let cap = w.cap.filter(|&c| c >= 1).unwrap_or(me.cap);
        if free_within(cap) == 0 {
            continue;
        }
        place.rank += 1;
        place.narrower_ahead |= cap < me.cap;
    }
    place
}

/// The lane to take among lanes 1 to `cap`: the lowest free one, or the highest when a
/// narrower waiter ahead needs the low ones.
pub(super) fn pick(cap: i64, narrower_ahead: bool, free: impl Fn(i64) -> bool) -> Option<i64> {
    if narrower_ahead {
        (1..=cap).rev().find(|&n| free(n))
    } else {
        (1..=cap).find(|&n| free(n))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::machine::lane::epoch;

    fn waiter(pid: i64, priority: &'static str, epoch: f64, cap: Option<i64>) -> Waiter {
        let mut w = Waiter::new(pid, true);
        w.priority = priority;
        w.arrival = Some(epoch);
        w.rank_arrival = Some(epoch);
        w.cap = cap;
        w
    }

    fn me(priority: u8, rank_epoch: f64, cap: i64) -> Me {
        Me {
            pid: 50,
            priority,
            pick: None,
            rank_epoch,
            cap,
        }
    }

    #[test]
    fn the_queue_orders_by_priority_then_epoch_then_pid() {
        let queue = [
            waiter(10, "normal", 100.0, Some(4)),
            waiter(11, "high", 300.0, Some(4)),
            waiter(12, "normal", 200.0, Some(4)),
            waiter(40, "normal", 150.0, Some(4)),
            waiter(60, "normal", 150.0, Some(4)),
        ];
        let any_free = |_| 1;
        // Ahead of a normal at 150 with pid 50: the high one, the earlier normal, pid 40.
        assert_eq!(
            place(&me(0, 150.0, 4), &queue, any_free),
            Place {
                rank: 4,
                position: 4,
                narrower_ahead: false
            }
        );
        assert_eq!(place(&me(1, 150.0, 4), &queue, any_free).position, 1);
        assert_eq!(place(&me(2, 999.0, 4), &queue, any_free).rank, 1);
    }

    #[test]
    fn the_picks_go_first_in_their_order_behind_trunk_red() {
        let mut first = waiter(10, "normal", 900.0, Some(4));
        first.pick = Some(0);
        let mut second = waiter(11, "high", 800.0, Some(4));
        second.pick = Some(1);
        let queue = [
            first,
            second,
            waiter(12, "high", 100.0, Some(4)),
            waiter(13, "trunk-red", 950.0, Some(4)),
        ];
        let at = |priority, pick| {
            let me = Me {
                pick,
                ..me(priority, 500.0, 4)
            };
            place(&me, &queue, |_| 1).position
        };
        assert_eq!(at(0, Some(2)), 4, "a third pick, before the high one");
        assert_eq!(at(0, None), 5);
        assert_eq!(at(1, None), 5, "not picked, and later than the high one");
        assert_eq!(at(2, None), 1);
    }

    #[test]
    fn a_waiter_with_no_free_lane_in_its_cap_is_passed_over_but_still_ahead() {
        let queue = [waiter(10, "normal", 100.0, Some(2))];
        // Lanes 1 and 2 are taken and lanes 3 and 4 are free: the agent ahead cannot claim.
        let free_within = |cap: i64| usize::try_from((cap - 2).max(0)).unwrap();
        let p = place(&me(0, 200.0, 4), &queue, free_within);
        assert_eq!((p.rank, p.position), (1, 2));
        // With lane 2 free it can, and its cap is narrower, so the low lanes are its.
        let p = place(&me(0, 200.0, 4), &queue, |cap: i64| usize::from(cap >= 2));
        assert_eq!((p.rank, p.narrower_ahead), (2, true));
    }

    #[test]
    fn a_dead_waiter_and_ourselves_hold_no_place() {
        let mut dead = waiter(10, "high", 1.0, Some(4));
        dead.alive = false;
        let queue = [dead, waiter(50, "high", 1.0, Some(4))];
        assert_eq!(place(&me(0, 9.0, 4), &queue, |_| 1).position, 1);
    }

    #[test]
    fn a_lane_is_taken_lowest_first_unless_a_narrower_waiter_is_ahead() {
        let free = |n: i64| n != 1;
        assert_eq!(pick(4, false, free), Some(2));
        assert_eq!(pick(4, true, free), Some(4));
        assert_eq!(pick(1, false, free), None);
    }

    #[test]
    fn a_holder_whose_pid_was_reused_is_dead() {
        let me = Some(i64::from(process::id()));
        assert!(holder_alive(me, Some(epoch())));
        assert!(!holder_alive(me, Some(1000.0)));
        assert!(holder_alive(me, None));
        assert!(!holder_alive(Some(i64::from(i32::MAX)), None));
    }

    #[test]
    fn priorities_are_stored_as_digits() {
        assert_eq!(priority_digit("trunk-red"), 2);
        assert_eq!(priority_digit("high"), 1);
        assert_eq!(priority_digit("normal"), 0);
        assert_eq!(priority_digit("unknown"), 0);
    }
}
