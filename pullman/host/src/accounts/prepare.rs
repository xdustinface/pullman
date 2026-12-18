//! Makes an added account's folder ready for a session, as each provider's `prepare` in
//! `accounts/claude.py` and `accounts/codex.py` does: it links the folder to the conversations
//! and settings of the CLI's own folder, so only the login stays apart.

use std::fs;
use std::io::{self, ErrorKind};
use std::os::unix::fs::symlink;
use std::path::Path;
use std::time::{Duration, SystemTime};

use serde_json::{Map, Value};

use crate::accounts::{files, truthy};

/// Entries of `~/.claude` that belong to one login or one running Claude.
const CLAUDE_PRIVATE: [&str; 6] = [
    "backups",
    "cache",
    "jobs",
    "statsig",
    "stats-cache.json",
    "telemetry",
];
const CLAUDE_PRIVATE_PREFIXES: [&str; 2] = [".", "daemon"];
/// Made when missing, since Claude would otherwise create them in the account's own folder.
const CLAUDE_SHARED_DIRS: [&str; 6] = [
    "projects",
    "sessions",
    "tasks",
    "file-history",
    "plans",
    "session-env",
];
/// Claude's state file. It also names the login, so it is not linked. These keys are copied,
/// or a new account would ask about them again.
const STATE_FILE: &str = ".claude.json";
const STATE_KEYS: [&str; 7] = [
    "autoUpdates",
    "autoUpdatesProtectedForNative",
    "hasCompletedOnboarding",
    "installMethod",
    "lastOnboardingVersion",
    "mcpServers",
    "theme",
];
const PROJECT_KEYS: [&str; 8] = [
    "allowedTools",
    "disabledMcpServers",
    "disabledMcpjsonServers",
    "enabledMcpjsonServers",
    "hasClaudeMdExternalIncludesApproved",
    "hasClaudeMdExternalIncludesWarningShown",
    "hasTrustDialogAccepted",
    "mcpServers",
];
/// The project keys that list what was refused. Allowing an entry again removes it from its list.
const REFUSAL_KEYS: [&str; 2] = ["disabledMcpServers", "disabledMcpjsonServers"];
/// The folder Claude holds while it rewrites its state file. Older than this, its maker died.
const STATE_LOCK_STALE: Duration = Duration::from_secs(10);

/// What every Codex account shares. Codex locks a conversation in `thread-writer-locks`, so two
/// accounts never write one at a time.
const CODEX_SHARED_DIRS: [&str; 7] = [
    "archived_sessions",
    "plugins",
    "rules",
    "sessions",
    "shell_snapshots",
    "skills",
    "thread-writer-locks",
];
/// What stays a Codex account's own: the login, the models its plan offers, and the shared
/// server, whose socket would run a session on the other login.
const CODEX_PRIVATE: [&str; 3] = ["log", "memories", "tmp"];
const CODEX_PRIVATE_STARTS: [&str; 4] = [".", "app-server", "auth", "models_cache"];
/// SQLite finds these beside the database's real path by itself.
const CODEX_PRIVATE_ENDS: [&str; 2] = ["-shm", "-wal"];

/// Links the Claude account in `home` to `own`, Claude's own folder, and copies the
/// operator's answers from the state file in `user_home` into its own.
pub(super) fn claude(own: &Path, user_home: &Path, home: &Path) -> io::Result<()> {
    for name in CLAUDE_SHARED_DIRS {
        fs::create_dir_all(own.join(name))?;
    }
    link_shared(own, home, |name| {
        CLAUDE_PRIVATE.contains(&name)
            || CLAUDE_PRIVATE_PREFIXES.iter().any(|p| name.starts_with(p))
    })?;
    share_state(user_home, home)
}

/// Links the Codex account in `home` to `own`, Codex's own folder.
pub(super) fn codex(own: &Path, home: &Path) -> io::Result<()> {
    for name in CODEX_SHARED_DIRS {
        fs::create_dir_all(own.join(name))?;
    }
    link_shared(own, home, |name| {
        CODEX_PRIVATE.contains(&name)
            || CODEX_PRIVATE_STARTS.iter().any(|p| name.starts_with(p))
            || CODEX_PRIVATE_ENDS.iter().any(|e| name.ends_with(e))
    })
}

/// Links every entry of `own` into `home`, except those `private` names. An entry `home`
/// already has for itself is left alone, since it may be the only copy.
fn link_shared(own: &Path, home: &Path, private: impl Fn(&str) -> bool) -> io::Result<()> {
    for entry in fs::read_dir(own)? {
        let entry = entry?;
        let name = entry.file_name();
        let link = home.join(&name);
        let is_link = fs::symlink_metadata(&link).is_ok_and(|m| m.file_type().is_symlink());
        if private(&name.to_string_lossy()) || (link.exists() && !is_link) {
            continue;
        }
        let target = own.join(&name);
        if is_link {
            if fs::read_link(&link)? == target {
                continue;
            }
            fs::remove_file(&link)?;
        }
        // Another launch can link it at the same moment.
        match symlink(&target, &link) {
            Err(e) if e.kind() != ErrorKind::AlreadyExists => return Err(e),
            _ => {}
        }
    }
    Ok(())
}

/// Copies the operator's answers and MCP servers into `home`'s state. Never a login. Trust,
/// tool permissions and MCP servers the account already holds are kept. Skipped while a running
/// Claude rewrites the file, since the next launch tries again.
fn share_state(user_home: &Path, home: &Path) -> io::Result<()> {
    let own = state(&user_home.join(STATE_FILE));
    let mut wanted: Map<String, Value> = STATE_KEYS
        .iter()
        .filter_map(|key| Some((key.to_string(), own.get(*key)?.clone())))
        .collect();
    let projects: Vec<(String, Map<String, Value>)> = own
        .get("projects")
        .and_then(Value::as_object)
        .into_iter()
        .flatten()
        .filter_map(|(folder, entry)| {
            let entry = entry.as_object()?;
            let kept = PROJECT_KEYS
                .iter()
                .filter_map(|key| Some((key.to_string(), entry.get(*key)?.clone())))
                .collect();
            Some((folder.clone(), kept))
        })
        .collect();
    let lock = home.join(format!("{STATE_FILE}.lock"));
    if !take(&lock)? {
        return Ok(());
    }
    let shared = merge(home, &mut wanted, &projects);
    let _ = fs::remove_dir(&lock);
    shared
}

fn merge(
    home: &Path,
    wanted: &mut Map<String, Value>,
    projects: &[(String, Map<String, Value>)],
) -> io::Result<()> {
    let path = home.join(STATE_FILE);
    let held = state(&path);
    if held.is_empty() && path.exists() {
        return Ok(());
    }
    let kept = held
        .get("projects")
        .and_then(Value::as_object)
        .cloned()
        .unwrap_or_default();
    if let Some(servers) = wanted.get("mcpServers") {
        let combined = combined(held.get("mcpServers"), servers);
        wanted.insert("mcpServers".to_string(), combined);
    }
    let mut merged = kept.clone();
    for (folder, entry) in projects {
        let before = kept
            .get(folder)
            .and_then(Value::as_object)
            .cloned()
            .unwrap_or_default();
        merged.insert(folder.clone(), Value::Object(filled(&before, entry)));
    }
    let mut next = held.clone();
    next.extend(wanted.clone());
    next.insert("projects".to_string(), Value::Object(merged));
    if next != held {
        files::write_json(&path, &Value::Object(next), true)?;
    }
    Ok(())
}

/// Returns Claude's state in `path`, empty when it cannot be read.
fn state(path: &Path) -> Map<String, Value> {
    fs::read(path)
        .ok()
        .and_then(|raw| serde_json::from_slice::<Value>(&raw).ok())
        .and_then(|v| v.as_object().cloned())
        .unwrap_or_default()
}

/// Returns the project entry `held` with the answers of `own` added to it. A list of refusals
/// is copied only when `held` has none: merging the two would refuse a server again after the
/// account allowed it.
fn filled(held: &Map<String, Value>, own: &Map<String, Value>) -> Map<String, Value> {
    let mut filled = held.clone();
    for (key, value) in own {
        if !REFUSAL_KEYS.contains(&key.as_str()) {
            filled.insert(key.clone(), combined(held.get(key), value));
        } else if !held.contains_key(key) {
            let mut value = value.clone();
            if key == "disabledMcpjsonServers" {
                let approved = held.get("enabledMcpjsonServers").and_then(Value::as_array);
                let refused = value.as_array().into_iter().flatten();
                value = Value::Array(
                    refused
                        .filter(|name| !approved.is_some_and(|a| a.contains(name)))
                        .cloned()
                        .collect(),
                );
            }
            filled.insert(key.clone(), value);
        }
    }
    filled
}

/// Returns the answer `held` with what only `own` has added, or `own` when `held` is unset.
/// Claude writes false or an empty value for what was never answered.
fn combined(held: Option<&Value>, own: &Value) -> Value {
    match (held, own) {
        (Some(Value::Object(held)), Value::Object(own)) => {
            let mut both = own.clone();
            both.extend(held.clone());
            Value::Object(both)
        }
        (Some(Value::Array(held)), Value::Array(own)) => {
            let mut both = held.clone();
            both.extend(own.iter().filter(|e| !held.contains(e)).cloned());
            Value::Array(both)
        }
        (Some(held), _) if truthy(held) => held.clone(),
        _ => own.clone(),
    }
}

/// Takes Claude's lock on its state file, which is a folder. One older than its stale age is
/// taken over, since its maker died.
fn take(lock: &Path) -> io::Result<bool> {
    for _ in 0..2 {
        match fs::create_dir(lock) {
            Ok(()) => return Ok(true),
            Err(e) if e.kind() == ErrorKind::AlreadyExists => {
                let age = fs::metadata(lock)
                    .and_then(|m| m.modified())
                    .ok()
                    .and_then(|at| SystemTime::now().duration_since(at).ok());
                if age.is_some_and(|age| age > STATE_LOCK_STALE) && fs::remove_dir(lock).is_ok() {
                    continue;
                }
                return Ok(false);
            }
            Err(e) => return Err(e),
        }
    }
    Ok(false)
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::os::unix::fs::PermissionsExt;
    use std::path::PathBuf;
    use std::process;

    use serde_json::json;

    use super::*;

    struct Scratch {
        dir: PathBuf,
    }

    impl Scratch {
        fn new(name: &str) -> Self {
            let dir = env::temp_dir().join(format!("pullman-prepare-{name}-{}", process::id()));
            let _ = fs::remove_dir_all(&dir);
            for sub in ["user/.claude", "account"] {
                fs::create_dir_all(dir.join(sub)).unwrap();
            }
            Self { dir }
        }

        fn own(&self) -> PathBuf {
            self.dir.join("user/.claude")
        }

        fn account(&self) -> PathBuf {
            self.dir.join("account")
        }

        fn state(&self) -> Value {
            serde_json::from_str(&fs::read_to_string(self.account().join(STATE_FILE)).unwrap())
                .unwrap()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.dir);
        }
    }

    #[test]
    fn an_account_links_what_is_shared_and_keeps_what_is_its_own() {
        let s = Scratch::new("links");
        fs::write(s.own().join("settings.json"), "{}").unwrap();
        fs::write(s.own().join(".credentials.json"), "secret").unwrap();
        fs::create_dir(s.own().join("statsig")).unwrap();
        fs::write(s.own().join("CLAUDE.md"), "mine").unwrap();
        fs::write(s.account().join("CLAUDE.md"), "the account's own").unwrap();
        symlink("/nowhere", s.account().join("plans")).unwrap();
        claude(&s.own(), &s.dir.join("user"), &s.account()).unwrap();
        let linked = |name: &str| fs::read_link(s.account().join(name)).ok();
        assert_eq!(linked("settings.json"), Some(s.own().join("settings.json")));
        assert_eq!(linked("projects"), Some(s.own().join("projects")));
        assert_eq!(
            linked("plans"),
            Some(s.own().join("plans")),
            "a stale link is replaced"
        );
        assert!(s.own().join("session-env").is_dir());
        assert!(
            !s.account().join(".credentials.json").exists(),
            "a login was linked"
        );
        assert!(!s.account().join("statsig").exists());
        assert_eq!(
            fs::read_to_string(s.account().join("CLAUDE.md")).unwrap(),
            "the account's own"
        );
        // Again, with nothing new, changes nothing.
        claude(&s.own(), &s.dir.join("user"), &s.account()).unwrap();
        assert_eq!(linked("settings.json"), Some(s.own().join("settings.json")));
    }

    #[test]
    fn the_operators_answers_are_copied_but_never_a_login() {
        let s = Scratch::new("state");
        let own = json!({
            "theme": "dark", "hasCompletedOnboarding": true, "oauthAccount": {"emailAddress": "own@x"},
            "userID": "u-own", "mcpServers": {"a": {"command": "own-a"}, "b": {"command": "b"}},
            "projects": {
                "/w/rocket": {"hasTrustDialogAccepted": true, "allowedTools": ["Bash"], "history": ["secret"],
                    "disabledMcpServers": ["x"], "disabledMcpjsonServers": ["p", "q"]},
                "/w/other": "not an entry"}});
        fs::write(s.dir.join("user").join(STATE_FILE), own.to_string()).unwrap();
        let held = json!({
            "oauthAccount": {"emailAddress": "work@x"}, "userID": "u-work", "theme": "light",
            "mcpServers": {"a": {"command": "work-a"}},
            "projects": {"/w/rocket": {"hasTrustDialogAccepted": false, "allowedTools": ["Read"],
                "enabledMcpjsonServers": ["q"]}, "/w/kept": {"allowedTools": []}}});
        fs::write(s.account().join(STATE_FILE), held.to_string()).unwrap();
        claude(&s.own(), &s.dir.join("user"), &s.account()).unwrap();
        // Byte for byte what `claude._share_state` writes for the same two files.
        let written = fs::read_to_string(s.account().join(STATE_FILE)).unwrap();
        assert_eq!(
            written,
            r#"{
  "oauthAccount": {
    "emailAddress": "work@x"
  },
  "userID": "u-work",
  "theme": "dark",
  "mcpServers": {
    "a": {
      "command": "work-a"
    },
    "b": {
      "command": "b"
    }
  },
  "projects": {
    "/w/rocket": {
      "hasTrustDialogAccepted": true,
      "allowedTools": [
        "Read",
        "Bash"
      ],
      "enabledMcpjsonServers": [
        "q"
      ],
      "disabledMcpServers": [
        "x"
      ],
      "disabledMcpjsonServers": [
        "p"
      ]
    },
    "/w/kept": {
      "allowedTools": []
    }
  },
  "hasCompletedOnboarding": true
}
"#
        );
        let mode = fs::metadata(s.account().join(STATE_FILE)).unwrap();
        assert_eq!(mode.permissions().mode() & 0o777, 0o600);
    }

    #[test]
    fn a_state_file_claude_holds_or_that_is_unreadable_is_left_alone() {
        let s = Scratch::new("held");
        fs::write(s.dir.join("user").join(STATE_FILE), r#"{"theme": "dark"}"#).unwrap();
        fs::create_dir(s.account().join(".claude.json.lock")).unwrap();
        claude(&s.own(), &s.dir.join("user"), &s.account()).unwrap();
        assert!(!s.account().join(STATE_FILE).exists());
        fs::remove_dir(s.account().join(".claude.json.lock")).unwrap();
        fs::write(s.account().join(STATE_FILE), "{").unwrap();
        claude(&s.own(), &s.dir.join("user"), &s.account()).unwrap();
        assert_eq!(
            fs::read_to_string(s.account().join(STATE_FILE)).unwrap(),
            "{"
        );
        assert!(!s.account().join(".claude.json.lock").exists());
        fs::remove_file(s.account().join(STATE_FILE)).unwrap();
        claude(&s.own(), &s.dir.join("user"), &s.account()).unwrap();
        assert_eq!(s.state()["theme"], json!("dark"));
    }

    #[test]
    fn a_codex_account_shares_all_but_its_login() {
        let s = Scratch::new("codex");
        let own = s.dir.join("user/.codex");
        fs::create_dir_all(&own).unwrap();
        for name in [
            "auth.json",
            "config.toml",
            "state.sqlite",
            "state.sqlite-wal",
            "log",
            "models_cache.json",
        ] {
            fs::write(own.join(name), "x").unwrap();
        }
        codex(&own, &s.account()).unwrap();
        let mut linked: Vec<String> = fs::read_dir(s.account())
            .unwrap()
            .flatten()
            .map(|e| e.file_name().to_string_lossy().into_owned())
            .collect();
        linked.sort();
        assert_eq!(
            linked,
            [
                "archived_sessions",
                "config.toml",
                "plugins",
                "rules",
                "sessions",
                "shell_snapshots",
                "skills",
                "state.sqlite",
                "thread-writer-locks"
            ]
        );
    }
}
