//! The settings every repo shares, in one file the boards read and write themselves, as
//! `settings.py` does. The host only makes that file, from what each board held on its own.

use std::cmp::Reverse;
use std::fs;
use std::io;
use std::path::Path;
use std::time::SystemTime;

use serde_json::{Map, Value, json};

use crate::HOST_DIR;
use crate::accounts::files;
use crate::boards;

// `settings.py` names the same keys, files and lock.
const SHARED: [&str; 6] = [MODE, "keys", "editor", "model", "effort", "session_view"];
const MODE: &str = "mode";
const SETTINGS_FILE: &str = "settings.json";
const LOCK_FILE: &str = "settings.lock";
/// Where each value came from, which Settings shows until the value is next changed.
const MOVED: &str = "moved";

/// What one board held when the shared file was made.
struct Held {
    board: String,
    saved: SystemTime,
    values: Map<String, Value>,
}

/// Makes the shared file from the boards' own ones, unless it exists. Never writes to theirs.
pub(crate) fn share(state_root: &Path) -> Result<(), String> {
    let dir = state_root.join(HOST_DIR);
    let path = dir.join(SETTINGS_FILE);
    let fail = |e: io::Error| format!("{}: {e}", path.display());
    let _turn = files::lock(&dir.join(LOCK_FILE), true).map_err(fail)?;
    if path.try_exists().map_err(fail)? {
        return Ok(());
    }
    let mut merged = merge(held(state_root).map_err(fail)?);
    // A standalone board can already have an explicit all-repo mode. It wins
    // over the inference from legacy board files on the first host start.
    let personal = files::read_object(&dir.join("preferences.json")).unwrap_or_default();
    if let Some(mode @ ("day" | "night" | "system")) = personal.get(MODE).and_then(Value::as_str) {
        merged.insert(MODE.into(), json!(mode));
        if let Some(Value::Object(moved)) = merged.get_mut(MOVED) {
            moved.remove(MODE);
        }
    }
    files::write_json(&path, &Value::Object(merged), true).map_err(fail)
}

/// Returns the mode every repo shares, or None while there is no shared file to read.
pub(crate) fn mode(state_root: &Path) -> Option<&'static str> {
    let path = state_root.join(HOST_DIR).join(SETTINGS_FILE);
    if !path.exists() {
        return None;
    }
    let values = files::read_object(&path).ok()?;
    Some(match values.get(MODE).and_then(Value::as_str) {
        Some("day") => "day",
        Some("night") => "night",
        _ => "system",
    })
}

/// Reads the settings of every board that has run here, the last saved file first.
fn held(state_root: &Path) -> io::Result<Vec<Held>> {
    let mut found = Vec::new();
    for entry in fs::read_dir(state_root)? {
        let entry = entry?;
        if entry.file_name().to_string_lossy().starts_with('.') {
            continue;
        }
        let Some(board) = boards::read(&entry.path()) else {
            continue;
        };
        let file = entry.path().join(SETTINGS_FILE);
        found.push(Held {
            board: board.name,
            saved: fs::metadata(&file)
                .and_then(|m| m.modified())
                .unwrap_or(SystemTime::UNIX_EPOCH),
            // A board reads a damaged file of its own as empty, too.
            values: files::read_object(&file).unwrap_or_default(),
        });
    }
    found.sort_by_key(|h| (Reverse(h.saved), h.board.clone()));
    Ok(found)
}

/// Picks each shared value from `held`, the last saved first.
///
/// A choice beats a default, which no board stores. The mode is different: a board without one
/// follows the system, so unless every board agrees, all of them follow it.
fn merge(held: Vec<Held>) -> Map<String, Value> {
    let mut shared = Map::new();
    let mut moved = Map::new();
    for key in SHARED {
        let chosen: Vec<(&str, &Value)> = held
            .iter()
            .filter_map(|h| Some((h.board.as_str(), h.values.get(key)?)))
            .collect();
        let Some(&(from, value)) = chosen.first() else {
            continue;
        };
        let agreed = chosen.len() == held.len() && chosen.iter().all(|(_, v)| *v == value);
        let taken = (agreed || key != MODE).then_some(value);
        if let Some(value) = taken {
            shared.insert(key.to_string(), value.clone());
        }
        if agreed {
            continue;
        }
        let others: Map<String, Value> = chosen
            .iter()
            .filter(|(_, v)| Some(*v) != taken)
            .map(|(board, v)| ((*board).to_string(), (*v).clone()))
            .collect();
        moved.insert(
            key.to_string(),
            json!({ "from": taken.map(|_| from), "others": others }),
        );
    }
    if !moved.is_empty() {
        shared.insert(MOVED.to_string(), Value::Object(moved));
    }
    shared
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::fs::File;
    use std::path::PathBuf;
    use std::process;
    use std::time::Duration;

    use super::*;

    struct Scratch(PathBuf);

    impl Scratch {
        fn new(name: &str) -> Self {
            let root = env::temp_dir().join(format!("pullman-settings-{name}-{}", process::id()));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(&root).unwrap();
            Self(root)
        }

        /// A board that has run here, whose settings were saved `at` seconds into the epoch.
        fn board(&self, name: &str, settings: Option<&str>, at: u64) {
            let dir = self.0.join(name);
            fs::create_dir_all(&dir).unwrap();
            fs::write(
                dir.join(boards::LOCK_FILE),
                json!({ "name": name }).to_string(),
            )
            .unwrap();
            let Some(settings) = settings else { return };
            let file = dir.join(SETTINGS_FILE);
            fs::write(&file, settings).unwrap();
            File::options()
                .write(true)
                .open(&file)
                .unwrap()
                .set_modified(SystemTime::UNIX_EPOCH + Duration::from_secs(at))
                .unwrap();
        }

        fn shared(&self) -> Value {
            let path = self.0.join(HOST_DIR).join(SETTINGS_FILE);
            serde_json::from_str(&fs::read_to_string(path).unwrap()).unwrap()
        }
    }

    impl Drop for Scratch {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.0);
        }
    }

    #[test]
    fn first_host_keeps_the_explicit_mode_and_leaves_job_models_to_boards() {
        let s = Scratch::new("personal");
        s.board("rocket", Some(r#"{"mode":"day"}"#), 10);
        let host = s.0.join(HOST_DIR);
        fs::create_dir_all(&host).unwrap();
        fs::write(
            host.join("preferences.json"),
            r#"{"mode":"night","job_main":"opus"}"#,
        )
        .unwrap();
        share(&s.0).unwrap();
        assert_eq!(s.shared(), json!({"mode": "night"}));
    }

    #[test]
    fn the_last_saved_choice_is_taken_and_the_others_are_named() {
        let s = Scratch::new("choice");
        s.board("acme", Some(r#"{"model": "opus", "keys": {"ask": "meta+j"}, "editor": "zed", "palette": "moss", "lanes": 2}"#), 10);
        s.board(
            "gizmo",
            Some(r#"{"model": "haiku", "effort": "low", "editor": "zed", "prompts": "off"}"#),
            30,
        );
        s.board("rocket", Some(r#"{"model": "opus", "editor": "zed"}"#), 20);
        // Neither a directory no board ran in nor one of Pullman's own is a board's.
        fs::create_dir_all(s.0.join("stray")).unwrap();
        fs::write(s.0.join("stray").join(SETTINGS_FILE), r#"{"mode": "day"}"#).unwrap();
        share(&s.0).unwrap();
        assert_eq!(
            s.shared(),
            json!({
                "model": "haiku", "effort": "low", "keys": {"ask": "meta+j"}, "editor": "zed",
                "moved": {
                    "model": {"from": "gizmo", "others": {"acme": "opus", "rocket": "opus"}},
                    "effort": {"from": "gizmo", "others": {}},
                    "keys": {"from": "acme", "others": {}},
                },
            }),
            "what belongs to a repo stays out, and a setting every board agreed on needs no word"
        );
    }

    #[test]
    fn the_mode_follows_the_system_unless_every_board_agrees() {
        let s = Scratch::new("mode");
        assert_eq!(mode(&s.0), None);
        s.board("acme", Some(r#"{"mode": "night"}"#), 20);
        s.board("rocket", None, 0);
        share(&s.0).unwrap();
        assert_eq!(
            s.shared(),
            json!({"moved": {"mode": {"from": null, "others": {"acme": "night"}}}}),
            "a board with no settings file follows the system"
        );
        assert_eq!(mode(&s.0), Some("system"));

        let agreed = Scratch::new("agreed");
        agreed.board("acme", Some(r#"{"mode": "night"}"#), 20);
        agreed.board("rocket", Some(r#"{"mode": "night"}"#), 10);
        share(&agreed.0).unwrap();
        assert_eq!(agreed.shared(), json!({"mode": "night"}));
        assert_eq!(mode(&agreed.0), Some("night"));
    }

    #[test]
    fn the_shared_file_is_made_once_and_the_boards_files_are_left_alone() {
        let s = Scratch::new("once");
        let own = "{\"model\":  \"opus\"}";
        s.board("acme", Some(own), 10);
        s.board("broken", Some("{"), 20);
        share(&s.0).unwrap();
        assert_eq!(s.shared()["model"], "opus");
        let path = s.0.join(HOST_DIR).join(SETTINGS_FILE);
        for kept in ["{\"model\": \"haiku\"}", "{"] {
            fs::write(&path, kept).unwrap();
            share(&s.0).unwrap();
            assert_eq!(fs::read_to_string(&path).unwrap(), kept);
        }
        assert_eq!(mode(&s.0), None, "a damaged file says nothing");
        let held = |board: &str| fs::read_to_string(s.0.join(board).join(SETTINGS_FILE)).unwrap();
        assert_eq!((held("acme").as_str(), held("broken").as_str()), (own, "{"));
    }
}
