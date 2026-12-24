//! One Pullman for every repo on the machine. Serves each board's page under `/b/<name>/`
//! on one loopback port, behind a token of the host's own, and forwards the page's requests
//! to that board. `pullman-host` runs it on its own, and the desktop app runs it in-process.

mod accounts;
mod auth;
mod boards;
mod machine;
mod moves;
mod panel;
mod proxy;
mod server;
mod settings;

use std::collections::{BTreeSet, HashMap};
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, ErrorKind, Read, Seek, Write};
use std::net::SocketAddr;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process;
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper_util::client::legacy::Client;
use hyper_util::rt::{TokioExecutor, TokioIo};
use serde_json::json;
use tokio::net::TcpListener;

use crate::accounts::Accounts;
use crate::auth::{APP_KEY_FILE, Secrets};
pub use crate::auth::{APP_PARAM, TOKEN_PARAM};
use crate::machine::Machine;
pub use crate::machine::lane_main;
use crate::server::Host;

/// Below the range boards take their ports from (8700 to 8849), so the host never takes one's.
const DEFAULT_PORT: u16 = 8699;
/// The host's own directory under the state root. A board's name never starts with a dot.
pub(crate) const HOST_DIR: &str = ".host";
const CLAIM_TRIES: usize = 10;
const CLAIM_RETRY: Duration = Duration::from_millis(20);
/// What the host reads the machine by, beside every board's personal config file.
const MACHINE_CONFIG: &str = ".config/pullman/machine.toml";

/// What claiming the host found: this process now serves, or another host already does.
pub enum Claim {
    Serving(Started),
    /// The URL, with its token, of the host that holds the lock. Empty when it named none.
    Elsewhere(String),
}

/// A host that holds the lock and is bound, ready to serve.
pub struct Started {
    /// The host's URL with its token, which a browser swaps for the host's cookie.
    pub url: String,
    // Held for the life of the host: `flock` lives on the descriptor.
    _lock: File,
    listener: TcpListener,
    host: Arc<Host>,
}

/// Whether the downloaded app can open the host or needs to run setup first.
pub fn has_boards() -> Result<bool, String> {
    Ok(!boards::scan(&state_root(&home()?)).is_empty())
}

/// Claims the host's lock and binds its port, or finds the host that already runs.
/// `port` is the one asked for, else 8699, else any free one. `python` starts a stopped board.
pub async fn claim(
    port: Option<u16>,
    python: String,
    bundled: Option<PathBuf>,
) -> Result<Claim, String> {
    let home = home()?;
    let state_root = state_root(&home);
    let dir = state_root.join(HOST_DIR);
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let mut lock = match hold(&dir.join("host.lock"))? {
        Ok(lock) => lock,
        Err(url) => return Ok(Claim::Elsewhere(url)),
    };
    let secrets = Secrets::load_or_mint(&dir.join("host.json"))?;
    let listener = bind(port).await?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let url = format!("http://127.0.0.1:{port}/?{}={}", TOKEN_PARAM, secrets.token);
    note(&mut lock, &url).map_err(|e| format!("the host's lock file: {e}"))?;
    let host = Arc::new(Host {
        accounts: Arc::new(Accounts::new(&home, env::vars().collect())),
        machine: Arc::new(Machine::new(home.join(MACHINE_CONFIG), state_root.clone())),
        state_root,
        port,
        secrets,
        client: Client::builder(TokioExecutor::new()).build_http(),
        python,
        bundled,
        logs: dir,
        started: Mutex::new(HashMap::new()),
        peek: Mutex::new(None),
        adding: Mutex::new(BTreeSet::new()),
    });
    Ok(Claim::Serving(Started {
        url,
        _lock: lock,
        listener,
        host,
    }))
}

/// Ends what the host leaves running in the background when it stops.
pub struct Closer(Arc<Accounts>);

impl Closer {
    /// Cancels a sign-in still waiting, and waits a moment for it to take its half-added
    /// folder away again. Blocks, so it runs off the async workers.
    pub fn close(self) {
        self.0.close();
    }
}

impl Started {
    /// Returns what ends the host's background work once it stops serving.
    pub fn closer(&self) -> Closer {
        Closer(self.host.accounts.clone())
    }

    /// Starts the boards the bar shows, then answers requests until the future is dropped,
    /// which also lets go of the lock.
    pub async fn serve(self) {
        // Before any board starts, so each one reads the shared settings from its first page on.
        if let Err(why) = settings::share(&self.host.state_root) {
            eprintln!("pullman-host: the repos keep their own settings: {why}");
        }
        self.host.machine.keep_lanes();
        let host = self.host.clone();
        // Off the async workers, since starting a board reads files and spawns a process.
        tokio::task::spawn_blocking(move || server::start_all(&host));
        loop {
            let stream = match self.listener.accept().await {
                Ok((stream, _)) => stream,
                Err(e) => {
                    eprintln!("pullman-host: accept: {e}");
                    continue;
                }
            };
            let host = self.host.clone();
            tokio::spawn(async move {
                let service = service_fn(move |req| server::handle(req, host.clone()));
                // A browser that drops a stream, such as a closed session view, ends its connection here.
                let _ = http1::Builder::new()
                    .serve_connection(TokioIo::new(stream), service)
                    .await;
            });
        }
    }
}

/// The desktop app's key, which it opens every page with, made the first time an app asks.
pub fn app_key() -> Result<String, String> {
    auth::app_key_at(&state_root(&home()?).join(APP_KEY_FILE))
}

fn home() -> Result<PathBuf, String> {
    env::var("HOME")
        .map(PathBuf::from)
        .map_err(|_| "HOME is not set".to_string())
}

/// The root every board's state directory sits under, as the boards themselves find it.
fn state_root(home: &Path) -> PathBuf {
    let root = env::var("PULLMAN_STATE_ROOT")
        .ok()
        .filter(|r| !r.is_empty());
    match root {
        Some(r) => r
            .strip_prefix("~/")
            .map_or_else(|| PathBuf::from(&r), |rest| home.join(rest)),
        None => home.join(".local/state/pullman"),
    }
}

/// Claims the host's lock, or returns the URL of the host that holds it.
fn hold(path: &Path) -> Result<Result<File, String>, String> {
    let mut file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(path)
        .map_err(|e| format!("{}: {e}", path.display()))?;
    // A board checks whether a host runs by taking the lock shared for a moment, so a
    // refusal is tried again before it counts as another host.
    for _ in 0..CLAIM_TRIES {
        if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
            return Ok(Ok(file));
        }
        thread::sleep(CLAIM_RETRY);
    }
    let mut raw = String::new();
    file.read_to_string(&mut raw).map_err(|e| e.to_string())?;
    let url = serde_json::from_str::<serde_json::Value>(&raw)
        .ok()
        .and_then(|v| v["url"].as_str().map(str::to_string))
        .unwrap_or_default();
    Ok(Err(url))
}

fn note(file: &mut File, url: &str) -> io::Result<()> {
    let now = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0.0, |d| d.as_secs_f64());
    file.set_len(0)?;
    file.rewind()?;
    file.write_all(
        json!({ "pid": process::id(), "started_at": now, "url": url })
            .to_string()
            .as_bytes(),
    )?;
    file.sync_all()
}

async fn bind(port: Option<u16>) -> Result<TcpListener, String> {
    let at = |p| SocketAddr::from(([127, 0, 0, 1], p));
    match port {
        Some(p) => TcpListener::bind(at(p))
            .await
            .map_err(|e| format!("port {p}: {e}")),
        None => match TcpListener::bind(at(DEFAULT_PORT)).await {
            Err(e) if e.kind() == ErrorKind::AddrInUse => {
                TcpListener::bind(at(0)).await.map_err(|e| e.to_string())
            }
            other => other.map_err(|e| format!("port {DEFAULT_PORT}: {e}")),
        },
    }
}
