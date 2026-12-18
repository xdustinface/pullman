//! The boards on this machine, read from the `board.lock` each one keeps in its state directory,
//! and the ones the user hid from the repo bar.

use std::collections::BTreeSet;
use std::fs::{self, File, OpenOptions};
use std::io::{self, ErrorKind, Read};
use std::os::fd::AsRawFd;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Mutex, PoisonError};

use serde::{Deserialize, Serialize};

use crate::HOST_DIR;

pub(crate) const LOCK_FILE: &str = "board.lock";
/// The names hidden from the repo bar, in the host's directory, as `{"hidden": ["name"]}`.
const HIDDEN_FILE: &str = "hidden.json";

/// A board that has run on this machine.
#[derive(Clone, Debug, PartialEq, Serialize)]
pub(crate) struct Board {
    pub(crate) name: String,
    /// The repo's main checkout.
    pub(crate) root: Option<String>,
    /// Its `org/repo` on GitHub, which a stopped board cannot answer itself.
    pub(crate) repo: Option<String>,
    /// The folder of the Pullman code it ran, which starts it again.
    #[serde(skip)]
    pub(crate) home: Option<String>,
    #[serde(skip)]
    pub(crate) live: Option<Live>,
    pub(crate) running: bool,
    /// When it last started, in seconds since the epoch.
    #[serde(skip)]
    pub(crate) started_at: Option<f64>,
    /// Left off the repo bar. Its page still opens at its own address.
    pub(crate) hidden: bool,
}

/// Where a running board answers, and the token it takes.
#[derive(Clone, Debug, PartialEq)]
pub(crate) struct Live {
    pub(crate) port: u16,
    pub(crate) token: String,
}

#[derive(Deserialize, Serialize, Default)]
struct HiddenList {
    #[serde(default)]
    hidden: BTreeSet<String>,
}

#[derive(Deserialize, Default)]
struct Holder {
    name: Option<String>,
    root: Option<String>,
    repo: Option<String>,
    home: Option<String>,
    url: Option<String>,
    started_at: Option<f64>,
}

/// Returns every board under `state_root`, by name.
///
/// A directory whose name starts with a dot belongs to Pullman itself, never to a board.
pub(crate) fn scan(state_root: &Path) -> Vec<Board> {
    let Ok(entries) = fs::read_dir(state_root) else {
        return Vec::new();
    };
    let mut boards: Vec<Board> = entries
        .flatten()
        .filter(|e| !e.file_name().to_string_lossy().starts_with('.'))
        .filter_map(|e| read(&e.path()))
        .collect();
    boards.sort_by(|a, b| a.name.cmp(&b.name));
    // A list the user broke by hand hides nothing, so no repo goes missing over a typo.
    let hidden = read_hidden(&hidden_path(state_root)).unwrap_or_default();
    for board in &mut boards {
        board.hidden = hidden.contains(&board.name);
    }
    boards
}

/// Hides board `name` from the repo bar, or shows it again.
/// A list the user broke by hand is refused rather than overwritten.
pub(crate) fn set_hidden(state_root: &Path, name: &str, hide: bool) -> Result<(), String> {
    static WRITING: Mutex<()> = Mutex::new(());
    let _writing = WRITING.lock().unwrap_or_else(PoisonError::into_inner);
    let path = hidden_path(state_root);
    let mut hidden = read_hidden(&path)?;
    let changed = if hide {
        hidden.insert(name.to_string())
    } else {
        hidden.remove(name)
    };
    if !changed {
        return Ok(());
    }
    let mut body =
        serde_json::to_string_pretty(&HiddenList { hidden }).map_err(|e| e.to_string())?;
    body.push('\n');
    let fail = |e: io::Error| format!("{}: {e}", path.display());
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).map_err(fail)?;
    }
    // Written beside it and moved over it, so a reader never sees half a list.
    let tmp = path.with_extension("json.tmp");
    fs::write(&tmp, body).map_err(fail)?;
    fs::rename(&tmp, &path).map_err(fail)
}

fn hidden_path(state_root: &Path) -> PathBuf {
    state_root.join(HOST_DIR).join(HIDDEN_FILE)
}

/// Reads the hidden names at `path`. A missing file hides none.
fn read_hidden(path: &Path) -> Result<BTreeSet<String>, String> {
    let raw = match fs::read_to_string(path) {
        Ok(raw) => raw,
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(BTreeSet::new()),
        Err(e) => return Err(format!("{}: {e}", path.display())),
    };
    serde_json::from_str::<HiddenList>(&raw)
        .map(|list| list.hidden)
        .map_err(|e| format!("{}: {e}", path.display()))
}

/// Returns the board whose state directory is `dir`, or None when it has never run there.
pub(crate) fn read(dir: &Path) -> Option<Board> {
    let mut file = OpenOptions::new()
        .read(true)
        .open(dir.join(LOCK_FILE))
        .ok()?;
    let running = held(&file);
    let mut raw = String::new();
    file.read_to_string(&mut raw).ok()?;
    let holder: Holder = serde_json::from_str(&raw).unwrap_or_default();
    let name = holder
        .name
        .or_else(|| dir.file_name().map(|n| n.to_string_lossy().into_owned()))?;
    let live = if running {
        holder.url.as_deref().and_then(parse_url)
    } else {
        None
    };
    Some(Board {
        name,
        root: holder.root,
        repo: holder.repo,
        home: holder.home,
        running: live.is_some(),
        live,
        started_at: holder.started_at,
        hidden: false,
    })
}

/// Whether a live board holds the lock. The `flock` decides, not the pid in the file,
/// since a pid left by a crash can be reused.
fn held(file: &File) -> bool {
    // Shared, so two hosts probing at once never refuse each other. A board starting
    // meanwhile retries its own lock for a moment.
    let fd = file.as_raw_fd();
    if unsafe { libc::flock(fd, libc::LOCK_SH | libc::LOCK_NB) } == 0 {
        unsafe { libc::flock(fd, libc::LOCK_UN) };
        return false;
    }
    io::Error::last_os_error().raw_os_error() == Some(libc::EWOULDBLOCK)
}

/// Reads the port and token from a board's URL, such as `http://127.0.0.1:8712/?t=abc`.
/// Only a loopback address counts, so a lock file can never send the host elsewhere.
pub(crate) fn parse_url(url: &str) -> Option<Live> {
    let rest = url.strip_prefix("http://")?;
    let (authority, tail) = rest.split_once('/').unwrap_or((rest, ""));
    let (host, port) = authority.rsplit_once(':')?;
    if !matches!(host, "127.0.0.1" | "localhost" | "[::1]") {
        return None;
    }
    let port = port.parse().ok()?;
    let query = tail.split_once('?').map_or("", |(_, q)| q);
    let token = query.split('&').find_map(|pair| pair.strip_prefix("t="))?;
    (!token.is_empty()).then(|| Live {
        port,
        token: token.to_string(),
    })
}

/// Starts a stopped board from its checkout, with its output in `log`.
/// It runs in a process group of its own, so it outlives the host.
pub(crate) fn start(board: &Board, python: &str, log: &Path) -> Result<(), String> {
    let (Some(root), Some(home)) = (&board.root, &board.home) else {
        return Err(format!(
            "the {} board never said where its checkout and Pullman are",
            board.name
        ));
    };
    let out = File::create(log).map_err(|e| format!("{}: {e}", log.display()))?;
    let err = out.try_clone().map_err(|e| e.to_string())?;
    Command::new(python)
        .arg(PathBuf::from(home))
        .arg("--no-open")
        .current_dir(root)
        .stdin(Stdio::null())
        .stdout(out)
        .stderr(err)
        .process_group(0)
        .spawn()
        .map(|_| ())
        .map_err(|e| format!("{python} could not start the {} board: {e}", board.name))
}

#[cfg(test)]
mod tests {
    use std::{env, process};

    use super::*;

    fn temp(name: &str) -> PathBuf {
        let dir = env::temp_dir().join(format!("pullman-host-{name}-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        dir
    }

    #[test]
    fn a_url_gives_its_port_and_token_only_on_loopback() {
        let live = |port, token: &str| {
            Some(Live {
                port,
                token: token.into(),
            })
        };
        assert_eq!(parse_url("http://127.0.0.1:8712/?t=abc"), live(8712, "abc"));
        assert_eq!(
            parse_url("http://localhost:8712/?x=1&t=abc"),
            live(8712, "abc")
        );
        assert_eq!(parse_url("http://[::1]:9/?t=a"), live(9, "a"));
        assert_eq!(parse_url("http://example.com:8712/?t=abc"), None);
        assert_eq!(parse_url("https://127.0.0.1:8712/?t=abc"), None);
        assert_eq!(parse_url("http://127.0.0.1:8712/"), None);
        assert_eq!(parse_url("http://127.0.0.1:8712/?t="), None);
        assert_eq!(parse_url("http://127.0.0.1/?t=abc"), None);
    }

    #[test]
    fn a_held_lock_is_a_running_board_and_a_free_one_a_stopped_board() {
        let root = temp("scan");
        let write = |dir: &str, body: &str| {
            fs::create_dir_all(root.join(dir)).unwrap();
            fs::write(root.join(dir).join(LOCK_FILE), body).unwrap();
        };
        write(
            "rocket",
            r#"{"name":"rocket","root":"/src/rocket","repo":"acme/rocket","home":"/src/pullman","url":"http://127.0.0.1:8701/?t=tok"}"#,
        );
        write(
            "manki",
            r#"{"name":"manki","root":"/src/manki","url":"http://127.0.0.1:8702/?t=x"}"#,
        );
        write(".lanes", r#"{"name":"lanes"}"#);
        fs::create_dir_all(root.join("empty")).unwrap();
        let lock = File::open(root.join("rocket").join(LOCK_FILE)).unwrap();
        assert_eq!(
            unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) },
            0
        );

        let boards = scan(&root);
        let names: Vec<_> = boards
            .iter()
            .map(|b| (b.name.as_str(), b.running))
            .collect();
        assert_eq!(names, [("manki", false), ("rocket", true)]);
        assert_eq!(
            boards[1].live,
            Some(Live {
                port: 8701,
                token: "tok".into()
            })
        );
        assert_eq!(
            boards[0].live, None,
            "a stopped board's old URL is never used"
        );
        assert_eq!(boards[1].home.as_deref(), Some("/src/pullman"));
        assert_eq!(boards[1].repo.as_deref(), Some("acme/rocket"));
        assert_eq!(boards[0].repo, None);
        // Unlocked, not only closed: a process another test is spawning shares the open file
        // until it execs, and would keep the lock held past a close.
        unsafe { libc::flock(lock.as_raw_fd(), libc::LOCK_UN) };
        drop(lock);
        assert!(
            !scan(&root)[1].running,
            "the lock is free once its holder lets go"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn a_hidden_board_is_marked_until_shown_again() {
        let root = temp("hidden");
        for name in ["manki", "rocket"] {
            fs::create_dir_all(root.join(name)).unwrap();
            fs::write(root.join(name).join(LOCK_FILE), "{}").unwrap();
        }
        let hidden = |root: &Path| -> Vec<(String, bool)> {
            scan(root).into_iter().map(|b| (b.name, b.hidden)).collect()
        };
        assert_eq!(
            hidden(&root),
            [("manki".into(), false), ("rocket".into(), false)]
        );

        set_hidden(&root, "rocket", true).unwrap();
        set_hidden(&root, "rocket", true).unwrap();
        assert_eq!(
            hidden(&root),
            [("manki".into(), false), ("rocket".into(), true)]
        );
        let file = root.join(HOST_DIR).join(HIDDEN_FILE);
        assert_eq!(
            fs::read_to_string(&file).unwrap(),
            "{\n  \"hidden\": [\n    \"rocket\"\n  ]\n}\n",
            "the list is written to be read and edited by hand"
        );

        set_hidden(&root, "rocket", false).unwrap();
        set_hidden(&root, "gone", false).unwrap();
        assert_eq!(
            hidden(&root),
            [("manki".into(), false), ("rocket".into(), false)]
        );

        fs::write(&file, r#"{"hidden": ["manki"]}"#).unwrap();
        assert!(scan(&root)[0].hidden, "a hand edit counts at the next scan");

        fs::write(&file, "{\"hidden\": [\"manki\"").unwrap();
        assert!(
            scan(&root).iter().all(|b| !b.hidden),
            "a broken list hides nothing"
        );
        assert!(
            set_hidden(&root, "rocket", true)
                .unwrap_err()
                .contains(HIDDEN_FILE)
        );
        assert_eq!(
            fs::read_to_string(&file).unwrap(),
            "{\"hidden\": [\"manki\"",
            "and is never overwritten"
        );
        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn a_board_that_never_said_where_it_lives_is_not_started() {
        let board = Board {
            name: "rocket".into(),
            root: None,
            repo: None,
            home: None,
            live: None,
            running: false,
            started_at: None,
            hidden: false,
        };
        let log = temp("start").join("rocket.log");
        assert!(
            start(&board, "python3", &log)
                .unwrap_err()
                .contains("never said")
        );
    }
}
