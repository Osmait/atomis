//! The session's HTTP proxy: how the page reaches a program run as a server.
//!
//! The program listens on its session's port on loopback (it gets PORT and
//! HOST, and the sandbox lets it bind there and nowhere else). The browser
//! cannot reach that port — on a host like Railway only the Atomis port is
//! public — so `/api/sessions/{id}/http/<path>` forwards the request there:
//! method, path, query, headers and body, and the response straight back.
//!
//! Atomis's own credentials travel in headers of its own, so the program's
//! `Authorization` (a JWT, Basic auth — the things one practises) reaches it
//! untouched: `x-atomis-token` carries the server-wide token, and
//! `x-atomis-session` the session's.

use std::sync::atomic::Ordering;
use std::sync::{Arc, LazyLock};
use std::time::Duration;

use axum::body::Body;
use axum::extract::{Path, Request, State};
use axum::http::{header, HeaderName, HeaderValue, Method, StatusCode, Uri};
use axum::response::{IntoResponse, Response};
use axum::Json;
use hyper_util::client::legacy::connect::HttpConnector;
use hyper_util::client::legacy::Client;
use serde_json::json;

use crate::http::guards::{origin_ok, origin_ok_read};
use crate::state::AppState;

/// A request the program has not answered by then is answered for it.
const PROXY_TIMEOUT: Duration = Duration::from_secs(30);

/// The largest request body forwarded.
pub const MAX_PROXY_BODY_BYTES: usize = 8 * 1024 * 1024;

static CLIENT: LazyLock<Client<HttpConnector, Body>> = LazyLock::new(|| {
    Client::builder(hyper_util::rt::TokioExecutor::new()).build(HttpConnector::new())
});

/// Headers about this hop, not the message: never forwarded either way.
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

fn forwardable(name: &HeaderName) -> bool {
    let name = name.as_str();
    !HOP_BY_HOP.contains(&name) && name != "host" && !name.starts_with("x-atomis-")
}

/// `/api/sessions/{id}/http`: the program's root.
pub(crate) async fn http_proxy_root(
    state: State<Arc<AppState>>,
    Path(id): Path<String>,
    request: Request,
) -> Response {
    forward(state, id, String::new(), request).await
}

/// `/api/sessions/{id}/http/{*path}`.
pub(crate) async fn http_proxy(
    state: State<Arc<AppState>>,
    Path((id, path)): Path<(String, String)>,
    request: Request,
) -> Response {
    forward(state, id, path, request).await
}

/// Atomis's own answer, marked so the page can tell it from the
/// program's: a 502 here means nothing listened, not a 502 the program sent.
fn refuse(status: StatusCode, error: &str) -> Response {
    (
        status,
        [(HeaderName::from_static("x-atomis-proxy-error"), HeaderValue::from_static("1"))],
        Json(json!({ "error": error })),
    )
        .into_response()
}

async fn forward(State(state): State<Arc<AppState>>, id: String, path: String, request: Request) -> Response {
    let headers = request.headers();
    let safe = matches!(*request.method(), Method::GET | Method::HEAD | Method::OPTIONS);
    let origin = if safe { origin_ok_read(&state, headers) } else { origin_ok(&state, headers) };
    let header = |name: &str| headers.get(name).and_then(|value| value.to_str().ok());
    let bearer = header("x-atomis-token").map(|token| format!("Bearer {token}"));
    if !origin || !crate::util::token_ok(state.access_token.as_deref(), bearer.as_deref(), None) {
        return refuse(StatusCode::FORBIDDEN, "Not allowed");
    }
    let Some(session) = state
        .sessions
        .authenticate(&id, header("x-atomis-session").unwrap_or_default())
        .await
    else {
        return refuse(StatusCode::NOT_FOUND, "Unknown session");
    };
    session.last_http_ms.store(crate::util::now_ms(), Ordering::Relaxed);

    let port = session.http_port;
    let query = request.uri().query().map(|query| format!("?{query}")).unwrap_or_default();
    let Ok(target) = format!("http://127.0.0.1:{port}/{path}{query}").parse::<Uri>() else {
        return refuse(StatusCode::BAD_REQUEST, "Invalid path");
    };
    let (parts, body) = request.into_parts();
    let mut upstream = axum::http::Request::builder().method(parts.method).uri(target);
    for (name, value) in &parts.headers {
        if forwardable(name) {
            upstream = upstream.header(name, value);
        }
    }
    let upstream = match upstream
        .header(header::HOST, format!("127.0.0.1:{port}"))
        .body(body)
    {
        Ok(upstream) => upstream,
        Err(_) => return refuse(StatusCode::BAD_REQUEST, "Invalid request"),
    };

    let response = match tokio::time::timeout(PROXY_TIMEOUT, CLIENT.request(upstream)).await {
        Err(_) => {
            return refuse(
                StatusCode::GATEWAY_TIMEOUT,
                &format!("The program did not answer within {} s", PROXY_TIMEOUT.as_secs()),
            )
        }
        Ok(Err(_)) => {
            return refuse(
                StatusCode::BAD_GATEWAY,
                &format!(
                    "Nothing is listening on port {port}. Turn on \"Run as a server\" and listen on the PORT environment variable ({port})."
                ),
            )
        }
        Ok(Ok(response)) => response,
    };
    let (parts, body) = response.into_parts();
    let mut reply = Response::builder().status(parts.status);
    let prefix = format!("/api/sessions/{id}/http");
    for (name, value) in &parts.headers {
        if forwardable(name) {
            let (name, value) = scoped_response_header(name, value, &prefix, port);
            reply = reply.header(name, value);
        }
    }
    // Opened in a tab, a page the program serves would run on Atomis's own
    // origin, next to its token. `sandbox` gives it an opaque origin of
    // its own instead; scripts and forms still work.
    reply = reply.header(
        header::CONTENT_SECURITY_POLICY,
        HeaderValue::from_static("sandbox allow-scripts allow-forms allow-popups"),
    );
    reply
        .body(Body::new(body))
        .unwrap_or_else(|_| refuse(StatusCode::BAD_GATEWAY, "Invalid response from the program"))
}

/// Keeps a response header from acting on Atomis's own origin.
///
/// The program answers as if it were the whole site, but the browser sees
/// its answer on Atomis's origin. A `Location: /todos` would send the panel
/// (which follows redirects) to Atomis's `/todos`, and a 307 to
/// `/api/workspaces/<id>` would replay a DELETE against Atomis's API; so
/// redirects are kept inside the session's prefix, as a reverse proxy
/// mounted on a path does. Cookies are scoped to the prefix too, or the
/// program would plant them on every Atomis request. `Clear-Site-Data`
/// would wipe Atomis's own storage, so it is only shown, not obeyed.
fn scoped_response_header(
    name: &HeaderName,
    value: &HeaderValue,
    prefix: &str,
    port: u16,
) -> (HeaderName, HeaderValue) {
    let text = value.to_str().ok();
    let rewritten = match name.as_str() {
        "location" | "content-location" => text.and_then(|location| scoped_location(location, prefix, port)),
        "set-cookie" => text.map(|cookie| scoped_cookie(cookie, prefix)),
        "clear-site-data" => {
            return (HeaderName::from_static("x-program-clear-site-data"), value.clone());
        }
        _ => None,
    };
    let value = rewritten
        .and_then(|text| HeaderValue::from_str(&text).ok())
        .unwrap_or_else(|| value.clone());
    (name.clone(), value)
}

/// `/todos` or `http://127.0.0.1:<port>/todos` → `<prefix>/todos`; a
/// relative or foreign location is left alone (the first already resolves
/// inside the prefix, the second leaves Atomis altogether).
fn scoped_location(location: &str, prefix: &str, port: u16) -> Option<String> {
    let own = [format!("http://127.0.0.1:{port}"), format!("http://localhost:{port}")];
    let rest = own
        .iter()
        .find_map(|origin| location.strip_prefix(origin.as_str()))
        .map(|rest| if rest.is_empty() { "/" } else { rest })
        .filter(|rest| rest.starts_with(['/', '?', '#']))
        .or_else(|| (location.starts_with('/') && !location.starts_with("//")).then_some(location))?;
    let rest = if rest.starts_with('/') { rest.to_string() } else { format!("/{rest}") };
    Some(format!("{prefix}{rest}"))
}

/// A cookie's `Path` moved under the prefix, and its `Domain` dropped.
fn scoped_cookie(cookie: &str, prefix: &str) -> String {
    let mut parts = cookie.split(';');
    let mut scoped = parts.next().unwrap_or_default().trim().to_string();
    let mut path = None;
    for attribute in parts {
        let attribute = attribute.trim();
        let key = attribute.split('=').next().unwrap_or_default().trim().to_ascii_lowercase();
        match key.as_str() {
            "domain" => {}
            "path" => path = attribute.split_once('=').map(|(_, value)| value.trim().to_string()),
            _ if !attribute.is_empty() => {
                scoped.push_str("; ");
                scoped.push_str(attribute);
            }
            _ => {}
        }
    }
    let path = path.filter(|path| path.starts_with('/')).unwrap_or_else(|| "/".to_string());
    let path = if path == "/" { prefix.to_string() } else { format!("{prefix}{path}") };
    scoped.push_str("; Path=");
    scoped.push_str(&path);
    scoped
}

/// Whether a header would cross the proxy (exposed for tests).
#[cfg(test)]
fn crosses(name: &str) -> bool {
    forwardable(&HeaderName::from_bytes(name.as_bytes()).expect("header name"))
}

#[cfg(test)]
mod tests {
    use super::{crosses, scoped_cookie, scoped_location, scoped_response_header};
    use axum::http::{HeaderName, HeaderValue};

    const PREFIX: &str = "/api/sessions/abc/http";

    #[test]
    fn redirects_stay_inside_the_sessions_prefix() {
        let at = |location| scoped_location(location, PREFIX, 20001);
        assert_eq!(at("/todos").as_deref(), Some("/api/sessions/abc/http/todos"));
        assert_eq!(at("http://127.0.0.1:20001/todos?x=1").as_deref(), Some("/api/sessions/abc/http/todos?x=1"));
        assert_eq!(at("http://localhost:20001").as_deref(), Some("/api/sessions/abc/http/"));
        // Already relative to where the panel is, or somewhere else entirely.
        assert_eq!(at("todos"), None);
        assert_eq!(at("https://example.com/login"), None);
        assert_eq!(at("//evil.example/x"), None);
        // Another port is another program, not this one.
        assert_eq!(at("http://127.0.0.1:20002/x"), None);
        assert_eq!(at("http://127.0.0.1:200011/x"), None);
    }

    #[test]
    fn cookies_are_scoped_to_the_prefix() {
        assert_eq!(scoped_cookie("sid=1; HttpOnly", PREFIX), "sid=1; HttpOnly; Path=/api/sessions/abc/http");
        assert_eq!(
            scoped_cookie("sid=1; Path=/admin; Domain=127.0.0.1; SameSite=Lax", PREFIX),
            "sid=1; SameSite=Lax; Path=/api/sessions/abc/http/admin"
        );
    }

    #[test]
    fn clear_site_data_is_shown_not_obeyed() {
        let (name, value) = scoped_response_header(
            &HeaderName::from_static("clear-site-data"),
            &HeaderValue::from_static("\"storage\""),
            PREFIX,
            20001,
        );
        assert_eq!(name.as_str(), "x-program-clear-site-data");
        assert_eq!(value, "\"storage\"");
    }

    #[test]
    fn the_programs_own_headers_cross_and_atomis_ones_do_not() {
        // What one practises with: auth, content negotiation, cookies.
        for name in ["authorization", "content-type", "accept", "cookie", "x-request-id"] {
            assert!(crosses(name), "{name} must reach the program");
        }
        // Atomis's credentials and this hop's own plumbing stay here.
        for name in ["x-atomis-token", "x-atomis-session", "host", "connection", "transfer-encoding"] {
            assert!(!crosses(name), "{name} must not reach the program");
        }
    }
}
