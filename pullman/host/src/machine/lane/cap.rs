//! The lane cap: fewer builds at once, by holding a pool's surplus lanes. The host keeps one
//! count per machine pool in `.host/lanes.json` and holds the lanes in its own name.
//!
//! A held lane is an ordinary lane file labelled `board: lane cap N`, so every runner and every
//! copy of a pool's lane script leaves it alone. Builds take the lowest free lane and the top
//! `reserve` lanes are the operator's, so holds go from the top of the agent range down.

use std::collections::BTreeMap;
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::process;
use std::sync::{Mutex, MutexGuard, PoisonError};
use std::time::Duration;

use serde::Serialize;
use serde_json::{Value, json};

use crate::machine::Refusal;
use crate::machine::config::PoolConfig;
use crate::machine::lane::pool::holder_alive;
use crate::machine::lane::stop::Targets;
use crate::machine::lane::{lock, whole_epoch};
use crate::machine::processes;
use crate::machine::read_lines;
use crate::machine::slots::{self, HOLD_LABEL, Slot};

/// Below this the operator's own build and an agent's cannot run at once.
pub(in crate::machine) const MIN_LANES: i64 = 2;
/// How often the host takes a lane a build over the cap gave up, before a queued build can.
pub(in crate::machine) const TICK: Duration = Duration::from_millis(250);
// A claim holds the pool's lock for a few file reads, so this only runs out on a wedge.
const LOCK_WAIT: Duration = Duration::from_secs(1);

/// How many lanes agents may fill out of `total`, never fewer than one, as the runners clamp it.
pub(in crate::machine) fn agent_cap(total: i64, reserve: i64) -> i64 {
    (total - reserve).max(1)
}

/// The count each machine pool is held to, as `.host/lanes.json` stores it.
pub(in crate::machine) struct Caps {
    path: PathBuf,
    counts: Mutex<BTreeMap<String, i64>>,
    // One pass at a time, or a release in one pass and a hold in another leave the wrong lanes held.
    applying: Mutex<()>,
}

impl Caps {
    /// Reads the stored counts at `path`. An unreadable file holds no count, and says why.
    pub(in crate::machine) fn load(path: PathBuf) -> Self {
        let counts = match fs::read_to_string(&path) {
            Ok(raw) => serde_json::from_str::<Value>(&raw)
                .ok()
                .and_then(|v| {
                    v["pools"].as_object().map(|pools| {
                        pools
                            .iter()
                            .filter_map(|(name, n)| Some((name.clone(), n.as_i64()?)))
                            .collect()
                    })
                })
                .unwrap_or_else(|| {
                    eprintln!(
                        "pullman-host: {} is not a lane count file, so no lane is held back",
                        path.display()
                    );
                    BTreeMap::new()
                }),
            Err(e) if e.kind() == ErrorKind::NotFound => BTreeMap::new(),
            Err(e) => {
                eprintln!("pullman-host: {}: {e}", path.display());
                BTreeMap::new()
            }
        };
        Self {
            path,
            counts: Mutex::new(counts),
            applying: Mutex::new(()),
        }
    }

    /// Whether any pool has a count, which is when the host's timer has work.
    pub(in crate::machine) fn any(&self) -> bool {
        !self.counts().is_empty()
    }

    /// The count `pool` is held to: its stored one, or its total when none is stored or the
    /// stored one no longer fits the pool.
    pub(in crate::machine) fn lanes(&self, pool: &PoolConfig) -> i64 {
        self.counts()
            .get(&pool.name)
            .copied()
            .filter(|&n| (MIN_LANES..=pool.total).contains(&n))
            .unwrap_or(pool.total)
    }

    fn counts(&self) -> MutexGuard<'_, BTreeMap<String, i64>> {
        self.counts.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Stores `lanes` for `pool`. The pool's own total is stored as nothing, so a pool resized
    /// later is not pinned to its old size.
    fn store(&self, pool: &PoolConfig, lanes: i64) -> Result<(), String> {
        let mut counts = self.counts();
        let before = counts.clone();
        if lanes >= pool.total {
            counts.remove(&pool.name);
        } else {
            counts.insert(pool.name.clone(), lanes);
        }
        if *counts == before {
            return Ok(());
        }
        let body = json!({ "pools": *counts }).to_string();
        let scratch = self.path.with_extension("json.tmp");
        let written = self
            .path
            .parent()
            .map_or(Ok(()), fs::create_dir_all)
            .and_then(|()| fs::write(&scratch, body))
            .and_then(|()| fs::rename(&scratch, &self.path));
        written.map_err(|e| {
            *counts = before;
            let _ = fs::remove_file(&scratch);
            format!(
                "the lane count could not be saved to {}: {e}",
                self.path.display()
            )
        })
    }

    /// Takes over a cap a board set before a host ran: with no count stored for `pool`, the
    /// lanes held back now become its count. Run once, when the host starts.
    pub(in crate::machine) fn adopt(&self, pool: &PoolConfig) {
        if pool.total < MIN_LANES || self.counts().contains_key(&pool.name) {
            return;
        }
        let range = agent_cap(pool.total, pool.reserve);
        let held = slots::read(pool)
            .slots
            .iter()
            .filter(|s| s.n <= range && s.held && holder_alive(s.pid, s.since))
            .count() as i64;
        if held > 0
            && let Err(why) = self.store(pool, (pool.total - held).max(MIN_LANES))
        {
            eprintln!("pullman-host: {why}");
        }
    }

    /// Puts `pool`'s stored count back in force, stopping no build. Does nothing, not even a
    /// read, for a pool with no count.
    pub(in crate::machine) fn keep(&self, pool: &PoolConfig) {
        if !self.counts().contains_key(&pool.name) {
            return;
        }
        let _one = self.applying.lock().unwrap_or_else(PoisonError::into_inner);
        let lanes = self.lanes(pool);
        if let Err(why) = apply(pool, lanes, &[]) {
            eprintln!("pullman-host: {}: {why}", pool.name);
        }
    }

    /// Stores `lanes` for `pool` and applies it, stopping the builds in `stop` that stand where
    /// a hold must go. Any other build keeps its lane until it finishes.
    pub(in crate::machine) fn set(
        &self,
        pool: &PoolConfig,
        lanes: i64,
        stop: &[i64],
    ) -> Result<Value, Refusal> {
        if pool.total < MIN_LANES {
            return Err(Refusal::Invalid(format!(
                "{} has {} lane, too few to hold any back",
                pool.name, pool.total
            )));
        }
        if !(MIN_LANES..=pool.total).contains(&lanes) {
            return Err(Refusal::Invalid(format!(
                "lanes must be a number between {MIN_LANES} and {} for {}",
                pool.total, pool.name
            )));
        }
        let _one = self.applying.lock().unwrap_or_else(PoisonError::into_inner);
        // Only a lane the plan would take can be stopped, so a caller cannot kill any build.
        let in_the_way: Vec<i64> = plan(pool, lanes).evict.iter().map(|s| s.n).collect();
        let (stops, refused): (Vec<i64>, Vec<i64>) =
            stop.iter().partition(|n| in_the_way.contains(n));
        self.store(pool, lanes).map_err(Refusal::Failed)?;
        let report = apply(pool, lanes, &stops).map_err(Refusal::Failed)?;
        let message = report.message(pool, &refused);
        let mut out = serde_json::to_value(&report).unwrap_or_default();
        out["ok"] = json!(true);
        out["message"] = json!(message);
        Ok(out)
    }

    /// What the lanes dialog and the queue controls draw for `pool`. A pool of fewer than
    /// `MIN_LANES` lanes has a `max` below its `min`, so nothing can be held back in it.
    /// `others` are the live holds some other process keeps, such as a board on older code.
    pub(in crate::machine) fn reading(&self, pool: &PoolConfig) -> Value {
        let lanes = self.lanes(pool);
        let me = i64::from(process::id());
        let others: Vec<i64> = slots::read(pool)
            .slots
            .iter()
            .filter(|s| s.held && s.pid != Some(me) && holder_alive(s.pid, s.since))
            .filter_map(|s| s.pid)
            .collect();
        json!({
            "dir": pool.dir,
            "lanes": lanes,
            "max": pool.total,
            "min": MIN_LANES,
            "agents": agent_cap(lanes, pool.reserve),
            "others": others,
        })
    }
}

/// What has to change for the agent range to be `agent_cap(lanes, reserve)` wide.
struct Plan {
    agents: i64,
    hold: Vec<i64>,
    release: Vec<i64>,
    /// The builds standing where a hold must go, newest first, since it has the least to lose.
    evict: Vec<Slot>,
}

fn plan(pool: &PoolConfig, lanes: i64) -> Plan {
    let agents = agent_cap(lanes, pool.reserve);
    let range = agent_cap(pool.total, pool.reserve);
    let me = i64::from(process::id());
    let mut out = Plan {
        agents,
        hold: Vec::new(),
        release: Vec::new(),
        evict: Vec::new(),
    };
    for slot in slots::read(pool).slots.into_iter().filter(|s| s.n <= range) {
        if slot.n <= agents {
            if slot.held {
                out.release.push(slot.n);
            }
        } else if !slot.occupied {
            out.hold.push(slot.n);
        } else if slot.pid.is_none() || (slot.held && slot.pid == Some(me)) {
            // An unreadable lane file is never taken, and our own hold stays as it is.
        } else if slot.held || !holder_alive(slot.pid, slot.since) {
            // Another hold is the cap's to take over, and a dead build's lane the pool's to reap.
            out.hold.push(slot.n);
        } else {
            out.evict.push(slot);
        }
    }
    out.evict.sort_by(|a, b| slots::cmp_f64(b.since, a.since));
    out
}

/// What one pass did, as the endpoint answers it.
#[derive(Serialize)]
struct Report {
    total: i64,
    agents: i64,
    /// Lanes taken as each build in them ends, which is why the host applies on a timer.
    waiting: Vec<i64>,
    held: Vec<i64>,
    killed: Vec<Slot>,
    /// Named, but nothing could be signalled, so each keeps its lane until it ends.
    unstopped: Vec<Slot>,
}

impl Report {
    fn message(&self, pool: &PoolConfig, refused: &[i64]) -> String {
        let plural = |n: usize, one: &str, many: &str| {
            if n == 1 {
                one.to_string()
            } else {
                many.to_string()
            }
        };
        let mut said = format!(
            "{}: {} of {} lanes, {} for agents",
            pool.name, self.total, pool.total, self.agents
        );
        if !self.killed.is_empty() {
            let n = self.killed.len();
            said += &format!(
                ". Stopped {n} {} in {}",
                plural(n, "build", "builds"),
                origins(&self.killed)
            );
        }
        if !self.unstopped.is_empty() {
            let n = self.unstopped.len();
            said += &format!(
                ". Could not stop {n} {} in {}, so {} taken once {} finishes",
                plural(n, "build", "builds"),
                origins(&self.unstopped),
                plural(n, "its lane is", "each lane is"),
                plural(n, "it", "its build"),
            );
        }
        if !self.waiting.is_empty() {
            let n = self.waiting.len();
            said += &format!(
                ". {n} {} taken once the build in it finishes",
                plural(n, "lane is", "lanes are"),
            );
        }
        if !refused.is_empty() {
            let lanes: Vec<String> = refused.iter().map(i64::to_string).collect();
            said += &format!(". Lane {} had nothing to stop", lanes.join(", "));
        }
        said
    }
}

/// Where each build runs, as `worktree (repo)`, since a pool's builds come from every repo.
fn origins(builds: &[Slot]) -> String {
    let mut names: Vec<String> = builds
        .iter()
        .map(|s| origin(s.worktree.as_deref().unwrap_or("")))
        .collect();
    names.sort();
    names.dedup();
    names.join(", ")
}

fn origin(worktree: &str) -> String {
    let parts: Vec<&str> = worktree.trim_end_matches('/').split('/').collect();
    let tree = parts
        .last()
        .copied()
        .filter(|t| !t.is_empty())
        .unwrap_or("?");
    // A worktree sits under `<repo>/.claude/worktrees/`, and a checkout is the repo itself.
    match parts.iter().position(|&p| p == ".claude") {
        Some(at) if at > 0 => format!("{tree} ({})", parts[at - 1]),
        _ => tree.to_string(),
    }
}

/// Makes `pool`'s lanes match `lanes`, stopping only the builds in lanes `stop`. Lanes are given
/// back before any is taken. Reads only, without the lock, when nothing has to change.
fn apply(pool: &PoolConfig, lanes: i64, stop: &[i64]) -> Result<Report, String> {
    let steps = plan(pool, lanes);
    if !steps.release.is_empty() || !steps.hold.is_empty() {
        let _held = lock::acquire(&pool.dir, LOCK_WAIT)?;
        // Again under the lock, since a build may have claimed a lane since.
        let steps = plan(pool, lanes);
        for &n in &steps.release {
            release_locked(pool, n);
        }
        for &n in &steps.hold {
            hold_locked(pool, n, lanes);
        }
    }
    let (mut killed, mut unstopped) = (Vec::new(), Vec::new());
    for slot in steps.evict.iter().filter(|s| stop.contains(&s.n)) {
        if stop_and_take(pool, slot, lanes) {
            killed.push(slot.clone());
        } else {
            unstopped.push(slot.clone());
        }
    }
    let me = i64::from(process::id());
    let after = slots::read(pool);
    Ok(Report {
        total: lanes,
        agents: steps.agents,
        waiting: steps
            .evict
            .iter()
            .filter(|s| !stop.contains(&s.n))
            .map(|s| s.n)
            .collect(),
        held: after
            .slots
            .iter()
            .filter(|s| s.held && s.pid == Some(me))
            .map(|s| s.n)
            .collect(),
        killed,
        unstopped,
    })
}

fn slot_path(pool: &PoolConfig, n: i64) -> PathBuf {
    pool.dir.join(format!("slot-{n}"))
}

/// Takes lane `n` for the host. False when a live build or the host already has it.
/// Runs under the pool's lock.
fn hold_locked(pool: &PoolConfig, n: i64, lanes: i64) -> bool {
    let path = slot_path(pool, n);
    let me = process::id();
    if let Some(lines) = read_lines(&path, 3) {
        let Ok(pid) = lines[0].parse::<i64>() else {
            return false;
        };
        if pid == i64::from(me) {
            return false;
        }
        let held = lines[2].starts_with(HOLD_LABEL);
        if !held && holder_alive(Some(pid), lines[1].parse().ok()) {
            return false;
        }
        let _ = fs::remove_file(&path);
    }
    let body = [
        me.to_string(),
        whole_epoch().to_string(),
        format!("{HOLD_LABEL} {lanes}"),
        pool.dir.display().to_string(),
        "-".to_string(),
        "0".to_string(),
    ]
    .join("\n")
        + "\n";
    // Written whole, then linked, so no reader sees a half-written lane and a racing writer
    // that did not take the lock cannot be overwritten.
    let scratch = pool.dir.join(format!(".cap-{me}-{n}"));
    let taken = fs::write(&scratch, body).is_ok() && fs::hard_link(&scratch, &path).is_ok();
    let _ = fs::remove_file(&scratch);
    taken
}

/// Gives back a held lane, never one a build took. Runs under the pool's lock.
fn release_locked(pool: &PoolConfig, n: i64) {
    let path = slot_path(pool, n);
    if read_lines(&path, 3).is_some_and(|l| l[2].starts_with(HOLD_LABEL)) {
        let _ = fs::remove_file(&path);
    }
}

/// Stops the build in a lane, children first, and holds the lane the moment it frees. Its
/// lane script is told, and killed only if it keeps the lane once its build is gone.
/// False when nothing could be signalled and the lane is still the build's.
fn stop_and_take(pool: &PoolConfig, build: &Slot, lanes: i64) -> bool {
    let Some(pid) = build.pid else {
        return false;
    };
    let Ok(table) = processes::read() else {
        return false;
    };
    let mut targets = Targets::tree(&table.rows, pid);
    if targets.is_empty() {
        return take_freed(pool, build, lanes) == Some(true);
    }
    let mut taken = false;
    let take = || {
        taken = taken || take_freed(pool, build, lanes).is_some();
        taken
    };
    targets.end_told(&pool.dir, pid, take).is_ok()
}

/// Holds a stopped build's lane once it is free. None while the build still has it, and
/// Some(false) once another build took the freed lane.
fn take_freed(pool: &PoolConfig, build: &Slot, lanes: i64) -> Option<bool> {
    let now = slots::read(pool)
        .slots
        .into_iter()
        .find(|s| s.n == build.n)?;
    if now.occupied && now.pid != build.pid {
        return Some(now.held && now.pid == Some(i64::from(process::id())));
    }
    if now.occupied && holder_alive(build.pid, build.since) {
        return None;
    }
    // A build that died without letting go leaves its file, which the hold reclaims.
    let _held = lock::acquire(&pool.dir, LOCK_WAIT).ok()?;
    hold_locked(pool, build.n, lanes).then_some(true)
}

/// Where the host keeps its lane counts, under its own directory.
pub(in crate::machine) fn store_path(host_dir: &Path) -> PathBuf {
    host_dir.join("lanes.json")
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::process::{Command, Stdio};
    use std::thread;

    use super::*;
    use crate::machine::lane::stop::tests::first_status;
    use crate::machine::pid_alive;

    struct Scratch {
        dir: PathBuf,
    }

    impl Scratch {
        fn new(name: &str) -> Self {
            let dir = env::temp_dir().join(format!("pullman-cap-{name}-{}", process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(dir.join("pool")).unwrap();
            Self { dir }
        }

        /// A pool of six lanes with two reserved, so lanes 1 to 4 are the agents'.
        fn pool(&self) -> PoolConfig {
            let mut pool = PoolConfig::slots("build".to_string(), self.dir.join("pool"), 6);
            pool.reserve = 2;
            pool
        }

        fn caps(&self) -> Caps {
            Caps::load(store_path(&self.dir))
        }

        fn lane(&self, n: i64, pid: i64, since: i64, label: &str, worktree: &str) {
            let body = format!("{pid}\n{since}\n{label}\n{worktree}\nb\n4\n");
            fs::write(self.dir.join(format!("pool/slot-{n}")), body).unwrap();
        }

        fn holder(&self, n: i64) -> Option<(String, String)> {
            let lines = read_lines(&self.dir.join(format!("pool/slot-{n}")), 3)?;
            Some((lines[0].clone(), lines[2].clone()))
        }

        fn stored(&self) -> Value {
            serde_json::from_str(&fs::read_to_string(store_path(&self.dir)).unwrap()).unwrap()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    fn me() -> String {
        process::id().to_string()
    }

    fn parent() -> i64 {
        i64::from(unsafe { libc::getppid() })
    }

    #[test]
    fn the_top_agent_lanes_are_held_and_the_newest_build_in_the_way_comes_first() {
        let s = Scratch::new("plan");
        let now = whole_epoch();
        s.lane(2, parent(), now, "gradle", "/r/.claude/worktrees/a");
        s.lane(3, parent(), now + 10, "cargo", "/r/.claude/worktrees/b");
        let p = plan(&s.pool(), 3);
        assert_eq!(
            (p.agents, p.hold.clone(), p.release.clone()),
            (1, vec![4], vec![])
        );
        let evicted: Vec<i64> = p.evict.iter().map(|b| b.n).collect();
        assert_eq!(evicted, [3, 2]);
        assert_eq!(agent_cap(2, 2), 1);
    }

    #[test]
    fn a_count_is_stored_held_and_given_back() {
        let s = Scratch::new("set");
        let pool = s.pool();
        let caps = s.caps();
        let report = caps.set(&pool, 4, &[]).ok().unwrap();
        assert_eq!(report["held"], json!([3, 4]));
        assert_eq!(report["message"], "build: 4 of 6 lanes, 2 for agents");
        assert_eq!(s.stored(), json!({ "pools": { "build": 4 } }));
        let (pid, label) = s.holder(4).unwrap();
        assert_eq!((pid, label.as_str()), (me(), "board: lane cap 4"));
        // Lanes the host holds are its own, so the dialog names no other holder.
        assert_eq!(caps.reading(&pool)["others"], json!([]));
        assert_eq!(caps.reading(&pool)["agents"], 2);
        // Back at the total, every hold is given back and nothing is stored.
        caps.set(&pool, 6, &[]).ok().unwrap();
        assert!(s.holder(3).is_none() && s.holder(4).is_none());
        assert_eq!(s.stored(), json!({ "pools": {} }));
        assert_eq!(Caps::load(store_path(&s.dir)).lanes(&pool), 6);
    }

    #[test]
    fn a_count_the_pool_cannot_take_is_refused() {
        let s = Scratch::new("refuse");
        let caps = s.caps();
        for lanes in [1, 7] {
            assert!(matches!(
                caps.set(&s.pool(), lanes, &[]),
                Err(Refusal::Invalid(_))
            ));
        }
        let one = PoolConfig::slots("one".to_string(), s.dir.join("pool"), 1);
        assert!(matches!(caps.set(&one, 2, &[]), Err(Refusal::Invalid(_))));
        assert_eq!(
            (
                caps.reading(&one)["max"].as_i64(),
                caps.reading(&one)["min"].as_i64()
            ),
            (Some(1), Some(2))
        );
        assert!(!store_path(&s.dir).exists());
    }

    #[test]
    fn a_hold_another_process_left_is_taken_over_and_a_build_is_never_taken() {
        let s = Scratch::new("takeover");
        let pool = s.pool();
        let now = whole_epoch();
        // A board's hold, a dead build's lane and a live build.
        s.lane(4, parent(), now, "board: lane cap 3", "/pool");
        s.lane(3, i64::from(i32::MAX), now, "cargo", "/w");
        s.lane(2, parent(), now, "cargo", "/r/.claude/worktrees/c");
        let caps = s.caps();
        assert_eq!(caps.reading(&pool)["others"], json!([parent()]));
        let report = caps.set(&pool, 3, &[]).ok().unwrap();
        assert_eq!(report["held"], json!([3, 4]));
        assert_eq!(report["waiting"], json!([2]));
        assert!(
            report["message"]
                .as_str()
                .unwrap()
                .ends_with("1 lane is taken once the build in it finishes")
        );
        assert_eq!(s.holder(2).unwrap().0, parent().to_string());
    }

    #[test]
    fn a_cap_in_force_when_the_host_starts_becomes_its_count() {
        let s = Scratch::new("adopt");
        let pool = s.pool();
        let now = whole_epoch();
        s.lane(4, parent(), now, "board: lane cap 4", "/pool");
        s.lane(3, parent(), now, "board: lane cap 4", "/pool");
        let caps = s.caps();
        caps.adopt(&pool);
        assert_eq!(caps.lanes(&pool), 4);
        caps.keep(&pool);
        assert_eq!(s.holder(3).unwrap().0, me());
        assert_eq!(s.holder(4).unwrap().0, me());
        // A stored count is never replaced by what the lanes show.
        fs::remove_file(s.dir.join("pool/slot-3")).unwrap();
        caps.adopt(&pool);
        assert_eq!(caps.lanes(&pool), 4);
    }

    #[test]
    fn a_pool_with_no_count_is_left_alone() {
        let s = Scratch::new("idle");
        let pool = s.pool();
        let now = whole_epoch();
        s.lane(4, i64::from(i32::MAX), now, "board: lane cap 4", "/pool");
        let caps = s.caps();
        caps.adopt(&pool);
        assert!(!caps.any());
        caps.keep(&pool);
        assert_eq!(s.holder(4).unwrap().0, i32::MAX.to_string());
    }

    #[test]
    fn a_build_named_to_stop_is_stopped_and_its_lane_held() {
        // A lane script outlives TERM until its build is gone, then copies the marker it was left.
        // The second build ends only on KILL, and the last script never gives its lane back.
        for (name, script, lets_go) in [
            (
                "stop",
                "trap : TERM; sleep 300 & touch up; wait; cp pool/.preempt-$$ told; :",
                true,
            ),
            (
                "stop-deaf",
                "trap : TERM; (trap '' TERM; touch up; while :; do sleep 1; done) & wait; wait $!; \
                 cp pool/.preempt-$$ told; rm pool/slot-4; :",
                true,
            ),
            (
                "stop-keeps",
                "trap '' TERM; touch up; while :; do sleep 1; done",
                false,
            ),
        ] {
            let s = Scratch::new(name);
            let pool = s.pool();
            let child = Command::new("sh")
                .args(["-c", script])
                .current_dir(&s.dir)
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .spawn()
                .unwrap();
            while !s.dir.join("up").exists() {
                thread::sleep(Duration::from_millis(50));
            }
            let build = i64::from(child.id());
            let shell = first_status(child);
            s.lane(
                4,
                build,
                whole_epoch(),
                "cargo",
                "/src/rocket/.claude/worktrees/feat-x",
            );
            let caps = s.caps();
            let report = caps.set(&pool, 5, &[4, 2]).ok().unwrap();
            let status = shell.join().unwrap();
            assert_eq!(libc::WIFEXITED(status), lets_go, "{name}: {status}");
            assert_eq!(report["killed"][0]["n"], 4);
            assert_eq!(
                report["message"],
                "build: 5 of 6 lanes, 3 for agents. Stopped 1 build in feat-x (rocket). Lane 2 had nothing to stop"
            );
            assert_eq!(s.holder(4).unwrap().0, me());
            assert_ne!(pid_alive(Some(build)), Some(true));
            let told = fs::read_to_string(s.dir.join("told")).ok();
            let marker = format!("{}\nPullman\nstopped\n", me());
            assert_eq!(told, lets_go.then_some(marker), "{name}");
            assert!(!pool.dir.join(format!(".preempt-{build}")).exists());
        }
    }

    #[test]
    fn a_build_is_named_with_its_repo() {
        assert_eq!(
            origin("/src/rocket/.claude/worktrees/feat-x"),
            "feat-x (rocket)"
        );
        assert_eq!(origin("/src/rocket/"), "rocket");
        assert_eq!(origin(""), "?");
    }
}
