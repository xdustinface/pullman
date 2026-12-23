//! Runs an agent's CLI for a few questions over its stdin and stdout, as `accounts/base.py`
//! does. The CLI runs in a process group of its own and is always killed with the whole group,
//! since an npm install runs the real binary as a child.

use std::collections::HashMap;
use std::ffi::CString;
use std::io::{self, BufRead, BufReader, ErrorKind, Read, Write};
use std::mem::MaybeUninit;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, ExitStatus, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread;
use std::time::{Duration, Instant};

use crate::accounts::websocket;

/// How often a wait for the CLI's exit looks again.
const EXIT_POLL: Duration = Duration::from_millis(20);

/// How to run one CLI: the program and its words, the whole environment and the folder.
pub(super) struct Call {
    pub(super) argv: Vec<String>,
    pub(super) env: HashMap<String, String>,
    pub(super) cwd: PathBuf,
}

/// What a CLI writes.
#[derive(Clone, Copy, PartialEq)]
enum Output {
    /// Lines on stdout.
    Lines,
    /// Lines on stdout and stderr.
    Merged,
    /// WebSocket messages on stdout. It reads them on its stdin too.
    WebSocket,
}

/// The first line of `Output::WebSocket` when the server opened the connection.
const OPENED: &str = "";
/// The first line of `Output::WebSocket` when something else answered.
const NOT_OPENED: &str = "refused";

/// The CLI ran out of time before it answered.
#[derive(Debug, PartialEq)]
pub(super) struct TimedOut;

/// A running CLI. Dropping it kills the CLI's whole process group.
pub(super) struct Running {
    child: Child,
    /// Whether the CLI was waited for, after which its pid can belong to another process.
    reaped: bool,
    stdin: Option<ChildStdin>,
    output: Output,
    lines: Receiver<String>,
    deadline: Instant,
}

impl Running {
    /// Starts `call` with `extra` words after its own. With `talk`, its stdin stays open for
    /// `send`, else it reads nothing. Every read gives up at `deadline`.
    pub(super) fn start(
        call: &Call,
        extra: &[&str],
        talk: bool,
        deadline: Instant,
    ) -> io::Result<Self> {
        Self::spawn(call, extra, talk, Output::Lines, deadline)
    }

    /// Starts `call` as `start` does, reading what it writes to stderr as lines of its output
    /// too, as Python's `stderr=STDOUT`.
    pub(super) fn start_merged(
        call: &Call,
        extra: &[&str],
        talk: bool,
        deadline: Instant,
    ) -> io::Result<Self> {
        Self::spawn(call, extra, talk, Output::Merged, deadline)
    }

    /// Starts `call` as `start` does, for a CLI that passes on what a WebSocket server says, and
    /// returns once that server answered. Each message counts as a line. Fails with
    /// `ErrorKind::NotConnected` when the CLI ended before it passed on an answer.
    pub(super) fn start_websocket(
        call: &Call,
        extra: &[&str],
        deadline: Instant,
    ) -> io::Result<Self> {
        let mut running = Self::spawn(call, extra, true, Output::WebSocket, deadline)?;
        let ended = || io::Error::new(ErrorKind::NotConnected, "no WebSocket server answered");
        running
            .write(websocket::OPENING.as_bytes())
            .map_err(|e| match e.kind() {
                ErrorKind::BrokenPipe => ended(),
                _ => e,
            })?;
        // A server drops a connection that goes on before it answered.
        match running.recv() {
            Ok(Some(first)) if first == OPENED => Ok(running),
            Ok(Some(_)) => Err(io::Error::other("something else than a WebSocket answered")),
            Ok(None) => Err(ended()),
            Err(TimedOut) => Err(io::Error::new(
                ErrorKind::TimedOut,
                "the WebSocket server did not answer in time",
            )),
        }
    }

    fn spawn(
        call: &Call,
        extra: &[&str],
        talk: bool,
        output: Output,
        deadline: Instant,
    ) -> io::Result<Self> {
        let (program, words) = call
            .argv
            .split_first()
            .ok_or_else(|| io::Error::other("no command is configured"))?;
        let mut command = Command::new(find(program, &call.env));
        command
            .args(words)
            .args(extra)
            .env_clear()
            .envs(&call.env)
            .current_dir(&call.cwd)
            .stdin(if talk { Stdio::piped() } else { Stdio::null() })
            // Never `pre_exec`, which makes `spawn` fork. macOS can abort the fork of a process
            // with threads before it runs the CLI, and `spawn` reports that as a start.
            .process_group(0);
        let merged_output = if output == Output::Merged {
            let (reader, writer) = io::pipe()?;
            command.stdout(writer.try_clone()?).stderr(writer);
            Some(reader)
        } else {
            command.stdout(Stdio::piped()).stderr(Stdio::null());
            None
        };
        let mut child = command.spawn()?;
        // The command holds the write end of a merged pipe, which would keep it from ever ending.
        drop(command);
        let stdin = child.stdin.take();
        let stdout: Box<dyn Read + Send> = match merged_output {
            Some(reader) => Box::new(reader),
            None => Box::new(
                child
                    .stdout
                    .take()
                    .ok_or_else(|| io::Error::other("no stdout"))?,
            ),
        };
        let (tx, lines) = mpsc::channel();
        thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            if output == Output::WebSocket {
                let Some(opened) = websocket::opened(&mut reader) else {
                    return;
                };
                let first = if opened { OPENED } else { NOT_OPENED };
                if tx.send(first.to_string()).is_err() || !opened {
                    return;
                }
            }
            let mut raw = Vec::new();
            loop {
                raw.clear();
                let read = match output {
                    Output::WebSocket => websocket::read(&mut reader, &mut raw),
                    Output::Lines | Output::Merged => {
                        reader.read_until(b'\n', &mut raw).map(|size| size > 0)
                    }
                };
                match read {
                    Ok(false) => break,
                    Err(e) if e.kind() == ErrorKind::UnexpectedEof => break,
                    Err(e) => {
                        eprintln!("pullman-host: a CLI's output could not be read: {e}");
                        break;
                    }
                    Ok(true) => {
                        let line = String::from_utf8_lossy(&raw)
                            .trim_end_matches(['\r', '\n'])
                            .to_string();
                        if tx.send(line).is_err() {
                            break;
                        }
                    }
                }
            }
        });
        Ok(Self {
            child,
            reaped: false,
            stdin,
            output,
            lines,
            deadline,
        })
    }

    /// Writes one line to the CLI.
    pub(super) fn send(&mut self, line: &str) -> io::Result<()> {
        match self.output {
            Output::WebSocket => self.write(&websocket::message(line)),
            Output::Lines | Output::Merged => self.write(format!("{line}\n").as_bytes()),
        }
    }

    fn write(&mut self, data: &[u8]) -> io::Result<()> {
        let stdin = self
            .stdin
            .as_mut()
            .ok_or_else(|| io::Error::other("the CLI takes no input"))?;
        stdin.write_all(data)?;
        stdin.flush()
    }

    /// Returns the CLI's next line, or None once it closed its output.
    pub(super) fn recv(&self) -> Result<Option<String>, TimedOut> {
        self.recv_by(self.deadline)
    }

    /// Returns the CLI's next line as `recv` does, giving up at `by` if that comes first.
    pub(super) fn recv_by(&self, by: Instant) -> Result<Option<String>, TimedOut> {
        let left = by
            .min(self.deadline)
            .saturating_duration_since(Instant::now());
        match self.lines.recv_timeout(left) {
            Ok(line) => Ok(Some(line)),
            Err(RecvTimeoutError::Timeout) => Err(TimedOut),
            Err(RecvTimeoutError::Disconnected) => Ok(None),
        }
    }

    /// Waits until `by` for the CLI to exit, and returns whether it exited with success. Kills
    /// what the CLI left running in its group.
    pub(super) fn succeeded(&mut self, by: Instant) -> Result<bool, TimedOut> {
        Ok(self.status(by)?.is_some_and(|status| status.success()))
    }

    /// Waits as `succeeded` does, and returns how the CLI exited, or None when that is unknown.
    pub(super) fn status(&mut self, by: Instant) -> Result<Option<ExitStatus>, TimedOut> {
        loop {
            if self.reaped || self.exited() {
                return Ok(self.end().ok());
            }
            if Instant::now() >= by {
                return Err(TimedOut);
            }
            thread::sleep(EXIT_POLL);
        }
    }

    /// Returns everything the CLI printed until it closed its output.
    pub(super) fn output(&self) -> Result<String, TimedOut> {
        let mut out = Vec::new();
        while let Some(line) = self.recv()? {
            out.push(line);
        }
        Ok(out.join("\n"))
    }

    /// Whether the CLI exited, without waiting for it, so its pid stays taken.
    fn exited(&self) -> bool {
        let mut info = MaybeUninit::<libc::siginfo_t>::zeroed();
        let flags = libc::WEXITED | libc::WNOHANG | libc::WNOWAIT;
        let asked = unsafe { libc::waitid(libc::P_PID, self.child.id(), info.as_mut_ptr(), flags) };
        // Left at zero while the CLI still runs.
        asked == 0 && unsafe { info.assume_init().si_signo } != 0
    }

    /// Kills the CLI's whole group and returns how the CLI exited.
    fn end(&mut self) -> io::Result<ExitStatus> {
        // Only before the first wait, or the signal could reach another process's group.
        if !self.reaped
            && let Ok(pid) = i32::try_from(self.child.id())
        {
            unsafe { libc::killpg(pid, libc::SIGKILL) };
        }
        self.reaped = true;
        self.child.wait()
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        let _ = self.end();
    }
}

/// Returns where `program` is on the PATH of `env`, or `program` itself when it holds a
/// slash or is on no folder of it.
pub(super) fn find(program: &str, env: &HashMap<String, String>) -> PathBuf {
    if program.contains('/') {
        return PathBuf::from(program);
    }
    env.get("PATH")
        .into_iter()
        .flat_map(|path| path.split(':'))
        .filter(|dir| !dir.is_empty())
        .map(|dir| Path::new(dir).join(program))
        .find(|candidate| executable(candidate))
        .unwrap_or_else(|| PathBuf::from(program))
}

/// Whether `program` names a program on the PATH of `env`, as `shutil.which` tells.
pub(super) fn on_path(program: &str, env: &HashMap<String, String>) -> bool {
    executable(&find(program, env))
}

fn executable(path: &Path) -> bool {
    path.is_file()
        && CString::new(path.as_os_str().as_encoded_bytes())
            .is_ok_and(|c| unsafe { libc::access(c.as_ptr(), libc::X_OK) } == 0)
}

#[cfg(test)]
pub(super) mod tests {
    use std::cell::Cell;
    use std::env;
    use std::fs;
    use std::process;
    use std::time::Duration;

    use super::*;

    /// Waits up to ten seconds for `done`, checking often, and returns whether it came true.
    pub(in crate::accounts) fn until(mut done: impl FnMut() -> bool) -> bool {
        let gave_up = Instant::now() + Duration::from_secs(10);
        while Instant::now() < gave_up {
            if done() {
                return true;
            }
            thread::sleep(Duration::from_millis(10));
        }
        done()
    }

    pub(in crate::accounts) fn gone(pid: i32) -> bool {
        unsafe { libc::kill(pid, 0) != 0 }
    }

    #[test]
    fn a_hung_cli_times_out_and_its_whole_group_is_killed() {
        let dir = env::temp_dir().join(format!("pullman-cli-{}", process::id()));
        fs::create_dir_all(&dir).unwrap();
        let call = Call {
            argv: vec![
                "/bin/sh".into(),
                "-c".into(),
                "sleep 300 & echo $! > child; echo hi; sleep 300".into(),
            ],
            env: HashMap::new(),
            cwd: dir.clone(),
        };
        // Long enough for the shell to print under a heavily loaded machine.
        let deadline = Duration::from_secs(5);
        let started = Instant::now();
        let running = Running::start(&call, &[], false, Instant::now() + deadline).unwrap();
        assert_eq!(running.recv(), Ok(Some("hi".to_string())));
        assert_eq!(running.output(), Err(TimedOut));
        assert!(started.elapsed() < deadline + Duration::from_secs(10));
        let child: i32 = fs::read_to_string(dir.join("child"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        drop(running);
        assert!(until(|| gone(child)), "the CLI's child outlived it");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_merged_cli_gives_its_stderr_as_lines_and_tells_how_it_exited() {
        let dir = env::temp_dir();
        for (code, ok) in [(0, true), (3, false)] {
            let call = Call {
                argv: vec![
                    "/bin/sh".into(),
                    "-c".into(),
                    format!("echo out; echo err >&2; exit {code}"),
                ],
                env: HashMap::new(),
                cwd: dir.clone(),
            };
            let deadline = Instant::now() + Duration::from_secs(60);
            let mut running = Running::start_merged(&call, &[], false, deadline).unwrap();
            assert_eq!(running.output(), Ok("out\nerr".to_string()));
            for _ in 0..2 {
                assert_eq!(running.succeeded(deadline), Ok(ok));
            }
        }
    }

    #[test]
    fn a_cli_is_started_without_forking_the_host() {
        thread_local! {
            static FORKS: Cell<u32> = const { Cell::new(0) };
        }
        // Runs in the thread that forks, so a test beside this one is never counted.
        extern "C" fn count() {
            FORKS.set(FORKS.get() + 1);
        }
        assert_eq!(unsafe { libc::pthread_atfork(Some(count), None, None) }, 0);
        let call = Call {
            argv: vec!["/bin/sh".into(), "-c".into(), "echo out".into()],
            env: HashMap::from([("PATH".to_string(), "/bin".to_string())]),
            cwd: env::temp_dir(),
        };
        let deadline = Instant::now() + Duration::from_secs(60);
        for running in [
            Running::start(&call, &[], false, deadline),
            Running::start_merged(&call, &[], false, deadline),
        ] {
            assert_eq!(running.unwrap().output(), Ok("out".to_string()));
        }
        assert_eq!(FORKS.get(), 0);
    }

    #[test]
    fn a_cli_is_found_on_the_path_it_is_given() {
        let env = HashMap::from([("PATH".to_string(), "/nowhere::/bin".to_string())]);
        assert_eq!(find("sh", &env), PathBuf::from("/bin/sh"));
        assert!(on_path("sh", &env));
        assert!(!on_path("no-such-program", &env));
        assert!(!on_path("sh", &HashMap::new()));
    }
}
