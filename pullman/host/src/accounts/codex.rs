//! Codex accounts, asked as `accounts/codex.py` asks them, through a short-lived
//! `codex app-server`, which runs no turn and so spends no usage.

use std::fmt;
use std::time::{Duration, Instant};

use serde::Deserialize;
use serde::de::{Deserializer, IgnoredAny, MapAccess, SeqAccess, Visitor};
use serde_json::{Value, json};

use crate::accounts::cli::{Call, Running, TimedOut};
use crate::accounts::provider::{Limit, Login, Usage};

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
    last_id: u64,
}

impl AppServer {
    /// Starts `codex app-server` for `call` and introduces the host, so it takes requests.
    fn start(call: &Call, timeout: Duration) -> Result<Self, String> {
        let running = Running::start(call, &["app-server"], true, Instant::now() + timeout)
            .map_err(|e| format!("Codex could not be asked: {e}"))?;
        let mut server = Self {
            running,
            timeout,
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

    /// Returns the reply to `method` as Codex wrote it, skipping notifications.
    fn request(&mut self, method: &str, params: Option<Value>) -> Result<String, String> {
        self.last_id += 1;
        let mut message = json!({"id": self.last_id, "method": method});
        if let Some(params) = params {
            message["params"] = params;
        }
        self.send(&message)?;
        loop {
            let line = match self.running.recv() {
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
                return Err(format!("Codex refused the check: {}", spoken(text)));
            }
            return Ok(line);
        }
    }
}

/// Returns who the folder of `call` is signed in as.
pub(super) fn login(call: &Call, timeout: Duration) -> Result<Login, String> {
    let reply = AppServer::start(call, timeout)?.request("account/read", Some(json!({})))?;
    Ok(login_of(&result(&reply)))
}

/// Returns the limits of the account `call` runs on.
pub(super) fn usage(call: &Call, timeout: Duration, now: f64) -> Result<Usage, String> {
    let reply = AppServer::start(call, timeout)?.request("account/rateLimits/read", None)?;
    usage_of(&reply, now)
}

/// Returns a reply's `result`, or an empty object when it holds none.
fn result(reply: &str) -> Value {
    serde_json::from_str::<Value>(reply)
        .ok()
        .and_then(|r| r.get("result").filter(|r| r.is_object()).cloned())
        .unwrap_or_else(|| json!({}))
}

/// Returns who an `account/read` result names. An API key counts as signed in, unnamed.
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
            "API key".to_string()
        },
        expires_at: None,
        subscribed_at: None,
    }
}

/// The keys of a JSON object in the order Codex wrote them, which a `Value` does not keep.
/// Anything but an object has none.
#[derive(Default)]
struct KeyOrder(Vec<String>);

impl<'de> Deserialize<'de> for KeyOrder {
    fn deserialize<D: Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        deserializer.deserialize_any(KeyOrderVisitor)
    }
}

struct KeyOrderVisitor;

impl<'de> Visitor<'de> for KeyOrderVisitor {
    type Value = KeyOrder;

    fn expecting(&self, f: &mut fmt::Formatter) -> fmt::Result {
        f.write_str("any JSON value")
    }

    fn visit_map<A: MapAccess<'de>>(self, mut map: A) -> Result<KeyOrder, A::Error> {
        let mut keys = Vec::new();
        while let Some((key, IgnoredAny)) = map.next_entry::<String, IgnoredAny>()? {
            keys.push(key);
        }
        Ok(KeyOrder(keys))
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<KeyOrder, A::Error> {
        while seq.next_element::<IgnoredAny>()?.is_some() {}
        Ok(KeyOrder::default())
    }

    fn visit_bool<E>(self, _: bool) -> Result<KeyOrder, E> {
        Ok(KeyOrder::default())
    }

    fn visit_i64<E>(self, _: i64) -> Result<KeyOrder, E> {
        Ok(KeyOrder::default())
    }

    fn visit_u64<E>(self, _: u64) -> Result<KeyOrder, E> {
        Ok(KeyOrder::default())
    }

    fn visit_f64<E>(self, _: f64) -> Result<KeyOrder, E> {
        Ok(KeyOrder::default())
    }

    fn visit_str<E>(self, _: &str) -> Result<KeyOrder, E> {
        Ok(KeyOrder::default())
    }

    fn visit_unit<E>(self) -> Result<KeyOrder, E> {
        Ok(KeyOrder::default())
    }
}

#[derive(Default, Deserialize)]
struct ReplyOrder {
    #[serde(default)]
    result: ResultOrder,
}

#[derive(Default, Deserialize)]
struct ResultOrder {
    #[serde(default, rename = "rateLimitsByLimitId")]
    by_id: KeyOrder,
}

/// Returns the limits of an `account/rateLimits/read` reply, as Codex wrote it.
fn usage_of(reply: &str, now: f64) -> Result<Usage, String> {
    let result = result(reply);
    let order = serde_json::from_str::<ReplyOrder>(reply)
        .unwrap_or_default()
        .result
        .by_id
        .0;
    let by_id = &result["rateLimitsByLimitId"];
    let mut snapshots: Vec<(&str, &Value)> = if by_id.as_object().is_some_and(|m| !m.is_empty()) {
        order.iter().map(|id| (id.as_str(), &by_id[id])).collect()
    } else {
        vec![(MAIN_LIMIT, &result["rateLimits"])]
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

/// Whether Python would take `value` as true.
fn truthy(value: &Value) -> bool {
    match value {
        Value::Null => false,
        Value::Bool(b) => *b,
        Value::Number(n) => n.as_f64() != Some(0.0),
        Value::String(s) => !s.is_empty(),
        Value::Array(a) => !a.is_empty(),
        Value::Object(o) => !o.is_empty(),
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
        let usage = usage_of(reply, 5.0).unwrap();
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
        let usage = usage_of(main_only, 0.0).unwrap();
        assert_eq!(
            (usage.limits[0].id.as_str(), usage.limits[0].label.as_str()),
            ("2880m", "2 days")
        );
        assert!(
            usage_of(r#"{"result": {}}"#, 0.0)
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
