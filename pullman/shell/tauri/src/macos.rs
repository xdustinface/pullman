//! The menu bar and the held ⌘Q, which only macOS has.

use std::ffi::CString;
use std::mem;
use std::ptr::{self, NonNull};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use block2::RcBlock;
use objc2::MainThreadMarker;
use objc2::runtime::Sel;
use objc2_app_kit::{
    NSApplication, NSEvent, NSEventMask, NSEventModifierFlags, NSEventType, NSView,
    NSWindowOrderingMode,
};
use objc2_foundation::{NSActivityOptions, NSProcessInfo, NSString};
use tauri::menu::{Menu, MenuEvent, MenuItem, PredefinedMenuItem, Submenu};
use tauri::{AppHandle, Webview, Wry};

use crate::front_page;

/// Draws the strip that shows ⌘Q being held. Injected with the page script.
pub(crate) const QUIT_HOLD_SCRIPT: &str = include_str!("quit-hold.js");

const QUIT: &str = "quit";
const RELOAD: &str = "reload";

/// Long enough that a slip cannot reach it, short enough that meaning it is not
/// a chore. ⌘Q is one key from ⌘W, which is what makes the slip likely.
const REQUIRED: Duration = Duration::from_millis(900);
/// Under this the key was tapped rather than held, and the strip says so
/// instead of vanishing.
const TAP: Duration = Duration::from_millis(350);
const TICK: Duration = Duration::from_millis(16);

const Q_KEY_CODE: u16 = 12;
const COMBINED_SESSION_STATE: i32 = 0;
const COMMAND_FLAG: u64 = 1 << 20;

#[link(name = "CoreGraphics", kind = "framework")]
unsafe extern "C" {
    fn CGEventSourceKeyState(state: i32, key: u16) -> bool;
    fn CGEventSourceFlagsState(state: i32) -> u64;
}

/// The menu bar. Without an Edit menu the standard editing actions have nothing
/// bound to them, and ⌘C, ⌘V and ⌘Z stop working inside the page.
///
/// Items whose id is an AppKit action, such as `pasteAsPlainText:`, send it to
/// the first responder. There is no predefined item for them.
pub(crate) fn menu(app: &AppHandle) -> tauri::Result<Menu<Wry>> {
    let name = &app.package_info().name;
    let action = |id: &str, title: &str, accelerator: Option<&str>| {
        MenuItem::with_id(app, id, title, true, accelerator)
    };
    Menu::with_items(
        app,
        &[
            &Submenu::with_items(
                app,
                name,
                true,
                &[
                    &PredefinedMenuItem::hide(app, Some(&format!("Hide {name}")))?,
                    &PredefinedMenuItem::separator(app)?,
                    // No shortcut: a menu shortcut quits on key-down, and ⌘Q has
                    // to be held. Choosing the item is already deliberate.
                    &action(QUIT, &format!("Quit {name}"), None)?,
                ],
            )?,
            &Submenu::with_items(
                app,
                "Edit",
                true,
                &[
                    &PredefinedMenuItem::undo(app, None)?,
                    &PredefinedMenuItem::redo(app, None)?,
                    &PredefinedMenuItem::separator(app)?,
                    &PredefinedMenuItem::cut(app, None)?,
                    &PredefinedMenuItem::copy(app, None)?,
                    &PredefinedMenuItem::paste(app, None)?,
                    &action(
                        "pasteAsPlainText:",
                        "Paste and Match Style",
                        Some("Alt+Shift+Cmd+V"),
                    )?,
                    &action("delete:", "Delete", None)?,
                    &PredefinedMenuItem::select_all(app, None)?,
                ],
            )?,
            &Submenu::with_items(
                app,
                "View",
                true,
                &[
                    &action(RELOAD, "Reload", Some("Cmd+R"))?,
                    &action("toggleFullScreen:", "Enter Full Screen", Some("Cmd+F"))?,
                ],
            )?,
        ],
    )
}

pub(crate) fn on_menu_event(app: &AppHandle, event: MenuEvent) {
    match event.id().as_ref() {
        QUIT => app.exit(0),
        RELOAD => {
            if let Some(page) = front_page(app) {
                let _ = page.reload();
            }
        }
        action if action.ends_with(':') => send_action(action),
        _ => {}
    }
}

fn send_action(action: &str) {
    let (Some(mtm), Ok(name)) = (MainThreadMarker::new(), CString::new(action)) else {
        return;
    };
    // SAFETY: a nil target sends the action up the responder chain, and every
    // responder there takes a sender of any type.
    unsafe {
        NSApplication::sharedApplication(mtm).sendAction_to_from(Sel::register(&name), None, None)
    };
}

/// Puts `page` above the other pages of its window. WebKit hands a dragged file to the topmost
/// page even while that page is hidden.
pub(crate) fn raise(page: &Webview) -> tauri::Result<()> {
    page.with_webview(|webview| {
        // SAFETY: the handle is the page's live `WKWebView`, which is an `NSView`, and tauri
        // runs this on the main thread.
        let view = unsafe { &*webview.inner().cast::<NSView>() };
        // SAFETY: the superview is only used during this call.
        if let Some(parent) = unsafe { view.superview() } {
            parent.addSubview_positioned_relativeTo(view, NSWindowOrderingMode::Above, None);
        }
    })
}

/// The hold in progress. `generation` tells a replaced hold's ticker to stop.
#[derive(Default)]
struct Hold {
    generation: u64,
    counting: bool,
    began: Option<Instant>,
}

/// Keeps macOS from napping the app while it runs. A napped app gets almost no CPU
/// once its windows are out of sight, so the host it serves stops taking connections
/// and a quit signal waits for the window to come back.
pub(crate) fn stay_awake() {
    let activity = NSProcessInfo::processInfo().beginActivityWithOptions_reason(
        NSActivityOptions::UserInitiatedAllowingIdleSystemSleep,
        &NSString::from_str("Pullman serves its boards"),
    );
    // The activity lasts as long as its token, which is the life of the app.
    mem::forget(activity);
}

/// Watches for ⌘Q by hand, because quitting has to be held rather than pressed.
/// A key equivalent is delivered once, on the way down, with nothing said about
/// how long it stayed there.
pub(crate) fn watch_quit(app: AppHandle) {
    let hold = Arc::new(Mutex::new(Hold::default()));
    let handler = RcBlock::new(move |event: NonNull<NSEvent>| -> *mut NSEvent {
        // SAFETY: AppKit passes a live event for the duration of the call.
        let ev = unsafe { event.as_ref() };
        if ev.r#type() == NSEventType::FlagsChanged {
            // Letting go of Command is letting go of the shortcut. macOS
            // withholds key-up while Command is down, so this is what arrives.
            if !ev.modifierFlags().contains(NSEventModifierFlags::Command) {
                let_go(&app, &hold);
            }
            return event.as_ptr();
        }
        let flags = ev.modifierFlags() & NSEventModifierFlags::DeviceIndependentFlagsMask;
        let only_command = flags & !NSEventModifierFlags::Function == NSEventModifierFlags::Command;
        let is_q = ev
            .charactersIgnoringModifiers()
            .is_some_and(|c| c.to_string().eq_ignore_ascii_case("q"));
        if !only_command || !is_q {
            return event.as_ptr();
        }
        // Auto-repeat while the key is held is not a second press.
        if !ev.isARepeat() {
            begin(&app, &hold);
        }
        ptr::null_mut()
    });
    // SAFETY: the handler returns the event it was given or null.
    let monitor = unsafe {
        NSEvent::addLocalMonitorForEventsMatchingMask_handler(
            NSEventMask::KeyDown | NSEventMask::FlagsChanged,
            &handler,
        )
    };
    // The monitor stays installed for the life of the app.
    mem::forget(monitor);
}

fn begin(app: &AppHandle, hold: &Arc<Mutex<Hold>>) {
    let generation = {
        let mut h = hold.lock().unwrap();
        // Still counting means this is the same press arriving again, and
        // restarting it would make the hold unreachable by holding.
        if h.counting {
            return;
        }
        h.generation += 1;
        h.counting = true;
        h.began = Some(Instant::now());
        h.generation
    };
    strip(app, &format!("start({})", REQUIRED.as_millis()));
    let (app, hold) = (app.clone(), Arc::clone(hold));
    // Polled rather than driven by key-up, which macOS does not deliver while
    // Command is held. The key's own state stays true for the whole hold.
    thread::spawn(move || {
        loop {
            thread::sleep(TICK);
            let mut h = hold.lock().unwrap();
            if h.generation != generation || !h.counting {
                return;
            }
            let held = h.began.map_or(Duration::ZERO, |b| b.elapsed());
            if held >= REQUIRED {
                h.counting = false;
                drop(h);
                strip(&app, "end()");
                app.exit(0);
                return;
            }
            if !quit_keys_down() {
                h.counting = false;
                drop(h);
                strip(&app, released(held));
                return;
            }
        }
    });
}

fn let_go(app: &AppHandle, hold: &Arc<Mutex<Hold>>) {
    let held = {
        let mut h = hold.lock().unwrap();
        if !h.counting {
            return;
        }
        h.counting = false;
        h.began.map_or(Duration::ZERO, |b| b.elapsed())
    };
    strip(app, released(held));
}

/// A hold let go early just closes. A tap says why nothing happened, or ⌘Q
/// reads as a shortcut that is broken.
fn released(held: Duration) -> &'static str {
    if held < TAP { "warn()" } else { "end()" }
}

fn quit_keys_down() -> bool {
    // SAFETY: both only read the current keyboard state.
    unsafe {
        CGEventSourceKeyState(COMBINED_SESSION_STATE, Q_KEY_CODE)
            && CGEventSourceFlagsState(COMBINED_SESSION_STATE) & COMMAND_FLAG != 0
    }
}

fn strip(app: &AppHandle, call: &str) {
    if let Some(page) = front_page(app) {
        let _ = page.eval(format!(
            "window.__pullmanQuitHold && window.__pullmanQuitHold.{call}"
        ));
    }
}
