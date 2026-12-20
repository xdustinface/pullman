//! Only published apps carry an update endpoint and a verification key.
//! The remote board pages have no updater permissions.
use std::thread;
use std::time::{Duration, SystemTime};

use tauri::AppHandle;
use tauri_plugin_dialog::{DialogExt, MessageDialogButtons, MessageDialogKind};
use tauri_plugin_updater::UpdaterExt;

const INTERVAL: Duration = Duration::from_secs(15 * 60);
const TICK: Duration = Duration::from_secs(15);

fn due(last: SystemTime, previous: SystemTime, now: SystemTime) -> bool {
    // Wall time advances across suspend even on platforms whose monotonic clock stops.
    now.duration_since(last)
        .map_or(true, |elapsed| elapsed >= INTERVAL)
        || now.duration_since(previous).is_ok_and(|gap| gap > TICK * 2)
}

pub(crate) fn start(app: AppHandle) {
    // One worker serializes requests, native dialogs and installs. A slow network
    // or an unanswered prompt cannot stack up more of either.
    thread::spawn(move || {
        let mut deferred = None;
        loop {
            if let Err(err) = check(&app, &mut deferred) {
                eprintln!("pullman: update check failed: {err}");
            }
            let last = SystemTime::now();
            let mut previous = last;
            loop {
                thread::sleep(TICK);
                let now = SystemTime::now();
                if due(last, previous, now) {
                    break;
                }
                previous = now;
            }
        }
    });
}

fn check(app: &AppHandle, deferred: &mut Option<String>) -> tauri_plugin_updater::Result<()> {
    let updater = app
        .updater_builder()
        .timeout(Duration::from_secs(120))
        .version_comparator(|current, remote| {
            remote.version > current && remote.version.pre.is_empty() == current.pre.is_empty()
        })
        .build()?;
    let Some(update) = tauri::async_runtime::block_on(updater.check())? else {
        return Ok(());
    };
    if deferred.as_ref() == Some(&update.version) {
        return Ok(());
    }
    let notes: String = update
        .body
        .as_deref()
        .unwrap_or_default()
        .chars()
        .take(600)
        .collect();
    let install = app
        .dialog()
        .message(format!(
            "Pullman {} is available. You have {}.\n\n{notes}",
            update.version, update.current_version
        ))
        .title("Update Pullman")
        .buttons(MessageDialogButtons::OkCancelCustom(
            "Update and restart".into(),
            "Later".into(),
        ))
        .blocking_show();
    if !install {
        *deferred = Some(update.version);
    } else if let Err(err) =
        tauri::async_runtime::block_on(update.download_and_install(|_, _| {}, || {}))
    {
        app.dialog()
            .message(format!(
                "Could not install Pullman {}.\n{err}",
                update.version
            ))
            .title("Update failed")
            .kind(MessageDialogKind::Error)
            .blocking_show();
    } else {
        app.request_restart();
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn checks_on_schedule_and_after_suspend() {
        let start = SystemTime::UNIX_EPOCH;
        assert!(!due(
            start,
            start + INTERVAL - TICK * 2,
            start + INTERVAL - TICK
        ));
        assert!(due(start, start + INTERVAL - TICK, start + INTERVAL));
        assert!(due(start, start + TICK, start + TICK * 5));
        assert!(due(start + TICK, start + TICK, start));
    }
}
