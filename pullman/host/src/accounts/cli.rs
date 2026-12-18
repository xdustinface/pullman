//! Runs an agent's CLI for a few questions over its stdin and stdout, as `accounts/base.py`
//! does. The CLI runs in a session of its own and is always killed with its whole process
//! group, since an npm install runs the real binary as a child.

use std::collections::HashMap;
use std::ffi::CString;
use std::io::{self, BufRead, BufReader, Write};
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, Command, Stdio};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError};
use std::thread;
use std::time::Instant;

/// How to run one CLI: the program and its words, the whole environment and the folder.
pub(super) struct Call {
    pub(super) argv: Vec<String>,
    pub(super) env: HashMap<String, String>,
    pub(super) cwd: PathBuf,
}

/// The CLI ran out of time before it answered.
#[derive(Debug, PartialEq)]
pub(super) struct TimedOut;

/// A running CLI. Dropping it kills the CLI's whole process group.
pub(super) struct Running {
    child: Child,
    stdin: Option<ChildStdin>,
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
            .stdout(Stdio::piped())
            .stderr(Stdio::null());
        // A session of its own, as Python's `start_new_session`, so its group can be killed.
        unsafe {
            command.pre_exec(|| {
                if libc::setsid() == -1 {
                    return Err(io::Error::last_os_error());
                }
                Ok(())
            });
        }
        let mut child = command.spawn()?;
        let stdin = child.stdin.take();
        let stdout = child
            .stdout
            .take()
            .ok_or_else(|| io::Error::other("no stdout"))?;
        let (tx, lines) = mpsc::channel();
        thread::spawn(move || {
            let mut reader = BufReader::new(stdout);
            let mut raw = Vec::new();
            loop {
                raw.clear();
                match reader.read_until(b'\n', &mut raw) {
                    Ok(0) | Err(_) => break,
                    Ok(_) => {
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
            stdin,
            lines,
            deadline,
        })
    }

    /// Writes one line to the CLI.
    pub(super) fn send(&mut self, line: &str) -> io::Result<()> {
        let stdin = self
            .stdin
            .as_mut()
            .ok_or_else(|| io::Error::other("the CLI takes no input"))?;
        stdin.write_all(format!("{line}\n").as_bytes())?;
        stdin.flush()
    }

    /// Returns the CLI's next line, or None once it closed its output.
    pub(super) fn recv(&self) -> Result<Option<String>, TimedOut> {
        let left = self.deadline.saturating_duration_since(Instant::now());
        match self.lines.recv_timeout(left) {
            Ok(line) => Ok(Some(line)),
            Err(RecvTimeoutError::Timeout) => Err(TimedOut),
            Err(RecvTimeoutError::Disconnected) => Ok(None),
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
}

impl Drop for Running {
    fn drop(&mut self) {
        // Before the wait, so the group's id cannot have passed to another process yet.
        if let Ok(pid) = i32::try_from(self.child.id()) {
            unsafe { libc::killpg(pid, libc::SIGKILL) };
        }
        let _ = self.child.wait();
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
    fn a_cli_is_found_on_the_path_it_is_given() {
        let env = HashMap::from([("PATH".to_string(), "/nowhere::/bin".to_string())]);
        assert_eq!(find("sh", &env), PathBuf::from("/bin/sh"));
        assert!(on_path("sh", &env));
        assert!(!on_path("no-such-program", &env));
        assert!(!on_path("sh", &HashMap::new()));
    }
}
