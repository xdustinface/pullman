//! Claude accounts, asked as `accounts/claude.py` asks them: `claude auth status --json` for
//! who is signed in, and a `get_usage` control request, which runs no turn, for the limits.

use std::fs;
use std::mem;
use std::path::Path;
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::accounts::cli::{Call, Running, TimedOut};
use crate::accounts::provider::{Limit, Login, Provider, Usage};
use crate::accounts::sign_ins::Browser;

/// Claude's state file in an account's folder, or beside `~/.claude` for its own. Only the
/// subscription's start is read from it.
const STATE_FILE: &str = ".claude.json";
const PLANS: [(&str, &str); 6] = [
    ("max_20x", "Max 20x"),
    ("max_5x", "Max 5x"),
    ("max", "Max"),
    ("pro", "Pro"),
    ("team", "Team"),
    ("enterprise", "Enterprise"),
];
/// The windows that hold for every model, by the name Claude gives them.
const WINDOWS: [(&str, &str); 2] = [("five_hour", "5 hours"), ("seven_day", "Weekly")];
/// The weekly windows of one model that have a field of their own, beside `model_scoped`.
const MODEL_WINDOWS: [(&str, &str); 2] =
    [("seven_day_opus", "Opus"), ("seven_day_sonnet", "Sonnet")];
/// Asks for the usage alone: no settings, so no hooks, and no tools, MCP servers or transcript.
const USAGE_FLAGS: [&str; 12] = [
    "-p",
    "--input-format",
    "stream-json",
    "--output-format",
    "stream-json",
    "--verbose",
    "--setting-sources",
    "",
    "--tools",
    "",
    "--strict-mcp-config",
    "--no-session-persistence",
];
const REQUEST_ID: &str = "pullman-usage";
const NOT_SAID: &str = "Claude did not say who is signed in";
/// How long Claude may take to exit once its sign-in has closed its output.
const EXIT_TIMEOUT: Duration = Duration::from_secs(10);

/// Runs Claude's own sign-in for the folder of `call`, to the account `email` when one is named.
/// With `api` it signs in to one that pays by API usage. Claude opens the page itself. The address
/// it prints is for a browser that cannot reach this machine, and its page ends in a code to paste
/// back.
pub(super) fn sign_in(
    call: &Call,
    email: &str,
    api: bool,
    browser: &Browser,
) -> Result<(), String> {
    let mut words = vec!["auth", "login"];
    if api {
        words.push("--console");
    }
    if !email.is_empty() {
        words.extend(["--email", email]);
    }
    let mut running = Running::start_merged(call, &words, true, browser.deadline() + EXIT_TIMEOUT)
        .map_err(|e| format!("Claude's sign-in could not run: {e}"))?;
    let mut said = String::new();
    while let Some(line) = browser.next_line(&mut running)? {
        // Claude's prompt for the code ends no line, so what it says next follows it.
        said = line
            .rsplit_once("> ")
            .map_or(line.as_str(), |(_, after)| after)
            .trim()
            .to_string();
        if said.starts_with("https://") {
            browser.show(&said, true);
        }
    }
    let exited = running
        .succeeded(Instant::now() + EXIT_TIMEOUT)
        .map_err(|TimedOut| "Claude's sign-in could not run: it did not exit".to_string())?;
    if exited {
        return Ok(());
    }
    Err(match said.split_once("log in: ") {
        Some((_, why)) if !why.is_empty() => why.to_string(),
        _ => "Claude's sign-in did not finish".to_string(),
    })
}

/// Returns who the folder of `call` is signed in as. `state_dir` holds its `.claude.json`.
pub(super) fn login(call: &Call, state_dir: &Path, deadline: Instant) -> Result<Login, String> {
    let out = Running::start(call, &["auth", "status", "--json"], false, deadline)
        .map_err(|_| NOT_SAID.to_string())?
        .output()
        .map_err(|TimedOut| NOT_SAID.to_string())?;
    let status: Value = serde_json::from_str(&out).map_err(|_| NOT_SAID.to_string())?;
    let Some(signed_in) = status.get("loggedIn").and_then(Value::as_bool) else {
        return Err(NOT_SAID.to_string());
    };
    if !signed_in {
        return Ok(Login::default());
    }
    let email = text(&status["email"]);
    let tier = Some(text(&status["planTier"]))
        .filter(|t| !t.is_empty())
        .unwrap_or_else(|| text(&status["subscriptionType"]));
    // Only a claude.ai login has a plan. Any other one is billed by use.
    let billed = tier.is_empty() && status["authMethod"] != json!("claude.ai");
    let plan = if billed {
        Provider::Claude.api_plan().to_string()
    } else {
        PLANS
            .iter()
            .find(|(k, _)| *k == tier)
            .map_or(tier.clone(), |(_, v)| v.to_string())
    };
    Ok(Login {
        signed_in: true,
        identity: if email.is_empty() {
            String::new()
        } else {
            format!("{}:{email}", text(&status["orgId"]))
        },
        email,
        plan,
        expires_at: epoch(&status["loginExpiresAt"]),
        subscribed_at: subscribed_at(state_dir),
    })
}

/// Returns the limits of the account `call` runs on. Asking uses none of them up.
pub(super) fn usage(call: &Call, deadline: Instant, now: f64) -> Result<Usage, String> {
    let mut running = Running::start(call, &USAGE_FLAGS, true, deadline)
        .map_err(|e| format!("Claude could not be asked for its limits: {e}"))?;
    let answer = ask_usage(&mut running)?;
    usage_of(&answer, now)
}

fn ask_usage(running: &mut Running) -> Result<Value, String> {
    // Without `skip_behaviors` Claude reads every saved conversation first, which takes long.
    let asks = [
        ("pullman-init", json!({"subtype": "initialize"})),
        (
            REQUEST_ID,
            json!({"subtype": "get_usage", "skip_behaviors": true}),
        ),
    ];
    for (id, request) in asks {
        let line = json!({"type": "control_request", "request_id": id, "request": request});
        running
            .send(&line.to_string())
            .map_err(|e| format!("Claude could not be asked for its limits: {e}"))?;
    }
    loop {
        let line = match running.recv() {
            Ok(Some(line)) => line,
            Ok(None) => return Err("Claude closed before it reported its limits".to_string()),
            Err(TimedOut) => return Err("Claude did not report its limits in time".to_string()),
        };
        let Ok(message) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if message["type"] != json!("control_response") {
            continue;
        }
        let answer = &message["response"];
        if !answer.is_object() || answer["request_id"] != json!(REQUEST_ID) {
            continue;
        }
        if answer["subtype"] != json!("success") || !answer["response"].is_object() {
            return Err("this Claude Code version does not report its limits".to_string());
        }
        return Ok(answer["response"].clone());
    }
}

/// Returns the limits in a `get_usage` answer. The request is experimental in Claude's SDK,
/// so a field that moved is left out rather than read as zero.
pub(super) fn usage_of(answer: &Value, now: f64) -> Result<Usage, String> {
    let rates = &answer["rate_limits"];
    if !rates.is_object() {
        return Err("Claude reports no limits for this login".to_string());
    }
    let mut found: Vec<Limit> = WINDOWS
        .iter()
        .filter_map(|(name, label)| limit(name, label, &rates[*name], None))
        .collect();
    for window in rates["model_scoped"].as_array().into_iter().flatten() {
        let model = text(&window["display_name"]);
        if let Some(limit) = (!model.is_empty())
            .then(|| model_limit(&model, window))
            .flatten()
        {
            found.push(limit);
        }
    }
    for (name, model) in MODEL_WINDOWS {
        if let Some(limit) = model_limit(model, &rates[name])
            && !found.iter().any(|known| known.id == limit.id)
        {
            found.push(limit);
        }
    }
    if found.is_empty() {
        return Err("Claude answered without any limits".to_string());
    }
    Ok(Usage {
        limits: found,
        updated_at: now,
        reset_credits: 0,
        credits_expire_at: None,
    })
}

fn limit(name: &str, label: &str, window: &Value, model: Option<&str>) -> Option<Limit> {
    let used = window.get("utilization")?.as_f64()?;
    Some(Limit {
        id: name.to_string(),
        label: label.to_string(),
        used_percentage: used,
        resets_at: epoch(&window["resets_at"]),
        model: model.map(str::to_string),
    })
}

fn model_limit(model: &str, window: &Value) -> Option<Limit> {
    let id = format!("seven_day:{}", model.to_lowercase());
    limit(&id, &format!("Weekly, {model}"), window, Some(model))
}

/// Returns when the signed-in account's subscription began, from Claude's own notes on it.
fn subscribed_at(state_dir: &Path) -> Option<f64> {
    let raw = fs::read(state_dir.join(STATE_FILE)).ok()?;
    let state: Value = serde_json::from_slice(&raw).ok()?;
    epoch(&state.get("oauthAccount")?["subscriptionCreatedAt"])
}

fn text(value: &Value) -> String {
    value.as_str().unwrap_or_default().to_string()
}

/// Returns an ISO 8601 time in epoch seconds, as Python's `datetime.fromisoformat` reads it:
/// a time without an offset is local.
pub(super) fn epoch(value: &Value) -> Option<f64> {
    let text = value.as_str()?;
    let (date, rest) = text.split_at_checked(10)?;
    let (year, month, day) = date_of(date)?;
    // Any one character may part the date from the time.
    let mut after = rest.chars();
    let (clock, offset) = match after.next() {
        None => ((0, 0, 0.0), None),
        Some(_) => clock_of(after.as_str())?,
    };
    let (hour, minute, second) = clock;
    match offset {
        Some(offset) => {
            let days = days_from_civil(year, month, day);
            Some((days * 86400 + hour * 3600 + minute * 60 - offset) as f64 + second)
        }
        None => local(year, month, day, hour, minute).map(|at| at + second),
    }
}

fn date_of(date: &str) -> Option<(i64, i64, i64)> {
    let b = date.as_bytes();
    if b.len() != 10 || b[4] != b'-' || b[7] != b'-' {
        return None;
    }
    let (year, month, day) = (
        digits(&date[..4])?,
        digits(&date[5..7])?,
        digits(&date[8..])?,
    );
    let leap = (year % 4 == 0 && year % 100 != 0) || year % 400 == 0;
    let last = match month {
        2 if leap => 29,
        2 => 28,
        4 | 6 | 9 | 11 => 30,
        1..=12 => 31,
        _ => return None,
    };
    (1..=last).contains(&day).then_some((year, month, day))
}

/// Reads `HH[:MM[:SS[.fff]]]` and an optional `Z` or `±HH:MM` offset, in seconds east.
fn clock_of(text: &str) -> Option<((i64, i64, f64), Option<i64>)> {
    let cut = text.find(['Z', 'z', '+', '-']).unwrap_or(text.len());
    let (clock, zone) = text.split_at(cut);
    let mut parts = clock.split(':');
    let hour = digits(parts.next()?)?;
    let minute = parts.next().map_or(Some(0), digits)?;
    let second = match parts.next() {
        None => 0.0,
        Some(s) => {
            let (whole, fraction) = s.split_once(['.', ',']).unwrap_or((s, ""));
            let fraction = if fraction.is_empty() {
                0.0
            } else {
                format!("0.{}", digits_only(fraction)?).parse().ok()?
            };
            digits(whole)? as f64 + fraction
        }
    };
    if parts.next().is_some() || hour > 23 || minute > 59 || second >= 60.0 {
        return None;
    }
    let offset = match zone {
        "" => None,
        "Z" | "z" => Some(0),
        _ => {
            let sign = if zone.starts_with('-') { -1 } else { 1 };
            let body = zone[1..].replace(':', "");
            if body.len() != 4 && body.len() != 6 {
                return None;
            }
            let (h, m) = (digits(&body[..2])?, digits(&body[2..4])?);
            let s = if body.len() == 6 {
                digits(&body[4..])?
            } else {
                0
            };
            Some(sign * (h * 3600 + m * 60 + s))
        }
    };
    Some(((hour, minute, second), offset))
}

fn digits(text: &str) -> Option<i64> {
    digits_only(text)?.parse().ok()
}

fn digits_only(text: &str) -> Option<&str> {
    (!text.is_empty() && text.bytes().all(|b| b.is_ascii_digit())).then_some(text)
}

/// Days from 1970-01-01 to a date of the proleptic Gregorian calendar.
fn days_from_civil(year: i64, month: i64, day: i64) -> i64 {
    let y = if month <= 2 { year - 1 } else { year };
    let era = y.div_euclid(400);
    let yoe = y - era * 400;
    let doy = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
    let doe = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    era * 146_097 + doe - 719_468
}

/// Returns a local wall-clock time in epoch seconds, as the system's time zone reads it.
fn local(year: i64, month: i64, day: i64, hour: i64, minute: i64) -> Option<f64> {
    let mut tm: libc::tm = unsafe { mem::zeroed() };
    tm.tm_year = i32::try_from(year - 1900).ok()?;
    tm.tm_mon = (month - 1) as i32;
    tm.tm_mday = day as i32;
    tm.tm_hour = hour as i32;
    tm.tm_min = minute as i32;
    tm.tm_isdst = -1;
    let at = unsafe { libc::mktime(&mut tm) };
    (at != -1).then_some(at as f64)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn times_are_read_as_python_reads_them() {
        assert_eq!(
            epoch(&json!("2030-01-02T00:00:00.000Z")),
            Some(1_893_542_400.0)
        );
        assert_eq!(
            epoch(&json!("2030-01-01T00:00:00+00:00")),
            Some(1_893_456_000.0)
        );
        assert_eq!(
            epoch(&json!("2030-01-01T02:30:00+02:30")),
            Some(1_893_456_000.0)
        );
        assert_eq!(
            epoch(&json!("2026-12-18T10:00:00.5-0100")),
            Some(1_797_591_600.5)
        );
        assert_eq!(
            epoch(&json!("2026-12-18 10:00:00.5-01:00")),
            Some(1_797_591_600.5)
        );
        assert_eq!(epoch(&json!("2024-02-30T00:00:00Z")), None);
        assert_eq!(epoch(&json!("soon")), None);
        assert_eq!(epoch(&json!(1_893_456_000)), None);
        assert_eq!(epoch(&Value::Null), None);
        assert!(epoch(&json!("2030-01-01")).is_some());
    }

    #[test]
    fn limits_are_read_from_every_window_a_model_has() {
        let answer = json!({"rate_limits": {
            "five_hour": null,
            "seven_day": {"utilization": 13, "resets_at": "2030-01-01T00:00:00+00:00"},
            "seven_day_opus": {"utilization": 40, "resets_at": null},
            "seven_day_sonnet": {"utilization": 5, "resets_at": null},
            "model_scoped": [{"display_name": "Fable", "utilization": 91.5, "resets_at": null},
                {"display_name": "Sonnet", "utilization": 6, "resets_at": null}, {"display_name": "Odd"}, 7]}});
        let usage = usage_of(&answer, 9.0).unwrap();
        let rows = usage.rows();
        assert_eq!(
            rows,
            [
                ("seven_day", "Weekly", 13.0, Some(1_893_456_000.0), None),
                (
                    "seven_day:fable",
                    "Weekly, Fable",
                    91.5,
                    None,
                    Some("Fable")
                ),
                (
                    "seven_day:sonnet",
                    "Weekly, Sonnet",
                    6.0,
                    None,
                    Some("Sonnet")
                ),
                ("seven_day:opus", "Weekly, Opus", 40.0, None, Some("Opus")),
            ]
        );
        assert_eq!(usage.updated_at, 9.0);
        assert!(
            usage_of(&json!({}), 0.0)
                .unwrap_err()
                .contains("no limits for this login")
        );
        assert!(
            usage_of(&json!({"rate_limits": {}}), 0.0)
                .unwrap_err()
                .contains("without any limits")
        );
    }
}
