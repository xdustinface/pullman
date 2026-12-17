//! A device pool: one `lease-<key>` file per lease, its lines laid out as the pool says.
//!
//! The owner is the line the `pid` field names, and whether it lives decides whether a lease
//! is held or leaked. A pool with a `queue_dir` also lists who waits for a lease.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::machine::config::PoolConfig;
use crate::machine::slots::{Waiter, cmp_f64};
use crate::machine::{as_float, as_int, files_with_prefix, pid_alive, read_lines};

const PREFIX: &str = "lease-";
// A queue ticket's file prefix, and the priority it carries.
const QUEUE_PREFIXES: [(&str, &str); 2] = [("urgent-", "trunk-red"), ("wait-", "normal")];

#[derive(Serialize)]
struct Lease {
    key: String,
    owner: Option<i64>,
    since: Option<f64>,
    alive: Option<bool>,
    extra: BTreeMap<String, String>,
    malformed: Option<String>,
}

#[derive(Serialize)]
pub(super) struct Leases {
    dir: PathBuf,
    exists: bool,
    key: String,
    fields: Vec<String>,
    leases: Vec<Lease>,
    waiters: Vec<Waiter>,
}

pub(super) fn read(cfg: &PoolConfig) -> Leases {
    let fields = or_default(&cfg.fields, &["pid", "epoch"]);
    let exists = cfg.dir.is_dir();
    let leases = if exists {
        files_with_prefix(&cfg.dir, PREFIX)
            .iter()
            .map(|p| lease(p, &fields))
            .collect()
    } else {
        Vec::new()
    };
    Leases {
        dir: cfg.dir.clone(),
        exists,
        key: cfg.key.clone(),
        waiters: waiters(cfg),
        fields,
        leases,
    }
}

fn or_default(fields: &[String], default: &[&str]) -> Vec<String> {
    if fields.is_empty() {
        default.iter().map(|f| f.to_string()).collect()
    } else {
        fields.to_vec()
    }
}

/// The file's lines by the field each one is. Later fields win a repeated name.
fn values(fields: &[String], lines: Vec<String>) -> BTreeMap<String, String> {
    fields.iter().cloned().zip(lines).collect()
}

fn lease(path: &Path, fields: &[String]) -> Lease {
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy().into_owned())
        .unwrap_or_default();
    let key = name[PREFIX.len()..].to_string();
    let Some(lines) = read_lines(path, fields.len()) else {
        return Lease {
            key,
            owner: None,
            since: None,
            alive: None,
            extra: BTreeMap::new(),
            malformed: Some("the lease file could not be read".to_string()),
        };
    };
    let values = values(fields, lines);
    let read = |k: &str| values.get(k).map_or("", String::as_str);
    let owner = as_int(read("pid"));
    let since = as_float(read("epoch"));
    let mut notes = Vec::new();
    if owner.is_none() {
        notes.push("the owner pid is unreadable");
    }
    if since.is_none() && fields.iter().any(|f| f == "epoch") {
        notes.push("the lease has no readable start time");
    }
    let extra = values
        .iter()
        .filter(|(k, v)| k.as_str() != "pid" && k.as_str() != "epoch" && !v.is_empty())
        .map(|(k, v)| (k.clone(), v.clone()))
        .collect();
    Lease {
        key,
        owner,
        since,
        alive: pid_alive(owner),
        extra,
        malformed: (!notes.is_empty()).then(|| notes.join(", ")),
    }
}

fn waiter(
    cfg: &PoolConfig,
    path: &Path,
    fields: &[String],
    priority: &'static str,
) -> Option<Waiter> {
    let name = path.file_name()?.to_string_lossy();
    let pid = as_int(name.split_once('-')?.1)?;
    // A ticket goes the moment its waiter is admitted, so a missing one is not news.
    let values = values(fields, read_lines(path, fields.len())?);
    let read = |k: &str| values.get(k).map_or("", String::as_str);
    if cfg
        .queue_kind
        .as_deref()
        .is_some_and(|kind| read("kind") != kind)
    {
        return None;
    }
    let mut w = Waiter::new(pid, pid_alive(Some(pid)) == Some(true));
    w.arrival = as_float(read("epoch"));
    w.priority = priority;
    w.worktree = Some(read("worktree").to_string()).filter(|t| !t.is_empty());
    w.label = w
        .worktree
        .as_deref()
        .and_then(|t| Path::new(t).file_name())
        .map(|n| n.to_string_lossy().into_owned());
    w.deadline = w.arrival.zip(as_float(read("limit"))).map(|(a, l)| a + l);
    w.malformed = w.arrival.is_none().then(|| "no arrival time".to_string());
    Some(w)
}

/// The queue, urgent first, then by arrival. It has no admission order of its own.
fn waiters(cfg: &PoolConfig) -> Vec<Waiter> {
    let Some(queue) = &cfg.queue_dir else {
        return Vec::new();
    };
    let fields = or_default(&cfg.queue_fields, &["epoch"]);
    let mut found: Vec<Waiter> = QUEUE_PREFIXES
        .iter()
        .flat_map(|(prefix, priority)| {
            files_with_prefix(queue, prefix)
                .into_iter()
                .filter_map(|p| waiter(cfg, &p, &fields, priority))
                .collect::<Vec<_>>()
        })
        .collect();
    found.sort_by(|a, b| {
        (!a.alive)
            .cmp(&!b.alive)
            .then((a.priority != "trunk-red").cmp(&(b.priority != "trunk-red")))
            .then(cmp_f64(a.arrival.or(Some(0.0)), b.arrival.or(Some(0.0))))
            .then(a.pid.cmp(&b.pid))
    });
    found
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::fs;
    use std::process;

    use super::*;
    use crate::machine::config::Kind;

    #[test]
    fn leases_and_their_queue_read_by_the_pools_fields() {
        let root = env::temp_dir().join(format!("pullman-leases-{}", process::id()));
        let (dir, queue) = (root.join("leases"), root.join("queue"));
        fs::create_dir_all(&dir).unwrap();
        fs::create_dir_all(&queue).unwrap();
        let me = process::id();
        fs::write(dir.join("lease-sim-1"), format!("iPhone 15\n{me}\n100\n")).unwrap();
        fs::write(dir.join("lease-sim-2"), "iPad\nnope\n").unwrap();
        fs::write(
            queue.join(format!("wait-{me}")),
            "100\n60\n/w/feat-a\nsim\n",
        )
        .unwrap();
        fs::write(queue.join("urgent-1"), "200\n\n/w/fix\nsim\n").unwrap();
        fs::write(queue.join("wait-2"), "50\n\n/w/other\nemu\n").unwrap();
        let cfg = PoolConfig {
            kind: Kind::Leases,
            name: "sims".to_string(),
            dir: dir.clone(),
            total: 0,
            reserve: 0,
            key: "device".to_string(),
            fields: ["model", "pid", "epoch"].map(String::from).to_vec(),
            queue_dir: Some(queue),
            queue_fields: ["epoch", "limit", "worktree", "kind"]
                .map(String::from)
                .to_vec(),
            queue_kind: Some("sim".to_string()),
            long_hold_seconds: 1800.0,
            typical_samples: 8,
            history_lines: 5000,
        };
        let read = read(&cfg);
        assert_eq!(read.leases[0].key, "sim-1");
        assert_eq!(
            (read.leases[0].owner, read.leases[0].alive),
            (Some(i64::from(me)), Some(true))
        );
        assert_eq!(
            read.leases[0].extra.get("model").map(String::as_str),
            Some("iPhone 15")
        );
        assert_eq!(
            read.leases[1].malformed.as_deref(),
            Some("the owner pid is unreadable, the lease has no readable start time")
        );
        let queued: Vec<_> = read
            .waiters
            .iter()
            .map(|w| (w.pid, w.priority, w.label.as_deref()))
            .collect();
        assert_eq!(
            queued,
            [
                (1, "trunk-red", Some("fix")),
                (i64::from(me), "normal", Some("feat-a"))
            ]
        );
        assert_eq!(
            (read.waiters[0].deadline, read.waiters[1].deadline),
            (None, Some(160.0))
        );
        fs::remove_dir_all(&root).unwrap();
    }
}
