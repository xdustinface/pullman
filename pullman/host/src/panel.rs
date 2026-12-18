//! A panel as a board's snapshot gives it to the page: what was read, when, and whether it
//! failed. The host answers in the same shape, so the page draws either.

use serde::Serialize;
use serde_json::Value;

#[derive(Serialize)]
pub(crate) struct Panel {
    pub(crate) name: String,
    pub(crate) title: String,
    pub(crate) present: bool,
    pub(crate) ok: bool,
    pub(crate) ts: Option<f64>,
    pub(crate) stale: bool,
    pub(crate) error: Option<String>,
    pub(crate) reason: Option<String>,
    pub(crate) ttl: Option<f64>,
    pub(crate) data: Value,
}

impl Panel {
    pub(crate) fn read(name: String, title: &str, ts: f64, ttl: f64, data: Value) -> Self {
        Self {
            name,
            title: title.to_string(),
            present: true,
            ok: true,
            ts: Some(ts),
            stale: false,
            error: None,
            reason: None,
            ttl: Some(ttl),
            data,
        }
    }

    pub(crate) fn absent(name: &str, title: &str, reason: &str) -> Self {
        Self {
            name: name.to_string(),
            title: title.to_string(),
            present: false,
            ok: false,
            ts: None,
            stale: false,
            error: None,
            reason: Some(reason.to_string()),
            ttl: None,
            data: Value::Null,
        }
    }
}
