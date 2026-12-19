//! The accounts the operator added, in `accounts.json`, which every board on the machine shares
//! and changes under `accounts.lock`, as `accounts/store.py` does.
//!
//! Each added account has a folder under the store's root. The host never uses the login a CLI
//! keeps in its own folder, which belongs to the terminal.

use std::fs::{self, File};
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
    /// Returns the account's folder.
    pub(super) fn home(&self, account: &Account) -> PathBuf {
        self.root
            .join(HOMES_SUBDIR)
            .join(&account.provider)
            .join(&account.id)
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
    /// That is the one picked, or the first one added until one is.
    pub(super) fn in_use(&self, provider: &str) -> Result<Option<InUse>, String> {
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
        if seen != *account {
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
    pub(super) fn use_account(&self, account: &Account, now: f64) -> Result<(), String> {
        let _held = self.lock()?;
        let current = self.in_use(&account.provider)?;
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

    /// Creates an empty private folder to sign in to, as `store.new_home` does. `save` lists
    /// it and `delete_home` takes it back. Refuses while the list could not take it later.
    pub(super) fn new_home(&self, provider: &str, now: f64) -> Result<Account, String> {
        self.added()?;
        let mut bytes = [0u8; 3];
        getrandom::fill(&mut bytes).map_err(|e| format!("no randomness for a new account: {e}"))?;
        let hex: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
        let account = Account {
            provider: provider.to_string(),
            id: format!("{provider}-{hex}"),
            email: String::new(),
            identity: String::new(),
            plan: String::new(),
            added_at: now,
        };
        let folder = self.home(&account);
        for dir in [&self.root, &folder] {
            files::private_dir(dir).map_err(|e| format!("{}: {e}", dir.display()))?;
        }
        Ok(account)
    }

    /// Adds `account` to the list, or replaces the entry of the same id.
    pub(super) fn save(&self, account: &Account) -> Result<(), String> {
        let _held = self.lock()?;
        let mut kept: Vec<Account> = self
            .added()?
            .into_iter()
            .filter(|a| a.id != account.id)
            .collect();
        if account.provider == "antigravity" && kept.iter().any(|a| a.provider == account.provider)
        {
            return Err("This machine already has a linked Google account".to_string());
        }
        kept.push(account.clone());
        self.write(kept, None)
    }

    /// Takes `account` off the list and deletes its folder, and drops it as the one picked.
    pub(super) fn drop_account(&self, account: &Account) -> Result<(), String> {
        {
            let _held = self.lock()?;
            let mut picks = match self.read()?.remove("in_use") {
                Some(Value::Object(picks)) => picks,
                _ => Map::new(),
            };
            picks.retain(|_, pick| pick["id"] != json!(account.id));
            let mut kept = self.added()?;
            kept.retain(|a| a.id != account.id);
            self.write(kept, Some(Value::Object(picks)))?;
        }
        self.delete_home(account);
        Ok(())
    }

    /// Deletes the account's folder. What its links point to stays, since removing a folder
    /// never follows the links in it.
    pub(super) fn delete_home(&self, account: &Account) {
        let _ = fs::remove_dir_all(self.home(account));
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
    use std::os::unix::fs::PermissionsExt;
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
        // With nothing added, no account is in use.
        assert!(s.in_use("claude").unwrap().is_none());
        let list = json!({
            "accounts": [
                {"provider": "claude", "id": "claude-b", "email": "b@x", "identity": "o:b@x", "plan": "Pro", "added_at": 2},
                {"provider": "claude", "id": "claude-a", "added_at": 1}],
            "in_use": {"claude": {"id": "claude-b", "at": 5}, "codex": {"id": "gone"}}});
        fs::write(s.root.join(LIST_FILE), list.to_string()).unwrap();
        let in_use = s.in_use("claude").unwrap().unwrap();
        assert_eq!(
            (in_use.account.id.as_str(), in_use.switched_at),
            ("claude-b", json!(5))
        );
        // A pick that is gone leaves no account in use while none is added.
        assert!(s.in_use("codex").unwrap().is_none());
        let a = s.added().unwrap().pop().unwrap();
        assert_eq!(s.home(&a), s.root.join("accounts/claude/claude-a"));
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
        // The first account added is in use until one is picked.
        let first = s.in_use("claude").unwrap().unwrap();
        assert_eq!(
            (first.account.id.as_str(), first.switched_at),
            ("claude-a", Value::Null)
        );
        s.use_account(&first.account, 6.0).unwrap();
        let unpicked: Value =
            serde_json::from_str(&fs::read_to_string(s.root.join(LIST_FILE)).unwrap()).unwrap();
        assert_eq!(unpicked["in_use"].get("claude"), None);
        let b = s.added().unwrap().pop().unwrap();
        s.use_account(&b, 7.0).unwrap();
        let in_use = s.in_use("claude").unwrap().unwrap();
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
        s.use_account(&b, 9.0).unwrap();
        assert_eq!(s.in_use("claude").unwrap().unwrap().switched_at, json!(7.0));
        fs::remove_dir_all(&s.root).unwrap();
    }

    #[test]
    fn a_new_account_is_private_and_dropping_one_clears_only_its_pick() {
        let s = store("drop");
        let used = |provider: &str| {
            s.in_use(provider)
                .unwrap()
                .map(|i| (i.account.id, i.switched_at))
        };
        let first = s.new_home("claude", 1.0).unwrap();
        let second = s.new_home("claude", 2.0).unwrap();
        let folder = s.home(&second);
        assert_eq!(
            fs::metadata(&folder).unwrap().permissions().mode() & 0o777,
            0o700
        );
        assert_eq!(used("claude"), None);
        s.save(&second).unwrap();
        s.save(&first).unwrap();
        // The first one added is in use until another is picked.
        assert_eq!(used("claude"), Some((first.id.clone(), Value::Null)));
        s.save(&s.new_home("codex", 3.0).unwrap()).unwrap();
        let codex = s.new_home("codex", 4.0).unwrap();
        s.save(&codex).unwrap();
        s.use_account(&codex, 4.0).unwrap();
        s.use_account(&second, 5.0).unwrap();

        s.drop_account(&second).unwrap();
        assert!(!folder.exists());
        assert!(s.home(&first).exists());
        assert_eq!(s.read().unwrap()["in_use"].get("claude"), None);
        assert_eq!(used("claude"), Some((first.id.clone(), Value::Null)));
        assert_eq!(used("codex"), Some((codex.id, json!(4.0))));
        s.drop_account(&first).unwrap();
        assert_eq!(used("claude"), None);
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
        assert!(s.in_use("claude").is_err());
        fs::remove_dir_all(&s.root).unwrap();
    }
}
