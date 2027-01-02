//! A lane pool: who holds a lane, who is queued behind it, and its log.
//!
//! The files are read without the lane script's lock, so the host never blocks a build.
//! Every parse tolerates a half-written file, and an unreadable lane shows as held, never free.

use std::cmp::Ordering;
use std::collections::HashMap;
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use serde::Serialize;
use serde_json::{Value, json};

use crate::machine::config::PoolConfig;
use crate::machine::picks;
use crate::machine::{as_float, as_int, files_with_prefix, pid_alive, read_lines};

/// How long a lane reading lasts, and a log reading.
pub(super) const LANES_TTL: f64 = 1.0;
pub(super) const HISTORY_TTL: f64 = 5.0;

// `slot-N`: pid, epoch, label, worktree root, branch.
const SLOT_FIELDS: usize = 5;
// `wait-PID`: pid, arrival epoch, label, priority, worktree root, branch, the cap the
// waiter sees, `v=2` when it re-reads its priority, the epoch it ranks from,
// `supersede` when a newer run of the same work may replace it, then `picks` when it
// ranks by the pool's picks.
const TICKET_FIELDS: usize = 11;
pub(super) const TICKET_VERSION: u8 = 2;
pub(super) const SUPERSEDE_MARK: &str = "supersede";
pub(super) const PICKS_MARK: &str = "picks";
/// The label of a lane a board holds to lower the number of lanes. Nothing runs in it.
pub(super) const HOLD_LABEL: &str = "board: lane cap";

// The widest slowest-to-fastest ratio a median still summarises. A cold and a warm
// build fit inside it. A wider spread means one label covers different kinds of work.
const TYPICAL_MAX_SPREAD: i64 = 4;
const TYPICAL_MIN_SAMPLES: usize = 2;

#[derive(Clone, Serialize)]
pub(super) struct Slot {
    pub(super) n: i64,
    pub(super) occupied: bool,
    pub(super) pid: Option<i64>,
    pub(super) since: Option<f64>,
    pub(super) label: Option<String>,
    pub(super) worktree: Option<String>,
    pub(super) branch: Option<String>,
    pub(super) alive: Option<bool>,
    pub(super) reserved: bool,
    malformed: Option<String>,
    pub(super) held: bool,
}

#[derive(Serialize)]
pub(super) struct Waiter {
    pub(super) pid: i64,
    pub(super) arrival: Option<f64>,
    pub(super) rank_arrival: Option<f64>,
    pub(super) label: Option<String>,
    pub(super) priority: &'static str,
    pub(super) worktree: Option<String>,
    pub(super) branch: Option<String>,
    pub(super) cap: Option<i64>,
    pub(super) alive: bool,
    pub(super) format_version: u8,
    pub(super) rank: Option<usize>,
    pub(super) malformed: Option<String>,
    pub(super) cap_note: Option<String>,
    pub(super) deadline: Option<f64>,
    #[serde(skip)]
    pub(super) supersede: bool,
    /// Whether the waiter ranks by the pool's picks. A pick of one that does not is ignored,
    /// or it and the others could each wait for the other while a lane stands free.
    pub(super) picks: bool,
    /// The place of the waiter's worktree among the picks, from 0.
    #[serde(skip)]
    pub(super) pick: Option<usize>,
}

/// What the queue sorts by, smallest first: trunk-red before everything, then the picks in
/// their order, then priority, the epoch ranked from and the pid.
type Turn = (bool, usize, u8, f64, i64);

pub(super) fn turn(priority_rank: u8, pick: Option<usize>, rank_epoch: f64, pid: i64) -> Turn {
    (
        priority_rank != 0,
        pick.unwrap_or(usize::MAX),
        priority_rank,
        rank_epoch,
        pid,
    )
}

impl Waiter {
    pub(super) fn new(pid: i64, alive: bool) -> Self {
        Self {
            pid,
            arrival: None,
            rank_arrival: None,
            label: None,
            priority: "unknown",
            worktree: None,
            branch: None,
            cap: None,
            alive,
            format_version: 1,
            rank: None,
            malformed: None,
            cap_note: None,
            deadline: None,
            supersede: false,
            picks: false,
            pick: None,
        }
    }

    pub(super) fn turn(&self) -> Turn {
        let epoch = self.rank_arrival.unwrap_or(0.0);
        turn(priority_rank(self.priority), self.pick, epoch, self.pid)
    }
}

/// One pool as a lanes panel shows it. A further pool also carries its name and typical holds.
#[derive(Serialize)]
pub(super) struct Lanes {
    dir: PathBuf,
    exists: bool,
    total: i64,
    reserve: i64,
    long_hold_seconds: f64,
    pub(super) slots: Vec<Slot>,
    pub(super) waiters: Vec<Waiter>,
    /// The worktrees picked to build next, or None when the queue cannot be ordered.
    pub(super) next: Option<Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub(super) typical: Option<Value>,
}

pub(super) fn read(cfg: &PoolConfig) -> Lanes {
    let next = picks::read(&cfg.dir);
    Lanes {
        dir: cfg.dir.clone(),
        exists: cfg.dir.is_dir(),
        total: cfg.total,
        reserve: cfg.reserve,
        long_hold_seconds: cfg.long_hold_seconds,
        slots: (1..=cfg.total).map(|n| slot(cfg, n)).collect(),
        waiters: waiters(cfg, next.as_deref().unwrap_or_default()),
        next,
        name: None,
        typical: None,
    }
}

fn slot(cfg: &PoolConfig, n: i64) -> Slot {
    let mut slot = Slot {
        n,
        occupied: false,
        pid: None,
        since: None,
        label: None,
        worktree: None,
        branch: None,
        alive: None,
        reserved: n > cfg.total - cfg.reserve,
        malformed: None,
        held: false,
    };
    let path = cfg.dir.join(format!("slot-{n}"));
    if !path.exists() {
        return slot;
    }
    slot.occupied = true;
    let Some(lines) = read_lines(&path, SLOT_FIELDS) else {
        slot.malformed = Some("the lane file could not be read".to_string());
        return slot;
    };
    slot.pid = as_int(&lines[0]);
    slot.since = as_float(&lines[1]);
    slot.malformed = if slot.pid.is_none() {
        Some("the lane is held but its holder pid is unreadable".to_string())
    } else if slot.since.is_none() {
        Some("the lane is held but its start time is unreadable".to_string())
    } else {
        None
    };
    slot.alive = pid_alive(slot.pid);
    slot.held = lines[2].starts_with(HOLD_LABEL);
    slot.label = some(&lines[2]);
    slot.worktree = some(&lines[3]);
    slot.branch = some(&lines[4]);
    slot
}

/// Stored as a rank (2, 1, 0) or a word. Anything else reads as `unknown`.
fn priority_name(raw: &str) -> &'static str {
    match raw {
        "2" | "trunk-red" => "trunk-red",
        "1" | "high" => "high",
        "0" | "normal" => "normal",
        _ => "unknown",
    }
}

/// The admission order of a priority. An unknown one ranks as normal, as the lane script does.
pub(super) fn priority_rank(name: &str) -> u8 {
    match name {
        "trunk-red" => 0,
        "high" => 1,
        _ => 2,
    }
}

fn waiter(cfg: &PoolConfig, path: &Path) -> Option<Waiter> {
    let name = path.file_name()?.to_string_lossy();
    let pid = as_int(name.strip_prefix("wait-")?)?;
    let mut w = Waiter::new(pid, pid_alive(Some(pid)) == Some(true));
    let Some(lines) = read_lines(path, TICKET_FIELDS) else {
        w.malformed = Some("the ticket could not be read".to_string());
        return Some(w);
    };
    let mut notes = Vec::new();
    w.arrival = as_float(&lines[1]);
    if w.arrival.is_none() {
        notes.push("no arrival time".to_string());
    }
    w.rank_arrival = as_float(&lines[8]).or(w.arrival);
    w.priority = priority_name(&lines[3]);
    if w.priority == "unknown" {
        notes.push(format!("unrecognised priority '{}'", lines[3]));
    }
    w.cap = as_int(&lines[6]);
    w.cap_note = cap_note(cfg, w.cap);
    w.format_version = format_version(&lines[7]);
    w.supersede = lines[9] == SUPERSEDE_MARK;
    w.picks = lines[10] == PICKS_MARK;
    w.malformed = (!notes.is_empty()).then(|| notes.join(", "));
    w.label = some(&lines[2]);
    w.worktree = some(&lines[4]);
    w.branch = some(&lines[5]);
    Some(w)
}

/// The format a ticket's marker names. A ticket without one is the first format.
fn format_version(marker: &str) -> u8 {
    marker
        .strip_prefix("v=")
        .and_then(|v| v.parse().ok())
        .unwrap_or(1)
}

/// Why a waiter queues while lanes are free: its lane script worked out a smaller cap,
/// so it cannot see the lanes above it. The ticket cannot show why, so only the cap is said.
fn cap_note(cfg: &PoolConfig, cap: Option<i64>) -> Option<String> {
    let usable = (cfg.total - cfg.reserve).max(1);
    let cap = cap.filter(|&c| c < usable)?;
    Some(format!(
        "sees only {cap} of {} lanes (its own cap)",
        cfg.total
    ))
}

/// The queue in admission order, see `turn`. A dead waiter holds no place.
fn waiters(cfg: &PoolConfig, next: &[String]) -> Vec<Waiter> {
    let mut found: Vec<Waiter> = files_with_prefix(&cfg.dir, "wait-")
        .iter()
        .filter_map(|p| waiter(cfg, p))
        .collect();
    for w in found.iter_mut().filter(|w| w.picks) {
        w.pick = next.iter().position(|p| w.worktree.as_ref() == Some(p));
    }
    let mut order: Vec<&Waiter> = found
        .iter()
        .filter(|w| w.alive && w.arrival.is_some())
        .collect();
    order.sort_by(|a, b| a.turn().partial_cmp(&b.turn()).unwrap_or(Ordering::Equal));
    let ranks: HashMap<i64, usize> = order
        .iter()
        .enumerate()
        .map(|(i, w)| (w.pid, i + 1))
        .collect();
    for w in &mut found {
        w.rank = ranks.get(&w.pid).copied();
    }
    found.sort_by(|a, b| {
        a.rank
            .is_none()
            .cmp(&b.rank.is_none())
            .then(a.rank.unwrap_or(0).cmp(&b.rank.unwrap_or(0)))
            .then(cmp_f64(a.arrival.or(Some(0.0)), b.arrival.or(Some(0.0))))
            .then(a.pid.cmp(&b.pid))
    });
    found
}

pub(super) fn cmp_f64(a: Option<f64>, b: Option<f64>) -> Ordering {
    a.partial_cmp(&b).unwrap_or(Ordering::Equal)
}

fn some(text: &str) -> Option<String> {
    (!text.is_empty()).then(|| text.to_string())
}

/// The log reduced to what the page draws: each label's typical hold.
pub(super) struct HistoryReading {
    path: PathBuf,
    present: bool,
    // Newest first.
    events: Vec<Event>,
}

struct Event {
    event: String,
    label: Option<String>,
    hold: Option<i64>,
}

/// Reads the last `limit` lines of the pool's `history.log`.
pub(super) fn read_history(dir: &Path, limit: usize) -> Result<HistoryReading, String> {
    let path = dir.join("history.log");
    let raw = match fs::read(&path) {
        Ok(raw) => raw,
        Err(e) if e.kind() == ErrorKind::NotFound => {
            return Ok(HistoryReading {
                path,
                present: false,
                events: Vec::new(),
            });
        }
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let text = String::from_utf8_lossy(&raw);
    let lines: Vec<&str> = text.lines().collect();
    let tail = &lines[lines.len().saturating_sub(limit)..];
    let mut events: Vec<Event> = tail.iter().filter_map(|l| parse_history_line(l)).collect();
    events.reverse();
    Ok(HistoryReading {
        path,
        present: true,
        events,
    })
}

/// Returns the history panel's data for `samples` recent holds of each label.
pub(super) fn history_data(reading: Option<&HistoryReading>, samples: usize) -> Value {
    let events = reading.map_or(&[][..], |r| &r.events[..]);
    json!({
        "path": reading.map(|r| &r.path),
        "exists": reading.is_some_and(|r| r.present),
        "events_read": events.len(),
        "samples": samples,
        "typical": typical_holds(events, samples),
    })
}

/// Parses `2026-07-25T14:32:10 release pid=1 slot=2 hold=40s label=x branch=y`, or None.
/// The log is appended without a lock, so a torn line is expected and dropped.
fn parse_history_line(line: &str) -> Option<Event> {
    let parts: Vec<&str> = line.split_whitespace().collect();
    if parts.len() < 2 || !is_stamp(parts[0]) {
        return None;
    }
    let mut tokens = &parts[2..];
    let mut label = None;
    // A label may hold spaces. It runs to the end of the line, or to a `branch=` after it.
    if let Some(at) = tokens.iter().position(|t| t.starts_with("label=")) {
        let tail = tokens[at..].join(" ");
        let tail = &tail["label=".len()..];
        let text = tail.rsplit_once(" branch=").map_or(tail, |(l, _)| l);
        label = (!text.is_empty()).then(|| text.to_string());
        tokens = &tokens[..at];
    }
    let mut hold = None;
    for token in tokens {
        if let Some(value) = token.strip_prefix("hold=") {
            let digits = value.strip_suffix('s').unwrap_or(value);
            // `hold=?s` has no recorded start and stays unknown.
            hold = (!digits.is_empty() && digits.bytes().all(|b| b.is_ascii_digit()))
                .then(|| digits.parse().ok())
                .flatten();
        }
    }
    Some(Event {
        event: parts[1].to_string(),
        label,
        hold,
    })
}

/// Whether `text` is a `%Y-%m-%dT%H:%M:%S` time.
fn is_stamp(text: &str) -> bool {
    let Some((date, time)) = text.split_once('T') else {
        return false;
    };
    let numbers = |part: &str, sep: char| -> Option<Vec<u32>> {
        part.split(sep)
            .map(|n| {
                (!n.is_empty() && n.bytes().all(|b| b.is_ascii_digit())).then(|| n.parse().ok())?
            })
            .collect()
    };
    match (numbers(date, '-').as_deref(), numbers(time, ':').as_deref()) {
        (Some(&[_, month, day]), Some(&[h, m, s])) => {
            (1..=12).contains(&month) && (1..=31).contains(&day) && h < 24 && m < 60 && s < 62
        }
        _ => false,
    }
}

/// The median and range of each label's recent holds, from `release` events, newest first.
/// Failed builds count too, since the log does not record the outcome.
fn typical_holds(events: &[Event], sample: usize) -> Value {
    let mut recent: Vec<(&str, Vec<i64>)> = Vec::new();
    for event in events {
        let (Some(label), Some(hold)) = (event.label.as_deref(), event.hold) else {
            continue;
        };
        if event.event != "release" || hold <= 0 {
            continue;
        }
        let at = match recent.iter().position(|(l, _)| *l == label) {
            Some(at) => at,
            None => {
                recent.push((label, Vec::new()));
                recent.len() - 1
            }
        };
        if recent[at].1.len() < sample {
            recent[at].1.push(hold);
        }
    }
    let typical: serde_json::Map<String, Value> = recent
        .into_iter()
        .filter(|(_, holds)| holds.len() >= TYPICAL_MIN_SAMPLES)
        .map(|(label, holds)| (label.to_string(), typical(holds)))
        .collect();
    Value::Object(typical)
}

fn typical(mut holds: Vec<i64>) -> Value {
    let (low, high) = (holds.iter().min().copied(), holds.iter().max().copied());
    let (low, high) = (low.unwrap_or(0), high.unwrap_or(0));
    let count = holds.len();
    holds.sort_unstable();
    let middle = count / 2;
    let median = if count % 2 == 1 {
        holds[middle] as f64
    } else {
        (holds[middle - 1] + holds[middle]) as f64 / 2.0
    };
    json!({
        "median": median.round_ties_even() as i64,
        "low": low,
        "high": high,
        "count": count,
        "broad": high > low * TYPICAL_MAX_SPREAD,
    })
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::process;

    use super::*;

    fn pool(dir: &Path, total: i64, reserve: i64) -> PoolConfig {
        PoolConfig {
            reserve,
            ..PoolConfig::slots("build".to_string(), dir.to_path_buf(), total)
        }
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = env::temp_dir().join(format!("pullman-slots-{name}-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn lanes_read_as_free_held_or_unreadable() {
        let dir = scratch("lanes");
        let me = process::id();
        fs::write(
            dir.join("slot-1"),
            format!("{me}\n100\nbuild app\n/w/feat\nfeat\n"),
        )
        .unwrap();
        fs::write(dir.join("slot-2"), "x\n").unwrap();
        fs::write(dir.join("slot-3"), format!("{me}\n100\n{HOLD_LABEL} 2\n")).unwrap();
        let lanes = read(&pool(&dir, 4, 1));
        let s = &lanes.slots;
        assert_eq!(
            (s[0].pid, s[0].alive, s[0].label.as_deref()),
            (Some(i64::from(me)), Some(true), Some("build app"))
        );
        assert_eq!(s[0].branch.as_deref(), Some("feat"));
        assert!(
            s[1].occupied
                && s[1]
                    .malformed
                    .as_deref()
                    .unwrap()
                    .contains("pid is unreadable")
        );
        assert!(s[2].held && !s[0].held);
        assert!(!s[3].occupied && s[3].reserved && !s[2].reserved);
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_pick_counts_only_for_a_waiter_that_ranks_by_it() {
        let dir = scratch("picks");
        let me = i64::from(process::id());
        for (pid, worktree, extra) in [(1, "/w/old", "\n"), (me, "/w/new", "\npicks\n")] {
            let ticket = format!("{pid}\n{pid}\nbuild\n0\n{worktree}\nb\n3\nv=2\n{pid}\n{extra}");
            fs::write(dir.join(format!("wait-{pid}")), ticket).unwrap();
        }
        let order = || {
            let lanes = read(&pool(&dir, 4, 1));
            let pids: Vec<i64> = lanes.waiters.iter().map(|w| w.pid).collect();
            (lanes.next.map(|n| n.len()), pids)
        };
        assert_eq!(order(), (None, vec![1, me]), "no file, so arrival decides");
        let picked = ["/w/old", "/w/new"].map(str::to_string);
        fs::write(picks::path(&dir), picks::lines(&picked).join("\n")).unwrap();
        assert_eq!(order(), (Some(2), vec![me, 1]));
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn waiters_rank_by_priority_then_arrival_and_the_dead_get_no_rank() {
        let dir = scratch("queue");
        let me = process::id();
        let ticket = |pid: i64, arrival: &str, prio: &str, cap: &str, extra: &str| {
            fs::write(
                dir.join(format!("wait-{pid}")),
                format!("{pid}\n{arrival}\nlabel {pid}\n{prio}\n/w\nb\n{cap}\nv=2\n{extra}"),
            )
            .unwrap();
        };
        ticket(i64::from(me), "200", "0", "3", "");
        ticket(1, "300", "1", "1", "290\nsupersede\n");
        ticket(2_000_000_000, "100", "2", "3", "");
        let found = waiters(&pool(&dir, 4, 1), &[]);
        let order: Vec<_> = found.iter().map(|w| (w.pid, w.rank, w.priority)).collect();
        assert_eq!(
            order,
            [
                (1, Some(1), "high"),
                (i64::from(me), Some(2), "normal"),
                (2_000_000_000, None, "trunk-red")
            ]
        );
        assert_eq!(
            found[0].cap_note.as_deref(),
            Some("sees only 1 of 4 lanes (its own cap)")
        );
        assert_eq!(found[1].cap_note, None);
        assert_eq!(found[0].format_version, 2);
        assert_eq!(found[0].rank_arrival, Some(290.0));
        assert!(found[0].supersede && !found[1].supersede);
        assert_eq!(
            ["v=2", "", "v=3", "x"].map(format_version),
            [2, 1, 3, 1],
            "a marker names its format, and a missing one is the first"
        );
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_label_with_spaces_runs_to_the_branch() {
        let e = parse_history_line(
            "2026-07-25T14:32:10 release pid=1 hold=40s label=ios test all branch=feat/x",
        )
        .unwrap();
        assert_eq!(
            (e.event.as_str(), e.label.as_deref(), e.hold),
            ("release", Some("ios test all"), Some(40))
        );
        let e = parse_history_line("2026-07-25T14:32:10 release hold=?s label=x").unwrap();
        assert_eq!(e.hold, None);
        assert!(parse_history_line("2026-07-25T14:3").is_none());
        assert!(parse_history_line("2026-13-25T14:32:10 release").is_none());
        assert!(parse_history_line("release").is_none());
    }

    #[test]
    fn typical_holds_need_two_recent_samples_and_flag_a_broad_spread() {
        let dir = scratch("history");
        let lines: String = [
            "2026-07-25T10:00:00 release hold=10s label=old",
            "2026-07-25T10:00:01 release hold=100s label=app",
            "2026-07-25T10:00:02 release hold=50s label=app",
            "2026-07-25T10:00:03 acquire hold=7s label=app",
            "2026-07-25T10:00:04 release hold=60s label=app",
            "2026-07-25T10:00:05 release hold=5s label=wide",
            "2026-07-25T10:00:06 release hold=50s label=wide",
            "torn line",
        ]
        .map(|l| format!("{l}\n"))
        .concat();
        fs::write(dir.join("history.log"), lines).unwrap();
        let reading = read_history(&dir, 7).unwrap();
        let data = history_data(Some(&reading), 2);
        assert_eq!(data["events_read"], 6);
        assert_eq!(
            data["typical"]["app"],
            json!({"median": 55, "low": 50, "high": 60, "count": 2, "broad": false})
        );
        assert_eq!(data["typical"]["wide"]["broad"], true);
        assert!(data["typical"].get("old").is_none());
        let missing = read_history(&dir.join("nope"), 7).unwrap();
        assert_eq!(history_data(Some(&missing), 8)["exists"], false);
        fs::remove_dir_all(&dir).unwrap();
    }
}
