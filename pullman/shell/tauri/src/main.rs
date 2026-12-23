//! The ops board as a desktop app rather than a browser tab.
//!
//! The board itself is untouched: this spawns `python3 <pullman clone>` in the
//! project's checkout, as running it by hand does, and shows the page it serves.
//! The server lives exactly as long as the app. A host build instead runs one
//! host for every repo in-process, see `host`.

#[cfg(feature = "distribution")]
mod distribution;
mod host;
#[cfg(target_os = "macos")]
mod macos;
#[cfg(feature = "distribution")]
mod updates;

use std::env;
use std::io::{self, Read, Write};
use std::process::{Child, ChildStderr, Command, ExitStatus, Stdio};
use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::thread;
use std::time::{Duration, Instant};

use pullman_host::APP_PARAM;
use signal_hook::consts::{SIGINT, SIGTERM};
use signal_hook::iterator::Signals;
#[cfg(target_os = "macos")]
use tauri::TitleBarStyle;
use tauri::ipc::CapabilityBuilder;
#[cfg(target_os = "macos")]
use tauri::utils::config::LogicalPosition;
use tauri::utils::config::WindowConfig;
use tauri::webview::{NewWindowResponse, WebviewBuilder};
use tauri::{
    AppHandle, Manager, PhysicalPosition, RunEvent, Url, Webview, WebviewUrl, WebviewWindow,
    WebviewWindowBuilder, Window, WindowEvent, Wry,
};
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
use tauri_plugin_opener::OpenerExt;

pub(crate) const WINDOW: &str = "main";

/// The schemes a link may be handed to the system for. Links come from terminal
/// transcripts, and an unknown scheme makes macOS show an error dialog for text
/// that was never a link, so anything else is dropped.
const LINK_SCHEMES: [&str; 4] = ["http", "https", "mailto", "file"];

/// How much of the server's stderr is kept to explain its death once it is up.
const TAIL: usize = 8 * 1024;

#[cfg(not(feature = "distribution"))]
const NOT_CONFIGURED: &str = "This build is missing its repo root, its Pullman clone or its Python \
    interpreter. Rebuild it with `pullman/shell/tauri/build.sh <repo>`.";
#[cfg(not(feature = "distribution"))]
const HOST_NOT_CONFIGURED: &str = "This build is missing its Python interpreter. Rebuild it with \
    `pullman app build --host`.";

/// Where the macOS window buttons sit in a host build, centred in the page's system bar.
#[cfg(target_os = "macos")]
const SYSBAR_BUTTONS: LogicalPosition = LogicalPosition { x: 16.0, y: 21.0 };

/// What `build.sh` bakes in at compile time. A double-clicked app gets no
/// arguments, no useful working directory and launchd's bare `PATH`, which hides
/// a modern Python and the `zmx`, `gh` and `just` the board shells out to.
#[cfg(not(feature = "distribution"))]
struct Baked {
    repo_root: &'static str,
    home: &'static str,
    python: &'static str,
    path: Option<&'static str>,
}

#[cfg(not(feature = "distribution"))]
fn baked() -> Option<Baked> {
    Some(Baked {
        repo_root: set(option_env!("PULLMAN_SHELL_REPO_ROOT"))?,
        home: set(option_env!("PULLMAN_SHELL_HOME"))?,
        python: set(option_env!("PULLMAN_SHELL_PYTHON"))?,
        path: set(option_env!("PULLMAN_SHELL_PATH")),
    })
}

fn set(value: Option<&'static str>) -> Option<&'static str> {
    value.filter(|v| !v.is_empty())
}

/// Whether this is the one app for every repo, which runs the host rather than one board.
fn host_build() -> bool {
    cfg!(feature = "distribution") || option_env!("PULLMAN_SHELL_HOST") == Some("1")
}

/// The board server child process, owned by this app.
#[derive(Default)]
struct Server {
    child: Mutex<Option<Child>>,
    stopping: AtomicBool,
}

impl Server {
    /// Starts the board on port 0, so it never collides with a board started by
    /// hand, and reports the port it bound on stderr.
    ///
    /// The child's stdin is a pipe this app holds and never writes to. When the
    /// app dies in a way no quit path sees, such as `SIGKILL` or a crash, the
    /// kernel closes it, and `--exit-with-parent` makes the server stop on that
    /// end-of-file instead of keeping its port and state directory.
    #[cfg(not(feature = "distribution"))]
    fn start(&self, app: &AppHandle) -> Result<(), String> {
        let baked = baked().ok_or(NOT_CONFIGURED)?;
        // The interpreter runs directly rather than through `env`, so the pid
        // held here is the server's own and a signal reaches it.
        let mut command = Command::new(baked.python);
        command.arg(baked.home).current_dir(baked.repo_root);
        if let Some(path) = baked.path {
            command.env("PATH", path);
        }
        self.launch(app, command)
    }

    fn launch(&self, app: &AppHandle, mut command: Command) -> Result<(), String> {
        let mut child = command
            .args(["--no-open", "--port", "0", "--exit-with-parent"])
            .stdin(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()
            .map_err(|err| {
                format!(
                    "{} could not be started: {err}",
                    command.get_program().to_string_lossy()
                )
            })?;
        let stderr = child.stderr.take().expect("stderr is piped");
        *self.child.lock().unwrap() = Some(child);
        let app = app.clone();
        thread::spawn(move || watch(app, stderr));
        Ok(())
    }

    /// Stops the board: `SIGTERM` first, so it closes its socket, then `SIGKILL`
    /// if it has not gone within three seconds.
    fn stop(&self) {
        self.stopping.store(true, Ordering::SeqCst);
        let Some(mut child) = self.child.lock().unwrap().take() else {
            return;
        };
        // A server that died on its own was already reaped by `exit_status`, and
        // its pid may since belong to another process.
        if let Ok(None) = child.try_wait()
            && let Ok(pid) = libc::pid_t::try_from(child.id())
        {
            // SAFETY: `try_wait` saw it running, so it is our own unreaped child.
            unsafe { libc::kill(pid, libc::SIGTERM) };
        }
        if wait_until_exit(&mut child, Duration::from_secs(3)).is_none() {
            let _ = child.kill();
            let _ = child.wait();
        }
    }

    /// How the server ended, for a report once its stderr has closed.
    fn exit_status(&self) -> String {
        match self.child.lock().unwrap().as_mut() {
            Some(child) => match wait_until_exit(child, Duration::from_secs(1)) {
                Some(status) => status.to_string(),
                None => "its output closed".to_string(),
            },
            None => "an unknown status".to_string(),
        }
    }
}

fn wait_until_exit(child: &mut Child, limit: Duration) -> Option<ExitStatus> {
    let deadline = Instant::now() + limit;
    loop {
        if let Ok(Some(status)) = child.try_wait() {
            return Some(status);
        }
        if Instant::now() >= deadline {
            return None;
        }
        thread::sleep(Duration::from_millis(50));
    }
}

/// Reads the server's stderr until the board URL appears, opens it, and keeps
/// draining for good. An unread pipe fills at 64 KB and the write that fills it
/// blocks, which would wedge the server. The output is forwarded to this
/// process's stderr so a developer can still read it.
fn watch(app: AppHandle, mut stderr: ChildStderr) {
    let mut seen = Vec::new();
    let mut announced = false;
    let mut buf = [0u8; 8192];
    loop {
        let n = match stderr.read(&mut buf) {
            Ok(0) | Err(_) => break,
            Ok(n) => n,
        };
        let _ = io::stderr().write_all(&buf[..n]);
        seen.extend_from_slice(&buf[..n]);
        if announced {
            if seen.len() > TAIL {
                seen.drain(..seen.len() - TAIL);
            }
            continue;
        }
        if let Some(url) = first_loopback_url(&String::from_utf8_lossy(&seen)) {
            announced = true;
            seen.clear();
            if let Err(err) = show_board(&app, url) {
                fatal(&app, "The board could not start", &err.to_string());
            }
        }
    }

    let server = app.state::<Server>();
    if server.stopping.load(Ordering::SeqCst) {
        return;
    }
    let status = server.exit_status();
    let output = String::from_utf8_lossy(&seen);
    let message = format!(
        "The board server exited with {status}.\n\n{}",
        output.trim()
    );
    let title = if announced {
        "The board stopped"
    } else {
        "The board could not start"
    };
    fatal(&app, title, &message);
}

/// The URL in `pullman: <name> on http://127.0.0.1:<port>/?…`, once its line is
/// complete, so a URL split across two reads is never opened half-read.
fn first_loopback_url(text: &str) -> Option<Url> {
    let start = text.find("http://127.0.0.1:")?;
    let rest = &text[start..];
    let end = rest.find(char::is_whitespace)?;
    let url = Url::parse(&rest[..end]).ok()?;
    url.port().is_some().then_some(url)
}

/// Grants the board's own origin the one call the page makes, and loads it. The
/// port is only known now, so the grant is made at run time for that exact origin.
fn show_board(app: &AppHandle, url: Url) -> tauri::Result<()> {
    let url = with_app_key(url);
    app.add_capability(
        CapabilityBuilder::new("window-drag")
            .remote(url.origin().ascii_serialization())
            .window(WINDOW)
            .permission("core:window:allow-start-dragging"),
    )?;
    match app.get_webview_window(WINDOW) {
        Some(window) => window.navigate(url),
        None => Ok(()),
    }
}

/// Adds the app's key to `url`, which tells the server the page opens in this app. Without the
/// key the page still opens, unless the machine keeps it to the app.
pub(crate) fn with_app_key(mut url: Url) -> Url {
    match pullman_host::app_key() {
        Ok(key) => {
            url.query_pairs_mut().append_pair(APP_PARAM, &key);
        }
        Err(why) => {
            eprintln!("pullman: the app has no key, so a page kept to it will not open: {why}")
        }
    }
    url
}

pub(crate) fn fatal(app: &AppHandle, title: &str, message: &str) {
    let quit = app.clone();
    app.dialog()
        .message(message)
        .title(title)
        .kind(MessageDialogKind::Error)
        .buttons(MessageDialogButtons::OkCustom("Quit".to_string()))
        .show(move |_| quit.exit(1));
}

/// Whether a navigation stays in the window. The window has no address bar and
/// no history, so a page that left the board would leave no way back.
fn stays_in_window(url: &Url) -> bool {
    matches!(url.host_str(), Some("127.0.0.1" | "localhost")) || url.scheme() == "about"
}

fn hand_off(app: &AppHandle, url: &Url) {
    if LINK_SCHEMES.contains(&url.scheme()) {
        let _ = app.opener().open_url(url.as_str(), None::<&str>);
    }
}

/// Runs before the page's first paint, so its layout never jumps. `shell` tells
/// the page the window controls float over it, which only the macOS title bar
/// does. The `os-*` class names the platform.
fn page_script() -> String {
    let os = format!("os-{}", env::consts::OS);
    let classes = if cfg!(target_os = "macos") {
        format!("'shell', '{os}'")
    } else {
        format!("'{os}'")
    };
    let script = format!(
        "document.documentElement.classList.add({classes});\nwindow.__pullmanPrepareRepo = true;\n"
    );
    #[cfg(target_os = "macos")]
    let script = script + macos::QUIT_HOLD_SCRIPT;
    script + "\n" + include_str!("legacy-tabs.js")
}

/// Tells `page` whether its window is fullscreen, where no window controls float over it.
fn mark_fullscreen(page: &Webview) {
    if let Ok(full) = page.window().is_fullscreen() {
        let _ = page.eval(format!(
            "document.documentElement?.classList.toggle('fullscreen', {full})"
        ));
    }
}

/// The page shown in the window in front, which menu actions and the quit hold act on.
#[cfg(target_os = "macos")]
pub(crate) fn front_page(app: &AppHandle) -> Option<Webview> {
    let window = app
        .windows()
        .into_values()
        .find(|w| w.is_focused().unwrap_or(false))
        .or_else(|| app.get_window(WINDOW))?;
    host::shown_page(&window)
}

/// Gives a page's builder the script and the link handling every page shares. A macro, since
/// `WebviewWindowBuilder` and `WebviewBuilder` offer these calls without a common trait.
macro_rules! page_handlers {
    ($builder:expr, $app:expr) => {{
        let opener = $app.clone();
        let popups = $app.clone();
        $builder
            .initialization_script(page_script())
            .on_navigation(move |url| {
                stays_in_window(url) || {
                    hand_off(&opener, url);
                    false
                }
            })
            .on_new_window(move |url, _| {
                hand_off(&popups, &url);
                NewWindowResponse::Deny
            })
    }};
}

/// What every page of the app shares, for page `label` on `url`.
fn page_config(label: &str, url: Url) -> WindowConfig {
    WindowConfig {
        label: label.to_string(),
        url: WebviewUrl::External(url),
        // The board drives real work, so its page must not come back from a store
        // that outlives the server whose token authorised it.
        incognito: true,
        // The board is a deck of buttons glanced at while working elsewhere, so
        // the click that brings the window forward also presses what it hit.
        accept_first_mouse: true,
        // Tauri's own drop handler takes a dropped file before the page sees it,
        // and the page is what types the file's path.
        drag_drop_enabled: false,
        ..WindowConfig::default()
    }
}

/// Opens window `label` on `url`. A window of one repo carries `repo` in its title.
pub(crate) fn build_window<M: Manager<Wry>>(
    manager: &M,
    label: &str,
    repo: &str,
    url: Url,
    visible: bool,
) -> tauri::Result<WebviewWindow> {
    let name = &manager.package_info().name;
    let title = if repo.is_empty() {
        name.clone()
    } else {
        format!("{name} · {repo}")
    };
    let config = WindowConfig {
        title,
        visible,
        focus: visible,
        width: 1440.0,
        height: 900.0,
        ..page_config(label, url)
    };
    // The page runs the full height of the window and paints behind the title
    // bar, so the theme follows the page. The frame stays, keeping the traffic
    // lights and the drag region. A config places them on the window itself.
    #[cfg(target_os = "macos")]
    let config = WindowConfig {
        title_bar_style: TitleBarStyle::Overlay,
        hidden_title: true,
        traffic_light_position: host_build().then_some(SYSBAR_BUTTONS),
        ..config
    };
    let window = page_handlers!(
        WebviewWindowBuilder::from_config(manager, &config)?,
        manager.app_handle()
    )
    .build()?;
    // A page that is a child of its window takes keys only once it is the first responder.
    if visible {
        let _ = window.as_ref().set_focus();
    }
    Ok(window)
}

/// Load beside the visible area at the final size. Hiding a new webview outright can
/// suspend its first paint and the reads the board makes only while visible.
pub(crate) fn add_page(window: &Window, label: &str, url: Url) -> tauri::Result<Webview> {
    let page = page_handlers!(
        WebviewBuilder::from_config(&page_config(label, url)),
        window.app_handle()
    )
    .focused(false)
    .auto_resize();
    let size = window.inner_size()?;
    window.add_child(page, PhysicalPosition::new(size.width as i32, 0), size)
}

/// Routes `SIGTERM` and `SIGINT` through the normal quit, whose default action
/// would end the app without stopping the server. `SIGKILL` cannot be caught,
/// and the stdin pipe covers it.
fn trap_termination_signals(app: AppHandle) -> io::Result<()> {
    let mut signals = Signals::new([SIGTERM, SIGINT])?;
    thread::spawn(move || {
        if signals.forever().next().is_some() {
            app.exit(0);
        }
    });
    Ok(())
}

fn main() {
    #[cfg(feature = "distribution")]
    distribution::tool_path().expect("the desktop tool path");
    // Opt-in at build time: WebKitGTK's DMA-BUF renderer leaves the window blank
    // on some NVIDIA drivers.
    #[cfg(target_os = "linux")]
    if option_env!("PULLMAN_SHELL_DISABLE_DMABUF") == Some("1")
        && env::var_os("WEBKIT_DISABLE_DMABUF_RENDERER").is_none()
    {
        // SAFETY: no other thread exists yet.
        unsafe { env::set_var("WEBKIT_DISABLE_DMABUF_RENDERER", "1") };
    }
    // The host starts boards itself, and they need the tools on the user's `PATH`.
    if host_build()
        && let Some(path) = set(option_env!("PULLMAN_SHELL_PATH"))
    {
        // SAFETY: no other thread exists yet.
        unsafe { env::set_var("PATH", path) };
    }

    let builder = tauri::Builder::default()
        .plugin({
            // Restoring visibility would reveal a replacement main window before
            // its first page has drawn. The host controls when to show it.
            use tauri_plugin_window_state::{Builder, StateFlags};
            let mut flags = StateFlags::all();
            if host_build() {
                flags.remove(StateFlags::VISIBLE);
            }
            Builder::default().with_state_flags(flags).build()
        })
        // The plugin's own link-click script calls `open_url` from the page, which
        // holds no grant for it. Links fall through to `on_new_window` instead.
        .plugin(
            tauri_plugin_opener::Builder::new()
                .open_js_links_on_click(false)
                .build(),
        )
        .plugin(tauri_plugin_dialog::init())
        // A page loaded while its window is already fullscreen sees no resize.
        .on_page_load(|page, _| mark_fullscreen(page))
        .on_window_event(|window, event| {
            // Entering and leaving fullscreen both end in a resize.
            if let WindowEvent::Resized(_) = event {
                window.webviews().iter().for_each(mark_fullscreen);
            }
        })
        .manage(Server::default())
        .manage(host::HostUrl::default())
        .manage(host::Closing::default())
        .manage(host::Pages::default())
        .invoke_handler(tauri::generate_handler![
            host::pop_out,
            host::select_repo,
            host::show_repo,
            host::popped_repos
        ]);
    #[cfg(feature = "distribution")]
    let builder = builder.plugin(tauri_plugin_updater::Builder::new().build());
    #[cfg(target_os = "macos")]
    let builder = builder
        .menu(macos::menu)
        .on_menu_event(macos::on_menu_event);
    builder
        .setup(|app| {
            let blank = Url::parse("about:blank").expect("a valid URL");
            build_window(app, WINDOW, "", blank, true)?;
            trap_termination_signals(app.handle().clone())?;
            #[cfg(target_os = "macos")]
            macos::watch_quit(app.handle().clone());
            #[cfg(target_os = "macos")]
            macos::stay_awake();
            #[cfg(feature = "distribution")]
            if let Err(err) = distribution::start(app.handle()) {
                fatal(app.handle(), "Pullman could not start", &err.to_string());
            }
            #[cfg(not(feature = "distribution"))]
            if host_build() {
                match set(option_env!("PULLMAN_SHELL_PYTHON")) {
                    Some(python) => host::start(app.handle(), python.into(), None),
                    None => fatal(app.handle(), "Pullman could not start", HOST_NOT_CONFIGURED),
                }
            } else if let Err(err) = app.state::<Server>().start(app.handle()) {
                fatal(app.handle(), "The board could not start", &err);
            }
            Ok(())
        })
        .build(tauri::generate_context!())
        .expect("the app could not be built")
        .run(|app, event| {
            // Every quit ends here: the menu, the ⌘Q hold, a signal, the last window and the system.
            if let RunEvent::Exit = event {
                app.state::<host::Closing>().close();
                app.state::<Server>().stop();
            }
        });
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_the_board_url_once_its_line_is_complete() {
        let line = "pullman: rocket on http://127.0.0.1:54321/?token=abc\n";
        let url = first_loopback_url(line).expect("a URL");
        assert_eq!(url.as_str(), "http://127.0.0.1:54321/?token=abc");
        assert_eq!(url.origin().ascii_serialization(), "http://127.0.0.1:54321");
        assert!(first_loopback_url("pullman: rocket on http://127.0.0.1:543").is_none());
        assert!(first_loopback_url("pullman: starting\n").is_none());
        assert!(first_loopback_url("see http://example.com:80/ \n").is_none());
    }

    #[test]
    fn only_the_board_stays_in_the_window() {
        let stays = |u: &str| stays_in_window(&Url::parse(u).unwrap());
        assert!(stays("http://127.0.0.1:8787/?token=x"));
        assert!(stays("http://localhost:8787/"));
        assert!(stays("about:blank"));
        assert!(!stays("https://github.com/xdustinface/pullman/pull/1"));
        assert!(!stays("file:///tmp/x"));
    }
}
