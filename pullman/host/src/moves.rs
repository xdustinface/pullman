//! Tells every running board of a switch the host made, so each moves its own sessions onto
//! the new account. A board that is not reached takes the switch on from the shared list at
//! its next poll, so asking only makes the move start sooner.

use std::path::Path;
use std::time::Duration;

use bytes::Bytes;
use http_body_util::{BodyExt, Full, Limited};
use hyper::header;
use hyper::{Method, Request, StatusCode};
use hyper_util::client::legacy::Client;
use hyper_util::client::legacy::connect::HttpConnector;
use hyper_util::rt::TokioExecutor;
use serde_json::{Value, json};
use tokio::task::JoinSet;
use tokio::time;

use crate::auth::TOKEN_HEADER;
use crate::boards::{self, Live};

/// How long a board may take to answer.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(5);
const MAX_ANSWER_BYTES: usize = 4096;
const PATH: &str = "/api/account/moved";

type Asker = Client<HttpConnector, Full<Bytes>>;

/// What a board said when asked to move its sessions.
#[derive(Clone, Debug, PartialEq)]
pub(crate) enum Answer {
    /// It moves this many running sessions.
    Moving(u64),
    /// It refused, saying why.
    Refused(String),
    /// It did not answer in time, or does not know the request.
    Silent,
}

/// Asks every running board at once to move its sessions of `provider` off the account called
/// `previous`, which is None when none was in use. Returns each board's answer, by board name.
pub(crate) async fn ask_boards(
    state_root: &Path,
    provider: &str,
    previous: Option<&str>,
) -> Vec<(String, Answer)> {
    let client: Asker = Client::builder(TokioExecutor::new()).build_http();
    let body = Bytes::from(json!({ "provider": provider, "previous": previous }).to_string());
    let mut asking = JoinSet::new();
    for board in boards::scan(state_root) {
        let Some(live) = board.live else {
            continue;
        };
        let client = client.clone();
        let body = body.clone();
        asking.spawn(async move {
            let answer = time::timeout(ANSWER_TIMEOUT, ask(&client, &live, body))
                .await
                .unwrap_or(Answer::Silent);
            (board.name, answer)
        });
    }
    let mut answers = Vec::new();
    while let Some(done) = asking.join_next().await {
        if let Ok(answer) = done {
            answers.push(answer);
        }
    }
    answers.sort_by(|a, b| a.0.cmp(&b.0));
    answers
}

async fn ask(client: &Asker, live: &Live, body: Bytes) -> Answer {
    let authority = format!("127.0.0.1:{}", live.port);
    let Ok(req) = Request::builder()
        .method(Method::POST)
        .uri(format!("http://{authority}{PATH}"))
        .header(header::HOST, &authority)
        .header(TOKEN_HEADER, &live.token)
        .header(header::CONTENT_TYPE, "application/json")
        .body(Full::new(body))
    else {
        return Answer::Refused("its lock file holds a bad token".to_string());
    };
    let Ok(res) = client.request(req).await else {
        return Answer::Silent;
    };
    let status = res.status();
    let Ok(read) = Limited::new(res.into_body(), MAX_ANSWER_BYTES)
        .collect()
        .await
    else {
        return Answer::Silent;
    };
    let reply: Value = serde_json::from_slice(&read.to_bytes()).unwrap_or(Value::Null);
    if status.is_success() {
        return Answer::Moving(reply["moving"].as_u64().unwrap_or(0));
    }
    // A board older than the request does not know it, and takes the switch on at its poll.
    match reply["error"].as_str() {
        Some(why) if status != StatusCode::NOT_FOUND => Answer::Refused(why.to_string()),
        _ => Answer::Silent,
    }
}

/// Says what a switch to the account called `name` did on the boards that gave `answers`.
pub(crate) fn summary(name: &str, answers: &[(String, Answer)]) -> String {
    let mut message = format!("switched to {name}");
    let moving: Vec<(&str, u64)> = answers
        .iter()
        .filter_map(|(board, answer)| match answer {
            Answer::Moving(n) if *n > 0 => Some((board.as_str(), *n)),
            _ => None,
        })
        .collect();
    let total: u64 = moving.iter().map(|(_, n)| n).sum();
    if total > 0 {
        let (count, verb) = if total == 1 {
            ("session", "moves")
        } else {
            ("sessions", "move")
        };
        let boards: Vec<&str> = moving.iter().map(|(board, _)| *board).collect();
        message += &format!(
            ". New sessions start on it now, and the {total} running {count} in {} {verb} over \
             one by one as each finishes what it is doing",
            listed(&boards)
        );
    }
    let silent: Vec<&str> = answers
        .iter()
        .filter(|(_, answer)| *answer == Answer::Silent)
        .map(|(board, _)| board.as_str())
        .collect();
    if !silent.is_empty() {
        let (takes, its) = if silent.len() == 1 {
            ("it takes", "its")
        } else {
            ("they take", "their")
        };
        message += &format!(
            ". {} did not answer, so {takes} the switch on at {its} next poll",
            listed(&silent)
        );
    }
    for (board, answer) in answers {
        if let Answer::Refused(why) = answer {
            message += &format!(". {board} refused: {why}");
        }
    }
    message
}

/// Joins names as a sentence does: "a", "a and b", "a, b and c".
fn listed(names: &[&str]) -> String {
    match names.split_last() {
        Some((last, [])) => (*last).to_string(),
        Some((last, rest)) => format!("{} and {last}", rest.join(", ")),
        None => String::new(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn answers(given: &[(&str, Answer)]) -> Vec<(String, Answer)> {
        given
            .iter()
            .map(|(board, answer)| (board.to_string(), answer.clone()))
            .collect()
    }

    #[test]
    fn a_summary_counts_the_moving_sessions_and_names_the_boards_not_reached() {
        let cases = [
            (vec![], "switched to w@x"),
            (
                vec![("a", Answer::Moving(0)), ("b", Answer::Moving(0))],
                "switched to w@x",
            ),
            (
                vec![("a", Answer::Moving(1))],
                "switched to w@x. New sessions start on it now, and the 1 running session in a \
                 moves over one by one as each finishes what it is doing",
            ),
            (
                vec![
                    ("a", Answer::Moving(2)),
                    ("b", Answer::Moving(0)),
                    ("c", Answer::Moving(1)),
                    ("d", Answer::Silent),
                ],
                "switched to w@x. New sessions start on it now, and the 3 running sessions in a \
                 and c move over one by one as each finishes what it is doing. d did not answer, \
                 so it takes the switch on at its next poll",
            ),
            (
                vec![
                    ("a", Answer::Silent),
                    (
                        "b",
                        Answer::Refused("accounts are off in the board config".to_string()),
                    ),
                    ("c", Answer::Silent),
                    ("d", Answer::Silent),
                ],
                "switched to w@x. a, c and d did not answer, so they take the switch on at their \
                 next poll. b refused: accounts are off in the board config",
            ),
        ];
        for (given, said) in cases {
            assert_eq!(summary("w@x", &answers(&given)), said);
        }
    }
}
