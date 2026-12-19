//! The single subscription login shared by Google's local apps. Only agy owns the login.
use std::io;
use std::os::unix::process::ExitStatusExt;
use std::process::ExitStatus;
use std::time::Instant;

use serde_json::Value;

use crate::accounts::claude::epoch;
use crate::accounts::cli::{Call, Running};
use crate::accounts::provider::{Limit, Login, Usage};
use crate::accounts::sign_ins::{Browser, open_page};

fn read(started: io::Result<Running>, deadline: Instant) -> Result<(String, ExitStatus), String> {
    let error = "Could not check Google Antigravity. Check your agy installation.";
    let mut proc = started.map_err(|_| error)?;
    let out = proc.output().map_err(|_| error)?;
    let status = proc.status(deadline).map_err(|_| error)?.ok_or(error)?;
    Ok((out, status))
}

pub(super) fn login(call: &Call, deadline: Instant) -> Result<Login, String> {
    let started = Running::start_merged(call, &["login", "--status"], false, deadline);
    let (out, status) = read(started, deadline)?;
    // A signal counts as a negative code, as in Python.
    let code = status
        .code()
        .unwrap_or_else(|| -status.signal().unwrap_or(1));
    match code {
        0 => {}
        1 => return Ok(Login::default()),
        _ => {
            return Err(format!(
                "agy login --status failed with exit status {code}. \
                 Check your Antigravity CLI installation."
            ));
        }
    }
    for line in out.lines() {
        if let Some((email, method)) = line
            .trim()
            .trim_end_matches('.')
            .strip_prefix("Signed in as ")
            .and_then(|s| s.strip_suffix(')'))
            .and_then(|s| s.split_once(" ("))
            && email.contains('@')
            && !email.contains(char::is_whitespace)
            && matches!(
                method.to_ascii_lowercase().as_str(),
                "google oauth" | "consumer" | "oauth-personal" | "google"
            )
        {
            return Ok(Login {
                signed_in: true,
                email: email.to_string(),
                identity: email.to_lowercase(),
                plan: "Google OAuth".to_string(),
                ..Login::default()
            });
        }
    }
    Err("Choose your personal Google subscription in agy login.".to_string())
}

pub(super) fn sign_in(call: &Call, browser: &Browser, deadline: Instant) -> Result<(), String> {
    if login(call, deadline)?.signed_in {
        return Ok(());
    }
    let error = "Google sign-in did not finish";
    let mut proc =
        Running::start_merged(call, &["login", "--no-browser"], true, browser.deadline())
            .map_err(|_| error)?;
    let mut shown = false;
    while let Some(line) = browser.next_line(&mut proc)? {
        let url = line.trim();
        if !shown && url.starts_with("https://accounts.google.com/") {
            browser.show(url, true);
            open_page(url, &call.env);
            shown = true;
        }
    }
    if !proc.succeeded(browser.deadline()).map_err(|_| error)? {
        return Err(error.to_string());
    }
    Ok(())
}

pub(super) fn usage(call: &Call, deadline: Instant, now: f64) -> Result<Usage, String> {
    // Not merged, since a notice on stderr would break the JSON.
    let started = Running::start(call, &["usage", "--json"], false, deadline);
    let (out, status) = read(started, deadline)?;
    let data: Value = serde_json::from_str(&out).unwrap_or_default();
    if !status.success() || data["status"] != "SUCCESS" {
        return Err("Could not read agy usage --json".to_string());
    }
    let mut limits = Vec::new();
    for group in data["command"]["data"]["groups"]
        .as_array()
        .into_iter()
        .flatten()
    {
        for bucket in group["buckets"].as_array().into_iter().flatten() {
            let (id, label) = match bucket["id"].as_str() {
                Some("gemini-5h") => ("five_hour", "5 hours"),
                Some("gemini-weekly") => ("seven_day", "Weekly"),
                _ => continue,
            };
            let Some(left) = bucket["remaining_fraction"]
                .as_f64()
                .filter(|v| (0.0..=1.0).contains(v))
            else {
                continue;
            };
            limits.push(Limit {
                id: id.to_string(),
                label: label.to_string(),
                used_percentage: 100.0 * (1.0 - left),
                resets_at: epoch(&bucket["reset_time"]).filter(|t| *t > 0.0),
                model: None,
            });
        }
    }
    if limits.is_empty() {
        return Err("Antigravity did not report Gemini limits".to_string());
    }
    Ok(Usage {
        limits,
        updated_at: now,
        reset_credits: 0,
        credits_expire_at: None,
    })
}
