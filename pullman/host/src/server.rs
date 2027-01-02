//! The host's routes: every board's page under `/b/<name>/`, and the boards' list.

use std::collections::HashMap;
use std::convert::Infallible;
use std::path::PathBuf;
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::time::{Duration, Instant};

use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::body::Incoming;
use hyper::header::{self, HeaderMap, HeaderValue};
use hyper::{Method, Request, Response, StatusCode};
use serde::de::DeserializeOwned;
use serde::{Deserialize, Serialize};
use serde_json::json;

use crate::MACHINE_CONFIG;
use crate::accounts::{Accounts, Switch};
use crate::auth::{self, APP_KEY_FILE, APP_PARAM, Secrets, TOKEN_HEADER, TOKEN_PARAM};
use crate::boards::{self, Board};
use crate::machine::{Machine, Refusal};
use crate::moves;
use crate::proxy::{self, Body, Upstream};
use crate::settings;

/// How long a board the host started may take to claim its lock before it is started again.
const START_GRACE: Duration = Duration::from_secs(30);
const MAX_BODY_BYTES: usize = 4096;
/// The host serves its own styles and scripts. Only the launch page also reads board readiness.
const PAGE_POLICY: &str = "default-src 'none'; style-src 'self'; script-src 'self'; form-action 'none'; frame-ancestors 'none'";
/// Compiled in, so the host's pages look like the board's while no board runs.
const BOARD_CSS: &str = include_str!("../../web/board.css");
const LAUNCH_JS: &str = include_str!("../../web/js/launch.js");
const THEME_JS: &str = include_str!("../../web/js/theme.js");

pub(crate) struct Host {
    pub(crate) state_root: PathBuf,
    pub(crate) port: u16,
    pub(crate) secrets: Secrets,
    pub(crate) client: Upstream,
    pub(crate) python: String,
    /// Published apps start stopped boards on the installed version.
    pub(crate) bundled: Option<PathBuf>,
    /// Where a started board's output goes.
    pub(crate) logs: PathBuf,
    /// When the host last started each board.
    pub(crate) started: Mutex<HashMap<String, Instant>>,
    /// The hidden repo that has a tab for now. Only in memory, so a new host starts without one.
    pub(crate) peek: Mutex<Option<Peek>>,
    pub(crate) machine: Arc<Machine>,
    pub(crate) accounts: Arc<Accounts>,
}

pub(crate) async fn handle(
    req: Request<Incoming>,
    host: Arc<Host>,
) -> Result<Response<Body>, Infallible> {
    Ok(answer(req, &host).await)
}

async fn answer(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let headers = req.headers();
    if !auth::host_ok(text(headers, header::HOST.as_str()), host.port) {
        return error(StatusCode::FORBIDDEN, "unexpected Host header");
    }
    let path = req.uri().path().to_string();
    // The page's own look, which holds no secret, so the locked page can use it too.
    match path.as_str() {
        "/host/board.css" => return asset("text/css; charset=utf-8", BOARD_CSS),
        "/host/theme.js" => {
            let script = theme_script(settings::mode(&host.state_root));
            return asset("text/javascript; charset=utf-8", &script);
        }
        _ => {}
    }
    let query = req.uri().query().unwrap_or("").to_string();
    let query_token = param(&query, TOKEN_PARAM);
    let admitted = host.secrets.admits(
        text(headers, TOKEN_HEADER),
        query_token,
        text(headers, header::COOKIE.as_str()),
    );
    if !admitted {
        return if wants_html(headers) {
            locked()
        } else {
            error(StatusCode::UNAUTHORIZED, "missing or wrong host token")
        };
    }
    // The URL token is swapped for the cookie, so the secret leaves the address bar and history.
    if query_token.is_some_and(|t| host.secrets.is_token(t)) && req.method() == Method::GET {
        let rest = without(&without(&query, TOKEN_PARAM), APP_PARAM);
        let mut res = redirect(StatusCode::FOUND, &with_query(&path, &rest));
        insert(
            res.headers_mut(),
            header::SET_COOKIE,
            &host.secrets.set_cookie(),
        );
        // The desktop app's key becomes a cookie of its own the same way.
        if let (Some(given), Some(key)) = (param(&query, APP_PARAM), app_key(host))
            && auth::same(given, &key)
            && let Ok(value) = HeaderValue::from_str(&auth::app_cookie(&key))
        {
            res.headers_mut().append(header::SET_COOKIE, value);
        }
        return res;
    }
    if is_page(req.method(), &path, headers)
        && host.machine.desktop_only()
        && !auth::from_app(
            text(headers, header::COOKIE.as_str()),
            app_key(host).as_deref(),
        )
    {
        return desktop_only();
    }
    let reads = matches!(*req.method(), Method::GET | Method::HEAD);
    if !reads && !auth::origin_ok(text(headers, header::ORIGIN.as_str()), host.port) {
        return error(StatusCode::FORBIDDEN, "that Origin is not this host");
    }
    match (req.method(), path.as_str()) {
        (&Method::GET, "/") => home(host),
        (&Method::GET, "/host/launch.js") => asset("text/javascript; charset=utf-8", LAUNCH_JS),
        (&Method::GET, "/host/api/boards") => json_response(
            StatusCode::OK,
            &json!({
                "boards": boards::scan(&host.state_root),
                "peek": *peek(host),
            }),
        ),
        (&Method::GET, "/host/api/machine") => machine_route(host).await,
        (&Method::GET, "/host/api/accounts") => accounts_route(host).await,
        (&Method::POST, "/host/api/accounts") => account_action_route(req, host).await,
        (&Method::POST, "/host/api/start") => start_route(req, host).await,
        (&Method::POST, "/host/api/hidden") => hidden_route(req, host).await,
        (&Method::POST, "/host/api/peek") => peek_route(req, host).await,
        (&Method::POST, "/host/api/order") => order_route(req, host).await,
        (&Method::POST, "/host/api/lanes") => lanes_route(req, host).await,
        (&Method::POST, "/host/api/reprioritize") => reprioritize_route(req, host).await,
        (&Method::POST, "/host/api/next") => next_route(req, host).await,
        (&Method::POST, "/host/api/stop") => stop_route(req, host).await,
        _ => match path.strip_prefix("/b/").map(|rest| rest.split_once('/')) {
            // The page loads its files relative to its own path, so that path ends in a slash.
            Some(None) => redirect(
                StatusCode::PERMANENT_REDIRECT,
                &with_query(&format!("{path}/"), &query),
            ),
            Some(Some((name, rest))) => {
                let (name, tail) = (name.to_string(), with_query(&format!("/{rest}"), &query));
                board_route(req, host, &name, &tail).await
            }
            None => error(StatusCode::NOT_FOUND, "no such route on the host"),
        },
    }
}

/// Whether the request asks for a page a person sees: the home or a repo's page. Every other
/// route, such as a board's API that tools call with the token, is never kept to the app.
fn is_page(method: &Method, path: &str, headers: &HeaderMap) -> bool {
    let repo = path
        .strip_prefix("/b/")
        .and_then(|rest| rest.strip_suffix('/'))
        .is_some_and(|name| !name.is_empty() && !name.contains('/'));
    matches!(*method, Method::GET | Method::HEAD) && (path == "/" || repo) && wants_html(headers)
}

fn app_key(host: &Host) -> Option<String> {
    auth::read_app_key(&host.state_root.join(APP_KEY_FILE))
}

fn with_query(path: &str, query: &str) -> String {
    if query.is_empty() {
        path.to_string()
    } else {
        format!("{path}?{query}")
    }
}

/// Opens the first running board the bar shows, else the one that started last, which the
/// host is starting. Says why when the bar shows none.
fn home(host: &Host) -> Response<Body> {
    let boards = boards::scan(&host.state_root);
    let shown = || boards.iter().filter(|b| !b.hidden);
    let last = |b: &&Board| b.started_at.unwrap_or(0.0);
    let pick = shown()
        .find(|b| b.running)
        .or_else(|| shown().max_by(|a, b| last(a).total_cmp(&last(b))));
    if let Some(board) = pick {
        // Only a visit through home gets the full splash. Repo tabs open the plain URL.
        return redirect(StatusCode::FOUND, &format!("/b/{}/?launch=1", board.name));
    }
    let list: String = boards
        .iter()
        .map(|b| format!("<li><a href=\"/b/{0}/\">{0}</a></li>", escape(&b.name)))
        .collect();
    let body = if list.is_empty() {
        "<p>No board has run on this machine yet. Start one with <code>pullman</code> in a repo's checkout.</p>".to_string()
    } else {
        format!(
            "<p>Every repo is off the bar. Open one, and pin its tab to keep it there:</p><ul>{list}</ul>"
        )
    };
    page(StatusCode::OK, "Pullman", &body)
}

async fn board_route(
    req: Request<Incoming>,
    host: &Host,
    name: &str,
    tail: &str,
) -> Response<Body> {
    let Some(board) = find(host, name) else {
        return error(
            StatusCode::NOT_FOUND,
            &format!("no board called {name} has run on this machine"),
        );
    };
    let Some(live) = &board.live else {
        // Opening a stopped board's page starts it, and the splash waits for its lock.
        if req.method() == Method::GET
            && tail.split('?').next() == Some("/")
            && wants_html(req.headers())
        {
            return match start(host, &board) {
                Ok(()) => starting(),
                Err(why) => page(
                    StatusCode::SERVICE_UNAVAILABLE,
                    "Pullman",
                    &format!("<p>{}</p>", escape(&why)),
                ),
            };
        }
        return error(
            StatusCode::SERVICE_UNAVAILABLE,
            &format!("the {name} board is not running"),
        );
    };
    match proxy::forward(&host.client, req, name, live, tail).await {
        Ok(res) => res,
        Err(why) => error(StatusCode::BAD_GATEWAY, &why),
    }
}

async fn machine_route(host: &Host) -> Response<Body> {
    let machine = host.machine.clone();
    match tokio::task::spawn_blocking(move || machine.read()).await {
        Ok(reading) => json_response(StatusCode::OK, &reading),
        Err(e) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("reading the machine failed: {e}"),
        ),
    }
}

/// The agent accounts, read once for every repo. A read starts the checks that are due.
async fn accounts_route(host: &Host) -> Response<Body> {
    let accounts = host.accounts.clone();
    match tokio::task::spawn_blocking(move || accounts.read()).await {
        Ok(reading) => json_response(StatusCode::OK, &reading),
        Err(e) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("reading the accounts failed: {e}"),
        ),
    }
}

#[derive(Deserialize)]
struct AccountRequest {
    op: String,
    #[serde(default)]
    provider: String,
    #[serde(default)]
    account: String,
    /// A sign-in code or an API key the page pasted. It goes to the sign-in waiting for it and
    /// nowhere else.
    #[serde(default)]
    code: String,
    /// Whether an account to add pays by API usage.
    #[serde(default)]
    api: bool,
}

/// Does what the page asks of the accounts: `refresh` checks them all, `use` switches one in,
/// and `add`, `sign_in`, `code`, `cancel` and `remove` sign in and out as a board does.
async fn account_action_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let AccountRequest {
        op,
        provider,
        account,
        code,
        api,
    } = match json_body(
        req,
        "{\"op\": \"<action>\"}, with the \"provider\", \"account\" or \"code\" it needs",
    )
    .await
    {
        Ok(body) => body,
        Err(res) => return res,
    };
    match op.as_str() {
        "refresh" => refresh_route(host).await,
        "use" => use_route(host, provider, account).await,
        _ => {
            let accounts = host.accounts.clone();
            let done = tokio::task::spawn_blocking(move || {
                accounts.act(&op, &provider, &account, &code, api)
            })
            .await;
            match done {
                Ok(Ok(message)) => {
                    json_response(StatusCode::OK, &json!({ "ok": true, "message": message }))
                }
                Ok(Err(refusal)) => refused(refusal),
                Err(e) => error(
                    StatusCode::INTERNAL_SERVER_ERROR,
                    &format!("the account action failed: {e}"),
                ),
            }
        }
    }
}

async fn refresh_route(host: &Host) -> Response<Body> {
    let accounts = host.accounts.clone();
    match tokio::task::spawn_blocking(move || accounts.refresh()).await {
        Ok(started) => {
            let message = if started {
                "checking every account's limits"
            } else {
                "a limits check is already running"
            };
            json_response(StatusCode::OK, &json!({ "ok": true, "message": message }))
        }
        Err(e) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("checking the accounts failed: {e}"),
        ),
    }
}

/// Switches the account every board starts sessions on, then asks each running board to move
/// the sessions it runs. A board that is not reached takes the switch on at its next poll.
async fn use_route(host: &Host, provider: String, account: String) -> Response<Body> {
    let accounts = host.accounts.clone();
    let wanted = provider.clone();
    let made = tokio::task::spawn_blocking(move || accounts.switch(&wanted, &account)).await;
    let message = match made {
        Ok(Ok(Switch::Kept(message))) => message,
        Ok(Ok(Switch::Made { name, previous })) => {
            let answers = moves::ask_boards(&host.state_root, &provider, previous.as_deref()).await;
            moves::summary(&name, &answers)
        }
        Ok(Err(why)) => return error(StatusCode::CONFLICT, &why),
        Err(e) => {
            return error(
                StatusCode::INTERNAL_SERVER_ERROR,
                &format!("switching the account failed: {e}"),
            );
        }
    };
    json_response(StatusCode::OK, &json!({ "ok": true, "message": message }))
}

#[derive(Deserialize)]
struct StartRequest {
    name: String,
}

async fn start_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let StartRequest { name } = match json_body(req, "{\"name\": \"<board>\"}").await {
        Ok(body) => body,
        Err(res) => return res,
    };
    let Some(board) = find(host, &name) else {
        return error(
            StatusCode::NOT_FOUND,
            &format!("no board called {name} has run on this machine"),
        );
    };
    if board.running {
        return json_response(StatusCode::OK, &json!({ "ok": true, "running": true }));
    }
    match start(host, &board) {
        Ok(()) => json_response(
            StatusCode::ACCEPTED,
            &json!({ "ok": true, "running": false }),
        ),
        Err(why) => error(StatusCode::CONFLICT, &why),
    }
}

#[derive(Deserialize)]
struct HiddenRequest {
    name: String,
    hidden: bool,
}

async fn hidden_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let HiddenRequest { name, hidden } =
        match json_body(req, "{\"name\": \"<board>\", \"hidden\": true}").await {
            Ok(body) => body,
            Err(res) => return res,
        };
    if hidden && find(host, &name).is_none() {
        return error(
            StatusCode::NOT_FOUND,
            &format!("no board called {name} has run on this machine"),
        );
    }
    match boards::set_hidden(&host.state_root, &name, hidden) {
        Ok(()) => {
            if !hidden {
                peek(host).take_if(|open| open.name == name);
            }
            let message = if hidden {
                format!("{name} is hidden from the bar")
            } else {
                format!("{name} is back on the bar")
            };
            json_response(
                StatusCode::OK,
                &json!({ "ok": true, "hidden": hidden, "message": message }),
            )
        }
        Err(why) => error(StatusCode::CONFLICT, &why),
    }
}

/// A hidden repo open for now, and the repo that closing its tab goes back to.
#[derive(Deserialize, Serialize)]
pub(crate) struct Peek {
    name: String,
    from: Option<String>,
}

#[derive(Deserialize)]
struct PeekRequest {
    peek: Option<Peek>,
}

fn peek(host: &Host) -> MutexGuard<'_, Option<Peek>> {
    host.peek.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Gives one hidden repo a tab in every window, in place of the last one, or closes it.
async fn peek_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let shape = "{\"peek\": {\"name\": \"<board>\", \"from\": \"<board>\"}}, or null to close it";
    let PeekRequest { peek: wanted } = match json_body(req, shape).await {
        Ok(body) => body,
        Err(res) => return res,
    };
    if let Some(Peek { name, .. }) = &wanted
        && find(host, name).is_none()
    {
        return error(
            StatusCode::NOT_FOUND,
            &format!("no board called {name} has run on this machine"),
        );
    }
    *peek(host) = wanted;
    json_response(StatusCode::OK, &json!({ "ok": true }))
}

#[derive(Deserialize)]
struct OrderRequest {
    order: Vec<String>,
}

/// Keeps the order the page's tabs were dragged into.
async fn order_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let OrderRequest { order } = match json_body(req, "{\"order\": [\"<board>\"]}").await {
        Ok(body) => body,
        Err(res) => return res,
    };
    match boards::set_order(&host.state_root, order) {
        Ok(()) => json_response(StatusCode::OK, &json!({ "ok": true })),
        Err(why) => error(StatusCode::CONFLICT, &why),
    }
}

#[derive(Deserialize)]
struct LanesRequest {
    pool: String,
    lanes: i64,
    #[serde(default)]
    stop: Vec<i64>,
}

/// Sets how many lanes of a machine pool builds may use, for every repo at once.
async fn lanes_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let LanesRequest { pool, lanes, stop } = match json_body(
        req,
        "{\"pool\": \"<pool>\", \"lanes\": <count>, \"stop\": [<lane>]}",
    )
    .await
    {
        Ok(body) => body,
        Err(res) => return res,
    };
    let machine = host.machine.clone();
    // Stopping a build waits for it to end, which takes seconds.
    match tokio::task::spawn_blocking(move || machine.set_lanes(&pool, lanes, &stop)).await {
        Ok(Ok(report)) => json_response(StatusCode::OK, &report),
        Ok(Err(refusal)) => refused(refusal),
        Err(e) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("setting the lanes failed: {e}"),
        ),
    }
}

#[derive(Deserialize)]
struct ReprioritizeRequest {
    pool: String,
    pid: u64,
    arrival: u64,
    priority: String,
}

/// Moves a queued run of a machine pool up or down the queue, from any repo's page.
async fn reprioritize_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let ReprioritizeRequest {
        pool,
        pid,
        arrival,
        priority,
    } = match json_body(
        req,
        "{\"pool\": \"<pool>\", \"pid\": <pid>, \"arrival\": <epoch>, \"priority\": \"high\"}",
    )
    .await
    {
        Ok(body) => body,
        Err(res) => return res,
    };
    let machine = host.machine.clone();
    let moved = tokio::task::spawn_blocking(move || {
        machine.reprioritize(&pool, &pid.to_string(), &arrival.to_string(), &priority)
    })
    .await;
    match moved {
        Ok(Ok(message)) => {
            json_response(StatusCode::OK, &json!({ "ok": true, "message": message }))
        }
        Ok(Err(refusal)) => refused(refusal),
        Err(e) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("reprioritizing failed: {e}"),
        ),
    }
}

#[derive(Deserialize)]
struct NextRequest {
    pool: String,
    worktrees: Vec<String>,
}

/// Sets which worktrees a machine pool builds next, in order, from any repo's page.
async fn next_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let shape = "{\"pool\": \"<pool>\", \"worktrees\": [\"<path>\"]}, every pick in order";
    let NextRequest { pool, worktrees } = match json_body(req, shape).await {
        Ok(body) => body,
        Err(res) => return res,
    };
    let machine = host.machine.clone();
    match tokio::task::spawn_blocking(move || machine.set_next(&pool, &worktrees)).await {
        Ok(Ok(message)) => {
            json_response(StatusCode::OK, &json!({ "ok": true, "message": message }))
        }
        Ok(Err(refusal)) => refused(refusal),
        Err(e) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("setting what builds next failed: {e}"),
        ),
    }
}

/// A build to stop, with what tells it from another that took its lane or its pid since.
#[derive(Deserialize)]
#[serde(untagged)]
enum StopRequest {
    Lane {
        pool: String,
        lane: i64,
        pid: i64,
        since: f64,
    },
    Outside {
        pid: i64,
        started: f64,
        command: String,
    },
}

/// Stops the build in a lane, or one that runs without a lane, from any repo's page.
async fn stop_route(req: Request<Incoming>, host: &Host) -> Response<Body> {
    let shape = "{\"pool\": \"<pool>\", \"lane\": <n>, \"pid\": <pid>, \"since\": <epoch>} or \
                 {\"pid\": <pid>, \"started\": <epoch>, \"command\": \"<command>\"}";
    let wanted: StopRequest = match json_body(req, shape).await {
        Ok(body) => body,
        Err(res) => return res,
    };
    let machine = host.machine.clone();
    let stopped = tokio::task::spawn_blocking(move || match wanted {
        StopRequest::Lane {
            pool,
            lane,
            pid,
            since,
        } => machine.stop_lane(&pool, lane, pid, since),
        StopRequest::Outside {
            pid,
            started,
            command,
        } => machine.stop_outside(pid, started, &command),
    })
    .await;
    match stopped {
        Ok(Ok(message)) => {
            json_response(StatusCode::OK, &json!({ "ok": true, "message": message }))
        }
        Ok(Err(refusal)) => refused(refusal),
        Err(e) => error(
            StatusCode::INTERNAL_SERVER_ERROR,
            &format!("stopping the build failed: {e}"),
        ),
    }
}

fn refused(refusal: Refusal) -> Response<Body> {
    match refusal {
        Refusal::Unknown(why) => error(StatusCode::NOT_FOUND, &why),
        Refusal::Invalid(why) => error(StatusCode::BAD_REQUEST, &why),
        Refusal::Failed(why) => error(StatusCode::CONFLICT, &why),
    }
}

/// Reads a POST's JSON body, or answers why it cannot. `shape` says what the body must be.
async fn json_body<T: DeserializeOwned>(
    req: Request<Incoming>,
    shape: &str,
) -> Result<T, Response<Body>> {
    // A form cannot send JSON without a preflight, so a page elsewhere cannot send this.
    if text(req.headers(), header::CONTENT_TYPE.as_str())
        .and_then(|t| t.split(';').next())
        .map(str::trim)
        != Some("application/json")
    {
        return Err(error(
            StatusCode::UNSUPPORTED_MEDIA_TYPE,
            "a POST to the host must be application/json",
        ));
    }
    let Ok(body) = Limited::new(req.into_body(), MAX_BODY_BYTES)
        .collect()
        .await
    else {
        return Err(error(
            StatusCode::BAD_REQUEST,
            "the request body is too large or cut off",
        ));
    };
    serde_json::from_slice(&body.to_bytes()).map_err(|_| {
        error(
            StatusCode::BAD_REQUEST,
            &format!("the request body must be {shape}"),
        )
    })
}

fn find(host: &Host, name: &str) -> Option<Board> {
    boards::scan(&host.state_root)
        .into_iter()
        .find(|b| b.name == name)
}

/// Starts every board the bar shows that is not running, so each repo's asks reach Needs you.
/// A hidden board is left as it is.
pub(crate) fn start_all(host: &Host) {
    for board in boards::scan(&host.state_root) {
        if board.running || board.hidden {
            continue;
        }
        if let Err(why) = start(host, &board) {
            eprintln!("pullman-host: {why}");
        }
    }
}

/// Starts `board` unless the host started it moments ago and it is still coming up.
fn start(host: &Host, board: &Board) -> Result<(), String> {
    let mut started = host
        .started
        .lock()
        .map_err(|_| "the host's start record is broken".to_string())?;
    if started
        .get(&board.name)
        .is_some_and(|at| at.elapsed() < START_GRACE)
    {
        return Ok(());
    }
    boards::start(
        board,
        &host.python,
        host.bundled.as_deref(),
        &host.logs.join(format!("{}.log", board.name)),
    )?;
    started.insert(board.name.clone(), Instant::now());
    Ok(())
}

fn starting() -> Response<Body> {
    let html = "<!doctype html><html lang=en><meta charset=utf-8><title>Pullman</title>\
                <link rel=stylesheet href=/host/board.css><script src=/host/theme.js></script>\
                <main class=boot id=boot role=status data-starting></main>\
                <script src=/host/launch.js></script>";
    html_response(
        StatusCode::ACCEPTED,
        html.to_string(),
        &format!("{PAGE_POLICY}; connect-src 'self'"),
    )
}

fn locked() -> Response<Body> {
    page(
        StatusCode::UNAUTHORIZED,
        "Pullman needs its link once",
        "<p>This browser does not have the host's cookie yet. Open the URL <code>pullman host</code> printed when it started, \
         and this address keeps working from then on.</p>",
    )
}

fn desktop_only() -> Response<Body> {
    page(
        StatusCode::FORBIDDEN,
        "Pullman is set to open only in the desktop app",
        &format!(
            "<p>This browser is not the Pullman app, so the board is not shown here. Open the Pullman app instead.</p>\
             <p>To open Pullman in a browser again, remove <code>only = true</code> under <code>[desktop]</code> \
             in <code>~/{MACHINE_CONFIG}</code>.</p>"
        ),
    )
}

fn page(status: StatusCode, title: &str, body: &str) -> Response<Body> {
    let html = format!(
        "<!doctype html><html lang=en><meta charset=utf-8><title>{title}</title>\
         <link rel=stylesheet href=/host/board.css><script src=/host/theme.js></script>\
         <main class=hostpage><h1>{title}</h1>{body}</main>"
    );
    html_response(status, html, PAGE_POLICY)
}

fn html_response(status: StatusCode, html: String, policy: &str) -> Response<Body> {
    let mut res = respond(status, "text/html; charset=utf-8", html.into_bytes());
    insert(res.headers_mut(), header::CONTENT_SECURITY_POLICY, policy);
    res
}

/// The page's theme script, told the mode every repo shares when there is one.
fn theme_script(mode: Option<&str>) -> String {
    mode.map_or_else(
        || THEME_JS.to_string(),
        |mode| format!("window.BOARD_THEME = {{\"mode\": \"{mode}\"}};\n{THEME_JS}"),
    )
}

fn asset(kind: &str, body: &str) -> Response<Body> {
    respond(StatusCode::OK, kind, body.as_bytes().to_vec())
}

fn error(status: StatusCode, message: &str) -> Response<Body> {
    json_response(status, &json!({ "error": message }))
}

fn json_response(status: StatusCode, value: &serde_json::Value) -> Response<Body> {
    respond(status, "application/json", value.to_string().into_bytes())
}

fn redirect(status: StatusCode, to: &str) -> Response<Body> {
    let mut res = respond(status, "text/plain; charset=utf-8", Vec::new());
    insert(res.headers_mut(), header::LOCATION, to);
    res
}

fn respond(status: StatusCode, kind: &str, body: Vec<u8>) -> Response<Body> {
    let mut res = Response::new(
        Full::new(Bytes::from(body))
            .map_err(|never| match never {})
            .boxed(),
    );
    *res.status_mut() = status;
    insert(res.headers_mut(), header::CONTENT_TYPE, kind);
    insert(res.headers_mut(), header::CACHE_CONTROL, "no-store");
    res
}

fn insert(headers: &mut HeaderMap, name: header::HeaderName, value: &str) {
    if let Ok(value) = HeaderValue::from_str(value) {
        headers.insert(name, value);
    }
}

fn text<'a>(headers: &'a HeaderMap, name: &str) -> Option<&'a str> {
    headers.get(name).and_then(|v| v.to_str().ok())
}

fn wants_html(headers: &HeaderMap) -> bool {
    text(headers, header::ACCEPT.as_str()).is_some_and(|a| a.contains("text/html"))
}

/// Returns the raw value of query parameter `name`. Tokens and board names are URL-safe.
fn param<'a>(query: &'a str, name: &str) -> Option<&'a str> {
    query
        .split('&')
        .find_map(|pair| pair.strip_prefix(name)?.strip_prefix('='))
}

fn without(query: &str, name: &str) -> String {
    query
        .split('&')
        .filter(|pair| !pair.is_empty() && pair.split('=').next() != Some(name))
        .collect::<Vec<_>>()
        .join("&")
}

fn escape(text: &str) -> String {
    text.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
        .replace('"', "&quot;")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_token_is_read_from_the_query_and_dropped_from_it() {
        assert_eq!(param("pr=4&t=abc", "t"), Some("abc"));
        assert_eq!(param("tt=abc", "t"), None);
        assert_eq!(param("", "t"), None);
        assert_eq!(without("t=abc&pr=4&theme=night", "t"), "pr=4&theme=night");
        assert_eq!(without("t=abc", "t"), "");
    }

    #[test]
    fn only_the_home_and_a_repos_page_are_pages() {
        let html = {
            let mut h = HeaderMap::new();
            h.insert(header::ACCEPT, HeaderValue::from_static("text/html,*/*"));
            h
        };
        let page = |method, path| is_page(&method, path, &html);
        assert!(page(Method::GET, "/"));
        assert!(page(Method::GET, "/b/rocket/"));
        assert!(page(Method::HEAD, "/b/rocket/"));
        for path in [
            "/b/rocket",
            "/b//",
            "/b/rocket/api/state",
            "/b/rocket/board.css",
            "/host/api/boards",
        ] {
            assert!(!page(Method::GET, path), "{path}");
        }
        assert!(!page(Method::POST, "/b/rocket/"));
        assert!(!is_page(&Method::GET, "/b/rocket/", &HeaderMap::new()));
    }

    #[test]
    fn a_board_name_is_escaped_in_the_host_pages() {
        assert_eq!(
            escape("<a href=\"x\">&"),
            "&lt;a href=&quot;x&quot;&gt;&amp;"
        );
    }
}
