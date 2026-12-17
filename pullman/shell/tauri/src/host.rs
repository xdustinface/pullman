//! One app for every repo. It runs the host in-process, shows it in the main window, and opens
//! a window per repo when the page asks for one.

use std::sync::OnceLock;

use pullman_host::{Claim, TOKEN_PARAM, claim};
use tauri::ipc::CapabilityBuilder;
use tauri::{AppHandle, Manager, Url, WebviewWindow};

use crate::{WINDOW, build_window, fatal};

/// The label of a repo's own window is this followed by the repo's name.
const REPO_WINDOW: &str = "repo-";

/// The commands the host's pages may call, as `build.rs` declares them.
const COMMANDS: [&str; 3] = ["allow-pop-out", "allow-show-repo", "allow-popped-repos"];

/// The host's URL with its token, set once the host answers.
#[derive(Default)]
pub(crate) struct HostUrl(OnceLock<Url>);

/// Claims the host and serves it on the app's runtime, or shows the host that already runs.
pub(crate) fn start(app: &AppHandle, python: &'static str) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let shown = match claim(None, python.to_string()).await {
            Ok(Claim::Serving(started)) => match show(&app, &started.url) {
                Ok(()) => {
                    started.serve().await;
                    Ok(())
                }
                Err(why) => Err(why),
            },
            Ok(Claim::Elsewhere(url)) => show(&app, &url),
            Err(why) => Err(why),
        };
        if let Err(why) = shown {
            fatal(&app, "Pullman could not start", &why);
        }
    });
}

/// Grants the host's origin the calls its pages make, in every window, and loads it.
fn show(app: &AppHandle, url: &str) -> Result<(), String> {
    let url = Url::parse(url).map_err(|_| {
        "Another Pullman host is starting. Open this app again in a moment.".to_string()
    })?;
    let mut grant = CapabilityBuilder::new("host")
        .remote(url.origin().ascii_serialization())
        .windows([WINDOW.to_string(), format!("{REPO_WINDOW}*")])
        .permission("core:window:allow-start-dragging");
    for command in COMMANDS {
        grant = grant.permission(command);
    }
    app.add_capability(grant).map_err(|e| e.to_string())?;
    let _ = app.state::<HostUrl>().0.set(url.clone());
    main_window(app)?.navigate(url).map_err(|e| e.to_string())
}

/// Opens repo `name` in a window of its own, or brings that window forward on view `hash`.
#[tauri::command]
pub(crate) async fn pop_out(app: AppHandle, name: String, hash: String) -> Result<(), String> {
    let url = repo_url(host_url(&app)?, &name, &hash, true)?;
    match app.get_webview_window(&label(&name)) {
        Some(window) => open_view(&window, &hash),
        None => build_window(&app, &label(&name), &name, url)
            .map(|_| ())
            .map_err(|e| e.to_string()),
    }
}

/// Shows repo `name` in the main window on view `hash`, and brings that window forward.
#[tauri::command]
pub(crate) async fn show_repo(app: AppHandle, name: String, hash: String) -> Result<(), String> {
    let url = repo_url(host_url(&app)?, &name, &hash, false)?;
    let main = main_window(&app)?;
    let current = main.url().ok();
    if current.as_ref().and_then(shown_repo) == Some(name.as_str()) {
        open_view(&main, &hash)
    } else {
        main.navigate(url).map_err(|e| e.to_string())?;
        bring_forward(&main)
    }
}

/// The repos open in windows of their own.
#[tauri::command]
pub(crate) fn popped_repos(app: AppHandle) -> Vec<String> {
    app.webview_windows()
        .keys()
        .filter_map(|label| label.strip_prefix(REPO_WINDOW))
        .map(str::to_string)
        .collect()
}

fn host_url(app: &AppHandle) -> Result<&Url, String> {
    app.state::<HostUrl>()
        .inner()
        .0
        .get()
        .ok_or_else(|| "the host is not up yet".to_string())
}

/// The main window, opened again if it was closed while a repo's window stayed.
fn main_window(app: &AppHandle) -> Result<WebviewWindow, String> {
    match app.get_webview_window(WINDOW) {
        Some(window) => Ok(window),
        None => {
            let blank = Url::parse("about:blank").expect("a valid URL");
            build_window(app, WINDOW, "", blank).map_err(|e| e.to_string())
        }
    }
}

/// Brings `window` forward and, given a view, tells its page to show it without a reload.
fn open_view(window: &WebviewWindow, hash: &str) -> Result<(), String> {
    if !hash.is_empty() {
        // `repo_url` already checked `hash`, which holds no quote or backslash.
        window
            .eval(format!("openViewForHash('{hash}')"))
            .map_err(|e| e.to_string())?;
    }
    bring_forward(window)
}

fn bring_forward(window: &WebviewWindow) -> Result<(), String> {
    let _ = window.unminimize();
    window.set_focus().map_err(|e| e.to_string())
}

fn label(name: &str) -> String {
    format!("{REPO_WINDOW}{name}")
}

/// The page of repo `name` on the host at `host`, carrying the host's token so a window with a
/// cookie store of its own is let in. Only a board's name and a view's hash are taken, so the
/// URL never leaves the host.
fn repo_url(host: &Url, name: &str, hash: &str, pinned: bool) -> Result<Url, String> {
    if !board_name(name) {
        return Err(format!("{name:?} is not a board's name"));
    }
    if !hash
        .chars()
        .all(|c| c.is_ascii_alphanumeric() || "_.=/-".contains(c))
    {
        return Err(format!("{hash:?} is not a view of the board"));
    }
    let token = host
        .query_pairs()
        .find(|(key, _)| key == TOKEN_PARAM)
        .map(|(_, value)| value.into_owned())
        .unwrap_or_default();
    let mut url = host.clone();
    url.set_path(&format!("/b/{name}/"));
    url.query_pairs_mut().clear();
    if pinned {
        url.query_pairs_mut().append_pair("window", "pinned");
    }
    url.query_pairs_mut().append_pair(TOKEN_PARAM, &token);
    url.set_fragment(Some(hash).filter(|h| !h.is_empty()));
    Ok(url)
}

/// Whether `name` is a board's name as a board's config allows it, which is also a valid label.
fn board_name(name: &str) -> bool {
    let mut chars = name.chars();
    name.len() <= 32
        && chars
            .next()
            .is_some_and(|c| c.is_ascii_lowercase() || c.is_ascii_digit())
        && chars.all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// The repo a host page at `url` shows.
fn shown_repo(url: &Url) -> Option<&str> {
    url.path()
        .strip_prefix("/b/")?
        .strip_suffix('/')
        .filter(|name| !name.contains('/'))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn host() -> Url {
        Url::parse("http://127.0.0.1:8699/?t=tok").unwrap()
    }

    #[test]
    fn a_repo_url_stays_on_the_host_and_carries_its_token() {
        let url = |name, hash, pinned| repo_url(&host(), name, hash, pinned).map(String::from);
        assert_eq!(
            url("rocket", "", true).unwrap(),
            "http://127.0.0.1:8699/b/rocket/?window=pinned&t=tok"
        );
        assert_eq!(
            url("rocket", "pr=12/files", false).unwrap(),
            "http://127.0.0.1:8699/b/rocket/?t=tok#pr=12/files"
        );
        assert_eq!(
            url("my-repo2", "work=fix-1.2", true).unwrap(),
            "http://127.0.0.1:8699/b/my-repo2/?window=pinned&t=tok#work=fix-1.2"
        );
        let long = "a".repeat(33);
        for name in [
            "",
            "-x",
            "Rocket",
            "a/b",
            "..",
            "a.b",
            "x?y",
            "@evil.com",
            &long,
        ] {
            assert!(url(name, "", true).is_err(), "{name:?}");
        }
        for hash in ["'); alert(1); ('", "a b", "x\\y", "x#y", "x?y"] {
            assert!(url("rocket", hash, true).is_err(), "{hash:?}");
        }
    }

    #[test]
    fn the_shown_repo_comes_from_a_host_page_path() {
        let shown = |u: &str| shown_repo(&Url::parse(u).unwrap()).map(str::to_string);
        assert_eq!(
            shown("http://127.0.0.1:8699/b/rocket/?window=pinned#pr=1").as_deref(),
            Some("rocket")
        );
        assert_eq!(shown("http://127.0.0.1:8699/"), None);
        assert_eq!(shown("http://127.0.0.1:8699/b/rocket/api/state"), None);
        assert_eq!(shown("about:blank"), None);
    }

    #[test]
    fn a_window_label_holds_the_repo_name() {
        assert_eq!(label("rocket"), "repo-rocket");
        assert_eq!(label("rocket").strip_prefix(REPO_WINDOW), Some("rocket"));
    }
}
