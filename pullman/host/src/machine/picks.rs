//! A lane pool's picks: the worktrees a person chose to build next, in order.
//!
//! They sit in `.next` beside the pool's lanes, one `<worktree>\t<epoch last seen>` line each.
//! A lane script that ranks by them creates the file, so a pool without one cannot be ordered.

use std::fs::{self, OpenOptions};
use std::io;
use std::path::{Path, PathBuf};

use crate::machine::epoch;

const FILE: &str = ".next";
/// How long a pick lasts without its worktree queueing a build, in seconds.
const IDLE_SECONDS: f64 = 7200.0;
/// How old a pick's last sighting may get before its own waiter renews it, in seconds.
const RENEW_SECONDS: f64 = 60.0;

pub(super) fn path(dir: &Path) -> PathBuf {
    dir.join(FILE)
}

/// Creates the file empty, which tells every page that this pool's queue can be ordered.
pub(super) fn offer(dir: &Path) -> io::Result<()> {
    OpenOptions::new()
        .create(true)
        .append(true)
        .open(path(dir))
        .map(|_| ())
}

/// The picked worktrees in order, or None when the pool's queue cannot be ordered.
pub(super) fn read(dir: &Path) -> Option<Vec<String>> {
    let now = epoch();
    Some(
        entries(dir)?
            .into_iter()
            .filter(|(_, seen)| now - seen < IDLE_SECONDS)
            .map(|(worktree, _)| worktree)
            .collect(),
    )
}

/// The lines of the file with every pick in `worktrees`, in order, seen now.
pub(super) fn lines(worktrees: &[String]) -> Vec<String> {
    let now = epoch();
    worktrees.iter().map(|w| line(w, now)).collect()
}

/// The lines of the file with the pick of `worktree` seen now, or None when it is not due.
pub(super) fn renewed(dir: &Path, worktree: &str) -> Option<Vec<String>> {
    let now = epoch();
    let entries = entries(dir)?;
    let (_, seen) = entries.iter().find(|(w, _)| w == worktree)?;
    (now - seen >= RENEW_SECONDS).then(|| {
        entries
            .iter()
            .map(|(w, seen)| line(w, if w == worktree { now } else { *seen }))
            .collect()
    })
}

fn entries(dir: &Path) -> Option<Vec<(String, f64)>> {
    let raw = fs::read(path(dir)).ok()?;
    Some(
        String::from_utf8_lossy(&raw)
            .lines()
            .filter_map(|l| {
                let (worktree, seen) = l.split_once('\t')?;
                Some((worktree.to_string(), seen.trim().parse().ok()?))
            })
            .collect(),
    )
}

fn line(worktree: &str, seen: f64) -> String {
    format!("{worktree}\t{}", seen as i64)
}

/// Why `worktrees` cannot be a pool's picks, if they cannot.
pub(super) fn fault(worktrees: &[String]) -> Option<String> {
    for (i, worktree) in worktrees.iter().enumerate() {
        if !Path::new(worktree).is_absolute() {
            return Some(format!("{worktree:?} is not an absolute path"));
        }
        if worktree.contains(['\t', '\n', '\r']) {
            return Some(format!("{worktree:?} holds a tab or a line break"));
        }
        if worktrees[..i].contains(worktree) {
            return Some(format!("{worktree} is named twice"));
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::process;

    use super::*;

    fn paths(names: &[&str]) -> Vec<String> {
        names.iter().map(|n| (*n).to_string()).collect()
    }

    #[test]
    fn picks_are_read_in_order_until_they_go_idle() {
        let dir = env::temp_dir().join(format!("pullman-picks-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        assert_eq!(read(&dir), None, "no file, so nothing can be ordered");
        offer(&dir).unwrap();
        assert_eq!(read(&dir), Some(vec![]));
        let now = epoch() as i64;
        let (old, idle) = (now - 100, now - 7300);
        let text = format!("/w/b c\t{old}\n/w/gone\t{idle}\ntorn\n/w/a\t{now}\n");
        fs::write(path(&dir), text).unwrap();
        offer(&dir).unwrap();
        assert_eq!(read(&dir), Some(paths(&["/w/b c", "/w/a"])));
        let renewed = |w| renewed(&dir, w);
        assert_eq!(renewed("/w/a"), None, "seen a moment ago");
        assert_eq!(renewed("/w/none"), None);
        let lines = renewed("/w/b c").unwrap();
        assert!(!lines[0].ends_with(&old.to_string()));
        assert_eq!(
            lines[1..],
            [format!("/w/gone\t{idle}"), format!("/w/a\t{now}")]
        );
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn only_absolute_paths_named_once_can_be_picked() {
        assert_eq!(fault(&paths(&["/w/a", "/w/b"])), None);
        assert_eq!(fault(&[]), None);
        for (names, why) in [
            (&["w/a"][..], "absolute"),
            (&["/w/a\tb"], "tab"),
            (&["/w/a", "/w/a"], "twice"),
        ] {
            assert!(fault(&paths(names)).unwrap().contains(why));
        }
    }
}
