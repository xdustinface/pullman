//! `pullman-host`: the host on its own, as `pullman host` runs it.

use std::env;
use std::process::{Command, ExitCode, Stdio};

use pullman_host::{Claim, claim};
use tokio::signal::ctrl_c;
use tokio::signal::unix::{SignalKind, signal};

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
    let python = env::var("PULLMAN_PYTHON").unwrap_or_else(|_| "python3".to_string());
    let started = match claim(args.port, python, None).await? {
        Claim::Serving(started) => started,
        Claim::Elsewhere(url) => {
            eprintln!("pullman-host: already serving every board at {url}");
            if args.open && !url.is_empty() {
                open(&url);
            }
            return Ok(());
        }
    };
    eprintln!("pullman-host: serving every board at {}", started.url);
    if args.open {
        open(&started.url);
    }
    let mut term = signal(SignalKind::terminate()).map_err(|e| e.to_string())?;
    let closer = started.closer();
    tokio::select! {
        () = started.serve() => {}
        _ = ctrl_c() => {}
        _ = term.recv() => {}
    }
    tokio::task::spawn_blocking(move || closer.close())
        .await
        .map_err(|e| format!("the host did not close cleanly: {e}"))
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
