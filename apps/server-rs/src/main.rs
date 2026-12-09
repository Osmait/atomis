//! Atomis backend (Rust rewrite): axum server with the same HTTP + WS
//! contract as apps/server. The Node sidecar stays the reference
//! implementation until the Playwright e2e suite passes against this binary.

use std::net::SocketAddr;
use std::sync::atomic::Ordering;
use std::sync::Arc;

use axum::response::IntoResponse;
use axum::routing::{get, post};
use axum::Router;

mod domain;
mod http;
mod exec;
mod languages;
mod metrics;
mod page_cache;
mod protocol;
mod state;
mod trace_export;
mod util;
mod ws;

use http::routes::{
    create_session, create_workspace, delete_workspace, doctor_route,
    get_preferences, health, list_workspaces, metrics_route, put_preferences, rename_workspace,
    ws_lsp_route, ws_runtime_route,
    session_alive,
};
use state::AppState;

/// Caching for the built UI. Everything under /assets/ is named by its
/// content hash, so a browser may keep it forever and never ask again; the
/// pages that reference those names must be checked on every visit, or a
/// deploy would keep serving the old UI. Without either header browsers
/// guessed, and revalidated all fourteen files on each visit for a while
/// after every deploy: a round trip each, which over a phone link is the
/// load. API and socket routes are left alone.
async fn cache_headers(
    request: axum::extract::Request,
    next: axum::middleware::Next,
) -> axum::response::Response {
    let path = request.uri().path().to_owned();
    let mut response = next.run(request).await;
    if path.starts_with("/api/") || path.starts_with("/ws/") || !response.status().is_success() {
        return response;
    }
    let is_html = response
        .headers()
        .get(axum::http::header::CONTENT_TYPE)
        .and_then(|value| value.to_str().ok())
        .is_some_and(|value| value.starts_with("text/html"));
    // A missing asset reaches the single-page fallback and would come back
    // as index.html — cached forever under that name, from a page left
    // open across a deploy. It is a 404.
    if path.starts_with("/assets/") && is_html {
        return axum::http::StatusCode::NOT_FOUND.into_response();
    }
    let policy = if path.starts_with("/assets/") {
        "public, max-age=31536000, immutable"
    } else {
        "no-cache"
    };
    response
        .headers_mut()
        .entry(axum::http::header::CACHE_CONTROL)
        .or_insert(axum::http::HeaderValue::from_static(policy));
    response
}

/// Resolves when the process that spawned us is gone.
///
/// The desktop shell pipes our stdin and never writes to it, so the read
/// only ever completes at EOF — which happens when the shell's end of the
/// pipe is closed, including when it is killed outright and its own exit
/// handler never runs. Without this, an orphaned server keeps the port,
/// and the next launch has to pick a different one; since the page origin
/// includes the port, that silently empties every stored preference.
///
/// Opt-in: run from a terminal or with stdin at /dev/null, EOF means
/// nothing, so this only arms when the shell asks for it.
async fn parent_gone() {
    if std::env::var_os("ATOMIS_EXIT_ON_STDIN_EOF").is_none() {
        std::future::pending::<()>().await;
    }
    let mut stdin = tokio::io::stdin();
    let mut discard = [0_u8; 256];
    loop {
        match tokio::io::AsyncReadExt::read(&mut stdin, &mut discard).await {
            Ok(0) | Err(_) => return,
            Ok(_) => {}
        }
    }
}

fn main() {
    // The token is read once and then taken out of the environment, before
    // the runtime has started a single thread: everything this server
    // spawns — programs, install scripts, language servers, compilers —
    // inherits the environment, and a secret there is a secret handed to
    // every postinstall script a project pulls in.
    let access_token = util::take_access_token();
    tokio::runtime::Builder::new_multi_thread()
        .enable_all()
        .build()
        .expect("tokio runtime")
        .block_on(serve(access_token));
}

async fn serve(access_token: Option<String>) {
    // `atomis-server --doctor` replaces the old `tsx apps/server/doctor.ts`.
    if std::env::args().any(|argument| argument == "--doctor") {
        let checks = languages::doctor::run_doctor().await;
        println!("Atomis doctor\n");
        let mut failed = false;
        for check in &checks {
            println!("{} {}", if check.ok { "✓" } else { "✗" }, check.name);
            println!("  detected: {}", check.detected);
            println!("  expected: {}", check.expected);
            println!("  command:  {}", check.command);
            if !check.ok {
                failed |= !check.optional;
                if let Some(help) = &check.help {
                    println!("  fix:      {help}");
                }
            }
        }
        println!("\nRe-run with: pnpm run doctor");
        std::process::exit(i32::from(failed));
    }

    {
        use tracing_subscriber::layer::SubscriberExt;
        use tracing_subscriber::util::SubscriberInitExt;
        use tracing_subscriber::Layer;
        // The level filter is the log's alone: RUST_LOG=warn must not stop
        // the spans an ATOMIS_TRACE timeline is made of.
        let filter = tracing_subscriber::EnvFilter::try_from_default_env()
            .unwrap_or_else(|_| "info".into());
        tracing_subscriber::registry()
            .with(tracing_subscriber::fmt::layer().with_filter(filter))
            .with(trace_export::ChromeTrace::from_env())
            .init();
    }

    // ATOMIS_PORT, else PORT — what Railway, Render, Fly and Heroku-style
    // hosts inject and route their public domain to — else 4317.
    let port: u16 = ["ATOMIS_PORT", "PORT"]
        .iter()
        .find_map(|name| std::env::var(name).ok().and_then(|value| value.trim().parse().ok()))
        .unwrap_or(4317);

    let state = Arc::new(AppState::new(access_token));
    if let Err(error) = state.sessions.initialize().await {
        tracing::warn!(%error, "session root initialization failed");
    }

    // The startup sweep only helps a server that restarts. One that stays up
    // for weeks needs the same broom on a timer, or leaked session directories
    // — one build cache each — are what eventually fills its disk.
    {
        let sessions = Arc::clone(&state);
        tokio::spawn(async move {
            // Unattached sessions expire after minutes, so they are checked
            // every minute; the directory sweep stays hourly.
            let mut minutely = tokio::time::interval(std::time::Duration::from_secs(60));
            minutely.tick().await; // the immediate first tick; initialize just swept
            let mut minutes = 0u32;
            loop {
                minutely.tick().await;
                for id in sessions.sessions.reap_unattached().await {
                    sessions.lsp_registry.close_session(&id).await;
                }
                minutes += 1;
                if !minutes.is_multiple_of(60) {
                    continue;
                }
                let removed = sessions.sessions.sweep().await;
                if removed > 0 {
                    tracing::info!(removed, "swept stale session directories");
                }
            }
        });
    }

    // Language servers and Zig's compile servers are most of what a running
    // server holds in memory, and an open tab keeps its own alive
    // indefinitely. Stop the unused ones.
    {
        let lsp_idle = ws::lsp::idle_timeout_from_env();
        let cache_idle = page_cache::idle_from_env();
        let cache_roots = page_cache::roots_from_env();
        if let Some(idle) = cache_idle {
            tracing::info!(secs = idle.as_secs(), roots = ?cache_roots, "page cache released after idle");
        }
        let registry = Arc::clone(&state);
        tokio::spawn(async move {
            let mut every = tokio::time::interval(std::time::Duration::from_secs(30));
            loop {
                every.tick().await;
                let mut any_stopped = false;
                if let Some(idle) = lsp_idle {
                    let stopped = registry.lsp_registry.reap_idle(idle).await;
                    if stopped > 0 {
                        any_stopped = true;
                        tracing::info!(stopped, "stopped idle language servers");
                    }
                }
                let stopped = languages::zig::compile_server::reap_idle(
                    languages::zig::compile_server::IDLE,
                )
                .await;
                if stopped > 0 {
                    any_stopped = true;
                    tracing::info!(stopped, "stopped idle zig compile servers");
                }
                let stopped = languages::instrument_worker::reap_idle(
                    languages::instrument_worker::IDLE,
                )
                .await;
                if stopped > 0 {
                    any_stopped = true;
                    tracing::info!(stopped, "stopped idle instrumenter workers");
                }
                // Last, so whatever the reapers just stopped is gone from
                // the cache's way: a process alive keeps its mapped pages.
                if let Some(idle) = cache_idle {
                    if any_stopped {
                        page_cache::rearm();
                    }
                    page_cache::tick(idle, &cache_roots).await;
                }
            }
        });
    }

    // Routes that take a body are guarded before the body is read; see
    // `require_allowed`. The handlers keep their own checks as well.
    let guarded = || axum::middleware::from_fn_with_state(Arc::clone(&state), http::guards::require_allowed);
    let project_limit = || axum::extract::DefaultBodyLimit::max(protocol::MAX_PROJECT_BYTES * 6 + 65536);
    let mut app = Router::new()
        .route("/api/health", get(health))
        .route("/api/doctor", get(doctor_route))
        .route("/api/metrics", get(metrics_route))
        .route("/api/sessions", post(create_session).layer(project_limit()).layer(guarded()))
        .route("/api/sessions/{id}", get(session_alive))
        // A program run as a server, reached on the session's port.
        .route(
            "/api/sessions/{id}/http",
            axum::routing::any(http::proxy::http_proxy_root)
                .layer(axum::extract::DefaultBodyLimit::max(http::proxy::MAX_PROXY_BODY_BYTES)),
        )
        // `/http/` too: a wildcard never matches an empty tail, and a
        // program's redirect to `/` is rewritten to exactly this.
        .route(
            "/api/sessions/{id}/http/",
            axum::routing::any(http::proxy::http_proxy_root)
                .layer(axum::extract::DefaultBodyLimit::max(http::proxy::MAX_PROXY_BODY_BYTES)),
        )
        .route(
            "/api/sessions/{id}/http/{*path}",
            axum::routing::any(http::proxy::http_proxy)
                .layer(axum::extract::DefaultBodyLimit::max(http::proxy::MAX_PROXY_BODY_BYTES)),
        )
        .route(
            "/api/workspaces",
            get(list_workspaces).post(create_workspace).layer(project_limit()).layer(guarded()),
        )
        .route(
            "/api/workspaces/{id}",
            axum::routing::patch(rename_workspace).delete(delete_workspace).layer(guarded()),
        )
        .route(
            "/api/preferences",
            get(get_preferences).put(put_preferences).layer(guarded()),
        )
        .route("/ws/runtime", get(ws_runtime_route))
        .route("/ws/lsp", get(ws_lsp_route));

    let production = std::env::var("NODE_ENV").is_ok_and(|v| v == "production");
    let web_dist = std::env::var("ATOMIS_WEB_DIST")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|_| languages::packs::project_root().join("apps/web/dist"));
    if production && web_dist.exists() {
        // The UI is 3.8MB of JavaScript, and uncompressed that is what
        // crosses the network on every first visit — on a tablet over a
        // tailnet, the whole wait. `pnpm build` writes a .br and .gz beside
        // each asset; serving those costs nothing at request time, where
        // compressing live cost a brotli encoder per response in flight
        // (86MB resident for twelve concurrent downloads, against 7MB idle).
        let serve = tower_http::services::ServeDir::new(&web_dist)
            .precompressed_br()
            .precompressed_gzip()
            .fallback(
                tower_http::services::ServeFile::new(web_dist.join("index.html"))
                    .precompressed_br()
                    .precompressed_gzip(),
            );
        app = app
            .fallback_service(serve)
            .layer(axum::middleware::from_fn(cache_headers));
    }

    let app = app.with_state(Arc::clone(&state));
    let host = match util::configured_host() {
        Ok(host) => host,
        Err(message) => {
            eprintln!("{message}");
            std::process::exit(2);
        }
    };
    // Checked before binding, so an exposed port never exists at all.
    if let Err(message) = util::check_exposure(host, state.access_token.as_deref()) {
        eprintln!("{message}");
        std::process::exit(2);
    }
    if let Some(advice) = util::origin_advice(
        host,
        &std::env::var("ATOMIS_ALLOWED_ORIGINS").unwrap_or_default(),
        production,
    ) {
        eprintln!("{advice}");
    }
    let address = SocketAddr::from((host, port));
    let listener = tokio::net::TcpListener::bind(address)
        .await
        .unwrap_or_else(|error| panic!("bind {address}: {error}"));
    let bound = listener.local_addr().expect("local addr");
    state.port.store(bound.port(), Ordering::SeqCst);
    // Same announce line the Tauri shell parses from the Node sidecar.
    println!("ATOMIS_LISTENING={}", bound.port());
    tracing::info!(%bound, "atomis-server (rust) ready — code runs locally with your permissions");

    // Nagle's algorithm holds a small write until the previous one is
    // acknowledged, and the peer delays that ACK by up to 40 ms: every run
    // state, value and result is a small WebSocket frame, so each run
    // finished ~40 ms after its work did. Measured as a floor under every
    // language, even runs that stopped at a syntax error.
    let listener = axum::serve::ListenerExt::tap_io(listener, |tcp| {
        if let Err(error) = tcp.set_nodelay(true) {
            tracing::warn!(%error, "TCP_NODELAY could not be set");
        }
    });

    let shutdown_state = Arc::clone(&state);
    axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            let ctrl_c = tokio::signal::ctrl_c();
            let mut sigterm =
                tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
                    .expect("sigterm handler");
            tokio::select! {
                _ = ctrl_c => {}
                _ = sigterm.recv() => {}
                _ = parent_gone() => {}
            }
            // Runs first: a program (or an install) must not outlive the
            // server, and a session's directory is about to go.
            exec::supervisor::kill_all_groups();
            shutdown_state.sessions.close().await;
            // Draining waits for every live connection to finish, and a
            // WebSocket whose peer is gone can hold one open indefinitely —
            // which leaves the port taken and the next launch on a new
            // origin, with no stored preferences. Give the drain a moment
            // to be polite, then leave regardless.
            tokio::spawn(async {
                tokio::time::sleep(std::time::Duration::from_secs(3)).await;
                exec::supervisor::kill_all_groups();
                std::process::exit(0);
            });
        })
        .await
        .expect("serve");
}
