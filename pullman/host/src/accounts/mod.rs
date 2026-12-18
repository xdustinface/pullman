//! The agent accounts of this machine, read once for every repo and served at
//! `/host/api/accounts` in the shape of a board's `accounts` panel.
//!
//! The host shares the boards' files: the list in `accounts.json` under `accounts.lock`, and
//! the checks in `checks.json` under `checks.lock`. Whoever takes `checks.lock` first runs a
//! round, so the host and a board never check at once. A board leaves the rounds to a running
//! host. Like a board, the host starts a round only when a page reads the accounts and a check
//! is due, so nothing is checked while no page is open.

mod checks;
mod claude;
mod cli;
mod codex;
mod files;
mod provider;
mod store;

use std::collections::{HashMap, HashSet};
use std::iter;
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::accounts::checks::{Checks, IN_USE_SECONDS, OTHERS_SECONDS};
use crate::accounts::cli::Call;
use crate::accounts::provider::{Login, Machine, PROVIDERS, Provider, Usage};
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

pub(crate) struct Accounts {
    store: Store,
    checks: Checks,
    machine: Machine,
    timeouts: Timeouts,
    /// The round running now, or the last one.
    round: Mutex<Option<JoinHandle<()>>>,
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
        }
    }

    /// Returns `{"accounts": <panel>}`, and starts the checks that are due.
    /// Reads files and may start a round, so it runs off the async workers.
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
        json!({ "accounts": panel })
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
        let Some(_held) = self.checks.try_lock() else {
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
                .map(|account| scope.spawn(move || self.check(account, epoch())))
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
            let current = self.store.in_use(&account.provider)?.account.id == account.id;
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

    /// Returns the agents whose CLI is on the PATH. Claude when neither is found, because a
    /// host started outside a login shell can miss both.
    fn installed(&self) -> Vec<Provider> {
        let found: Vec<Provider> = PROVIDERS
            .into_iter()
            .filter(|p| cli::on_path(p.id(), &self.machine.env))
            .collect();
        if found.is_empty() {
            vec![Provider::Claude]
        } else {
            found
        }
    }

    /// Returns every account of the installed providers, each provider's own login first.
    fn listed(&self) -> Result<Vec<Account>, String> {
        let added = self.store.added()?;
        Ok(self
            .installed()
            .into_iter()
            .flat_map(|p| {
                let own = Account::default(p.id());
                let others = added.iter().filter(move |a| a.provider == p.id()).cloned();
                iter::once(own).chain(others)
            })
            .collect())
    }

    /// Every provider with its accounts and their last checks, as a board's panel holds them.
    fn providers(&self) -> Result<Value, String> {
        let last = self.checks.read();
        let mut found: Vec<Value> = Vec::new();
        for account in self.listed()? {
            if found
                .last()
                .is_none_or(|p| p["id"] != json!(account.provider))
            {
                let in_use = self.store.in_use(&account.provider)?;
                let label = Provider::of(&account.provider).map_or("", Provider::label);
                found.push(json!({
                    "id": account.provider,
                    "label": label,
                    "in_use": in_use.account.id,
                    "switched_at": in_use.switched_at,
                    "accounts": [],
                }));
            }
            let row = row(&account, last.get(&account.id).unwrap_or(&Value::Null));
            if let Some(rows) = found.last_mut().and_then(|p| p["accounts"].as_array_mut()) {
                rows.push(row);
            }
        }
        Ok(json!({ "providers": found, "checking": self.checking() }))
    }

    /// Asks the provider's CLI who `account` is signed in as, and for its limits.
    fn check(&self, account: Account, now: f64) -> Report {
        let Some(provider) = Provider::of(&account.provider) else {
            return Report::plain(account, UNKNOWN, None, "no such provider".to_string());
        };
        let login = match self.login(provider, &account) {
            Ok(login) => login,
            Err(why) => return Report::plain(account, UNKNOWN, None, why),
        };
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
        let usage = match self.usage(provider, &account) {
            Ok(usage) => Some(usage),
            Err(why) => {
                error = why;
                None
            }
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
                let folder = self
                    .store
                    .home(account)
                    .unwrap_or_else(|| self.machine.home.clone());
                claude::login(&call, &folder, Instant::now() + self.timeouts.status)
            }
            Provider::Codex => codex::login(&call, self.timeouts.codex),
        }
    }

    fn usage(&self, provider: Provider, account: &Account) -> Result<Usage, String> {
        let call = self.call(provider, account)?;
        match provider {
            Provider::Claude => claude::usage(&call, Instant::now() + self.timeouts.usage, epoch()),
            Provider::Codex => codex::usage(&call, self.timeouts.codex, epoch()),
        }
    }

    /// How to run `provider`'s CLI on `account`: the plain command, as `pullman accounts` runs
    /// it, in an empty folder so no project's settings apply.
    fn call(&self, provider: Provider, account: &Account) -> Result<Call, String> {
        let home = self.store.home(account);
        Ok(Call {
            argv: vec![provider.id().to_string()],
            env: self
                .machine
                .env(provider, home.as_deref(), |p| self.store.is_account_home(p)),
            cwd: self.machine.neutral_dir()?,
        })
    }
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
        "is_default": account.is_default(),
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
    fn a_page_read_checks_what_is_due_and_writes_it_down_for_every_board() {
        let scratch = Scratch::new("round", SIGNED_IN);
        fs::write(
            scratch.dir.join("home/.claude.json"),
            r#"{"oauthAccount": {"subscriptionCreatedAt": "2026-01-01T00:00:00Z"}}"#,
        )
        .unwrap();
        let accounts = scratch.accounts(Duration::from_secs(10));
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
            (json!("claude"), json!("Claude"), json!("claude"))
        );
        assert_eq!(row["accounts"][0]["state"], json!(UNCHECKED));
        assert!(
            !accounts.refresh(),
            "a second round started beside the first"
        );
        assert!(until(|| !accounts.checking()));

        let kept = &scratch.checks()["claude"];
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
        let held = accounts.checks.try_lock().unwrap();
        assert!(accounts.refresh());
        assert!(until(|| !accounts.checking()));
        drop(held);
    }

    #[test]
    fn a_hung_cli_does_not_wedge_the_checker() {
        let scratch = Scratch::new("hung", "echo $$ > \"$HOME/pid-$$\"\nexec sleep 300\n");
        let accounts = scratch.accounts(Duration::from_millis(300));
        let started = Instant::now();
        assert!(accounts.refresh());
        assert!(until(|| !accounts.checking()), "the round never ended");
        // Far below the hung CLI's 300 s, with room for a heavily loaded machine.
        assert!(started.elapsed() < Duration::from_secs(20));
        let kept = &scratch.checks()["claude"];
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
