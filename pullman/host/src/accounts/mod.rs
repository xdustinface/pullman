//! The agent accounts of this machine, read once for every repo and served at
//! `/host/api/accounts` in the shape of a board's `accounts` panel.
//!
//! The host shares the boards' files: the list in `accounts.json` under `accounts.lock`, and
//! the checks in `checks.json` under `checks.lock`. Whoever takes `checks.lock` first runs a
//! round, so the host and a board never check at once. A board leaves the rounds to a running
//! host. Like a board, the host starts a round only when a page reads the accounts and a check
//! is due, so nothing is checked while no page is open.

mod antigravity;
mod checks;
mod claude;
mod cli;
mod codex;
pub(crate) mod files;
mod prepare;
mod provider;
mod sign_ins;
mod store;
mod websocket;

use std::collections::{HashMap, HashSet};
use std::io;
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::accounts::checks::{Checks, IN_USE_SECONDS, OTHERS_SECONDS};
use crate::accounts::cli::Call;
use crate::accounts::provider::{Login, Machine, PROVIDERS, Provider, Usage};
use crate::accounts::sign_ins::SignIns;
use crate::accounts::store::{Account, Store};
use crate::machine::epoch;
use crate::panel::Panel;

/// The folder of the added accounts' list and folders, under the home folder. It must not
/// move: macOS files a Claude login under its folder's path.
const ROOT: &str = ".local/share/pullman";
const TITLE: &str = "Accounts";
/// How long the page may keep a reading, as a board's panel says.
const TTL: f64 = 5.0;

// What an account's state can be.
const OK: &str = "ok";
const EXPIRING: &str = "expiring";
const SIGNED_OUT: &str = "signed_out";
const NO_PLAN: &str = "no_plan";
const UNKNOWN: &str = "unknown";
/// An account nobody checked yet.
const UNCHECKED: &str = "unchecked";

/// How long before a sign-in ends it counts as ending soon.
const EXPIRING_SECONDS: f64 = 3.0 * 86400.0;

/// How long each question to a CLI may take before it is killed.
struct Timeouts {
    status: Duration,
    usage: Duration,
    codex: Duration,
}

const TIMEOUTS: Timeouts = Timeouts {
    status: Duration::from_secs(30),
    usage: Duration::from_secs(30),
    codex: Duration::from_secs(20),
};

/// What a check of one account found. `error` says why something could not be read.
struct Report {
    account: Account,
    state: &'static str,
    expires_at: Option<f64>,
    usage: Option<Usage>,
    error: String,
    /// When the subscription began, as `Login::subscribed_at`.
    subscribed_at: Option<f64>,
}

impl Report {
    fn plain(
        account: Account,
        state: &'static str,
        expires_at: Option<f64>,
        error: String,
    ) -> Self {
        Self {
            account,
            state,
            expires_at,
            usage: None,
            error,
            subscribed_at: None,
        }
    }
}

/// What a switch did.
pub(crate) enum Switch {
    /// Nothing, since the account was in use already. Holds what to say.
    Kept(String),
    /// Moved later sessions from the account called `previous` onto the one called `name`.
    /// `previous` is None when the provider had no account in use.
    Made {
        name: String,
        previous: Option<String>,
    },
}

pub(crate) struct Accounts {
    store: Store,
    checks: Checks,
    machine: Machine,
    timeouts: Timeouts,
    /// The round running now, or the last one.
    round: Mutex<Option<JoinHandle<()>>>,
    /// The sign-ins the page started.
    sign_ins: Mutex<SignIns>,
}

impl Accounts {
    /// The accounts of the user whose home is `home`, asked with the host's environment `env`.
    pub(crate) fn new(home: &Path, env: HashMap<String, String>) -> Self {
        Self::with(home, env, TIMEOUTS)
    }

    fn with(home: &Path, env: HashMap<String, String>, timeouts: Timeouts) -> Self {
        let root = home.join(ROOT);
        Self {
            store: Store { root: root.clone() },
            checks: Checks { root },
            machine: Machine {
                env,
                home: home.to_path_buf(),
            },
            timeouts,
            round: Mutex::new(None),
            sign_ins: Mutex::default(),
        }
    }

    /// Returns `{"accounts": <panel>, "sign_in": <the page's sign-in or null>}`, and starts
    /// the checks that are due. Reads files and may start a round, so it runs off the async
    /// workers.
    pub(crate) fn read(self: &Arc<Self>) -> Value {
        self.start(false);
        let now = epoch();
        let panel = match self.providers() {
            Ok(data) => Panel::read("accounts".to_string(), TITLE, now, TTL, data),
            Err(why) => Panel {
                ok: false,
                error: Some(why),
                ..Panel::read("accounts".to_string(), TITLE, now, TTL, Value::Null)
            },
        };
        json!({ "accounts": panel, "sign_in": self.sign_in_shown() })
    }

    /// Checks every account now. Returns false when a round is running already.
    pub(crate) fn refresh(self: &Arc<Self>) -> bool {
        self.start(true)
    }

    /// Starts a round of the accounts whose last check is too old, or of all with `force`.
    /// Returns whether one started, which it does not while one runs.
    fn start(self: &Arc<Self>, force: bool) -> bool {
        let mut round = self.round.lock().unwrap_or_else(PoisonError::into_inner);
        if round.as_ref().is_some_and(|r| !r.is_finished()) {
            return false;
        }
        if !force && !self.due(epoch()).is_ok_and(|due| !due.is_empty()) {
            return false;
        }
        let accounts = Arc::clone(self);
        *round = Some(thread::spawn(move || accounts.run_round(force)));
        true
    }

    fn checking(&self) -> bool {
        let round = self.round.lock().unwrap_or_else(PoisonError::into_inner);
        round.as_ref().is_some_and(|r| !r.is_finished())
    }

    /// Checks what is due and writes it down. Does nothing while a board is at it.
    fn run_round(&self, force: bool) {
        let Some(_held) = self.checks.lock(false) else {
            return;
        };
        let found = if force {
            self.listed()
        } else {
            self.due(epoch())
        };
        let Ok(found) = found else {
            return;
        };
        // At once, since each check waits on a process of its own.
        let reports: Vec<Report> = thread::scope(|scope| {
            let running: Vec<_> = found
                .into_iter()
                .map(|account| scope.spawn(move || self.check(account, epoch(), true)))
                .collect();
            running.into_iter().filter_map(|r| r.join().ok()).collect()
        });
        // Listed again, since an account can be removed while it is checked.
        let Ok(listed) = self.listed() else {
            return;
        };
        let ids: HashSet<String> = listed.into_iter().map(|a| a.id).collect();
        if let Err(why) = self.checks.keep(&reports, &ids, epoch()) {
            eprintln!("pullman-host: the accounts' checks could not be kept: {why}");
        }
    }

    /// Returns the accounts whose last check is too old.
    fn due(&self, now: f64) -> Result<Vec<Account>, String> {
        let last = self.checks.read();
        let mut found = Vec::new();
        for account in self.listed()? {
            let current = self
                .store
                .in_use(&account.provider)?
                .is_some_and(|in_use| in_use.account.id == account.id);
            let checked = last
                .get(&account.id)
                .and_then(|c| c["checked_at"].as_f64())
                .unwrap_or(0.0);
            if now - checked
                >= if current {
                    IN_USE_SECONDS
                } else {
                    OTHERS_SECONDS
                }
            {
                found.push(account);
            }
        }
        Ok(found)
    }

    /// Returns the agents whose CLI is on the PATH. Claude too when neither Claude nor Codex is
    /// found, because a host started outside a login shell can miss both.
    fn installed(&self) -> Vec<Provider> {
        let mut found: Vec<Provider> = PROVIDERS
            .into_iter()
            .filter(|p| cli::on_path(p.command(), &self.machine.env))
            .collect();
        if !found.contains(&Provider::Claude) && !found.contains(&Provider::Codex) {
            found.insert(0, Provider::Claude);
        }
        found
    }

    /// Returns every account added to the installed providers.
    fn listed(&self) -> Result<Vec<Account>, String> {
        let added = self.store.added()?;
        Ok(self
            .installed()
            .into_iter()
            .flat_map(|p| added.iter().filter(move |a| a.provider == p.id()).cloned())
            .collect())
    }

    /// Every installed provider with its accounts and their last checks, as a board's panel
    /// holds them. A provider with no account is listed too, so one can be added. Its `in_use`
    /// is then null.
    fn providers(&self) -> Result<Value, String> {
        let last = self.checks.read();
        let listed = self.listed()?;
        let mut found: Vec<Value> = Vec::new();
        for provider in self.installed() {
            let in_use = self.store.in_use(provider.id())?;
            let rows: Vec<Value> = listed
                .iter()
                .filter(|a| a.provider == provider.id())
                .map(|a| row(a, last.get(&a.id).unwrap_or(&Value::Null)))
                .collect();
            found.push(json!({
                "id": provider.id(),
                "label": provider.label(),
                "api_plan": provider.api_plan(),
                "in_use": in_use.as_ref().map(|i| &i.account.id),
                "switched_at": in_use.as_ref().map(|i| &i.switched_at),
                "accounts": rows,
            }));
        }
        Ok(json!({ "providers": found, "checking": self.checking() }))
    }

    /// Starts every later session of `provider` on its account `id`, as `pullman accounts use`
    /// does. Refuses an account no session could run on, saying why.
    pub(crate) fn switch(&self, provider: &str, id: &str) -> Result<Switch, String> {
        let account = self
            .listed()?
            .into_iter()
            .find(|a| a.provider == provider && a.id == id)
            .ok_or("that account is not in the list any more")?;
        let previous = self.store.in_use(provider)?.map(|i| i.account);
        if let Some(previous) = previous.as_ref().filter(|p| p.id == account.id) {
            return Ok(Switch::Kept(format!(
                "{} is already in use",
                name(previous)
            )));
        }
        let report = self.check(account, epoch(), false);
        let account = report.account;
        let called = name(&account);
        match report.state {
            SIGNED_OUT if report.error == google_switched(&account) => return Err(report.error),
            SIGNED_OUT => {
                return Err(format!(
                    "{called} is signed out. Run `pullman accounts login {}` first",
                    account.id
                ));
            }
            NO_PLAN => {
                return Err(format!(
                    "{called} has no paid plan, so no session could run on it"
                ));
            }
            UNKNOWN => {
                return Err(format!("{called} could not be checked: {}", report.error));
            }
            _ => {}
        }
        self.prepare(&account)
            .map_err(|e| format!("the folder of {called} could not be set up: {e}"))?;
        self.store
            .use_account(&account, epoch())
            .map_err(|e| format!("the switch could not be saved: {e}"))?;
        Ok(Switch::Made {
            name: called,
            previous: previous.as_ref().map(name),
        })
    }

    /// Links an added account's folder to the CLI's own one, so a session can start on it.
    fn prepare(&self, account: &Account) -> io::Result<()> {
        let folder = self.store.home(account);
        let home = &self.machine.home;
        match Provider::of(&account.provider) {
            Some(Provider::Claude) => prepare::claude(&home.join(".claude"), home, &folder),
            Some(Provider::Codex) => prepare::codex(
                &self.machine.codex_folder(|p| self.store.is_account_home(p)),
                &folder,
            ),
            Some(Provider::Antigravity) | None => Ok(()),
        }
    }

    /// Asks the provider's CLI who `account` is signed in as and, with `limits`, for its limits.
    fn check(&self, account: Account, now: f64, limits: bool) -> Report {
        let Some(provider) = Provider::of(&account.provider) else {
            return Report::plain(account, UNKNOWN, None, "no such provider".to_string());
        };
        let login = match self.login(provider, &account) {
            Ok(login) => login,
            Err(why) => return Report::plain(account, UNKNOWN, None, why),
        };
        if provider == Provider::Antigravity && login.identity != account.identity {
            let error = if login.signed_in {
                google_switched(&account)
            } else {
                "Sign in again to the linked Google account in Settings, Accounts.".to_string()
            };
            return Report::plain(account, SIGNED_OUT, None, error);
        }
        if !login.signed_in {
            return Report::plain(account, SIGNED_OUT, None, String::new());
        }
        let mut account = account;
        let mut error = String::new();
        // An unnamed login can come from the environment, so it never replaces a known name.
        if !login.identity.is_empty() || account.identity.is_empty() {
            match self
                .store
                .note(&account, &login.email, &login.identity, &login.plan)
            {
                Ok(seen) => account = seen,
                Err(why) => error = why,
            }
        }
        let left = login.expires_at.map(|at| at - now);
        // The CLI can still call an ended sign-in logged in.
        if left.is_some_and(|l| l <= 0.0) {
            return Report::plain(account, SIGNED_OUT, login.expires_at, error);
        }
        if login.plan.is_empty() {
            return Report::plain(account, NO_PLAN, login.expires_at, error);
        }
        let usage = match limits.then(|| {
            if login.plan == provider.api_plan() {
                Ok(Usage {
                    limits: Vec::new(),
                    updated_at: epoch(),
                    reset_credits: 0,
                    credits_expire_at: None,
                })
            } else {
                self.usage(provider, &account)
            }
        }) {
            Some(Ok(usage)) => Some(usage),
            Some(Err(why)) => {
                error = why;
                None
            }
            None => None,
        };
        let ending = left.is_some_and(|l| l < EXPIRING_SECONDS);
        Report {
            account,
            state: if ending { EXPIRING } else { OK },
            expires_at: login.expires_at,
            usage,
            error,
            subscribed_at: login.subscribed_at,
        }
    }

    fn login(&self, provider: Provider, account: &Account) -> Result<Login, String> {
        let call = self.call(provider, account)?;
        match provider {
            Provider::Claude => {
                let folder = self.store.home(account);
                claude::login(&call, &folder, Instant::now() + self.timeouts.status)
            }
            Provider::Antigravity => {
                antigravity::login(&call, Instant::now() + self.timeouts.status)
            }
            Provider::Codex => codex::login(&call, self.timeouts.codex),
        }
    }

    fn usage(&self, provider: Provider, account: &Account) -> Result<Usage, String> {
        let call = self.call(provider, account)?;
        match provider {
            Provider::Claude => claude::usage(&call, Instant::now() + self.timeouts.usage, epoch()),
            Provider::Antigravity => {
                antigravity::usage(&call, Instant::now() + self.timeouts.usage, epoch())
            }
            Provider::Codex => codex::usage(&call, self.timeouts.codex, epoch()),
        }
    }

    /// How to run `provider`'s CLI on `account`: the plain command, as `pullman accounts` runs
    /// it, in an empty folder so no project's settings apply.
    fn call(&self, provider: Provider, account: &Account) -> Result<Call, String> {
        Ok(Call {
            argv: vec![provider.command().to_string()],
            env: self.machine.env(provider, &self.store.home(account)),
            cwd: self.machine.neutral_dir()?,
        })
    }
}

/// Returns what to call an account in a sentence.
fn name(account: &Account) -> String {
    if account.email.is_empty() {
        account.id.clone()
    } else {
        account.email.clone()
    }
}

/// Whether `account` pays by API usage, so it has no limits.
fn on_api(account: &Account) -> bool {
    Provider::of(&account.provider)
        .is_some_and(|p| !p.api_plan().is_empty() && p.api_plan() == account.plan)
}

/// Returns what to do once Google's shared login is another account than the linked one.
fn google_switched(account: &Account) -> String {
    format!(
        "Google switched accounts. Sign in to {} in Antigravity again, or remove this link and \
         add the new account.",
        name(account)
    )
}

/// Whether Python would take `value` as true.
fn truthy(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64() != Some(0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
    }
}

/// Returns `value`, or what the last check `last` read for `key` when `value` is empty.
fn or_last(value: &str, last: &Value, key: &str) -> Value {
    if value.is_empty() {
        last.get(key).cloned().unwrap_or(json!(""))
    } else {
        json!(value)
    }
}

/// One account as the page gets it. Its identity stays out.
fn row(account: &Account, last: &Value) -> Value {
    let field = |key: &str| last.get(key).cloned().unwrap_or(Value::Null);
    json!({
        "id": account.id,
        "email": or_last(&account.email, last, "email"),
        "plan": or_last(&account.plan, last, "plan"),
        "state": last.get("state").cloned().unwrap_or(json!(UNCHECKED)),
        "expires_at": field("expires_at"),
        "subscribed_at": field("subscribed_at"),
        "usage": field("usage"),
        "error": last.get("error").cloned().unwrap_or(json!("")),
        "checked_at": field("checked_at"),
    })
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::fs;
    use std::os::unix::fs::{MetadataExt, PermissionsExt};
    use std::path::PathBuf;
    use std::process;

    use super::*;
    use crate::accounts::cli::tests::{gone, until};
    use crate::machine::Refusal;

    /// A home with a fake `claude` on the PATH, and nothing else.
    struct Scratch {
        dir: PathBuf,
    }

    impl Scratch {
        fn new(name: &str, claude: &str) -> Self {
            let dir = env::temp_dir().join(format!("pullman-accounts-{name}-{}", process::id()));
            let _ = fs::remove_dir_all(&dir);
            for sub in ["bin", "home/.claude", "tmp"] {
                fs::create_dir_all(dir.join(sub)).unwrap();
            }
            let fake = dir.join("bin/claude");
            fs::write(&fake, format!("#!/bin/sh\n{claude}")).unwrap();
            fs::set_permissions(&fake, fs::Permissions::from_mode(0o755)).unwrap();
            Self { dir }
        }

        fn accounts(&self, timeout: Duration) -> Arc<Accounts> {
            let env = HashMap::from([
                (
                    "PATH".to_string(),
                    format!("{}:/bin:/usr/bin", self.dir.join("bin").display()),
                ),
                (
                    "HOME".to_string(),
                    self.dir.join("home").display().to_string(),
                ),
                (
                    "TMPDIR".to_string(),
                    self.dir.join("tmp").display().to_string(),
                ),
                ("CLAUDECODE".to_string(), "1".to_string()),
            ]);
            let timeouts = Timeouts {
                status: timeout,
                usage: timeout,
                codex: timeout,
            };
            Arc::new(Accounts::with(&self.dir.join("home"), env, timeouts))
        }

        /// Adds the Claude accounts `ids` to the list, oldest first. Returns the folder
        /// that holds theirs.
        fn add(&self, ids: &[&str]) -> PathBuf {
            let root = self.dir.join("home").join(ROOT);
            let folders = root.join("accounts/claude");
            let mut listed = Vec::new();
            for (added_at, id) in ids.iter().enumerate() {
                fs::create_dir_all(folders.join(id)).unwrap();
                listed.push(json!({"provider": "claude", "id": id, "added_at": added_at}));
            }
            fs::set_permissions(&root, fs::Permissions::from_mode(0o700)).unwrap();
            fs::write(
                root.join("accounts.json"),
                json!({ "accounts": listed }).to_string(),
            )
            .unwrap();
            folders
        }

        fn checks(&self) -> Value {
            let raw =
                fs::read_to_string(self.dir.join("home").join(ROOT).join("checks.json")).unwrap();
            serde_json::from_str(&raw).unwrap()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    const SIGNED_IN: &str = r#"
[ -n "$CLAUDECODE" ] && exit 9
if [ "$1 $2" = "auth status" ]; then
  echo '{"loggedIn": true, "authMethod": "claude.ai", "email": "own@x", "orgId": "o", "planTier": "max_5x", "loginExpiresAt": "2030-01-02T00:00:00Z"}'
  exit 0
fi
pwd > "$HOME/ran-in"
while read -r line; do
  case "$line" in *get_usage*)
    echo 'noise'
    echo '{"type": "control_response", "response": {"subtype": "success", "request_id": "pullman-usage", "response": {"rate_limits": {"seven_day": {"utilization": 13}}}}}';;
  esac
done
"#;

    #[test]
    fn google_links_the_current_login_without_signing_out_the_machine() {
        let scratch = Scratch::new("google", "exit 1");
        let agy = scratch.dir.join("bin/agy");
        fs::write(&agy, r#"#!/bin/sh
case "$*" in
"login --status") cat >/dev/null
  [ -f "$HOME/exit" ] && exit "$(cat "$HOME/exit")"
  echo "Signed in as $(cat "$HOME/email") (Google OAuth)." ;;
"usage --json") echo notice >&2; echo '{"status":"SUCCESS","command":{"data":{"groups":[{"buckets":[{"id":"gemini-weekly","remaining_fraction":0.7,"reset_time":"2026-12-20T00:00:00Z"},{"id":"3p-5h","remaining_fraction":0}]}]}}}' ;;
*) touch "$HOME/unexpected"; exit 1 ;;
esac
"#).unwrap();
        fs::set_permissions(&agy, fs::Permissions::from_mode(0o755)).unwrap();
        let email = scratch.dir.join("home/email");
        fs::write(&email, "demo@example.com").unwrap();
        let accounts = scratch.accounts(Duration::from_secs(5));
        let provider = "antigravity";
        assert!(accounts.act("add", provider, "", "", true).is_ok());
        assert!(until(|| accounts.sign_in_shown()["step"] == "failed"));
        assert_eq!(
            accounts.sign_in_shown()["error"],
            "Google Antigravity has no accounts that pay by API usage"
        );
        assert!(accounts.act("add", provider, "", "", false).is_ok());
        assert!(until(|| accounts.sign_in_shown()["step"] == "done"));
        let added = accounts.store.in_use(provider).unwrap().unwrap().account;
        assert_eq!(added.email, "demo@example.com");
        let usage = accounts.check(added.clone(), epoch(), true).usage.unwrap();
        assert_eq!(usage.limits.len(), 1);
        assert_eq!(usage.limits[0].used_percentage.round(), 30.0);
        assert!(usage.limits[0].resets_at.is_some());
        let exit = scratch.dir.join("home/exit");
        for (code, state, error) in [
            (
                "1",
                SIGNED_OUT,
                "Sign in again to the linked Google account in Settings, Accounts.",
            ),
            (
                "3",
                UNKNOWN,
                "agy login --status failed with exit status 3. Check your Antigravity CLI installation.",
            ),
        ] {
            fs::write(&exit, code).unwrap();
            let report = accounts.check(added.clone(), epoch(), false);
            assert_eq!((report.state, report.error.as_str()), (state, error));
        }
        fs::remove_file(&exit).unwrap();
        fs::write(&email, "other@example.com").unwrap();
        let switched = "Google switched accounts. Sign in to demo@example.com in Antigravity again, \
                        or remove this link and add the new account.";
        let report = accounts.check(added.clone(), epoch(), false);
        assert_eq!(
            (report.state, report.error.as_str()),
            (SIGNED_OUT, switched)
        );
        assert!(
            accounts
                .act("sign_in", provider, &added.id, "", false)
                .is_ok()
        );
        assert!(until(|| accounts.sign_in_shown()["step"] == "failed"));
        assert_eq!(accounts.sign_in_shown()["error"], switched);
        assert!(
            accounts
                .act("remove", provider, &added.id, "", false)
                .is_ok()
        );
        accounts.close();
        assert!(accounts.store.in_use(provider).unwrap().is_none());
        assert!(!scratch.dir.join("home/unexpected").exists());
        fs::remove_file(scratch.dir.join("bin/claude")).unwrap();
        assert_eq!(
            accounts.installed(),
            [Provider::Claude, Provider::Antigravity]
        );
    }

    /// Codex as it keeps an API key: it stores any it is given, and shows its two ends.
    const CODEX: &str = r#"#!/bin/sh
key="$CODEX_HOME/key"
case "$1 $2" in
"login status") echo "API key configured - $(cut -c1-8 "$key")***$(tail -c 5 "$key")" >&2; exit ;;
"logout ") rm -f "$key"; exit ;;
"app-server proxy") exit 1 ;;
esac
id=0
while read -r line; do
  case "$line" in *'"id"'*) id=$((id + 1)) ;; *) continue ;; esac
  result='{}'
  case "$line" in
  *'"apiKey":"'*) printf %s "$line" | sed 's/.*"apiKey":"//; s/".*//' | tr -d '\n' >"$key" ;;
  *account/read*) [ -f "$key" ] && result='{"account":{"type":"apiKey"}}' ;;
  *rateLimits*) touch "$HOME/asked-for-limits" ;;
  esac
  echo "{\"id\":$id,\"result\":$result}"
done
"#;

    #[test]
    fn codex_takes_an_api_key_for_an_account_without_limits() {
        let scratch = Scratch::new("key", "exit 1");
        let codex = scratch.dir.join("bin/codex");
        fs::write(&codex, CODEX).unwrap();
        fs::set_permissions(&codex, fs::Permissions::from_mode(0o755)).unwrap();
        let accounts = scratch.accounts(Duration::from_secs(30));
        let act = |op, id: &str, code, api| accounts.act(op, "codex", id, code, api);
        let asked_for = || until(|| accounts.sign_in_shown()["takes_key"] == json!(true));
        assert_eq!(
            act("add", "", "", true).ok().as_deref(),
            Some("paste an API key to sign in to Codex")
        );
        assert!(asked_for(), "no key was asked for");
        let shown = accounts.sign_in_shown();
        assert_eq!(
            (&shown["api"], &shown["url"]),
            (&json!(true), &json!("https://platform.openai.com/api-keys"))
        );
        assert!(matches!(
            act("code", "", "sk-proj-***wxyz1", false),
            Err(Refusal::Invalid(why)) if why.starts_with("that key is shortened")
        ));
        let key = "sk-proj-fake000000000wxyz1";
        assert!(act("code", "", key, false).is_ok());
        assert!(until(|| accounts.sign_in_shown()["step"] == "done"));
        let shown = accounts.sign_in_shown();
        assert_eq!(shown["email"], "sk-proj-***wxyz1");
        assert!(!shown.to_string().contains(key), "the page got the key");

        let added = accounts.store.in_use("codex").unwrap().unwrap().account;
        assert_eq!(added.plan, "API key");
        let kept = accounts.store.home(&added).join("key");
        assert_eq!(fs::read_to_string(&kept).unwrap(), key);
        let report = accounts.check(added.clone(), epoch(), true);
        assert_eq!((report.state, report.error.as_str()), (OK, ""));
        assert!(report.usage.unwrap().limits.is_empty());
        assert!(!scratch.dir.join("home/asked-for-limits").exists());

        // The same key again is no second account.
        assert!(act("add", "", "", true).is_ok());
        assert!(asked_for(), "no key was asked for");
        assert!(act("code", "", key, false).is_ok());
        assert!(until(|| accounts.sign_in_shown()["step"] == "already_added"));
        // Signing in to the account again asks for a key, and a new one takes the old one's place.
        assert!(act("sign_in", &added.id, "", false).is_ok());
        assert!(asked_for(), "no new key was asked for");
        assert!(act("code", "", "sk-proj-fake0000000000new2", false).is_ok());
        assert!(until(|| accounts.sign_in_shown()["step"] == "done"));
        assert_eq!(accounts.sign_in_shown()["email"], "sk-proj-***0new2");
        assert_eq!(accounts.listed().unwrap().len(), 1);

        // A key another account has is refused before it takes the place of the one held.
        assert!(act("add", "", "", true).is_ok());
        assert!(asked_for(), "no key was asked for");
        assert!(act("code", "", key, false).is_ok());
        assert!(until(|| accounts.sign_in_shown()["step"] == "done"));
        let second = accounts.listed().unwrap().pop().unwrap();
        assert!(act("sign_in", &second.id, "", false).is_ok());
        assert!(asked_for(), "no new key was asked for");
        assert!(act("code", "", "sk-proj-fake0000000000new2", false).is_ok());
        assert!(until(|| accounts.sign_in_shown()["step"] == "already_added"));
        let kept = accounts.store.home(&second).join("key");
        assert_eq!(fs::read_to_string(kept).unwrap(), key);
        accounts.close();
    }

    #[test]
    fn account_check_times_survive_a_json_round_trip() {
        let scratch = Scratch::new("check-time", "exit 1");
        scratch.add(&["claude-a"]);
        let accounts = scratch.accounts(Duration::from_secs(1));
        // A fractional epoch that can round to the adjacent float on a second read.
        let checked_at = 1_797_663_500.000_002_1_f64;
        let path = scratch.dir.join("home").join(ROOT).join("checks.json");
        let entry = json!({"claude-a": {"checked_at": checked_at}});
        fs::write(path, entry.to_string()).unwrap();
        assert_eq!(accounts.checks.read()["claude-a"]["checked_at"], checked_at);
    }

    #[test]
    fn a_page_read_checks_what_is_due_and_writes_it_down_for_every_board() {
        let scratch = Scratch::new("round", SIGNED_IN);
        let accounts = scratch.accounts(Duration::from_secs(10));
        // The terminal's own Claude login is no account, so with none added nothing is checked.
        assert_eq!(
            accounts.read()["accounts"]["data"],
            json!({
                "providers": [{"id": "claude", "label": "Claude", "api_plan": "API billing",
                    "in_use": null, "switched_at": null, "accounts": []}],
                "checking": false})
        );
        fs::write(
            scratch.add(&["claude-a"]).join("claude-a/.claude.json"),
            r#"{"oauthAccount": {"subscriptionCreatedAt": "2026-01-01T00:00:00Z"}}"#,
        )
        .unwrap();
        let first = accounts.read();
        let panel = &first["accounts"];
        assert_eq!(
            (panel["ok"].clone(), panel["data"]["checking"].clone()),
            (json!(true), json!(true))
        );
        let row = &panel["data"]["providers"][0];
        assert_eq!(
            (
                row["id"].clone(),
                row["label"].clone(),
                row["in_use"].clone()
            ),
            (json!("claude"), json!("Claude"), json!("claude-a"))
        );
        assert_eq!(row["accounts"][0]["state"], json!(UNCHECKED));
        assert!(
            !accounts.refresh(),
            "a second round started beside the first"
        );
        assert!(until(|| !accounts.checking()));

        let kept = &scratch.checks()["claude-a"];
        assert_eq!(
            (
                kept["state"].clone(),
                kept["email"].clone(),
                kept["plan"].clone()
            ),
            (json!(OK), json!("own@x"), json!("Max 5x"))
        );
        assert_eq!(kept["usage"]["limits"][0]["id"], json!("seven_day"));
        assert_eq!(kept["subscribed_at"], json!(1_767_225_600.0));
        let file = scratch.dir.join("home").join(ROOT).join("checks.json");
        assert_eq!(fs::metadata(&file).unwrap().mode() & 0o777, 0o600);
        assert_eq!(
            fs::metadata(file.parent().unwrap()).unwrap().mode() & 0o777,
            0o700
        );
        let ran_in = fs::read_to_string(scratch.dir.join("home/ran-in")).unwrap();
        assert!(ran_in.trim().ends_with("/neutral"), "ran in {ran_in}");

        // Fresh now, so the next read starts nothing.
        let row = accounts.read()["accounts"]["data"]["providers"][0]["accounts"][0].clone();
        assert!(!accounts.checking());
        assert_eq!(
            (
                row["state"].clone(),
                row["email"].clone(),
                row.get("identity")
            ),
            (json!(OK), json!("own@x"), None)
        );

        // While a board holds the round's lock, the host leaves the round to it.
        let held = accounts.checks.lock(false).unwrap();
        assert!(accounts.refresh());
        assert!(until(|| !accounts.checking()));
        drop(held);
    }

    /// Says who is signed in from the status an added account's folder holds, and writes
    /// down any other question, which a switch must not ask.
    const BY_FOLDER: &str = r#"
if [ "$1 $2" = "auth status" ]; then
  if [ -n "$CLAUDE_CONFIG_DIR" ]; then cat "$CLAUDE_CONFIG_DIR/status.json"; exit 0; fi
  echo '{"loggedIn": true, "authMethod": "claude.ai", "email": "own@x", "orgId": "o", "planTier": "max_5x"}'
  exit 0
fi
echo "$@" >> "$HOME/asked"
"#;

    #[test]
    fn a_switch_prepares_the_account_and_stores_the_pick_unless_no_session_could_run() {
        let scratch = Scratch::new("switch", BY_FOLDER);
        let accounts = scratch.accounts(Duration::from_secs(30));
        let home = scratch.dir.join("home");
        let root = home.join(ROOT);
        let statuses = [
            (
                "claude-first",
                r#"{"loggedIn": true, "authMethod": "claude.ai", "email": "first@x", "orgId": "o", "planTier": "pro"}"#,
            ),
            (
                "claude-a",
                r#"{"loggedIn": true, "authMethod": "claude.ai", "email": "a@x", "orgId": "o", "planTier": "pro"}"#,
            ),
            ("claude-b", r#"{"loggedIn": false}"#),
            (
                "claude-c",
                r#"{"loggedIn": true, "authMethod": "claude.ai", "email": "c@x", "orgId": "o"}"#,
            ),
        ];
        let folders = scratch.add(&statuses.map(|(id, _)| id));
        for (id, status) in statuses {
            fs::write(folders.join(id).join("status.json"), status).unwrap();
        }

        // The first account added is in use until another is picked.
        let Switch::Kept(said) = accounts.switch("claude", "claude-first").unwrap() else {
            panic!("the first account added was switched to");
        };
        assert_eq!(said, "claude-first is already in use");
        let made = accounts.switch("claude", "claude-a").unwrap();
        let Switch::Made { name, previous } = made else {
            panic!("the switch was not made");
        };
        assert_eq!(
            (name.as_str(), previous.as_deref()),
            ("a@x", Some("claude-first"))
        );
        let in_use = accounts.store.in_use("claude").unwrap().unwrap();
        assert_eq!(in_use.account.id, "claude-a");
        assert!(in_use.switched_at.as_f64().is_some());
        let projects = root.join("accounts/claude/claude-a/projects");
        assert_eq!(
            fs::read_link(&projects).unwrap(),
            home.join(".claude/projects")
        );
        assert!(
            !home.join("asked").exists(),
            "a switch asked for the limits"
        );

        let Switch::Kept(said) = accounts.switch("claude", "claude-a").unwrap() else {
            panic!("the account in use was switched to again");
        };
        assert_eq!(said, "a@x is already in use");
        let refusals = [
            (
                "claude-b",
                "claude-b is signed out. Run `pullman accounts login claude-b` first",
            ),
            (
                "claude-c",
                "c@x has no paid plan, so no session could run on it",
            ),
            ("claude-z", "that account is not in the list any more"),
            ("codex", "that account is not in the list any more"),
            // The terminal's own Claude login is no account.
            ("claude", "that account is not in the list any more"),
        ];
        for (id, why) in refusals {
            assert_eq!(accounts.switch("claude", id).err().as_deref(), Some(why));
        }
        assert_eq!(
            accounts.store.in_use("claude").unwrap().unwrap().account.id,
            "claude-a"
        );

        let Switch::Made { name, previous } = accounts.switch("claude", "claude-first").unwrap()
        else {
            panic!("the switch back was not made");
        };
        assert_eq!(
            (name.as_str(), previous.as_deref()),
            ("first@x", Some("a@x"))
        );
    }

    #[test]
    fn a_hung_cli_does_not_wedge_the_checker() {
        let scratch = Scratch::new("hung", "echo $$ > \"$HOME/pid-$$\"\nexec sleep 300\n");
        let accounts = scratch.accounts(Duration::from_millis(300));
        scratch.add(&["claude-a"]);
        let started = Instant::now();
        assert!(accounts.refresh());
        assert!(until(|| !accounts.checking()), "the round never ended");
        // Far below the hung CLI's 300 s, with room for a heavily loaded machine.
        assert!(started.elapsed() < Duration::from_secs(20));
        let kept = &scratch.checks()["claude-a"];
        assert_eq!(
            (kept["state"].clone(), kept["error"].clone()),
            (json!(UNKNOWN), json!("Claude did not say who is signed in"))
        );
        for pid in fs::read_dir(scratch.dir.join("home")).unwrap().flatten() {
            let name = pid.file_name().to_string_lossy().into_owned();
            if let Some(pid) = name.strip_prefix("pid-") {
                assert!(
                    until(|| gone(pid.parse().unwrap())),
                    "the hung claude {pid} still runs"
                );
            }
        }
        assert!(accounts.refresh(), "the checker would not start again");
        assert!(until(|| !accounts.checking()));
    }

    #[test]
    fn closing_ends_a_repeated_sign_in_without_checking_its_account() {
        let scratch = Scratch::new(
            "closing",
            "echo https://claude.example/code\nread -r code\n",
        );
        // Short, so a check would be written down within the time a close waits.
        let accounts = scratch.accounts(Duration::from_millis(300));
        scratch.add(&["claude-a"]);
        assert!(
            accounts
                .act("sign_in", "claude", "claude-a", "", false)
                .is_ok()
        );
        assert!(until(
            || accounts.sign_in_shown()["takes_code"] == json!(true)
        ));
        accounts.close();
        let checks = scratch.dir.join("home").join(ROOT).join("checks.json");
        assert!(!checks.exists(), "the account was checked");
    }

    #[test]
    fn an_unreadable_list_fails_the_panel_and_is_never_written_over() {
        let scratch = Scratch::new("broken", SIGNED_IN);
        let root = scratch.dir.join("home").join(ROOT);
        fs::create_dir_all(&root).unwrap();
        fs::write(root.join("accounts.json"), "{").unwrap();
        let accounts = scratch.accounts(Duration::from_secs(10));
        let panel = &accounts.read()["accounts"];
        assert_eq!(panel["ok"], json!(false));
        assert!(
            panel["error"]
                .as_str()
                .unwrap()
                .contains("is not valid JSON")
        );
        assert!(!accounts.checking());
        assert_eq!(fs::read_to_string(root.join("accounts.json")).unwrap(), "{");
    }
}
