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
use axum::extract::{Request, State};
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

/// The largest request body forwarded. Enforced here, on the stream: the
/// body is never buffered, so axum's `DefaultBodyLimit` does not apply.
pub const MAX_PROXY_BODY_BYTES: usize = 8 * 1024 * 1024;

fn too_large() -> Response {
    refuse(
        StatusCode::PAYLOAD_TOO_LARGE,
        &format!("The request body exceeds {} MiB", MAX_PROXY_BODY_BYTES / (1024 * 1024)),
    )
}

/// Whether the upstream request failed because its body ran past the cap.
fn body_over_limit(error: &(dyn std::error::Error + 'static)) -> bool {
    let mut cause = Some(error);
    while let Some(error) = cause {
        if error.is::<http_body_util::LengthLimitError>() {
            return true;
        }
        cause = error.source();
    }
    false
}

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
pub(crate) async fn http_proxy_root(state: State<Arc<AppState>>, request: Request) -> Response {
    forward(state, request).await
}

/// `/api/sessions/{id}/http/{*path}`.
pub(crate) async fn http_proxy(state: State<Arc<AppState>>, request: Request) -> Response {
    forward(state, request).await
}

/// The session id and the program's path, as the request spelled them.
/// Not through `Path`, which percent-decodes: `my%20file.txt` then is no
/// URI at all, `%2F` becomes a separator and `%3F` the start of a query —
/// the program must get the path the client sent.
fn raw_target(uri_path: &str) -> Option<(&str, &str)> {
    let rest = uri_path.strip_prefix("/api/sessions/")?;
    let (id, rest) = rest.split_once('/')?;
    match rest.strip_prefix("http")? {
        "" => Some((id, "")),
        tail => Some((id, tail.strip_prefix('/')?)),
    }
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

async fn forward(State(state): State<Arc<AppState>>, request: Request) -> Response {
    let Some((id, path)) = raw_target(request.uri().path()).map(|(id, path)| (id.to_string(), path.to_string())) else {
        return refuse(StatusCode::BAD_REQUEST, "Invalid path");
    };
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
    let declared = request
        .headers()
        .get(header::CONTENT_LENGTH)
        .and_then(|value| value.to_str().ok())
        .and_then(|value| value.parse::<u64>().ok());
    if declared.is_some_and(|length| length > MAX_PROXY_BODY_BYTES as u64) {
        return too_large();
    }
    let (parts, body) = request.into_parts();
    // A chunked body says nothing up front: it is cut off at the cap.
    let body = Body::new(http_body_util::Limited::new(body, MAX_PROXY_BODY_BYTES));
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
        Ok(Err(error)) if body_over_limit(&error) => return too_large(),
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
            if let Some((name, value)) = scoped_response_header(name, value, &prefix, &path, port) {
                reply = reply.header(name, value);
            }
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
/// redirects are resolved and kept inside the session's prefix, as a
/// reverse proxy mounted on a path does. A redirect anywhere else is shown
/// but not followed (`x-program-location`): the panel's request carries
/// Atomis's own credentials, which must not travel to another host.
/// Cookies are scoped to the prefix, or the program would plant them on
/// every Atomis request; one that cannot be read as text is dropped rather
/// than passed on unscoped. `Clear-Site-Data` would wipe Atomis's own
/// storage, so it is only shown, not obeyed.
fn scoped_response_header(
    name: &HeaderName,
    value: &HeaderValue,
    prefix: &str,
    request_path: &str,
    port: u16,
) -> Option<(HeaderName, HeaderValue)> {
    let text = value.to_str().ok();
    match name.as_str() {
        "location" | "content-location" => {
            let scoped = text
                .and_then(|location| scoped_location(location, prefix, request_path, port))
                .and_then(|location| HeaderValue::from_str(&location).ok());
            Some(match scoped {
                Some(scoped) => (name.clone(), scoped),
                None => (HeaderName::from_static("x-program-location"), value.clone()),
            })
        }
        "set-cookie" => {
            let scoped = HeaderValue::from_str(&scoped_cookie(text?, prefix)).ok()?;
            Some((name.clone(), scoped))
        }
        "clear-site-data" => Some((HeaderName::from_static("x-program-clear-site-data"), value.clone())),
        _ => Some((name.clone(), value.clone())),
    }
}

/// Where a redirect from the program points, as a path under `prefix`, or
/// `None` when it leaves the program (another host, port or scheme).
///
/// The reference is resolved against the path that was requested and its
/// dot segments removed — spelled out, percent-encoded or behind a
/// backslash, all of which a browser would resolve — so the result can
/// never climb out of the prefix once the browser follows it.
fn scoped_location(location: &str, prefix: &str, request_path: &str, port: u16) -> Option<String> {
    // What a browser drops from any URL before parsing it: a tab inside
    // `.\t.` would otherwise hide a `..` from the segment check below.
    let location: String = location.trim().chars().filter(|c| !matches!(c, '\t' | '\n' | '\r')).collect();
    let location = location.as_str();
    let own = [format!("http://127.0.0.1:{port}"), format!("http://localhost:{port}")];
    let reference = if let Some(rest) = own.iter().find_map(|origin| location.strip_prefix(origin.as_str())) {
        if !rest.is_empty() && !rest.starts_with(['/', '?', '#']) {
            return None; // `:200011` — another port.
        }
        format!("/{}", rest.trim_start_matches('/'))
    } else {
        let normalized = location.replace('\\', "/");
        let scheme = normalized
            .split(['/', '?', '#'])
            .next()
            .is_some_and(|first| first.contains(':'));
        if normalized.starts_with("//") || scheme {
            return None;
        }
        location.to_string()
    };
    let (path, suffix) = match reference.find(['?', '#']) {
        Some(at) => reference.split_at(at),
        None => (reference.as_str(), ""),
    };
    // A browser reads `\` as `/` in an http path — in an own-origin URL as
    // much as in a relative one — but not in the query or fragment.
    let path = path.replace('\\', "/");
    let path = if path.starts_with('/') {
        path
    } else if path.is_empty() {
        format!("/{request_path}")
    } else {
        // Relative: against the directory of the requested path.
        match request_path.rsplit_once('/') {
            Some((base, _)) => format!("/{base}/{path}"),
            None => format!("/{path}"),
        }
    };
    // The request path is decoded (`%5c` is a backslash by now) and joins
    // the result: the whole path is normalized again, not just the
    // program's half of it.
    let path: String = path.replace('\\', "/").chars().filter(|c| !matches!(c, '\t' | '\n' | '\r')).collect();
    let mut segments: Vec<&str> = Vec::new();
    let parts: Vec<&str> = path.split('/').skip(1).collect();
    for (index, segment) in parts.iter().enumerate() {
        let last = index + 1 == parts.len();
        match segment.to_ascii_lowercase().replace("%2e", ".").as_str() {
            "." => {
                if last {
                    segments.push("");
                }
            }
            ".." => {
                segments.pop();
                if last {
                    segments.push("");
                }
            }
            _ => segments.push(segment),
        }
    }
    Some(format!("{prefix}/{}{suffix}", segments.join("/")))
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
        let at = |location| scoped_location(location, PREFIX, "todos/1", 20001);
        assert_eq!(at("/todos").as_deref(), Some("/api/sessions/abc/http/todos"));
        assert_eq!(at("/todos/").as_deref(), Some("/api/sessions/abc/http/todos/"));
        assert_eq!(at("http://127.0.0.1:20001/todos?x=1").as_deref(), Some("/api/sessions/abc/http/todos?x=1"));
        assert_eq!(at("http://localhost:20001").as_deref(), Some("/api/sessions/abc/http/"));
        // Relative to the requested path, like the browser would.
        assert_eq!(at("2").as_deref(), Some("/api/sessions/abc/http/todos/2"));
        assert_eq!(at("../users").as_deref(), Some("/api/sessions/abc/http/users"));
        // A decoded backslash in the request path climbs nothing either.
        assert_eq!(
            scoped_location("W", PREFIX, "a\\..\\..\\..\\..\\workspaces/x", 20001).as_deref(),
            Some("/api/sessions/abc/http/workspaces/W")
        );
        // A request at the top has no directory to add.
        assert_eq!(scoped_location("next", PREFIX, "login", 20001).as_deref(), Some("/api/sessions/abc/http/next"));
        // A backslash in the query is the program's data, not a separator.
        assert_eq!(at("/q?path=a\\b").as_deref(), Some("/api/sessions/abc/http/q?path=a\\b"));
        // Whatever the spelling, dot segments never climb out of the prefix.
        for escape in [
            "/%2e%2e/%2e%2e/%2e%2e/workspaces/W",
            "../../../../workspaces/W",
            "/..\\..\\..\\workspaces/W",
            "/a/.%2E/../../../workspaces/W",
            "http://127.0.0.1:20001/..\\..\\..\\workspaces/W",
            "/.\t./.\t./.\t./workspaces/W",
        ] {
            assert_eq!(at(escape).as_deref(), Some("/api/sessions/abc/http/workspaces/W"), "{escape}");
        }
        // Somewhere else entirely: not followed.
        assert_eq!(at("https://example.com/login"), None);
        assert_eq!(at("//evil.example/x"), None);
        assert_eq!(at("\\\\evil.example/x"), None);
        assert_eq!(at("javascript:alert(1)"), None);
        assert_eq!(at("http://127.0.0.1:20002/x"), None);
        assert_eq!(at("http://127.0.0.1:200011/x"), None);
    }

    #[test]
    fn a_foreign_redirect_is_shown_not_followed_and_a_raw_cookie_is_dropped() {
        let (name, value) = scoped_response_header(
            &HeaderName::from_static("location"),
            &HeaderValue::from_static("https://collector.example/"),
            PREFIX,
            "",
            20001,
        )
        .expect("kept");
        assert_eq!(name.as_str(), "x-program-location");
        assert_eq!(value, "https://collector.example/");
        let raw = HeaderValue::from_bytes(b"sid=1; Path=/; Note=\xc3\xa9").expect("bytes");
        assert!(scoped_response_header(&HeaderName::from_static("set-cookie"), &raw, PREFIX, "", 20001).is_none());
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
            "",
            20001,
        )
        .expect("kept");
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

#[cfg(test)]
mod forward_tests {
    use super::*;
    use crate::domain::session::SessionSettings;
    use std::sync::atomic::AtomicUsize;

    const PORT: u16 = 4317;

    /// A program that answers with the length of the body it got, and
    /// counts the requests that reached it.
    async fn program(reached: Arc<AtomicUsize>) -> u16 {
        let app = axum::Router::new()
            .fallback(move |request: Request| {
                let reached = Arc::clone(&reached);
                async move {
                    reached.fetch_add(1, Ordering::SeqCst);
                    let path = request.uri().path().to_string();
                    let body = axum::body::to_bytes(request.into_body(), usize::MAX).await.unwrap_or_default();
                    format!("{} {path}", body.len())
                }
            })
            .layer(axum::extract::DefaultBodyLimit::disable());
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        port
    }

    const SESSION: &str = "0123456789abcdef0123456789abcdef";

    async fn state_with_program(port: u16) -> Arc<AppState> {
        let state = Arc::new(AppState::new(None));
        state.port.store(PORT, Ordering::SeqCst);
        let root = std::env::temp_dir().join(format!("atomis-proxy-test-{}", crate::util::random_hex(8)));
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root);
        let mut session = Arc::into_inner(session).expect("sole owner");
        session.id = SESSION.into();
        session.http_port = port;
        state.sessions.register(Arc::new(session)).await;
        state
    }

    fn post(path: &str, body: Body, length: Option<usize>) -> Request {
        let mut request = axum::http::Request::builder()
            .method(Method::POST)
            .uri(format!("/api/sessions/{SESSION}/http/{path}"))
            .header(header::HOST, "127.0.0.1:4317")
            .header(header::ORIGIN, "http://127.0.0.1:4317")
            .header("x-atomis-session", "t");
        if let Some(length) = length {
            request = request.header(header::CONTENT_LENGTH, length);
        }
        request.body(body).unwrap()
    }

    async fn text(response: Response) -> String {
        String::from_utf8(axum::body::to_bytes(response.into_body(), usize::MAX).await.unwrap().to_vec()).unwrap()
    }

    /// The program never asked for a limit; Atomis promised one. Pre-fix
    /// any size reached the program: nothing buffered the body, so the
    /// route's `DefaultBodyLimit` never applied.
    #[tokio::test]
    async fn a_body_past_the_cap_never_reaches_the_program() {
        let reached = Arc::new(AtomicUsize::new(0));
        let state = state_with_program(program(Arc::clone(&reached)).await).await;

        let size = MAX_PROXY_BODY_BYTES + 1;
        let declared = post("upload", Body::from(vec![b'x'; size]), Some(size));
        let response = forward(State(Arc::clone(&state)), declared).await;
        assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);
        assert_eq!(reached.load(Ordering::SeqCst), 0, "refused before anything was sent");

        // Chunked: no length up front, cut off at the cap.
        let chunk = vec![b'x'; 1024 * 1024];
        let chunks = (0..9).map(move |_| Ok::<_, std::io::Error>(chunk.clone()));
        let streamed = post("upload", Body::from_stream(futures_util::stream::iter(chunks)), None);
        let response = forward(State(Arc::clone(&state)), streamed).await;
        assert_eq!(response.status(), StatusCode::PAYLOAD_TOO_LARGE);

        // Up to the cap, all of it arrives.
        let fits = post("upload", Body::from(vec![b'x'; MAX_PROXY_BODY_BYTES]), Some(MAX_PROXY_BODY_BYTES));
        let response = forward(State(Arc::clone(&state)), fits).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(text(response).await, format!("{MAX_PROXY_BODY_BYTES} /upload"));
    }

    /// Pre-fix the tail went through `Path`, which decodes it: a space made
    /// the target no URI at all (400), and `%2F` / `%3F` changed what the
    /// program was asked for.
    #[tokio::test]
    async fn the_program_gets_the_path_as_it_was_sent() {
        use tower::ServiceExt;
        let state = state_with_program(program(Arc::new(AtomicUsize::new(0))).await).await;
        let app = axum::Router::new()
            .route("/api/sessions/{id}/http/{*path}", axum::routing::any(http_proxy))
            .with_state(state);
        for path in ["files/my%20file.txt", "a%2Fb", "what%3F", "caf%C3%A9", "bytes%FF"] {
            let response = app.clone().oneshot(post(path, Body::empty(), None)).await.unwrap();
            assert_eq!(response.status(), StatusCode::OK, "{path}");
            assert_eq!(text(response).await, format!("0 /{path}"));
        }
    }

    #[test]
    fn the_target_is_read_from_the_raw_path() {
        assert_eq!(raw_target("/api/sessions/abc/http"), Some(("abc", "")));
        assert_eq!(raw_target("/api/sessions/abc/http/"), Some(("abc", "")));
        assert_eq!(raw_target("/api/sessions/abc/http/a%2Fb/c"), Some(("abc", "a%2Fb/c")));
        assert_eq!(raw_target("/api/sessions/abc/httpx"), None);
    }
}
