//! Codex accounts, asked as `accounts/codex.py` asks them, through a short-lived
//! `codex app-server`, which runs no turn and so spends no usage.

use std::io::{self, ErrorKind};
use std::time::{Duration, Instant};

use serde_json::{Value, json};

use crate::accounts::cli::{Call, Running, TimedOut};
use crate::accounts::provider::{Limit, Login, Provider, Usage};
use crate::accounts::sign_ins::{Browser, open_page};
use crate::accounts::truthy;

/// Where OpenAI makes an API key.
pub(super) const KEYS_URL: &str = "https://platform.openai.com/api-keys";
/// What Codex writes in place of the middle of a key.
const KEY_MASK: &str = "***";
/// What a message shows in place of a key that Codex repeats.
const HIDDEN_KEY: &str = "[API key]";
const PLANS: [(&str, &str); 10] = [
    ("free", "Free"),
    ("go", "Go"),
    ("plus", "Plus"),
    ("pro", "Pro"),
    ("prolite", "Pro Lite"),
    ("promax", "Pro Max"),
    ("team", "Team"),
    ("business", "Business"),
    ("enterprise", "Enterprise"),
    ("edu", "Edu"),
];
/// The limit that holds for every model. Any other id is a meter of its own.
const MAIN_LIMIT: &str = "codex";
const DAY_MINUTES: f64 = 1440.0;
/// The ids of the windows every agent reports, by their length in minutes.
const LIMIT_WINDOWS: [(f64, &str); 2] = [(300.0, "five_hour"), (10080.0, "seven_day")];

/// The questions the host asks a running `codex app-server`.
struct AppServer {
    running: Running,
    timeout: Duration,
    /// When every request gives up, as Python's `AppServer` counts it from the start.
    deadline: Instant,
    last_id: u64,
}

impl AppServer {
    /// Starts `codex app-server` for `call`. The server lives until `lasts`.
    fn start(call: &Call, timeout: Duration, lasts: Instant) -> Result<Self, String> {
        let started = Running::start(call, &["app-server"], true, lasts);
        Self::introduced(started, timeout)
    }

    /// Joins the daemon that runs the sessions of `call`. Returns None when none does, and fails
    /// when it does not answer as one.
    fn daemon(call: &Call, timeout: Duration) -> Result<Option<Self>, String> {
        let lasts = Instant::now() + timeout;
        match Running::start_websocket(call, &["app-server", "proxy"], lasts) {
            // The proxy exits at once when it has no daemon to connect to.
            Err(e) if e.kind() == ErrorKind::NotConnected => Ok(None),
            started => Self::introduced(started, timeout).map(Some),
        }
    }

    /// Introduces the host to a server just started, so it takes requests. Each request gives up
    /// `timeout` after the start.
    fn introduced(started: io::Result<Running>, timeout: Duration) -> Result<Self, String> {
        let mut server = Self {
            running: started.map_err(|e| format!("Codex could not be asked: {e}"))?,
            timeout,
            deadline: Instant::now() + timeout,
            last_id: 0,
        };
        let info =
            json!({"name": "pullman", "title": "Pullman", "version": env!("CARGO_PKG_VERSION")});
        server.request("initialize", Some(json!({ "clientInfo": info })))?;
        server.send(&json!({"method": "initialized"}))?;
        Ok(server)
    }

    fn send(&mut self, message: &Value) -> Result<(), String> {
        self.running
            .send(&message.to_string())
            .map_err(|e| format!("Codex could not be asked: {e}"))
    }

    /// Returns the result of `method`, or an empty object when it holds none, skipping
    /// notifications.
    fn request(&mut self, method: &str, params: Option<Value>) -> Result<Value, String> {
        self.last_id += 1;
        let mut message = json!({"id": self.last_id, "method": method});
        if let Some(params) = params {
            message["params"] = params;
        }
        self.send(&message)?;
        loop {
            let line = match self.running.recv_by(self.deadline) {
                Ok(Some(line)) => line,
                Ok(None) => return Err("Codex exited before it answered".to_string()),
                Err(TimedOut) => {
                    return Err(format!(
                        "Codex did not answer within {} seconds",
                        self.timeout.as_secs()
                    ));
                }
            };
            let Ok(reply) = serde_json::from_str::<Value>(&line) else {
                continue;
            };
            if reply["id"] != json!(self.last_id) {
                continue;
            }
            if let Some(error) = reply.get("error") {
                let text = if error.is_object() {
                    &error["message"]
                } else {
                    error
                };
                return Err(format!("Codex refused: {}", spoken(text)));
            }
            return Ok(reply
                .get("result")
                .filter(|r| r.is_object())
                .cloned()
                .unwrap_or_else(|| json!({})));
        }
    }
}

/// Returns who the folder of `call` is signed in as.
pub(super) fn login(call: &Call, timeout: Duration) -> Result<Login, String> {
    let result = AppServer::start(call, timeout, Instant::now() + timeout)?
        .request("account/read", Some(json!({})))?;
    let login = login_of(&result);
    if login.plan != Provider::Codex.api_plan() {
        return Ok(login);
    }
    let shown = shown_key(call, Instant::now() + timeout);
    Ok(Login {
        email: shown.clone(),
        identity: shown,
        ..login
    })
}

/// Returns the API key of the folder of `call` as Codex shows it, such as `sk-proj-***wxyz1`.
/// Empty when Codex does not say. Of a short key it shows only the mask, which names nothing.
fn shown_key(call: &Call, deadline: Instant) -> String {
    let Ok(running) = Running::start_merged(call, &["login", "status"], false, deadline) else {
        return String::new();
    };
    let said = running.output().unwrap_or_default();
    said.split_whitespace()
        .find(|word| word.contains(KEY_MASK) && !word.starts_with(KEY_MASK))
        .unwrap_or_default()
        .to_string()
}

/// Returns the limits of the account `call` runs on.
pub(super) fn usage(call: &Call, timeout: Duration, now: f64) -> Result<Usage, String> {
    let result = AppServer::start(call, timeout, Instant::now() + timeout)?
        .request("account/rateLimits/read", None)?;
    usage_of(&result, now)
}

/// Opens ChatGPT's sign-in for the folder of `call`, and returns once it finished.
pub(super) fn sign_in(call: &Call, timeout: Duration, browser: &Browser) -> Result<(), String> {
    let mut server = AppServer::start(call, timeout, browser.deadline())?;
    let started = server.request("account/login/start", Some(json!({"type": "chatgpt"})))?;
    let url = if truthy(&started["authUrl"]) {
        spoken(&started["authUrl"])
    } else {
        String::new()
    };
    if !url.starts_with("https://") {
        return Err("Codex gave no page to sign in on".to_string());
    }
    browser.show(&url, false);
    open_page(&url, &call.env);
    while let Some(line) = browser.next_line(&mut server.running)? {
        let Ok(message) = serde_json::from_str::<Value>(&line) else {
            continue;
        };
        if message["method"] == json!("account/login/completed") {
            let ended = &message["params"];
            if truthy(&ended["success"]) {
                return Ok(());
            }
            return Err(if truthy(&ended["error"]) {
                spoken(&ended["error"])
            } else {
                "Codex's sign-in did not finish".to_string()
            });
        }
    }
    Err("Codex exited before the sign-in finished".to_string())
}

/// Signs the folder of `call` in with an API key.
pub(super) fn store_key(call: &Call, timeout: Duration, key: &str) -> Result<(), String> {
    // The daemon sends the key it holds in memory, so one stored past it would reach no session.
    let mut server = match AppServer::daemon(call, timeout)? {
        Some(daemon) => daemon,
        None => AppServer::start(call, timeout, Instant::now() + timeout)?,
    };
    // Codex stores it unchecked. A session's first request finds out whether it works.
    let params = json!({"type": "apiKey", "apiKey": key});
    server
        .request("account/login/start", Some(params))
        .map(|_| ())
        .map_err(|why| why.replace(key, HIDDEN_KEY))
}

/// Whether Codex shows `key` as `shown`, such as `sk-proj-***wxyz1`.
pub(super) fn shown_as(key: &str, shown: &str) -> bool {
    shown.split_once(KEY_MASK).is_some_and(|(start, end)| {
        !start.is_empty() && !end.is_empty() && key.starts_with(start) && key.ends_with(end)
    })
}

/// Returns who an `account/read` result names. It has no name for an API key.
fn login_of(result: &Value) -> Login {
    let account = &result["account"];
    if !account.is_object() {
        return Login::default();
    }
    let email = account["email"].as_str().unwrap_or_default().to_string();
    let plan = account["planType"].as_str().unwrap_or_default();
    let workspace = &result["workspaceRouting"]["chatgptAccountId"];
    let workspace = if truthy(workspace) {
        spoken(workspace)
    } else {
        String::new()
    };
    Login {
        signed_in: true,
        identity: if email.is_empty() {
            String::new()
        } else {
            format!("{workspace}:{email}")
        },
        email,
        plan: if account["type"] == json!("chatgpt") {
            PLANS
                .iter()
                .find(|(k, _)| *k == plan)
                .map_or(plan, |(_, v)| v)
                .to_string()
        } else {
            Provider::Codex.api_plan().to_string()
        },
        expires_at: None,
        subscribed_at: None,
    }
}

/// Returns the limits an `account/rateLimits/read` result holds, in the order Codex wrote them.
fn usage_of(result: &Value, now: f64) -> Result<Usage, String> {
    let by_id = result["rateLimitsByLimitId"]
        .as_object()
        .filter(|m| !m.is_empty());
    let mut snapshots: Vec<(&str, &Value)> = match by_id {
        Some(by_id) => by_id.iter().map(|(id, s)| (id.as_str(), s)).collect(),
        None => vec![(MAIN_LIMIT, &result["rateLimits"])],
    };
    // Stable, so the main limit comes first and the others keep Codex's order.
    snapshots.sort_by_key(|(id, _)| *id != MAIN_LIMIT);
    let found: Vec<Limit> = snapshots
        .into_iter()
        .filter(|(_, snapshot)| snapshot.is_object())
        .flat_map(|(id, snapshot)| limits(id, snapshot))
        .collect();
    if found.is_empty() {
        return Err("Codex answered without any limits".to_string());
    }
    let credits = &result["rateLimitResetCredits"];
    let count = credits["availableCount"].as_f64().map_or(0, |c| c as i64);
    let ends = credits["credits"]
        .as_array()
        .into_iter()
        .flatten()
        .filter(|row| row["status"] == json!("available"))
        .filter_map(|row| row["expiresAt"].as_f64());
    Ok(Usage {
        limits: found,
        updated_at: now,
        reset_credits: count,
        credits_expire_at: ends.reduce(f64::min),
    })
}

/// Returns a snapshot's windows, named by their length, since which slot holds one varies.
fn limits(limit_id: &str, snapshot: &Value) -> Vec<Limit> {
    let main = limit_id == MAIN_LIMIT;
    let named = ["limitName", "normalModelSlug"]
        .iter()
        .map(|key| &snapshot[*key])
        .find(|v| truthy(v))
        .map_or_else(|| limit_id.to_string(), spoken);
    let mut found = Vec::new();
    for slot in ["primary", "secondary"] {
        let window = &snapshot[slot];
        let Some(used) = window.get("usedPercent").and_then(Value::as_f64) else {
            continue;
        };
        let minutes = &window["windowDurationMins"];
        let length = length(minutes);
        let name = LIMIT_WINDOWS
            .iter()
            .find(|(m, _)| minutes.as_f64() == Some(*m))
            .map_or_else(|| format!("{}m", spoken(minutes)), |(_, n)| n.to_string());
        found.push(Limit {
            id: if main {
                name
            } else {
                format!("{name}:{limit_id}")
            },
            label: if main {
                length
            } else {
                format!("{length}, {named}")
            },
            used_percentage: used,
            resets_at: window["resetsAt"].as_f64(),
            model: (!main).then(|| named.clone()),
        });
    }
    found
}

fn length(minutes: &Value) -> String {
    let Some(m) = minutes.as_f64() else {
        return "Usage".to_string();
    };
    if m == 7.0 * DAY_MINUTES {
        return "Weekly".to_string();
    }
    if m % DAY_MINUTES == 0.0 {
        let days = (m / DAY_MINUTES).floor();
        return if minutes.is_f64() {
            format!("{days:.1} days")
        } else {
            format!("{days} days")
        };
    }
    format!("{} hours", general(m / 60.0))
}

/// Formats a number as Python's `:g` does: six significant digits, no trailing zeros.
fn general(value: f64) -> String {
    if value == 0.0 {
        return "0".to_string();
    }
    let exp = value.abs().log10().floor() as i32;
    if !(-4..6).contains(&exp) {
        let text = format!("{value:.5e}");
        let (mantissa, power) = text.split_once('e').unwrap_or((&text, "0"));
        let mantissa = mantissa.trim_end_matches('0').trim_end_matches('.');
        let power: i32 = power.parse().unwrap_or(0);
        return format!(
            "{mantissa}e{}{:02}",
            if power < 0 { '-' } else { '+' },
            power.abs()
        );
    }
    let decimals = usize::try_from(5 - exp).unwrap_or(0);
    let text = format!("{value:.decimals$}");
    if text.contains('.') {
        text.trim_end_matches('0').trim_end_matches('.').to_string()
    } else {
        text
    }
}

/// Returns `value` as Python's `str` would write it in a sentence.
fn spoken(value: &Value) -> String {
    match value {
        Value::Null => "None".to_string(),
        Value::Bool(true) => "True".to_string(),
        Value::Bool(false) => "False".to_string(),
        Value::String(s) => s.clone(),
        Value::Number(n) if n.is_f64() => {
            let f = n.as_f64().unwrap_or_default();
            if f.fract() == 0.0 && f.abs() < 1e16 {
                format!("{f:.1}")
            } else {
                format!("{f}")
            }
        }
        other => other.to_string(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn parsed(reply: &str) -> Value {
        serde_json::from_str::<Value>(reply).unwrap()["result"].clone()
    }

    #[test]
    fn limits_keep_codexs_order_with_the_main_one_first() {
        let reply = r#"{"id": 2, "result": {"rateLimits": {"primary": {"usedPercent": 1, "windowDurationMins": 300}},
         "rateLimitsByLimitId": {
           "gpt-spark": {"limitName": "Spark", "primary": {"usedPercent": 50, "windowDurationMins": 10080, "resetsAt": 1900000000}},
           "codex": {"primary": {"usedPercent": 2, "windowDurationMins": 10080, "resetsAt": 1900000000},
                     "secondary": {"usedPercent": 3, "windowDurationMins": 300, "resetsAt": null}},
           "a-odd": {"primary": {"usedPercent": 4, "windowDurationMins": 90}}},
         "rateLimitResetCredits": {"availableCount": 2, "credits": [
           {"status": "available", "expiresAt": 1800000300}, {"status": "available", "expiresAt": 1800000200},
           {"status": "redeemed", "expiresAt": 1}]}}}"#;
        let usage = usage_of(&parsed(reply), 5.0).unwrap();
        let rows = usage.rows();
        assert_eq!(
            rows,
            [
                ("seven_day", "Weekly", 2.0, Some(1_900_000_000.0), None),
                ("five_hour", "5 hours", 3.0, None, None),
                (
                    "seven_day:gpt-spark",
                    "Weekly, Spark",
                    50.0,
                    Some(1_900_000_000.0),
                    Some("Spark")
                ),
                ("90m:a-odd", "1.5 hours, a-odd", 4.0, None, Some("a-odd")),
            ]
        );
        assert_eq!(
            (usage.reset_credits, usage.credits_expire_at),
            (2, Some(1_800_000_200.0))
        );
        let main_only = r#"{"result": {"rateLimits": {"primary": {"usedPercent": 1, "windowDurationMins": 2880}}}}"#;
        let usage = usage_of(&parsed(main_only), 0.0).unwrap();
        assert_eq!(
            (usage.limits[0].id.as_str(), usage.limits[0].label.as_str()),
            ("2880m", "2 days")
        );
        assert!(
            usage_of(&parsed(r#"{"result": {}}"#), 0.0)
                .unwrap_err()
                .contains("without any limits")
        );
    }

    #[test]
    fn a_login_is_named_by_its_workspace_and_email() {
        let chatgpt = json!({"account": {"type": "chatgpt", "email": "e@x", "planType": "prolite"},
            "workspaceRouting": {"chatgptAccountId": "w1"}});
        let login = login_of(&chatgpt);
        assert_eq!(
            (
                login.signed_in,
                login.email.as_str(),
                login.identity.as_str(),
                login.plan.as_str()
            ),
            (true, "e@x", "w1:e@x", "Pro Lite")
        );
        let key = login_of(&json!({"account": {"type": "apiKey"}}));
        assert_eq!(
            (key.signed_in, key.identity.as_str(), key.plan.as_str()),
            (true, "", "API key")
        );
        assert!(!login_of(&json!({"account": null})).signed_in);
    }

    #[test]
    fn numbers_are_written_as_python_writes_them() {
        assert_eq!(general(5.0), "5");
        assert_eq!(general(1.5), "1.5");
        assert_eq!(general(100.0 / 60.0), "1.66667");
        assert_eq!(general(1_234_567.0), "1.23457e+06");
        assert_eq!(spoken(&json!(60.0)), "60.0");
        assert_eq!(spoken(&json!(60)), "60");
        assert_eq!(spoken(&Value::Null), "None");
    }
}
