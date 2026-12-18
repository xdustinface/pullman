//! What is known about every account, in `checks.json`, which every board on the machine shares
//! and fills one round at a time under `checks.lock`, as `accounts/checks.py` does.

use std::collections::HashSet;
use std::fs::File;
use std::path::PathBuf;

use serde_json::{Map, Value, json};

use crate::accounts::Report;
use crate::accounts::files;

const CHECKS_FILE: &str = "checks.json";
const LOCK_FILE: &str = "checks.lock";

/// How old a check may get. Use grows only on the account in use, so that one is asked more often.
pub(super) const IN_USE_SECONDS: f64 = 300.0;
pub(super) const OTHERS_SECONDS: f64 = 900.0;

pub(super) struct Checks {
    pub(super) root: PathBuf,
}

impl Checks {
    /// Returns the last check of each account by its id. The file only caches answers, so an
    /// unreadable one counts as empty.
    pub(super) fn read(&self) -> Map<String, Value> {
        files::read_object(&self.root.join(CHECKS_FILE)).unwrap_or_default()
    }

    /// Takes the round's lock unless another board or the host holds it now.
    pub(super) fn try_lock(&self) -> Option<File> {
        files::lock(&self.root.join(LOCK_FILE), false)
            .ok()
            .flatten()
    }

    /// Writes down `reports` over the older checks, for the accounts still `listed`.
    pub(super) fn keep(
        &self,
        reports: &[Report],
        listed: &HashSet<String>,
        now: f64,
    ) -> Result<(), String> {
        let mut kept = self.read();
        for report in reports {
            let last = kept.get(&report.account.id).cloned().unwrap_or(Value::Null);
            kept.insert(report.account.id.clone(), entry(report, &last, now));
        }
        kept.retain(|id, _| listed.contains(id));
        let path = self.root.join(CHECKS_FILE);
        files::write_json(&path, &Value::Object(kept), false)
            .map_err(|e| format!("{}: {e}", path.display()))
    }
}

/// Returns what to keep of a check. What it could not read stays as it was last read.
fn entry(report: &Report, last: &Value, now: f64) -> Value {
    let account = &report.account;
    let last_email = last["email"].as_str();
    let mut usage = report
        .usage
        .as_ref()
        .and_then(|u| serde_json::to_value(u).ok())
        .unwrap_or(Value::Null);
    // The folder's login can change hands, and then the old numbers are someone else's.
    if usage.is_null() && (account.email.is_empty() || Some(account.email.as_str()) == last_email) {
        usage = last.get("usage").cloned().unwrap_or(Value::Null);
    }
    let or_last = |value: &str, key: &str| {
        if value.is_empty() {
            last.get(key).cloned().unwrap_or(json!(""))
        } else {
            json!(value)
        }
    };
    json!({
        "state": report.state,
        "email": or_last(&account.email, "email"),
        "plan": or_last(&account.plan, "plan"),
        "expires_at": report.expires_at,
        "subscribed_at": report.subscribed_at,
        "usage": usage,
        "error": report.error,
        "checked_at": now,
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::accounts::provider::Usage;
    use crate::accounts::store::Account;

    fn report(email: &str, usage: bool) -> Report {
        Report {
            account: Account {
                email: email.to_string(),
                ..Account::default("claude")
            },
            state: "unknown",
            expires_at: None,
            usage: usage.then(|| Usage {
                limits: vec![],
                updated_at: 1.0,
                reset_credits: 0,
                credits_expire_at: None,
            }),
            error: "x".to_string(),
            subscribed_at: None,
        }
    }

    #[test]
    fn a_failed_check_keeps_the_last_limits_unless_the_login_changed_hands() {
        let last = json!({"email": "a@x", "plan": "Pro", "usage": {"limits": [1]}});
        let kept = entry(&report("", false), &last, 5.0);
        assert_eq!(
            (&kept["email"], &kept["plan"], &kept["usage"]),
            (&json!("a@x"), &json!("Pro"), &json!({"limits": [1]}))
        );
        assert_eq!(
            entry(&report("a@x", false), &last, 5.0)["usage"],
            json!({"limits": [1]})
        );
        assert_eq!(
            entry(&report("b@x", false), &last, 5.0)["usage"],
            Value::Null
        );
        assert_eq!(
            entry(&report("b@x", true), &last, 5.0)["usage"]["updated_at"],
            json!(1.0)
        );
        assert_eq!(
            entry(&report("", false), &Value::Null, 5.0)["email"],
            json!("")
        );
    }
}
