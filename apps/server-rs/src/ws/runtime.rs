//! /ws/runtime handling mirrored from index.ts#handleRuntime: one socket per
//! session, message validation, document-store operations, run dispatch and
//! session teardown on close.

use std::sync::atomic::Ordering;
use std::sync::Arc;

use axum::extract::ws::{Message, WebSocket};

use crate::languages::packs;
use crate::protocol::{
    Language, RunState, RuntimeClientMessage, ServerEvent, MAX_RUNTIME_MESSAGE_BYTES,
    RUNTIME_REPLACED_CLOSE_CODE, WORKSPACE_DELETING_CLOSE_CODE,
};
use crate::domain::scheduler::RunScheduler;
use crate::domain::session::{SeatRefusal, Session, SessionSettings};
use crate::state::AppState;

fn to_json(event: &ServerEvent) -> String {
    serde_json::to_string(event).unwrap_or_else(|_| "{}".to_string())
}

fn run_disabled_message(language: Language) -> String {
    format!(
        "Run is disabled: {} is required. Run pnpm run doctor.",
        crate::languages::packs::pack(language).run.expected
    )
}

const WORKSPACE_DELETING_REASON: &str = "This workspace is being deleted";

/// How long a session outlives its socket, so a sleeping tablet or a network
/// blip can pick it back up instead of losing the workspace.
const RECONNECT_GRACE: std::time::Duration = std::time::Duration::from_secs(120);

/// How a dead peer is told from a quiet one. A browser answers a Ping
/// without the page doing anything, so a socket that hears nothing for two
/// pings' worth has lost its peer: a network that vanished under a sleeping
/// tablet sends no FIN, and without this the read would wait for TCP to
/// give up, many minutes later.
#[derive(Clone, Copy)]
pub struct Heartbeat {
    pub ping_every: std::time::Duration,
    pub silent_for: std::time::Duration,
}

impl Default for Heartbeat {
    fn default() -> Self {
        Heartbeat {
            ping_every: std::time::Duration::from_secs(30),
            silent_for: std::time::Duration::from_secs(75),
        }
    }
}

/// `tab` names the browser tab the socket comes from, when it says.
pub async fn handle_runtime(state: Arc<AppState>, session: Arc<Session>, socket: WebSocket, tab: Option<String>) {
    serve_runtime(state, session, socket, tab, Heartbeat::default(), RunScheduler::new).await;
}

const REPLACED_REASON: &str = "Replaced by a newer connection to this session";

async fn close_with(socket: WebSocket, code: u16, reason: &str) {
    let mut socket = socket;
    let _ = socket
        .send(Message::Close(Some(axum::extract::ws::CloseFrame {
            code,
            reason: reason.into(),
        })))
        .await;
}

/// `new_scheduler` is the seam a test runs without a toolchain through.
async fn serve_runtime(
    state: Arc<AppState>,
    session: Arc<Session>,
    socket: WebSocket,
    tab: Option<String>,
    heartbeat: Heartbeat,
    new_scheduler: impl FnOnce(Arc<Session>, crate::domain::scheduler::Outbox) -> Arc<RunScheduler>,
) {
    // A tab another tab took the session from, back after missing its
    // 4409: told again, and not counted as attaching — the session belongs
    // to its successor, whose teardown must still find it unattached.
    if session.runtime_seat.displaced(tab.as_deref()) {
        close_with(socket, RUNTIME_REPLACED_CLOSE_CODE, REPLACED_REASON).await;
        return;
    }
    // Counted before waiting for the seat: a teardown scheduled by the
    // connection being replaced must already find the session picked up.
    let generation = session.attach_generation.fetch_add(1, Ordering::SeqCst) + 1;
    // The newest connection wins; the one it replaces tears down first.
    let lease = match session.runtime_seat.take(tab.as_deref()).await {
        Ok(lease) => lease,
        Err(SeatRefusal::Evicted) => {
            close_with(socket, WORKSPACE_DELETING_CLOSE_CODE, WORKSPACE_DELETING_REASON).await;
            return;
        }
        Err(SeatRefusal::Replaced | SeatRefusal::Displaced) => {
            close_with(socket, RUNTIME_REPLACED_CLOSE_CODE, REPLACED_REASON).await;
            return;
        }
    };
    // Authenticated just before a teardown removed it: attaching to a
    // session that is no longer registered would run against a deleted
    // directory. Close so the client recreates it.
    if !state.sessions.is_registered(&session).await {
        close_with(socket, 4404, "Session expired").await;
        return;
    }
    session.runtime_connected.store(true, Ordering::SeqCst);

    let (outbox_tx, mut outbox_rx) = crate::domain::outbox::channel();
    let scheduler = new_scheduler(Arc::clone(&session), outbox_tx.clone());
    state
        .lsp_registry
        .register_session(&session.id)
        .await;

    let (mut sink, mut stream) = {
        use futures_util::StreamExt;
        socket.split()
    };
    let (close_tx, mut close_rx) = tokio::sync::oneshot::channel::<axum::extract::ws::CloseFrame>();
    let mut writer = tokio::spawn(async move {
        use futures_util::SinkExt;
        let mut ping = tokio::time::interval_at(
            tokio::time::Instant::now() + heartbeat.ping_every,
            heartbeat.ping_every,
        );
        loop {
            let event = tokio::select! {
                frame = &mut close_rx => {
                    if let Ok(frame) = frame {
                        let _ = sink.send(Message::Close(Some(frame))).await;
                    }
                    break;
                }
                _ = ping.tick() => {
                    if sink.send(Message::Ping(Default::default())).await.is_err() {
                        break;
                    }
                    continue;
                }
                event = outbox_rx.recv() => match event {
                    Some(event) => event,
                    None => break,
                },
            };
            // The last leg of a run in an ATOMIS_TRACE timeline: from the
            // result being ready to it being on the socket.
            let span = match &event {
                ServerEvent::RunFinished { run_id, .. } => {
                    tracing::info_span!("send result", run = %run_id.get(..8).unwrap_or(run_id))
                }
                _ => tracing::Span::none(),
            };
            let sent = {
                use tracing::Instrument;
                sink.send(Message::Text(to_json(&event).into())).instrument(span).await
            };
            if sent.is_err() {
                break;
            }
        }
    });

    // A workspace-backed session shares its files with whatever else has the
    // same workspace open, so it has to hear about them and about their
    // edits. A scratch session shares nothing and skips all of it.
    let workspace = session.workspace_id.clone();
    // Subscribe before reading the initial catalog: a peer edit between
    // the snapshot and subscription must still reach this connection.
    let changes = state.collab.subscribe();
    if let Some(workspace) = workspace.as_deref() {
        let lock = state.collab.edit_lock(workspace).await;
        let _guard = lock.lock().await;
        let revision = state.collab.join(workspace, &session.id).await;
        let _ = outbox_tx.send(ServerEvent::DocumentChanged {
            path: String::new(),
            source: String::new(),
            revision,
        });
        let count = state.collab.peer_count(workspace).await;
        let _ = outbox_tx.send(ServerEvent::WorkspacePeers {
            count: count as u32,
        });
        if let Ok(snapshot) = session.refresh_files().await {
            session.catalog_revision.store(revision, Ordering::Relaxed);
            let _ = outbox_tx.send(ServerEvent::ProjectChanged { files: snapshot.files, revision });
        }
    }

    let collab_forwarder = workspace.clone().map(|workspace| {
        tokio::spawn(forward_workspace_changes(
            changes,
            workspace,
            Arc::clone(&state),
            Arc::clone(&session),
            outbox_tx.clone(),
        ))
    });

    // Preferences are not session state, so they arrive out of band: every
    // open socket gets the same fan-out, and the tab that made the change
    // recognises its own save by the origin it tagged it with.
    let preferences = {
        let mut changes = state.preference_changes.subscribe();
        let outbox_tx = outbox_tx.clone();
        tokio::spawn(async move {
            loop {
                match changes.recv().await {
                    Ok(change) => {
                        if outbox_tx
                            .send(ServerEvent::PreferencesChanged {
                                preferences: change.preferences,
                                origin: change.origin,
                            })
                            .is_err()
                        {
                            break;
                        }
                    }
                    // Lagged: this socket missed a change it will pick up on
                    // the next one, or on its next load. Keep listening.
                    Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => continue,
                    Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
                }
            }
        })
    };

    // A demo built on a framework arrives with packages to install first:
    // its first run waits for them instead of failing on a missing import.
    let pending_dependencies = std::mem::take(
        &mut *session
            .pending_dependencies
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner),
    );

    // The first run waits for the client's settings, which every client
    // sends first: run here, before reading anything, and it ran with a
    // fresh session's defaults — Auto Run on, a 2 s timeout, no network —
    // whatever the person had chosen, on every open, reload and reattach.
    // A demo with packages to install runs after them instead.
    let can_run = session.support.get(&session.language).is_some_and(|s| s.run);
    let mut first_settings = FirstSettings {
        run: pending_dependencies.is_empty() && can_run,
        arrived: tokio_util::sync::CancellationToken::new(),
    };
    if pending_dependencies.is_empty() && !can_run {
        let message = format!(
            "{} is unavailable; Run is disabled. Run pnpm run doctor.",
            crate::languages::packs::pack(session.language).run.expected
        );
        let _ = outbox_tx.send(ServerEvent::ServerError {
            recoverable: true,
            message,
            details: None,
        });
    }

    // Dependency installs run detached from the message loop (an `npm
    // install` must not freeze edits and cancels for three minutes), one at
    // a time, and die with the socket instead of running headless forever.
    let deps = DepsControl {
        gate: Arc::new(tokio::sync::Mutex::new(())),
        cancel: tokio_util::sync::CancellationToken::new(),
    };
    if !pending_dependencies.is_empty() {
        install_then_run(&session, &scheduler, &outbox_tx, &deps, &first_settings.arrived, pending_dependencies);
    }

    use futures_util::StreamExt;
    let replaced = loop {
        let next = tokio::select! {
            () = lease.replaced.cancelled() => break true,
            // Any frame counts, the Pong to our Ping included.
            next = tokio::time::timeout(heartbeat.silent_for, stream.next()) => next,
        };
        let Ok(Some(Ok(message))) = next else { break false };
        let text = match message {
            Message::Text(text) => text,
            Message::Binary(_) => break false,
            Message::Close(_) => break false,
            _ => continue,
        };
        if text.len() > MAX_RUNTIME_MESSAGE_BYTES {
            break false;
        }
        crate::page_cache::touch();
        let parsed: Result<RuntimeClientMessage, _> = serde_json::from_str(text.as_str());
        let message = match parsed {
            Ok(message) => message,
            Err(error) => {
                let recoverable = ServerEvent::ServerError {
                    recoverable: true,
                    message: if serde_json::from_str::<serde_json::Value>(text.as_str()).is_err() {
                        "Invalid JSON runtime message".to_string()
                    } else {
                        "Invalid runtime message".to_string()
                    },
                    details: Some(error.to_string()),
                };
                let _ = outbox_tx.send(recoverable);
                continue;
            }
        };
        if let Err(details) = message.validate() {
            let _ = outbox_tx.send(ServerEvent::ServerError {
                recoverable: true,
                message: "Invalid runtime message".to_string(),
                details: Some(details),
            });
            continue;
        }
        if message.session_id() != session.id {
            break false;
        }
        // A failure is reported by `handle_message` itself.
        let _ = handle_message(&session, &scheduler, &outbox_tx, &state.collab, &deps, &mut first_settings, message).await;
    };

    scheduler.close().await;
    deps.cancel.cancel();
    // Likewise an install: the gate is free once its processes are gone.
    let _ = tokio::time::timeout(std::time::Duration::from_secs(3), deps.gate.lock()).await;
    if let Some(workspace) = workspace.as_deref() {
        state.collab.leave(workspace, &session.id).await;
    }
    if let Some(forwarder) = collab_forwarder {
        forwarder.abort();
    }
    preferences.abort();
    if replaced {
        // Told, so it does not reconnect and take the session back — or,
        // its workspace being deleted, why it lost it: whether for good is
        // known only once the deletion is done, and the client learns it
        // then, recovering the session. A peer that is really gone never
        // reads it; the wait is bounded.
        let frame = if session.runtime_seat.is_evicted() {
            axum::extract::ws::CloseFrame { code: WORKSPACE_DELETING_CLOSE_CODE, reason: WORKSPACE_DELETING_REASON.into() }
        } else {
            axum::extract::ws::CloseFrame { code: RUNTIME_REPLACED_CLOSE_CODE, reason: REPLACED_REASON.into() }
        };
        let _ = close_tx.send(frame);
        let _ = tokio::time::timeout(std::time::Duration::from_secs(1), &mut writer).await;
    }
    writer.abort();
    session.runtime_connected.store(false, Ordering::SeqCst);
    // The seat goes to the connection that replaced this one, which owns
    // the session from here — or to the workspace's deletion, which ends
    // the session itself: no teardown to schedule.
    drop(lease);
    if replaced {
        return;
    }

    // A scratch session's directory is deleted with it, so a dropped
    // connection used to cost the user their files — and a tablet drops one
    // every time its screen locks. Wait, and only tear down if nothing has
    // attached since: `attach_generation` still reading what this connection
    // saw means nobody came back for it. The language servers get the same
    // grace: killing them on every screen lock threw away warm indexes the
    // reconnect was about to use.
    let state_for_destroy = Arc::clone(&state);
    let session_for_destroy = Arc::clone(&session);
    let session_id = session.id.clone();
    tokio::spawn(async move {
        tokio::time::sleep(RECONNECT_GRACE).await;
        // Checked and removed in one step: a reconnect racing the teardown
        // either keeps the session or finds it gone, never half of each.
        if !state_for_destroy
            .sessions
            .destroy_if_idle(&session_id, generation)
            .await
        {
            return;
        }
        drop(session_for_destroy);
        state_for_destroy.lsp_registry.close_session(&session_id).await;
    });
}

/// What a connection's first settings.update decides.
struct FirstSettings {
    /// Whether they start the connection's first run.
    run: bool,
    /// Cancelled once they are applied: a demo's run after its installs
    /// waits for this, not for whatever the session held before.
    arrived: tokio_util::sync::CancellationToken,
}

/// One dependency operation at a time from this socket, cancelled when it
/// goes. Across sessions, the workspace's own gate (`deps::lock_workspace`)
/// serializes them: a persistent workspace is shared.
struct DepsControl {
    gate: Arc<tokio::sync::Mutex<()>>,
    cancel: tokio_util::sync::CancellationToken,
}

/// Reads and reports what the workspace declares. Cheap enough to run
/// after every change instead of caching it.
async fn send_deps_catalog(
    session: &Arc<Session>,
    outbox: &crate::domain::scheduler::Outbox,
) {
    let language = session.language;
    let Some(support) = crate::languages::deps::support(language) else {
        let _ = outbox.send(ServerEvent::DepsCatalog {
            language,
            supported: false,
            manifest: None,
            input_hint: None,
            runs_untrusted_code: false,
            dependencies: Vec::new(),
        });
        return;
    };
    // The program can write it, and the message loop waits for this.
    let text = crate::exec::beneath::read_text(&session.root, &session.root.join(support.manifest))
        .await
        .unwrap_or_default();
    let _ = outbox.send(ServerEvent::DepsCatalog {
        language,
        supported: true,
        manifest: Some(support.manifest.to_string()),
        input_hint: Some(support.input_hint.to_string()),
        runs_untrusted_code: support.runs_untrusted_code,
        dependencies: crate::languages::deps::parse_manifest(language, &text),
    });
}

/// Runs one dependency command. Installing is the only step in Atomis that
/// may reach the network, and only outbound HTTPS: the sandbox policy is
/// widened for this process alone, never for builds or user code.
/// Hands a dependency command to its own task, so the message loop keeps
/// serving edits and cancels while a package manager talks to the network.
/// A new session's dependencies, one after another under the dependency
/// gate (the Dependencies view shows each), then the session's first run.
/// A failed install is reported and the rest still tried: the run that
/// follows shows what is missing better than a silent stop would.
fn install_then_run(
    session: &Arc<Session>,
    scheduler: &Arc<RunScheduler>,
    outbox: &crate::domain::scheduler::Outbox,
    deps: &DepsControl,
    settings_arrived: &tokio_util::sync::CancellationToken,
    names: Vec<crate::protocol::DependencyName>,
) {
    let Ok(guard) = Arc::clone(&deps.gate).try_lock_owned() else {
        return;
    };
    let session = Arc::clone(session);
    let scheduler = Arc::clone(scheduler);
    let outbox = outbox.clone();
    let cancel = deps.cancel.child_token();
    let settings_arrived = settings_arrived.clone();
    tokio::spawn(async move {
        let _guard = guard;
        let Some(_workspace) = wait_for_workspace(&session, &outbox, &cancel).await else {
            return;
        };
        for name in names {
            if cancel.is_cancelled() {
                return;
            }
            if let Err(error) = run_deps_command(&session, &outbox, name, true, cancel.clone()).await {
                let _ = outbox.send(ServerEvent::ServerError {
                    recoverable: true,
                    message: error,
                    details: None,
                });
            }
        }
        // The socket may have gone during the last install; the scheduler
        // refuses a run once closed, and this one is not even asked.
        if cancel.is_cancelled() {
            return;
        }
        // Usually long since arrived — but an install that fails at once
        // (no package manager) must not read a fresh session's defaults.
        tokio::select! {
            () = settings_arrived.cancelled() => {}
            () = cancel.cancelled() => return,
        }
        let auto_run = session.settings.lock().await.auto_run;
        if auto_run && session.support.get(&session.language).is_some_and(|support| support.run) {
            let version = session.version().await;
            scheduler.run(version, Some(session.language)).await;
        }
    });
}

/// The gate refuses a second command while one runs; the socket's token
/// reaches both child processes, so closing the tab leaves no headless npm.
fn spawn_deps_command(
    session: &Arc<Session>,
    outbox: &crate::domain::scheduler::Outbox,
    deps: &DepsControl,
    name: crate::protocol::DependencyName,
    installing: bool,
) -> Result<(), String> {
    let Ok(guard) = Arc::clone(&deps.gate).try_lock_owned() else {
        return Err("A dependency operation is already running".to_string());
    };
    let session = Arc::clone(session);
    let outbox = outbox.clone();
    let cancel = deps.cancel.child_token();
    tokio::spawn(async move {
        let _guard = guard;
        let Some(_workspace) = wait_for_workspace(&session, &outbox, &cancel).await else {
            return;
        };
        if let Err(error) = run_deps_command(&session, &outbox, name, installing, cancel).await {
            let _ = outbox.send(ServerEvent::ServerError {
                recoverable: true,
                message: error,
                details: None,
            });
        }
    });
    Ok(())
}

/// The workspace's dependency gate, said out loud when another session
/// holds it; `None` if this socket closed while waiting.
async fn wait_for_workspace(
    session: &Arc<Session>,
    outbox: &crate::domain::scheduler::Outbox,
    cancel: &tokio_util::sync::CancellationToken,
) -> Option<tokio::sync::OwnedMutexGuard<()>> {
    if crate::languages::deps::workspace_busy(&session.root) {
        let _ = outbox.send(ServerEvent::DepsOutput {
            stream: crate::protocol::Stream::Stdout,
            chunk: "Waiting for another session's dependency operation in this workspace…\n".to_string(),
        });
    }
    crate::languages::deps::lock_workspace(&session.root, cancel).await
}

async fn run_deps_command(
    session: &Arc<Session>,
    outbox: &crate::domain::scheduler::Outbox,
    name: crate::protocol::DependencyName,
    installing: bool,
    cancel: tokio_util::sync::CancellationToken,
) -> Result<(), String> {
    let language = session.language;
    let support = crate::languages::deps::support(language).ok_or("This language has no package manager")?;
    // An install is work in flight like a run: the idle logic must not
    // release the page cache under the files it is writing.
    let _in_flight = crate::metrics::METRICS.run_started();
    let settings = session.settings.lock().await.clone();
    // Install scripts are third-party code: no writes to the shared cache.
    let base = session.program_sandbox(&settings);
    let sandbox = match (&base, installing) {
        (Some(policy), true) => Some(std::sync::Arc::new(crate::exec::sandbox::with_fetch_network(
            policy,
        ))),
        (policy, _) => policy.clone(),
    };

    // Removing where the toolchain has no command for it (zig) is a
    // manifest edit, not a process.
    if !installing && support.remove.is_none() {
        let path = session.root.join(support.manifest);
        let text = crate::exec::beneath::read(&session.root, &path)
            .await
            .map_err(|error| error.to_string())
            .and_then(|bytes| String::from_utf8(bytes).map_err(|error| error.to_string()))?;
        let state = match crate::languages::deps::manifest_without(language, &text, name.as_str()) {
            Some(updated) => {
                crate::exec::beneath::write(&session.root, &path, updated, None)
                    .await
                    .map_err(|error| error.to_string())?;
                crate::protocol::DepsState::Idle
            }
            None => crate::protocol::DepsState::Failed,
        };
        send_deps_catalog(session, outbox).await;
        let _ = outbox.send(ServerEvent::DepsState {
            state,
            name: Some(name.to_string()),
            error: (state == crate::protocol::DepsState::Failed)
                .then(|| "not found in the manifest".to_string()),
        });
        return Ok(());
    }

    let template = if installing {
        support.add
    } else {
        support.remove.unwrap_or(support.add)
    };
    let (command, leading) = template.split_first().ok_or("empty command")?;
    let mut args: Vec<String> = leading.iter().map(|arg| (*arg).to_string()).collect();
    if installing {
        args.extend(crate::languages::deps::add_arguments(language, name.as_str()));
    } else {
        args.push(crate::languages::deps::remove_argument(language, name.as_str()));
    }

    let _ = outbox.send(ServerEvent::DepsState {
        state: if installing {
            crate::protocol::DepsState::Installing
        } else {
            crate::protocol::DepsState::Removing
        },
        name: Some(name.to_string()),
        error: None,
    });

    // The toolchain's own environment, then what this command needs: a
    // removal pins every package manager offline.
    let mut env = crate::languages::packs::toolchain_env(language, &session.root);
    env.extend(crate::languages::deps::command_env(support, installing));

    let stdout_events = outbox.clone();
    let stderr_events = outbox.clone();
    let result = crate::exec::supervisor::run(
        command,
        &args,
        crate::exec::supervisor::RunOptions {
            cwd: session.root.clone(),
            // Fetching a dependency tree is slower than a build.
            limits: crate::exec::supervisor::ProcessLimits::new(180_000, 512 * 1024, 512 * 1024),
            cancel: cancel.clone(),
            probe_fd: false,
            env,
            sandbox: sandbox.clone(),
            callbacks: crate::exec::supervisor::StreamCallbacks {
                stdout: Some(Box::new(move |chunk: &str| {
                    let _ = stdout_events.send(ServerEvent::DepsOutput {
                        stream: crate::protocol::Stream::Stdout,
                        chunk: chunk.to_string(),
                    });
                })),
                stderr: Some(Box::new(move |chunk: &str| {
                    let _ = stderr_events.send(ServerEvent::DepsOutput {
                        stream: crate::protocol::Stream::Stderr,
                        chunk: chunk.to_string(),
                    });
                })),
                probe: None,
                probe_capped: None,
                quiet: None,
            },
        },
    )
    .await;

    // Pull the sources too, while the grant is still open: the build that
    // follows runs offline and would fail on a missing download.
    let mut result = result;
    if installing && result.exit_code == Some(0) {
        if let Some(fetch) = support.fetch_after_add {
            let (fetch_command, fetch_args) = fetch.split_first().ok_or("empty fetch command")?;
            let fetch_events = outbox.clone();
            result = crate::exec::supervisor::run(
                fetch_command,
                &fetch_args
                    .iter()
                    .map(|arg| (*arg).to_string())
                    .collect::<Vec<_>>(),
                crate::exec::supervisor::RunOptions {
                    cwd: session.root.clone(),
                    limits: crate::exec::supervisor::ProcessLimits::new(180_000, 512 * 1024, 512 * 1024),
                    cancel: cancel.clone(),
                    probe_fd: false,
                    env: crate::languages::packs::toolchain_env(language, &session.root)
                        .into_iter()
                        .chain(
                            support
                                .fetch_env
                                .iter()
                                .map(|(key, value)| ((*key).to_string(), (*value).to_string())),
                        )
                        .collect(),
                    sandbox: sandbox.clone(),
                    callbacks: crate::exec::supervisor::StreamCallbacks {
                        stderr: Some(Box::new(move |chunk: &str| {
                            let _ = fetch_events.send(ServerEvent::DepsOutput {
                                stream: crate::protocol::Stream::Stderr,
                                chunk: chunk.to_string(),
                            });
                        })),
                        ..Default::default()
                    },
                },
            )
            .await;
        }
    }

    send_deps_catalog(session, outbox).await;
    if result.exit_code == Some(0) {
        let _ = outbox.send(ServerEvent::DepsState {
            state: crate::protocol::DepsState::Idle,
            name: Some(name.to_string()),
            error: None,
        });
        Ok(())
    } else {
        let reason = if result.timed_out {
            "timed out".to_string()
        } else if result.stderr.is_empty() {
            format!("{command} exited with {:?}", result.exit_code)
        } else {
            result.stderr.clone()
        };
        let _ = outbox.send(ServerEvent::DepsState {
            state: crate::protocol::DepsState::Failed,
            name: Some(name.to_string()),
            error: Some(reason),
        });
        Ok(())
    }
}

/// Applies one client message. A failure is reported here — the error,
/// and for a mutation its refusal with what to undo it by, both before the
/// edit lock goes — and returned for the caller to know.
async fn handle_message(
    session: &Arc<Session>,
    scheduler: &Arc<RunScheduler>,
    outbox: &crate::domain::scheduler::Outbox,
    collab: &crate::domain::collab::Collab,
    deps: &DepsControl,
    first_settings: &mut FirstSettings,
    message: RuntimeClientMessage,
) -> Result<(), String> {
    let version = message.mutation_version();
    // What a shared workspace needs to hear about the mutation. A scratch
    // session shares nothing, so it copies nothing — the source of a
    // keystroke least of all.
    let shared = match (&message, session.workspace_id.is_some()) {
        (_, false) => None,
        (RuntimeClientMessage::DocumentUpdate { path, source, base_revision, .. }, true) =>
            Some((path.clone(), Some(source.clone()), *base_revision)),
        (RuntimeClientMessage::FileCreate { path, base_revision, .. }
        | RuntimeClientMessage::FileRename { path, base_revision, .. }
        | RuntimeClientMessage::FileDelete { path, base_revision, .. }, true) =>
            Some((path.clone(), None, *base_revision)),
        (RuntimeClientMessage::WorkspaceReset { base_revision, .. }, true) =>
            Some((String::new(), None, *base_revision)),
        _ => None,
    };
    let lock = match session.workspace_id.as_deref() {
        Some(workspace) if version.is_some() || matches!(message, RuntimeClientMessage::RunRequest { .. }) =>
            Some(collab.edit_lock(workspace).await),
        _ => None,
    };
    let guard = match &lock { Some(lock) => Some(lock.lock().await), None => None };
    let file_operation = message.is_file_operation();
    if let Some(workspace) = session.workspace_id.as_deref() {
        if let Some((path, _, base)) = &shared {
            if let Err(conflict) = collab.check_writer_base(workspace, &session.id, *base).await {
                refuse_conflict(session, outbox, path, version, file_operation, conflict).await;
                return Ok(());
            }
        }
    }
    // The previous edit already updated this snapshot. A peer advances
    // the revision under this same lock, even if its broadcast is pending.
    // Explicit runs and structural changes still pick up external files.
    let synced = match (&lock, session.workspace_id.as_deref()) {
        (Some(_), Some(workspace)) if matches!(message, RuntimeClientMessage::DocumentUpdate { .. })
            && session.catalog_revision.load(Ordering::Relaxed) == collab.revision(workspace).await => Ok(()),
        (Some(_), Some(_)) => session.sync_files().await,
        _ => Ok(()),
    };
    // A run changes no file: it needed the lock to read them. An interactive
    // one still waits here for the run before it, and the edits of the other
    // tabs do not.
    let _guard = guard.filter(|_| !matches!(message, RuntimeClientMessage::RunRequest { .. }));
    let handled = match synced {
        Ok(()) => handle_message_inner(session, scheduler, outbox, deps, first_settings, message).await,
        Err(error) => Err(error),
    };
    if let Err(error) = handled {
        let _ = outbox.send(ServerEvent::ServerError { recoverable: true, message: error.clone(), details: None });
        if let Some(document_version) = version {
            // Still under the edit lock: the store was refreshed under it
            // before the operation was tried, and no peer's change can be
            // queued for this client between taking these files and
            // sending them. Taken after the lock went, they could be older
            // than a project.changed sent just before them, and the client
            // would put files back to text a peer had already replaced.
            let files = if file_operation { Some(session.current().await.files) } else { None };
            let _ = outbox.send(ServerEvent::DocumentRefused { document_version, files });
        }
        return Err(error);
    }
    if let Some(version) = version {
        if let (Some(workspace), Some((path, source, base))) = (session.workspace_id.as_deref(), shared) {
            let recorded = match source {
                Some(source) => collab.record_edit(workspace, &session.id, &path, &source, base).await,
                None => collab.record_files(workspace, &session.id, base).await,
            };
            // The revision moved after the check above: the same answer
            // that check gives, so the client learns the revision it is
            // behind rather than reading a bare error.
            let revision = match recorded {
                Ok(revision) => revision,
                Err(conflict) => {
                    refuse_conflict(session, outbox, &path, Some(version), file_operation, conflict).await;
                    return Ok(());
                }
            };
            session.catalog_revision.store(revision, Ordering::Relaxed);
            let _ = outbox.send(ServerEvent::DocumentChanged { path: String::new(), source: String::new(), revision });
        }
        let _ = outbox.send(ServerEvent::DocumentSaved { document_version: version });
    }
    Ok(())
}

/// Relays what other sessions do in this session's workspace, until the
/// connection's outbox closes.
async fn forward_workspace_changes(
    mut changes: tokio::sync::broadcast::Receiver<crate::domain::collab::WorkspaceChange>,
    workspace: String,
    shared_state: Arc<AppState>,
    peer_session: Arc<Session>,
    outbox_tx: crate::domain::scheduler::Outbox,
) {
    let own_id = peer_session.id.clone();
    // The files on disk and the revision they are at, read under the edit
    // lock so the two agree.
    let resync = || async {
        let lock = shared_state.collab.edit_lock(&workspace).await;
        let _guard = lock.lock().await;
        match peer_session.refresh_files().await {
            Ok(snapshot) => {
                let revision = shared_state.collab.revision(&workspace).await;
                peer_session.catalog_revision.store(revision, Ordering::Relaxed);
                outbox_tx.send(ServerEvent::ProjectChanged { files: snapshot.files, revision }).is_ok()
            }
            Err(_) => !outbox_tx.is_closed(),
        }
    };
    loop {
        match changes.recv().await {
            Ok(crate::domain::collab::WorkspaceChange::Files { workspace: which, origin }) => {
                if which != workspace || origin == own_id { continue; }
                if !resync().await { break; }
            }
            Ok(crate::domain::collab::WorkspaceChange::Peers {
                workspace: which,
                count,
            }) => {
                if which != workspace {
                    continue;
                }
                if outbox_tx
                    .send(ServerEvent::WorkspacePeers {
                        count: count as u32,
                    })
                    .is_err()
                {
                    break;
                }
            }
            Ok(crate::domain::collab::WorkspaceChange::Document {
                workspace: which,
                origin,
                path,
                source,
                revision,
            }) => {
                // Skip our own echo: we already have it on screen.
                if which != workspace || origin == own_id {
                    continue;
                }
                if outbox_tx
                    .send(ServerEvent::DocumentChanged {
                        path,
                        source,
                        revision,
                    })
                    .is_err()
                {
                    break;
                }
            }
            // Lagged: whatever was missed may have been an edit to a file
            // this client then edits on top of a revision it adopts from
            // the next event, and a peer's change would be overwritten.
            // So the client gets the files as they are now, and the
            // revision they are at, as on any change it did not see.
            Err(tokio::sync::broadcast::error::RecvError::Lagged(_)) => {
                if !resync().await { break; }
            }
            Err(tokio::sync::broadcast::error::RecvError::Closed) => break,
        }
    }
}

/// A write built on a revision that has moved on: says which revision is
/// current, and refuses the edit — a refused file operation with the files
/// the server now holds, so the client can undo it.
async fn refuse_conflict(
    session: &Arc<Session>,
    outbox: &crate::domain::scheduler::Outbox,
    path: &str,
    version: Option<u64>,
    file_operation: bool,
    conflict: crate::domain::collab::Conflict,
) {
    let _ = outbox.send(ServerEvent::DocumentConflict { path: path.to_string(), revision: conflict.current });
    if let Some(version) = version {
        let files = if file_operation {
            session.refresh_files().await.ok().map(|snapshot| snapshot.files)
        } else {
            None
        };
        let _ = outbox.send(ServerEvent::DocumentRefused { document_version: version, files });
    }
}

async fn handle_message_inner(
    session: &Arc<Session>, scheduler: &Arc<RunScheduler>,
    outbox: &crate::domain::scheduler::Outbox, deps: &DepsControl,
    first_settings: &mut FirstSettings,
    message: RuntimeClientMessage,
) -> Result<(), String> {
    match message {
        RuntimeClientMessage::DepsList { .. } => {
            send_deps_catalog(session, outbox).await;
            Ok(())
        }
        RuntimeClientMessage::DepsAdd { name, .. } => {
            spawn_deps_command(session, outbox, deps, name, true)
        }
        RuntimeClientMessage::DepsRemove { name, .. } => {
            spawn_deps_command(session, outbox, deps, name, false)
        }
        RuntimeClientMessage::DocumentUpdate {
            version,
            path,
            source,
            ..
        } => {
            let version = session.update(version, &path, source).await?;
            after_store_change(session, scheduler, outbox, version, None, &path).await;
            Ok(())
        }
        RuntimeClientMessage::FileCreate {
            version,
            path,
            source,
            ..
        } => {
            let snapshot = session.create_file(version, &path, &source).await?;
            after_store_change(session, scheduler, outbox, snapshot.version, Some(snapshot.files), &path).await;
            Ok(())
        }
        RuntimeClientMessage::FileRename {
            version,
            path,
            new_path,
            ..
        } => {
            let snapshot = session.rename_file(version, &path, &new_path).await?;
            after_store_change(session, scheduler, outbox, snapshot.version, Some(snapshot.files), &path).await;
            Ok(())
        }
        RuntimeClientMessage::FileDelete { version, path, .. } => {
            let snapshot = session.delete_file(version, &path).await?;
            after_store_change(session, scheduler, outbox, snapshot.version, Some(snapshot.files), &path).await;
            Ok(())
        }
        RuntimeClientMessage::WorkspaceReset { version, scaffold, .. } => {
            scheduler.cancel().await;
            let snapshot = session.reset_files(version, scaffold).await?;
            after_store_change(session, scheduler, outbox, snapshot.version, Some(snapshot.files), packs::pack(session.language).entry_file).await;
            Ok(())
        }
        RuntimeClientMessage::RunRequest {
            version, language, interactive, ..
        } => {
            let target = language.unwrap_or(session.language);
            if !session.support.get(&target).is_some_and(|s| s.run) {
                return Err(run_disabled_message(target));
            }
            if version != session.version().await {
                return Err("Run version is not current".to_string());
            }
            if interactive.unwrap_or(false) {
                scheduler.run_interactive(version, Some(target)).await;
            } else {
                scheduler.request_run(version, Some(target));
            }
            Ok(())
        }
        RuntimeClientMessage::StdinWrite { data, eof, .. } => {
            use crate::exec::supervisor::LiveInput;
            let written = if data.is_empty() {
                Ok(())
            } else {
                scheduler.write_stdin(LiveInput::Data(data.into_bytes())).await
            };
            // The end of file goes through even when the text before it was
            // refused (a full queue): the client has closed its input by
            // then, and a program left waiting for an EOF nobody can send
            // any more could only be stopped.
            if eof.unwrap_or(false) {
                let ended = scheduler.write_stdin(LiveInput::Eof).await;
                written?;
                return ended;
            }
            written
        }
        RuntimeClientMessage::InputUpdate { text, .. } => {
            // New input is a new program run, like an edit: Auto Run picks
            // it up, debounced, in the language that ran last.
            if session.set_input(text).await? {
                scheduler.document_updated(None).await;
            }
            Ok(())
        }
        RuntimeClientMessage::RunCancel { .. } => {
            scheduler.cancel().await;
            let version = session.version().await;
            let _ = outbox.send(ServerEvent::RunStateEvent {
                document_version: version,
                run_id: None,
                state: RunState::Cancelled,
            });
            Ok(())
        }
        RuntimeClientMessage::SettingsUpdate {
            auto_run,
            auto_inspect,
            debounce_ms,
            timeout_ms,
            manual_probe_ids,
            sandbox,
            network,
            serve,
            ..
        } => {
            let serve = serve.unwrap_or(false);
            let switched = {
                let mut settings = session.settings.lock().await;
                let switched = settings.serve != serve;
                *settings = SessionSettings {
                    auto_run,
                    auto_inspect,
                    debounce_ms,
                    timeout_ms,
                    manual_probe_ids,
                    // A client that predates the toggle keeps the default.
                    sandbox: sandbox.unwrap_or_else(|| {
                        crate::exec::sandbox::detect_support().available()
                    }),
                    network: network.unwrap_or(false),
                    interactive: false,
                    serve,
                };
                switched
            };
            first_settings.arrived.cancel();
            if std::mem::take(&mut first_settings.run) {
                // The connection's first settings start its first run, with
                // them — or, with Auto Run off, no run at all.
                let version = session.version().await;
                if auto_run {
                    scheduler.run(version, Some(session.language)).await;
                } else {
                    let _ = outbox.send(ServerEvent::RunStateEvent {
                        document_version: version,
                        run_id: None,
                        state: RunState::Idle,
                    });
                }
            } else if switched {
                // Into server mode, the program restarts as one; out of it,
                // the running server stops — the same path an edit takes.
                scheduler.document_updated(None).await;
            }
            Ok(())
        }
    }
}

async fn after_store_change(
    session: &Arc<Session>,
    scheduler: &Arc<RunScheduler>,
    outbox: &crate::domain::scheduler::Outbox,
    version: u64,
    catalog: Option<Vec<crate::protocol::ProjectFile>>,
    path: &str,
) {
    // The catalog carries every file's full source, so echoing it after a
    // keystroke sent the whole project back for a one-character edit — on a
    // tablet over a tailnet, on every keystroke. The client already has the
    // text it just typed; only a change to the set of files tells it
    // something it does not know.
    if let Some(files) = catalog {
        let _ = outbox.send(ServerEvent::ProjectFiles {
            document_version: version,
            files,
        });
    }
    let language = packs::pack_for_path(path)
        .map(|p| p.id)
        .unwrap_or(session.language);
    if session.support.get(&language).is_some_and(|s| s.run) {
        scheduler.document_updated(Some(language)).await;
    } else {
        let _ = outbox.send(ServerEvent::RunStateEvent {
            document_version: version,
            run_id: None,
            state: RunState::Idle,
        });
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::domain::scheduler::{Runner, RunnerFuture};
    use crate::domain::session::SessionSettings;
    use futures_util::{SinkExt, StreamExt};
    use tokio_tungstenite::tungstenite::Message as Frame;

    type Client = tokio_tungstenite::WebSocketStream<
        tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>,
    >;

    const WAIT: std::time::Duration = std::time::Duration::from_secs(5);

    fn idle_runner() -> Runner {
        Arc::new(|_, _, _, _, _, _| Box::pin(async { None }) as RunnerFuture)
    }

    async fn registered_session() -> (Arc<AppState>, Arc<Session>) {
        let state = Arc::new(AppState::new(None));
        let root = std::env::temp_dir().join(format!("atomis-ws-test-{}", crate::util::random_hex(8)));
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root);
        state.sessions.register(Arc::clone(&session)).await;
        (state, session)
    }

    /// A real server for one session, on a port of its own.
    async fn serve(state: Arc<AppState>, session: Arc<Session>, heartbeat: Heartbeat, runner: Runner) -> String {
        let app = axum::Router::new().route(
            "/ws",
            axum::routing::get(move |upgrade: axum::extract::ws::WebSocketUpgrade,
                                     axum::extract::Query(query): axum::extract::Query<std::collections::HashMap<String, String>>| {
                let (state, session, runner) = (Arc::clone(&state), Arc::clone(&session), Arc::clone(&runner));
                let tab = query.get("tab").cloned();
                async move {
                    upgrade.on_upgrade(move |socket| {
                        serve_runtime(state, session, socket, tab, heartbeat, move |session, outbox| {
                            RunScheduler::with_runner(session, outbox, runner)
                        })
                    })
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        format!("ws://{address}/ws")
    }

    async fn connect(url: &str) -> Client {
        tokio_tungstenite::connect_async(url).await.expect("runtime socket").0
    }

    /// The next frame that is not a ping, or `None` once the socket ends.
    async fn next_frame(client: &mut Client) -> Option<Frame> {
        loop {
            match tokio::time::timeout(WAIT, client.next()).await.expect("a frame in time") {
                Some(Ok(Frame::Ping(_) | Frame::Pong(_))) => continue,
                Some(Ok(frame)) => return Some(frame),
                _ => return None,
            }
        }
    }

    async fn until(what: &str, condition: impl Fn() -> bool) {
        let deadline = tokio::time::Instant::now() + WAIT;
        while !condition() {
            assert!(tokio::time::Instant::now() < deadline, "timed out waiting until {what}");
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }

    /// A tablet that lost its network asleep left a socket the server
    /// still believes in; the one it opens on waking must get the session,
    /// not a refusal it retries forever.
    #[tokio::test]
    async fn a_new_connection_takes_the_session_from_the_one_it_replaces() {
        let (state, session) = registered_session().await;
        let url = serve(Arc::clone(&state), Arc::clone(&session), Heartbeat::default(), idle_runner()).await;
        let mut old = connect(&url).await;
        until("the first socket holds the session", || session.runtime_connected.load(Ordering::SeqCst)).await;

        let mut new = connect(&url).await;
        loop {
            match next_frame(&mut old).await {
                Some(Frame::Text(_)) => continue,
                Some(Frame::Close(Some(frame))) => {
                    assert_eq!(u16::from(frame.code), RUNTIME_REPLACED_CLOSE_CODE);
                    break;
                }
                other => panic!("the replaced socket must be told why it closed, got {other:?}"),
            }
        }

        // The new one is served...
        new.send(Frame::text("not json")).await.unwrap();
        loop {
            match next_frame(&mut new).await {
                Some(Frame::Text(text)) if text.contains("Invalid JSON runtime message") => break,
                Some(Frame::Text(_)) => continue,
                other => panic!("the new socket must be served, got {other:?}"),
            }
        }
        // ...and the old one's teardown left the session attached to it.
        assert!(session.runtime_connected.load(Ordering::SeqCst));
        assert!(!state.sessions.destroy_if_idle(&session.id, 1).await);
        assert!(state.sessions.is_registered(&session).await);
    }

    /// The close frame that says a tab was replaced can be lost; the tab
    /// then sees an ordinary drop and reconnects. Pre-fix that reconnect
    /// took the session back from the tab that had replaced it.
    #[tokio::test]
    async fn a_tab_another_tab_replaced_cannot_take_the_session_back() {
        let (state, session) = registered_session().await;
        let url = serve(Arc::clone(&state), Arc::clone(&session), Heartbeat::default(), idle_runner()).await;
        let mut old = connect(&format!("{url}?tab=old-tab")).await;
        until("the first tab holds the session", || session.runtime_connected.load(Ordering::SeqCst)).await;
        let mut new = connect(&format!("{url}?tab=new-tab")).await;
        // The old tab never reads its 4409: as far as it knows, the
        // network dropped. It reconnects.
        until("the new tab holds the session", || session.attach_generation.load(Ordering::SeqCst) == 2).await;
        drop(old.close(None).await);
        let generation = session.attach_generation.load(Ordering::SeqCst);
        let mut retry = connect(&format!("{url}?tab=old-tab")).await;
        loop {
            match next_frame(&mut retry).await {
                Some(Frame::Close(Some(frame))) => {
                    assert_eq!(u16::from(frame.code), RUNTIME_REPLACED_CLOSE_CODE);
                    break;
                }
                Some(Frame::Text(_)) => continue,
                other => panic!("the replaced tab must be refused, got {other:?}"),
            }
        }
        // Not counted as attaching: the new tab's teardown still finds it.
        assert_eq!(session.attach_generation.load(Ordering::SeqCst), generation);
        // The new tab is still served...
        new.send(Frame::text("not json")).await.unwrap();
        loop {
            match next_frame(&mut new).await {
                Some(Frame::Text(text)) if text.contains("Invalid JSON runtime message") => break,
                Some(Frame::Text(_)) => continue,
                other => panic!("the new tab must keep the session, got {other:?}"),
            }
        }
        // ...and takes it back from its own stale socket, as a tablet
        // waking on a new network does.
        let mut again = connect(&format!("{url}?tab=new-tab")).await;
        loop {
            match next_frame(&mut new).await {
                Some(Frame::Text(_)) => continue,
                Some(Frame::Close(Some(frame))) => {
                    assert_eq!(u16::from(frame.code), RUNTIME_REPLACED_CLOSE_CODE);
                    break;
                }
                other => panic!("the stale socket must be told, got {other:?}"),
            }
        }
        again.send(Frame::text("not json")).await.unwrap();
        loop {
            match next_frame(&mut again).await {
                Some(Frame::Text(text)) if text.contains("Invalid JSON runtime message") => break,
                Some(Frame::Text(_)) => continue,
                other => panic!("the same tab must get its session back, got {other:?}"),
            }
        }
        // Once that tab is gone there is nobody to take the session back
        // from: the replaced one may have it again.
        drop(again.close(None).await);
        until("the new tab let go", || !session.runtime_seat.displaced(Some("old-tab"))).await;
        let mut back = connect(&format!("{url}?tab=old-tab")).await;
        back.send(Frame::text("not json")).await.unwrap();
        loop {
            match next_frame(&mut back).await {
                Some(Frame::Text(text)) if text.contains("Invalid JSON runtime message") => break,
                Some(Frame::Text(_)) => continue,
                other => panic!("a free session must take the replaced tab back, got {other:?}"),
            }
        }
    }

    fn settings(auto_run: bool, timeout_ms: u64) -> Frame {
        Frame::text(
            serde_json::json!({
                "type": "settings.update",
                "sessionId": "test-session",
                "autoRun": auto_run,
                "autoInspect": true,
                "debounceMs": 400,
                "timeoutMs": timeout_ms,
                "manualProbeIds": [],
            })
            .to_string(),
        )
    }

    /// The timeout of every run the runner was asked for.
    fn recording_runner() -> (Runner, Arc<std::sync::Mutex<Vec<u64>>>) {
        let runs = Arc::new(std::sync::Mutex::new(Vec::new()));
        let seen = Arc::clone(&runs);
        let runner: Runner = Arc::new(move |_, _, _, settings: SessionSettings, _, _| {
            seen.lock().unwrap().push(settings.timeout_ms);
            Box::pin(async { None }) as RunnerFuture
        });
        (runner, runs)
    }

    /// The first run used to start before the client's settings were read:
    /// Auto Run off still ran on every open and reattach, and a 10 s
    /// timeout was 2 s for that run.
    #[tokio::test]
    async fn the_first_run_waits_for_the_clients_settings_and_obeys_them() {
        let (state, session) = registered_session().await;
        let (runner, runs) = recording_runner();
        let url = serve(state, Arc::clone(&session), Heartbeat::default(), runner).await;

        let mut client = connect(&url).await;
        until("the socket holds the session", || session.runtime_connected.load(Ordering::SeqCst)).await;
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert!(runs.lock().unwrap().is_empty(), "nothing runs before the settings");
        client.send(settings(true, 10_000)).await.unwrap();
        until("the first run starts", || !runs.lock().unwrap().is_empty()).await;
        assert_eq!(*runs.lock().unwrap(), [10_000], "with the client's timeout");
        // Later settings are settings, not another first run.
        client.send(settings(true, 5_000)).await.unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert_eq!(runs.lock().unwrap().len(), 1);
        drop(client);

        // Reattached with Auto Run off: told it is idle, and nothing runs.
        until("the first socket is gone", || !session.runtime_connected.load(Ordering::SeqCst)).await;
        let mut client = connect(&url).await;
        client.send(settings(false, 10_000)).await.unwrap();
        loop {
            match next_frame(&mut client).await {
                Some(Frame::Text(text)) if text.contains("\"run.state\"") && text.contains("\"idle\"") => break,
                Some(Frame::Text(_)) => continue,
                other => panic!("expected an idle run state, got {other:?}"),
            }
        }
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert_eq!(runs.lock().unwrap().len(), 1, "Auto Run off runs nothing on reattach");
    }

    /// The replaced connection's run must have ended before the new one is
    /// served: a server slow to take its SIGTERM still holds the port.
    #[tokio::test]
    async fn the_replaced_connections_run_ends_before_the_new_one_is_served() {
        let (state, session) = registered_session().await;
        let log = Arc::new(std::sync::Mutex::new(Vec::<&'static str>::new()));
        let seen = Arc::clone(&log);
        let runner: Runner = Arc::new(move |_, _, _, _, cancel: tokio_util::sync::CancellationToken, _| {
            let seen = Arc::clone(&seen);
            Box::pin(async move {
                seen.lock().unwrap().push("run started");
                cancel.cancelled().await;
                tokio::time::sleep(std::time::Duration::from_millis(300)).await;
                seen.lock().unwrap().push("run ended");
                None
            }) as RunnerFuture
        });
        let url = serve(state, Arc::clone(&session), Heartbeat::default(), runner).await;
        let mut old = connect(&url).await;
        old.send(settings(true, 2_000)).await.unwrap();
        until("the run starts", || log.lock().unwrap().len() == 1).await;

        let mut new = connect(&url).await;
        new.send(Frame::text("not json")).await.unwrap();
        loop {
            match next_frame(&mut new).await {
                Some(Frame::Text(text)) if text.contains("Invalid JSON runtime message") => break,
                Some(Frame::Text(_)) => continue,
                other => panic!("the new socket must be served, got {other:?}"),
            }
        }
        log.lock().unwrap().push("new served");
        assert_eq!(*log.lock().unwrap(), ["run started", "run ended", "new served"]);
        drop(old);
    }

    /// Deleting a workspace ended its sessions but not the runtime socket
    /// attached to one: its run went on, writing into the directory being
    /// removed and listening on a port handed back to the pool. The socket
    /// is told the workspace is being deleted — a code it recovers from,
    /// since the removal may yet fail. Pre-fix it was told the workspace
    /// was deleted (4410), and stayed down even when it was not.
    #[tokio::test]
    async fn deleting_a_workspace_stops_its_run_and_tells_the_socket_why() {
        let state = Arc::new(AppState::new(None));
        let root = std::env::temp_dir().join(format!("atomis-ws-test-{}", crate::util::random_hex(8)));
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root);
        let mut session = Arc::try_unwrap(session).ok().expect("sole owner");
        session.workspace_id = Some("ws-deleted".into());
        let session = Arc::new(session);
        state.sessions.register(Arc::clone(&session)).await;
        let log = Arc::new(std::sync::Mutex::new(Vec::<&'static str>::new()));
        let seen = Arc::clone(&log);
        let runner: Runner = Arc::new(move |_, _, _, _, cancel: tokio_util::sync::CancellationToken, _| {
            let seen = Arc::clone(&seen);
            Box::pin(async move {
                seen.lock().unwrap().push("run started");
                cancel.cancelled().await;
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
                seen.lock().unwrap().push("run ended");
                None
            }) as RunnerFuture
        });
        let url = serve(Arc::clone(&state), Arc::clone(&session), Heartbeat::default(), runner).await;
        let mut client = connect(&url).await;
        client.send(settings(true, 2_000)).await.unwrap();
        until("the run starts", || log.lock().unwrap().len() == 1).await;

        let ended = state.sessions.delete_workspace("ws-deleted").await.end_sessions().await;
        assert_eq!(ended, std::slice::from_ref(&session.id));
        assert_eq!(*log.lock().unwrap(), ["run started", "run ended"], "the run outlived its session");
        assert!(!session.runtime_connected.load(Ordering::SeqCst));
        loop {
            match next_frame(&mut client).await {
                Some(Frame::Text(_)) => continue,
                Some(Frame::Close(Some(frame))) => {
                    assert_eq!(u16::from(frame.code), WORKSPACE_DELETING_CLOSE_CODE);
                    break;
                }
                other => panic!("the socket must be told its workspace is gone, got {other:?}"),
            }
        }
        // One that authenticated just before is turned away the same way.
        let mut late = connect(&url).await;
        match next_frame(&mut late).await {
            Some(Frame::Close(Some(frame))) => assert_eq!(u16::from(frame.code), WORKSPACE_DELETING_CLOSE_CODE),
            other => panic!("a late socket must be refused, got {other:?}"),
        }
    }

    /// A demo's run after its installs obeys the client's settings even
    /// when the install fails at once — here C, which has no package
    /// manager — before those settings have arrived.
    #[tokio::test]
    async fn the_run_after_a_demos_installs_waits_for_the_clients_settings() {
        for auto_run in [false, true] {
            let state = Arc::new(AppState::new(None));
            let root = std::env::temp_dir().join(format!("atomis-ws-test-{}", crate::util::random_hex(8)));
            let session = crate::domain::scheduler::tests::test_session_for(Language::C, SessionSettings::default(), root);
            *session.pending_dependencies.lock().unwrap() = vec![crate::protocol::DependencyName::try_from("left-pad".to_string()).unwrap()];
            state.sessions.register(Arc::clone(&session)).await;
            let (runner, runs) = recording_runner();
            let url = serve(state, Arc::clone(&session), Heartbeat::default(), runner).await;

            let mut client = connect(&url).await;
            loop {
                match next_frame(&mut client).await {
                    Some(Frame::Text(text)) if text.contains("no package manager") => break,
                    Some(Frame::Text(_)) => continue,
                    other => panic!("expected the failed install, got {other:?}"),
                }
            }
            tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            assert!(runs.lock().unwrap().is_empty(), "nothing runs before the settings");
            client.send(settings(auto_run, 10_000)).await.unwrap();
            tokio::time::sleep(std::time::Duration::from_millis(200)).await;
            let expected: &[u64] = if auto_run { &[10_000] } else { &[] };
            assert_eq!(*runs.lock().unwrap(), expected, "auto_run {auto_run}");
        }
    }

    /// A peer that stops answering pings is gone, whatever TCP thinks; one
    /// that answers stays however quiet its page is.
    #[tokio::test]
    async fn a_peer_that_stops_answering_pings_is_let_go() {
        let heartbeat = Heartbeat {
            ping_every: std::time::Duration::from_millis(50),
            silent_for: std::time::Duration::from_millis(250),
        };
        let (state, session) = registered_session().await;
        let url = serve(state, Arc::clone(&session), heartbeat, idle_runner()).await;

        // Read, so pings are answered, but never send anything.
        let mut quiet = connect(&url).await;
        let reader = tokio::spawn(async move { while let Some(Ok(_)) = quiet.next().await {} });
        until("the socket holds the session", || session.runtime_connected.load(Ordering::SeqCst)).await;
        tokio::time::sleep(std::time::Duration::from_millis(800)).await;
        assert!(session.runtime_connected.load(Ordering::SeqCst), "a peer answering pings stays");
        reader.abort();

        // Never read: no pong ever comes back, as from a vanished network.
        until("the aborted reader's socket is gone", || !session.runtime_connected.load(Ordering::SeqCst)).await;
        let _vanished = connect(&url).await;
        until("the silent socket holds the session", || session.runtime_connected.load(Ordering::SeqCst)).await;
        until("the silent socket is let go", || !session.runtime_connected.load(Ordering::SeqCst)).await;
    }

    /// A peer whose forwarder fell behind missed edits it can never get
    /// back; pre-fix it just carried on, adopted the next event's revision,
    /// and its next edit to a file it never saw change passed the stale
    /// write check. It gets the files as they are now instead.
    #[tokio::test]
    async fn a_lagged_peer_is_given_the_files_as_they_are_now() {
        use crate::domain::collab::WorkspaceChange;
        let state = Arc::new(AppState::new(None));
        let root = std::env::temp_dir().join(format!("atomis-ws-test-{}", crate::util::random_hex(8)));
        tokio::fs::create_dir_all(root.join("src")).await.unwrap();
        tokio::fs::write(root.join("src").join("main.zig"), "from the peer").await.unwrap();
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
        let mut session = Arc::into_inner(session).expect("sole owner");
        session.workspace_id = Some("w".into());
        let session = Arc::new(session);

        let (changes, receiver) = tokio::sync::broadcast::channel(2);
        let edit = |revision| WorkspaceChange::Document {
            workspace: "w".into(),
            origin: "peer".into(),
            path: "main.zig".into(),
            source: format!("edit {revision}"),
            revision,
        };
        // Five edits into room for two: the first three are lost.
        for revision in 1..=5 {
            changes.send(edit(revision)).unwrap();
        }
        drop(changes);
        let (outbox, mut events) = crate::domain::outbox::channel();
        forward_workspace_changes(receiver, "w".into(), state, session, outbox).await;

        match events.recv().await {
            Some(ServerEvent::ProjectChanged { files, .. }) => {
                assert_eq!(files.iter().map(|file| file.source.as_str()).collect::<Vec<_>>(), ["from the peer"]);
            }
            other => panic!("a lagged peer must be resynced first, got {other:?}"),
        }
        // What it did not miss still arrives.
        let rest: Vec<u64> = std::iter::from_fn(|| events.try_recv().ok())
            .map(|event| match event {
                ServerEvent::DocumentChanged { revision, .. } => revision,
                other => panic!("unexpected {other:?}"),
            })
            .collect();
        assert_eq!(rest, [4, 5]);
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }
}

/// `handle_message`'s ordering for a workspace edit: lock, check the base
/// revision, refresh, mutate the store, then record and acknowledge.
#[cfg(test)]
mod message_tests {
    use super::*;
    use crate::domain::scheduler::{Runner, RunnerFuture};
    use crate::domain::session::SessionSettings;

    const WORKSPACE: &str = "0123456789abcdef0123456789abcdef";

    struct Harness {
        session: Arc<Session>,
        scheduler: Arc<RunScheduler>,
        outbox: crate::domain::scheduler::Outbox,
        events: crate::domain::outbox::OutboxReceiver,
        collab: crate::domain::collab::Collab,
        deps: DepsControl,
        first: FirstSettings,
        root: std::path::PathBuf,
    }

    /// A workspace session whose `src/main.zig` says `old`, with Auto Run
    /// off and a runner that does nothing.
    async fn harness() -> Harness {
        harness_with(Arc::new(|_, _, _, _, _, _| Box::pin(async { None }) as RunnerFuture)).await
    }

    async fn harness_with(runner: Runner) -> Harness {
        let root = std::env::temp_dir().join(format!("atomis-message-{}", crate::util::random_hex(8)));
        tokio::fs::create_dir_all(root.join("src")).await.unwrap();
        tokio::fs::write(root.join("src/main.zig"), "old").await.unwrap();
        let settings = SessionSettings { auto_run: false, ..SessionSettings::default() };
        let session = crate::domain::scheduler::tests::test_session_in(settings, root.clone());
        let mut session = Arc::try_unwrap(session).ok().expect("sole owner");
        session.workspace_id = Some(WORKSPACE.into());
        let session = Arc::new(session);
        session.refresh_files().await.expect("read the workspace");
        let (outbox, events) = crate::domain::outbox::channel();
        let scheduler = RunScheduler::with_runner(Arc::clone(&session), outbox.clone(), runner);
        Harness {
            session,
            scheduler,
            outbox,
            events,
            collab: crate::domain::collab::Collab::new(),
            deps: DepsControl {
                gate: Arc::new(tokio::sync::Mutex::new(())),
                cancel: tokio_util::sync::CancellationToken::new(),
            },
            first: FirstSettings { run: false, arrived: tokio_util::sync::CancellationToken::new() },
            root,
        }
    }

    impl Harness {
        async fn send(&mut self, message: RuntimeClientMessage) -> Result<(), String> {
            handle_message(&self.session, &self.scheduler, &self.outbox, &self.collab, &self.deps, &mut self.first, message).await
        }

        fn drain(&mut self) -> Vec<ServerEvent> {
            std::iter::from_fn(|| self.events.try_recv().ok()).collect()
        }

        async fn on_disk(&self) -> String {
            tokio::fs::read_to_string(self.root.join("src/main.zig")).await.unwrap()
        }
    }

    fn edit(version: u64, source: &str, base: Option<u64>) -> RuntimeClientMessage {
        RuntimeClientMessage::DocumentUpdate {
            session_id: "test-session".into(),
            version,
            path: "main.zig".into(),
            source: source.into(),
            base_revision: base,
        }
    }

    /// A Run waits for the one before it to end. That one can take its time
    /// (a build, a program that does not listen), and nothing else waits.
    #[tokio::test]
    async fn a_run_that_waits_for_the_one_before_holds_nobody_up() {
        let started = Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let ended = Arc::new(tokio::sync::Semaphore::new(0));
        let runner: Runner = {
            let (started, ended) = (Arc::clone(&started), Arc::clone(&ended));
            Arc::new(move |_, _, _, _, _, _| {
                let (started, ended) = (Arc::clone(&started), Arc::clone(&ended));
                Box::pin(async move {
                    started.fetch_add(1, Ordering::SeqCst);
                    // It does not look at its cancellation.
                    ended.acquire().await.expect("open").forget();
                    None
                }) as RunnerFuture
            })
        };
        let runs = |expected: usize| {
            let started = Arc::clone(&started);
            async move {
                for _ in 0..100 {
                    if started.load(Ordering::SeqCst) == expected {
                        return;
                    }
                    tokio::time::sleep(std::time::Duration::from_millis(10)).await;
                }
                panic!("{} runs, and not {expected}", started.load(Ordering::SeqCst));
            }
        };
        let soon = std::time::Duration::from_millis(500);
        let run = || RuntimeClientMessage::RunRequest {
            session_id: "test-session".into(),
            version: 1,
            reason: crate::protocol::RunReason::Manual,
            language: None,
            interactive: None,
        };
        let mut h = harness_with(runner).await;
        h.send(run()).await.unwrap();
        runs(1).await;

        // The second waits for the first, and a Stop is heard meanwhile.
        tokio::time::timeout(soon, h.send(run())).await.expect("the message loop waits for the run").unwrap();
        let lock = h.collab.edit_lock(WORKSPACE).await;
        assert!(lock.try_lock().is_ok(), "the edits of the workspace wait for the run");
        let stop = RuntimeClientMessage::RunCancel { session_id: "test-session".into() };
        tokio::time::timeout(soon, h.send(stop)).await.expect("a Stop waits for the run").unwrap();
        ended.add_permits(1);
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(started.load(Ordering::SeqCst), 1, "it was stopped before it started");

        // Without a Stop it starts, and of two that wait only the last one.
        h.send(run()).await.unwrap();
        runs(2).await;
        h.send(run()).await.unwrap();
        h.send(run()).await.unwrap();
        ended.add_permits(1);
        runs(3).await;
        ended.add_permits(1);
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(started.load(Ordering::SeqCst), 3);
        ended.add_permits(10);
        h.scheduler.close().await;
        tokio::fs::remove_dir_all(h.root).await.unwrap();
    }

    #[tokio::test]
    async fn repeated_keystrokes_reuse_the_catalog_until_a_peer_advances_it() {
        let mut h = harness().await;
        h.send(edit(2, "a", Some(0))).await.unwrap();
        // A file invisible to this session until the next disk scan.
        tokio::fs::write(h.root.join("src/lib.zig"), "peer").await.unwrap();
        h.send(edit(3, "ab", Some(1))).await.unwrap();
        assert_eq!(h.session.current().await.files.len(), 1);
        h.collab.record_files(WORKSPACE, "other", Some(2)).await.unwrap();
        h.send(edit(4, "abc", Some(3))).await.unwrap();
        assert!(h.session.current().await.files.iter().any(|f| f.path == "lib.zig" && f.source == "peer"));
        assert_eq!(h.on_disk().await, "abc");
        tokio::fs::remove_dir_all(h.root).await.unwrap();
    }

    /// The program can put anything where the manifest is, and the socket
    /// waits for the answer: nothing there may hold it.
    #[tokio::test]
    async fn a_manifest_that_is_no_file_is_an_empty_list() {
        let mut h = harness().await;
        let manifest = h.root.join("build.zig.zon");
        let list = || RuntimeClientMessage::DepsList { session_id: "test-session".into() };
        let count = |events: Vec<ServerEvent>| {
            events.into_iter().find_map(|event| match event {
                ServerEvent::DepsCatalog { dependencies, supported: true, .. } => Some(dependencies.len()),
                _ => None,
            })
        };
        let entry = ".{ .dependencies = .{ .one = .{ .url = \"https://x.org/one.tar.gz\", .hash = \"h\" } } }\n";
        tokio::fs::write(&manifest, entry).await.unwrap();
        h.send(list()).await.unwrap();
        assert_eq!(count(h.drain()), Some(1));

        let other = h.root.join("other");
        std::fs::rename(&manifest, &other).unwrap();
        std::os::unix::fs::symlink(&other, &manifest).unwrap();
        h.send(list()).await.unwrap();
        assert_eq!(count(h.drain()), Some(0), "a link is not followed");

        std::fs::remove_file(&manifest).unwrap();
        assert!(std::process::Command::new("mkfifo").arg(&manifest).status().unwrap().success());
        let answered = tokio::time::timeout(std::time::Duration::from_secs(5), h.send(list())).await;
        if answered.is_err() {
            // Lets go of whoever still waits to open it.
            let _ = std::fs::OpenOptions::new().read(true).write(true).open(&manifest);
        }
        assert!(answered.is_ok(), "the socket waits for a writer of the pipe");
        assert_eq!(count(h.drain()), Some(0));

        std::fs::remove_file(&manifest).unwrap();
        std::fs::File::create(&manifest).and_then(|file| file.set_len(1 << 40)).unwrap();
        h.send(list()).await.unwrap();
        assert_eq!(count(h.drain()), Some(0));
        tokio::fs::remove_dir_all(&h.root).await.unwrap();
    }

    #[tokio::test]
    async fn an_edit_on_the_current_revision_is_stored_then_recorded_then_acknowledged() {
        let mut h = harness().await;
        h.send(edit(2, "new", Some(0))).await.expect("accepted");
        assert_eq!(h.on_disk().await, "new");
        assert_eq!(h.session.current().await.version, 2);
        assert_eq!(h.collab.revision(WORKSPACE).await, 1);
        let events = h.drain();
        let changed = events.iter().position(|e| matches!(e, ServerEvent::DocumentChanged { revision: 1, .. }));
        let saved = events.iter().position(|e| matches!(e, ServerEvent::DocumentSaved { document_version: 2 }));
        assert!(changed.is_some() && saved.is_some() && changed < saved, "{events:?}");
        tokio::fs::remove_dir_all(&h.root).await.unwrap();
    }

    #[tokio::test]
    async fn an_edit_on_a_stale_revision_is_refused_before_the_store_changes() {
        let mut h = harness().await;
        // Another tab wrote first: the workspace is at revision 1.
        h.collab.record_edit(WORKSPACE, "other-session", "main.zig", "theirs", None).await.expect("theirs");
        h.send(edit(2, "mine", Some(0))).await.expect("refused, not failed");
        assert_eq!(h.on_disk().await, "old");
        assert_eq!(h.session.current().await.version, 1);
        assert_eq!(h.collab.revision(WORKSPACE).await, 1);
        let events = h.drain();
        assert!(matches!(events.first(), Some(ServerEvent::DocumentConflict { revision: 1, .. })), "{events:?}");
        assert!(matches!(events.get(1), Some(ServerEvent::DocumentRefused { document_version: 2, files: None })), "{events:?}");
        assert!(!events.iter().any(|e| matches!(e, ServerEvent::DocumentSaved { .. })), "{events:?}");
        tokio::fs::remove_dir_all(&h.root).await.unwrap();
    }

    #[tokio::test]
    async fn a_store_refusal_is_never_recorded_as_a_revision() {
        let mut h = harness().await;
        // A replayed document version: the store refuses it.
        let refused = h.send(edit(1, "replayed", Some(0))).await.unwrap_err();
        assert!(refused.starts_with("Regressive document version"), "{refused}");
        assert_eq!(h.on_disk().await, "old");
        assert_eq!(h.collab.revision(WORKSPACE).await, 0);
        let events = h.drain();
        assert!(
            !events.iter().any(|e| matches!(e, ServerEvent::DocumentChanged { .. } | ServerEvent::DocumentSaved { .. })),
            "{events:?}"
        );
        tokio::fs::remove_dir_all(&h.root).await.unwrap();
    }

    /// Ctrl+D with a draft, at a program whose input queue is full: the
    /// text was refused and the EOF after it never sent, while the client
    /// had closed its input — leaving a program nobody could end.
    #[tokio::test]
    async fn an_eof_after_refused_text_still_ends_the_input() {
        use crate::exec::supervisor::LiveInput;
        let mut h = harness().await;
        // A program that runs on and never reads.
        let runner: Runner = Arc::new(|_, _, _, _, _, _| Box::pin(std::future::pending()) as RunnerFuture);
        h.scheduler = RunScheduler::with_runner(Arc::clone(&h.session), h.outbox.clone(), runner);
        h.scheduler.run_interactive(h.session.version().await, Some(Language::Zig)).await;
        let mut queued = 0;
        while h.scheduler.write_stdin(LiveInput::Data(b"x\n".to_vec())).await.is_ok() {
            queued += 1;
            assert!(queued < 10_000, "the input queue never filled");
        }
        let draft = RuntimeClientMessage::StdinWrite {
            session_id: "test-session".into(),
            data: "draft\n".into(),
            eof: Some(true),
        };
        let refused = h.send(draft).await.unwrap_err();
        assert!(refused.contains("buffer is full"), "{refused}");
        let after = h.scheduler.write_stdin(LiveInput::Data(b"late".to_vec())).await.unwrap_err();
        assert_eq!(after, "No program is waiting for input", "the EOF was not sent");
        h.scheduler.close().await;
        tokio::fs::remove_dir_all(&h.root).await.unwrap();
    }

    /// A refused file operation's undo carries the files the server has.
    /// Pre-fix they were taken after the edit lock was released, so a
    /// peer's change could be queued for this client first — and the undo,
    /// arriving after it with the older files, put them back.
    #[tokio::test]
    async fn a_failed_file_operation_is_refused_before_the_edit_lock_goes() {
        let mut h = harness().await;
        let rename = RuntimeClientMessage::FileRename {
            session_id: "test-session".into(),
            version: 2,
            path: "missing.zig".into(),
            new_path: "other.zig".into(),
            base_revision: Some(0),
        };
        let lock = h.collab.edit_lock(WORKSPACE).await;
        assert!(h.send(rename).await.is_err());
        // The lock is free again: whatever comes next, a peer's change
        // included, is queued after the refusal.
        drop(lock.try_lock().expect("the lock is released"));
        let events = h.drain();
        let refused = events.iter().position(|e| matches!(e, ServerEvent::DocumentRefused { document_version: 2, files: Some(_) }));
        let error = events.iter().position(|e| matches!(e, ServerEvent::ServerError { .. }));
        assert!(error.is_some() && refused.is_some() && error < refused, "{events:?}");
        tokio::fs::remove_dir_all(&h.root).await.unwrap();
    }

    #[tokio::test]
    async fn a_refused_file_operation_sends_the_files_the_server_has() {
        let mut h = harness().await;
        h.collab.record_files(WORKSPACE, "other-session", None).await.expect("theirs");
        let create = RuntimeClientMessage::FileCreate {
            session_id: "test-session".into(),
            version: 2,
            path: "util.zig".into(),
            source: String::new(),
            base_revision: Some(0),
        };
        h.send(create).await.expect("refused, not failed");
        assert!(!h.root.join("src/util.zig").exists());
        let events = h.drain();
        let files = events.iter().find_map(|e| match e {
            ServerEvent::DocumentRefused { files: Some(files), .. } => Some(files),
            _ => None,
        });
        let paths: Vec<&str> = files.expect("files with the refusal").iter().map(|f| f.path.as_str()).collect();
        assert_eq!(paths, ["main.zig"]);
        tokio::fs::remove_dir_all(&h.root).await.unwrap();
    }
}
