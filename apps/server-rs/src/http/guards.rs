//! Who is allowed to call the API.
//!
//! Two independent checks. The Origin guard says a request came from the
//! page; it cannot say who is behind the page, because the Origin it expects
//! is this machine's own name rather than a secret. The token, when one is
//! configured, is the part that can.

use std::sync::atomic::Ordering;
use std::sync::Arc;

use axum::extract::{Request, State};
use axum::http::{HeaderMap, StatusCode};
use axum::middleware::Next;
use axum::response::{IntoResponse, Response};
use axum::Json;

use crate::state::AppState;
use crate::util;

/// Same-origin GETs carry no `Origin` header (browsers only send it for
/// non-safe methods), so a read-only endpoint accepts its absence — a
/// cross-site read would carry one and be rejected. What stands in for it
/// is `Host`: a page reached through a rebound DNS name is same-origin with
/// us in the browser's eyes, but its requests still say `Host: evil.com`,
/// and that the browser cannot forge. Mutations keep the strict check.
pub(crate) fn origin_ok_read(state: &AppState, headers: &HeaderMap) -> bool {
    if !host_ok(state, headers) {
        return false;
    }
    match headers.get("origin") {
        None => true,
        Some(_) => origin_ok(state, headers),
    }
}

pub(crate) fn origin_ok(state: &AppState, headers: &HeaderMap) -> bool {
    if !host_ok(state, headers) {
        return false;
    }
    let origin = headers.get("origin").and_then(|v| v.to_str().ok());
    state.origins.allows_origin(origin, state.port.load(Ordering::SeqCst))
}

fn host_ok(state: &AppState, headers: &HeaderMap) -> bool {
    let host = headers.get("host").and_then(|v| v.to_str().ok());
    state.origins.allows_host(host)
}

/// The Origin guard says the request came from the page; this says it came
/// from someone holding the secret. Both must pass, and when no token is
/// configured this one is a no-op.
pub(crate) fn token_ok(state: &AppState, headers: &HeaderMap, query_token: Option<&str>) -> bool {
    util::token_ok(
        state.access_token.as_deref(),
        headers.get("authorization").and_then(|v| v.to_str().ok()),
        query_token,
    )
}

pub(crate) fn allowed(state: &AppState, headers: &HeaderMap) -> bool {
    origin_ok(state, headers) && token_ok(state, headers, None)
}

/// For what the API answers to a GET. Another page can make the browser ask
/// for it too, with an `<img>` or a `fetch` of mode `no-cors`, and there it
/// sends no `Origin`: the page cannot read the answer, but the work is done.
pub(crate) fn allowed_read(state: &AppState, headers: &HeaderMap) -> bool {
    origin_ok_read(state, headers)
        && (headers.contains_key("origin") || !is_from_another_site(headers))
        && token_ok(state, headers, None)
}

/// What the browser says of who asks. A page cannot set it or take it away.
/// Without it (an old browser, curl) nothing is known, and an address that
/// the user typed is `none`. `same-site` is another port of this machine.
fn is_from_another_site(headers: &HeaderMap) -> bool {
    headers.get("sec-fetch-site").is_some_and(|site| site == "cross-site" || site == "same-site")
}

/// The guard as a middleware, for routes that take a body.
///
/// A handler's extractors run before its first line, so a check inside the
/// handler comes after axum has buffered and parsed the whole body — up to
/// the route's limit, 48 MiB for a session, which as a `serde_json::Value`
/// is gigabytes of memory spent on a request about to be refused. Here the
/// headers are judged before anything reads the body.
pub(crate) async fn require_allowed(
    State(state): State<Arc<AppState>>,
    request: Request,
    next: Next,
) -> Response {
    let headers = request.headers();
    let ok = if request.method().is_safe() {
        allowed_read(&state, headers)
    } else {
        allowed(&state, headers)
    };
    if !ok {
        return (
            StatusCode::FORBIDDEN,
            Json(serde_json::json!({ "error": "Origin is not allowed" })),
        )
            .into_response();
    }
    next.run(request).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    fn state_on(port: u16) -> AppState {
        let mut state = AppState::new(None);
        // Whatever the shell running the tests exports, these judge the
        // default configuration.
        state.origins = util::OriginConfig::default();
        state.port.store(port, Ordering::SeqCst);
        state
    }

    fn headers(pairs: &[(&str, &str)]) -> HeaderMap {
        let mut map = HeaderMap::new();
        for (name, value) in pairs {
            map.insert(
                axum::http::HeaderName::from_bytes(name.as_bytes()).expect("name"),
                HeaderValue::from_str(value).expect("header"),
            );
        }
        map
    }

    #[test]
    fn a_same_origin_get_passes_and_a_mutation_does_not() {
        // Browsers omit Origin on same-origin GETs; reads accept that,
        // writes never do.
        let state = state_on(4317);
        let request = headers(&[("host", "127.0.0.1:4317")]);
        assert!(allowed_read(&state, &request));
        assert!(!allowed(&state, &request));
    }

    #[test]
    fn an_image_of_another_page_cannot_ask_for_an_api_read() {
        let state = state_on(4317);
        let from = |site: &str| headers(&[("host", "127.0.0.1:4317"), ("sec-fetch-site", site)]);
        assert!(!allowed_read(&state, &from("cross-site")));
        assert!(!allowed_read(&state, &from("same-site")));
        assert!(allowed_read(&state, &from("same-origin")), "the page itself");
        assert!(allowed_read(&state, &from("none")), "typed by the user");
        // A page of another origin that is allowed says which one it is.
        let page = headers(&[
            ("host", "127.0.0.1:4317"),
            ("origin", "http://localhost:4317"),
            ("sec-fetch-site", "cross-site"),
        ]);
        assert!(allowed_read(&state, &page));
        // The address of a program is for links too.
        assert!(origin_ok_read(&state, &from("cross-site")));
    }

    #[test]
    fn a_rebound_name_is_refused_even_without_an_origin() {
        // DNS rebinding: the page at evil.com resolves here and fetches
        // without an Origin header. Host is the tell.
        let state = state_on(4317);
        let request = headers(&[("host", "evil.com:4317")]);
        assert!(!allowed_read(&state, &request));
        assert!(!allowed(&state, &request));
        let with_origin = headers(&[
            ("host", "evil.com:4317"),
            ("origin", "http://127.0.0.1:4317"),
        ]);
        assert!(!origin_ok(&state, &with_origin));
    }

    #[test]
    fn the_servers_own_page_passes_everything() {
        let state = state_on(4317);
        for host in ["127.0.0.1:4317", "localhost:4317", "[::1]:4317"] {
            let origin = format!("http://{host}");
            let request = headers(&[("host", host), ("origin", &origin)]);
            assert!(allowed(&state, &request), "{host}");
            assert!(allowed_read(&state, &request), "{host}");
        }
    }

    #[test]
    fn a_foreign_origin_is_refused_with_a_good_host() {
        let state = state_on(4317);
        let request = headers(&[
            ("host", "127.0.0.1:4317"),
            ("origin", "https://evil.example"),
        ]);
        assert!(!allowed(&state, &request));
        assert!(!allowed_read(&state, &request));
    }

    #[test]
    fn the_configured_remote_origin_comes_from_the_state() {
        // Read once at startup into the state; the guards no longer go back
        // to the environment on every request.
        let mut state = state_on(4317);
        let request = headers(&[("host", "atomis.tail.ts.net"), ("origin", "https://atomis.tail.ts.net")]);
        assert!(!allowed(&state, &request));
        state.origins.remote = "https://atomis.tail.ts.net".into();
        assert!(allowed(&state, &request));
        assert!(allowed_read(&state, &request));
    }

    #[test]
    fn a_request_without_a_host_is_refused() {
        // HTTP/1.1 always carries Host; something that does not is not a
        // browser and gets nothing.
        let state = state_on(4317);
        assert!(!allowed_read(&state, &headers(&[])));
    }

    #[tokio::test]
    async fn a_refused_request_never_has_its_body_read() {
        use std::sync::atomic::AtomicBool;
        use tower::ServiceExt;

        static HANDLER_RAN: AtomicBool = AtomicBool::new(false);
        async fn handler(Json(_): Json<serde_json::Value>) -> StatusCode {
            HANDLER_RAN.store(true, Ordering::SeqCst);
            StatusCode::OK
        }
        let state = Arc::new(state_on(4317));
        let app = axum::Router::new()
            .route(
                "/api/sessions",
                axum::routing::post(handler).layer(axum::middleware::from_fn_with_state(
                    Arc::clone(&state),
                    require_allowed,
                )),
            )
            .with_state(state);
        // No Origin: a mutation from anything but the page. The body is not
        // even valid JSON — were it read, the extractor would answer 400.
        let request = axum::http::Request::post("/api/sessions")
            .header("host", "127.0.0.1:4317")
            .header("content-type", "application/json")
            .body(axum::body::Body::from("[0,0,0,"))
            .expect("request");
        let response = app.clone().oneshot(request).await.expect("response");
        assert_eq!(response.status(), StatusCode::FORBIDDEN);
        assert!(!HANDLER_RAN.load(Ordering::SeqCst));

        let request = axum::http::Request::post("/api/sessions")
            .header("host", "127.0.0.1:4317")
            .header("origin", "http://127.0.0.1:4317")
            .header("content-type", "application/json")
            .body(axum::body::Body::from("{}"))
            .expect("request");
        let response = app.oneshot(request).await.expect("response");
        assert_eq!(response.status(), StatusCode::OK);
        assert!(HANDLER_RAN.load(Ordering::SeqCst));
    }
}
