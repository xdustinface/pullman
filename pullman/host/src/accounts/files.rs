//! Files the host shares with the boards, as the boards keep them: private folders, `flock`
//! locks every board takes too, and JSON replaced whole so a reader never sees half a file.

use std::fs::{self, DirBuilder, File, OpenOptions};
use std::io::{self, ErrorKind, Write};
use std::os::fd::AsRawFd;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, OpenOptionsExt, PermissionsExt};
use std::path::Path;

use serde_json::{Map, Value};

/// Creates `path` 0700, or makes an existing one 0700, as `state.private_dir` does.
/// Refuses a folder another user owns.
pub(super) fn private_dir(path: &Path) -> io::Result<()> {
    DirBuilder::new().recursive(true).mode(0o700).create(path)?;
    let held = fs::metadata(path)?;
    if held.uid() != unsafe { libc::getuid() } {
        return Err(io::Error::new(
            ErrorKind::PermissionDenied,
            format!("{} is owned by another user", path.display()),
        ));
    }
    if held.mode() & 0o077 != 0 {
        fs::set_permissions(path, fs::Permissions::from_mode(0o700))?;
    }
    Ok(())
}

/// Takes the `flock` on `path`, which every board takes on the same file. Returns None when
/// `wait` is false and another process holds it. The lock lasts as long as the file.
pub(crate) fn lock(path: &Path, wait: bool) -> io::Result<Option<File>> {
    if let Some(dir) = path.parent() {
        private_dir(dir)?;
    }
    let file = OpenOptions::new()
        .read(true)
        .write(true)
        .create(true)
        .truncate(false)
        .mode(0o600)
        .open(path)?;
    let flags = if wait {
        libc::LOCK_EX
    } else {
        libc::LOCK_EX | libc::LOCK_NB
    };
    if unsafe { libc::flock(file.as_raw_fd(), flags) } == 0 {
        return Ok(Some(file));
    }
    let err = io::Error::last_os_error();
    if err.kind() == ErrorKind::WouldBlock {
        Ok(None)
    } else {
        Err(err)
    }
}

/// Returns the JSON object in `path`, or an empty one when the file does not exist.
/// A file that exists but holds no object is refused, so it is never written over.
pub(crate) fn read_object(path: &Path) -> Result<Map<String, Value>, String> {
    let why = match fs::read(path) {
        Err(e) if e.kind() == ErrorKind::NotFound => return Ok(Map::new()),
        Err(e) => e.to_string(),
        Ok(raw) => match serde_json::from_slice::<Value>(&raw) {
            Ok(Value::Object(map)) => return Ok(map),
            Ok(_) => "it does not hold a JSON object".to_string(),
            Err(_) => "it is not valid JSON".to_string(),
        },
    };
    Err(format!(
        "the host cannot read {} ({why}). Fix the file or move it aside. \
         Until then the host will not overwrite it.",
        path.display()
    ))
}

/// Replaces `path` with `value` as JSON, indented when `pretty`. The new file is written
/// 0600 beside it and moved over it.
pub(crate) fn write_json(path: &Path, value: &Value, pretty: bool) -> io::Result<()> {
    let mut text = if pretty {
        serde_json::to_string_pretty(value)?
    } else {
        serde_json::to_string(value)?
    };
    if pretty {
        text.push('\n');
    }
    let dir = path.parent().unwrap_or(Path::new("."));
    let name = path
        .file_name()
        .map(|n| n.to_string_lossy())
        .unwrap_or_default();
    let mut bytes = [0; 6];
    getrandom::fill(&mut bytes).map_err(|e| io::Error::other(e.to_string()))?;
    let suffix: String = bytes.iter().map(|b| format!("{b:02x}")).collect();
    let tmp = dir.join(format!(".{name}.{suffix}.tmp"));
    let written = OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&tmp)
        .and_then(|mut file| {
            file.write_all(text.as_bytes())?;
            file.sync_all()
        })
        .and_then(|()| fs::rename(&tmp, path));
    if written.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    written
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::process;

    use serde_json::json;

    use super::*;

    #[test]
    fn a_file_is_written_whole_and_private_and_a_broken_one_is_refused() {
        let dir = env::temp_dir().join(format!("pullman-files-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        private_dir(&dir).unwrap();
        fs::set_permissions(&dir, fs::Permissions::from_mode(0o755)).unwrap();
        private_dir(&dir).unwrap();
        assert_eq!(fs::metadata(&dir).unwrap().mode() & 0o777, 0o700);
        let path = dir.join("list.json");
        assert_eq!(read_object(&path), Ok(Map::new()));
        write_json(&path, &json!({"a": [1]}), true).unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            "{\n  \"a\": [\n    1\n  ]\n}\n"
        );
        assert_eq!(fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1);
        fs::write(&path, "[1]").unwrap();
        assert!(
            read_object(&path)
                .unwrap_err()
                .contains("does not hold a JSON object")
        );
        fs::write(&path, "{").unwrap();
        assert!(
            read_object(&path)
                .unwrap_err()
                .contains("is not valid JSON")
        );
        fs::remove_dir_all(&dir).unwrap();
    }

    #[test]
    fn a_held_lock_is_not_taken_without_waiting() {
        let dir = env::temp_dir().join(format!("pullman-flock-{}", process::id()));
        let path = dir.join("x.lock");
        let held = lock(&path, true).unwrap().unwrap();
        assert_eq!(fs::metadata(&path).unwrap().mode() & 0o777, 0o600);
        assert!(lock(&path, false).unwrap().is_none());
        drop(held);
        // Waited for: a test forking a child meanwhile shares the lock until the child's exec.
        assert!(lock(&path, true).unwrap().is_some());
        fs::remove_dir_all(&dir).unwrap();
    }
}
