//! The pool's mutex: a directory made with `mkdir`, as the lane script takes it.
//!
//! Its holder writes `ts`, `nonce` and then `pid`, which marks the lock published. A lock is
//! stale only when its holder is dead, or when it never published a pid and is old. Stealing
//! a stale lock goes through a second directory, so two waiters never both remove one.

use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};
use std::process;
use std::thread;
use std::time::{Duration, Instant, UNIX_EPOCH};

use crate::machine::lane::epoch;
use crate::machine::pid_alive;

const LOCK: &str = ".lock";
const STEAL: &str = ".lock-steal";
// A lock that never published a pid is orphaned once it is this old.
const STALE_SECONDS: f64 = 120.0;
// The steal mutex guards a few reads and one removal, so it is never held this long.
const STEAL_STALE_SECONDS: f64 = 15.0;
/// How long a run waits on a live holder. It keeps the lock for a few file reads, so this
/// only runs out on a wedge.
pub(super) const WAIT_MAX: Duration = Duration::from_secs(900);
const RETRY: Duration = Duration::from_millis(50);

/// The pool's lock while this process holds it. Dropping it gives the lock back.
pub(super) struct Held {
    dir: PathBuf,
}

impl Drop for Held {
    fn drop(&mut self) {
        // Never remove a lock this process cannot prove it holds: a stale steal may have
        // handed it to someone else.
        if read(&self.dir.join("pid")) == process::id().to_string() {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }
}

/// Takes the lock of the pool in `pool`, waiting up to `wait` while a live process holds it.
pub(super) fn acquire(pool: &Path, wait: Duration) -> Result<Held, String> {
    let dir = pool.join(LOCK);
    let me = process::id().to_string();
    let started = Instant::now();
    loop {
        match fs::create_dir(&dir) {
            Ok(()) => {
                let nonce = format!("{me}-{}-{:08x}", epoch() as i64, random());
                // `pid` last, since it is what marks the lock published.
                let _ = fs::write(dir.join("ts"), format!("{}\n", epoch() as i64));
                let _ = fs::write(dir.join("nonce"), format!("{nonce}\n"));
                let _ = fs::write(dir.join("pid"), format!("{me}\n"));
                if read(&dir.join("pid")) == me {
                    return Ok(Held { dir });
                }
                continue;
            }
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {}
            Err(e) => {
                return Err(format!(
                    "cannot take the pool's lock {}: {e}",
                    dir.display()
                ));
            }
        }
        let Some(seen) = State::read(&dir) else {
            continue;
        };
        if seen.stale(STALE_SECONDS) {
            steal(pool, &seen);
            continue;
        }
        if started.elapsed() >= wait {
            return Err(format!(
                "gave up after {}s waiting for the pool's lock {}, still held by pid {}. \
                 Look at it with `ps -p {}`, and stop it to free the pool",
                wait.as_secs(),
                dir.display(),
                seen.pid,
                seen.pid,
            ));
        }
        thread::sleep(RETRY);
    }
}

/// Who holds a lock directory, as it published itself.
struct State {
    pid: String,
    nonce: String,
    ts: f64,
}

impl State {
    /// Reads the lock at `dir`, or None once it is gone. Without a `ts`, it ages from the
    /// directory's own time, which `mkdir` set.
    fn read(dir: &Path) -> Option<Self> {
        let made = fs::metadata(dir).ok()?.modified().ok();
        let ts = read(&dir.join("ts")).parse().ok().or_else(|| {
            made.and_then(|t| t.duration_since(UNIX_EPOCH).ok())
                .map(|d| d.as_secs_f64())
        });
        Some(Self {
            pid: read(&dir.join("pid")),
            nonce: read(&dir.join("nonce")),
            ts: ts.unwrap_or_else(epoch),
        })
    }

    /// A lock naming a holder is stale only once that holder is dead, however old it is.
    fn stale(&self, max_age: f64) -> bool {
        if self.pid.is_empty() {
            epoch() - self.ts > max_age
        } else {
            pid_alive(self.pid.parse().ok()) != Some(true)
        }
    }
}

/// Removes the pool's lock if it is still the stale one `seen` describes.
fn steal(pool: &Path, seen: &State) {
    let steal = pool.join(STEAL);
    let me = process::id().to_string();
    match fs::create_dir(&steal) {
        Ok(()) => {
            let _ = fs::write(steal.join("ts"), format!("{}\n", epoch() as i64));
            let _ = fs::write(steal.join("pid"), format!("{me}\n"));
            if read(&steal.join("pid")) != me {
                thread::sleep(RETRY);
                return;
            }
        }
        Err(_) => {
            // A steal mutex whose holder died inside it would stop every pool run forever.
            let wreck = State::read(&steal).is_some_and(|s| {
                s.stale(STEAL_STALE_SECONDS) || epoch() - s.ts > STEAL_STALE_SECONDS
            });
            if wreck {
                let _ = fs::remove_dir_all(&steal);
            }
            thread::sleep(RETRY);
            return;
        }
    }
    let lock = pool.join(LOCK);
    // The same pid and nonce, since a pid can be reused by the next holder.
    if let Some(now) = State::read(&lock)
        && now.pid == seen.pid
        && now.nonce == seen.nonce
        && now.stale(STALE_SECONDS)
    {
        let _ = fs::remove_dir_all(&lock);
    }
    if read(&steal.join("pid")) == me {
        let _ = fs::remove_dir_all(&steal);
    }
}

fn read(path: &Path) -> String {
    fs::read_to_string(path)
        .map(|s| s.trim().to_string())
        .unwrap_or_default()
}

fn random() -> u32 {
    let mut bytes = [0; 4];
    let _ = getrandom::fill(&mut bytes);
    u32::from_le_bytes(bytes)
}

#[cfg(test)]
mod tests {
    use std::env;

    use super::*;

    fn scratch(name: &str) -> PathBuf {
        let dir = env::temp_dir().join(format!("pullman-lock-{name}-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    fn publish(dir: &Path, pid: &str, ts: i64) {
        fs::create_dir_all(dir).unwrap();
        fs::write(dir.join("ts"), format!("{ts}\n")).unwrap();
        fs::write(dir.join("nonce"), "n\n").unwrap();
        if !pid.is_empty() {
            fs::write(dir.join("pid"), format!("{pid}\n")).unwrap();
        }
    }

    #[test]
    fn the_lock_is_published_and_given_back() {
        let pool = scratch("plain");
        let held = acquire(&pool, WAIT_MAX).unwrap();
        assert_eq!(read(&pool.join(".lock/pid")), process::id().to_string());
        assert!(!read(&pool.join(".lock/nonce")).is_empty());
        drop(held);
        assert!(!pool.join(".lock").exists());
        fs::remove_dir_all(&pool).unwrap();
    }

    #[test]
    fn a_dead_holders_lock_and_an_old_unpublished_one_are_stolen() {
        let pool = scratch("dead");
        publish(&pool.join(LOCK), &i32::MAX.to_string(), epoch() as i64);
        drop(acquire(&pool, WAIT_MAX).unwrap());
        publish(&pool.join(LOCK), "", epoch() as i64 - 1000);
        drop(acquire(&pool, WAIT_MAX).unwrap());
        assert!(!pool.join(STEAL).exists());
        fs::remove_dir_all(&pool).unwrap();
    }

    #[test]
    fn a_live_holder_is_never_stale_however_old() {
        let live = State {
            pid: process::id().to_string(),
            nonce: String::new(),
            ts: 0.0,
        };
        assert!(!live.stale(STALE_SECONDS));
        let fresh = State {
            pid: String::new(),
            nonce: String::new(),
            ts: epoch(),
        };
        assert!(!fresh.stale(STALE_SECONDS));
    }

    #[test]
    fn a_lock_that_changed_hands_is_not_stolen() {
        let pool = scratch("moved");
        publish(&pool.join(LOCK), &process::id().to_string(), 0);
        let seen = State {
            pid: process::id().to_string(),
            nonce: "other".to_string(),
            ts: 0.0,
        };
        steal(&pool, &seen);
        assert!(pool.join(LOCK).exists());
        fs::remove_dir_all(&pool).unwrap();
    }
}
