//! The readings joined into the panels a board's snapshot gives the page: the first lane pool
//! as `lanes` and `history`, the others as `lanes_extra`, the device pools as `pools`, and the
//! builds running outside the lanes as `processes`.

use std::collections::{HashMap, HashSet};

use serde::Serialize;
use serde_json::{Map, Value, json};

use crate::machine::config::{Kind, MachineConfig, PoolConfig, ProcessConfig};
use crate::machine::platform::process_start;
use crate::machine::processes::{
    self, ACTIVE, DAEMON, HeavyProcess, InteractiveBuild, LaneActivity, Outside, PsReading, PsRow,
    REMNANT, SERVING,
};
use crate::machine::slots::{self, HistoryReading, Lanes};
use crate::machine::vitals::Sample;
use crate::machine::{Entry, leases, round_to};
use crate::panel::Panel;

const LANES_TITLE: &str = "build lanes";
const OUTSIDE_TITLE: &str = "outside the lanes";
const DEVICES_TITLE: &str = "device pools";
const NO_LANES: &str =
    "no build-lane pool is configured, so how busy this machine is cannot be shown";
const NO_PROCESSES: &str =
    "process reporting is off, so builds running outside the lane cap are not shown";

impl Panel {
    /// A panel of a cached reading, which has data even before its first reading arrives.
    fn cached<T>(name: &str, title: &str, entry: &Entry<T>, ttl: f64, data: Value) -> Self {
        Self {
            ok: entry.error.is_none() && entry.value.is_some(),
            ts: entry.ts,
            stale: entry.stale,
            error: entry.error.clone(),
            ..Self::read(name.to_string(), title, 0.0, ttl, data)
        }
    }

    /// A panel of further panels, as present as any of them is.
    fn group(name: &str, title: &str, panels: Vec<Panel>, reason: &str) -> Self {
        Self {
            name: name.to_string(),
            title: title.to_string(),
            present: !panels.is_empty(),
            ok: panels.iter().all(|p| p.ok),
            ts: panels.iter().filter_map(|p| p.ts).reduce(f64::min),
            stale: false,
            error: None,
            reason: panels.is_empty().then(|| reason.to_string()),
            ttl: None,
            data: to_value(&panels),
        }
    }
}

fn to_value<T: Serialize + ?Sized>(value: &T) -> Value {
    serde_json::to_value(value).unwrap_or(Value::Null)
}

/// The build work on the machine, told apart by who holds a lane.
struct Work {
    heavy: Vec<HeavyProcess>,
    /// Each lane holder's pid and its lane.
    owners: HashMap<i64, i64>,
    /// A person's own builds. The first `shown` are drawn in free reserved lanes.
    interactive: Vec<InteractiveBuild>,
    shown: usize,
    /// Every process of the builds drawn in those lanes.
    claimed: HashSet<i64>,
    lanes_known: bool,
}

impl Work {
    fn read(cfg: &ProcessConfig, rows: &[PsRow], primary: Option<&Pool>, extra: &[Pool]) -> Self {
        // Every pool's holders, or capped work in a further pool reads as uncapped.
        let owners: HashMap<i64, i64> = primary
            .into_iter()
            .chain(extra)
            .flat_map(|p| &p.lanes.slots)
            .filter_map(|s| Some((s.pid?, s.n)))
            .collect();
        // Gradle's client and daemon are separate trees, so a busy daemon counts as slotted
        // when an admitted client could be waiting on it.
        let gradle_slotted =
            !rows.is_empty() && processes::serves_slotted_gradle(rows, &owners, cfg);
        let mut work = Self {
            heavy: processes::classify(rows, cfg, &owners, gradle_slotted),
            owners,
            interactive: Vec::new(),
            shown: 0,
            claimed: HashSet::new(),
            lanes_known: primary.is_some(),
        };
        for h in work.heavy.iter_mut().filter(|h| !h.slotted) {
            h.started = process_start(h.pid);
        }
        // IDE builds are drawn in free reserved lanes. Only those drawn leave the builds
        // without a lane, so one with no free reserved lane stays counted there.
        if !rows.is_empty() {
            work.interactive = processes::interactive_builds(rows, &work.unslotted(), cfg);
        }
        let free_reserved = primary.map_or(0, |p| {
            let slots = p.lanes.slots.iter();
            slots.filter(|s| s.reserved && !s.occupied).count()
        });
        work.shown = work.interactive.len().min(free_reserved);
        work.claimed = work.interactive[..work.shown]
            .iter()
            .flat_map(|b| b.pids.iter().copied())
            .flat_map(|root| processes::subtree_pids(rows, root))
            .collect();
        work
    }

    /// The builds that hold no lane. Without lane holders every build would read as one, so
    /// none is.
    fn unslotted(&self) -> Vec<&HeavyProcess> {
        self.heavy
            .iter()
            .filter(|h| self.lanes_known && !h.slotted && !self.claimed.contains(&h.pid))
            .collect()
    }
}

/// The builds running without a lane by the process table `rows`, as the processes panel
/// lists them, and the pids that hold a lane.
pub(super) fn without_a_lane(
    cfg: &MachineConfig,
    rules: &ProcessConfig,
    rows: &[PsRow],
) -> (Vec<HeavyProcess>, HashSet<i64>) {
    let mut pools = lane_pools(cfg);
    let primary = pools.next();
    let work = Work::read(rules, rows, primary.as_ref(), &pools.collect::<Vec<_>>());
    let listed: HashSet<i64> = work.unslotted().iter().map(|h| h.pid).collect();
    let mut heavy = work.heavy;
    heavy.retain(|h| listed.contains(&h.pid));
    (heavy, work.owners.into_keys().collect())
}

/// The panels for a `machine.toml` that could not be read, each naming why.
pub(super) fn unreadable(why: &str) -> Value {
    let failed = |name: &str, title: &str| Panel {
        ok: false,
        error: Some(why.to_string()),
        reason: None,
        ..Panel::absent(name, title, "")
    };
    let mut lanes = failed("lanes", LANES_TITLE);
    lanes.present = true;
    let mut outside = failed("processes", OUTSIDE_TITLE);
    outside.present = true;
    json!({
        "lanes": lanes,
        "history": Panel::absent("history", "lane history", "there is no build-lane pool to log"),
        "lanes_extra": Panel::absent("lanes_extra", "other lane pools", "this machine has one lane pool"),
        "pools": Panel::absent("pools", DEVICES_TITLE, "no device pools are configured"),
        "processes": outside,
    })
}

/// One lane pool as read, with its config.
struct Pool<'a> {
    cfg: &'a PoolConfig,
    lanes: Lanes,
}

fn lane_pools(cfg: &MachineConfig) -> impl Iterator<Item = Pool<'_>> {
    cfg.pools
        .iter()
        .filter(|p| p.kind == Kind::Slots)
        .map(|p| Pool {
            cfg: p,
            lanes: slots::read(p),
        })
}

/// Builds every panel. `vitals` is the line of CPU and swap the processes panel carries.
pub(super) fn build(
    cfg: &MachineConfig,
    ps: Option<&Entry<PsReading>>,
    vitals: &[Sample],
    history: impl Fn(&PoolConfig) -> Entry<HistoryReading>,
    now: f64,
) -> Value {
    let mut pools = lane_pools(cfg);
    let primary = pools.next();
    let mut extra: Vec<Pool> = pools.collect();
    for pool in &mut extra {
        let entry = history(pool.cfg);
        let data = slots::history_data(entry.value.as_deref(), pool.cfg.typical_samples);
        pool.lanes.typical = Some(data["typical"].clone());
        pool.lanes.name = Some(pool.cfg.name.clone());
    }
    let history_panel = match &primary {
        Some(pool) => {
            let entry = history(pool.cfg);
            let data = slots::history_data(entry.value.as_deref(), pool.cfg.typical_samples);
            let title = format!("{} history", pool.cfg.name);
            Panel::cached("history", &title, &entry, slots::HISTORY_TTL, data)
        }
        None => Panel::absent(
            "history",
            "lane history",
            "there is no build-lane pool to log",
        ),
    };
    let processes = match (&cfg.processes, ps) {
        (Some(rules), Some(entry)) => {
            process_panel(rules, entry, vitals, primary.as_ref(), &extra, now)
        }
        _ => Panel::absent("processes", OUTSIDE_TITLE, NO_PROCESSES),
    };
    let lanes = match &primary {
        Some(pool) => Panel::read(
            "lanes".to_string(),
            &pool.cfg.name,
            now,
            slots::LANES_TTL,
            to_value(&pool.lanes),
        ),
        None => Panel::absent("lanes", LANES_TITLE, NO_LANES),
    };
    let extra_panels = extra
        .iter()
        .map(|pool| {
            let name = format!("pool:lanes:{}", pool.cfg.name);
            Panel::read(
                name,
                &pool.cfg.name,
                now,
                slots::LANES_TTL,
                to_value(&pool.lanes),
            )
        })
        .collect();
    let device_panels = cfg
        .pools
        .iter()
        .filter(|p| p.kind == Kind::Leases)
        .map(|p| {
            Panel::read(
                format!("pool:{}", p.name),
                &p.name,
                now,
                slots::LANES_TTL,
                to_value(&leases::read(p)),
            )
        })
        .collect();
    json!({
        "lanes": lanes,
        "history": history_panel,
        "lanes_extra": Panel::group("lanes_extra", "other lane pools", extra_panels, "this machine has one lane pool"),
        "pools": Panel::group("pools", DEVICES_TITLE, device_panels, "no device pools are configured"),
        "processes": processes,
    })
}

fn process_panel(
    cfg: &ProcessConfig,
    entry: &Entry<PsReading>,
    vitals: &[Sample],
    primary: Option<&Pool>,
    extra: &[Pool],
    now: f64,
) -> Panel {
    let reading = entry.value.as_deref();
    let rows = reading.map_or(&[][..], |r| &r.rows[..]);
    let pools: Vec<&Pool> = primary.into_iter().chain(extra).collect();
    let work = Work::read(cfg, rows, primary, extra);
    // Keyed by pool, since every pool has a lane 1.
    let activity: Map<String, Value> = if rows.is_empty() {
        Map::new()
    } else {
        pools
            .iter()
            .map(|p| (p.cfg.name.clone(), lane_activity(rows, p, cfg, now)))
            .collect()
    };
    let heavy = &work.heavy;
    let unslotted = work.unslotted();
    let slotted = heavy.iter().filter(|h| h.slotted).count();
    // A lane held back carries the holder's own pid, whose tree is no build.
    let held: HashSet<i64> = pools
        .iter()
        .flat_map(|p| &p.lanes.slots)
        .filter(|s| s.held)
        .filter_map(|s| s.pid)
        .collect();
    let mut holders = work.owners.clone();
    holders.retain(|pid, _| !held.contains(pid));
    let split = reading.map(|_| processes::cpu_split(rows, heavy, &holders, cfg));
    let of = |kind: &str| {
        unslotted
            .iter()
            .copied()
            .filter(|h| h.activity == kind)
            .collect::<Vec<_>>()
    };
    let (active, daemons, remnants, serving) = (of(ACTIVE), of(DAEMON), of(REMNANT), of(SERVING));
    let cpu = |list: &[&HeavyProcess]| round_to(list.iter().map(|h| h.cpu).sum(), 1);
    let rss = |list: &[&HeavyProcess]| round_to(list.iter().map(|h| h.rss_mb).sum(), 1);
    // Only active builds raise the alarm. Daemons are expected and remnants only need reaping.
    let outside = Outside {
        count: active.len(),
        cpu_percent: active.iter().map(|h| h.cpu).sum(),
        rss_mb: active.iter().map(|h| h.rss_mb).sum(),
        load_per_core: reading.and_then(|r| r.load_per_core),
        load: reading.and_then(|r| r.load).map(|l| l[0]),
        cores: reading.map(|r| r.cores),
        pressure: reading.and_then(|r| r.pressure),
    };
    let (level, reason, condition) = processes::alarm_state(&outside, cfg);
    let top = |list: &[&HeavyProcess]| to_value(&list[..list.len().min(cfg.top)]);
    let all: Vec<&HeavyProcess> = heavy.iter().collect();
    let data = json!({
            "lanes_known": work.lanes_known,
            "heavy": if work.lanes_known { json!([]) } else { top(&all) },
            "heavy_count": heavy.len(),
            "load": reading.and_then(|r| r.load),
            "cores": outside.cores,
            "load_per_core": outside.load_per_core,
            "cpu_busy": reading.and_then(|r| r.cpu_busy),
            "cpu_split": split,
            "pressure": outside.pressure,
            "memory": reading.map(|r| r.memory),
            "vitals": vitals,
            "level": level,
            "level_reason": reason,
            "condition": condition,
            "alert_unslotted": cfg.alert_unslotted,
            "unslotted": top(&unslotted),
            "unslotted_count": unslotted.len(),
            "unslotted_cpu": cpu(&unslotted),
            "unslotted_rss_mb": rss(&unslotted),
            "active_count": active.len(),
            "active_cpu": cpu(&active),
            "active_rss_mb": rss(&active),
            "daemon_count": daemons.len(),
            "daemon_rss_mb": rss(&daemons),
            "serving_count": serving.len(),
            "serving_cpu": cpu(&serving),
            "remnant_count": remnants.len(),
            "slotted_count": slotted,
            "lane_activity": activity,
            // IDE builds in reserved-lane order. `interactive_unshown` builds are still in
            // the counts above.
            "interactive": work.interactive[..work.shown],
            "interactive_unshown": work.interactive.len() - work.shown,
            "patterns": cfg.patterns,
    });
    Panel::cached("processes", OUTSIDE_TITLE, entry, cfg.ttl, data)
}

/// What each held lane's process tree is doing, and whether it is wedged.
///
/// A lane past its long-hold mark that burns no CPU is wedged. One that burns CPU is only
/// slow. A gradle lane is never wedged, since Gradle works in a detached daemon and leaves
/// the client's tree idle. It is told by its label, not its command lines, whose worktree
/// paths could match a marker by accident.
fn lane_activity(rows: &[PsRow], pool: &Pool, cfg: &ProcessConfig, now: f64) -> Value {
    let mut out: Map<String, Value> = Map::new();
    for slot in &pool.lanes.slots {
        let Some(since) = slot.since else {
            continue;
        };
        // A lane a board holds carries the board's own pid, whose tree says nothing.
        if !slot.occupied || slot.alive == Some(false) || slot.held {
            continue;
        }
        let mut found: LaneActivity = processes::lane_activity(rows, slot.pid);
        if !found.found {
            continue;
        }
        let label = slot.label.as_deref().unwrap_or("").to_lowercase();
        let detached = cfg
            .gradle_markers
            .iter()
            .any(|m| label.contains(m.as_str()));
        found.wedged = now - since >= pool.cfg.long_hold_seconds
            && !detached
            && !found.served
            && found.cpu_percent <= cfg.wedge_cpu_percent;
        out.insert(slot.n.to_string(), to_value(&found));
    }
    Value::Object(out)
}
