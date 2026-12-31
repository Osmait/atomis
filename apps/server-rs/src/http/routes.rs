//! The HTTP surface: sessions, workspaces, preferences and the readiness
//! endpoints. Every handler is guarded before it touches anything.

use std::sync::Arc;

use axum::extract::ws::WebSocketUpgrade;
use axum::extract::{Path, Query, State};
use axum::http::{HeaderMap, StatusCode};
use axum::response::{IntoResponse, Json, Response};
use serde_json::json;

use crate::protocol::{self, Language};
use crate::state::AppState;
use crate::util;

use super::guards::{allowed, allowed_read, origin_ok, token_ok};

/// Deliberately unguarded and deliberately almost empty of detail: a
/// container healthcheck must reach it before anyone holds a token, so it
/// may say only that the process is up — plus one bit the e2e suite needs
/// BEFORE doing anything destructive: whether this server's preferences
/// live in a store of their own (`ATOMIS_PREFERENCES`) or in the user's
/// real one. A test harness that cannot tell the difference has wiped real
/// settings before, and they sync to every device.
pub(crate) async fn health() -> Json<serde_json::Value> {
    Json(json!({
        "ok": true,
        "isolatedPreferences": std::env::var_os("ATOMIS_PREFERENCES").is_some(),
    }))
}

/// The doctor names the toolchains, their versions and whether the sandbox is
/// enforcing — an inventory of what an intruder would be running against, so
/// it is behind the same guard as the rest.
pub(crate) async fn doctor_route(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Response {
    if !allowed_read(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    Json(json!({ "checks": crate::languages::doctor::shared_doctor().await })).into_response()
}

/// Prometheus text format. Guarded like every other read: it says how busy
/// the server is and which toolchains people use. A scraper presents the
/// access token as `Authorization: Bearer`, and its Host must be one the
/// server answers to (`ATOMIS_ALLOWED_ORIGINS` when deployed).
pub(crate) async fn metrics_route(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Response {
    if !allowed_read(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let gauges = crate::metrics::Gauges {
        sessions: state.sessions.count().await,
        zig_compile_servers: crate::languages::zig::compile_server::count().await,
        lsp_servers: state.lsp_registry.running().await,
    };
    (
        [(axum::http::header::CONTENT_TYPE, "text/plain; version=0.0.4")],
        crate::metrics::render(&gauges),
    )
        .into_response()
}

pub(crate) async fn create_session(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: Option<Json<serde_json::Value>>,
) -> Response {
    if !allowed(&state, &headers) {
        return (StatusCode::FORBIDDEN, Json(json!({ "error": "Origin is not allowed" })))
            .into_response();
    }
    let raw = body.map(|Json(value)| value).unwrap_or(json!({}));
    let mut request: protocol::CreateSessionRequest = match serde_json::from_value(raw) {
        Ok(request) => request,
        Err(error) => return ApiError::BadRequest(format!("Invalid session request: {error}")).into_response(),
    };
    let mut dependencies: Vec<protocol::DependencyName> = Vec::new();
    if let Some(requested) = request.dependencies.take() {
        if request.workspace.is_some() {
            return (StatusCode::BAD_REQUEST, Json(json!({ "error": "A workspace installs its own dependencies" }))).into_response();
        }
        if requested.len() > protocol::MAX_SESSION_DEPENDENCIES {
            return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Too many dependencies" }))).into_response();
        }
        match requested.into_iter().map(protocol::DependencyName::try_from).collect() {
            Ok(parsed) => dependencies = parsed,
            Err(error) => return (StatusCode::BAD_REQUEST, Json(json!({ "error": error }))).into_response(),
        }
    }
    if let Some(input) = &request.input {
        if request.workspace.is_some() {
            return (StatusCode::BAD_REQUEST, Json(json!({ "error": "A workspace keeps its own input" }))).into_response();
        }
        if input.len() > protocol::MAX_INPUT_BYTES {
            return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Input exceeds 512 KiB" }))).into_response();
        }
    }
    if let Some(files) = &request.files {
        if request.workspace.is_some() {
            return (StatusCode::BAD_REQUEST, Json(json!({ "error": "Recovery cannot overwrite an existing workspace" }))).into_response();
        }
        if let Err(error) = protocol::validate_source_files(files) {
            return (StatusCode::BAD_REQUEST, Json(json!({ "error": error }))).into_response();
        }
    }
    match state
        .sessions
        .create(
            request.language.unwrap_or(Language::Zig),
            request.scaffold.unwrap_or_default(),
            request.workspace,
        )
        .await
    {
        Ok(response) => match restore_new_session(&state, response, request.files.as_deref(), request.input).await {
            Ok(response) => {
                if let (Some(previous), Some(workspace)) = (&request.continues, &response.workspace) {
                    if let Some(from) = state.sessions.claim_retired(previous, &workspace.id, &response.session_id) {
                        state.collab.succeed(&workspace.id, &from, &response.session_id).await;
                    }
                }
                if !dependencies.is_empty() {
                    if let Some(session) = state.sessions.authenticate(&response.session_id, &response.auth_token).await {
                        *session.pending_dependencies.lock().unwrap_or_else(std::sync::PoisonError::into_inner) = dependencies;
                    }
                }
                Json(response).into_response()
            }
            Err(error) => internal(error),
        },
        // A workspace that is not there is a 404, so a client can tell
        // "gone, forget it" from "failed, try again" — and one being
        // deleted a 503: the deletion may yet fail and leave it there.
        Err(error) => match error.as_str() {
            "Unknown workspace" | "Invalid workspace id" => ApiError::NotFound(error).into_response(),
            _ if error == crate::domain::workspace::WorkspaceError::Deleting.to_string() => {
                ApiError::Unavailable(error).into_response()
            }
            _ => internal(error),
        },
    }
}

#[derive(serde::Deserialize)]
pub(crate) struct CreateWorkspaceRequest {
    name: Option<String>,
    language: Option<Language>,
    scaffold: Option<protocol::WorkspaceScaffold>,
    files: Option<Vec<protocol::SourceFile>>,
}

async fn restore_new_session(
    state: &AppState, mut response: protocol::CreateSessionResponse,
    files: Option<&[protocol::SourceFile]>,
    input: Option<String>,
) -> Result<protocol::CreateSessionResponse, String> {
    if files.is_none() && input.is_none() {
        return Ok(response);
    }
    let session = state.sessions.authenticate(&response.session_id, &response.auth_token).await.ok_or("Session vanished")?;
    if let Some(files) = files {
        match session.replace_files(1, files).await {
            Ok(snapshot) => { response.files = snapshot.files; response.initial_source = snapshot.source; }
            Err(error) => { state.sessions.destroy(&response.session_id).await; return Err(error); }
        }
    }
    if let Some(input) = input {
        // A scratch session: nothing is written to disk.
        session.set_input(input.clone()).await?;
        response.input = input;
    }
    Ok(response)
}

/// Lets a reconnect distinguish a network failure from an expired session.
pub(crate) async fn session_alive(
    State(state): State<Arc<AppState>>, Path(id): Path<String>,
    headers: HeaderMap, Query(query): Query<WsQuery>,
) -> Response {
    if !allowed_read(&state, &headers) { return StatusCode::FORBIDDEN.into_response(); }
    if state.sessions.authenticate(&id, &query.token).await.is_some() {
        Json(json!({ "alive": true })).into_response()
    } else { StatusCode::NOT_FOUND.into_response() }
}

#[derive(serde::Deserialize)]
pub(crate) struct RenameWorkspaceRequest {
    name: String,
}

pub(crate) async fn list_workspaces(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
) -> Response {
    if !allowed_read(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    Json(json!({ "workspaces": crate::domain::workspace::list().await })).into_response()
}

/// Creates the directory and scaffolds it by running one throwaway session
/// against it, so a new workspace is born exactly like a fresh session.
pub(crate) async fn create_workspace(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: Option<Json<serde_json::Value>>,
) -> Response {
    if !allowed(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let raw = body.map(|Json(value)| value).unwrap_or(json!({}));
    let request = match serde_json::from_value::<CreateWorkspaceRequest>(raw) {
        Ok(request) => request,
        Err(error) => return ApiError::BadRequest(format!("Invalid workspace request: {error}")).into_response(),
    };
    if let Some(files) = &request.files {
        if let Err(error) = protocol::validate_source_files(files) {
            return (StatusCode::BAD_REQUEST, Json(json!({ "error": error }))).into_response();
        }
    }
    let Some(name) = crate::domain::workspace::sanitize_name(request.name.as_deref().unwrap_or("")) else {
        return (
            StatusCode::BAD_REQUEST,
            Json(json!({ "error": "A workspace needs a name" })),
        )
            .into_response();
    };
    let language = request.language.unwrap_or(Language::Zig);
    let id = util::random_hex(16);
    let dir = workspaces_dir_for(&id);
    if let Err(error) = tokio::fs::create_dir_all(&dir).await {
        return internal(format!("create {}: {error}", dir.display()));
    }
    let now = util::now_ms();
    let meta = crate::domain::workspace::WorkspaceMeta {
        id: id.clone(),
        name,
        language,
        created_at: now,
        updated_at: now,
    };
    if let Err(error) = crate::domain::workspace::write_meta(&dir, &meta).await {
        return internal(error);
    }
    // Scaffolding happens on first attach: create a session, then drop it.
    match state
        .sessions
        .create(
            language,
            request.scaffold.unwrap_or_default(),
            Some(id.clone()),
        )
        .await
    {
        Ok(created) => {
            let session_id = created.session_id.clone();
            if let Err(error) = restore_new_session(&state, created, request.files.as_deref(), None).await {
                let _ = tokio::fs::remove_dir_all(&dir).await;
                return internal(error);
            }
            state.sessions.destroy(&session_id).await;
            Json(json!({ "workspace": meta })).into_response()
        }
        Err(error) => {
            let _ = tokio::fs::remove_dir_all(&dir).await;
            internal(error)
        }
    }
}

pub(crate) async fn rename_workspace(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    headers: HeaderMap,
    Json(request): Json<RenameWorkspaceRequest>,
) -> Response {
    if !allowed(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    match crate::domain::workspace::rename(&id, &request.name).await {
        Ok(meta) => Json(json!({ "workspace": meta })).into_response(),
        Err(error) => ApiError::from(error).into_response(),
    }
}

pub(crate) async fn delete_workspace(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> Response {
    if !allowed(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    // From here until the directory is gone, no session of the workspace
    // opens, and another DELETE of it waits for this one.
    let deletion = state.sessions.delete_workspace(&id).await;
    // Its sessions go first: what they run writes into the directory, and
    // a removal racing those writes fails with "Directory not empty".
    // Only for a workspace that is there to delete: a refused request must
    // leave its sessions alone.
    let exists = match crate::domain::workspace::workspace_dir(&id) {
        Some(dir) => crate::domain::workspace::read_meta(&dir).await.is_some(),
        None => false,
    };
    if exists {
        for session_id in deletion.end_sessions().await {
            state.lsp_registry.close_session(&session_id).await;
        }
    }
    let deleted = crate::domain::workspace::delete(&id).await;
    drop(deletion);
    match deleted {
        Ok(()) => StatusCode::NO_CONTENT.into_response(),
        Err(error) => ApiError::from(error).into_response(),
    }
}

#[derive(serde::Deserialize)]
pub(crate) struct PreferencesRequest {
    preferences: crate::domain::preferences::PreferencesPatch,
    /// The saving tab's id, handed back with the broadcast so that tab can
    /// tell its own change from another device's. Dropped when malformed.
    #[serde(default)]
    origin: Option<String>,
}

/// Settings shared by every device that opens this server, so the same
/// Atomis on a laptop and on a tablet agrees with itself.
pub(crate) async fn get_preferences(State(state): State<Arc<AppState>>, headers: HeaderMap) -> Response {
    if !allowed_read(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    Json(json!({ "preferences": crate::domain::preferences::read().await })).into_response()
}

/// A patch, not a replacement: a device sends only the keys it changed, so
/// two devices editing different settings never clobber each other.
pub(crate) async fn put_preferences(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    body: Option<Json<serde_json::Value>>,
) -> Response {
    if !allowed(&state, &headers) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let raw = body.map(|Json(value)| value).unwrap_or(json!({}));
    let request = match serde_json::from_value::<PreferencesRequest>(raw) {
        Ok(request) => request,
        Err(error) => return ApiError::BadRequest(format!("Invalid preferences request: {error}")).into_response(),
    };
    match save_preferences(&state, request, crate::domain::preferences::merge).await {
        Ok(stored) => Json(json!({ "preferences": stored })).into_response(),
        Err(crate::domain::preferences::MergeError::Invalid(message)) => ApiError::BadRequest(message.into()).into_response(),
        Err(crate::domain::preferences::MergeError::Io(message)) => internal(message),
    }
}

/// Merges the patch with `merge`, then tells every open socket — tagged
/// with the saving tab's origin, when it sent a valid one.
async fn save_preferences<Merge, Merged>(
    state: &AppState,
    request: PreferencesRequest,
    merge: Merge,
) -> Result<crate::domain::preferences::Preferences, crate::domain::preferences::MergeError>
where
    Merge: FnOnce(crate::domain::preferences::PreferencesPatch) -> Merged,
    Merged: std::future::Future<Output = Result<crate::domain::preferences::Preferences, crate::domain::preferences::MergeError>>,
{
    let change = crate::domain::preferences::PreferenceChange {
        origin: crate::domain::preferences::valid_origin(request.origin),
        preferences: request.preferences.clone(),
    };
    let stored = merge(request.preferences).await?;
    // Only after the write succeeded, and only the keys that moved.
    // Errs when no tab is listening, which is not a failure.
    let _ = state.preference_changes.send(change);
    Ok(stored)
}

fn workspaces_dir_for(id: &str) -> std::path::PathBuf {
    crate::domain::workspace::workspaces_root().join(id)
}

fn internal(error: String) -> Response {
    ApiError::Internal(error).into_response()
}

/// A failed request, by whose fault it was: the client's (400), a
/// workspace that is not there (404), one that is busy for a moment (503,
/// to ask again), or the server's (500). Only the last is logged — it is
/// the one nobody but the server can explain.
#[derive(Debug)]
pub(crate) enum ApiError {
    BadRequest(String),
    NotFound(String),
    Unavailable(String),
    Internal(String),
}

impl IntoResponse for ApiError {
    fn into_response(self) -> Response {
        let (status, error) = match self {
            ApiError::BadRequest(error) => (StatusCode::BAD_REQUEST, error),
            ApiError::NotFound(error) => (StatusCode::NOT_FOUND, error),
            ApiError::Unavailable(error) => {
                return (
                    StatusCode::SERVICE_UNAVAILABLE,
                    [(axum::http::header::RETRY_AFTER, "1")],
                    Json(json!({ "error": error })),
                )
                    .into_response();
            }
            ApiError::Internal(error) => {
                tracing::error!(%error, "request failed");
                (StatusCode::INTERNAL_SERVER_ERROR, error)
            }
        };
        (status, Json(json!({ "error": error }))).into_response()
    }
}

impl From<crate::domain::workspace::WorkspaceError> for ApiError {
    fn from(error: crate::domain::workspace::WorkspaceError) -> Self {
        use crate::domain::workspace::WorkspaceError;
        match error {
            // The same answer `create_session` gives: gone, forget it.
            WorkspaceError::InvalidId | WorkspaceError::Unknown => ApiError::NotFound(error.to_string()),
            WorkspaceError::Invalid(message) => ApiError::BadRequest(message.to_string()),
            WorkspaceError::Deleting => ApiError::Unavailable(error.to_string()),
            WorkspaceError::Unreadable | WorkspaceError::Io(_) => ApiError::Internal(error.to_string()),
        }
    }
}

#[derive(serde::Deserialize)]
pub(crate) struct WsQuery {
    #[serde(rename = "sessionId", default)]
    session_id: String,
    #[serde(default)]
    token: String,
    /// The server-wide access token, when one is configured.
    #[serde(rename = "t")]
    access: Option<String>,
    #[serde(default)]
    lang: Option<String>,
    /// The browser tab a runtime socket comes from (`useRuntimeSocket`),
    /// so a tab another one displaced cannot take the session back.
    #[serde(default)]
    tab: Option<String>,
}

/// A tab id as the client makes it: short, and nothing but URL-safe
/// characters. Anything else is ignored, as if no tab was named.
fn tab_id(tab: Option<String>) -> Option<String> {
    tab.filter(|tab| !tab.is_empty() && tab.len() <= 64 && tab.bytes().all(|byte| byte.is_ascii_alphanumeric() || byte == b'-' || byte == b'_'))
}

pub(crate) async fn ws_runtime_route(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(query): Query<WsQuery>,
    upgrade: WebSocketUpgrade,
) -> Response {
    if !origin_ok(&state, &headers) || !token_ok(&state, &headers, query.access.as_deref())
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    let Some(session) = state
        .sessions
        .authenticate(&query.session_id, &query.token)
        .await
    else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let tab = tab_id(query.tab);
    // Refused at the frame's header, not after buffering it whole.
    upgrade
        .max_message_size(crate::protocol::MAX_RUNTIME_MESSAGE_BYTES)
        .max_frame_size(crate::protocol::MAX_RUNTIME_MESSAGE_BYTES)
        .on_upgrade(move |socket| crate::ws::runtime::handle_runtime(state, session, socket, tab))
}

/// The language server socket's cap, as `ws::lsp` enforces it on each
/// message. Set on the upgrade too, so a larger message is refused at its
/// header instead of being buffered whole (up to tungstenite's 64 MiB
/// default) only to be refused then.
const MAX_LSP_SOCKET_MESSAGE: usize = 8 * 1024 * 1024;

pub(crate) async fn ws_lsp_route(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(query): Query<WsQuery>,
    upgrade: WebSocketUpgrade,
) -> Response {
    if !origin_ok(&state, &headers) || !token_ok(&state, &headers, query.access.as_deref())
    {
        return StatusCode::FORBIDDEN.into_response();
    }
    let Some(session) = state
        .sessions
        .authenticate(&query.session_id, &query.token)
        .await
    else {
        return StatusCode::UNAUTHORIZED.into_response();
    };
    let language = query
        .lang
        .as_deref()
        .and_then(Language::parse)
        .unwrap_or(Language::Zig);
    if !session
        .support
        .get(&language)
        .is_some_and(|support| support.lsp)
    {
        return upgrade.on_upgrade(move |socket| refuse_language_server(socket, language));
    }
    let upgrade = upgrade
        .max_message_size(MAX_LSP_SOCKET_MESSAGE)
        .max_frame_size(MAX_LSP_SOCKET_MESSAGE);
    upgrade.on_upgrade(move |mut socket| async move {
        // Counted before the check, against the reaper of unattached
        // sessions, which reads the count under the lock it removes under.
        let attachment = crate::domain::session::LspAttachment::new(Arc::clone(&session));
        if !state.sessions.is_registered(&session).await {
            let _ = socket
                .send(axum::extract::ws::Message::Close(Some(axum::extract::ws::CloseFrame {
                    code: 1008,
                    reason: "Session not found".into(),
                })))
                .await;
            return;
        }
        // Its version may not have been known when the session began.
        if !state.sessions.can_start_language_server(language).await {
            return refuse_language_server(socket, language).await;
        }
        state.lsp_registry.attach(session, language, socket, attachment).await;
    })
}

/// Mirrors the Node close(1011, …): accept the upgrade, close at once.
async fn refuse_language_server(mut socket: axum::extract::ws::WebSocket, language: Language) {
    let check = crate::languages::packs::pack(language).lsp.as_ref();
    let reason = format!("{} is required", check.map_or("A language server", |check| check.expected));
    let _ = socket
        .send(axum::extract::ws::Message::Close(Some(axum::extract::ws::CloseFrame { code: 1011, reason: reason.into() })))
        .await;
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::http::HeaderValue;

    const PORT: u16 = 4317;

    fn state() -> Arc<AppState> {
        let state = Arc::new(AppState::new(None));
        state.port.store(PORT, std::sync::atomic::Ordering::SeqCst);
        state
    }

    /// The server's own page: what every mutation needs to get past the guard.
    fn same_origin() -> HeaderMap {
        let mut headers = HeaderMap::new();
        headers.insert("host", HeaderValue::from_static("127.0.0.1:4317"));
        headers.insert("origin", HeaderValue::from_static("http://127.0.0.1:4317"));
        headers
    }

    async fn error_of(response: Response) -> (StatusCode, String) {
        let status = response.status();
        let body = axum::body::to_bytes(response.into_body(), usize::MAX).await.expect("body");
        let value: serde_json::Value = serde_json::from_slice(&body).expect("json");
        (status, value["error"].as_str().unwrap_or_default().to_string())
    }

    fn rename(name: &str) -> Json<RenameWorkspaceRequest> {
        Json(RenameWorkspaceRequest { name: name.to_string() })
    }

    /// Pre-fix every failure of a rename or a delete was a 400, a workspace
    /// that is not there included, and a full disk too.
    #[tokio::test]
    async fn a_workspace_that_is_not_there_is_a_404_and_a_bad_request_a_400() {
        let missing = crate::util::random_hex(16);
        let (status, error) =
            error_of(rename_workspace(State(state()), Path(missing.clone()), same_origin(), rename("new")).await).await;
        assert_eq!((status, error.as_str()), (StatusCode::NOT_FOUND, "Unknown workspace"));
        let (status, _) = error_of(rename_workspace(State(state()), Path("../etc".into()), same_origin(), rename("new")).await).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        let (status, _) = error_of(delete_workspace(State(state()), Path(missing.clone()), same_origin()).await).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
        // The name is the client's to fix, whether or not the workspace exists.
        let (status, error) = error_of(rename_workspace(State(state()), Path(missing), same_origin(), rename("  ")).await).await;
        assert_eq!((status, error.as_str()), (StatusCode::BAD_REQUEST, "A workspace needs a name"));
    }

    /// A session asked for while its workspace is being deleted used to
    /// get a 404, and the web forgot the workspace on it — though the
    /// deletion could still fail and leave it there.
    #[tokio::test]
    async fn a_session_of_a_workspace_being_deleted_is_a_503_to_retry() {
        let state = state();
        let id = crate::util::random_hex(16);
        let deletion = state.sessions.delete_workspace(&id).await;
        let response = create_session(State(Arc::clone(&state)), same_origin(), Some(Json(json!({ "workspace": id })))).await;
        assert_eq!(response.headers().get(axum::http::header::RETRY_AFTER).map(|value| value.as_bytes()), Some(&b"1"[..]));
        let (status, error) = error_of(response).await;
        assert_eq!((status, error.as_str()), (StatusCode::SERVICE_UNAVAILABLE, "This workspace is being deleted"));
        drop(deletion);
        // Over: a workspace that is not there is gone again.
        let (status, _) = error_of(create_session(State(state), same_origin(), Some(Json(json!({ "workspace": id })))).await).await;
        assert_eq!(status, StatusCode::NOT_FOUND);
    }

    #[test]
    fn a_failure_of_the_server_is_a_500() {
        use crate::domain::workspace::WorkspaceError;
        for error in [WorkspaceError::Io("write /x/atomis.json: No space left on device".into()), WorkspaceError::Unreadable] {
            assert_eq!(ApiError::from(error).into_response().status(), StatusCode::INTERNAL_SERVER_ERROR);
        }
    }

    /// Pre-fix the answer was "Invalid session request" and nothing else.
    #[tokio::test]
    async fn a_malformed_request_says_what_is_wrong_with_it() {
        let body = Some(Json(json!({ "language": "cobol" })));
        let (status, error) = error_of(create_session(State(state()), same_origin(), body).await).await;
        assert_eq!(status, StatusCode::BAD_REQUEST);
        assert!(error.starts_with("Invalid session request: unknown variant `cobol`"), "{error}");
    }
}

#[cfg(test)]
mod preferences_tests {
    use super::*;
    use crate::domain::preferences::{MergeError, Preferences, PreferencesPatch};

    fn request(body: serde_json::Value) -> PreferencesRequest {
        serde_json::from_value(body).expect("a valid request")
    }

    async fn stored(patch: PreferencesPatch) -> Result<Preferences, MergeError> {
        Ok(patch.into_iter().filter_map(|(key, value)| Some((key, value?))).collect())
    }

    async fn refused(_: PreferencesPatch) -> Result<Preferences, MergeError> {
        Err(MergeError::Io("disk full".into()))
    }

    #[tokio::test]
    async fn the_broadcast_carries_the_saving_tabs_origin() {
        let state = AppState::new(None);
        let mut changes = state.preference_changes.subscribe();
        let body = json!({ "preferences": { "atomis.chrome.v1": "on" }, "origin": "tab-1_A" });
        save_preferences(&state, request(body), stored).await.expect("saved");
        let change = changes.try_recv().expect("broadcast");
        assert_eq!(change.origin.as_deref(), Some("tab-1_A"));
        assert_eq!(change.preferences.get("atomis.chrome.v1"), Some(&Some("on".to_string())));
    }

    #[tokio::test]
    async fn an_invalid_or_missing_origin_is_broadcast_untagged() {
        let state = AppState::new(None);
        let mut changes = state.preference_changes.subscribe();
        for origin in [json!("not a valid id!"), json!("x".repeat(65)), json!(null)] {
            let body = json!({ "preferences": { "atomis.vim-mode.v1": "true" }, "origin": origin });
            save_preferences(&state, request(body), stored).await.expect("saved");
            assert_eq!(changes.try_recv().expect("broadcast").origin, None, "{origin}");
        }
        let body = json!({ "preferences": { "atomis.vim-mode.v1": "true" } });
        save_preferences(&state, request(body), stored).await.expect("saved");
        assert_eq!(changes.try_recv().expect("broadcast").origin, None);
    }

    #[test]
    fn the_socket_event_names_the_origin_only_when_there_is_one() {
        let event = |origin: Option<&str>| {
            serde_json::to_value(protocol::ServerEvent::PreferencesChanged {
                preferences: PreferencesPatch::from([("atomis.chrome.v1".to_string(), None)]),
                origin: origin.map(str::to_string),
            })
            .expect("serializes")
        };
        assert_eq!(
            event(Some("tab-1")),
            json!({ "type": "preferences.changed", "preferences": { "atomis.chrome.v1": null }, "origin": "tab-1" })
        );
        assert_eq!(
            event(None),
            json!({ "type": "preferences.changed", "preferences": { "atomis.chrome.v1": null } })
        );
    }

    #[tokio::test]
    async fn a_failed_write_broadcasts_nothing() {
        let state = AppState::new(None);
        let mut changes = state.preference_changes.subscribe();
        let body = json!({ "preferences": { "atomis.vim-mode.v1": "true" }, "origin": "tab-1" });
        assert!(save_preferences(&state, request(body), refused).await.is_err());
        assert!(changes.try_recv().is_err());
    }
}
