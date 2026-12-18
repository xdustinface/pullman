//! The accounts the operator added, in `accounts.json`, which every board on the machine shares
//! and changes under `accounts.lock`, as `accounts/store.py` does.
//!
//! For a provider with `Provider::own_login`, the CLI's own folder is an account too, called
//! after its provider. It is never stored.

use std::fs::File;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Map, Value, json};

use crate::accounts::files;

const LIST_FILE: &str = "accounts.json";
const LOCK_FILE: &str = "accounts.lock";
const HOMES_SUBDIR: &str = "accounts";

/// One account. `email`, `identity` and `plan` are what it was last signed in as.
/// Unknown keys are refused, as the boards refuse them, so an entry is never written back short.
#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Account {
    pub(super) provider: String,
    pub(super) id: String,
    #[serde(default)]
    pub(super) email: String,
    #[serde(default)]
    pub(super) identity: String,
    #[serde(default)]
    pub(super) plan: String,
    #[serde(default)]
    pub(super) added_at: f64,
}

impl Account {
    /// The account in the CLI's own folder.
    pub(super) fn default(provider: &str) -> Self {
        Self {
            provider: provider.to_string(),
            id: provider.to_string(),
            email: String::new(),
            identity: String::new(),
            plan: String::new(),
            added_at: 0.0,
        }
    }

    pub(super) fn is_default(&self) -> bool {
        self.id == self.provider
    }
}

/// The account a provider's sessions start on, and when it was switched to, as stored.
pub(super) struct InUse {
    pub(super) account: Account,
    pub(super) switched_at: Value,
}

/// The list in the folder every board keeps it in.
pub(super) struct Store {
    pub(super) root: PathBuf,
}

impl Store {
    /// Returns an added account's folder, or None for the CLI's own.
    pub(super) fn home(&self, account: &Account) -> Option<PathBuf> {
        (!account.is_default()).then(|| {
            self.root
                .join(HOMES_SUBDIR)
                .join(&account.provider)
                .join(&account.id)
        })
    }

    /// Whether `value` names the folder of an added account, or something in it.
    pub(super) fn is_account_home(&self, value: &Path) -> bool {
        value.starts_with(self.root.join(HOMES_SUBDIR))
    }

    fn read(&self) -> Result<Map<String, Value>, String> {
        files::read_object(&self.root.join(LIST_FILE))
    }

    /// Returns the added accounts, oldest first.
    pub(super) fn added(&self) -> Result<Vec<Account>, String> {
        let entries = self.read()?.remove("accounts").unwrap_or(json!([]));
        serde_json::from_value(entries).map_err(|_| {
            format!(
                "{} does not hold a list of accounts",
                self.root.join(LIST_FILE).display()
            )
        })
    }

    /// Returns the account in use, or None when the provider has none.
    ///
    /// That is the one picked. Until one is, it is the CLI's own login when `own_login`, else
    /// the first one added.
    pub(super) fn in_use(&self, provider: &str, own_login: bool) -> Result<Option<InUse>, String> {
        let held = self.read()?;
        let picked = held
            .get("in_use")
            .and_then(|picks| picks.get(provider))
            .cloned()
            .unwrap_or(Value::Null);
        let id = picked.get("id").and_then(Value::as_str);
        let switched_at = picked.get("at").cloned().unwrap_or(Value::Null);
        let mut mine = self.added()?;
        mine.retain(|a| a.provider == provider);
        let known = mine.iter().find(|a| Some(a.id.as_str()) == id).cloned();
        Ok(match known {
            Some(account) => Some(InUse {
                account,
                switched_at,
            }),
            None if own_login => Some(InUse {
                account: Account::default(provider),
                switched_at,
            }),
            None => mine.into_iter().next().map(|account| InUse {
                account,
                switched_at: Value::Null,
            }),
        })
    }

    /// Returns `account` as just signed in, and updates its entry in the list when that
    /// changed. An account removed in the meantime stays removed.
    pub(super) fn note(
        &self,
        account: &Account,
        email: &str,
        identity: &str,
        plan: &str,
    ) -> Result<Account, String> {
        let seen = Account {
            email: email.to_string(),
            identity: identity.to_string(),
            plan: plan.to_string(),
            ..account.clone()
        };
        if seen != *account && !account.is_default() {
            let _held = self.lock()?;
            let list = self
                .added()?
                .into_iter()
                .map(|a| if a.id == seen.id { seen.clone() } else { a })
                .collect();
            self.write(list, None)?;
        }
        Ok(seen)
    }

    /// Starts every later session of the account's provider on `account`, on every board.
    /// Picking the one in use again changes nothing, or boards would restart every session.
    pub(super) fn use_account(
        &self,
        account: &Account,
        own_login: bool,
        now: f64,
    ) -> Result<(), String> {
        let _held = self.lock()?;
        let current = self.in_use(&account.provider, own_login)?;
        if current.is_some_and(|c| c.account.id == account.id) {
            return Ok(());
        }
        let mut picks = match self.read()?.remove("in_use") {
            Some(Value::Object(picks)) => picks,
            _ => Map::new(),
        };
        picks.insert(
            account.provider.clone(),
            json!({ "id": account.id, "at": now }),
        );
        self.write(self.added()?, Some(Value::Object(picks)))
    }

    /// Holds the list, so the host and the boards never write over each other's change.
    fn lock(&self) -> Result<File, String> {
        let path = self.root.join(LOCK_FILE);
        files::lock(&path, true)
            .map_err(|e| format!("{}: {e}", path.display()))?
            .ok_or_else(|| format!("{} could not be locked", path.display()))
    }

    /// Writes the list, oldest first, keeping what is in use unless `picks` says otherwise.
    fn write(&self, mut accounts: Vec<Account>, picks: Option<Value>) -> Result<(), String> {
        accounts.sort_by(|a, b| {
            a.added_at
                .total_cmp(&b.added_at)
                .then_with(|| a.id.cmp(&b.id))
        });
        let picks = match picks {
            Some(picks) => picks,
            None => self.read()?.remove("in_use").unwrap_or(json!({})),
        };
        let path = self.root.join(LIST_FILE);
        files::write_json(
            &path,
            &json!({ "accounts": accounts, "in_use": picks }),
            true,
        )
        .map_err(|e| format!("{}: {e}", path.display()))
    }
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::fs;
    use std::process;

    use super::*;

    fn store(name: &str) -> Store {
        let root = env::temp_dir().join(format!("pullman-store-{name}-{}", process::id()));
        let _ = fs::remove_dir_all(&root);
        fs::create_dir_all(&root).unwrap();
        Store { root }
    }

    #[test]
    fn the_account_in_use_is_read_and_a_new_sign_in_is_noted() {
        let s = store("note");
        // With nothing added, only a provider with a login of its own has an account in use.
        assert_eq!(
            s.in_use("codex", true).unwrap().unwrap().account,
            Account::default("codex")
        );
        assert!(s.in_use("claude", false).unwrap().is_none());
        let list = json!({
            "accounts": [
                {"provider": "claude", "id": "claude-b", "email": "b@x", "identity": "o:b@x", "plan": "Pro", "added_at": 2},
                {"provider": "claude", "id": "claude-a", "added_at": 1}],
            "in_use": {"claude": {"id": "claude-b", "at": 5}, "codex": {"id": "gone"}}});
        fs::write(s.root.join(LIST_FILE), list.to_string()).unwrap();
        let in_use = s.in_use("claude", false).unwrap().unwrap();
        assert_eq!(
            (in_use.account.id.as_str(), in_use.switched_at),
            ("claude-b", json!(5))
        );
        // A pick that is gone falls back to the own login, or to nothing without one.
        assert_eq!(
            s.in_use("codex", true).unwrap().unwrap().account,
            Account::default("codex")
        );
        assert!(s.in_use("codex", false).unwrap().is_none());
        let a = s.added().unwrap().pop().unwrap();
        assert_eq!(s.home(&a), Some(s.root.join("accounts/claude/claude-a")));
        assert_eq!(s.home(&Account::default("claude")), None);
        assert!(s.is_account_home(&s.root.join("accounts/claude/claude-a/x")));

        let seen = s.note(&a, "a@x", "o:a@x", "Max").unwrap();
        let written: Value =
            serde_json::from_str(&fs::read_to_string(s.root.join(LIST_FILE)).unwrap()).unwrap();
        assert_eq!(written["accounts"][0]["email"], "a@x");
        assert_eq!(written["accounts"][0]["identity"], "o:a@x");
        assert_eq!(written["accounts"][1]["id"], "claude-b");
        assert_eq!(written["in_use"]["claude"]["id"], "claude-b");
        // An account removed meanwhile is not written back.
        s.write(vec![], None).unwrap();
        s.note(&a, "z@x", "", "").unwrap();
        assert_eq!(seen.email, "a@x");
        assert!(s.added().unwrap().is_empty());
        fs::remove_dir_all(&s.root).unwrap();
    }

    #[test]
    fn a_pick_is_stored_for_its_provider_and_picking_it_again_changes_nothing() {
        let s = store("use");
        let list = json!({
            "accounts": [
                {"provider": "claude", "id": "claude-a", "added_at": 1},
                {"provider": "codex", "id": "codex-x", "added_at": 2},
                {"provider": "claude", "id": "claude-b", "added_at": 3}],
            "in_use": {"codex": {"id": "codex-x", "at": 2}}});
        fs::write(s.root.join(LIST_FILE), list.to_string()).unwrap();
        // Without a login of its own, the first account added is in use until one is picked.
        let first = s.in_use("claude", false).unwrap().unwrap();
        assert_eq!(
            (first.account.id.as_str(), first.switched_at),
            ("claude-a", Value::Null)
        );
        s.use_account(&first.account, false, 6.0).unwrap();
        let unpicked: Value =
            serde_json::from_str(&fs::read_to_string(s.root.join(LIST_FILE)).unwrap()).unwrap();
        assert_eq!(unpicked["in_use"].get("claude"), None);
        let b = s.added().unwrap().pop().unwrap();
        s.use_account(&b, false, 7.0).unwrap();
        let in_use = s.in_use("claude", false).unwrap().unwrap();
        assert_eq!(
            (in_use.account.id.as_str(), in_use.switched_at),
            ("claude-b", json!(7.0))
        );
        let written: Value =
            serde_json::from_str(&fs::read_to_string(s.root.join(LIST_FILE)).unwrap()).unwrap();
        assert_eq!(
            written["in_use"]["codex"],
            json!({"id": "codex-x", "at": 2})
        );
        s.use_account(&b, false, 9.0).unwrap();
        assert_eq!(
            s.in_use("claude", false).unwrap().unwrap().switched_at,
            json!(7.0)
        );
        s.use_account(&Account::default("codex"), true, 10.0)
            .unwrap();
        assert_eq!(
            s.in_use("codex", true).unwrap().unwrap().account,
            Account::default("codex")
        );
        fs::remove_dir_all(&s.root).unwrap();
    }

    #[test]
    fn a_list_the_boards_would_refuse_is_refused() {
        let s = store("broken");
        fs::write(
            s.root.join(LIST_FILE),
            r#"{"accounts": [{"provider": "claude", "id": "c", "extra": 1}]}"#,
        )
        .unwrap();
        assert!(
            s.added()
                .unwrap_err()
                .contains("does not hold a list of accounts")
        );
        fs::write(s.root.join(LIST_FILE), "[]").unwrap();
        assert!(s.in_use("claude", false).is_err());
        fs::remove_dir_all(&s.root).unwrap();
    }
}
