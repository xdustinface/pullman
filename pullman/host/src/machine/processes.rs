//! Build work running outside the lanes, read from the process table.
//!
//! Each build is reported once, at its root (the topmost matched process), carrying its
//! subtree's CPU and memory. Memory double counts shared pages, so it is approximate.
//! Cost is claimed only from measured CPU, never from which pattern matched.

use std::cmp::Reverse;
use std::collections::{HashMap, HashSet, VecDeque};
use std::io::Read;
use std::iter;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use serde::Serialize;

use crate::machine::config::ProcessConfig;
use crate::machine::platform::{self, CpuTicks, Memory, pressure_rank};
use crate::machine::round_to;

// `-ww` stops macOS `ps` cutting a command at the terminal's width.
const PS_ARGS: [&str; 3] = ["-Aww", "-o", "pid,ppid,pcpu,etime,time,rss,command"];
const PS_TIMEOUT: Duration = Duration::from_secs(30);
const COMMAND_CHARS: usize = 160;
// How many space-separated tokens an executable path with spaces may span.
const MAX_PATH_TOKENS: usize = 4;
// `%CPU` on macOS is a decaying average, so a process under this has been quiet a while.
const IDLE_PERCENT: f64 = 0.5;
// The agents a board can start.
const AGENTS: [&str; 3] = ["claude", "codex", "agy"];
// How many refreshes old a reading may be and still be compared with the next for `cpu_busy`.
const CPU_BASELINE_REFRESHES: f64 = 6.0;

pub(super) const ACTIVE: &str = "active";
pub(super) const DAEMON: &str = "daemon";
pub(super) const REMNANT: &str = "remnant";
// A build daemon working for an admitted build, presumed while a gradle client holds a lane.
pub(super) const SERVING: &str = "serving";

pub(super) struct PsRow {
    pub(super) pid: i64,
    ppid: i64,
    cpu: f64,
    rss: f64,
    pub(super) command: String,
    age_seconds: Option<f64>,
    cpu_seconds: Option<f64>,
}

/// One reading of the process table and the machine's load.
pub(super) struct PsReading {
    pub(super) rows: Vec<PsRow>,
    pub(super) load: Option<[f64; 3]>,
    pub(super) cores: i64,
    pub(super) load_per_core: Option<f64>,
    /// The percent of core time spent busy since the reading before, once `since` set it.
    pub(super) cpu_busy: Option<f64>,
    pub(super) pressure: Option<&'static str>,
    pub(super) memory: Memory,
    ticks: Option<CpuTicks>,
    /// When the reading began, so a later one never holds older rows.
    pub(super) taken: Instant,
}

impl PsReading {
    /// Sets `cpu_busy` from the reading taken before this one.
    ///
    /// A reading more than `CPU_BASELINE_REFRESHES` refreshes of `ttl` seconds old is not
    /// compared with. The share would average a stretch nobody watched.
    pub(super) fn since(mut self, before: Option<&PsReading>, ttl: f64) -> Self {
        self.cpu_busy = before
            .filter(|b| {
                self.taken.duration_since(b.taken).as_secs_f64() <= CPU_BASELINE_REFRESHES * ttl
            })
            .and_then(|b| self.ticks?.busy_since(b.ticks?));
        self
    }
}

pub(super) fn read() -> Result<PsReading, String> {
    let taken = Instant::now();
    let rows = parse_ps(&run_ps()?);
    let cores = platform::cores();
    let load = platform::load();
    Ok(PsReading {
        rows,
        load,
        cores,
        load_per_core: load.map(|l| round_to(l[0] / cores as f64, 2)),
        cpu_busy: None,
        pressure: platform::memory_pressure(),
        memory: platform::memory(),
        ticks: platform::cpu_ticks(),
        taken,
    })
}

/// Runs `ps`, stopping it when it takes longer than any loaded machine should need.
fn run_ps() -> Result<String, String> {
    let mut child = Command::new("ps")
        .args(PS_ARGS)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .map_err(|e| format!("ps could not start: {e}"))?;
    // Read while waiting, or a full pipe would stall `ps` until the timeout.
    let mut stdout = child.stdout.take().ok_or("ps gave no output")?;
    let reader = thread::spawn(move || {
        let mut out = Vec::new();
        stdout.read_to_end(&mut out).map(|_| out)
    });
    let started = Instant::now();
    let status = loop {
        match child.try_wait() {
            Ok(Some(status)) => break status,
            Ok(None) if started.elapsed() < PS_TIMEOUT => thread::sleep(Duration::from_millis(20)),
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return Err(format!("ps timed out after {}s", PS_TIMEOUT.as_secs()));
            }
            Err(e) => return Err(format!("ps: {e}")),
        }
    };
    let out = reader
        .join()
        .map_err(|_| "ps output could not be read".to_string())?
        .map_err(|e| format!("ps output: {e}"))?;
    if !status.success() {
        let mut err = String::new();
        if let Some(mut stderr) = child.stderr.take() {
            let _ = stderr.read_to_string(&mut err);
        }
        let first = err.lines().next().unwrap_or("").trim().to_string();
        return Err(format!(
            "ps -Aww -o: {}",
            if first.is_empty() {
                format!("{status}")
            } else {
                first
            }
        ));
    }
    Ok(String::from_utf8_lossy(&out).into_owned())
}

/// Returns seconds from a `ps` duration `[[DD-]HH:]MM:SS[.ss]`, or None.
/// The leading unit is unbounded: `1076:01.65` is 1076 minutes.
fn parse_duration(value: &str) -> Option<f64> {
    let (days, rest) = match value.split_once('-') {
        Some((days, rest)) => (days.trim().parse::<f64>().ok()?, rest),
        None => (0.0, value),
    };
    let parts: Vec<&str> = rest.split(':').collect();
    if !(1..=3).contains(&parts.len()) {
        return None;
    }
    let mut total = 0.0;
    for part in parts {
        total = total * 60.0 + part.trim().parse::<f64>().ok()?;
    }
    Some(days * 86400.0 + total)
}

/// Splits on runs of whitespace at most `max` times, keeping the rest whole, as Python's
/// `str.split(None, max)` does.
fn split_fields(line: &str, max: usize) -> Vec<&str> {
    let mut out = Vec::new();
    let mut rest = line.trim_start();
    while out.len() < max && !rest.is_empty() {
        let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
        out.push(&rest[..end]);
        rest = rest[end..].trim_start();
    }
    if !rest.is_empty() {
        out.push(rest);
    }
    out
}

/// Parses `pid ppid pcpu etime time rss command` rows, skipping the header and any junk.
fn parse_ps(raw: &str) -> Vec<PsRow> {
    raw.lines()
        .filter_map(|line| {
            let parts = split_fields(line, 6);
            if parts.len() < 7 || !parts[0].bytes().all(|b| b.is_ascii_digit()) {
                return None;
            }
            Some(PsRow {
                pid: parts[0].parse().ok()?,
                ppid: parts[1].parse().ok()?,
                cpu: parts[2].parse().ok()?,
                rss: parts[5].parse().ok()?,
                command: parts[6].to_string(),
                age_seconds: parse_duration(parts[3]),
                cpu_seconds: parse_duration(parts[4]),
            })
        })
        .collect()
}

fn clip(command: &str) -> String {
    command.chars().take(COMMAND_CHARS).collect()
}

/// Returns the executable's basename from a `ps` command line.
///
/// `ps` joins argv with spaces, so a first token that is a missing path is extended token by
/// token until it exists. `(name)` loses its parentheses.
fn exe_name(command: &str) -> String {
    let mut first = command.split(' ').next().unwrap_or("").trim().to_string();
    if first.starts_with('(') && first.ends_with(')') {
        first = first.get(1..first.len() - 1).unwrap_or("").to_string();
    } else if first.starts_with('/') && !Path::new(&first).exists() {
        let tokens: Vec<&str> = command.split(' ').collect();
        if let Some(found) = (2..=tokens.len().min(MAX_PATH_TOKENS))
            .map(|count| tokens[..count].join(" "))
            .find(|candidate| Path::new(candidate).exists())
        {
            first = found;
        }
    }
    match first.rsplit_once('/') {
        Some((_, name)) if !name.is_empty() => name.to_string(),
        _ => first,
    }
}

/// Returns the first pattern this command matches, or None.
///
/// A pattern's first term must equal the executable `name`, or with a `/` appear in the
/// command. One ending in `*` must start the name, in any case, as `python*` does for
/// `Python` and `python3.14`. Each other term must appear in the command, and `-m` together
/// with the module after it. The first term is no substring match, so a
/// `zsh -c "cargo test"` wrapper is not taken for `cargo`.
fn matches<'a>(command: &str, name: &str, patterns: &'a [String]) -> Option<&'a str> {
    patterns.iter().map(String::as_str).find(|pattern| {
        let mut terms = pattern.split_whitespace();
        let Some(head) = terms.next() else {
            return false;
        };
        let head_found = if head.contains('/') {
            command.contains(head)
        } else if let Some(start) = head.strip_suffix('*') {
            name.to_lowercase().starts_with(&start.to_lowercase())
        } else {
            head == name
        };
        head_found
            && iter::from_fn(|| {
                let term = terms.next()?;
                let value = (term == "-m").then(|| terms.next()).flatten();
                Some(value.map_or(term.to_string(), |v| format!("{term} {v}")))
            })
            .all(|phrase| command.contains(&phrase))
    })
}

/// The first non-empty run after `prefix` (and one of `seps`, when given), up to whitespace
/// or a character `stop` refuses, as a regex search for `prefix[seps](\S+)` finds it.
fn capture<'a>(
    text: &'a str,
    prefix: &str,
    seps: &[char],
    stop: fn(char) -> bool,
) -> Option<&'a str> {
    text.match_indices(prefix).find_map(|(at, _)| {
        let mut rest = &text[at + prefix.len()..];
        if !seps.is_empty() {
            let sep = rest.chars().next().filter(|c| seps.contains(c))?;
            rest = &rest[sep.len_utf8()..];
        }
        let end = rest
            .find(|c: char| c.is_whitespace() || stop(c))
            .unwrap_or(rest.len());
        (end > 0).then(|| &rest[..end])
    })
}

fn worktree_of(command: &str) -> Option<&str> {
    capture(command, "worktrees/", &[], |c| c == '/')
}

/// The compile unit a rustc command line builds, as (metadata, out-dir). The pair is unique
/// on the machine, since cargo locks a target directory.
fn compile_unit(command: &str) -> Option<(&str, &str)> {
    let metadata = capture(command, "metadata=", &[], |_| false)?;
    let out_dir = capture(command, "--out-dir", &[' ', '='], |_| false)?;
    Some((metadata, out_dir))
}

/// The compile unit an sccache client waits for. Its compile runs as a rustc child of the
/// shared server, outside the client's tree, and only the unit links the two.
fn client_unit(row: &PsRow) -> Option<(&str, &str)> {
    compile_unit(&row.command).filter(|_| exe_name(&row.command) == "sccache")
}

/// Whether this is a build daemon, marked by an argument or main class anywhere in it.
fn is_daemon(command: &str, patterns: &[String]) -> bool {
    patterns.iter().any(|p| command.contains(p.as_str()))
}

/// The table indexed by pid, and each pid's children in table order.
struct Tree<'a> {
    by_pid: HashMap<i64, &'a PsRow>,
    children: HashMap<i64, Vec<i64>>,
}

impl<'a> Tree<'a> {
    fn new(rows: &'a [PsRow]) -> Self {
        let mut children: HashMap<i64, Vec<i64>> = HashMap::new();
        for row in rows {
            children.entry(row.ppid).or_default().push(row.pid);
        }
        Self {
            by_pid: rows.iter().map(|r| (r.pid, r)).collect(),
            children,
        }
    }

    fn children(&self, pid: i64) -> &[i64] {
        self.children.get(&pid).map_or(&[], Vec::as_slice)
    }

    /// Each ancestor, nearest first, stopping on a cycle or a pid missing from the table.
    fn ancestors(&self, pid: i64) -> Vec<&'a PsRow> {
        let mut seen = HashSet::from([pid]);
        let mut chain = Vec::new();
        let mut current = self.by_pid.get(&pid).copied();
        while let Some(row) = current {
            let parent = row.ppid;
            if parent <= 0 || !seen.insert(parent) {
                break;
            }
            current = self.by_pid.get(&parent).copied();
            chain.extend(current);
        }
        chain
    }

    /// The rows under `pid`, inclusive, depth first.
    fn subtree(&self, pid: i64) -> Vec<&'a PsRow> {
        let mut out = Vec::new();
        let mut stack = vec![pid];
        let mut seen = HashSet::new();
        while let Some(current) = stack.pop() {
            if !seen.insert(current) {
                continue;
            }
            out.extend(self.by_pid.get(&current).copied());
            stack.extend(self.children(current));
        }
        out
    }
}

/// Every pid under `root`, inclusive.
pub(super) fn subtree_pids(rows: &[PsRow], root: i64) -> HashSet<i64> {
    let tree = Tree::new(rows);
    let mut out = HashSet::new();
    let mut stack = vec![root];
    while let Some(current) = stack.pop() {
        if out.insert(current) {
            stack.extend(tree.children(current));
        }
    }
    out
}

/// The rows under `root`, inclusive, each child before its parent, so a signal sent in this
/// order never leaves an orphan that keeps working.
pub(super) fn deepest_first(rows: &[PsRow], root: i64) -> Vec<&PsRow> {
    let tree = Tree::new(rows);
    let mut out: Vec<(usize, &PsRow)> = Vec::new();
    let mut stack = vec![(root, 0)];
    let mut seen = HashSet::new();
    while let Some((pid, depth)) = stack.pop() {
        if !seen.insert(pid) {
            continue;
        }
        out.extend(tree.by_pid.get(&pid).map(|row| (depth, *row)));
        stack.extend(tree.children(pid).iter().map(|&child| (child, depth + 1)));
    }
    out.sort_by_key(|&(depth, _)| Reverse(depth));
    out.into_iter().map(|(_, row)| row).collect()
}

/// Whether any lane is held by a gradle client. Gradle compiles in a detached daemon that no
/// ancestry links to its client, so while one holds a lane a busy daemon is presumed to serve it.
pub(super) fn serves_slotted_gradle(
    rows: &[PsRow],
    owners: &HashMap<i64, i64>,
    cfg: &ProcessConfig,
) -> bool {
    let tree = Tree::new(rows);
    owners.keys().any(|&owner| {
        subtree_pids(rows, owner).iter().any(|member| {
            tree.by_pid.get(member).is_some_and(|row| {
                let command = row.command.to_lowercase();
                cfg.gradle_markers
                    .iter()
                    .any(|m| command.contains(m.as_str()))
            })
        })
    })
}

/// What a process is doing: ACTIVE, SERVING, DAEMON or REMNANT.
///
/// A remnant is quiet and either orphaned or idle past `remnant_idle_seconds`. Any doubt reads
/// as active, since calling a live build a leftover is the worse mistake.
fn activity_class(
    cpu_percent: f64,
    age_seconds: Option<f64>,
    ppid: i64,
    command: &str,
    cfg: &ProcessConfig,
    gradle_slotted: bool,
    orphan_parents: &HashSet<i64>,
) -> &'static str {
    if is_daemon(command, &cfg.daemon_patterns) {
        if cpu_percent < cfg.active_cpu_percent {
            return DAEMON;
        }
        return if gradle_slotted { SERVING } else { ACTIVE };
    }
    if cpu_percent >= cfg.active_cpu_percent || age_seconds.is_some_and(|a| a < cfg.young_seconds) {
        return ACTIVE;
    }
    // A few percent of decaying `%CPU` means the tree was busy recently.
    if cpu_percent > cfg.wedge_cpu_percent {
        return ACTIVE;
    }
    let orphaned = orphan_parents.contains(&ppid) || ppid <= 1;
    if orphaned || age_seconds.is_some_and(|a| a >= cfg.remnant_idle_seconds) {
        return REMNANT;
    }
    ACTIVE
}

#[derive(Serialize)]
pub(super) struct HeavyProcess {
    pub(super) pid: i64,
    ppid: i64,
    pub(super) name: String,
    pub(super) command: String,
    pub(super) cpu: f64,
    pub(super) rss_mb: f64,
    own_cpu: f64,
    processes: usize,
    pub(super) slotted: bool,
    slot: Option<i64>,
    pub(super) activity: &'static str,
    age_seconds: Option<f64>,
    worktree: Option<String>,
    matched: String,
    /// When the process started, in epoch seconds, which tells it from one that reuses its pid.
    pub(super) started: Option<f64>,
}

#[cfg(test)]
impl HeavyProcess {
    /// The tree at `pid` as the list of builds would show it.
    pub(super) fn sample(rows: &[PsRow], pid: i64, activity: &'static str) -> Self {
        let row = rows.iter().find(|r| r.pid == pid).unwrap();
        Self {
            pid,
            ppid: row.ppid,
            name: exe_name(&row.command),
            command: clip(&row.command),
            cpu: row.cpu,
            rss_mb: 0.0,
            own_cpu: row.cpu,
            processes: 1,
            slotted: false,
            slot: None,
            activity,
            age_seconds: row.age_seconds,
            worktree: None,
            matched: String::new(),
            started: None,
        }
    }
}

/// Rolls matched processes up to their roots and marks each slotted or not, active work first.
/// `owners` maps a lane holder's pid to its lane. A root takes its nearest holding ancestor's
/// lane, or the lane of the sccache client it compiles for.
pub(super) fn classify(
    rows: &[PsRow],
    cfg: &ProcessConfig,
    owners: &HashMap<i64, i64>,
    gradle_slotted: bool,
) -> Vec<HeavyProcess> {
    let tree = Tree::new(rows);
    let orphans = platform::orphan_parents(rows);
    let mut order = Vec::new();
    let mut matched: HashMap<i64, &str> = HashMap::new();
    for row in rows {
        if let Some(found) = matches(&row.command, &exe_name(&row.command), &cfg.patterns)
            && matched.insert(row.pid, found).is_none()
        {
            order.push(row.pid);
        }
    }
    // A matched process with a matched ancestor is part of that build, not its own.
    let roots = order.into_iter().filter(|&pid| {
        !tree
            .ancestors(pid)
            .iter()
            .any(|a| matched.contains_key(&a.pid))
    });
    let lane_of = |pid: i64| {
        owners.get(&pid).copied().or_else(|| {
            tree.ancestors(pid)
                .iter()
                .find_map(|a| owners.get(&a.pid).copied())
        })
    };
    let handed_over: HashMap<(&str, &str), i64> = rows
        .iter()
        .filter_map(|row| Some((client_unit(row)?, lane_of(row.pid)?)))
        .collect();
    let mut heavy: Vec<HeavyProcess> = roots
        .map(|pid| {
            let row = tree.by_pid[&pid];
            let subtree = tree.subtree(pid);
            let lane =
                lane_of(pid).or_else(|| handed_over.get(&compile_unit(&row.command)?).copied());
            let cpu = round_to(subtree.iter().map(|r| r.cpu).sum(), 1);
            // The oldest process's age, since a root can be younger than what it re-exec'd.
            let age = subtree
                .iter()
                .filter_map(|r| r.age_seconds)
                .reduce(f64::max);
            HeavyProcess {
                pid,
                ppid: row.ppid,
                name: exe_name(&row.command),
                command: clip(&row.command),
                cpu,
                rss_mb: round_to(subtree.iter().map(|r| r.rss).sum::<f64>() / 1024.0, 1),
                own_cpu: round_to(row.cpu, 1),
                processes: subtree.len(),
                slotted: lane.is_some(),
                slot: lane,
                activity: activity_class(
                    cpu,
                    age,
                    row.ppid,
                    &row.command,
                    cfg,
                    gradle_slotted,
                    &orphans,
                ),
                age_seconds: age,
                worktree: subtree
                    .iter()
                    .find_map(|r| worktree_of(&r.command))
                    .map(str::to_string),
                matched: matched[&pid].to_string(),
                started: None,
            }
        })
        .collect();
    let rank = |activity: &str| match activity {
        ACTIVE => 0,
        SERVING => 1,
        DAEMON => 2,
        _ => 3,
    };
    heavy.sort_by(|a, b| {
        rank(a.activity)
            .cmp(&rank(b.activity))
            .then(b.cpu.total_cmp(&a.cpu))
            .then(b.rss_mb.total_cmp(&a.rss_mb))
            .then(a.pid.cmp(&b.pid))
    });
    heavy
}

/// Whether this executable is an agent: one a board can start, or the configured one.
fn is_agent(name: &str, cfg: &ProcessConfig) -> bool {
    name == cfg.agent_process || AGENTS.contains(&name)
}

/// Whose build a tree is, and the IDE instance it belongs to. A terminal build has none.
struct Attribution {
    kind: String,
    label: String,
    ide_pid: Option<i64>,
}

/// Returns whose build this is from its ancestry, or None when it cannot be told.
///
/// The agent check comes first, since every agent also has a terminal ancestor. The agent is
/// matched by executable name, because worktrees can live under `.claude/worktrees/`. An IDE
/// is matched by an app ancestor, never by the JVM a process runs on.
fn attribute(tree: &Tree, pid: i64, cfg: &ProcessConfig) -> Option<Attribution> {
    let chain = tree.ancestors(pid);
    if chain
        .iter()
        .any(|row| is_agent(&exe_name(&row.command), cfg))
    {
        return None;
    }
    for app in &cfg.interactive_apps {
        if let Some(row) = chain
            .iter()
            .find(|row| app.matches.iter().any(|m| row.command.contains(m.as_str())))
        {
            return Some(Attribution {
                kind: app.name.clone(),
                label: app.label.clone(),
                ide_pid: Some(row.pid),
            });
        }
    }
    let from_terminal = chain.iter().any(|row| {
        cfg.terminal_markers
            .iter()
            .any(|m| row.command.contains(m.as_str()))
    });
    from_terminal.then(|| Attribution {
        kind: "terminal".to_string(),
        label: "Your build from the terminal".to_string(),
        ide_pid: None,
    })
}

#[derive(Serialize)]
pub(super) struct InteractiveBuild {
    kind: String,
    label: String,
    pub(super) pid: i64,
    cpu: f64,
    rss_mb: f64,
    processes: usize,
    command: String,
    pub(super) pids: Vec<i64>,
}

struct Claim<'a> {
    pid: i64,
    cpu: f64,
    rss_mb: f64,
    processes: usize,
    command: &'a str,
}

/// The busy builds in `heavy`, and the apps' `services`, that are provably a person's.
/// Trees are grouped by IDE pid, so one build spread over sibling trees shows as one row.
pub(super) fn interactive_builds(
    rows: &[PsRow],
    heavy: &[&HeavyProcess],
    cfg: &ProcessConfig,
) -> Vec<InteractiveBuild> {
    let tree = Tree::new(rows);
    let mut candidates: Vec<Claim> = heavy
        .iter()
        .map(|h| Claim {
            pid: h.pid,
            cpu: h.cpu,
            rss_mb: h.rss_mb,
            processes: h.processes,
            command: &h.command,
        })
        .collect();
    let known: HashSet<i64> = heavy.iter().map(|h| h.pid).collect();
    // A service is only a candidate: its ancestry still decides.
    let services: HashSet<&str> = cfg
        .interactive_apps
        .iter()
        .flat_map(|app| app.services.iter().map(String::as_str))
        .collect();
    for row in rows {
        if known.contains(&row.pid) || !services.contains(exe_name(&row.command).as_str()) {
            continue;
        }
        let mut members: Vec<i64> = subtree_pids(rows, row.pid).into_iter().collect();
        members.sort_unstable();
        let members: Vec<&PsRow> = members
            .iter()
            .filter_map(|m| tree.by_pid.get(m).copied())
            .collect();
        candidates.push(Claim {
            pid: row.pid,
            cpu: round_to(members.iter().map(|r| r.cpu).sum(), 1),
            rss_mb: round_to(members.iter().map(|r| r.rss).sum::<f64>() / 1024.0, 1),
            processes: members.len(),
            command: &row.command,
        });
    }
    // Keyed by IDE pid, or the root pid for a terminal build. The kind keeps the two apart.
    let mut groups: Vec<((String, i64), Attribution, Vec<Claim>)> = Vec::new();
    for claim in candidates {
        if claim.cpu < cfg.active_cpu_percent {
            continue;
        }
        let Some(by) = attribute(&tree, claim.pid, cfg) else {
            continue;
        };
        let key = (by.kind.clone(), by.ide_pid.unwrap_or(claim.pid));
        match groups.iter_mut().find(|(k, _, _)| *k == key) {
            Some((_, _, claims)) => claims.push(claim),
            None => groups.push((key, by, vec![claim])),
        }
    }
    let mut found: Vec<InteractiveBuild> = groups
        .into_iter()
        .filter_map(|(_, by, group)| {
            let head = group
                .iter()
                .max_by(|a, b| a.cpu.total_cmp(&b.cpu).then(b.pid.cmp(&a.pid)))?;
            Some(InteractiveBuild {
                kind: by.kind,
                label: by.label,
                pid: head.pid,
                cpu: round_to(group.iter().map(|c| c.cpu).sum(), 1),
                rss_mb: round_to(group.iter().map(|c| c.rss_mb).sum(), 1),
                processes: group.iter().map(|c| c.processes).sum(),
                command: clip(head.command),
                pids: group.iter().map(|c| c.pid).collect(),
            })
        })
        .collect();
    found.sort_by(|a, b| b.cpu.total_cmp(&a.cpu).then(a.pid.cmp(&b.pid)));
    found
}

/// Who uses the CPU, each in percent of one core. The four add up to every process's CPU.
#[derive(Debug, PartialEq, Serialize)]
pub(super) struct CpuSplit {
    /// Builds holding a lane, with the daemons working for them.
    builds: f64,
    /// Build work that holds no lane.
    outside: f64,
    /// Agents, without the builds they started.
    agents: f64,
    other: f64,
}

/// Splits the CPU by who uses it. A process counts once: as a lane's first, then as work
/// without a lane, then as an agent's.
pub(super) fn cpu_split(
    rows: &[PsRow],
    heavy: &[HeavyProcess],
    owners: &HashMap<i64, i64>,
    cfg: &ProcessConfig,
) -> CpuSplit {
    let tree = Tree::new(rows);
    let mut seen: HashSet<i64> = HashSet::new();
    let mut take = |roots: Vec<i64>| -> f64 {
        let members = roots.into_iter().flat_map(|root| tree.subtree(root));
        members
            .filter(|row| seen.insert(row.pid))
            // A sum of nothing would be -0.0.
            .fold(0.0, |sum, row| sum + row.cpu)
    };
    let in_lane = |h: &&HeavyProcess| h.slotted || h.activity == SERVING;
    let served = heavy.iter().filter(in_lane).map(|h| h.pid);
    let builds = take(owners.keys().copied().chain(served).collect());
    let outside = take(
        heavy
            .iter()
            .filter(|h| !in_lane(h))
            .map(|h| h.pid)
            .collect(),
    );
    let agents = rows
        .iter()
        .filter(|row| is_agent(&exe_name(&row.command), cfg));
    let agents = take(agents.map(|row| row.pid).collect());
    let other = take(rows.iter().map(|row| row.pid).collect());
    CpuSplit {
        builds: round_to(builds, 1),
        outside: round_to(outside, 1),
        agents: round_to(agents, 1),
        other: round_to(other, 1),
    }
}

#[derive(Serialize)]
pub(super) struct LaneActivity {
    pub(super) found: bool,
    processes: usize,
    pub(super) cpu_percent: f64,
    cpu_seconds: Option<f64>,
    // The deepest idle process: the one to stop. Stopping the wrapper that holds the lane
    // would leak the lane.
    idle_pid: Option<i64>,
    idle_name: Option<String>,
    idle_command: Option<String>,
    idle_depth: usize,
    pub(super) wedged: bool,
    // A compile client waits on a busy sccache server. That is a queue, not a wedge.
    pub(super) served: bool,
}

impl LaneActivity {
    fn missing() -> Self {
        Self {
            found: false,
            processes: 0,
            cpu_percent: 0.0,
            cpu_seconds: None,
            idle_pid: None,
            idle_name: None,
            idle_command: None,
            idle_depth: 0,
            wedged: false,
            served: false,
        }
    }
}

/// What the lane holder's process tree is doing, plus its sccache server compiles.
/// `found` false means the holder is not in the table, which is not an idle tree.
pub(super) fn lane_activity(rows: &[PsRow], holder: Option<i64>) -> LaneActivity {
    let tree = Tree::new(rows);
    let Some(holder) = holder.filter(|h| tree.by_pid.contains_key(h)) else {
        return LaneActivity::missing();
    };
    let mut cpu_percent = 0.0;
    let mut cpu_seconds: Option<f64> = None;
    let mut count = 0;
    let mut deepest: Option<(usize, &PsRow)> = None;
    let mut queue = VecDeque::from([(holder, 0)]);
    let mut visited = HashSet::new();
    let mut add = |row: &PsRow, cpu_percent: &mut f64| {
        count += 1;
        *cpu_percent += row.cpu;
        if let Some(s) = row.cpu_seconds {
            cpu_seconds = Some(cpu_seconds.unwrap_or(0.0) + s);
        }
    };
    while let Some((pid, depth)) = queue.pop_front() {
        if !visited.insert(pid) {
            continue;
        }
        let Some(&row) = tree.by_pid.get(&pid) else {
            continue;
        };
        add(row, &mut cpu_percent);
        // The deepest idle process, highest pid first, is where a wedged chain stalls.
        if row.cpu <= IDLE_PERCENT && deepest.is_none_or(|(d, r)| (depth, pid) > (d, r.pid)) {
            deepest = Some((depth, row));
        }
        queue.extend(tree.children(pid).iter().map(|&c| (c, depth + 1)));
    }
    // The compiles handed to the sccache server, whose descendants are counted too.
    let wanted: HashSet<(&str, &str)> = visited
        .iter()
        .filter_map(|pid| client_unit(tree.by_pid.get(pid)?))
        .collect();
    let mut delegated: Vec<i64> = rows
        .iter()
        .filter(|row| !wanted.is_empty() && !visited.contains(&row.pid))
        .filter(|row| compile_unit(&row.command).is_some_and(|u| wanted.contains(&u)))
        .map(|row| row.pid)
        .collect();
    while let Some(pid) = delegated.pop() {
        if !visited.insert(pid) {
            continue;
        }
        if let Some(&row) = tree.by_pid.get(&pid) {
            add(row, &mut cpu_percent);
        }
        delegated.extend(tree.children(pid));
    }
    let served = !wanted.is_empty()
        && rows.iter().any(|row| {
            compile_unit(&row.command).is_some()
                && tree.by_pid.get(&row.ppid).is_some_and(|parent| {
                    exe_name(&parent.command) == "sccache" && !parent.command.trim().contains(' ')
                })
        });
    let idle = deepest.map(|(_, row)| row);
    LaneActivity {
        found: true,
        processes: count,
        cpu_percent: round_to(cpu_percent, 1),
        cpu_seconds: cpu_seconds.map(|s| round_to(s, 2)),
        idle_pid: idle.map(|r| r.pid),
        idle_name: idle.map(|r| exe_name(&r.command)),
        idle_command: idle.map(|r| clip(&r.command)),
        idle_depth: deepest.map_or(0, |(d, _)| d),
        wedged: false,
        served,
    }
}

/// What the machine looks like outside the lanes.
pub(super) struct Outside {
    pub(super) count: usize,
    pub(super) cpu_percent: f64,
    pub(super) rss_mb: f64,
    pub(super) load_per_core: Option<f64>,
    pub(super) load: Option<f64>,
    pub(super) cores: Option<i64>,
    pub(super) pressure: Option<&'static str>,
}

/// How loudly to report unslotted work (`quiet`, `informational` or `alarm`), why, and the
/// machine's condition outside the lanes (`calm`, `strained` or `unread`).
///
/// `alarm` needs a machine in trouble or a large unslotted footprint. Count alone never
/// reaches it. The condition tells a calm `informational` from a strained or unread one.
pub(super) fn alarm_state(
    o: &Outside,
    cfg: &ProcessConfig,
) -> (&'static str, Option<String>, &'static str) {
    if o.count == 0 {
        return ("quiet", None, "calm");
    }
    let signals = Signals {
        overloaded: o
            .load_per_core
            .is_some_and(|l| l >= cfg.alarm_load_per_core),
        starved: o.pressure.is_some() && pressure_rank(o.pressure) >= cfg.alarm_pressure_level,
        heavy_cpu: o.cpu_percent >= cfg.alarm_cpu_percent,
        heavy_rss: o.rss_mb / 1024.0 >= cfg.alarm_rss_gb,
    };
    let triggered = signals.overloaded || signals.starved || signals.heavy_cpu || signals.heavy_rss;
    // The count is a floor on the alarm, never a cause of it.
    if triggered && o.count as i64 >= cfg.alert_unslotted {
        return ("alarm", Some(alarm_sentence(&signals, o)), "strained");
    }
    if triggered {
        let builds = if o.count == 1 { "build" } else { "builds" };
        let why = format!(
            "Machine is under strain, but only {} uncapped {builds} to account for it.",
            o.count
        );
        return ("informational", Some(why), "strained");
    }
    let Some(load) = o.load else {
        return (
            "informational",
            Some("Machine health could not be read.".to_string()),
            "unread",
        );
    };
    let mut calm = format!("Machine healthy: load {load:.0}");
    if let Some(cores) = o.cores.filter(|&c| c != 0) {
        calm += &format!(" on {cores} cores");
    }
    if let Some(pressure) = o.pressure {
        calm += &format!(", memory {pressure}");
    }
    ("informational", Some(calm + "."), "calm")
}

struct Signals {
    overloaded: bool,
    starved: bool,
    heavy_cpu: bool,
    heavy_rss: bool,
}

/// A phrase such as "about 4 of the 12 cores", or None.
fn cores_phrase(cpu_percent: f64, cores: Option<i64>) -> Option<String> {
    let cores = cores.filter(|&c| c != 0)?;
    let used = cpu_percent / 100.0;
    Some(if used < 1.0 {
        format!("less than one of the {cores} cores")
    } else {
        format!("about {used:.0} of the {cores} cores")
    })
}

/// The machine's condition, then what the uncapped builds account for.
fn alarm_sentence(s: &Signals, o: &Outside) -> String {
    let share = cores_phrase(o.cpu_percent, o.cores);
    let held = format!("{:.1} GB", o.rss_mb / 1024.0);
    let pressure = o.pressure.unwrap_or("None");
    let mut condition = Vec::new();
    if s.overloaded {
        let seen = o
            .load
            .map_or("load is high".to_string(), |l| format!("load {l:.0}"));
        condition.push(match o.cores.filter(|&c| c != 0) {
            Some(cores) => format!("{seen} on {cores} cores"),
            None => seen,
        });
    }
    if s.starved {
        condition.push(if s.overloaded {
            format!("memory pressure is {pressure}")
        } else {
            format!("pressure is {pressure}")
        });
    }
    if !condition.is_empty() {
        let head = if s.overloaded {
            "Machine overloaded"
        } else {
            "Machine low on memory"
        };
        let mut sentences = vec![format!("{head}: {}.", condition.join(" and "))];
        // Always name the uncapped share, so the reader sees whether these builds are the cause.
        let mut attributed = Vec::new();
        if let Some(share) = &share {
            attributed.push(format!("using {share}"));
        }
        if s.heavy_rss || share.is_none() {
            attributed.push(format!("holding {held}"));
        }
        if !attributed.is_empty() {
            sentences.push(format!("Uncapped builds are {}.", attributed.join(" and ")));
        }
        return sentences.join(" ");
    }
    let mut own = Vec::new();
    if let Some(share) = share.filter(|_| s.heavy_cpu) {
        own.push(format!("using {share}"));
    }
    if s.heavy_rss || own.is_empty() {
        own.push(format!("holding {held}"));
    }
    format!("Uncapped builds are {}.", own.join(" and "))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::machine::config::InteractiveApp;

    fn cfg() -> ProcessConfig {
        ProcessConfig {
            ttl: 10.0,
            patterns: ["rustc", "cargo", "java GradleDaemon", "/target/debug/deps/"]
                .map(String::from)
                .to_vec(),
            alert_unslotted: 2,
            top: 8,
            wedge_cpu_percent: 1.0,
            alarm_load_per_core: 4.0,
            alarm_cpu_percent: 400.0,
            alarm_rss_gb: 8.0,
            alarm_pressure_level: 4,
            active_cpu_percent: 5.0,
            young_seconds: 180.0,
            remnant_idle_seconds: 600.0,
            daemon_patterns: ["GradleDaemon", "sccache --start-server"]
                .map(String::from)
                .to_vec(),
            gradle_markers: vec!["gradle".to_string()],
            agent_process: "claude".to_string(),
            interactive_apps: vec![InteractiveApp {
                name: "Xcode".to_string(),
                matches: vec!["Xcode.app/Contents/MacOS/Xcode".to_string()],
                label: "Xcode build".to_string(),
                services: vec!["XCBBuildService".to_string()],
            }],
            terminal_markers: vec!["/usr/bin/login".to_string()],
        }
    }

    const TABLE: &str = "  PID  PPID  %CPU ELAPSED      TIME    RSS COMMAND
    1     0   0.0 10-00:00:00 1:00.00  1000 /sbin/launchd
  100     1   0.0 01:00:00  0:01.00  2000 /usr/bin/login -fpl dev
  101   100   0.0 01:00:00  0:01.00  2000 -zsh
  110   101  50.0 10:00  5:00.00  4096 cargo build --manifest-path /w/worktrees/feat-a/Cargo.toml
  111   110 250.0 09:00  20:00.00 8192 rustc --crate-name x -C metadata=abc --out-dir /w/target/deps
  120     1   0.0 02:00:00  0:00.10  1024 cargo test
  200   101   0.0 01:00:00  0:00.10  1024 claude
  201   200  30.0 01:00  0:10.00  2048 cargo check
  300     1   1.0 01:00:00  1:00.00  3000 java -cp x GradleDaemon
  400     1   0.0 01:00:00  0:00.10  1000 /Applications/Xcode.app/Contents/MacOS/Xcode
  401   400  80.0 05:00  1:00.00  4096 XCBBuildService
  500     1   0.0 1:00:00  0:01.00  1000 sccache
  501   500  90.0 01:00  0:30.00  2048 rustc -C metadata=unit --out-dir=/t/deps
  600   101   0.0 2:00:00  0:00.50  1000 bash lane-holder
  601   600   0.0 2:00:00  0:00.50  1000 sccache rustc -C metadata=unit --out-dir=/t/deps
  junk line
";

    #[test]
    fn a_tree_is_listed_children_before_parents() {
        let rows = parse_ps(TABLE);
        let pids: Vec<i64> = deepest_first(&rows, 101).iter().map(|r| r.pid).collect();
        assert_eq!(pids.last(), Some(&101));
        let at = |pid| pids.iter().position(|&p| p == pid).unwrap();
        assert!(at(111) < at(110) && at(201) < at(200) && at(601) < at(600));
        assert_eq!(pids.len(), 7);
        assert!(deepest_first(&rows, 999).is_empty());
    }

    #[test]
    fn a_ps_table_parses_with_its_durations() {
        let rows = parse_ps(TABLE);
        assert_eq!(rows.len(), 15);
        assert_eq!(rows[0].age_seconds, Some(864_000.0));
        assert_eq!(
            rows[4].command,
            "rustc --crate-name x -C metadata=abc --out-dir /w/target/deps"
        );
        assert!(parse_duration("1076:01.65").is_some_and(|s| (s - 64_561.65).abs() < 1e-6));
        assert_eq!(parse_duration("1:2:3:4"), None);
        assert_eq!(parse_duration("x"), None);
    }

    #[test]
    fn executables_and_patterns_match_by_name_not_substring() {
        assert_eq!(exe_name("/usr/bin/cargo build"), "cargo");
        assert_eq!(exe_name("(rustc)"), "rustc");
        assert_eq!(exe_name("()"), "");
        assert_eq!(exe_name("("), "(");
        let patterns = cfg().patterns;
        assert_eq!(matches("zsh -c cargo test", "zsh", &patterns), None);
        assert_eq!(
            matches("java -cp x GradleDaemon", "java", &patterns),
            Some("java GradleDaemon")
        );
        assert_eq!(
            matches("/w/target/debug/deps/x-1", "x-1", &patterns),
            Some("/target/debug/deps/")
        );
        let tests = ["python* -m pytest".to_string()];
        for exe in ["Python", "python3.14"] {
            let run = format!("/opt/{exe} -m pytest tests");
            assert_eq!(matches(&run, exe, &tests), Some("python* -m pytest"));
        }
        assert_eq!(matches("zsh -c python -m pytest", "zsh", &tests), None);
        for other in ["python3 -m http.server", "python3 -m pip install pytest"] {
            assert_eq!(matches(other, "python3", &tests), None);
        }
        let lint = ["java -jar detekt".to_string()];
        let run = "java -Xmx1g -jar /opt/detekt.jar";
        assert_eq!(matches(run, "java", &lint), Some("java -jar detekt"));
        assert_eq!(
            worktree_of("cd /w/worktrees/ /w/worktrees/feat-b/src"),
            Some("feat-b")
        );
        assert_eq!(
            compile_unit("rustc -C metadata=m --out-dir /o"),
            Some(("m", "/o"))
        );
        assert_eq!(compile_unit("rustc --out-dir"), None);
    }

    #[test]
    fn builds_roll_up_to_their_roots_and_take_their_lane() {
        let rows = parse_ps(TABLE);
        let owners = HashMap::from([(101, 2)]);
        let heavy = classify(&rows, &cfg(), &owners, false);
        let summary: Vec<_> = heavy
            .iter()
            .map(|h| (h.pid, h.activity, h.slot, h.cpu))
            .collect();
        assert_eq!(
            summary,
            [
                (110, ACTIVE, Some(2), 300.0),
                // The sccache server compiles it for a client in the lane.
                (501, ACTIVE, Some(2), 90.0),
                (201, ACTIVE, Some(2), 30.0),
                (300, DAEMON, None, 1.0),
                (120, REMNANT, None, 0.0),
            ]
        );
        assert_eq!(heavy[0].worktree.as_deref(), Some("feat-a"));
        assert_eq!((heavy[0].processes, heavy[0].rss_mb), (2, 12.0));
    }

    #[test]
    fn every_process_counts_once_in_the_cpu_split() {
        let rows = parse_ps(&format!(
            "{TABLE}  202 200 4.0 01:00 0:10.00 100 rg needle\n  210 1 6.0 01:00 0:10.00 100 codex\n"
        ));
        let split = |owners: HashMap<i64, i64>| {
            let heavy = classify(&rows, &cfg(), &owners, false);
            cpu_split(&rows, &heavy, &owners, &cfg())
        };
        let parts = |builds, outside, agents, other| CpuSplit {
            builds,
            outside,
            agents,
            other,
        };
        // The cargo an agent runs is work without a lane, and only the agent's own CPU is its.
        assert_eq!(split(HashMap::new()), parts(0.0, 421.0, 10.0, 80.0));
        assert_eq!(
            split(HashMap::from([(110, 1)])),
            parts(300.0, 121.0, 10.0, 80.0)
        );
        // A lane holder's whole tree is the lane's, even an agent in it.
        assert_eq!(
            split(HashMap::from([(101, 1)])),
            parts(424.0, 1.0, 6.0, 80.0)
        );
    }

    #[test]
    fn a_persons_build_is_told_from_an_agents() {
        let rows = parse_ps(&format!(
            "{TABLE}  800 101 0.0 01:00 0:10.00 100 codex\n  801 800 30.0 01:00 0:10.00 100 cargo test\n  \
             810 101 0.0 01:00 0:10.00 100 agy\n  811 810 30.0 01:00 0:10.00 100 cargo test\n"
        ));
        let heavy = classify(&rows, &cfg(), &HashMap::new(), false);
        let refs: Vec<&HeavyProcess> = heavy.iter().collect();
        let builds = interactive_builds(&rows, &refs, &cfg());
        let summary: Vec<_> = builds
            .iter()
            .map(|b| (b.kind.as_str(), b.pid, b.pids.clone()))
            .collect();
        assert_eq!(
            summary,
            [("terminal", 110, vec![110]), ("Xcode", 401, vec![401])]
        );
    }

    #[test]
    fn a_lane_counts_the_compiles_its_sccache_client_hands_to_the_server() {
        let rows = parse_ps(TABLE);
        let act = lane_activity(&rows, Some(600));
        assert!(act.found && act.served);
        assert_eq!((act.processes, act.cpu_percent), (3, 90.0));
        assert_eq!((act.idle_pid, act.idle_depth), (Some(601), 1));
        assert!(!lane_activity(&rows, Some(9999)).found);
        assert!(!lane_activity(&rows, None).found);
    }

    #[test]
    fn a_gradle_lane_presumes_the_busy_daemon_serves_it() {
        let rows = parse_ps(&format!(
            "{TABLE}  700 1 0.0 01:00 0:00.10 100 gradlew assemble\n"
        ));
        assert!(serves_slotted_gradle(
            &rows,
            &HashMap::from([(700, 1)]),
            &cfg()
        ));
        assert!(!serves_slotted_gradle(
            &rows,
            &HashMap::from([(110, 1)]),
            &cfg()
        ));
        assert_eq!(
            subtree_pids(&rows, 100),
            HashSet::from([100, 101, 110, 111, 200, 201, 600, 601])
        );
    }

    #[test]
    fn a_reading_is_busy_by_the_ticks_since_a_recent_one() {
        let start = Instant::now();
        let at = |ticks: Option<(u64, u64)>, seconds| PsReading {
            rows: Vec::new(),
            load: None,
            cores: 12,
            load_per_core: None,
            cpu_busy: None,
            pressure: None,
            memory: Memory::default(),
            ticks: ticks.map(|(busy, idle)| CpuTicks { busy, idle }),
            taken: start + Duration::from_secs(seconds),
        };
        let first = at(Some((100, 100)), 0);
        let busy = |next: PsReading, before| next.since(before, 10.0).cpu_busy;
        assert_eq!(busy(at(Some((175, 125)), 10), Some(&first)), Some(75.0));
        assert_eq!(busy(at(Some((175, 125)), 60), Some(&first)), Some(75.0));
        // Nothing to compare with: no reading before, a long past one, or an unreadable one.
        assert_eq!(busy(at(Some((175, 125)), 10), None), None);
        assert_eq!(busy(at(Some((175, 125)), 61), Some(&first)), None);
        assert_eq!(busy(at(None, 10), Some(&first)), None);
        assert_eq!(busy(at(Some((175, 125)), 10), Some(&at(None, 0))), None);
    }

    #[test]
    fn only_a_strained_machine_with_enough_builds_alarms() {
        let at = |count, cpu_percent, load_per_core, pressure| Outside {
            count,
            cpu_percent,
            rss_mb: 2048.0,
            load_per_core,
            load: Some(60.0),
            cores: Some(12),
            pressure,
        };
        let c = cfg();
        assert_eq!(
            alarm_state(&at(0, 0.0, None, None), &c),
            ("quiet", None, "calm")
        );
        let (level, why, condition) = alarm_state(&at(3, 450.0, Some(5.0), Some("critical")), &c);
        assert_eq!((level, condition), ("alarm", "strained"));
        assert_eq!(
            why.unwrap(),
            "Machine overloaded: load 60 on 12 cores and memory pressure is critical. \
             Uncapped builds are using about 4 of the 12 cores."
        );
        let (_, why, _) = alarm_state(&at(3, 450.0, Some(1.0), None), &c);
        assert_eq!(
            why.unwrap(),
            "Uncapped builds are using about 4 of the 12 cores."
        );
        let (level, why, _) = alarm_state(&at(1, 450.0, Some(1.0), None), &c);
        assert_eq!(level, "informational");
        assert_eq!(
            why.unwrap(),
            "Machine is under strain, but only 1 uncapped build to account for it."
        );
        let (_, why, condition) = alarm_state(&at(1, 10.0, Some(1.0), Some("normal")), &c);
        assert_eq!(
            (why.unwrap().as_str(), condition),
            (
                "Machine healthy: load 60 on 12 cores, memory normal.",
                "calm"
            )
        );
        let mut unread = at(1, 10.0, None, None);
        unread.load = None;
        assert_eq!(alarm_state(&unread, &c).2, "unread");
    }
}
