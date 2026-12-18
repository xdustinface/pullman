//! Adding, signing in again and removing accounts, as `accounts/__init__.py` does, and the
//! sign-in the page started, one at a time for the host, as `accounts/sign_ins.py` runs one for
//! a board.
//!
//! A code pasted on the page stays in memory until the sign-in hands it to the CLI on its stdin.
//! It is never logged, written to a file or sent back to the page. The login the CLI makes
//! stays where the CLI keeps it, in the account's folder or the system's keychain.

use std::collections::{HashMap, HashSet, VecDeque};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::accounts::cli::{self, Call, Running, TimedOut};
use crate::accounts::provider::Provider;
use crate::accounts::store::Account;
use crate::accounts::{Accounts, claude, codex, files, name};
use crate::machine::{Refusal, epoch};

// Where a sign-in stands.
const WAITING: &str = "waiting";
const DONE: &str = "done";
const FAILED: &str = "failed";
const ALREADY_ADDED: &str = "already_added";

/// How long a sign-in in the browser may take.
const SIGN_IN_TIMEOUT: Duration = Duration::from_secs(900);
/// How often a sign-in looks for a cancel or a pasted code.
const SIGN_IN_POLL: Duration = Duration::from_millis(300);
/// How long a closing host waits for a cancelled sign-in to take its folder away again.
const CLOSE_TIMEOUT: Duration = Duration::from_secs(5);
const SIGN_OUT_TIMEOUT: Duration = Duration::from_secs(30);
const PS_TIMEOUT: Duration = Duration::from_secs(15);
/// Longer than any code a provider shows. It only guards against a paste gone wrong.
const CODE_MAX: usize = 4096;

/// A vendor's own sign-in that the operator finishes in the browser. The page shows `url` once
/// it is known. With `takes_code`, that page can end in a code to hand back through `paste`.
pub(super) struct Browser {
    page: Mutex<(String, bool)>,
    codes: Mutex<VecDeque<String>>,
    cancelled: AtomicBool,
    deadline: Instant,
}

impl Browser {
    fn new(within: Duration) -> Self {
        Self {
            page: Mutex::new((String::new(), false)),
            codes: Mutex::new(VecDeque::new()),
            cancelled: AtomicBool::new(false),
            deadline: Instant::now() + within,
        }
    }

    /// When the sign-in gives up.
    pub(super) fn deadline(&self) -> Instant {
        self.deadline
    }

    /// Shows the vendor's page at `url`, and whether it can end in a code.
    pub(super) fn show(&self, url: &str, takes_code: bool) {
        *self.page.lock().unwrap_or_else(PoisonError::into_inner) = (url.to_string(), takes_code);
    }

    fn page(&self) -> (String, bool) {
        self.page
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn paste(&self, code: String) {
        self.codes
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push_back(code);
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }

    /// Returns the CLI's next line, or None once it closed its output, and hands it any pasted
    /// code. Fails once the sign-in is cancelled or out of time.
    pub(super) fn next_line(&self, running: &mut Running) -> Result<Option<String>, String> {
        while !self.cancelled.load(Ordering::SeqCst) {
            if Instant::now() > self.deadline {
                return Err("nobody finished the sign-in in time".to_string());
            }
            let code = self
                .codes
                .lock()
                .unwrap_or_else(PoisonError::into_inner)
                .pop_front();
            if let Some(code) = code {
                running
                    .send(&code)
                    .map_err(|e| format!("the sign-in did not take the code: {e}"))?;
            }
            if let Ok(line) = running.recv_by(Instant::now() + SIGN_IN_POLL) {
                return Ok(line);
            }
        }
        Err("the sign-in was cancelled".to_string())
    }
}

/// Opens `url` in the operator's browser, as Python's `webbrowser.open` does: with the command
/// `BROWSER` names when set, else the system's own opener.
pub(super) fn open_page(url: &str, env: &HashMap<String, String>) {
    let named = env
        .get("BROWSER")
        .and_then(|b| b.split(':').find(|entry| !entry.is_empty()));
    let argv: Vec<String> = match named {
        Some(command) if command.contains("%s") => command
            .split_whitespace()
            .map(|word| word.replace("%s", url))
            .collect(),
        Some(command) => vec![command.to_string(), url.to_string()],
        None if cfg!(target_os = "macos") => vec!["open".to_string(), url.to_string()],
        None => vec!["xdg-open".to_string(), url.to_string()],
    };
    let Some((program, words)) = argv.split_first() else {
        return;
    };
    let spawned = Command::new(cli::find(program, env))
        .args(words)
        .env_clear()
        .envs(env)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn();
    // Waited on apart, so it leaves no zombie behind.
    if let Ok(mut child) = spawned {
        thread::spawn(move || child.wait());
    }
}

/// Why an account could not be signed in to.
pub(super) struct Failure {
    message: String,
    /// The login belongs to another account in the list.
    already_added: bool,
}

impl From<String> for Failure {
    fn from(message: String) -> Self {
        Self {
            message,
            already_added: false,
        }
    }
}

struct Outcome {
    step: &'static str,
    error: String,
    signed: Option<Account>,
}

/// One sign-in. Without an `account` it adds one to `provider`.
pub(super) struct SignIn {
    provider: String,
    account: Option<Account>,
    browser: Browser,
    outcome: Mutex<Outcome>,
    thread: Mutex<Option<JoinHandle<()>>>,
}

impl SignIn {
    fn outcome(&self) -> MutexGuard<'_, Outcome> {
        self.outcome.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// The sign-in as the page gets it. Neither a code nor a login is in it.
    fn shown(&self) -> Value {
        let (url, takes_code) = self.browser.page();
        let outcome = self.outcome();
        json!({
            "provider": self.provider,
            // The account signed in to again, None while one is added.
            "account": self.account.as_ref().map(|a| a.id.clone()),
            "step": outcome.step,
            "url": url,
            "takes_code": takes_code,
            "error": outcome.error,
            "email": outcome.signed.as_ref().map_or("", |a| a.email.as_str()),
            "signed": outcome.signed.as_ref().map(|a| a.id.clone()),
        })
    }
}

impl Accounts {
    /// Does what the page asks of the accounts besides a check and a switch: `add`, `sign_in`,
    /// `code`, `cancel` and `remove`. Returns what to say.
    pub(crate) fn act(
        self: &Arc<Self>,
        op: &str,
        provider: &str,
        id: &str,
        code: &str,
    ) -> Result<String, Refusal> {
        match op {
            "add" => {
                if !self.installed().iter().any(|p| p.id() == provider) {
                    return Err(Refusal::Failed("that agent is not installed".to_string()));
                }
                self.start_sign_in(provider, None);
                Ok(finish_in_browser(provider))
            }
            "code" => {
                let code = code.trim();
                if code.is_empty() || code.chars().count() > CODE_MAX || !printable(code) {
                    return Err(Refusal::Invalid("that is not a sign-in code".to_string()));
                }
                if !self.paste(code) {
                    return Err(Refusal::Failed(
                        "no sign-in is waiting for a code".to_string(),
                    ));
                }
                Ok("passed the code on".to_string())
            }
            "cancel" => {
                self.cancel();
                Ok("closed the sign-in".to_string())
            }
            "sign_in" | "remove" => {
                let account = self
                    .listed()
                    .map_err(Refusal::Failed)?
                    .into_iter()
                    .find(|a| a.provider == provider && a.id == id)
                    .ok_or_else(|| {
                        Refusal::Failed("that account is not in the list any more".to_string())
                    })?;
                if op == "sign_in" {
                    self.start_sign_in(provider, Some(account));
                    return Ok(finish_in_browser(provider));
                }
                let called = name(&account);
                self.remove(&account).map_err(Refusal::Failed)?;
                Ok(format!("removed {called}"))
            }
            _ => Err(Refusal::Invalid("unknown account action".to_string())),
        }
    }

    /// The current sign-in as the page gets it, or null.
    pub(super) fn sign_in_shown(&self) -> Value {
        self.current_sign_in()
            .as_ref()
            .map_or(Value::Null, |s| s.shown())
    }

    /// Cancels a waiting sign-in and waits a moment for it to end, so no CLI and no half-added
    /// folder outlives the host.
    pub(crate) fn close(&self) {
        let Some(thread) = self.cancel() else {
            return;
        };
        let gave_up = Instant::now() + CLOSE_TIMEOUT;
        while !thread.is_finished() && Instant::now() < gave_up {
            thread::sleep(Duration::from_millis(20));
        }
    }

    fn current_sign_in(&self) -> MutexGuard<'_, Option<Arc<SignIn>>> {
        self.sign_in.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Starts a sign-in, in place of one still waiting.
    fn start_sign_in(self: &Arc<Self>, provider: &str, account: Option<Account>) {
        let begun = Arc::new(SignIn {
            provider: provider.to_string(),
            account,
            browser: Browser::new(SIGN_IN_TIMEOUT),
            outcome: Mutex::new(Outcome {
                step: WAITING,
                error: String::new(),
                signed: None,
            }),
            thread: Mutex::new(None),
        });
        let accounts = Arc::clone(self);
        let running = Arc::clone(&begun);
        // One lock for the swap, so of two starts at once neither keeps running unseen.
        let dropped = {
            let mut current = self.current_sign_in();
            let handle = thread::spawn(move || accounts.run_sign_in(&running));
            *begun.thread.lock().unwrap_or_else(PoisonError::into_inner) = Some(handle);
            current.replace(begun)
        };
        if let Some(dropped) = dropped {
            dropped.browser.cancel();
        }
    }

    fn run_sign_in(&self, sign_in: &SignIn) {
        let result = match &sign_in.account {
            None => self.add(&sign_in.provider, &sign_in.browser),
            Some(account) => self.sign_in_again(account, &sign_in.browser),
        };
        let touched = match result {
            Ok(signed) => {
                let mut outcome = sign_in.outcome();
                outcome.signed = Some(signed.clone());
                outcome.step = DONE;
                Some(signed)
            }
            Err(failure) => {
                let mut outcome = sign_in.outcome();
                outcome.step = if failure.already_added {
                    ALREADY_ADDED
                } else {
                    FAILED
                };
                outcome.error = failure.message;
                // A failed sign-in can still have changed or dropped the login it renewed.
                sign_in.account.clone()
            }
        };
        if let Some(account) = touched {
            self.check_one(account);
        }
    }

    /// Hands the CLI a code its page showed. Returns whether one is awaited.
    fn paste(&self, code: &str) -> bool {
        let current = self.current_sign_in().clone();
        let Some(current) = current else {
            return false;
        };
        if current.outcome().step != WAITING || !current.browser.page().1 {
            return false;
        }
        current.browser.paste(code.to_string());
        true
    }

    /// Drops the current sign-in, ended or not. Returns the thread that still cleans up.
    fn cancel(&self) -> Option<JoinHandle<()>> {
        let dropped = self.current_sign_in().take()?;
        dropped.browser.cancel();
        dropped
            .thread
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .take()
    }

    /// Adds an account to `provider` once the operator signed in to its new folder. A failed
    /// sign-in deletes the folder again, unless its sign-out failed: a login in the system's
    /// keychain is filed under the folder's path, so the error names the path.
    fn add(&self, provider: &str, browser: &Browser) -> Result<Account, Failure> {
        let vendor = Provider::of(provider).ok_or_else(|| "no such provider".to_string())?;
        if !cli::on_path(vendor.id(), &self.machine.env) {
            return Err(format!("{} is not installed", vendor.label()).into());
        }
        let account = self.store.new_home(provider, epoch())?;
        let added = (|| -> Result<Account, Failure> {
            // Before the sign-in, or the CLI would create its own copy of what is shared.
            self.prepare_folder(&account)?;
            self.sign_in(vendor, &account, browser)?;
            let signed = self.signed_in(&account)?;
            self.store.save(&signed)?;
            Ok(signed)
        })();
        let failure = match added {
            Ok(signed) => return Ok(signed),
            Err(failure) => failure,
        };
        if let Err(stuck) = self.sign_out(&account) {
            let folder = self.store.home(&account);
            return Err(format!(
                "{}. {stuck}, so its login stays in {}",
                failure.message,
                folder.display()
            )
            .into());
        }
        self.store.delete_home(&account);
        Err(failure)
    }

    /// Signs in to `account`'s folder again.
    fn sign_in_again(&self, account: &Account, browser: &Browser) -> Result<Account, Failure> {
        let vendor =
            Provider::of(&account.provider).ok_or_else(|| "no such provider".to_string())?;
        let folder = self.store.home(account);
        // Codex refuses to sign in to a folder that is gone.
        files::private_dir(&folder).map_err(|e| format!("{}: {e}", folder.display()))?;
        self.prepare_folder(account)?;
        self.sign_in(vendor, account, browser)?;
        let signed = self.signed_in(account)?;
        Ok(self
            .store
            .note(account, &signed.email, &signed.identity, &signed.plan)?)
    }

    fn prepare_folder(&self, account: &Account) -> Result<(), String> {
        self.prepare(account)
            .map_err(|e| format!("the folder of {} could not be set up: {e}", name(account)))
    }

    fn sign_in(
        &self,
        vendor: Provider,
        account: &Account,
        browser: &Browser,
    ) -> Result<(), String> {
        let call = self.call(vendor, account)?;
        match vendor {
            Provider::Claude => claude::sign_in(&call, &account.email, browser),
            Provider::Codex => codex::sign_in(&call, self.timeouts.codex, browser),
        }
    }

    /// Returns `account` as its folder is signed in now. Two folders on one login would be one
    /// account with two names and one set of limits, so a login already listed is refused.
    fn signed_in(&self, account: &Account) -> Result<Account, Failure> {
        let vendor =
            Provider::of(&account.provider).ok_or_else(|| "no such provider".to_string())?;
        let login = self.login(vendor, account)?;
        if !login.signed_in {
            return Err(format!("nobody signed in to {}", vendor.label()).into());
        }
        for other in self.listed()? {
            if other.provider != account.provider
                || other.id == account.id
                || login.identity.is_empty()
            {
                continue;
            }
            if other.identity == login.identity {
                let _ = self.sign_out(account);
                return Err(Failure {
                    message: format!("{} is already added", login.email),
                    already_added: true,
                });
            }
        }
        Ok(Account {
            email: login.email,
            identity: login.identity,
            plan: login.plan,
            ..account.clone()
        })
    }

    /// Signs `account` out and deletes its folder. Conversations live elsewhere and stay.
    /// Refuses while a session still runs on it, and keeps both the folder and the entry when
    /// the sign-out failed. The account in use goes only when no other could take over.
    fn remove(&self, account: &Account) -> Result<(), String> {
        let folder = self.store.home(account);
        let vendor =
            Provider::of(&account.provider).ok_or_else(|| "no such provider".to_string())?;
        let in_use = self
            .store
            .in_use(&account.provider)?
            .is_some_and(|i| i.account.id == account.id);
        let others = self
            .listed()?
            .iter()
            .any(|a| a.provider == account.provider && a.id != account.id);
        if in_use && others {
            return Err(format!(
                "{} is in use. Switch to another account first",
                name(account)
            ));
        }
        if self.running_on(vendor, account, &folder)? {
            return Err(format!(
                "{} still runs on {}. A board moves its sessions over as each comes to rest, so \
                 try again later or end them first",
                vendor.label(),
                name(account)
            ));
        }
        // Codex refuses to sign out of a folder that is gone.
        files::private_dir(&folder).map_err(|e| format!("{}: {e}", folder.display()))?;
        self.sign_out(account)?;
        self.store.drop_account(account)
    }

    /// Whether the provider's CLI runs on the account in `folder` now, started by a board or by
    /// hand. Only the environment of a process tells its account. It is read here and never kept.
    fn running_on(
        &self,
        vendor: Provider,
        account: &Account,
        folder: &Path,
    ) -> Result<bool, String> {
        let unread = || format!("what still runs on {} could not be read", name(account));
        let call = Call {
            argv: vec!["ps".to_string()],
            env: self.machine.env.clone(),
            cwd: self.machine.neutral_dir()?,
        };
        let deadline = Instant::now() + PS_TIMEOUT;
        let mut ps = Running::start(&call, &["xeww", "-o", "command="], false, deadline)
            .map_err(|_| unread())?;
        let listing = ps.output().map_err(|TimedOut| unread())?;
        if !ps.succeeded(deadline).map_err(|TimedOut| unread())? {
            return Err(unread());
        }
        let selected = format!(" {}={} ", vendor.home_env(), folder.display());
        // A build started in a session inherits its environment, so only the CLI itself counts.
        Ok(listing.lines().any(|line| {
            let program = line.split(' ').next().unwrap_or_default();
            Path::new(program).file_name().and_then(|n| n.to_str()) == Some(vendor.id())
                && format!("{line} ").contains(&selected)
        }))
    }

    /// Has the CLI drop the login, which can sit outside the folder in the system's keychain.
    fn sign_out(&self, account: &Account) -> Result<(), String> {
        let vendor =
            Provider::of(&account.provider).ok_or_else(|| "no such provider".to_string())?;
        let label = vendor.label();
        let call = self.call(vendor, account)?;
        let deadline = Instant::now() + SIGN_OUT_TIMEOUT;
        let late = |TimedOut| format!("{label} could not be signed out: it did not finish in time");
        let mut running = Running::start(&call, vendor.sign_out_words(), false, deadline)
            .map_err(|e| format!("{label} could not be signed out: {e}"))?;
        running.output().map_err(late)?;
        if running.succeeded(deadline).map_err(late)? {
            Ok(())
        } else {
            Err(format!("{label} could not be signed out"))
        }
    }

    /// Checks `account` now, such as after a sign-in, and writes it down over any older answer.
    fn check_one(&self, account: Account) {
        // Asked under the lock, so of two checks at once the later answer is the one kept.
        let Some(_held) = self.checks.lock(true) else {
            return;
        };
        let report = self.check(account, epoch(), true);
        let Ok(listed) = self.listed() else {
            return;
        };
        let ids: HashSet<String> = listed.into_iter().map(|a| a.id).collect();
        if let Err(why) = self.checks.keep(&[report], &ids, epoch()) {
            eprintln!("pullman-host: an account's check could not be kept: {why}");
        }
    }
}

fn finish_in_browser(provider: &str) -> String {
    let label = Provider::of(provider).map_or(provider, |p| p.label());
    format!("finish signing in to {label} in your browser")
}

/// Whether `text` holds only printable characters, as Python's `str.isprintable`: no control
/// character and no whitespace but the plain space.
fn printable(text: &str) -> bool {
    text.chars()
        .all(|c| c == ' ' || !(c.is_control() || c.is_whitespace()))
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::fs;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;
    use std::process;

    use super::*;
    use crate::accounts::cli::tests::{gone, until};

    /// Claude's sign-in as the CLI runs it: its page, then a prompt for the code on the same
    /// line as what it says next, and the reason on stderr when the code is refused.
    const CLAUDE: &str = r#"echo $$ > "$PIDFILE"
echo "Opening browser to sign in"
echo "If the browser did not open, visit:"
echo "https://claude.example/code"
printf "Paste code here if prompted > "
read -r code
[ "$code" = right ] && exit 0
echo "Couldn't log in: That code was not accepted." >&2
exit 1
"#;

    fn signing_in(name: &str) -> (Call, PathBuf) {
        let dir = env::temp_dir().join(format!("pullman-sign-in-{name}-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let pidfile = dir.join("pid");
        let call = Call {
            argv: vec!["/bin/sh".into(), "-c".into(), CLAUDE.into()],
            env: HashMap::from([("PIDFILE".to_string(), pidfile.display().to_string())]),
            cwd: dir.clone(),
        };
        (call, dir)
    }

    fn sign_in(call: Call, browser: &Arc<Browser>) -> JoinHandle<Result<(), String>> {
        let browser = Arc::clone(browser);
        thread::spawn(move || claude::sign_in(&call, "", &browser))
    }

    #[test]
    fn claude_shows_its_page_takes_the_pasted_code_and_says_why_it_refused_one() {
        for (code, ended) in [
            ("right", Ok(())),
            ("wrong", Err("That code was not accepted.".to_string())),
        ] {
            let (call, dir) = signing_in(code);
            let browser = Arc::new(Browser::new(Duration::from_secs(120)));
            let running = sign_in(call, &browser);
            assert!(until(|| browser.page().1), "the page was never shown");
            assert_eq!(browser.page().0, "https://claude.example/code");
            browser.paste(code.to_string());
            assert_eq!(running.join().unwrap(), ended);
            fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[test]
    fn a_cancelled_sign_in_ends_and_its_cli_is_killed() {
        let (call, dir) = signing_in("cancel");
        let browser = Arc::new(Browser::new(Duration::from_secs(120)));
        let running = sign_in(call, &browser);
        assert!(until(|| browser.page().1), "the page was never shown");
        let pid: i32 = fs::read_to_string(dir.join("pid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        browser.cancel();
        assert_eq!(
            running.join().unwrap(),
            Err("the sign-in was cancelled".to_string())
        );
        assert!(until(|| gone(pid)), "the cancelled CLI still runs");
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn only_a_printable_code_is_taken() {
        assert!(printable("abc-DEF_123#x y"));
        for bad in ["two\nlines", "tab\there", "nul\0", "nb\u{a0}sp"] {
            assert!(!printable(bad), "{bad:?} was taken");
        }
    }

    #[test]
    fn a_page_opens_with_the_browser_the_environment_names() {
        let dir = env::temp_dir().join(format!("pullman-browser-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let opened = dir.join("opened");
        let script = dir.join("browser");
        fs::write(
            &script,
            format!("#!/bin/sh\necho \"$@\" >> {}\n", opened.display()),
        )
        .unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
        for browser in [
            format!("{}", script.display()),
            format!(":{} --new %s", script.display()),
        ] {
            let env = HashMap::from([("BROWSER".to_string(), browser)]);
            open_page("https://x.example/a?b=c", &env);
        }
        assert!(until(
            || fs::read_to_string(&opened).is_ok_and(|o| o.lines().count() == 2)
        ));
        // Each opener runs apart, so the two can end in either order.
        let mut lines: Vec<String> = fs::read_to_string(&opened)
            .unwrap()
            .lines()
            .map(String::from)
            .collect();
        lines.sort();
        assert_eq!(
            lines,
            ["--new https://x.example/a?b=c", "https://x.example/a?b=c"]
        );
        fs::remove_dir_all(&dir).unwrap();
    }
}
