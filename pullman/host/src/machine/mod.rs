//! The machine, read once for every repo: the lane pools, the device pools and the builds
//! running outside the lanes, served at `/host/api/machine` in the shape a board's snapshot
//! gives its `lanes`, `history`, `lanes_extra`, `pools` and `processes` panels.
//!
//! What to read comes from `~/.config/pullman/machine.toml`. Without that file, or with one
//! that lists no pools and no processes, the host reads nothing, and each repo's page keeps its
//! own board's reading.
//!
//! The host also keeps each lane pool's cap, the count of lanes builds may use, for every repo.

mod config;
mod lane;
mod leases;
mod panels;
mod picks;
mod platform;
mod processes;
mod slots;
mod vitals;

use std::collections::HashMap;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread;
use std::time::{SystemTime, UNIX_EPOCH};

use serde_json::{Map, Value, json};

use crate::HOST_DIR;
use crate::machine::config::{Kind, PoolConfig};
use crate::machine::lane::cap::{self, Caps};
pub use crate::machine::lane::main as lane_main;
use crate::machine::lane::stop;
use crate::machine::processes::PsReading;
use crate::machine::slots::HistoryReading;
use crate::machine::vitals::Vitals;

/// Reads the machine for the host, caching what is slow to read.
pub(crate) struct Machine {
    config: PathBuf,
    state_root: PathBuf,
    ps: Arc<Mutex<Cached<PsReading>>>,
    // Keyed by the pool's directory and how many lines it reads.
    history: Mutex<HashMap<(PathBuf, usize), Cached<HistoryReading>>>,
    caps: Caps,
    vitals: Mutex<Vitals>,
}

/// Why the host turned down a change to a pool.
pub(crate) enum Refusal {
    /// `machine.toml` declares no lane pool of that name.
    Unknown(String),
    /// The request asks for something the pool cannot take.
    Invalid(String),
    /// The change was allowed but could not be made.
    Failed(String),
}

impl Machine {
    pub(crate) fn new(config: PathBuf, state_root: PathBuf) -> Self {
        Self {
            caps: Caps::load(cap::store_path(&state_root.join(HOST_DIR))),
            config,
            state_root,
            ps: Arc::new(Mutex::new(Cached::default())),
            history: Mutex::new(HashMap::new()),
            vitals: Mutex::new(Vitals::default()),
        }
    }

    /// Returns `{"machine": null}` when `machine.toml` names nothing to read, else the
    /// machine's panels. Reads files and may wait on a lock, so it runs off the async workers.
    pub(crate) fn read(&self) -> Value {
        let now = epoch();
        let cfg = match config::load(&self.config, &self.state_root) {
            Ok(Some(cfg)) if !cfg.pools.is_empty() || cfg.processes.is_some() => cfg,
            Ok(_) => return json!({ "machine": null }),
            Err(why) => return json!({ "machine": { "panels": panels::unreadable(&why) } }),
        };
        let ps = cfg.processes.as_ref().map(|p| self.ps_entry(p.ttl, now));
        let vitals = self.vitals().samples();
        let history = |pool: &PoolConfig| self.history_entry(pool, now);
        let panels = panels::build(&cfg, ps.as_ref(), &vitals, history, now);
        let lanes: Map<String, Value> = cfg
            .pools
            .iter()
            .filter(|p| p.kind == Kind::Slots)
            .map(|p| (p.name.clone(), self.caps.reading(p)))
            .collect();
        // `stop` tells a page newer than its host whether this one can stop a build.
        json!({ "machine": { "panels": panels, "lanes": lanes, "stop": true } })
    }

    /// Holds every lane pool to its stored count from now on: once at the start, taking over
    /// a count a board left in force, then on a timer that reads nothing while no count is stored.
    pub(crate) fn keep_lanes(self: &Arc<Self>) {
        let machine = self.clone();
        thread::spawn(move || {
            for pool in machine.lane_pools() {
                machine.caps.adopt(&pool);
                machine.caps.keep(&pool);
            }
            loop {
                thread::sleep(cap::TICK);
                if !machine.caps.any() {
                    continue;
                }
                for pool in machine.lane_pools() {
                    machine.caps.keep(&pool);
                }
            }
        });
    }

    /// Samples the machine's CPU and swap from now on, also while no page is open.
    pub(crate) fn watch_vitals(self: &Arc<Self>) {
        let machine = self.clone();
        thread::spawn(move || {
            loop {
                machine.vitals().sample(epoch());
                thread::sleep(vitals::TICK);
            }
        });
    }

    fn vitals(&self) -> MutexGuard<'_, Vitals> {
        self.vitals.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Stops the build in lane `lane` of pool `name`, which `pid` has held since `since`.
    /// Waits for the build to end, so it runs off the async workers.
    pub(crate) fn stop_lane(
        &self,
        name: &str,
        lane: i64,
        pid: i64,
        since: f64,
    ) -> Result<String, Refusal> {
        let done = stop::lane(&self.lane_pool(name)?, lane, pid, since);
        self.reread_ps();
        done
    }

    /// Stops the process tree at `pid`, which must be a build running without a lane, still
    /// running `command` since `started`. Waits for it to end, as `stop_lane` does.
    pub(crate) fn stop_outside(
        &self,
        pid: i64,
        started: f64,
        command: &str,
    ) -> Result<String, Refusal> {
        let cfg = config::load(&self.config, &self.state_root).map_err(Refusal::Failed)?;
        let Some((cfg, rules)) = cfg.as_ref().and_then(|c| Some((c, c.processes.as_ref()?))) else {
            return Err(Refusal::Failed(format!(
                "{} does not ask for the builds outside the lanes to be read",
                self.config.display()
            )));
        };
        // The list is read again here, never taken from the page or from the kept reading.
        let table = processes::read().map_err(Refusal::Failed)?;
        let (listed, holders) = panels::without_a_lane(cfg, rules, &table.rows);
        let done = stop::outside(&listed, &holders, &table.rows, pid, started, command);
        self.reread_ps();
        done
    }

    /// Sets how many of pool `name`'s lanes builds may use, stopping the builds in lanes `stop`
    /// that stand where a hold must go. Waits on the pool, so it runs off the async workers.
    pub(crate) fn set_lanes(&self, name: &str, lanes: i64, stop: &[i64]) -> Result<Value, Refusal> {
        let done = self.caps.set(&self.lane_pool(name)?, lanes, stop);
        if !stop.is_empty() {
            self.reread_ps();
        }
        done
    }

    /// Moves a waiter of pool `name` to `priority`, as `pullman-lane reprioritize` does.
    pub(crate) fn reprioritize(
        &self,
        name: &str,
        pid: &str,
        arrival: &str,
        priority: &str,
    ) -> Result<String, Refusal> {
        lane::reprioritize(self.lane_pool(name)?, pid, arrival, priority)
    }

    /// Makes `worktrees`, in order, the ones pool `name` builds next, in place of its last picks.
    pub(crate) fn set_next(&self, name: &str, worktrees: &[String]) -> Result<String, Refusal> {
        lane::set_next(self.lane_pool(name)?, worktrees)
    }

    /// Every lane pool `machine.toml` declares, none when it is missing or broken.
    fn lane_pools(&self) -> Vec<PoolConfig> {
        config::load(&self.config, &self.state_root)
            .ok()
            .flatten()
            .map(|cfg| cfg.pools)
            .unwrap_or_default()
            .into_iter()
            .filter(|p| p.kind == Kind::Slots)
            .collect()
    }

    fn lane_pool(&self, name: &str) -> Result<PoolConfig, Refusal> {
        let cfg = config::load(&self.config, &self.state_root).map_err(Refusal::Failed)?;
        cfg.map(|c| c.pools)
            .unwrap_or_default()
            .into_iter()
            .find(|p| p.kind == Kind::Slots && p.name == name)
            .ok_or_else(|| {
                Refusal::Unknown(format!(
                    "{} declares no lane pool called {name}",
                    self.config.display()
                ))
            })
    }

    /// Whether `machine.toml` keeps the page to the desktop app.
    pub(crate) fn desktop_only(&self) -> bool {
        config::desktop_only(&self.config)
    }

    /// The process table, refreshed off the request when older than `ttl`.
    /// `ps` can take seconds on a loaded machine, which is when this reading matters.
    fn ps_entry(&self, ttl: f64, now: f64) -> Entry<PsReading> {
        let mut cached = self.ps.lock().unwrap_or_else(PoisonError::into_inner);
        if cached.expired(ttl, now) && !cached.refreshing {
            cached.refreshing = true;
            let slot = self.ps.clone();
            let before = cached.value.clone();
            thread::spawn(move || {
                let read = processes::read().map(|r| r.since(before.as_deref(), ttl));
                let mut cached = slot.lock().unwrap_or_else(PoisonError::into_inner);
                cached.store_newer(read);
                cached.refreshing = false;
            });
        }
        cached.entry()
    }

    /// Reads the process table in the calling thread and keeps it, whatever the age of the
    /// kept one. After a stop, the page's next read then no longer has the ended build.
    fn reread_ps(&self) {
        let Ok(Some(cfg)) = config::load(&self.config, &self.state_root) else {
            return;
        };
        let Some(rules) = cfg.processes else {
            return;
        };
        let lock = || self.ps.lock().unwrap_or_else(PoisonError::into_inner);
        let before = lock().value.clone();
        let read = processes::read().map(|r| r.since(before.as_deref(), rules.ttl));
        lock().store_newer(read);
    }

    fn history_entry(&self, pool: &config::PoolConfig, now: f64) -> Entry<HistoryReading> {
        let mut all = self.history.lock().unwrap_or_else(PoisonError::into_inner);
        let cached = all
            .entry((pool.dir.clone(), pool.history_lines))
            .or_default();
        if cached.expired(slots::HISTORY_TTL, now) {
            cached.store(slots::read_history(&pool.dir, pool.history_lines), now);
        }
        cached.entry()
    }
}

/// A reading kept between requests, with when it was taken and why its last refresh failed.
struct Cached<T> {
    value: Option<Arc<T>>,
    ts: Option<f64>,
    error: Option<String>,
    refreshing: bool,
}

impl<T> Default for Cached<T> {
    fn default() -> Self {
        Self {
            value: None,
            ts: None,
            error: None,
            refreshing: false,
        }
    }
}

impl<T> Cached<T> {
    fn expired(&self, ttl: f64, now: f64) -> bool {
        self.error.is_some() || self.ts.is_none_or(|ts| now - ts >= ttl)
    }

    /// Keeps the last good value when a refresh fails, so a failure shows as stale data.
    fn store(&mut self, read: Result<T, String>, now: f64) {
        match read {
            Ok(value) => {
                self.value = Some(Arc::new(value));
                self.ts = Some(now);
                self.error = None;
            }
            Err(why) => self.error = Some(why),
        }
    }

    fn entry(&self) -> Entry<T> {
        Entry {
            value: self.value.clone(),
            ts: self.ts,
            error: self.error.clone(),
            stale: self.value.is_some() && (self.refreshing || self.error.is_some()),
        }
    }
}

impl Cached<PsReading> {
    /// Stores `read`, unless the kept reading began later, as one taken after a stop does
    /// while a refresh still runs.
    fn store_newer(&mut self, read: Result<PsReading, String>) {
        let older = |r: &PsReading| self.value.as_ref().is_some_and(|kept| r.taken < kept.taken);
        if !read.as_ref().is_ok_and(older) {
            self.store(read, epoch());
        }
    }
}

/// One cached reading as a panel shows it.
struct Entry<T> {
    value: Option<Arc<T>>,
    ts: Option<f64>,
    error: Option<String>,
    stale: bool,
}

pub(crate) fn epoch() -> f64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64())
}

/// Returns up to `count` trimmed lines, padded with empties, or None when unreadable.
/// Pool files are read without the writers' lock, so a half-written one must still parse.
fn read_lines(path: &Path, count: usize) -> Option<Vec<String>> {
    let raw = fs::read(path).ok()?;
    let text = String::from_utf8_lossy(&raw);
    let mut lines: Vec<String> = text
        .split('\n')
        .take(count)
        .map(|l| l.trim().to_string())
        .collect();
    lines.resize(count, String::new());
    Some(lines)
}

/// Whether `pid` names a live process, or None when there is no pid.
/// A process of another user, which refuses the signal, is still alive.
fn pid_alive(pid: Option<i64>) -> Option<bool> {
    let pid = pid?;
    let Ok(raw) = libc::pid_t::try_from(pid) else {
        return Some(false);
    };
    if raw <= 0 {
        return Some(false);
    }
    if unsafe { libc::kill(raw, 0) } == 0 {
        return Some(true);
    }
    Some(io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH))
}

fn as_int(value: &str) -> Option<i64> {
    value.trim().parse().ok()
}

fn as_float(value: &str) -> Option<f64> {
    value.trim().parse().ok()
}

/// Returns `value` rounded to `places` decimals, as Python's `round` does.
fn round_to(value: f64, places: usize) -> f64 {
    format!("{value:.places$}").parse().unwrap_or(value)
}

/// The files under `dir` whose names start with `prefix`, sorted by name.
fn files_with_prefix(dir: &Path, prefix: &str) -> Vec<PathBuf> {
    let Ok(read) = fs::read_dir(dir) else {
        return Vec::new();
    };
    let mut paths: Vec<PathBuf> = read
        .filter_map(Result::ok)
        .filter(|e| e.file_name().to_string_lossy().starts_with(prefix))
        .map(|e| e.path())
        .collect();
    paths.sort();
    paths
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::process;

    use super::*;

    #[test]
    fn rounding_matches_python() {
        assert_eq!(round_to(2.675, 2), 2.67);
        assert_eq!(round_to(0.05, 1), 0.1);
        assert_eq!(round_to(12.0, 1), 12.0);
    }

    #[test]
    fn a_half_written_file_reads_as_padded_lines() {
        let dir = env::temp_dir().join(format!("pullman-lines-{}", process::id()));
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("slot-1");
        fs::write(&path, " 42 \n17").unwrap();
        assert_eq!(read_lines(&path, 3).unwrap(), ["42", "17", ""]);
        assert!(read_lines(&dir.join("missing"), 3).is_none());
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_pid_is_alive_only_while_its_process_runs() {
        assert_eq!(pid_alive(None), None);
        assert_eq!(pid_alive(Some(i64::from(process::id()))), Some(true));
        assert_eq!(pid_alive(Some(0)), Some(false));
        assert_eq!(pid_alive(Some(i64::MAX)), Some(false));
    }

    #[test]
    fn a_failed_refresh_keeps_the_last_reading_as_stale() {
        let mut cached = Cached::default();
        assert!(cached.expired(10.0, 100.0));
        cached.store(Ok(7), 100.0);
        assert!(!cached.expired(10.0, 105.0));
        let fresh = cached.entry();
        assert_eq!((fresh.ts, fresh.stale), (Some(100.0), false));
        cached.store(Err("ps failed".to_string()), 120.0);
        let failed = cached.entry();
        assert_eq!(failed.value.as_deref(), Some(&7));
        assert_eq!((failed.ts, failed.stale), (Some(100.0), true));
        assert_eq!(failed.error.as_deref(), Some("ps failed"));
    }
}
