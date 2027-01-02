//! Stopping a build on request: the one in a lane, or one that runs without a lane.
//!
//! A lane's build is stopped from below. Its processes are ended, never the lane script that
//! holds the lane, so the script gives the lane back itself. A marker file tells the script
//! that the build was stopped and did not fail, which it passes on as `EXIT_STOPPED`.

use std::collections::HashSet;
use std::fs;
use std::io;
use std::path::{Path, PathBuf};
use std::process;
use std::thread;
use std::time::{Duration, Instant};

use crate::machine::Refusal;
use crate::machine::config::PoolConfig;
use crate::machine::lane::pool::{PUBLISH_PREFIX, holder_alive};
use crate::machine::platform::process_start;
use crate::machine::processes::{self, HeavyProcess, PsRow, SERVING, deepest_first, subtree_pids};
use crate::machine::slots;
use crate::machine::{files_with_prefix, pid_alive, read_lines};

// How long a stopped build gets after TERM before KILL, and then to be gone.
const TERM_GRACE: Duration = Duration::from_secs(2);
const KILL_WAIT: Duration = Duration::from_secs(5);
// How long a lane script gets to give its lane back once its build is gone, and then to exit.
const EXIT_WAIT: Duration = Duration::from_secs(1);
// How many readings may look for children that were started before their parent was paused.
const PAUSE_ROUNDS: usize = 5;
const POLL: Duration = Duration::from_millis(50);
// Two readings of one process's start agree to within a clock tick.
const START_SLACK_SECONDS: f64 = 0.5;

const MARKER_PREFIX: &str = ".preempt-";
const WRITER: &str = "Pullman";
// The marker's third line when a person stopped the build. Without it, something else took the lane.
const STOPPED: &str = "stopped";

/// Where lane script `owner` is told that its build was ended on purpose. The lines: the pid
/// of whoever ended it, a readable name for them, and `STOPPED` when a person stopped it.
fn marker(dir: &Path, owner: i64) -> PathBuf {
    dir.join(format!("{MARKER_PREFIX}{owner}"))
}

fn write_marker(dir: &Path, owner: i64) -> io::Result<()> {
    let scratch = dir.join(format!("{PUBLISH_PREFIX}{}", process::id()));
    fs::write(
        &scratch,
        format!("{}\n{WRITER}\n{STOPPED}\n", process::id()),
    )?;
    fs::rename(&scratch, marker(dir, owner)).inspect_err(|_| {
        let _ = fs::remove_file(&scratch);
    })
}

/// Takes the marker left for `owner` and returns what happened to its build, as the words
/// after "the build". None without a marker.
pub(super) fn take_marker(dir: &Path, owner: u32) -> Option<String> {
    let path = marker(dir, i64::from(owner));
    let [_, name, kind] = <[String; 3]>::try_from(read_lines(&path, 3)?).ok()?;
    let _ = fs::remove_file(&path);
    let by = if name.is_empty() {
        "another process"
    } else {
        &name
    };
    Some(if kind == STOPPED {
        format!("was stopped from {by}")
    } else {
        format!("gave its lane up to {by}")
    })
}

/// Removes the markers of processes that are gone, or a later run with a reused pid would
/// take itself for stopped.
pub(super) fn sweep_markers(dir: &Path) {
    for path in files_with_prefix(dir, MARKER_PREFIX) {
        let name = path.file_name().unwrap_or_default().to_string_lossy();
        let owner = name[MARKER_PREFIX.len()..].parse().ok();
        if owner.is_some() && pid_alive(owner) != Some(true) {
            let _ = fs::remove_file(&path);
        }
    }
}

/// The processes a stop is meant for, each child before its parent.
pub(super) struct Targets {
    root: i64,
    // Whether `root` is left alone, as a lane script is.
    spare_root: bool,
    found: Vec<(i64, String)>,
}

impl Targets {
    /// `root` and everything under it.
    pub(super) fn tree(rows: &[PsRow], root: i64) -> Self {
        Self::find(rows, root, false)
    }

    /// Everything under `owner`, without `owner` itself.
    fn under(rows: &[PsRow], owner: i64) -> Self {
        Self::find(rows, owner, true)
    }

    fn find(rows: &[PsRow], root: i64, spare_root: bool) -> Self {
        let tree = deepest_first(rows, root).into_iter();
        let found = tree
            .filter(|r| !spare_root || r.pid != root)
            .map(|r| (r.pid, r.command.clone()))
            .collect();
        Self {
            root,
            spare_root,
            found,
        }
    }

    pub(super) fn is_empty(&self) -> bool {
        self.found.is_empty()
    }

    fn has(&self, pid: i64) -> bool {
        self.found.iter().any(|&(p, _)| p == pid)
    }

    fn signal(&self, sig: libc::c_int) {
        for &(pid, _) in &self.found {
            signal(pid, sig);
        }
    }

    /// The targets still running. One whose command changed is another process with a reused pid.
    fn left(&self, rows: &[PsRow]) -> Vec<i64> {
        self.found
            .iter()
            .filter(|(pid, command)| rows.iter().any(|r| r.pid == *pid && &r.command == command))
            .map(|&(pid, _)| pid)
            .collect()
    }

    fn gone(&self) -> bool {
        self.found
            .iter()
            .all(|&(pid, _)| pid_alive(Some(pid)) != Some(true))
    }

    /// Pauses the targets and adds what they started since they were read, so none can start
    /// a process that the stop would miss. When `ps` fails, the targets stay as known.
    /// `root` keeps running, since a shell takes a paused foreground job for suspended and
    /// moves it to the background.
    fn pause(&mut self) {
        for _ in 0..PAUSE_ROUNDS {
            for &(pid, _) in self.found.iter().filter(|t| t.0 != self.root) {
                signal(pid, libc::SIGSTOP);
            }
            let Ok(now) = processes::read() else {
                return;
            };
            // Read anew for the known ones too, since one that was just forked changes its command.
            let mut seen = Self::find(&now.rows, self.root, self.spare_root);
            let grew = seen.found.iter().any(|&(pid, _)| !self.has(pid));
            // One whose parent ended is no longer under the root, but still paused.
            self.found.retain(|&(pid, _)| !seen.has(pid));
            seen.found.append(&mut self.found);
            *self = seen;
            if !grew {
                return;
            }
        }
    }

    /// Sends TERM, then KILL to what outlives the grace. Returns whether `done` came true.
    /// With `told`, `root` is a lane script that reads its marker once its build is gone. It gets
    /// KILL only when `done` is still false after that.
    fn end(&mut self, told: bool, mut done: impl FnMut(&Self) -> bool) -> bool {
        self.pause();
        self.signal(libc::SIGTERM);
        // A paused process gets its TERM only once it runs again.
        self.signal(libc::SIGCONT);
        // A lane can come back while a part of its build still ignores TERM. `done` runs on
        // every poll, since it takes the freed lane.
        if wait(TERM_GRACE, &mut || done(self) & self.gone()) {
            return true;
        }
        let Ok(now) = processes::read() else {
            // Nothing was killed, so a lane that came back does not prove that the build ended.
            return wait(KILL_WAIT, &mut || done(self) & self.gone());
        };
        let (script, build): (Vec<i64>, Vec<i64>) = self
            .left(&now.rows)
            .into_iter()
            .partition(|&pid| told && pid == self.root);
        kill_trees(&now.rows, &build);
        if !script.is_empty()
            && !wait(EXIT_WAIT, &mut || done(self))
            && let Ok(now) = processes::read()
            && self.left(&now.rows).contains(&self.root)
        {
            kill_trees(&now.rows, &script);
        }
        wait(KILL_WAIT, &mut || done(self))
    }

    /// Ends the targets as `end` does, with a marker that tells lane script `owner` its build
    /// was stopped. Signals nothing when the marker cannot be written.
    pub(super) fn end_told(
        &mut self,
        dir: &Path,
        owner: i64,
        mut done: impl FnMut() -> bool,
    ) -> io::Result<bool> {
        // Before any signal, so the script finds it however fast its build ends.
        write_marker(dir, owner)?;
        let ended = self.end(true, |_| done());
        if ended && wait(EXIT_WAIT, &mut || pid_alive(Some(owner)) != Some(true)) {
            let _ = fs::remove_file(marker(dir, owner));
        }
        Ok(ended)
    }
}

fn wait(limit: Duration, done: &mut impl FnMut() -> bool) -> bool {
    let started = Instant::now();
    loop {
        if done() {
            return true;
        }
        if started.elapsed() >= limit {
            return false;
        }
        thread::sleep(POLL);
    }
}

fn signal(pid: i64, sig: libc::c_int) {
    if let Ok(pid) = libc::pid_t::try_from(pid)
        && pid > 0
    {
        unsafe { libc::kill(pid, sig) };
    }
}

/// Sends KILL to `roots` and everything under them, or a worker born after TERM would live on.
fn kill_trees(rows: &[PsRow], roots: &[i64]) {
    let mut sent = HashSet::new();
    for &root in roots {
        for row in deepest_first(rows, root) {
            if sent.insert(row.pid) {
                signal(row.pid, libc::SIGKILL);
            }
        }
    }
}

/// Stops the build in lane `n` of `pool`, held by `pid` since `since`, and returns what
/// happened. Refuses when the lane has moved on to another build.
pub(in crate::machine) fn lane(
    pool: &PoolConfig,
    n: i64,
    pid: i64,
    since: f64,
) -> Result<String, Refusal> {
    sweep_markers(&pool.dir);
    let holds = || {
        slots::read(pool)
            .slots
            .into_iter()
            .find(|s| s.n == n)
            .filter(|s| s.pid == Some(pid) && s.since == Some(since))
            .filter(|s| holder_alive(s.pid, s.since))
    };
    let Some(build) = holds() else {
        return Err(Refusal::Failed(format!(
            "the build in lane {n} of {} has already ended",
            pool.name
        )));
    };
    if build.held {
        return Err(Refusal::Failed(format!(
            "lane {n} of {} is held back, so no build runs in it",
            pool.name
        )));
    }
    let name = build.label.as_deref().unwrap_or("the build");
    let table = processes::read().map_err(Refusal::Failed)?;
    let mut targets = Targets::under(&table.rows, pid);
    if targets.is_empty() {
        return Err(Refusal::Failed(format!(
            "{name} in lane {n} runs nothing under its lane script (pid {pid}) that could be stopped"
        )));
    }
    let ended = targets
        .end_told(&pool.dir, pid, || holds().is_none())
        .map_err(|e| {
            Refusal::Failed(format!(
                "{name} was not stopped, since its lane script could not be told: {e}"
            ))
        })?;
    if !ended {
        return Err(Refusal::Failed(if holds().is_some() {
            format!("{name} was stopped, but its lane script (pid {pid}) still holds lane {n}")
        } else {
            format!(
                "lane {n} is free, but some processes of {name} could not be ended and may still run"
            )
        }));
    }
    Ok(format!("stopped {name} in lane {n}"))
}

/// Stops the tree at `pid`, one of the builds `listed` as running without a lane. It must
/// still be the process the caller saw, by its start and its command. A tree with one of the
/// lane `holders` in it is left alone.
pub(in crate::machine) fn outside(
    listed: &[HeavyProcess],
    holders: &HashSet<i64>,
    rows: &[PsRow],
    pid: i64,
    started: f64,
    command: &str,
) -> Result<String, Refusal> {
    let found = listed
        .iter()
        .find(|h| h.pid == pid && h.command == command)
        .filter(|_| process_start(pid).is_some_and(|s| (s - started).abs() < START_SLACK_SECONDS));
    let Some(build) = found else {
        return Err(Refusal::Failed(format!(
            "pid {pid} is not among the builds running without a lane any more"
        )));
    };
    if build.activity == SERVING {
        return Err(Refusal::Failed(format!(
            "{} (pid {pid}) is working for a build that holds a lane",
            build.name
        )));
    }
    let tree = subtree_pids(rows, pid);
    if tree.contains(&i64::from(process::id())) {
        return Err(Refusal::Failed(format!(
            "{} (pid {pid}) runs Pullman itself",
            build.name
        )));
    }
    if !tree.is_disjoint(holders) {
        return Err(Refusal::Failed(format!(
            "{} (pid {pid}) runs a build that holds a lane",
            build.name
        )));
    }
    let mut targets = Targets::tree(rows, pid);
    let gone = targets.end(false, Targets::gone);
    // An ended process its parent has not collected still has its pid, but no command.
    let left = || processes::read().is_ok_and(|now| targets.left(&now.rows).is_empty());
    if gone || left() {
        Ok(format!("stopped {} (pid {pid})", build.name))
    } else {
        Err(Refusal::Failed(format!(
            "{} (pid {pid}) could not be stopped",
            build.name
        )))
    }
}

#[cfg(test)]
pub(super) mod tests {
    use std::env;
    use std::process::{Child, Command, Stdio};
    use std::thread::JoinHandle;

    use super::*;
    use crate::machine::lane::whole_epoch;
    use crate::machine::processes::PsReading;

    struct Scratch {
        dir: PathBuf,
        // The pid of each script started, whose tree is ended with the test.
        started: Vec<i64>,
    }

    impl Scratch {
        fn new(name: &str) -> Self {
            let dir = env::temp_dir().join(format!("pullman-stop-{name}-{}", process::id()));
            let _ = fs::remove_dir_all(&dir);
            fs::create_dir_all(&dir).unwrap();
            Self {
                dir,
                started: Vec::new(),
            }
        }

        fn pool(&self) -> PoolConfig {
            PoolConfig::slots("build".to_string(), self.dir.clone(), 2)
        }

        /// Runs `script` detached, so init collects it once it ends, and returns its pid once
        /// it has made the file `up`.
        fn start(&mut self, script: &str) -> i64 {
            let file = self.dir.join("script.sh");
            fs::write(&file, script).unwrap();
            let out = Command::new("sh")
                .args(["-c", "sh script.sh >/dev/null 2>&1 & echo $!"])
                .current_dir(&self.dir)
                .output()
                .unwrap();
            let pid = String::from_utf8_lossy(&out.stdout).trim().parse().unwrap();
            self.started.push(pid);
            let up = self.dir.join("up");
            assert!(wait(Duration::from_secs(60), &mut || up.exists()));
            pid
        }

        fn lane(&self, pid: i64) -> f64 {
            let since = whole_epoch();
            fs::write(
                self.dir.join("slot-1"),
                format!("{pid}\n{since}\nunit tests\n"),
            )
            .unwrap();
            since as f64
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            if let Ok(now) = processes::read() {
                for &pid in &self.started {
                    Targets::tree(&now.rows, pid).signal(libc::SIGKILL);
                }
            }
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    /// Waits for `child` as a shell does and returns the first status it sees, which is a stop
    /// when the child was paused.
    pub(in crate::machine::lane) fn first_status(mut child: Child) -> JoinHandle<libc::c_int> {
        let pid = libc::pid_t::try_from(child.id()).unwrap();
        thread::spawn(move || {
            let mut status = 0;
            let seen = unsafe { libc::waitpid(pid, &mut status, libc::WUNTRACED) };
            let _ = child.wait();
            assert_eq!(seen, pid);
            status
        })
    }

    fn why(refused: Result<String, Refusal>) -> String {
        match refused {
            Err(Refusal::Failed(why)) => why,
            Err(_) => panic!("refused as a bad request"),
            Ok(done) => panic!("not refused: {done}"),
        }
    }

    #[test]
    fn a_lanes_build_is_stopped_and_its_script_told() {
        let mut s = Scratch::new("lane");
        // As a lane script: it runs a build, then reads the marker and gives the lane back.
        let pid = s.start("sleep 300 &\ntouch up\nwait $!\ncp .preempt-$$ told\nrm slot-1\n");
        let since = s.lane(pid);
        let pool = s.pool();
        assert!(why(lane(&pool, 1, pid, since - 1.0)).contains("already ended"));
        assert!(why(lane(&pool, 2, pid, since)).contains("already ended"));
        assert_eq!(pid_alive(Some(pid)), Some(true));
        assert_eq!(
            lane(&pool, 1, pid, since).ok().unwrap(),
            "stopped unit tests in lane 1"
        );
        let told = fs::read_to_string(s.dir.join("told")).unwrap();
        assert_eq!(told, format!("{}\nPullman\nstopped\n", process::id()));
        // The script left its marker behind, which goes with it.
        sweep_markers(&s.dir);
        assert!(!marker(&s.dir, pid).exists());
    }

    #[test]
    fn a_build_that_ignores_term_is_killed() {
        // The second script gives its lane back while the process that ignores TERM still runs.
        for (name, build) in [
            ("deaf", "sh deaf.sh &"),
            ("deaf-below", "sh -c 'sh deaf.sh & wait' &"),
        ] {
            let mut s = Scratch::new(name);
            let deaf = "trap '' TERM\necho $$ >deaf\ntouch up\nwhile :; do sleep 1; done\n";
            fs::write(s.dir.join("deaf.sh"), deaf).unwrap();
            let pid = s.start(&format!("{build}\nwait $!\nrm slot-1\n"));
            let since = s.lane(pid);
            assert!(lane(&s.pool(), 1, pid, since).is_ok());
            let deaf = fs::read_to_string(s.dir.join("deaf")).unwrap();
            let deaf = deaf.trim().parse().ok();
            assert!(wait(KILL_WAIT, &mut || pid_alive(deaf) != Some(true)));
        }
    }

    #[test]
    fn a_script_that_keeps_its_lane_is_named_and_never_ended() {
        let mut s = Scratch::new("keeps");
        let pid = s.start("sleep 300 &\ntouch up\nwhile :; do sleep 1; done\n");
        let since = s.lane(pid);
        let said = why(lane(&s.pool(), 1, pid, since));
        assert!(
            said.ends_with(&format!("its lane script (pid {pid}) still holds lane 1")),
            "{said}"
        );
        assert_eq!(pid_alive(Some(pid)), Some(true));
    }

    #[test]
    fn a_marker_is_taken_once_and_a_dead_runs_is_swept() {
        let s = Scratch::new("marker");
        let me = process::id();
        write_marker(&s.dir, i64::from(me)).unwrap();
        write_marker(&s.dir, i64::from(i32::MAX)).unwrap();
        sweep_markers(&s.dir);
        assert!(!marker(&s.dir, i64::from(i32::MAX)).exists());
        let taken = || take_marker(&s.dir, me);
        assert_eq!(taken().as_deref(), Some("was stopped from Pullman"));
        assert_eq!(taken(), None);
        // An app run that takes a lane leaves the third line out.
        fs::write(marker(&s.dir, i64::from(me)), "1\nan app run\n").unwrap();
        assert_eq!(taken().as_deref(), Some("gave its lane up to an app run"));
    }

    #[test]
    fn a_build_without_a_lane_is_stopped_only_as_the_process_it_was_seen_as() {
        let mut s = Scratch::new("outside");
        // Its second child starts only once the table has been read.
        let script = "mkfifo go; sleep 300 & touch up; read _ <go; sleep 300 & echo $! >late; wait";
        let child = Command::new("sh")
            .args(["-c", script])
            .current_dir(&s.dir)
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let pid = i64::from(child.id());
        let shell = first_status(child);
        s.started.push(pid);
        let up = s.dir.join("up");
        assert!(wait(Duration::from_secs(60), &mut || up.exists()));
        let table: PsReading = processes::read().unwrap();
        let listed = |activity| HeavyProcess::sample(&table.rows, pid, activity);
        let list = [listed(processes::ACTIVE)];
        let command = list[0].command.clone();
        let started = process_start(pid).unwrap();
        let stop = |list: &[HeavyProcess], started, command: &str| {
            outside(list, &HashSet::new(), &table.rows, pid, started, command)
        };
        assert!(why(stop(&[], started, &command)).contains("not among"));
        assert!(why(stop(&list, started - 60.0, &command)).contains("not among"));
        assert!(why(stop(&list, started, "sh other.sh")).contains("not among"));
        assert!(why(stop(&[listed(SERVING)], started, &command)).contains("holds a lane"));
        assert_eq!(pid_alive(Some(pid)), Some(true));
        let children: Vec<i64> = subtree_pids(&table.rows, pid).into_iter().collect();
        assert_eq!(children.len(), 2);
        let child = children.iter().copied().filter(|&p| p != pid).collect();
        let holding = outside(&list, &child, &table.rows, pid, started, &command);
        assert!(why(holding).contains("runs a build that holds a lane"));
        assert_eq!(pid_alive(Some(pid)), Some(true));
        fs::write(s.dir.join("go"), "\n").unwrap();
        let late = || {
            let pid = fs::read_to_string(s.dir.join("late")).ok()?;
            pid.trim().parse::<i64>().ok()
        };
        assert!(wait(Duration::from_secs(60), &mut || late().is_some()));
        assert!(stop(&list, started, &command).is_ok());
        assert!(!libc::WIFSTOPPED(shell.join().unwrap()));
        let mut ended = children.iter().copied().chain(late());
        assert!(ended.all(|p| pid_alive(Some(p)) != Some(true)));
    }
}
