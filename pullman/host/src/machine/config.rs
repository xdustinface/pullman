//! `machine.toml`: the pools and the process rules the host reads the machine by. Its
//! `[[pools]]` and `[processes]` take the keys a board's config takes for them. Its
//! `[desktop]` says whether the page opens only in the desktop app.

use std::env;
use std::fs;
use std::io::ErrorKind;
use std::path::{Path, PathBuf};

use toml::{Table, Value};

/// Where a slots pool nobody gave a directory keeps its files, under the state root.
/// A board's name never starts with a dot, so this never meets a board's own directory.
pub(super) const LANES_DIR: &str = ".lanes";

const DEFAULT_PATTERNS: &[&str] = &[
    "rustc",
    "clippy-driver",
    "cargo",
    "swift-frontend",
    "swiftc",
    "xcodebuild",
    "kotlinc",
    "java GradleDaemon",
    "java KotlinCompileDaemon",
    // A test or benchmark binary run directly carries no toolchain name.
    "/target/release/deps/",
    "/target/debug/deps/",
    // The interpreter is the executable, so a Python test run is told by its arguments.
    "pytest",
    "python* -m pytest",
    "python* /bin/pytest",
    "python* -m unittest",
];
// Matched as substrings, since the executable is often a bare `java`.
// `--start-server` excludes `sccache rustc` clients.
const DEFAULT_DAEMON_PATTERNS: &[&str] = &[
    "GradleDaemon",
    "KotlinCompileDaemon",
    "sccache --start-server",
];
const DEFAULT_TERMINAL_MARKERS: &[&str] = &[
    "/usr/bin/login",
    "iTerm.app",
    "Terminal.app",
    "Ghostty",
    "WezTerm",
    "Alacritty",
    "gnome-terminal-server",
    "konsole",
    "kitty",
    "ghostty",
    "wezterm-gui",
    "alacritty",
    "xfce4-terminal",
    "tilix",
];

pub(super) struct MachineConfig {
    pub(super) pools: Vec<PoolConfig>,
    pub(super) processes: Option<ProcessConfig>,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub(super) enum Kind {
    Slots,
    Leases,
}

#[derive(Clone)]
pub(super) struct PoolConfig {
    pub(super) kind: Kind,
    pub(super) name: String,
    pub(super) dir: PathBuf,
    pub(super) total: i64,
    pub(super) reserve: i64,
    pub(super) key: String,
    pub(super) fields: Vec<String>,
    pub(super) queue_dir: Option<PathBuf>,
    pub(super) queue_fields: Vec<String>,
    pub(super) queue_kind: Option<String>,
    pub(super) long_hold_seconds: f64,
    pub(super) typical_samples: usize,
    pub(super) history_lines: usize,
}

impl PoolConfig {
    /// A slots pool of `total` lanes in `dir`, with no reserve and every other key at its default.
    pub(super) fn slots(name: String, dir: PathBuf, total: i64) -> Self {
        Self {
            kind: Kind::Slots,
            name,
            dir,
            total,
            reserve: 0,
            key: "key".to_string(),
            fields: Vec::new(),
            queue_dir: None,
            queue_fields: Vec::new(),
            queue_kind: None,
            long_hold_seconds: 1800.0,
            typical_samples: 8,
            history_lines: 5000,
        }
    }
}

pub(super) struct InteractiveApp {
    pub(super) name: String,
    pub(super) matches: Vec<String>,
    pub(super) label: String,
    pub(super) services: Vec<String>,
}

pub(super) struct ProcessConfig {
    pub(super) ttl: f64,
    pub(super) patterns: Vec<String>,
    pub(super) alert_unslotted: i64,
    pub(super) top: usize,
    pub(super) wedge_cpu_percent: f64,
    pub(super) alarm_load_per_core: f64,
    pub(super) alarm_cpu_percent: f64,
    pub(super) alarm_rss_gb: f64,
    pub(super) alarm_pressure_level: i64,
    pub(super) active_cpu_percent: f64,
    pub(super) young_seconds: f64,
    pub(super) remnant_idle_seconds: f64,
    pub(super) daemon_patterns: Vec<String>,
    pub(super) gradle_markers: Vec<String>,
    pub(super) agent_process: String,
    pub(super) interactive_apps: Vec<InteractiveApp>,
    pub(super) terminal_markers: Vec<String>,
}

/// Reads `path`, or returns None when it does not exist. Every error names the file.
pub(super) fn load(path: &Path, state_root: &Path) -> Result<Option<MachineConfig>, String> {
    let raw = match fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(None),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    let base = path.parent().unwrap_or(Path::new("/"));
    parse(&raw, path, base, state_root).map(Some)
}

/// Whether `[desktop] only` keeps the page to the desktop app. A missing file, or one that is
/// not TOML, leaves it off, so a typo never locks a browser user out.
pub(super) fn desktop_only(path: &Path) -> bool {
    fs::read_to_string(path).is_ok_and(|raw| desktop_only_in(&raw))
}

fn desktop_only_in(raw: &str) -> bool {
    raw.parse::<Table>().is_ok_and(|table| {
        table.get("desktop").and_then(|d| d.get("only")) == Some(&Value::Boolean(true))
    })
}

fn parse(
    raw: &str,
    source: &Path,
    base: &Path,
    state_root: &Path,
) -> Result<MachineConfig, String> {
    let table: Table = raw
        .parse()
        .map_err(|e| format!("{}: {e}", source.display()))?;
    let pools = match table.get("pools") {
        None => Vec::new(),
        Some(Value::Array(list)) => list
            .iter()
            .enumerate()
            .map(|(i, entry)| {
                let at = format!("{} [[pools]] #{}", source.display(), i + 1);
                pool(entry, &at, base, state_root)
            })
            .collect::<Result<_, _>>()?,
        Some(_) => {
            return Err(format!(
                "{} [[pools]] must be a list of tables",
                source.display()
            ));
        }
    };
    let processes = match table.get("processes") {
        None => None,
        Some(Value::Table(t)) if t.get("enabled") == Some(&Value::Boolean(false)) => None,
        Some(Value::Table(t)) => Some(processes(t, &format!("{} [processes]", source.display()))?),
        Some(_) => return Err(format!("{} [processes] must be a table", source.display())),
    };
    Ok(MachineConfig { pools, processes })
}

fn pool(entry: &Value, at: &str, base: &Path, state_root: &Path) -> Result<PoolConfig, String> {
    let Value::Table(t) = entry else {
        return Err(format!("{at}: must be a table"));
    };
    let kind = match text(t, "kind", at)?.as_deref().unwrap_or("slots") {
        "slots" => Kind::Slots,
        "leases" => Kind::Leases,
        other => {
            return Err(format!(
                "{at}: kind must be 'slots' or 'leases' (got '{other}')"
            ));
        }
    };
    let name = text(t, "name", at)?.ok_or(format!("{at}: missing required key 'name'"))?;
    let dir = match (text(t, "dir", at)?, kind) {
        (Some(dir), _) => resolve(&dir, base),
        (None, Kind::Slots) => state_root.join(LANES_DIR).join(&name),
        (None, Kind::Leases) => return Err(format!("{at}: missing required key 'dir'")),
    };
    let queue_dir = text(t, "queue_dir", at)?;
    if queue_dir.is_some() && kind != Kind::Leases {
        return Err(format!("{at}: queue_dir belongs to a leases pool"));
    }
    let total = whole(t, "total", 0, at)?;
    let reserve = whole(t, "reserve", 0, at)?;
    if kind == Kind::Slots && total < 1 {
        return Err(format!("{at}: a slots pool needs total >= 1"));
    }
    if reserve < 0 || reserve >= total.max(1) {
        return Err(format!("{at}: reserve must be between 0 and total - 1"));
    }
    let defaults = PoolConfig::slots(name, dir, total);
    Ok(PoolConfig {
        kind,
        reserve,
        key: text(t, "key", at)?.unwrap_or(defaults.key.clone()),
        fields: strings(t, "fields", at)?.unwrap_or_default(),
        queue_dir: queue_dir.map(|d| resolve(&d, base)),
        queue_fields: strings(t, "queue_fields", at)?.unwrap_or_default(),
        queue_kind: text(t, "queue_kind", at)?.filter(|k| !k.is_empty()),
        long_hold_seconds: number(t, "long_hold_seconds", defaults.long_hold_seconds, at)?,
        typical_samples: count(t, "typical_samples", defaults.typical_samples, at)?,
        history_lines: count(t, "history_lines", defaults.history_lines, at)?,
        ..defaults
    })
}

fn processes(t: &Table, at: &str) -> Result<ProcessConfig, String> {
    let owned = |list: &[&str]| list.iter().map(|s| s.to_string()).collect::<Vec<_>>();
    let mut patterns = strings(t, "patterns", at)?.unwrap_or_else(|| owned(DEFAULT_PATTERNS));
    patterns.extend(strings(t, "extra_patterns", at)?.unwrap_or_default());
    let gradle_markers = match strings(t, "gradle_markers", at)? {
        Some(list) if list.iter().any(String::is_empty) => {
            return Err(format!("{at} gradle_markers must be a list of strings"));
        }
        Some(list) => list.iter().map(|m| m.to_lowercase()).collect(),
        None => vec!["gradle".to_string()],
    };
    Ok(ProcessConfig {
        ttl: number(t, "cache_seconds", 10.0, at)?,
        patterns,
        alert_unslotted: whole(t, "alert_unslotted", 3, at)?,
        top: count(t, "top", 8, at)?,
        wedge_cpu_percent: number(t, "wedge_cpu_percent", 1.0, at)?,
        alarm_load_per_core: number(t, "alarm_load_per_core", 4.0, at)?,
        alarm_cpu_percent: number(t, "alarm_cpu_percent", 400.0, at)?,
        alarm_rss_gb: number(t, "alarm_rss_gb", 8.0, at)?,
        alarm_pressure_level: whole(t, "alarm_pressure_level", 4, at)?,
        active_cpu_percent: number(t, "active_cpu_percent", 5.0, at)?,
        young_seconds: number(t, "young_seconds", 180.0, at)?,
        remnant_idle_seconds: number(t, "remnant_idle_seconds", 600.0, at)?,
        daemon_patterns: strings(t, "daemon_patterns", at)?
            .unwrap_or_else(|| owned(DEFAULT_DAEMON_PATTERNS)),
        gradle_markers,
        agent_process: text(t, "agent_process", at)?.unwrap_or_else(|| "claude".to_string()),
        interactive_apps: interactive_apps(t.get("interactive_apps"), at)?,
        terminal_markers: strings(t, "terminal_markers", at)?
            .unwrap_or_else(|| owned(DEFAULT_TERMINAL_MARKERS)),
    })
}

fn interactive_apps(entries: Option<&Value>, at: &str) -> Result<Vec<InteractiveApp>, String> {
    let Some(entries) = entries else {
        return Ok(Vec::new());
    };
    let Value::Array(list) = entries else {
        return Err(format!("{at} interactive_apps must be a list of tables"));
    };
    let mut apps: Vec<InteractiveApp> = Vec::new();
    for (i, entry) in list.iter().enumerate() {
        let at = format!("{at} [[processes.interactive_apps]] #{}", i + 1);
        let Value::Table(t) = entry else {
            return Err(format!("{at} must be a table"));
        };
        match t.get("enabled") {
            None | Some(Value::Boolean(true)) => {}
            Some(Value::Boolean(false)) => continue,
            Some(_) => return Err(format!("{at}: enabled must be true or false")),
        }
        // "terminal" is the kind a build from a terminal is reported under.
        let name = text(t, "name", &at)?
            .filter(|n| !n.is_empty() && n != "terminal")
            .ok_or(format!("{at} needs a name, other than 'terminal'"))?;
        let matches = strings(t, "match", &at)?.unwrap_or_default();
        if matches.is_empty() || matches.iter().any(String::is_empty) {
            return Err(format!("{at} match must name at least one pattern"));
        }
        if apps.iter().any(|a| a.name == name) {
            return Err(format!("{at} names an app already named"));
        }
        apps.push(InteractiveApp {
            label: text(t, "label", &at)?.unwrap_or_else(|| format!("{name} build")),
            name,
            matches,
            services: strings(t, "services", &at)?.unwrap_or_default(),
        });
    }
    Ok(apps)
}

fn text(t: &Table, key: &str, at: &str) -> Result<Option<String>, String> {
    match t.get(key) {
        None => Ok(None),
        Some(Value::String(s)) => Ok(Some(s.clone())),
        Some(_) => Err(format!("{at}: {key} must be a string")),
    }
}

fn strings(t: &Table, key: &str, at: &str) -> Result<Option<Vec<String>>, String> {
    let Some(value) = t.get(key) else {
        return Ok(None);
    };
    let list = value.as_array().and_then(|list| {
        list.iter()
            .map(|v| v.as_str().map(str::to_string))
            .collect::<Option<Vec<_>>>()
    });
    list.map(Some)
        .ok_or(format!("{at}: {key} must be a list of strings"))
}

fn number(t: &Table, key: &str, default: f64, at: &str) -> Result<f64, String> {
    match t.get(key) {
        None => Ok(default),
        Some(Value::Integer(n)) => Ok(*n as f64),
        Some(Value::Float(n)) => Ok(*n),
        Some(_) => Err(format!("{at}: {key} must be a number")),
    }
}

fn whole(t: &Table, key: &str, default: i64, at: &str) -> Result<i64, String> {
    match t.get(key) {
        None => Ok(default),
        Some(Value::Integer(n)) => Ok(*n),
        Some(_) => Err(format!("{at}: {key} must be a whole number")),
    }
}

fn count(t: &Table, key: &str, default: usize, at: &str) -> Result<usize, String> {
    let n = whole(t, key, default as i64, at)?;
    usize::try_from(n).map_err(|_| format!("{at}: {key} must not be negative"))
}

/// Expands `$VAR`, `${VAR}` and a leading `~`, then makes the path absolute from `base`.
fn resolve(value: &str, base: &Path) -> PathBuf {
    let path = PathBuf::from(expand_home(&expand_vars(value)));
    if path.is_absolute() {
        path
    } else {
        base.join(path)
    }
}

/// Replaces each set variable, leaving an unset one as written, as the shell's `$VAR` reads.
fn expand_vars(value: &str) -> String {
    let mut out = String::new();
    let mut rest = value;
    while let Some(at) = rest.find('$') {
        out.push_str(&rest[..at]);
        let after = &rest[at + 1..];
        let (name, used) = match after.strip_prefix('{') {
            Some(braced) => match braced.find('}') {
                Some(end) => (&braced[..end], end + 2),
                None => ("", 0),
            },
            None => {
                let end = after
                    .find(|c: char| !(c.is_ascii_alphanumeric() || c == '_'))
                    .unwrap_or(after.len());
                (&after[..end], end)
            }
        };
        match env::var(name) {
            Ok(set) if !name.is_empty() => out.push_str(&set),
            _ => out.push_str(&rest[at..at + 1 + used]),
        }
        rest = &after[used..];
    }
    out.push_str(rest);
    out
}

fn expand_home(value: &str) -> String {
    let home = env::var("HOME").unwrap_or_default();
    match value.strip_prefix('~') {
        Some(rest) if home.is_empty() => format!("~{rest}"),
        Some("") => home,
        Some(rest) if rest.starts_with('/') => format!("{home}{rest}"),
        _ => value.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(raw: &str) -> Result<MachineConfig, String> {
        parse(
            raw,
            Path::new("/cfg/machine.toml"),
            Path::new("/cfg"),
            Path::new("/state"),
        )
    }

    #[test]
    fn a_pool_defaults_to_slots_in_the_state_roots_lane_directory() {
        let cfg = read("[[pools]]\nname = \"test\"\ntotal = 3\n").unwrap();
        let pool = &cfg.pools[0];
        assert_eq!(pool.kind, Kind::Slots);
        assert_eq!(pool.dir, Path::new("/state/.lanes/test"));
        assert_eq!((pool.total, pool.reserve, pool.history_lines), (3, 0, 5000));
        assert_eq!(pool.long_hold_seconds, 1800.0);
        assert!(cfg.processes.is_none());
    }

    #[test]
    fn a_pool_directory_is_expanded_and_made_absolute() {
        let cfg = read(
            "[[pools]]\nname = \"a\"\ntotal = 1\ndir = \"$HOME/slots\"\n\
             [[pools]]\nname = \"b\"\ntotal = 1\ndir = \"lanes\"\n\
             [[pools]]\nname = \"c\"\ntotal = 1\ndir = \"${PULLMAN_UNSET_VAR}/x\"\n",
        )
        .unwrap();
        let home = env::var("HOME").unwrap();
        assert_eq!(cfg.pools[0].dir, Path::new(&format!("{home}/slots")));
        assert_eq!(cfg.pools[1].dir, Path::new("/cfg/lanes"));
        assert_eq!(cfg.pools[2].dir, Path::new("/cfg/${PULLMAN_UNSET_VAR}/x"));
        assert_eq!(expand_home("~"), home);
        assert_eq!(expand_home("~other/x"), "~other/x");
    }

    #[test]
    fn only_desktop_only_set_to_true_keeps_the_page_to_the_app() {
        assert!(desktop_only_in("[desktop]\nonly = true\n"));
        assert!(desktop_only_in(
            "[[pools]]\nname = 3\n[desktop]\nonly = true\n"
        ));
        for off in [
            "",
            "[desktop]\nonly = false\n",
            "[desktop]\nonly = \"yes\"\n",
            "desktop = true\n",
            "only = true\n",
            "[desktop]\nonly = true\n[",
        ] {
            assert!(!desktop_only_in(off), "{off:?}");
        }
        assert!(!desktop_only(Path::new("/nonexistent/machine.toml")));
    }

    #[test]
    fn a_broken_pool_is_refused_with_its_place_in_the_file() {
        let refused = |raw: &str| read(raw).err().unwrap();
        assert!(refused("[[pools]]\ntotal = 1\n").ends_with("#1: missing required key 'name'"));
        assert!(refused("[[pools]]\nname = \"a\"\n").ends_with("a slots pool needs total >= 1"));
        for total in ["6.5", "6.0", "\"6\"", "true"] {
            assert!(
                refused(&format!("[[pools]]\nname = \"a\"\ntotal = {total}\n"))
                    .ends_with("total must be a whole number")
            );
        }
        assert!(
            refused("[[pools]]\nname = \"a\"\ntotal = 2\nreserve = 2\n")
                .contains("reserve must be")
        );
        assert!(refused("[[pools]]\nname = \"a\"\nkind = \"x\"\n").contains("kind must be"));
        assert!(
            refused("[[pools]]\nname = \"d\"\nkind = \"leases\"\n").contains("required key 'dir'")
        );
        assert!(
            refused("[[pools]]\nname = \"a\"\ntotal = 1\nqueue_dir = \"q\"\n")
                .contains("queue_dir")
        );
        assert!(refused("pools = 3\n").contains("must be a list of tables"));
        assert!(refused("pools = [").starts_with("/cfg/machine.toml: "));
    }

    #[test]
    fn processes_take_the_boards_defaults_and_can_be_switched_off() {
        let cfg = read(
            "[processes]\nextra_patterns = [\"java detekt.jar\"]\ngradle_markers = [\"Gradle\"]\n",
        )
        .unwrap();
        let p = cfg.processes.unwrap();
        assert_eq!(p.patterns.first().map(String::as_str), Some("rustc"));
        assert!(p.patterns.iter().any(|p| p == "python* -m pytest"));
        assert_eq!(
            p.patterns.last().map(String::as_str),
            Some("java detekt.jar")
        );
        assert_eq!(p.gradle_markers, ["gradle"]);
        assert_eq!((p.ttl, p.top, p.alert_unslotted), (10.0, 8, 3));
        assert_eq!(p.agent_process, "claude");
        assert!(p.terminal_markers.contains(&"/usr/bin/login".to_string()));
        assert!(
            read("[processes]\nenabled = false\n")
                .unwrap()
                .processes
                .is_none()
        );
        assert!(
            read("[processes]\ntop = \"x\"\n")
                .err()
                .unwrap()
                .contains("top must be a whole number")
        );
    }

    #[test]
    fn an_interactive_app_needs_a_name_and_a_match() {
        let cfg =
            read("[[processes.interactive_apps]]\nname = \"Xcode\"\nmatch = [\"Xcode.app\"]\n")
                .unwrap();
        let app = &cfg.processes.unwrap().interactive_apps[0];
        assert_eq!(
            (app.name.as_str(), app.label.as_str()),
            ("Xcode", "Xcode build")
        );
        let off = "[[processes.interactive_apps]]\nname = \"Xcode\"\nenabled = false\n";
        assert!(
            read(off)
                .unwrap()
                .processes
                .unwrap()
                .interactive_apps
                .is_empty()
        );
        let refused = |raw: &str| read(raw).err().unwrap();
        assert!(refused(&off.replace("false", "1")).contains("enabled must be true or false"));
        assert!(
            refused("[[processes.interactive_apps]]\nname = \"terminal\"\nmatch = [\"x\"]\n")
                .contains("needs a name")
        );
        assert!(
            refused("[[processes.interactive_apps]]\nname = \"A\"\n").contains("match must name")
        );
        assert!(refused(
            "[[processes.interactive_apps]]\nname = \"A\"\nmatch = [\"x\"]\n[[processes.interactive_apps]]\nname = \"A\"\nmatch = [\"y\"]\n"
        )
        .contains("already named"));
    }
}
