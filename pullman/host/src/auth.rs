//! Who may use the host: the same rules a board applies, with a token and cookie of the host's own.

use std::fs::{self, OpenOptions};
use std::io::{ErrorKind, Write};
use std::os::unix::fs::{OpenOptionsExt, PermissionsExt};
use std::path::Path;
use std::process;

use serde::{Deserialize, Serialize};

/// The query parameter and header a board takes its token from, which the host takes too.
pub const TOKEN_PARAM: &str = "t";
pub(crate) const TOKEN_HEADER: &str = "x-board-token";
pub(crate) const COOKIE: &str = "pullman_host";
/// The query parameter the desktop app opens a page with, carrying its key.
pub const APP_PARAM: &str = "app";
/// Never a board's cookie name, which holds no hyphen.
pub(crate) const APP_COOKIE: &str = "pullman-app";
/// The desktop app's key, under the state root. The app makes it, and the servers only read it.
pub(crate) const APP_KEY_FILE: &str = ".app-key";

/// The host's token, which its URL carries once, and the cookie value that replaces it.
#[derive(Serialize, Deserialize)]
pub(crate) struct Secrets {
    pub(crate) token: String,
    pub(crate) session: String,
}

impl Secrets {
    /// Reads the secrets kept in `path`, or mints and keeps new ones, so a bookmark
    /// keeps working across restarts. The file is readable by its owner only.
    pub(crate) fn load_or_mint(path: &Path) -> Result<Secrets, String> {
        if let Ok(raw) = fs::read_to_string(path)
            && let Ok(secrets) = serde_json::from_str(&raw)
        {
            fs::set_permissions(path, fs::Permissions::from_mode(0o600))
                .map_err(|e| e.to_string())?;
            return Ok(secrets);
        }
        let secrets = Secrets {
            token: random()?,
            session: random()?,
        };
        let mut file = OpenOptions::new()
            .write(true)
            .create(true)
            .truncate(true)
            .mode(0o600)
            .open(path)
            .map_err(|e| format!("{}: {e}", path.display()))?;
        file.write_all(
            serde_json::to_string(&secrets)
                .map_err(|e| e.to_string())?
                .as_bytes(),
        )
        .map_err(|e| format!("{}: {e}", path.display()))?;
        Ok(secrets)
    }

    /// Whether the request carries the token in its header or query, or the cookie.
    pub(crate) fn admits(
        &self,
        header: Option<&str>,
        query_token: Option<&str>,
        cookies: Option<&str>,
    ) -> bool {
        header.or(query_token).is_some_and(|t| self.is_token(t))
            || cookie(cookies.unwrap_or(""), COOKIE).is_some_and(|value| same(value, &self.session))
    }

    pub(crate) fn is_token(&self, supplied: &str) -> bool {
        !supplied.is_empty() && same(supplied, &self.token)
    }

    pub(crate) fn set_cookie(&self) -> String {
        set_cookie(COOKIE, &self.session)
    }
}

fn set_cookie(name: &str, value: &str) -> String {
    format!("{name}={value}; HttpOnly; SameSite=Strict; Path=/; Max-Age=31536000")
}

/// The cookie that marks a browser as the desktop app's, holding its key.
pub(crate) fn app_cookie(key: &str) -> String {
    set_cookie(APP_COOKIE, key)
}

/// Whether the request's cookies hold the desktop app's `key`.
pub(crate) fn from_app(cookies: Option<&str>, key: Option<&str>) -> bool {
    key.is_some_and(|k| cookie(cookies.unwrap_or(""), APP_COOKIE).is_some_and(|v| same(v, k)))
}

/// Returns the desktop app's key kept at `path`, or None while no app has made one.
pub(crate) fn read_app_key(path: &Path) -> Option<String> {
    let raw = fs::read_to_string(path).ok()?;
    let key = raw.trim();
    (!key.is_empty()).then(|| key.to_string())
}

/// Returns the desktop app's key kept at `path`, making it first if none is there. The file is
/// readable by its owner only, and is linked into place whole, so no reader sees half a key.
pub(crate) fn app_key_at(path: &Path) -> Result<String, String> {
    if let Some(key) = read_app_key(path) {
        return Ok(key);
    }
    let at = |e: std::io::Error| format!("{}: {e}", path.display());
    if let Some(dir) = path.parent() {
        fs::create_dir_all(dir).map_err(at)?;
    }
    let key = random()?;
    let draft = path.with_extension(format!("{}.new", process::id()));
    let written = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&draft)
        .and_then(|mut file| file.write_all(key.as_bytes()));
    let linked = written.and_then(|()| fs::hard_link(&draft, path));
    let _ = fs::remove_file(&draft);
    // An app that made it first wins, and its key is the one to use.
    if let Err(e) = linked
        && e.kind() != ErrorKind::AlreadyExists
    {
        return Err(at(e));
    }
    read_app_key(path).ok_or_else(|| format!("{} holds no key", path.display()))
}

/// 24 random bytes as URL-safe text, as long as a board's token.
fn random() -> Result<String, String> {
    let mut bytes = [0u8; 24];
    getrandom::fill(&mut bytes).map_err(|e| format!("no randomness for the host's token: {e}"))?;
    Ok(bytes.iter().map(|b| format!("{b:02x}")).collect())
}

/// Compares in time that does not depend on where the texts first differ.
pub(crate) fn same(a: &str, b: &str) -> bool {
    a.len() == b.len()
        && a.bytes()
            .zip(b.bytes())
            .fold(0, |acc, (x, y)| acc | (x ^ y))
            == 0
}

/// Returns the value of cookie `name` in a `Cookie` header.
fn cookie<'a>(header: &'a str, name: &str) -> Option<&'a str> {
    header.split(';').find_map(|part| {
        let (key, value) = part.trim().split_once('=')?;
        (key == name).then_some(value)
    })
}

/// The `Host` values the host answers to on `port`. Anything else may be a page on another
/// site that rebound its name to loopback.
pub(crate) fn hosts(port: u16) -> [String; 3] {
    [
        format!("127.0.0.1:{port}"),
        format!("localhost:{port}"),
        format!("[::1]:{port}"),
    ]
}

pub(crate) fn host_ok(host: Option<&str>, port: u16) -> bool {
    host.is_some_and(|h| {
        hosts(port)
            .iter()
            .any(|ok| ok.eq_ignore_ascii_case(h.trim()))
    })
}

/// Whether a request's `Origin`, when it has one, is the host's own page.
pub(crate) fn origin_ok(origin: Option<&str>, port: u16) -> bool {
    origin.is_none_or(|o| hosts(port).iter().any(|h| o == format!("http://{h}")))
}

#[cfg(test)]
mod tests {
    use std::{env, process};

    use super::*;

    fn secrets() -> Secrets {
        Secrets {
            token: "tok".into(),
            session: "sess".into(),
        }
    }

    #[test]
    fn the_token_or_the_cookie_lets_a_request_in() {
        let s = secrets();
        assert!(s.admits(Some("tok"), None, None));
        assert!(s.admits(None, Some("tok"), None));
        assert!(s.admits(None, None, Some("a=1; pullman_host=sess")));
        assert!(!s.admits(None, None, None));
        assert!(!s.admits(Some("to"), None, None));
        assert!(!s.admits(Some(""), None, Some("pullman_host=nope")));
        assert!(!s.admits(None, None, Some("pullman_hostx=sess")));
        assert!(
            s.set_cookie()
                .starts_with("pullman_host=sess; HttpOnly; SameSite=Strict")
        );
    }

    #[test]
    fn only_the_app_cookie_holding_the_key_marks_the_desktop_app() {
        assert!(from_app(
            Some("pullman_host=sess; pullman-app=key"),
            Some("key")
        ));
        assert!(!from_app(Some("pullman-app=key"), None));
        assert!(!from_app(Some("pullman-app=ke"), Some("key")));
        assert!(!from_app(Some("pullman_app=key"), Some("key")));
        assert!(!from_app(None, Some("key")));
        assert!(app_cookie("key").starts_with("pullman-app=key; HttpOnly; SameSite=Strict"));
    }

    #[test]
    fn only_loopback_names_on_this_port_are_answered() {
        assert!(host_ok(Some("127.0.0.1:8699"), 8699));
        assert!(host_ok(Some("LOCALHOST:8699"), 8699));
        assert!(!host_ok(Some("127.0.0.1:8700"), 8699));
        assert!(!host_ok(Some("evil.example:8699"), 8699));
        assert!(!host_ok(None, 8699));
        assert!(origin_ok(None, 8699));
        assert!(origin_ok(Some("http://localhost:8699"), 8699));
        assert!(!origin_ok(Some("http://evil.example"), 8699));
        assert!(!origin_ok(Some("null"), 8699));
    }

    #[test]
    fn the_secrets_are_kept_for_the_next_start_and_private() {
        let path = env::temp_dir().join(format!("pullman-host-secrets-{}", process::id()));
        let _ = fs::remove_file(&path);
        let first = Secrets::load_or_mint(&path).unwrap();
        assert_eq!(first.token.len(), 48);
        assert_ne!(first.token, first.session);
        fs::set_permissions(&path, fs::Permissions::from_mode(0o644)).unwrap();
        let again = Secrets::load_or_mint(&path).unwrap();
        assert_eq!((again.token, again.session), (first.token, first.session));
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        let _ = fs::remove_file(&path);
    }

    #[test]
    fn the_app_key_is_made_once_kept_private_and_only_read_by_the_servers() {
        let dir = env::temp_dir().join(format!("pullman-app-key-{}", process::id()));
        let _ = fs::remove_dir_all(&dir);
        let path = dir.join(APP_KEY_FILE);
        assert_eq!(read_app_key(&path), None);
        let key = app_key_at(&path).unwrap();
        assert_eq!(key.len(), 48);
        assert_eq!(app_key_at(&path).unwrap(), key);
        assert_eq!(read_app_key(&path).as_deref(), Some(key.as_str()));
        assert_eq!(
            fs::metadata(&path).unwrap().permissions().mode() & 0o777,
            0o600
        );
        assert_eq!(fs::read_dir(&dir).unwrap().count(), 1, "no draft is left");
        fs::write(&path, "theirs\n").unwrap();
        assert_eq!(app_key_at(&path).unwrap(), "theirs");
        let _ = fs::remove_dir_all(&dir);
    }
}
