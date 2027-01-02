//! What the operating system says about the machine: its load, its cores, how busy they are,
//! its memory and the pressure on it, and which parent an orphaned process gets.

use std::collections::HashSet;
#[cfg(target_os = "macos")]
use std::ffi::CStr;
use std::fs;
#[cfg(target_os = "macos")]
use std::mem;
use std::os::unix::fs::MetadataExt;
use std::path::Path;
#[cfg(target_os = "macos")]
use std::ptr;
#[cfg(target_os = "macos")]
use std::sync::OnceLock;

use serde::Serialize;

use crate::machine::processes::PsRow;
use crate::machine::round_to;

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
    sysctl::<libc::c_int>(c"kern.memorystatus_vm_pressure_level").map(i64::from)
}

/// The kernel's value called `name`. `T` must be the plain C type the kernel keeps it as.
#[cfg(target_os = "macos")]
fn sysctl<T: Copy>(name: &CStr) -> Option<T> {
    let mut value: T = unsafe { mem::zeroed() };
    let mut size = size_of::<T>();
    let read = unsafe {
        libc::sysctlbyname(
            name.as_ptr(),
            (&raw mut value).cast(),
            &raw mut size,
            ptr::null_mut(),
            0,
        )
    };
    (read == 0 && size == size_of::<T>()).then_some(value)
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

/// The machine's memory in MB. Each part is None when the system cannot say.
#[derive(Clone, Copy, Debug, Default, PartialEq, Serialize)]
pub(super) struct Memory {
    pub(super) total_mb: Option<u64>,
    /// What programs and the system hold. Cached files, which are given up on demand, are left out.
    pub(super) used_mb: Option<u64>,
    /// How much has been moved out to disk.
    pub(super) swap_mb: Option<u64>,
}

pub(super) fn memory() -> Memory {
    if cfg!(target_os = "macos") {
        darwin_memory()
    } else if cfg!(target_os = "linux") {
        fs::read_to_string("/proc/meminfo").map_or_else(|_| Memory::default(), |raw| meminfo(&raw))
    } else {
        Memory::default()
    }
}

const MB: u64 = 1024 * 1024;

#[cfg(target_os = "macos")]
fn darwin_memory() -> Memory {
    let total: Option<u64> = sysctl(c"hw.memsize");
    let swap: Option<libc::xsw_usage> = sysctl(c"vm.swapusage");
    Memory {
        total_mb: total.map(|b| b / MB),
        used_mb: darwin_used().map(|b| b / MB),
        swap_mb: swap.map(|s| s.xsu_used / MB),
    }
}

#[cfg(not(target_os = "macos"))]
fn darwin_memory() -> Memory {
    Memory::default()
}

/// The bytes in use as Activity Monitor counts them: the apps' own pages, the wired ones and
/// the compressed ones.
#[cfg(target_os = "macos")]
fn darwin_used() -> Option<u64> {
    let mut info: libc::vm_statistics64 = unsafe { mem::zeroed() };
    let mut count = libc::HOST_VM_INFO64_COUNT;
    let read = unsafe {
        libc::host_statistics64(
            mach_host(),
            libc::HOST_VM_INFO64,
            (&raw mut info).cast(),
            &raw mut count,
        )
    };
    let page = u64::try_from(unsafe { libc::sysconf(libc::_SC_PAGESIZE) }).ok()?;
    let apps = u64::from(info.internal_page_count).saturating_sub(info.purgeable_count.into());
    let pages = apps + u64::from(info.wire_count) + u64::from(info.compressor_page_count);
    (read == libc::KERN_SUCCESS).then_some(pages * page)
}

/// Memory from `/proc/meminfo`, whose lines read `MemTotal:       32768000 kB`.
fn meminfo(raw: &str) -> Memory {
    let kb = |name: &str| -> Option<u64> {
        raw.lines()
            .find_map(|l| l.strip_prefix(name)?.strip_prefix(':'))
            .and_then(|rest| rest.split_whitespace().next()?.parse().ok())
    };
    let less = |all: Option<u64>, free: Option<u64>| Some(all?.saturating_sub(free?) / 1024);
    Memory {
        total_mb: kb("MemTotal").map(|kb| kb / 1024),
        used_mb: less(kb("MemTotal"), kb("MemAvailable")),
        swap_mb: less(kb("SwapTotal"), kb("SwapFree")),
    }
}

/// The load averages over one, five and fifteen minutes.
pub(super) fn load() -> Option<[f64; 3]> {
    let mut load = [0.0; 3];
    (unsafe { libc::getloadavg(load.as_mut_ptr(), 3) } == 3).then_some(load)
}

pub(super) fn cores() -> i64 {
    (unsafe { libc::sysconf(libc::_SC_NPROCESSORS_ONLN) } as i64).max(1)
}

/// The core time spent busy and idle since boot, in clock ticks.
#[derive(Clone, Copy, Debug, PartialEq)]
pub(super) struct CpuTicks {
    pub(super) busy: u64,
    pub(super) idle: u64,
}

impl CpuTicks {
    /// The percent of core time spent busy since `before`. None when a counter went
    /// backwards, as the 32-bit counters of macOS do when they wrap.
    pub(super) fn busy_since(self, before: CpuTicks) -> Option<f64> {
        let busy = self.busy.checked_sub(before.busy)?;
        let idle = self.idle.checked_sub(before.idle)?;
        (busy + idle > 0).then(|| round_to(100.0 * busy as f64 / (busy + idle) as f64, 1))
    }
}

/// The cores' busy and idle time, or None when the system cannot say.
///
/// Two readings say how busy the cores were between them. A load average cannot say that:
/// it counts the threads that want a core, so it passes the core count on a machine whose
/// cores still have time to spare.
pub(super) fn cpu_ticks() -> Option<CpuTicks> {
    if cfg!(target_os = "macos") {
        darwin_cpu_ticks()
    } else if cfg!(target_os = "linux") {
        proc_stat_ticks(&fs::read_to_string("/proc/stat").ok()?)
    } else {
        None
    }
}

/// This machine's port. Kept, since every `mach_host_self` adds a reference to it.
#[cfg(target_os = "macos")]
fn mach_host() -> libc::mach_port_t {
    static HOST: OnceLock<libc::mach_port_t> = OnceLock::new();
    // `libc` points at the `mach2` crate, which is not worth a dependency for one call.
    #[allow(deprecated)]
    *HOST.get_or_init(|| unsafe { libc::mach_host_self() })
}

#[cfg(target_os = "macos")]
fn darwin_cpu_ticks() -> Option<CpuTicks> {
    let mut info: libc::host_cpu_load_info = unsafe { mem::zeroed() };
    let mut count = libc::HOST_CPU_LOAD_INFO_COUNT;
    let read = unsafe {
        libc::host_statistics(
            mach_host(),
            libc::HOST_CPU_LOAD_INFO,
            (&raw mut info).cast(),
            &raw mut count,
        )
    };
    let [user, system, idle, nice] = info.cpu_ticks.map(u64::from);
    (read == libc::KERN_SUCCESS && count == libc::HOST_CPU_LOAD_INFO_COUNT).then_some(CpuTicks {
        busy: user + system + nice,
        idle,
    })
}

#[cfg(not(target_os = "macos"))]
fn darwin_cpu_ticks() -> Option<CpuTicks> {
    None
}

/// Busy and idle ticks from the `cpu` line of `/proc/stat`, which sums every core.
fn proc_stat_ticks(raw: &str) -> Option<CpuTicks> {
    let mut words = raw.lines().next()?.split_whitespace();
    if words.next() != Some("cpu") {
        return None;
    }
    // Guest time is counted in user already, so the fields after steal are left out.
    let fields: Vec<u64> = words
        .take(8)
        .map(|w| w.parse().ok())
        .collect::<Option<_>>()?;
    // An old kernel leaves the fields after idle out.
    let [user, nice, system, idle] = *fields.get(..4)? else {
        return None;
    };
    let iowait = fields.get(4).copied().unwrap_or(0);
    let interrupts_and_steal: u64 = fields.iter().skip(5).sum();
    Some(CpuTicks {
        busy: user + nice + system + interrupts_and_steal,
        idle: idle + iowait,
    })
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
    fn meminfo_gives_the_memory_held_and_swapped() {
        let raw = "MemTotal:       32768000 kB\nMemFree:          100000 kB\n\
                   MemAvailable:   12288000 kB\nSwapTotal:       8192000 kB\nSwapFree:        2048000 kB\n";
        let all = Memory {
            total_mb: Some(32_000),
            used_mb: Some(20_000),
            swap_mb: Some(6_000),
        };
        assert_eq!(meminfo(raw), all);
        // A line the kernel leaves out is unknown, never zero.
        let total = Memory {
            total_mb: Some(1),
            ..Memory::default()
        };
        assert_eq!(meminfo("MemTotal: 1024 kB\n"), total);
    }

    #[test]
    fn the_cpu_line_of_proc_stat_gives_busy_and_idle_ticks() {
        let ticks = |busy, idle| Some(CpuTicks { busy, idle });
        // Waiting on a disk is idle time, and guest time is in user already.
        let full = "cpu  100 20 30 800 50 4 3 2 60 5\ncpu0 50 10 15 400 25 0 0 0 0 0\n";
        assert_eq!(proc_stat_ticks(full), ticks(159, 850));
        assert_eq!(proc_stat_ticks("cpu 100 20 30 800\n"), ticks(150, 800));
        for unread in ["", "cpu 1 2 3\n", "cpu a b c d\n", "intr 1 2 3 4 5\n"] {
            assert_eq!(proc_stat_ticks(unread), None, "{unread:?}");
        }
    }

    #[test]
    fn two_readings_give_the_busy_share_between_them() {
        let at = |busy, idle| CpuTicks { busy, idle };
        assert_eq!(at(175, 125).busy_since(at(100, 100)), Some(75.0));
        assert_eq!(at(101, 102).busy_since(at(100, 100)), Some(33.3));
        // A wrapped counter and an unchanged one say nothing.
        assert_eq!(at(90, 125).busy_since(at(100, 100)), None);
        assert_eq!(at(175, 90).busy_since(at(100, 100)), None);
        assert_eq!(at(100, 100).busy_since(at(100, 100)), None);
    }

    #[test]
    fn the_machine_reports_its_load_and_cores() {
        assert!(load().is_some());
        assert!(cores() >= 1);
        if cfg!(any(target_os = "macos", target_os = "linux")) {
            assert!(cpu_ticks().is_some_and(|t| t.busy + t.idle > 0));
            let m = memory();
            assert!(m.used_mb > Some(0) && m.used_mb <= m.total_mb, "{m:?}");
            assert!(m.swap_mb.is_some());
        }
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
