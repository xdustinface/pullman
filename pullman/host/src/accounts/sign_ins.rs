//! Adding, signing in again and removing accounts, as `accounts/__init__.py` does, and the
//! sign-in the page started, one at a time for the host, as `accounts/sign_ins.py` runs one for
//! a board.
//!
//! A code or an API key pasted on the page goes to the CLI on its stdin, and stays in memory until
//! the sign-in is closed or replaced, or the host stops. It is never logged, written to a file or
//! sent back to the page, also when the CLI repeats it. The login the CLI makes stays where the CLI
//! keeps it, in the account's folder or the system's keychain.

use std::cmp::Reverse;
use std::collections::{HashMap, HashSet, VecDeque};
use std::mem;
use std::os::unix::process::CommandExt;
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
use crate::accounts::{Accounts, antigravity, claude, codex, files, google_switched, name, on_api};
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
/// What a message shows in place of a pasted code.
const MASKED: &str = "[sign-in code]";
/// The shortest half of a `code#state` pair masked by itself. A shorter one is no secret, and
/// masking it would garble ordinary words.
const HALF_MIN: usize = 8;
/// What stands for the part a page leaves out of a key it no longer shows whole.
const KEY_GAPS: [&str; 3] = ["...", "…", "*"];

/// The vendor's page a sign-in waits on, empty until it is known. With `takes_code`, that page
/// can end in a code to hand back. With `takes_key` as well, it makes an API key to hand back
/// instead. `key_taken` says that one was accepted, after which nothing takes it back.
#[derive(Clone, Default)]
struct Page {
    url: String,
    takes_code: bool,
    takes_key: bool,
    key_taken: bool,
}

/// A vendor's own sign-in that the operator finishes in the browser.
pub(super) struct Browser {
    page: Mutex<Page>,
    /// The codes the CLI has not taken yet.
    codes: Mutex<VecDeque<String>>,
    /// Every code pasted, kept as long as the sign-in so that none reaches the page again.
    pasted: Mutex<Vec<String>>,
    cancelled: AtomicBool,
    deadline: Instant,
}

impl Browser {
    fn new(within: Duration) -> Self {
        Self {
            page: Mutex::default(),
            codes: Mutex::new(VecDeque::new()),
            pasted: Mutex::new(Vec::new()),
            cancelled: AtomicBool::new(false),
            deadline: Instant::now() + within,
        }
    }

    /// When the sign-in gives up.
    pub(super) fn deadline(&self) -> Instant {
        self.deadline
    }

    /// Shows the vendor's page at `url`, and whether it can end in a code. An address that
    /// holds a pasted code is the CLI repeating it, and is not shown.
    pub(super) fn show(&self, url: &str, takes_code: bool) {
        if self.pasted().iter().any(|code| url.contains(code)) {
            return;
        }
        self.turn_to(Page {
            url: url.to_string(),
            takes_code,
            ..Page::default()
        });
    }

    fn turn_to(&self, page: Page) {
        *self.page.lock().unwrap_or_else(PoisonError::into_inner) = page;
    }

    fn page(&self) -> Page {
        self.page
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .clone()
    }

    fn pasted(&self) -> MutexGuard<'_, Vec<String>> {
        self.pasted.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Returns `text` with every pasted code masked, whole or as either half of `code#state`.
    fn without_codes(&self, text: &str) -> String {
        let pasted = self.pasted();
        let halves = pasted
            .iter()
            .flat_map(|code| code.split('#'))
            .filter(|half| half.chars().count() >= HALF_MIN);
        let mut secrets: Vec<&str> = pasted.iter().map(String::as_str).chain(halves).collect();
        // The longest first, so a whole code is never left half masked.
        secrets.sort_by_key(|secret| Reverse(secret.len()));
        secrets.into_iter().fold(text.to_string(), |said, secret| {
            said.replace(secret, MASKED)
        })
    }

    /// Hands over what the operator pasted. Fails when it cannot be the key that is awaited.
    fn paste(&self, code: String) -> Result<(), String> {
        let page = self.page();
        if page.takes_key {
            check_key(&code)?;
            // Before the sign-in picks it up, so the page offers no Cancel in between.
            self.turn_to(Page {
                url: page.url,
                key_taken: true,
                ..Page::default()
            });
        }
        self.pasted().push(code.clone());
        self.codes
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .push_back(code);
        Ok(())
    }

    fn next_code(&self) -> Option<String> {
        self.codes
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
            .pop_front()
    }

    fn cancel(&self) {
        self.cancelled.store(true, Ordering::SeqCst);
    }

    /// Returns the CLI's next line, or None once it closed its output, and hands it any pasted
    /// code. Fails once the sign-in is cancelled or out of time.
    pub(super) fn next_line(&self, running: &mut Running) -> Result<Option<String>, String> {
        loop {
            self.fail_if_over()?;
            if let Some(code) = self.next_code() {
                running
                    .send(&code)
                    .map_err(|e| format!("the sign-in did not take the code: {e}"))?;
            }
            if let Ok(line) = running.recv_by(Instant::now() + SIGN_IN_POLL) {
                return Ok(line);
            }
        }
    }

    /// Returns the API key the operator pastes. The page at `url` makes one. Fails as `next_line`
    /// does.
    pub(super) fn ask_key(&self, url: &str) -> Result<String, String> {
        self.turn_to(Page {
            url: url.to_string(),
            takes_code: true,
            takes_key: true,
            ..Page::default()
        });
        loop {
            self.fail_if_over()?;
            if let Some(key) = self.next_code() {
                return Ok(key);
            }
            thread::sleep(SIGN_IN_POLL);
        }
    }

    fn fail_if_over(&self) -> Result<(), String> {
        if self.cancelled.load(Ordering::SeqCst) {
            return Err("the sign-in was cancelled".to_string());
        }
        if Instant::now() > self.deadline {
            return Err("nobody finished the sign-in in time".to_string());
        }
        Ok(())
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
        // Else a Ctrl-C meant for the host would also reach a browser it started.
        .process_group(0)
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

impl Failure {
    /// Another account in the list, called `email`, has the login.
    fn already_added(email: &str) -> Self {
        Self {
            message: format!("{email} is already added"),
            already_added: true,
        }
    }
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

/// One sign-in. Without an `account` it adds one to `provider`, of the kind `api` picks.
pub(super) struct SignIn {
    provider: String,
    account: Option<Account>,
    /// Whether the account pays by API usage.
    api: bool,
    browser: Browser,
    outcome: Mutex<Outcome>,
}

/// The host's sign-ins, of which one at a time is the page's.
#[derive(Default)]
pub(super) struct SignIns {
    /// The one the page shows, until it is closed.
    current: Option<Arc<SignIn>>,
    /// Every one not known to have ended. A cancelled one still signs out and deletes its folder.
    running: Vec<JoinHandle<()>>,
    /// Set once the host stops, after which none starts.
    closed: bool,
}

impl SignIns {
    /// Drops the current sign-in, ended or not.
    fn cancel(&mut self) {
        if let Some(dropped) = self.current.take() {
            dropped.browser.cancel();
        }
    }

    /// Fails while the current sign-in stores its key, so nothing drops it before it ends.
    fn check_not_storing(&self) -> Result<(), Refusal> {
        if self.current.as_ref().is_some_and(|s| s.stores_key()) {
            return Err(Refusal::Failed(
                "the key is already being stored".to_string(),
            ));
        }
        Ok(())
    }
}

impl SignIn {
    fn outcome(&self) -> MutexGuard<'_, Outcome> {
        self.outcome.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Whether the key it was given is still being stored.
    fn stores_key(&self) -> bool {
        self.outcome().step == WAITING && self.browser.page().key_taken
    }

    /// The sign-in as the page gets it. Neither a code nor a login is in it.
    fn shown(&self) -> Value {
        let page = self.browser.page();
        let outcome = self.outcome();
        json!({
            "provider": self.provider,
            // The account signed in to again, None while one is added.
            "account": self.account.as_ref().map(|a| a.id.clone()),
            "api": self.api,
            "step": outcome.step,
            "url": page.url,
            "takes_code": page.takes_code,
            "takes_key": page.takes_key,
            "error": outcome.error,
            "email": outcome.signed.as_ref().map_or("", |a| a.email.as_str()),
            "signed": outcome.signed.as_ref().map(|a| a.id.clone()),
        })
    }
}

impl Accounts {
    /// Does what the page asks of the accounts besides a check and a switch: `add`, `sign_in`,
    /// `code`, `cancel` and `remove`. With `api`, an account it adds pays by API usage. Returns
    /// what to say.
    pub(crate) fn act(
        self: &Arc<Self>,
        op: &str,
        provider: &str,
        id: &str,
        code: &str,
        api: bool,
    ) -> Result<String, Refusal> {
        match op {
            "add" => {
                if !self.installed().iter().any(|p| p.id() == provider) {
                    return Err(Refusal::Failed("that agent is not installed".to_string()));
                }
                self.start_sign_in(provider, None, api)
            }
            "code" => {
                let code = code.trim();
                if code.is_empty() || code.chars().count() > CODE_MAX || !printable(code) {
                    return Err(Refusal::Invalid("that is not a sign-in code".to_string()));
                }
                if !self.paste(code).map_err(Refusal::Invalid)? {
                    return Err(Refusal::Failed(
                        "no sign-in is waiting for a code".to_string(),
                    ));
                }
                Ok("passed the code on".to_string())
            }
            "cancel" => {
                let mut sign_ins = self.sign_ins();
                sign_ins.check_not_storing()?;
                sign_ins.cancel();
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
                    let api = on_api(&account);
                    return self.start_sign_in(provider, Some(account), api);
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
        self.sign_ins()
            .current
            .as_ref()
            .map_or(Value::Null, |s| s.shown())
    }

    /// Cancels a waiting sign-in, lets none start after it, and waits up to `CLOSE_TIMEOUT` for
    /// every one to end, so no CLI and no half-added folder outlives the host.
    pub(crate) fn close(&self) {
        let running = {
            let mut sign_ins = self.sign_ins();
            sign_ins.closed = true;
            sign_ins.cancel();
            mem::take(&mut sign_ins.running)
        };
        let gave_up = Instant::now() + CLOSE_TIMEOUT;
        while running.iter().any(|r| !r.is_finished()) && Instant::now() < gave_up {
            thread::sleep(Duration::from_millis(20));
        }
    }

    fn sign_ins(&self) -> MutexGuard<'_, SignIns> {
        self.sign_ins.lock().unwrap_or_else(PoisonError::into_inner)
    }

    /// Starts a sign-in, in place of one still waiting, unless that one's key is being stored.
    /// Returns what to say.
    fn start_sign_in(
        self: &Arc<Self>,
        provider: &str,
        account: Option<Account>,
        api: bool,
    ) -> Result<String, Refusal> {
        let begun = Arc::new(SignIn {
            provider: provider.to_string(),
            account,
            api,
            browser: Browser::new(SIGN_IN_TIMEOUT),
            outcome: Mutex::new(Outcome {
                step: WAITING,
                error: String::new(),
                signed: None,
            }),
        });
        let accounts = Arc::clone(self);
        let running = Arc::clone(&begun);
        // One lock for the swap, so of two starts at once neither keeps running unseen.
        let dropped = {
            let mut sign_ins = self.sign_ins();
            if sign_ins.closed {
                return Err(Refusal::Failed("the host is stopping".to_string()));
            }
            sign_ins.check_not_storing()?;
            sign_ins.running.retain(|r| !r.is_finished());
            sign_ins
                .running
                .push(thread::spawn(move || accounts.run_sign_in(&running)));
            sign_ins.current.replace(begun)
        };
        if let Some(dropped) = dropped {
            dropped.browser.cancel();
        }
        let vendor = Provider::of(provider);
        let label = vendor.map_or(provider, |p| p.label());
        Ok(if api && vendor.is_some_and(Provider::takes_key) {
            format!("paste an API key to sign in to {label}")
        } else {
            format!("finish signing in to {label} in your browser")
        })
    }

    fn run_sign_in(&self, sign_in: &SignIn) {
        let result = match &sign_in.account {
            None => self.add(&sign_in.provider, sign_in.api, &sign_in.browser),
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
                // The CLI words most failures, and may repeat the code it refused.
                outcome.error = sign_in.browser.without_codes(&failure.message);
                // A failed sign-in can still have changed or dropped the login it renewed.
                sign_in.account.clone()
            }
        };
        // A check starts CLIs of its own, which a closing host would wait for or leave behind.
        if let Some(account) = touched
            && !self.sign_ins().closed
        {
            self.check_one(account);
        }
    }

    /// Hands the CLI what the operator pasted. Returns whether it was awaited. Fails when it
    /// cannot be the API key that is awaited.
    fn paste(&self, code: &str) -> Result<bool, String> {
        // Locked to the end, so a cancel at the same time comes before the key or after it.
        let sign_ins = self.sign_ins();
        let Some(current) = &sign_ins.current else {
            return Ok(false);
        };
        if current.outcome().step != WAITING || !current.browser.page().takes_code {
            return Ok(false);
        }
        current.browser.paste(code.to_string())?;
        Ok(true)
    }

    /// Adds an account to `provider` once the operator signed in to its new folder. With `api` it
    /// is one that pays by API usage. A failed sign-in deletes the folder again, unless its
    /// sign-out failed: a login in the system's keychain is filed under the folder's path, so the
    /// error names the path.
    fn add(&self, provider: &str, api: bool, browser: &Browser) -> Result<Account, Failure> {
        let vendor = Provider::of(provider).ok_or_else(|| "no such provider".to_string())?;
        if !cli::on_path(vendor.command(), &self.machine.env) {
            return Err(format!("{} is not installed", vendor.label()).into());
        }
        if vendor == Provider::Antigravity && self.store.in_use(provider)?.is_some() {
            return Err("This machine already has a linked Google account"
                .to_string()
                .into());
        }
        if api && vendor.api_plan().is_empty() {
            let label = vendor.label();
            return Err(format!("{label} has no accounts that pay by API usage").into());
        }
        let mut account = self.store.new_home(provider, epoch())?;
        if api {
            account.plan = vendor.api_plan().to_string();
        }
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
        if vendor == Provider::Antigravity && signed.identity != account.identity {
            return Err(google_switched(account).into());
        }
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
    ) -> Result<(), Failure> {
        let call = self.call(vendor, account)?;
        let api = on_api(account);
        let done = match vendor {
            Provider::Claude => claude::sign_in(&call, &account.email, api, browser),
            Provider::Antigravity => {
                antigravity::sign_in(&call, browser, Instant::now() + self.timeouts.status)
            }
            Provider::Codex if api => {
                let key = browser.ask_key(codex::KEYS_URL)?;
                // Before the key is stored, since storing it takes the place of the account's own.
                let others = self.others(account)?;
                if let Some(other) = others.iter().find(|o| codex::shown_as(&key, &o.identity)) {
                    return Err(Failure::already_added(&other.email));
                }
                codex::store_key(&call, self.timeouts.codex, &key)
            }
            Provider::Codex => codex::sign_in(&call, self.timeouts.codex, browser),
        };
        done.map_err(Failure::from)
    }

    /// The other accounts of `account`'s provider.
    fn others(&self, account: &Account) -> Result<Vec<Account>, String> {
        let mut others = self.listed()?;
        others.retain(|a| a.provider == account.provider && a.id != account.id);
        Ok(others)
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
        let others = self.others(account)?;
        if !login.identity.is_empty() && others.iter().any(|o| o.identity == login.identity) {
            let _ = self.sign_out(account);
            return Err(Failure::already_added(&login.email));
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
        if in_use && !self.others(account)?.is_empty() {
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
            Path::new(program).file_name().and_then(|n| n.to_str()) == Some(vendor.command())
                && format!("{line} ").contains(&selected)
        }))
    }

    /// Has the CLI drop the login, which can sit outside the folder in the system's keychain.
    fn sign_out(&self, account: &Account) -> Result<(), String> {
        let vendor =
            Provider::of(&account.provider).ok_or_else(|| "no such provider".to_string())?;
        // Unlinking a shared login must never sign the other apps out.
        if vendor.sign_out_words().is_empty() {
            return Ok(());
        }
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

/// Fails when `key` cannot be a whole API key.
fn check_key(key: &str) -> Result<(), String> {
    if KEY_GAPS.iter().any(|gap| key.contains(gap)) {
        return Err(
            "that key is shortened. The whole key is shown only once, when you make it".to_string(),
        );
    }
    if key.is_empty() || !key.bytes().all(|b| b.is_ascii_graphic()) {
        return Err("that is not an API key".to_string());
    }
    Ok(())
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
    /// line as what it says next, and the reason on stderr when the code is refused. The page
    /// ends in the word after `auth login`, which are the shell's first two.
    const CLAUDE: &str = r#"echo $$ > "$PIDFILE"
echo "Opening browser to sign in"
echo "If the browser did not open, visit:"
echo "https://claude.example/code$2"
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

    fn sign_in(call: Call, api: bool, browser: &Arc<Browser>) -> JoinHandle<Result<(), String>> {
        let browser = Arc::clone(browser);
        thread::spawn(move || claude::sign_in(&call, "", api, &browser))
    }

    #[test]
    fn claude_shows_its_page_takes_the_pasted_code_and_says_why_it_refused_one() {
        for (code, api, page, ended) in [
            ("right", false, "https://claude.example/code", Ok(())),
            (
                "right",
                true,
                "https://claude.example/code--console",
                Ok(()),
            ),
            (
                "wrong",
                false,
                "https://claude.example/code",
                Err("That code was not accepted.".to_string()),
            ),
        ] {
            let (call, dir) = signing_in(code);
            let browser = Arc::new(Browser::new(Duration::from_secs(120)));
            let running = sign_in(call, api, &browser);
            assert!(
                until(|| browser.page().takes_code),
                "the page was never shown"
            );
            assert_eq!(browser.page().url, page);
            browser.paste(code.to_string()).unwrap();
            assert_eq!(running.join().unwrap(), ended);
            fs::remove_dir_all(&dir).unwrap();
        }
    }

    #[test]
    fn a_cancelled_sign_in_ends_and_its_cli_is_killed() {
        let (call, dir) = signing_in("cancel");
        let browser = Arc::new(Browser::new(Duration::from_secs(120)));
        let running = sign_in(call, false, &browser);
        assert!(
            until(|| browser.page().takes_code),
            "the page was never shown"
        );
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
    fn closing_waits_for_a_sign_in_cancelled_just_before_and_lets_none_start_after() {
        let home = env::temp_dir().join(format!("pullman-closing-{}", process::id()));
        let _ = fs::remove_dir_all(&home);
        fs::create_dir_all(home.join("bin")).unwrap();
        let fake = home.join("bin/claude");
        // Its sign-out is slow, so a close that did not wait would leave the folder.
        let script = "#!/bin/sh\n\
                      [ \"$2\" = logout ] && exec sleep 1\n\
                      echo https://claude.example/code\nread -r code\n";
        fs::write(&fake, script).unwrap();
        fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
        let env = HashMap::from([
            (
                "PATH".to_string(),
                format!("{}:/bin:/usr/bin", home.join("bin").display()),
            ),
            ("TMPDIR".to_string(), home.display().to_string()),
        ]);
        let accounts = Arc::new(Accounts::new(&home, env));
        let folders =
            || fs::read_dir(accounts.store.root.join("accounts/claude")).map_or(0, Iterator::count);
        assert!(accounts.act("add", "claude", "", "", false).is_ok());
        assert!(until(
            || accounts.sign_in_shown()["takes_code"] == json!(true)
        ));
        assert_eq!(folders(), 1);
        assert!(accounts.act("cancel", "", "", "", false).is_ok());
        let asked = Instant::now();
        accounts.close();
        // Gone by the time it returns, unless a loaded machine used up the time it waits.
        assert!(folders() == 0 || asked.elapsed() >= CLOSE_TIMEOUT);
        assert!(until(|| folders() == 0), "its folder was left");
        assert!(matches!(
            accounts.act("add", "claude", "", "", false),
            Err(Refusal::Failed(why)) if why == "the host is stopping"
        ));
        assert_eq!(folders(), 0);
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn a_pasted_code_is_masked_whole_or_by_halves_and_never_shown_as_the_page() {
        let browser = Browser::new(Duration::from_secs(120));
        browser.show("https://claude.example/code?state=fake-state", true);
        for code in ["fake-code-one#fake-state", "ab#c"] {
            browser.paste(code.to_string()).unwrap();
        }
        for (said, shown) in [
            (
                "fake-code-one#fake-state was refused",
                "[sign-in code] was refused",
            ),
            ("no fake-code-one here", "no [sign-in code] here"),
            ("bad state fake-state", "bad state [sign-in code]"),
            ("ab#c", "[sign-in code]"),
            ("a cab is fine", "a cab is fine"),
        ] {
            assert_eq!(browser.without_codes(said), shown);
        }
        browser.show("https://claude.example/?c=fake-code-one#fake-state", true);
        assert_eq!(
            browser.page().url,
            "https://claude.example/code?state=fake-state"
        );
    }

    #[test]
    fn only_a_printable_code_is_taken() {
        assert!(printable("abc-DEF_123#x y"));
        for bad in ["two\nlines", "tab\there", "nul\0", "nb\u{a0}sp"] {
            assert!(!printable(bad), "{bad:?} was taken");
        }
    }

    #[test]
    fn only_a_whole_api_key_is_taken() {
        assert_eq!(check_key("sk-proj-Fake_0-9.x"), Ok(()));
        for (key, why) in [
            ("sk-proj-...wxyz1", "that key is shortened"),
            ("sk-proj-…wxyz1", "that key is shortened"),
            ("sk-proj-***wxyz1", "that key is shortened"),
            ("two words", "that is not an API key"),
            ("sk-ключ", "that is not an API key"),
            ("", "that is not an API key"),
        ] {
            assert!(check_key(key).unwrap_err().starts_with(why), "{key:?}");
        }
    }

    #[test]
    fn a_key_is_asked_for_until_one_is_pasted_or_the_sign_in_is_over() {
        let ask = |browser: &Arc<Browser>| {
            let browser = Arc::clone(browser);
            thread::spawn(move || browser.ask_key("https://keys.example"))
        };
        let browser = Arc::new(Browser::new(Duration::from_secs(120)));
        let asked = ask(&browser);
        assert!(until(|| browser.page().takes_key), "no key was asked for");
        assert!(browser.paste("sk-***".to_string()).is_err());
        browser.paste("sk-fake-key".to_string()).unwrap();
        // The page stops asking at once, also while the sign-in has yet to pick the key up.
        let page = browser.page();
        assert_eq!(
            (page.url.as_str(), page.takes_code, page.takes_key),
            ("https://keys.example", false, false)
        );
        assert_eq!(asked.join().unwrap(), Ok("sk-fake-key".to_string()));

        let browser = Arc::new(Browser::new(Duration::from_secs(120)));
        let asked = ask(&browser);
        browser.cancel();
        assert_eq!(
            asked.join().unwrap(),
            Err("the sign-in was cancelled".to_string())
        );
        let late = Arc::new(Browser::new(Duration::ZERO));
        assert_eq!(
            ask(&late).join().unwrap(),
            Err("nobody finished the sign-in in time".to_string())
        );
    }
}
