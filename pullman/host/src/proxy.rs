//! Forwards a repo's requests to its board, as the board's own page would send them.

use bytes::Bytes;
use http_body_util::BodyExt;
use http_body_util::combinators::BoxBody;
use hyper::body::Incoming;
use hyper::header::{self, HeaderMap, HeaderName, HeaderValue};
use hyper::{Request, Response, Uri};
use hyper_util::client::legacy::Client;
use hyper_util::client::legacy::connect::HttpConnector;

use crate::auth::TOKEN_HEADER;
use crate::boards::Live;

pub(crate) type Body = BoxBody<Bytes, hyper::Error>;
pub(crate) type Upstream = Client<HttpConnector, Incoming>;

/// Headers that describe one hop of a connection, never the request itself.
const HOP_BY_HOP: [&str; 8] = [
    "connection",
    "keep-alive",
    "proxy-authenticate",
    "proxy-authorization",
    "te",
    "trailer",
    "transfer-encoding",
    "upgrade",
];

/// Sends `req` to board `name` at `path_and_query` and returns the board's answer, streamed.
pub(crate) async fn forward(
    client: &Upstream,
    mut req: Request<Incoming>,
    name: &str,
    live: &Live,
    path_and_query: &str,
) -> Result<Response<Body>, String> {
    let uri: Uri = format!("http://127.0.0.1:{}{path_and_query}", live.port)
        .parse()
        .map_err(|e| format!("{path_and_query} is not a path: {e}"))?;
    *req.uri_mut() = uri;
    to_board(req.headers_mut(), live)?;
    let res = client
        .request(req)
        .await
        .map_err(|e| format!("the {name} board is not answering: {e}"))?;
    let (mut parts, body) = res.into_parts();
    from_board(&mut parts.headers, name);
    Ok(Response::from_parts(parts, body.boxed()))
}

/// Makes the browser's headers the ones the board expects from its own page: its own
/// `Host` and `Origin`, and its token instead of the host's cookie.
fn to_board(headers: &mut HeaderMap, live: &Live) -> Result<(), String> {
    let had_origin = headers.contains_key(header::ORIGIN);
    strip_hop_by_hop(headers);
    for name in [header::COOKIE, header::ORIGIN, header::REFERER] {
        headers.remove(name);
    }
    let authority = format!("127.0.0.1:{}", live.port);
    let value = |text: &str| {
        HeaderValue::from_str(text)
            .map_err(|_| "the board's lock file holds a bad token".to_string())
    };
    headers.insert(header::HOST, value(&authority)?);
    headers.insert(HeaderName::from_static(TOKEN_HEADER), value(&live.token)?);
    // The host checked the browser's `Origin` already. The board checks it again against its own.
    if had_origin {
        headers.insert(header::ORIGIN, value(&format!("http://{authority}"))?);
    }
    Ok(())
}

/// Keeps the board's answer inside the repo's path on the host. The board's own cookie is
/// dropped, since the browser holds the host's.
fn from_board(headers: &mut HeaderMap, name: &str) {
    strip_hop_by_hop(headers);
    headers.remove(header::SET_COOKIE);
    let moved = headers
        .get(header::LOCATION)
        .and_then(|v| v.to_str().ok())
        .filter(|l| l.starts_with('/') && !l.starts_with("//"))
        .and_then(|l| HeaderValue::from_str(&format!("/b/{name}{l}")).ok());
    if let Some(location) = moved {
        headers.insert(header::LOCATION, location);
    }
}

fn strip_hop_by_hop(headers: &mut HeaderMap) {
    for name in HOP_BY_HOP {
        headers.remove(name);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn live() -> Live {
        Live {
            port: 8712,
            token: "board-tok".into(),
        }
    }

    #[test]
    fn a_request_reaches_the_board_as_its_own_page_would_send_it() {
        let mut h = HeaderMap::new();
        h.insert(header::HOST, HeaderValue::from_static("127.0.0.1:8699"));
        h.insert(
            header::COOKIE,
            HeaderValue::from_static("pullman_host=sess"),
        );
        h.insert(
            header::ORIGIN,
            HeaderValue::from_static("http://127.0.0.1:8699"),
        );
        h.insert(
            header::REFERER,
            HeaderValue::from_static("http://127.0.0.1:8699/b/rocket/"),
        );
        h.insert(header::CONNECTION, HeaderValue::from_static("keep-alive"));
        h.insert(
            header::CONTENT_TYPE,
            HeaderValue::from_static("application/json"),
        );
        to_board(&mut h, &live()).unwrap();
        assert_eq!(h[header::HOST], "127.0.0.1:8712");
        assert_eq!(h[TOKEN_HEADER], "board-tok");
        assert_eq!(h[header::ORIGIN], "http://127.0.0.1:8712");
        assert_eq!(h[header::CONTENT_TYPE], "application/json");
        for gone in [header::COOKIE, header::REFERER, header::CONNECTION] {
            assert!(!h.contains_key(&gone), "{gone} still sent");
        }
        let mut plain = HeaderMap::new();
        to_board(&mut plain, &live()).unwrap();
        assert!(
            !plain.contains_key(header::ORIGIN),
            "no Origin is made up for a request without one"
        );
        let bad = Live {
            port: 1,
            token: "a\nb".into(),
        };
        assert!(to_board(&mut HeaderMap::new(), &bad).is_err());
    }

    #[test]
    fn the_answer_stays_inside_the_repo_path() {
        let mut h = HeaderMap::new();
        h.insert(
            header::SET_COOKIE,
            HeaderValue::from_static("pullman_rocket=x; Path=/"),
        );
        h.insert(header::LOCATION, HeaderValue::from_static("/?pr=4"));
        h.insert(
            header::TRANSFER_ENCODING,
            HeaderValue::from_static("chunked"),
        );
        from_board(&mut h, "rocket");
        assert_eq!(h[header::LOCATION], "/b/rocket/?pr=4");
        assert!(!h.contains_key(header::SET_COOKIE));
        assert!(!h.contains_key(header::TRANSFER_ENCODING));
        for kept in ["https://github.com/a/b", "//cdn.example/x"] {
            let mut h = HeaderMap::new();
            h.insert(header::LOCATION, HeaderValue::from_static(kept));
            from_board(&mut h, "rocket");
            assert_eq!(h[header::LOCATION], kept);
        }
    }
}
