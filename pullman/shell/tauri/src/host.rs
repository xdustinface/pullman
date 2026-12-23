//! One app for every repo. It runs the host in-process, shows it in the main window, and opens
//! a window per repo when the page asks for one. The main window keeps each repo's page it
//! showed loaded, hidden while another one shows, so switching back is instant.

use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, OnceLock, mpsc};
use std::time::{Duration, Instant};

use pullman_host::{APP_PARAM, Claim, Closer, TOKEN_PARAM, claim};
use tauri::ipc::CapabilityBuilder;
use tauri::{AppHandle, Manager, Url, Webview, Window, WindowEvent};

#[cfg(target_os = "macos")]
use crate::macos;
use crate::{WINDOW, add_page, build_window, fatal, with_app_key};

/// The label of a repo's own window is this followed by the repo's name.
const REPO_WINDOW: &str = "repo-";

/// How long a new page may take to draw its board.
const BOARD_WAIT: Duration = Duration::from_secs(5);

/// How long the page may take to answer one check of whether its board is drawn.
const BOARD_CALL: Duration = Duration::from_millis(100);

/// The pause between two of those checks.
const BOARD_POLL: Duration = Duration::from_millis(40);

/// How long a discarded main window may take to go.
const DESTROY_WAIT: Duration = Duration::from_secs(2);

/// The commands the host's pages may call, as `build.rs` declares them.
const COMMANDS: [&str; 4] = [
    "allow-pop-out",
    "allow-select-repo",
    "allow-show-repo",
    "allow-popped-repos",
];

/// The host's URL with its token, set once the host answers.
#[derive(Default)]
pub(crate) struct HostUrl(OnceLock<Url>);

/// What ends the host's background work, held while this app serves the host.
#[derive(Default)]
pub(crate) struct Closing(Mutex<Option<Closer>>);

impl Closing {
    fn hold(&self, closer: Closer) {
        *self.0.lock().unwrap() = Some(closer);
    }

    /// Ends a sign-in still waiting, so no CLI and no half-added folder outlives the app.
    /// Blocks for a few seconds at most, and does nothing the second time.
    pub(crate) fn close(&self) {
        let closer = self.0.lock().unwrap().take();
        if let Some(closer) = closer {
            closer.close();
        }
    }
}

/// The repo pages the main window holds beside its own.
#[derive(Default)]
pub(crate) struct Pages {
    /// How many were added, which numbers their labels.
    added: AtomicUsize,
    /// All pages, including pinned windows, choose for the same main window.
    switches: Mutex<Switches>,
    /// The label of the page the main window shows, or none for its own.
    shown: Mutex<Option<String>>,
}

/// Claims the host and serves it on the app's runtime, or shows the host that already runs.
pub(crate) fn start(app: &AppHandle, python: String, home: Option<std::path::PathBuf>) {
    let app = app.clone();
    tauri::async_runtime::spawn(async move {
        let shown = match claim(None, python, home).await {
            Ok(Claim::Serving(started)) => match show(&app, &started.url) {
                Ok(()) => {
                    app.state::<Closing>().hold(started.closer());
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
    let url = Url::parse(url).map(with_app_key).map_err(|_| {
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
    main_page(app)?.navigate(url).map_err(|e| e.to_string())
}

/// Opens repo `name` in a window of its own, or brings that window forward on view `hash`.
/// A page sets `keep_pick` once a stopped repo runs. It cancelled the matching pick before
/// the start, so a pick still pending is newer.
#[tauri::command]
pub(crate) fn pop_out(
    app: AppHandle,
    name: String,
    hash: String,
    selection: Option<usize>,
    keep_pick: Option<bool>,
) -> Result<(), String> {
    let url = repo_url(host_url(&app)?, &name, &hash, true)?;
    // Run on the UI thread alongside commit_switch. A redirected tab click
    // must still own its selection. A direct pop only replaces a matching tab.
    {
        let state = app.state::<Pages>();
        let mut switches = state.switches.lock().unwrap();
        if !switches.pop_out(&name, selection, keep_pick.unwrap_or(false)) {
            return Ok(());
        }
    }
    match app.get_webview_window(&label(&name)) {
        Some(window) => {
            open_view(window.as_ref(), &hash)?;
            bring_forward(&window.as_ref().window()).map_err(|e| e.to_string())
        }
        None => build_window(&app, &label(&name), &name, url, true)
            .map(|_| ())
            .map_err(|e| e.to_string()),
    }
}

/// Wait for the board to draw, not just for the HTML to load. A page from an older
/// board can still signal its first render by hiding the launch screen. Bound the
/// wait so a slow board can show its own message and controls. A page the host answers
/// with an error has no tabs to leave it by, so its reason is returned instead.
fn wait_for_board(page: Webview, selection: usize, name: &str) -> Result<(), String> {
    let until = Instant::now() + BOARD_WAIT;
    let mut loaded = false;
    while Instant::now() < until {
        if !page.state::<Pages>().wanted(selection, name) {
            return Ok(());
        }
        let (tx, rx) = mpsc::channel();
        page.eval_with_callback(include_str!("board-ready.js"), move |value| {
            let _ = tx.send(value);
        })
        .map_err(|e| e.to_string())?;
        match rx
            .recv_timeout(BOARD_CALL.min(until.saturating_duration_since(Instant::now())))
            .as_deref()
        {
            Ok("true") => return Ok(()),
            Ok("false") => loaded = true,
            Ok(answer) => {
                if let Ok(why) = serde_json::from_str::<String>(answer) {
                    return Err(why);
                }
            }
            Err(_) => (),
        }
        std::thread::sleep(BOARD_POLL);
    }
    if loaded {
        Ok(())
    } else {
        Err("the board page did not load".into())
    }
}

/// Reserve the main window before any wait, even starting a stopped board.
/// Selecting the current tab also advances the counter, cancelling a pending visit.
/// A `cancel` with a `selection` spares a newer pick of the same repo.
#[tauri::command]
pub(crate) fn select_repo(
    app: AppHandle,
    name: Option<String>,
    cancel: Option<String>,
    selection: Option<usize>,
) -> Result<usize, String> {
    if name.as_deref().is_some_and(|name| !board_name(name)) {
        return Err("invalid board name".into());
    }
    let state = app.state::<Pages>();
    let mut switches = state.switches.lock().unwrap();
    if let Some(target) = cancel {
        switches.cancel_target(&target, selection);
        return Ok(switches.selection);
    }
    Ok(switches.select(name))
}

/// There is room for one load and just its latest successor. Dropping the
/// previous sender releases a superseded IPC call without waiting for the load.
#[derive(Default)]
struct Switches {
    selection: usize,
    target: Option<String>,
    claimed: bool,
    active: bool,
    next: Option<tauri::async_runtime::Sender<()>>,
}

impl Switches {
    fn select(&mut self, name: Option<String>) -> usize {
        self.next = None;
        self.selection += 1;
        self.target = name;
        self.claimed = false;
        self.selection
    }

    fn cancel_target(&mut self, name: &str, selection: Option<usize>) {
        if self.target.as_deref() == Some(name) && selection.is_none_or(|id| id == self.selection) {
            self.select(None);
        }
    }

    fn claim(&mut self, selection: usize, name: &str) -> bool {
        if self.claimed || self.selection != selection || self.target.as_deref() != Some(name) {
            return false;
        }
        self.claimed = true;
        true
    }

    /// Whether the load of `name` for `selection` may still be shown. A newer pick of the
    /// same repo keeps it, and then opens its own view on the loaded page.
    fn wanted(&self, selection: usize, name: &str) -> bool {
        self.selection == selection || self.target.as_deref() == Some(name)
    }

    /// Whether `name` may open in its own window, which a stale `selection` may not.
    fn pop_out(&mut self, name: &str, selection: Option<usize>, keep_pick: bool) -> bool {
        if selection.is_some_and(|id| !self.claim(id, name)) {
            return false;
        }
        if !keep_pick {
            self.cancel_target(name, None);
        }
        true
    }
}

struct Switch<'a>(&'a Pages);

impl Drop for Switch<'_> {
    fn drop(&mut self) {
        let mut switches = self.0.switches.lock().unwrap();
        switches.active = switches
            .next
            .take()
            .is_some_and(|tx| tx.try_send(()).is_ok());
    }
}

impl Pages {
    fn current(&self, selection: usize) -> bool {
        self.switches.lock().unwrap().selection == selection
    }

    fn wanted(&self, selection: usize, name: &str) -> bool {
        self.switches.lock().unwrap().wanted(selection, name)
    }

    async fn admit(&self, name: &str, selection: Option<usize>) -> Option<(Switch<'_>, usize)> {
        let (mut wait, selection) = {
            let mut switches = self.switches.lock().unwrap();
            let selection = selection.unwrap_or_else(|| switches.select(Some(name.to_string())));
            if !switches.claim(selection, name) {
                return None;
            }
            if !switches.active {
                switches.active = true;
                return Some((Switch(self), selection));
            }
            let (tx, rx) = tauri::async_runtime::channel(1);
            switches.next = Some(tx);
            (rx, selection)
        };
        wait.recv().await?;
        let guard = Switch(self);
        self.current(selection).then_some((guard, selection))
    }
}

/// Claim the caller's selection or reserve one if none was supplied.
/// Both paths share one cancellable first load.
#[tauri::command]
pub(crate) async fn show_repo(
    app: AppHandle,
    name: String,
    hash: String,
    selection: Option<usize>,
) -> Result<(), String> {
    let state = app.state::<Pages>();
    validate_view(&name, &hash)?;
    let Some((_guard, selection)) = state.admit(&name, selection).await else {
        return Ok(());
    };
    let mut url = repo_url(host_url(&app)?, &name, &hash, false)?;
    let main = app.get_window(WINDOW);
    let existing = main.as_ref().and_then(|window| {
        window
            .webviews()
            .into_iter()
            .find(|page| page.url().ok().as_ref().and_then(shown_repo) == Some(name.as_str()))
    });
    let all = main
        .as_ref()
        .and_then(shown_page)
        .and_then(|page| page.url().ok())
        .is_some_and(|url| needs_all(&url));
    let fresh = existing.is_none();
    let page = match (existing, main) {
        (Some(page), _) => page,
        (None, None) => {
            // A pinned window outlived the main one. Load the real destination
            // as its first page and reveal the window only on a successful switch.
            *state.shown.lock().unwrap() = None;
            build_window(&app, WINDOW, "", url, false)
                .map(|window| window.as_ref().clone())
                .map_err(|e| e.to_string())?
        }
        (None, Some(window)) => {
            if all {
                url.query_pairs_mut().append_pair("needs", "all");
            }
            let n = state.added.fetch_add(1, Ordering::Relaxed);
            let page =
                add_page(&window, &format!("{WINDOW}-{n}"), url).map_err(|e| e.to_string())?;
            // The newly inserted child is above the current page, even offscreen.
            // Keep WebKit's file drops on the visible board until commit.
            #[cfg(target_os = "macos")]
            if let Some(current) = shown_page(&window)
                && let Err(err) = macos::raise(&current)
            {
                let _ = page.close();
                return Err(err.to_string());
            }
            page
        }
    };
    if fresh {
        let loading = page.clone();
        let repo = name.clone();
        let result =
            tauri::async_runtime::spawn_blocking(move || wait_for_board(loading, selection, &repo))
                .await
                .map_err(|e| e.to_string())
                .and_then(|result| result);
        if let Err(err) = result {
            discard(&page).await;
            return if state.current(selection) {
                Err(err)
            } else {
                Ok(())
            };
        }
    }
    let window = page.window();
    // Run the selection check, visibility changes and bookkeeping in one UI
    // turn. Keep the switch permit until that turn has actually finished.
    let (tx, mut rx) = tauri::async_runtime::channel(1);
    let target = page.clone();
    let result = window.run_on_main_thread(move || {
        let _ = tx.try_send(commit_switch(target, selection, &name, &hash, fresh));
    });
    let result = match result {
        Ok(()) => rx
            .recv()
            .await
            .unwrap_or_else(|| Err("the window closed".into())),
        Err(e) => Err(e.to_string()),
    };
    if fresh && !matches!(result, Ok(true)) {
        discard(&page).await;
    }
    result.map(|_| ())
}

/// Drops a page that was never shown. `destroy` only queues the removal of a window, so
/// this waits for it. Otherwise the next pick could load into the dying window.
async fn discard(page: &Webview) {
    if page.label() != WINDOW {
        let _ = page.close();
        return;
    }
    let window = page.window();
    let (tx, rx) = mpsc::channel();
    window.on_window_event(move |event| {
        if matches!(event, WindowEvent::Destroyed) {
            let _ = tx.send(());
        }
    });
    if window.destroy().is_ok() {
        let _ = tauri::async_runtime::spawn_blocking(move || rx.recv_timeout(DESTROY_WAIT)).await;
    }
}

/// Returns false when another repo was picked while this one loaded.
fn commit_switch(
    page: Webview,
    selection: usize,
    name: &str,
    hash: &str,
    fresh: bool,
) -> Result<bool, String> {
    let window = page.window();
    let state = page.state::<Pages>();
    if !state.wanted(selection, name) {
        return Ok(false);
    }
    // The initial URL is only a hint. The visible board can change scope
    // while a pinned window is waiting for its destination to load.
    let current = shown_page(&window);
    let all = current
        .as_ref()
        .and_then(|view| view.url().ok())
        .is_some_and(|url| needs_all(&url));
    let previous = current.filter(|other| other.label() != page.label());
    let scope = if all { "all" } else { "this" };
    page.eval(format!("{}('{scope}')", include_str!("needs-scope.js")))
        .map_err(|e| e.to_string())?;
    // Fresh pages restore from the initial URL, including older boards whose
    // startup continuation can finish before the first successful snapshot.
    if !fresh {
        open_view(&page, hash)?;
    }
    let present = || -> tauri::Result<()> {
        #[cfg(target_os = "macos")]
        macos::raise(&page)?;
        if fresh && page.label() != WINDOW {
            page.set_position(tauri::PhysicalPosition::new(0, 0))?;
        }
        // Show first so the window never displays an empty frame.
        page.show()?;
        if let Some(other) = &previous {
            other.hide()?;
        }
        if fresh && page.label() == WINDOW {
            window.show()?;
        }
        page.set_focus()?;
        bring_forward(&window)
    };
    if let Err(err) = present() {
        if let Some(other) = previous {
            let _ = other.show();
            #[cfg(target_os = "macos")]
            let _ = macos::raise(&other);
            let _ = page.hide();
            let _ = other.set_focus();
        }
        return Err(err.to_string());
    }
    *state.shown.lock().unwrap() = Some(page.label().to_string());
    Ok(true)
}

/// The page `window` shows: in the main window the repo the bar last chose, else its own.
pub(crate) fn shown_page(window: &Window) -> Option<Webview> {
    let shown = window
        .app_handle()
        .state::<Pages>()
        .shown
        .lock()
        .unwrap()
        .clone();
    let pages = window.webviews();
    let find = |label: Option<&str>| {
        pages
            .iter()
            .find(|page| label == Some(page.label()))
            .cloned()
    };
    find(shown.as_deref()).or_else(|| find(Some(window.label())))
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

/// The main window's own page, with the window opened again if it was closed while a repo's
/// window stayed. Found as a page, since tauri stops calling a window holding several pages a
/// webview window.
fn main_page(app: &AppHandle) -> Result<Webview, String> {
    match app.get_webview(WINDOW) {
        Some(page) => Ok(page),
        None => {
            let blank = Url::parse("about:blank").expect("a valid URL");
            build_window(app, WINDOW, "", blank, true)
                .map(|window| window.as_ref().clone())
                .map_err(|e| e.to_string())
        }
    }
}

/// Tells `page`, given a view, to show it without a reload.
fn open_view(page: &Webview, hash: &str) -> Result<(), String> {
    if hash.is_empty() {
        return Ok(());
    }
    // `repo_url` already checked `hash`, which holds no quote or backslash.
    // Older pages restore from the address during boot.
    page.eval(format!(
        "if (typeof requestRepoView === 'function') requestRepoView('{hash}');
         else if (document.getElementById('boot')?.hidden) openViewForHash('{hash}');
         else location.hash = '{hash}'"
    ))
    .map_err(|e| e.to_string())
}

fn bring_forward(window: &Window) -> tauri::Result<()> {
    let _ = window.unminimize();
    window.set_focus()
}

fn label(name: &str) -> String {
    format!("{REPO_WINDOW}{name}")
}

/// The page of repo `name` on the host at `host`, carrying the host's token and the app's key so
/// a window with a cookie store of its own is let in. Only a board's name and a view's hash are
/// taken, so the URL never leaves the host.
fn repo_url(host: &Url, name: &str, hash: &str, pinned: bool) -> Result<Url, String> {
    validate_view(name, hash)?;
    let mut url = host.clone();
    url.set_path(&format!("/b/{name}/"));
    url.query_pairs_mut().clear();
    if pinned {
        url.query_pairs_mut().append_pair("window", "pinned");
    }
    for param in [TOKEN_PARAM, APP_PARAM] {
        if let Some((_, value)) = host.query_pairs().find(|(key, _)| key == param) {
            url.query_pairs_mut().append_pair(param, &value);
        }
    }
    url.set_fragment(Some(hash).filter(|h| !h.is_empty()));
    Ok(url)
}

fn validate_view(name: &str, hash: &str) -> Result<(), String> {
    if !board_name(name) {
        return Err("invalid board name".into());
    }
    // Leave room for a long session label while bounding each pending request.
    if hash.len() > 1024
        || !hash
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || "_.=/-".contains(c))
    {
        return Err("invalid view of the board".into());
    }
    Ok(())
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

/// Whether the page at `url` lists every repo's asks under Needs you, which it notes there.
fn needs_all(url: &Url) -> bool {
    url.query_pairs()
        .any(|(key, value)| key == "needs" && value == "all")
}

#[cfg(test)]
mod tests {
    use std::env;
    use std::fs;
    use std::io::{Read, Write};
    use std::net::TcpStream;
    use std::os::unix::fs::PermissionsExt;
    use std::path::Path;
    use std::process;
    use std::thread;
    use std::time::{Duration, Instant};

    use super::*;

    /// A sign-in that waits for a code until it is killed. It notes its pid.
    const CLAUDE: &str = r#"#!/bin/sh
[ "$1 $2" = "auth login" ] || exit 0
echo $$ > "$HOME/pid"
echo "https://claude.example/code"
read -r code
"#;

    /// Longer than `Closer::close` may take, with room for a heavily loaded machine.
    const PATIENCE: Duration = Duration::from_secs(60);

    fn until(mut done: impl FnMut() -> bool) -> bool {
        let gave_up = Instant::now() + PATIENCE;
        while !done() {
            if Instant::now() > gave_up {
                return false;
            }
            thread::sleep(Duration::from_millis(20));
        }
        true
    }

    /// Posts an account action to the host at `url` as its page does, and returns the answer.
    fn post(url: &Url, body: &str) -> String {
        let at = format!("127.0.0.1:{}", url.port().unwrap());
        let token = url.query_pairs().find(|(k, _)| k == TOKEN_PARAM).unwrap().1;
        let mut stream = TcpStream::connect(&at).unwrap();
        write!(
            stream,
            "POST /host/api/accounts HTTP/1.1\r\nHost: {at}\r\nOrigin: http://{at}\r\n\
             X-Board-Token: {token}\r\nContent-Type: application/json\r\n\
             Content-Length: {}\r\nConnection: close\r\n\r\n{body}",
            body.len()
        )
        .unwrap();
        let mut answer = String::new();
        stream.read_to_string(&mut answer).unwrap();
        answer
    }

    fn folders(accounts: &Path) -> usize {
        fs::read_dir(accounts).map_or(0, Iterator::count)
    }

    #[test]
    fn closing_the_app_ends_a_waiting_sign_in_and_its_half_added_folder() {
        let home = env::temp_dir().join(format!("pullman-shell-close-{}", process::id()));
        let _ = fs::remove_dir_all(&home);
        fs::create_dir_all(home.join("bin")).unwrap();
        let claude = home.join("bin/claude");
        fs::write(&claude, CLAUDE).unwrap();
        fs::set_permissions(&claude, fs::Permissions::from_mode(0o755)).unwrap();
        // SAFETY: no other test of this crate reads or writes the environment.
        unsafe {
            env::set_var("HOME", &home);
            env::set_var("PULLMAN_STATE_ROOT", home.join("state"));
            env::set_var("TMPDIR", &home);
            env::set_var(
                "PATH",
                format!("{}:/bin:/usr/bin", home.join("bin").display()),
            );
        }
        let claimed = tauri::async_runtime::block_on(claim(Some(0), "python3".to_string(), None));
        let Ok(Claim::Serving(started)) = claimed else {
            panic!("the host did not start");
        };
        let url = Url::parse(&started.url).unwrap();
        let closing = Closing::default();
        closing.hold(started.closer());
        tauri::async_runtime::spawn(started.serve());

        let add = r#"{"op": "add", "provider": "claude"}"#;
        assert!(post(&url, add).contains("finish signing in to Claude"));
        let accounts = home.join(".local/share/pullman/accounts/claude");
        let mut pid = None;
        assert!(until(|| {
            pid = fs::read_to_string(home.join("pid"))
                .ok()
                .and_then(|p| p.trim().parse::<i32>().ok());
            pid.is_some()
        }));
        assert_eq!(folders(&accounts), 1);

        let asked = Instant::now();
        closing.close();
        let took = asked.elapsed();
        assert!(took < PATIENCE, "the quit hung for {took:?}");
        // Gone by the time it returns, unless a loaded machine used up the time it waits.
        assert!(folders(&accounts) == 0 || took >= Duration::from_secs(5));
        assert!(until(|| folders(&accounts) == 0), "its folder was left");
        // SAFETY: signal 0 only asks whether the process exists.
        assert!(until(|| unsafe { libc::kill(pid.unwrap(), 0) } != 0));

        // The page is still served while the app quits, and must not start another.
        assert!(post(&url, add).contains("the host is stopping"));
        assert_eq!(folders(&accounts), 0);
        closing.close();
        fs::remove_dir_all(&home).unwrap();
    }

    #[test]
    fn only_the_last_selection_can_take_the_main_window() {
        let mut switches = Switches::default();
        let pinned = switches.select(Some("a".into()));
        let main = switches.select(Some("b".into()));
        assert!(!switches.claim(pinned, "a"));
        assert!(!switches.claim(main, "wrong"));
        assert!(switches.claim(main, "b"));
        assert!(!switches.claim(main, "b"));
        switches.select(None);
        assert!(!switches.claim(main, "b"));
        assert!(validate_view("a", &"x".repeat(1025)).is_err());
    }

    #[test]
    fn a_repeat_pick_keeps_the_load_already_running() {
        let mut switches = Switches::default();
        let first = switches.select(Some("a".into()));
        assert!(switches.claim(first, "a"));
        let again = switches.select(Some("a".into()));
        assert!(switches.wanted(first, "a"));
        assert!(switches.claim(again, "a"));
        switches.select(Some("b".into()));
        assert!(!switches.wanted(first, "a"));
        assert!(!switches.wanted(again, "a"));
        let back = switches.select(Some("a".into()));
        switches.cancel_target("a", Some(back));
        assert!(!switches.wanted(back, "a"));
    }

    #[test]
    fn a_pop_out_cancels_only_a_matching_tab() {
        let mut switches = Switches::default();
        let ticket = switches.select(Some("rocket".into()));
        assert!(switches.pop_out("other", None, false));
        assert!(switches.pop_out("rocket", None, true));
        assert!(switches.claim(ticket, "rocket"));
        assert!(!switches.pop_out("rocket", Some(ticket), false));
        assert_eq!(switches.selection, ticket);
        assert!(switches.pop_out("rocket", None, false));
        assert_ne!(switches.selection, ticket);
        let newer = switches.select(Some("newer".into()));
        assert!(!switches.claim(ticket, "rocket"));
        assert!(switches.claim(newer, "newer"));
        let again = switches.select(Some("newer".into()));
        switches.cancel_target("newer", Some(newer));
        assert_eq!(switches.selection, again);
        switches.cancel_target("newer", Some(again));
        assert_ne!(switches.selection, again);
    }

    #[test]
    fn a_later_pick_replaces_the_only_waiter() {
        use std::task::{Context, Poll, Waker};
        let pages = Pages::default();
        let mut cx = Context::from_waker(Waker::noop());
        let mut first = std::pin::pin!(pages.admit("a", None));
        let Poll::Ready(Some((guard, _))) = first.as_mut().poll(&mut cx) else {
            panic!("first choice should start immediately");
        };
        let mut second = std::pin::pin!(pages.admit("b", None));
        let mut third = std::pin::pin!(pages.admit("c", None));
        assert!(second.as_mut().poll(&mut cx).is_pending());
        assert!(third.as_mut().poll(&mut cx).is_pending());
        assert!(matches!(second.as_mut().poll(&mut cx), Poll::Ready(None)));
        drop(guard);
        assert!(matches!(third.as_mut().poll(&mut cx), Poll::Ready(Some(_))));
        assert!(!pages.switches.lock().unwrap().active);
    }

    fn host() -> Url {
        Url::parse("http://127.0.0.1:8699/?t=tok&app=key").unwrap()
    }

    #[test]
    fn a_repo_url_stays_on_the_host_and_carries_its_token_and_the_apps_key() {
        let url = |name, hash, pinned| repo_url(&host(), name, hash, pinned).map(String::from);
        assert_eq!(
            url("rocket", "", true).unwrap(),
            "http://127.0.0.1:8699/b/rocket/?window=pinned&t=tok&app=key"
        );
        assert_eq!(
            url("rocket", "pr=12/files", false).unwrap(),
            "http://127.0.0.1:8699/b/rocket/?t=tok&app=key#pr=12/files"
        );
        assert_eq!(
            url("my-repo2", "work=fix-1.2", true).unwrap(),
            "http://127.0.0.1:8699/b/my-repo2/?window=pinned&t=tok&app=key#work=fix-1.2"
        );
        let keyless = Url::parse("http://127.0.0.1:8699/?t=tok").unwrap();
        assert_eq!(
            String::from(repo_url(&keyless, "rocket", "", false).unwrap()),
            "http://127.0.0.1:8699/b/rocket/?t=tok"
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
    fn a_page_address_says_whether_needs_you_lists_every_repo() {
        let all = |u: &str| needs_all(&Url::parse(u).unwrap());
        assert!(all("http://127.0.0.1:8699/b/rocket/?needs=all#pr=1"));
        assert!(!all("http://127.0.0.1:8699/b/rocket/?needs=this"));
        assert!(!all("http://127.0.0.1:8699/b/rocket/#needs=all"));
        assert!(!all("about:blank"));
    }

    #[test]
    fn a_window_label_holds_the_repo_name() {
        assert_eq!(label("rocket"), "repo-rocket");
        assert_eq!(label("rocket").strip_prefix(REPO_WINDOW), Some("rocket"));
    }
}
