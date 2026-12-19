//! The single subscription login shared by Google's local apps. Only agy owns the login.
use std::time::Instant;

use serde_json::Value;

use super::claude::epoch;
use super::cli::{Call, Running};
use super::provider::{Limit, Login, Usage};
use super::sign_ins::{Browser, open_page};

fn query(call: &Call, args: &[&str], deadline: Instant) -> Result<(String, bool), String> {
    let error = "Could not check Google Antigravity. Check your agy installation.";
    let mut proc = Running::start_merged(call, args, deadline).map_err(|_| error)?;
    let out = proc.output().map_err(|_| error)?;
    Ok((out, proc.succeeded(deadline).map_err(|_| error)?))
}

pub(super) fn login(call: &Call, deadline: Instant) -> Result<Login, String> {
    let (out, signed_in) = query(call, &["login", "--status"], deadline)?;
    if !signed_in {
        return Ok(Login::default());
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
                signed_in,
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
    let mut proc = Running::start_merged(call, &["login", "--no-browser"], browser.deadline())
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
    let (out, ok) = query(call, &["usage", "--json"], deadline)?;
    let data: Value = serde_json::from_str(&out).unwrap_or_default();
    if !ok || data["status"] != "SUCCESS" {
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
