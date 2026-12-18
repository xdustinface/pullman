//! What the operating system says about the machine: its load, its cores and its memory
//! pressure, and which parent an orphaned process gets.

use std::collections::HashSet;
use std::fs;
#[cfg(target_os = "macos")]
use std::mem;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
#[cfg(target_os = "macos")]
use std::ptr;

use crate::machine::processes::PsRow;

// Darwin's memory pressure levels, which a Linux reading is mapped onto.
const NORMAL: i64 = 1;
const WARNING: i64 = 2;
const CRITICAL: i64 = 4;
// `/proc/pressure/memory` averages over ten seconds that mark each level.
const PSI_WARNING_SOME: f64 = 10.0;
const PSI_CRITICAL_SOME: f64 = 40.0;
const PSI_CRITICAL_FULL: f64 = 10.0;

/// The pressure level's name, or None when the system cannot say. Unknown never reads as fine.
pub(super) fn memory_pressure() -> Option<&'static str> {
    let level = if cfg!(target_os = "macos") {
        darwin_pressure()
    } else if cfg!(target_os = "linux") {
        psi_level(&fs::read_to_string("/proc/pressure/memory").ok()?)
    } else {
        None
    };
    pressure_name(level?)
}

pub(super) fn pressure_name(level: i64) -> Option<&'static str> {
    match level {
        NORMAL => Some("normal"),
        WARNING => Some("warning"),
        CRITICAL => Some("critical"),
        _ => None,
    }
}

/// The numeric level of a pressure name, or 0 when it is unknown.
pub(super) fn pressure_rank(name: Option<&str>) -> i64 {
    match name {
        Some("normal") => NORMAL,
        Some("warning") => WARNING,
        Some("critical") => CRITICAL,
        _ => 0,
    }
}

#[cfg(target_os = "macos")]
fn darwin_pressure() -> Option<i64> {
    let mut level: libc::c_int = 0;
    let mut size = size_of::<libc::c_int>();
    let name = c"kern.memorystatus_vm_pressure_level";
    let read = unsafe {
        libc::sysctlbyname(
            name.as_ptr(),
            (&raw mut level).cast(),
            &raw mut size,
            ptr::null_mut(),
            0,
        )
    };
    (read == 0).then_some(i64::from(level))
}

#[cfg(not(target_os = "macos"))]
fn darwin_pressure() -> Option<i64> {
    None
}

/// A Linux `/proc/pressure/memory` reading as one of Darwin's three levels.
fn psi_level(raw: &str) -> Option<i64> {
    let mut some = None;
    let mut full = 0.0;
    for line in raw.lines() {
        let mut words = line.split_whitespace();
        let kind = words.next();
        let avg = words.find_map(|w| w.strip_prefix("avg10=")?.parse::<f64>().ok());
        match (kind, avg) {
            (Some("some"), Some(avg)) => some = Some(avg),
            (Some("full"), Some(avg)) => full = avg,
            _ => {}
        }
    }
    let some = some?;
    Some(if some >= PSI_CRITICAL_SOME || full >= PSI_CRITICAL_FULL {
        CRITICAL
    } else if some >= PSI_WARNING_SOME {
        WARNING
    } else {
        NORMAL
    })
}

/// The load averages over one, five and fifteen minutes.
pub(super) fn load() -> Option<[f64; 3]> {
    let mut load = [0.0; 3];
    (unsafe { libc::getloadavg(load.as_mut_ptr(), 3) } == 3).then_some(load)
}

pub(super) fn cores() -> i64 {
    (unsafe { libc::sysconf(libc::_SC_NPROCESSORS_ONLN) } as i64).max(1)
}

/// When process `pid` started, in epoch seconds, or None when the system cannot say.
pub(super) fn process_start(pid: i64) -> Option<f64> {
    let pid = libc::pid_t::try_from(pid).ok().filter(|&p| p > 0)?;
    if cfg!(target_os = "linux") {
        linux_start(pid)
    } else {
        darwin_start(pid)
    }
}

#[cfg(target_os = "macos")]
fn darwin_start(pid: libc::pid_t) -> Option<f64> {
    let mut info: libc::proc_bsdinfo = unsafe { mem::zeroed() };
    let size = libc::c_int::try_from(size_of::<libc::proc_bsdinfo>()).ok()?;
    let read =
        unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDTBSDINFO, 0, (&raw mut info).cast(), size) };
    (read == size).then(|| info.pbi_start_tvsec as f64 + info.pbi_start_tvusec as f64 / 1e6)
}

#[cfg(not(target_os = "macos"))]
fn darwin_start(_pid: libc::pid_t) -> Option<f64> {
    None
}

/// Reads the start from `/proc`: clock ticks after boot, in the field after the command.
fn linux_start(pid: libc::pid_t) -> Option<f64> {
    let stat = fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
    // The command is in parentheses and may hold spaces, so fields count from its end.
    let after = &stat[stat.rfind(')')? + 1..];
    let ticks: f64 = after.split_whitespace().nth(19)?.parse().ok()?;
    let boot: f64 = fs::read_to_string("/proc/stat")
        .ok()?
        .lines()
        .find_map(|l| l.strip_prefix("btime ")?.trim().parse().ok())?;
    let per_second = unsafe { libc::sysconf(libc::_SC_CLK_TCK) };
    (per_second > 0).then(|| boot + ticks / per_second as f64)
}

/// The parent pids a process has once whatever started it has exited.
///
/// On macOS that is launchd. On Linux an orphan goes to the nearest subreaper, which in a
/// desktop session is the user's own `systemd --user`, found by its command and its owner.
pub(super) fn orphan_parents(rows: &[PsRow]) -> HashSet<i64> {
    let mut parents = HashSet::from([0, 1]);
    if cfg!(target_os = "linux") {
        let uid = unsafe { libc::getuid() };
        for row in rows {
            let mut words = row.command.split_whitespace();
            let systemd = words
                .next()
                .is_some_and(|w| Path::new(w).file_name().is_some_and(|n| n == "systemd"));
            let owned = fs::metadata(format!("/proc/{}", row.pid)).is_ok_and(|m| m.uid() == uid);
            if systemd && words.any(|w| w == "--user") && owned {
                parents.insert(row.pid);
            }
        }
    }
    parents
}

#[cfg(test)]
mod tests {
    use std::process;
    use std::time::{SystemTime, UNIX_EPOCH};

    use super::*;

    #[test]
    fn a_linux_pressure_reading_maps_onto_darwins_levels() {
        let reading = |some: f64, full: f64| {
            format!("some avg10={some} avg60=0.00 total=1\nfull avg10={full} avg60=0.00 total=1\n")
        };
        assert_eq!(psi_level(&reading(1.0, 0.0)), Some(NORMAL));
        assert_eq!(psi_level(&reading(12.0, 0.0)), Some(WARNING));
        assert_eq!(psi_level(&reading(41.0, 0.0)), Some(CRITICAL));
        assert_eq!(psi_level(&reading(1.0, 11.0)), Some(CRITICAL));
        assert_eq!(psi_level(""), None);
        assert_eq!(pressure_name(WARNING), Some("warning"));
        assert_eq!(pressure_name(3), None);
        assert_eq!(pressure_rank(Some("critical")), CRITICAL);
        assert_eq!(pressure_rank(None), 0);
    }

    #[test]
    fn the_machine_reports_its_load_and_cores() {
        assert!(load().is_some());
        assert!(cores() >= 1);
        assert!(memory_pressure().is_none_or(|p| pressure_rank(Some(p)) > 0));
    }

    #[test]
    fn a_process_started_before_now_and_a_missing_one_has_no_start() {
        let now = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap()
            .as_secs_f64();
        let mine = process_start(i64::from(process::id())).unwrap();
        assert!(mine <= now && mine > now - 3600.0, "{mine} vs {now}");
        assert_eq!(process_start(0), None);
        assert_eq!(process_start(i64::from(i32::MAX)), None);
    }
}
