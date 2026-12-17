//! One Pullman for every repo on the machine. Serves each board's page under `/b/<name>/`
//! on one loopback port, behind a token of the host's own, and forwards the page's requests
//! to that board.

mod auth;
mod boards;
mod proxy;
mod server;

use std::collections::HashMap;
use std::env;
use std::fs::{self, File, OpenOptions};
use std::io::{self, ErrorKind, Read, Seek, Write};
use std::net::SocketAddr;
use std::os::fd::AsRawFd;
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::process::{self, Command, ExitCode, Stdio};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use hyper::server::conn::http1;
use hyper::service::service_fn;
use hyper_util::client::legacy::Client;
use hyper_util::rt::{TokioExecutor, TokioIo};
use serde_json::json;
use tokio::net::TcpListener;
use tokio::signal::ctrl_c;
use tokio::signal::unix::{SignalKind, signal};

use crate::auth::Secrets;
use crate::server::Host;

/// Below the range boards take their ports from (8700 to 8849), so the host never takes one's.
const DEFAULT_PORT: u16 = 8699;
/// The host's own directory under the state root. A board's name never starts with a dot.
const HOST_DIR: &str = ".host";
const USAGE: &str = "usage: pullman-host [--port N] [--no-open]";

#[derive(Debug)]
struct Args {
    port: Option<u16>,
    open: bool,
}

fn parse_args(args: impl Iterator<Item = String>) -> Result<Args, String> {
    let mut parsed = Args {
        port: None,
        open: true,
    };
    let mut args = args.peekable();
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--no-open" => parsed.open = false,
            "--port" => {
                let value = args.next().ok_or("--port needs a number")?;
                parsed.port = Some(
                    value
                        .parse()
                        .map_err(|_| format!("--port {value} is not a port"))?,
                );
            }
            "-h" | "--help" => return Err(USAGE.to_string()),
            other => return Err(format!("{other} is not an option. {USAGE}")),
        }
    }
    Ok(parsed)
}

/// The root every board's state directory sits under, as the boards themselves find it.
fn state_root() -> Result<PathBuf, String> {
    let home = env::var("HOME").map_err(|_| "HOME is not set".to_string())?;
    let root = env::var("PULLMAN_STATE_ROOT")
        .ok()
        .filter(|r| !r.is_empty());
    Ok(match root {
        Some(r) => r
            .strip_prefix("~/")
            .map_or_else(|| PathBuf::from(&r), |rest| PathBuf::from(&home).join(rest)),
        None => PathBuf::from(home).join(".local/state/pullman"),
    })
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
    if unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX | libc::LOCK_NB) } == 0 {
        return Ok(Ok(file));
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

fn open(url: &str) {
    let opener = if cfg!(target_os = "macos") {
        "open"
    } else {
        "xdg-open"
    };
    let spawned = Command::new(opener)
        .arg(url)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    if let Err(e) = spawned {
        eprintln!("pullman-host: {opener} could not open the page: {e}");
    }
}

async fn run() -> Result<(), String> {
    let args = parse_args(env::args().skip(1))?;
    let state_root = state_root()?;
    let dir = state_root.join(HOST_DIR);
    fs::create_dir_all(&dir).map_err(|e| format!("{}: {e}", dir.display()))?;
    let mut lock = match hold(&dir.join("host.lock"))? {
        Ok(lock) => lock,
        Err(url) => {
            eprintln!("pullman-host: already serving every board at {url}");
            if args.open && !url.is_empty() {
                open(&url);
            }
            return Ok(());
        }
    };
    let secrets = Secrets::load_or_mint(&dir.join("host.json"))?;
    let listener = bind(args.port).await?;
    let port = listener.local_addr().map_err(|e| e.to_string())?.port();
    let url = format!(
        "http://127.0.0.1:{port}/?{}={}",
        auth::TOKEN_PARAM,
        secrets.token
    );
    note(&mut lock, &url).map_err(|e| format!("the host's lock file: {e}"))?;
    eprintln!("pullman-host: serving every board at {url}");
    if args.open {
        open(&url);
    }
    let host = Arc::new(Host {
        state_root,
        port,
        secrets,
        client: Client::builder(TokioExecutor::new()).build_http(),
        python: env::var("PULLMAN_PYTHON").unwrap_or_else(|_| "python3".to_string()),
        logs: dir,
        started: Mutex::new(HashMap::new()),
    });
    let mut term = signal(SignalKind::terminate()).map_err(|e| e.to_string())?;
    loop {
        let stream = tokio::select! {
            accepted = listener.accept() => match accepted {
                Ok((stream, _)) => stream,
                Err(e) => { eprintln!("pullman-host: accept: {e}"); continue; }
            },
            _ = ctrl_c() => return Ok(()),
            _ = term.recv() => return Ok(()),
        };
        let host = host.clone();
        tokio::spawn(async move {
            let service = service_fn(move |req| server::handle(req, host.clone()));
            // A browser that drops a stream, such as a closed session view, ends its connection here.
            let _ = http1::Builder::new()
                .serve_connection(TokioIo::new(stream), service)
                .await;
        });
    }
}

#[tokio::main]
async fn main() -> ExitCode {
    match run().await {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("pullman-host: {e}");
            ExitCode::FAILURE
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(list: &[&str]) -> Result<Args, String> {
        parse_args(list.iter().map(|s| s.to_string()))
    }

    #[test]
    fn the_options_are_a_port_and_whether_to_open_the_page() {
        let parsed = args(&["--port", "9001", "--no-open"]).unwrap();
        assert_eq!((parsed.port, parsed.open), (Some(9001), false));
        let plain = args(&[]).unwrap();
        assert_eq!((plain.port, plain.open), (None, true));
        assert!(args(&["--port"]).unwrap_err().contains("needs a number"));
        assert!(args(&["--port", "x"]).unwrap_err().contains("not a port"));
        assert!(args(&["--nope"]).unwrap_err().contains("not an option"));
    }
}
