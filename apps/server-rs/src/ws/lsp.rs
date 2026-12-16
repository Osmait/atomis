//! /ws/lsp proxy mirrored from LspProxy.ts + LspFramer.ts: bridges the
//! browser WebSocket to a stdio language server with Content-Length framing,
//! one restart on crash, and the zig observed-unused diagnostic filter.


use std::collections::HashMap;
use std::process::Stdio;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::Arc;

use axum::extract::ws::{Message, WebSocket};
use futures_util::{SinkExt, StreamExt};
use serde_json::Value;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::Mutex;

use crate::languages::packs;
use crate::protocol::Language;
use crate::domain::session::Session;

const MAX_LSP_MESSAGE: usize = 8 * 1024 * 1024;

/// The bound on a message from the language server. Its replies grow with
/// the project — semantic tokens or diagnostics for a large file — and the
/// editor's 8 MiB bound would stop a server that is merely busy.
const MAX_SERVER_MESSAGE: usize = 64 * 1024 * 1024;

/// Frames queued for a language server's stdin before the editor's socket
/// waits: a server that stops reading slows its own socket and nothing else.
const STDIN_QUEUE: usize = 16;

/// Bytes a language server's stdin may hold, queued frames and the one being
/// written together: room for one frame at the editor's bound with as much
/// again to spare. Counted by frames alone, a server that stopped reading
/// held sixteen of the largest — 128 MiB — for each language of each session.
const STDIN_BUDGET: usize = 2 * MAX_LSP_MESSAGE;

/// How long a stop waits on a language server or an editor socket that has
/// stopped reading — the polite `shutdown`/`exit`, the idle close frame —
/// before it goes ahead without them.
const STOP_GRACE: std::time::Duration = std::time::Duration::from_millis(500);

/// Close code for a language server stopped because nobody used it. The
/// client reads it as "paused", not "broken", and starts a fresh one the
/// next time the editor needs it.
pub const IDLE_CLOSE_CODE: u16 = 4000;

/// How long a language server may go without a message from its editor
/// before it is stopped: `ATOMIS_LSP_IDLE_SECS`, ten minutes by default,
/// `0` to keep them for as long as their tab is open.
///
/// A language server holds hundreds of MB from the moment its tab opens
/// (rust-analyzer and gopls about half a GB each) and nothing frees it while
/// the tab stays open — on a host that bills resident memory by the minute,
/// a tablet left on the editor overnight costs more than a day of use.
pub fn idle_timeout_from_env() -> Option<std::time::Duration> {
    idle_timeout(std::env::var("ATOMIS_LSP_IDLE_SECS").ok().as_deref())
}

/// The soft memory limit gopls runs under: `ATOMIS_GOPLS_MEMLIMIT`, 128 MiB
/// by default, `off` to leave gopls to Go's own default.
///
/// Measured on a session workspace with a warm gopls cache: 126 MB resident
/// by default, 71 MB under 128 MiB, 130 MB under 256 MiB, at the price of
/// about 0.7 CPU-seconds more of garbage collection while it settles. The
/// limit is soft — a larger project's live heap simply goes over it and
/// the runtime caps the GC's share of CPU — so it cannot break gopls.
fn gopls_memory_limit(raw: Option<&str>) -> Option<String> {
    match raw.map(str::trim) {
        None | Some("") => Some("128MiB".to_string()),
        Some("off" | "0") => None,
        Some(value) => Some(value.to_string()),
    }
}

fn idle_timeout(raw: Option<&str>) -> Option<std::time::Duration> {
    let seconds = raw
        .and_then(|value| value.trim().parse::<u64>().ok())
        .unwrap_or(600);
    (seconds > 0).then(|| std::time::Duration::from_secs(seconds))
}

pub struct LspFramer {
    buffer: Vec<u8>,
    expected_body: Option<usize>,
    limit: usize,
}

impl LspFramer {
    pub fn new() -> Self {
        Self::with_limit(MAX_LSP_MESSAGE)
    }

    /// For the language server's stdout: see [`MAX_SERVER_MESSAGE`].
    pub fn for_server() -> Self {
        Self::with_limit(MAX_SERVER_MESSAGE)
    }

    fn with_limit(limit: usize) -> Self {
        LspFramer {
            buffer: Vec::new(),
            expected_body: None,
            limit,
        }
    }

    pub fn push(&mut self, chunk: &[u8]) -> Result<Vec<Value>, String> {
        self.buffer.extend_from_slice(chunk);
        let mut messages = Vec::new();
        loop {
            if self.expected_body.is_none() {
                let Some(end) = find_header_end(&self.buffer) else {
                    if self.buffer.len() > 8192 {
                        return Err("LSP header exceeds 8 KiB".into());
                    }
                    break;
                };
                let header = String::from_utf8_lossy(&self.buffer[..end]).to_string();
                self.buffer.drain(..end + 4);
                let lengths: Vec<&str> = header
                    .split("\r\n")
                    .filter(|line| line.to_lowercase().starts_with("content-length:"))
                    .collect();
                if lengths.len() != 1 {
                    return Err("LSP frame must contain one Content-Length header".into());
                }
                let raw = lengths[0]
                    .split(':')
                    .nth(1)
                    .map(str::trim)
                    .unwrap_or_default();
                let length: usize = raw
                    .parse()
                    .map_err(|_| "Invalid LSP Content-Length".to_string())?;
                if length == 0 || length > self.limit {
                    return Err(format!("LSP body length {raw} is outside the limit"));
                }
                self.expected_body = Some(length);
            }
            let expected = self.expected_body.unwrap_or(0);
            if self.buffer.len() < expected {
                break;
            }
            let body: Vec<u8> = self.buffer.drain(..expected).collect();
            self.expected_body = None;
            let value: Value = serde_json::from_slice(&body)
                .map_err(|error| format!("Invalid LSP JSON: {error}"))?;
            messages.push(value);
        }
        Ok(messages)
    }

    pub fn frame(message: &Value) -> Vec<u8> {
        let body = serde_json::to_vec(message).unwrap_or_default();
        let mut out = format!("Content-Length: {}\r\n\r\n", body.len()).into_bytes();
        out.extend_from_slice(&body);
        out
    }
}

fn find_header_end(buffer: &[u8]) -> Option<usize> {
    buffer.windows(4).position(|w| w == b"\r\n\r\n")
}

// ── observed-unused filter (DiagnosticMapper.ts) ──

const EXACT_UNUSED: [&str; 3] = [
    "unused local constant",
    "unused local variable",
    "unused function parameter",
];
const UNUSED_CODES: [&str; 3] = ["unused_local", "unused-local", "unused_local_variable"];

fn filter_observed_unused(
    diagnostics: &[Value],
    probes: &[crate::protocol::ProbeDescriptor],
) -> Vec<Value> {
    diagnostics
        .iter()
        .filter(|diagnostic| {
            let code_matches = diagnostic.get("code").is_some_and(|code| match code {
                Value::String(text) => UNUSED_CODES.contains(&text.as_str()),
                Value::Number(_) => false,
                _ => false,
            });
            let message_matches = if diagnostic.get("code").is_some() {
                code_matches
            } else {
                diagnostic
                    .get("message")
                    .and_then(Value::as_str)
                    .map(|m| EXACT_UNUSED.contains(&m.trim().to_lowercase().as_str()))
                    .unwrap_or(false)
            };
            if !message_matches {
                return true;
            }
            let Some(start) = diagnostic
                .get("range")
                .and_then(|r| r.get("start"))
            else {
                return true;
            };
            let (Some(line), Some(character)) = (
                start.get("line").and_then(Value::as_u64),
                start.get("character").and_then(Value::as_u64),
            ) else {
                return true;
            };
            !probes.iter().any(|probe| {
                probe.supported
                    && probe.insertion_byte.is_some()
                    && u64::from(probe.original_range.start_line) - 1 == line
                    && character >= u64::from(probe.original_range.start_column) - 1
                    && character < u64::from(probe.original_range.end_column)
            })
        })
        .cloned()
        .collect()
}

// ── proxy ──

pub struct LspRegistry {
    proxies: Mutex<HashMap<String, Arc<LspProxy>>>,
}

impl LspRegistry {
    pub fn new() -> Self {
        LspRegistry {
            proxies: Mutex::new(HashMap::new()),
        }
    }

    pub async fn register_session(&self, _session_id: &str) {}

    /// Stops every language server whose editor has sent nothing for
    /// `idle`, closing its socket with [`IDLE_CLOSE_CODE`]. The proxy leaves
    /// the registry, so the editor's next connection starts a new server.
    pub async fn reap_idle(&self, idle: std::time::Duration) -> usize {
        let cutoff = crate::util::now_ms().saturating_sub(idle.as_millis() as u64);
        let stale: Vec<Arc<LspProxy>> = {
            let mut proxies = self.proxies.lock().await;
            let keys: Vec<String> = proxies
                .iter()
                .filter(|(_, proxy)| proxy.last_used.load(Ordering::Relaxed) < cutoff)
                .map(|(key, _)| key.clone())
                .collect();
            keys.iter().filter_map(|key| proxies.remove(key)).collect()
        };
        // Together: each stop waits a little on a server that ignores it,
        // and the reaper has other work after this.
        futures_util::future::join_all(stale.iter().map(|proxy| proxy.close_idle())).await;
        stale.len()
    }

    pub async fn attach(
        &self,
        session: Arc<Session>,
        language: Language,
        socket: WebSocket,
        attachment: crate::domain::session::LspAttachment,
    ) {
        let key = format!("{}:{}", session.id, language.as_str());
        let proxy = {
            let mut proxies = self.proxies.lock().await;
            // Checked under the lock `close_session` collects under, and
            // set before it runs: a socket that passed its registration
            // check just before its session ended either is swept with the
            // rest or starts nothing.
            (!session.closed.load(Ordering::SeqCst)).then(|| {
                Arc::clone(proxies.entry(key).or_insert_with(|| Arc::new(LspProxy::new(session, language))))
            })
        };
        let Some(proxy) = proxy else {
            let mut socket = socket;
            let _ = socket
                .send(Message::Close(Some(axum::extract::ws::CloseFrame { code: 1008, reason: "Session not found".into() })))
                .await;
            return;
        };
        proxy.attach(socket, attachment).await;
    }

    /// Language servers with a live process, per language, for the metrics
    /// endpoint. A proxy whose server crashed and was not restarted holds
    /// no memory, so it is not counted.
    pub async fn running(&self) -> Vec<(&'static str, usize)> {
        let proxies: Vec<Arc<LspProxy>> = self.proxies.lock().await.values().cloned().collect();
        let mut counts: Vec<(&'static str, usize)> = Vec::new();
        for proxy in proxies {
            if proxy.state.lock().await.child_pid.is_none() {
                continue;
            }
            let language = proxy.language.as_str();
            match counts.iter_mut().find(|(name, _)| *name == language) {
                Some((_, count)) => *count += 1,
                None => counts.push((language, 1)),
            }
        }
        counts
    }

    pub async fn close_session(&self, session_id: &str) {
        let keys: Vec<String> = {
            let proxies = self.proxies.lock().await;
            proxies
                .keys()
                .filter(|key| key.starts_with(&format!("{session_id}:")))
                .cloned()
                .collect()
        };
        for key in keys {
            let proxy = self.proxies.lock().await.remove(&key);
            if let Some(proxy) = proxy {
                proxy.close().await;
                // Its pages were mapped, and so out of the cache's reach.
                crate::page_cache::rearm();
            }
        }
    }
}

type WsSink = futures_util::stream::SplitSink<WebSocket, Message>;

/// An editor's socket, as the proxy sends to it. Compared by pointer, it
/// says which editor is which.
type EditorSocket = Arc<Mutex<WsSink>>;

struct ProxyState {
    /// Frames for the language server's stdin, written by a task of their
    /// own: a server that stops reading blocks that task, never a holder
    /// of this state — the metrics, the reaper and `close()` all need it.
    stdin: Option<StdinQueue>,
    socket: Option<EditorSocket>,
    restarts: u32,
    closing: bool,
    reader_task: Option<tokio::task::JoinHandle<()>>,
    /// The task pumping the CURRENT websocket into child stdin. Aborted when
    /// a newer socket attaches, so a lingering reconnect cannot interleave
    /// its frames into the same stdin.
    socket_task: Option<tokio::task::JoinHandle<()>>,
    child: Option<tokio::process::Child>,
    /// The child's pid, for the metrics: whether a server is running. Never
    /// signalled — between the watcher reaping the child and clearing this,
    /// the pid may already name another process. Signals go through
    /// `signals` instead.
    child_pid: Option<i32>,
    /// Signals for the running server, delivered by its exit watcher, which
    /// owns the `Child` and so knows whether it has been reaped: a signal
    /// can never reach a process that has taken over its pid.
    signals: Option<tokio::sync::mpsc::UnboundedSender<libc::c_int>>,
    /// Moves on with each server this proxy adopts, and again when its exit
    /// watcher retires it. A task bound to one server — its stdout reader —
    /// checks it before acting on `signals`, which by then may be a
    /// restarted server's, and before its output reaches the editor: a
    /// retired server's last output, drained after the watcher took the
    /// handshake, is no answer to anything there.
    generation: u64,
    /// The handshake as the running server saw it, for the next editor.
    handshake: Handshake,
    /// Set while the exit watcher starts a replacement server: an
    /// `initialize` that finds no server waits for it (see
    /// [`LspProxy::restarted`]) rather than going nowhere.
    restarting: bool,
}

/// A language server is initialized once, and it outlives its editor's
/// socket: the editor that reconnects (a dropped runtime socket, a screen
/// lock) starts over with `initialize`, which the protocol allows once per
/// server, and servers that hold to it refuse. The proxy answers that one
/// itself.
#[derive(Default)]
struct Handshake {
    /// The id of the `initialize` the server was sent, until it answers.
    /// One per server: an editor that asks while it is pending (the one
    /// that sent it left first) is answered with its answer.
    pending_id: Option<Value>,
    /// Where the pending answer goes: to the last editor to ask, under its
    /// own id.
    reply: Option<Reply>,
    /// The server's answer, replayed to every later `initialize`.
    result: Option<Value>,
    /// Whether the server has had its `initialized`. An editor that left
    /// between the server's answer and its own `initialized` did not send
    /// one, and the next editor's must then go through.
    initialized_sent: bool,
    /// Set by a replay after the server had its `initialized`: the
    /// editor's that follows is not passed on.
    swallow_initialized: bool,
    /// Documents the editors have open in the server. A replay closes them,
    /// so the new editor's didOpen opens them afresh. Bounded (see
    /// [`MAX_TRACKED_DOCUMENTS`]): past the bound a document is not
    /// tracked, and a reconnecting editor opens it a second time, which
    /// servers take as a refresh.
    open_documents: Vec<String>,
}

/// The editor waiting for the answer to the pending `initialize`, and the
/// id it asked under. The two go together: editors number their requests
/// from 1, so an id alone, sent to whichever socket is attached, can answer
/// another editor's request.
struct Reply {
    id: Value,
    editor: Option<EditorSocket>,
}

/// How many open documents, and how many bytes of their URIs, a proxy
/// keeps for a replay.
const MAX_TRACKED_DOCUMENTS: usize = 1024;
const MAX_TRACKED_URI_BYTES: usize = 256 * 1024;

impl Handshake {
    fn track(&mut self, uri: String) {
        let bytes: usize = self.open_documents.iter().map(String::len).sum();
        if self.open_documents.contains(&uri)
            || self.open_documents.len() >= MAX_TRACKED_DOCUMENTS
            || bytes + uri.len() > MAX_TRACKED_URI_BYTES
        {
            return;
        }
        self.open_documents.push(uri);
    }

    fn forget(&mut self, uri: &str) {
        self.open_documents.retain(|open| open != uri);
    }
}

pub struct LspProxy {
    session: Arc<Session>,
    language: Language,
    state: Mutex<ProxyState>,
    /// When the editor last sent anything, in ms. The server's own chatter
    /// (progress, diagnostics) does not count: it is not a sign of use.
    last_used: AtomicU64,
    /// Woken when the server's stdin is retired by the exit watcher, and
    /// once its restart has run, adopted or not.
    restarted: tokio::sync::Notify,
}

impl LspProxy {
    fn new(session: Arc<Session>, language: Language) -> Self {
        LspProxy {
            session,
            language,
            last_used: AtomicU64::new(crate::util::now_ms()),
            restarted: tokio::sync::Notify::new(),
            state: Mutex::new(ProxyState {
                stdin: None,
                socket: None,
                restarts: 0,
                closing: false,
                reader_task: None,
                socket_task: None,
                child: None,
                child_pid: None,
                signals: None,
                generation: 0,
                handshake: Handshake::default(),
                restarting: false,
            }),
        }
    }

    async fn send_socket(state: &Mutex<ProxyState>, text: String) {
        let socket = state.lock().await.socket.clone();
        if let Some(socket) = socket {
            let _ = socket.lock().await.send(Message::Text(text.into())).await;
        }
    }

    /// `send_socket` from a task of its own, for a caller that must not
    /// wait on an editor that has stopped reading.
    fn notify_editor(self: &Arc<Self>, message: Value) {
        let proxy = Arc::clone(self);
        tokio::spawn(async move { Self::send_socket(&proxy.state, message.to_string()).await });
    }

    /// Sends `text` to `editor` (the attached one, if None) — provided it
    /// is still the attached editor and, for output of a server, that
    /// server (`generation`) is still the one running. Both are checked
    /// again once the socket is ours: a send to an editor that reads slowly
    /// waits, and the server or the editor may be replaced meanwhile. The
    /// proxy's state is not held across the send.
    async fn send_to_editor(&self, generation: Option<u64>, editor: Option<EditorSocket>, text: String) {
        let current = |state: &ProxyState, socket: &EditorSocket| {
            generation.is_none_or(|generation| state.generation == generation)
                && state.socket.as_ref().is_some_and(|attached| Arc::ptr_eq(attached, socket))
        };
        let socket = {
            let state = self.state.lock().await;
            let Some(socket) = editor.or_else(|| state.socket.clone()) else { return };
            if !current(&state, &socket) {
                return;
            }
            socket
        };
        let mut sink = socket.lock().await;
        if !current(&*self.state.lock().await, &socket) {
            return;
        }
        let _ = sink.send(Message::Text(text.into())).await;
    }

    async fn attach(self: &Arc<Self>, socket: WebSocket, attachment: crate::domain::session::LspAttachment) {
        self.last_used.store(crate::util::now_ms(), Ordering::Relaxed);
        crate::page_cache::touch();
        let (sink, mut stream) = socket.split();
        let sink = Arc::new(Mutex::new(sink));
        {
            let mut state = self.state.lock().await;
            state.socket = Some(Arc::clone(&sink));
            let needs_start = state.child.is_none() && state.stdin.is_none();
            drop(state);
            if needs_start {
                Arc::clone(self).start_boxed().await;
            }
        }
        let proxy = Arc::clone(self);
        let own_sink = Arc::clone(&sink);
        let pump = tokio::spawn(async move {
            // Counts the socket for as long as this pump reads it, aborted
            // by a reconnect or not.
            let _attachment = attachment;
            while let Some(Ok(message)) = stream.next().await {
                match message {
                    Message::Text(text) => {
                        // The runtime socket bounds its messages; this one
                        // feeds a child process and gets the same courtesy.
                        if text.len() > MAX_LSP_MESSAGE {
                            break;
                        }
                        let Ok(value) = serde_json::from_str::<Value>(&text) else {
                            break;
                        };
                        if !value.is_object() {
                            break;
                        }
                        proxy.last_used.store(crate::util::now_ms(), Ordering::Relaxed);
                        crate::page_cache::touch();
                        if let Some(reply) = proxy.editor_sent_on(&own_sink, &value).await {
                            let _ = own_sink
                                .lock()
                                .await
                                .send(Message::Text(reply.to_string().into()))
                                .await;
                        }
                    }
                    Message::Binary(_) => break,
                    Message::Close(_) => break,
                    _ => {}
                }
            }
            // The editor has gone. Answer its close and let the connection
            // go: holding the sink kept the TCP connection open until the
            // session itself expired, and on a host that sleeps idle
            // services an open connection is traffic. The language server
            // stays for a reconnect, which brings a socket of its own.
            let mut state = proxy.state.lock().await;
            if state.socket.as_ref().is_some_and(|current| Arc::ptr_eq(current, &own_sink)) {
                state.socket = None;
            }
            drop(state);
            let _ = own_sink.lock().await.close().await;
        });
        // Socket and pump swap together under one lock: a reconnect replaces
        // both, and the previous socket's pump stops writing into the shared
        // stdin — interleaved, only the newest client saw any response.
        let mut state = self.state.lock().await;
        state.socket = Some(sink);
        if let Some(previous) = state.socket_task.replace(pump) {
            previous.abort();
        }
    }

    fn start_boxed(self: Arc<Self>) -> futures_util::future::BoxFuture<'static, ()> {
        Box::pin(async move { self.start_inner().await })
    }

    async fn start_inner(self: Arc<Self>) {
        let this = &self;
        this.start_impl().await;
    }

    async fn start_impl(self: &Arc<Self>) {
        let pack = packs::pack(self.language);
        let Some(command) = pack.lsp_command else {
            return;
        };
        let args = packs::lsp_args(self.language, &self.session.root);
        let mut builder = tokio::process::Command::new(command);
        // A language server is a system tool too: an inherited bundle path
        // would break it the same way it breaks a compiler.
        crate::exec::supervisor::scrub_child_env(&mut builder);
        builder.envs(packs::toolchain_env(self.language, &self.session.root));
        // rust-analyzer runs cargo metadata for the sysroot on every reload.
        // Never wait for registry retries inside a networkless session.
        if self.language == Language::Rust {
            builder.env("CARGO_NET_OFFLINE", "true");
        }
        if self.language == Language::Go {
            if let Some(limit) =
                gopls_memory_limit(std::env::var("ATOMIS_GOPLS_MEMLIMIT").ok().as_deref())
            {
                builder.env("GOMEMLIMIT", limit);
            }
        }
        builder
            .args(&args)
            .current_dir(&self.session.root)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true);
        // kill_on_drop covers the ordinary path, where closing the socket
        // drops the child. It cannot help if we exit without unwinding, so
        // ask the kernel to take the language server down with us as well —
        // one syscall, safe to make between fork and exec.
        #[cfg(target_os = "linux")]
        // SAFETY: the hook runs in the child between fork and exec; prctl
        // is one async-signal-safe syscall with integer arguments.
        unsafe {
            builder.pre_exec(|| {
                libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGTERM);
                Ok(())
            });
        }
        // The session's sandbox, like every other process the session
        // starts: the program can write anywhere in the root, and language
        // servers act on what they find there — rust-analyzer runs the
        // `rustc` a `.cargo/config.toml` names, ZLS runs `build.zig`.
        let settings = self.session.settings.lock().await.clone();
        if let Some(policy) = self.session.program_sandbox(&settings) {
            for (key, value) in crate::exec::sandbox::child_env(&policy) {
                builder.env(key, value);
            }
            // The language's own toolchain too: ZLS runs `zig` and reads its
            // std lib, gopls runs `go`, and a toolchain installed outside
            // the system paths (a CI tool cache, ~/.local) is reachable only
            // by being named.
            let policy = crate::exec::sandbox::with_program(
                &crate::exec::sandbox::with_program(&policy, command),
                packs::pack(self.language).run.command,
            );
            match crate::exec::sandbox::prepare(&policy, crate::exec::sandbox::detect_support()) {
                // SAFETY: `restrict` is the allocation-free child half (two
                // syscalls on a ruleset fd built here in the parent), safe
                // to run between fork and exec.
                Ok(Some(ruleset)) => unsafe {
                    builder.pre_exec(move || crate::exec::sandbox::restrict(&ruleset));
                },
                Ok(None) => {}
                Err(error) => {
                    // Not waited on: a restart reports back to its waiters
                    // only once this returns.
                    self.notify_editor(serde_json::json!({
                        "jsonrpc": "2.0",
                        "method": "window/showMessage",
                        "params": { "type": 1, "message": format!("Language server unavailable: sandbox setup failed: {error}") },
                    }));
                    return;
                }
            }
        }
        let child = builder.spawn();
        let child = match child {
            Ok(child) => child,
            Err(error) => {
                // As above, not waited on.
                self.notify_editor(serde_json::json!({
                    "jsonrpc": "2.0",
                    "method": "window/showMessage",
                    "params": { "type": 1, "message": format!("Language server unavailable: {error}") },
                }));
                return;
            }
        };
        self.adopt(child, command).await;
    }

    /// Wires a spawned language server to the proxy: its stdin, a reader
    /// for its stdout and stderr, and the exit watcher that restarts it once.
    async fn adopt(self: &Arc<Self>, mut child: tokio::process::Child, command: &str) {
        let stdin = child.stdin.take();
        let stdout = child.stdout.take();
        let stderr = child.stderr.take();
        let (signals, mut requested) = tokio::sync::mpsc::unbounded_channel();
        let generation = {
            let mut state = self.state.lock().await;
            if state.closing {
                // Stopped while this one was starting (a restart racing the
                // reaper): nobody would stop it later.
                let _ = child.start_kill();
                return;
            }
            state.generation += 1;
            let generation = state.generation;
            state.stdin = stdin.map(|stdin| spawn_stdin_writer(stdin, Arc::downgrade(self), generation));
            state.child_pid = child.id().map(|pid| pid as i32);
            // Before the reader starts: a framing error kills through it.
            state.signals = Some(signals);
            generation
        };

        if let Some(mut stderr) = stderr {
            let command_name = command.to_string();
            let session_id = self.session.id.clone();
            tokio::spawn(async move {
                let mut buffer = [0u8; 8192];
                while let Ok(n) = stderr.read(&mut buffer).await {
                    if n == 0 {
                        break;
                    }
                    let chunk = String::from_utf8_lossy(&buffer[..n]);
                    tracing::warn!(component = %command_name, session = %session_id, "{}", chunk.trim());
                }
            });
        }

        let proxy = Arc::clone(self);
        let server_name = command.to_string();
        let reader = tokio::spawn(async move {
            let Some(mut stdout) = stdout else { return };
            let mut framer = LspFramer::for_server();
            // On the heap: in the task's future it would be copied around
            // with it.
            let mut buffer = vec![0u8; 64 * 1024];
            while let Ok(n) = stdout.read(&mut buffer).await {
                if n == 0 {
                    break;
                }
                match framer.push(&buffer[..n]) {
                    Ok(messages) => {
                        for message in messages {
                            proxy.forward(message, generation).await;
                        }
                    }
                    Err(error) => {
                        // Nothing reads its stdout from here, so the server
                        // would soon block on it and stop reading its stdin.
                        // Stopped, it goes through the exit watcher's
                        // restart like any crash. Stopped first: the notice
                        // below waits on the editor, which may be slow — it
                        // may even arrive after the restart's own.
                        proxy.kill_server(generation).await;
                        Self::send_socket(
                            &proxy.state,
                            serde_json::json!({
                                "jsonrpc": "2.0",
                                "method": "window/showMessage",
                                "params": { "type": 1, "message": format!("Invalid framing from {server_name}: {error}") },
                            })
                            .to_string(),
                        )
                        .await;
                        break;
                    }
                }
            }
        });

        {
            let mut state = self.state.lock().await;
            state.reader_task = Some(reader);
            state.child = Some(child);
        }

        // Watch for exit and restart once.
        let proxy = Arc::clone(self);
        tokio::spawn(async move {
            let child = {
                let mut state = proxy.state.lock().await;
                state.child.take()
            };
            let Some(mut child) = child else { return };
            loop {
                tokio::select! {
                    _ = child.wait() => break,
                    Some(signal) = requested.recv() => {
                        // `wait` is the only thing that reaps the child, and
                        // it is not running: the pid, if any, is still ours.
                        if let Some(pid) = child.id().and_then(|pid| libc::pid_t::try_from(pid).ok()) {
                            // SAFETY: kill(2) touches no memory, and the pid
                            // names this child, which is not yet reaped.
                            unsafe {
                                libc::kill(pid, signal);
                            }
                        }
                    }
                }
            }
            let mut state = proxy.state.lock().await;
            state.stdin = None;
            state.signals = None;
            // Retired with its stdin, in the same update: from here what
            // its reader still drains reaches nobody.
            state.generation += 1;
            // A restarted server has to be initialized again.
            let handshake = std::mem::take(&mut state.handshake);
            state.child_pid = None;
            let closing = state.closing;
            let restarts = state.restarts;
            if !closing {
                state.restarts += 1;
                state.restarting = restarts == 0;
            }
            drop(state);
            // An initialize waiting on the stdin just retired looks again.
            proxy.restarted.notify_waiters();
            if closing {
                return;
            }
            // An initialize the server took and never answered: the editor
            // that asked would wait for nothing. Told from a task of its
            // own: the restart does not wait on an editor that reads slowly.
            if let (Some(_), Some(reply)) = (handshake.pending_id, handshake.reply) {
                let proxy = Arc::clone(&proxy);
                tokio::spawn(async move {
                    proxy.send_to_editor(None, reply.editor, not_running(reply.id).to_string()).await;
                });
            }
            if restarts == 0 {
                Arc::clone(&proxy).start_boxed().await;
                proxy.state.lock().await.restarting = false;
                proxy.restarted.notify_waiters();
                Self::send_socket(
                    &proxy.state,
                    serde_json::json!({
                        "jsonrpc": "2.0",
                        "method": "atomis/lspRestarted",
                        "params": {},
                    })
                    .to_string(),
                )
                .await;
            } else {
                Self::send_socket(
                    &proxy.state,
                    serde_json::json!({
                        "jsonrpc": "2.0",
                        "method": "window/showMessage",
                        "params": { "type": 1, "message": "Language server stopped twice; editor continues in degraded mode." },
                    })
                    .to_string(),
                )
                .await;
            }
        });
    }

    /// Kills the server of `generation`, if it is still the one running:
    /// a reader that was held up (sending to a slow editor) while its own
    /// server died and a restart took over must not kill the restart.
    async fn kill_server(&self, generation: u64) {
        let state = self.state.lock().await;
        if state.generation != generation {
            return;
        }
        if let Some(signals) = &state.signals {
            let _ = signals.send(libc::SIGKILL);
        }
    }

    /// One message from the editor: passed on to the language server, or
    /// answered here — an `initialize` the server has already answered, or
    /// one no server will — the reply is returned, for the editor that asked.
    async fn editor_sent_on(&self, editor: &EditorSocket, message: &Value) -> Option<Value> {
        self.editor_sent_by(Some(Arc::clone(editor)), message).await
    }

    /// `editor_sent_on` the editor attached now, if any.
    #[cfg(test)]
    async fn editor_sent(&self, message: &Value) -> Option<Value> {
        let editor = self.state.lock().await.socket.clone();
        self.editor_sent_by(editor, message).await
    }

    async fn editor_sent_by(&self, editor: Option<EditorSocket>, message: &Value) -> Option<Value> {
        let method = message.get("method").and_then(Value::as_str);
        let uri = || {
            message
                .pointer("/params/textDocument/uri")
                .and_then(Value::as_str)
                .map(str::to_string)
        };
        let mut state = self.state.lock().await;
        let generation = state.generation;
        let handshake = &mut state.handshake;
        match method {
            Some("initialize") => {
                if let Some(id) = message.get("id").cloned() {
                    drop(state);
                    return self.initialize(Reply { id, editor }, message).await;
                }
            }
            Some("initialized") => {
                if std::mem::take(&mut handshake.swallow_initialized) {
                    return None;
                }
                drop(state);
                self.send_initialized(message).await;
                return None;
            }
            Some("textDocument/didOpen") => {
                if let Some(uri) = uri() {
                    handshake.track(uri);
                }
            }
            Some("textDocument/didClose") => {
                // Forgotten once the close is queued, not before: a pump
                // aborted while the server is slow to read leaves it for a
                // replay to close.
                if let Some(uri) = uri() {
                    drop(state);
                    if self.to_server_of(generation, message).await {
                        self.forget_document(generation, &uri).await;
                    }
                    return None;
                }
            }
            _ => {}
        }
        drop(state);
        self.to_server(message).await;
        None
    }

    /// The editor's `initialize`, as `id`: answered here from the running
    /// server's first answer, or asked of the server — once per server — or,
    /// with no server to ask, refused. Between a server's exit and its
    /// replacement it waits for the replacement.
    async fn initialize(&self, reply: Reply, message: &Value) -> Option<Value> {
        let id = reply.id.clone();
        let mut reply = Some(reply);
        loop {
            let mut state = self.state.lock().await;
            let generation = state.generation;
            if let Some(result) = state.handshake.result.clone() {
                let swallow = state.handshake.initialized_sent;
                let stale = state.handshake.open_documents.clone();
                drop(state);
                // Each is forgotten once its close is queued: a pump
                // aborted on the way (a newer editor attached while the
                // server was slow to read) leaves the rest to close.
                for uri in stale {
                    let close = serde_json::json!({
                        "jsonrpc": "2.0",
                        "method": "textDocument/didClose",
                        "params": { "textDocument": { "uri": &uri } },
                    });
                    if !self.to_server_of(generation, &close).await {
                        break;
                    }
                    self.forget_document(generation, &uri).await;
                }
                let mut state = self.state.lock().await;
                if state.generation == generation && state.stdin.is_some() {
                    state.handshake.swallow_initialized = swallow;
                    return Some(serde_json::json!({ "jsonrpc": "2.0", "id": id, "result": result }));
                }
                // The server went while the closes waited: its answer would
                // tell the editor a fresh server is initialized. Asked of
                // the new one instead.
                continue;
            }
            if state.handshake.pending_id.is_some() {
                state.handshake.reply = reply.take();
                return None;
            }
            let Some(stdin) = state.stdin.clone() else {
                if !state.restarting {
                    return Some(not_running(id));
                }
                // Registered under the lock the watcher clears
                // `restarting` under: its wake-up cannot slip past.
                let restarted = self.restarted.notified();
                tokio::pin!(restarted);
                restarted.as_mut().enable();
                drop(state);
                restarted.await;
                continue;
            };
            drop(state);
            let frame = LspFramer::frame(message);
            let Some(permit) = stdin.reserve(frame.len()).await else {
                // The server's writer has gone. Its exit watcher retires
                // this stdin and may install a replacement: asked again
                // then, and refused only if no server is left to ask.
                let state = self.state.lock().await;
                if installed(&state, generation, &stdin) {
                    let retired = self.restarted.notified();
                    tokio::pin!(retired);
                    retired.as_mut().enable();
                    drop(state);
                    retired.await;
                }
                continue;
            };
            // No await from here to the send: a pump aborted while it
            // waited for room leaves no pending initialize the server
            // never had.
            let mut state = self.state.lock().await;
            // The stdin it has room in must still be the server's: retired
            // (the watcher has taken the handshake this would go into) or
            // replaced, the request is asked again of whatever is there now.
            let current = installed(&state, generation, &stdin);
            let handshake = &mut state.handshake;
            if !current || handshake.pending_id.is_some() || handshake.result.is_some() {
                continue;
            }
            handshake.pending_id = Some(id.clone());
            handshake.reply = reply.take();
            permit.send(frame);
            return None;
        }
    }

    /// The editor's `initialized`, recorded as the server's only once it is
    /// queued: a pump aborted while the server was slow to read leaves the
    /// next editor's to go through.
    async fn send_initialized(&self, message: &Value) {
        let (generation, stdin) = {
            let state = self.state.lock().await;
            (state.generation, state.stdin.clone())
        };
        let Some(stdin) = stdin else { return };
        let frame = LspFramer::frame(message);
        let Some(permit) = stdin.reserve(frame.len()).await else { return };
        let mut state = self.state.lock().await;
        // Meant for the server whose handshake it completes: one retired
        // or replaced meanwhile never had the initialize it follows.
        if !installed(&state, generation, &stdin) {
            return;
        }
        state.handshake.initialized_sent = true;
        permit.send(frame);
    }

    async fn forget_document(&self, generation: u64, uri: &str) {
        let mut state = self.state.lock().await;
        if state.generation == generation {
            state.handshake.forget(uri);
        }
    }

    /// One message on its way to the language server.
    async fn to_server(&self, message: &Value) {
        let generation = self.state.lock().await.generation;
        self.to_server_of(generation, message).await;
    }

    /// One message for the server of `generation`, if it is still the one
    /// running. Whether it was queued.
    async fn to_server_of(&self, generation: u64, message: &Value) -> bool {
        let stdin = {
            let state = self.state.lock().await;
            if state.generation != generation {
                return false;
            }
            state.stdin.clone()
        };
        match stdin {
            Some(stdin) => stdin.send(LspFramer::frame(message)).await,
            None => false,
        }
    }

    /// One message from the server of `generation`, on its way to the
    /// editor.
    async fn forward(&self, mut message: Value, generation: u64) {
        // The editor that asked, for the answer to the pending initialize;
        // the attached one for the rest.
        let mut editor = None;
        {
            let mut state = self.state.lock().await;
            // Late output from a server that has since been replaced (its
            // reader drains what it had written) is for nobody: its answers
            // are to requests the editor there now may never have made —
            // ids start over on each socket, so one can pass for the answer
            // to its own — and its notifications are about a server that
            // is gone. Nor does it say anything about its successor's
            // handshake.
            if state.generation != generation {
                return;
            }
            if message.get("method").is_none() {
                if let Some(id) = message.get("id") {
                    let handshake = &mut state.handshake;
                    if handshake.pending_id.as_ref() == Some(id) {
                        handshake.pending_id = None;
                        // A refused initialize is not replayed: the next
                        // editor asks the server again.
                        handshake.result = message.get("result").cloned();
                        // Nobody waits for it: an editor that left asked, and
                        // the next one's initialize is answered from the
                        // cache.
                        let Some(reply) = handshake.reply.take() else { return };
                        let Some(socket) = reply.editor else { return };
                        message["id"] = reply.id;
                        editor = Some(socket);
                    }
                }
            }
        }
        if message.get("method").and_then(Value::as_str)
            == Some("textDocument/publishDiagnostics")
            && self.language == Language::Zig
        {
            let uri = message
                .get("params")
                .and_then(|p| p.get("uri"))
                .and_then(Value::as_str)
                .map(str::to_string);
            let diagnostics = message
                .get("params")
                .and_then(|p| p.get("diagnostics"))
                .and_then(Value::as_array)
                .cloned();
            if let Some(diagnostics) = diagnostics {
                let snapshot = self.session.current().await;
                let project_path = uri.and_then(|uri| {
                    snapshot
                        .files
                        .iter()
                        .find(|f| f.uri == uri)
                        .map(|f| format!("src/{}", f.path))
                });
                let probes = self.session.probes.lock().await;
                let relevant: Vec<crate::protocol::ProbeDescriptor> = probes
                    .iter()
                    .filter(|probe| {
                        probe.path.is_none() || probe.path.as_deref() == project_path.as_deref()
                    })
                    .cloned()
                    .collect();
                let filtered = filter_observed_unused(&diagnostics, &relevant);
                if let Some(params) = message.get_mut("params") {
                    params["diagnostics"] = Value::Array(filtered);
                }
            }
        }
        self.send_to_editor(Some(generation), editor, message.to_string()).await;
    }

    /// Tells the editor why before stopping: a bare drop reads as a crash.
    async fn close_idle(self: &Arc<Self>) {
        let socket = self.state.lock().await.socket.clone();
        if let Some(socket) = socket {
            // An editor that stopped reading does not hold up the stop.
            let _ = tokio::time::timeout(STOP_GRACE, async {
                socket
                    .lock()
                    .await
                    .send(Message::Close(Some(axum::extract::ws::CloseFrame {
                        code: IDLE_CLOSE_CODE,
                        reason: "idle".into(),
                    })))
                    .await
            })
            .await;
        }
        self.close().await;
    }

    async fn close(self: &Arc<Self>) {
        let stdin = {
            let mut state = self.state.lock().await;
            state.closing = true;
            if let Some(task) = state.reader_task.take() {
                task.abort();
            }
            if let Some(task) = state.socket_task.take() {
                task.abort();
            }
            state.socket = None;
            state.stdin.take()
        };
        // Polite first, outside the lock and for a moment only: a server
        // that stopped reading its stdin would otherwise keep the stop from
        // ever reaching the signals below.
        if let Some(stdin) = stdin {
            let _ = tokio::time::timeout(STOP_GRACE, async {
                let shutdown = serde_json::json!({
                    "jsonrpc": "2.0",
                    "id": "atomis-shutdown",
                    "method": "shutdown",
                    "params": null,
                });
                if stdin.send(LspFramer::frame(&shutdown)).await {
                    let exit = serde_json::json!({ "jsonrpc": "2.0", "method": "exit", "params": null });
                    stdin.send(LspFramer::frame(&exit)).await;
                }
            })
            .await;
        }
        let mut state = self.state.lock().await;
        // The exit watcher owns the `Child` (it is parked in wait()), so
        // this take() is a dead letter on the ordinary path. A server that
        // ignores `exit` gets SIGTERM, then SIGKILL, through the watcher:
        // once it has reaped the server, nothing is signalled.
        if let Some(mut child) = state.child.take() {
            // Before its watcher took it: the watcher has nothing to watch,
            // and this is the stop.
            let _ = child.start_kill();
            state.child_pid = None;
            state.signals = None;
        }
        if let Some(signals) = state.signals.clone() {
            let _ = signals.send(libc::SIGTERM);
            tokio::spawn(async move {
                tokio::time::sleep(STOP_GRACE).await;
                let _ = signals.send(libc::SIGKILL);
            });
        }
    }
}

/// Whether `stdin` is still the stdin of the running server, `generation`.
fn installed(state: &ProxyState, generation: u64, stdin: &StdinQueue) -> bool {
    state.generation == generation
        && state.stdin.as_ref().is_some_and(|current| current.frames.same_channel(&stdin.frames))
}

/// The answer to an `initialize` that no server will answer.
fn not_running(id: Value) -> Value {
    serde_json::json!({
        "jsonrpc": "2.0",
        "id": id,
        // RequestFailed.
        "error": { "code": -32803, "message": "Language server is not running" },
    })
}

/// A frame on its way to a language server's stdin, with its share of the
/// byte budget: given back once the frame is written, or dropped unwritten.
type QueuedFrame = (Vec<u8>, tokio::sync::OwnedSemaphorePermit);

/// The way into a language server's stdin, bounded by frames and by bytes
/// ([`STDIN_QUEUE`], [`STDIN_BUDGET`]).
#[derive(Clone)]
struct StdinQueue {
    frames: tokio::sync::mpsc::Sender<QueuedFrame>,
    bytes: Arc<tokio::sync::Semaphore>,
    budget: usize,
}

/// A frame's place in a [`StdinQueue`], held before it is sent: dropped
/// unsent — its sender cancelled — it gives the place back and sends nothing.
struct StdinPermit<'a> {
    slot: tokio::sync::mpsc::Permit<'a, QueuedFrame>,
    bytes: tokio::sync::OwnedSemaphorePermit,
}

impl StdinQueue {
    fn new(slots: usize, budget: usize) -> (Self, tokio::sync::mpsc::Receiver<QueuedFrame>) {
        let (frames, receiver) = tokio::sync::mpsc::channel(slots);
        let bytes = Arc::new(tokio::sync::Semaphore::new(budget));
        (StdinQueue { frames, bytes, budget }, receiver)
    }

    /// Waits for room for a frame of `len` bytes. One larger than the whole
    /// budget waits for all of it, and goes alone. None once the server's
    /// writer has gone.
    async fn reserve(&self, len: usize) -> Option<StdinPermit<'_>> {
        let share = u32::try_from(len.min(self.budget)).unwrap_or(u32::MAX);
        let bytes = Arc::clone(&self.bytes).acquire_many_owned(share).await.ok()?;
        let slot = self.frames.reserve().await.ok()?;
        Some(StdinPermit { slot, bytes })
    }

    /// Whether the frame was queued.
    async fn send(&self, frame: Vec<u8>) -> bool {
        match self.reserve(frame.len()).await {
            Some(permit) => {
                permit.send(frame);
                true
            }
            None => false,
        }
    }
}

impl StdinPermit<'_> {
    fn send(self, frame: Vec<u8>) {
        self.slot.send((frame, self.bytes));
    }
}

/// Writes queued frames into the stdin of `proxy`'s server of `generation`
/// until the server goes or every sender is dropped.
fn spawn_stdin_writer(
    mut stdin: tokio::process::ChildStdin,
    proxy: std::sync::Weak<LspProxy>,
    generation: u64,
) -> StdinQueue {
    let (queue, mut frames) = StdinQueue::new(STDIN_QUEUE, STDIN_BUDGET);
    tokio::spawn(async move {
        // The frame's bytes count until it is written.
        while let Some((frame, _bytes)) = frames.recv().await {
            if stdin.write_all(&frame).await.is_err() {
                // The server missed this frame and misses every one after
                // it, so what the proxy keeps for a replay no longer says
                // what the server has: the next editor would be told all is
                // well. Stopped, it restarts afresh, as from any crash.
                if let Some(proxy) = proxy.upgrade() {
                    proxy.kill_server(generation).await;
                }
                break;
            }
        }
    });
    queue
}

#[cfg(test)]
mod framer_tests {
    use super::*;

    fn framed(body: &str) -> Vec<u8> {
        let mut out = format!("Content-Length: {}\r\n\r\n", body.len()).into_bytes();
        out.extend_from_slice(body.as_bytes());
        out
    }

    #[test]
    fn a_message_arrives_whole_or_in_any_number_of_pieces() {
        let bytes = framed(r#"{"jsonrpc":"2.0","method":"x"}"#);
        // Whole.
        let mut framer = LspFramer::new();
        assert_eq!(framer.push(&bytes).unwrap().len(), 1);
        // One byte at a time, headers included.
        let mut framer = LspFramer::new();
        let mut seen = 0;
        for byte in &bytes {
            seen += framer.push(std::slice::from_ref(byte)).unwrap().len();
        }
        assert_eq!(seen, 1);
    }

    #[test]
    fn a_multibyte_body_split_between_chunks_still_parses() {
        let bytes = framed(r#"{"m":"señor 🎉"}"#);
        // Split inside the emoji's four bytes.
        let cut = bytes.len() - 3;
        let mut framer = LspFramer::new();
        assert_eq!(framer.push(&bytes[..cut]).unwrap().len(), 0);
        let messages = framer.push(&bytes[cut..]).unwrap();
        assert_eq!(messages[0]["m"], "señor 🎉");
    }

    #[test]
    fn two_messages_in_one_chunk_both_come_out() {
        let mut bytes = framed(r#"{"a":1}"#);
        bytes.extend_from_slice(&framed(r#"{"b":2}"#));
        let mut framer = LspFramer::new();
        assert_eq!(framer.push(&bytes).unwrap().len(), 2);
    }

    #[test]
    fn malformed_framing_is_an_error_not_a_hang() {
        // Not a number.
        let mut framer = LspFramer::new();
        assert!(framer.push(b"Content-Length: nope\r\n\r\n{}").is_err());
        // Zero, absent, doubled, and beyond the limit.
        let mut framer = LspFramer::new();
        assert!(framer.push(b"Content-Length: 0\r\n\r\n").is_err());
        let mut framer = LspFramer::new();
        assert!(framer.push(b"Content-Type: json\r\n\r\n{}").is_err());
        let mut framer = LspFramer::new();
        assert!(framer
            .push(b"Content-Length: 2\r\nContent-Length: 3\r\n\r\n{}x")
            .is_err());
        let mut framer = LspFramer::new();
        let huge = format!("Content-Length: {}\r\n\r\n", MAX_LSP_MESSAGE + 1);
        assert!(framer.push(huge.as_bytes()).is_err());
        // The language server's own bound is wider, and still a bound.
        assert!(LspFramer::for_server().push(huge.as_bytes()).is_ok());
        let huger = format!("Content-Length: {}\r\n\r\n", MAX_SERVER_MESSAGE + 1);
        assert!(LspFramer::for_server().push(huger.as_bytes()).is_err());
        // A body that is not JSON.
        let mut framer = LspFramer::new();
        assert!(framer.push(b"Content-Length: 3\r\n\r\nnop").is_err());
    }

    #[test]
    fn gopls_gets_a_soft_memory_limit_unless_turned_off() {
        assert_eq!(gopls_memory_limit(None).as_deref(), Some("128MiB"));
        assert_eq!(gopls_memory_limit(Some("512MiB")).as_deref(), Some("512MiB"));
        assert_eq!(gopls_memory_limit(Some("off")), None);
        assert_eq!(gopls_memory_limit(Some("0")), None);
    }

    #[test]
    fn the_idle_timeout_defaults_to_ten_minutes_and_zero_disables_it() {
        use std::time::Duration;
        assert_eq!(idle_timeout(None), Some(Duration::from_secs(600)));
        assert_eq!(idle_timeout(Some(" 90 ")), Some(Duration::from_secs(90)));
        assert_eq!(idle_timeout(Some("0")), None);
        // A typo keeps the default rather than silently disabling it.
        assert_eq!(idle_timeout(Some("ten")), Some(Duration::from_secs(600)));
    }

    #[test]
    fn an_unbounded_header_is_refused() {
        let mut framer = LspFramer::new();
        // No \r\n\r\n in sight and past the 8KB cap: refuse, do not buffer
        // forever.
        assert!(framer.push(&vec![b'a'; 9000]).is_err());
    }
}

#[cfg(test)]
mod proxy_tests {
    use super::*;
    use crate::domain::session::SessionSettings;
    use std::time::Duration;

    fn proxy() -> Arc<LspProxy> {
        let root = std::env::temp_dir().join(format!(
            "atomis-lsp-test-{}-{}",
            std::process::id(),
            crate::util::random_hex(6)
        ));
        let _ = std::fs::create_dir_all(root.join("src"));
        let session =
            crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root);
        Arc::new(LspProxy::new(session, Language::Zig))
    }

    /// A stand-in language server: the shell script runs with every pipe
    /// connected, as the real one would be.
    fn fake_server(script: &str) -> tokio::process::Child {
        tokio::process::Command::new("sh")
            .args(["-c", script])
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .kill_on_drop(true)
            .spawn()
            .expect("sh")
    }

    async fn until(what: &str, mut check: impl AsyncFnMut() -> bool) {
        let deadline = tokio::time::Instant::now() + Duration::from_secs(5);
        while !check().await {
            assert!(tokio::time::Instant::now() < deadline, "timed out waiting for {what}");
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
    }

    /// A language server socket that passed its registration check just
    /// before its session ended used to insert a proxy after the sweep of
    /// that session's proxies, and start a server nothing would stop.
    #[tokio::test]
    async fn a_session_that_has_ended_gets_no_language_server() {
        use futures_util::StreamExt;
        let root = std::env::temp_dir().join(format!("atomis-lsp-test-{}", crate::util::random_hex(6)));
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root);
        // Taken out of the manager's map, as by a deletion's sweep.
        session.closed.store(true, Ordering::SeqCst);
        let registry = Arc::new(LspRegistry::new());
        let app = axum::Router::new().route(
            "/lsp",
            axum::routing::get({
                let (registry, session) = (Arc::clone(&registry), Arc::clone(&session));
                move |upgrade: axum::extract::ws::WebSocketUpgrade| async move {
                    upgrade.on_upgrade(move |socket| async move {
                        let attachment = crate::domain::session::LspAttachment::new(Arc::clone(&session));
                        registry.attach(session, Language::Zig, socket, attachment).await;
                    })
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let (mut client, _) = tokio_tungstenite::connect_async(format!("ws://{address}/lsp")).await.expect("socket");
        let closed = tokio::time::timeout(Duration::from_secs(5), client.next()).await;
        assert!(
            matches!(&closed, Ok(Some(Ok(tokio_tungstenite::tungstenite::Message::Close(Some(frame))))) if u16::from(frame.code) == 1008),
            "the socket must be closed, got {closed:?}"
        );
        assert!(registry.proxies.lock().await.is_empty(), "a proxy was started for an ended session");
    }

    #[tokio::test]
    async fn a_language_server_that_stops_reading_stalls_nothing() {
        let registry = LspRegistry::new();
        let proxy = proxy();
        registry
            .proxies
            .lock()
            .await
            .insert("test-session:zig".into(), Arc::clone(&proxy));
        // Never reads its stdin: the pipe fills after ~64 KB.
        proxy.adopt(fake_server("exec sleep 30"), "sleep").await;
        let pid = proxy.state.lock().await.child_pid.expect("pid");
        let editor = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move {
                let change = serde_json::json!({ "method": "didChange", "text": "x".repeat(256 * 1024) });
                for _ in 0..64 {
                    proxy.to_server(&change).await;
                }
            })
        };
        tokio::time::sleep(Duration::from_millis(300)).await;
        // The metrics endpoint still answers...
        let running = tokio::time::timeout(Duration::from_secs(1), registry.running()).await;
        assert_eq!(running.expect("running() hung"), vec![("zig", 1)]);
        // ...and the reaper still stops the server, polite messages or not.
        tokio::time::timeout(Duration::from_secs(3), proxy.close())
            .await
            .expect("close() hung");
        until("the server to be reaped", async || proxy.state.lock().await.child_pid.is_none()).await;
        // SAFETY: signal 0 only checks that the pid exists; nothing is sent.
        assert_ne!(unsafe { libc::kill(pid, 0) }, 0, "the server is still alive");
        editor.abort();
    }

    #[tokio::test]
    async fn a_reconnecting_editor_gets_the_first_handshake_replayed() {
        let proxy = proxy();
        let log = proxy.session.root.join("stdin.log");
        proxy
            .adopt(fake_server(&format!("exec cat > '{}'", log.display())), "cat")
            .await;
        let initialize = serde_json::json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} });
        let initialized = serde_json::json!({ "jsonrpc": "2.0", "method": "initialized", "params": {} });
        let open = serde_json::json!({
            "jsonrpc": "2.0",
            "method": "textDocument/didOpen",
            "params": { "textDocument": { "uri": "file:///ws/src/main.zig" } },
        });
        // The first editor's handshake goes through, answered by the server.
        assert_eq!(proxy.editor_sent(&initialize).await, None);
        assert_eq!(proxy.editor_sent(&initialized).await, None);
        let capabilities = serde_json::json!({ "capabilities": { "hoverProvider": true } });
        proxy
            .forward(serde_json::json!({ "jsonrpc": "2.0", "id": 1, "result": capabilities }), generation_of(&proxy).await)
            .await;
        assert_eq!(proxy.editor_sent(&open).await, None);
        // The next editor's is answered here, and the server sees no
        // second initialize; what the first left open is closed for it.
        let reply = proxy.editor_sent(&initialize).await.expect("a replayed answer");
        assert_eq!(reply["id"], 1);
        assert_eq!(reply["result"], capabilities);
        assert_eq!(proxy.editor_sent(&initialized).await, None);
        assert_eq!(proxy.editor_sent(&open).await, None);
        let methods = || methods_in(&log);
        until("the server to read it all", async || methods().len() >= 5).await;
        assert_eq!(
            methods(),
            ["initialize", "initialized", "textDocument/didOpen", "textDocument/didClose", "textDocument/didOpen"]
        );
        // A restarted server is a new one: the editor's initialize is not
        // answered with the old one's answer. It goes to the new server or,
        // where none could be started, is refused.
        let pid = proxy.state.lock().await.child_pid.expect("pid");
        // SAFETY: kill(2) touches no memory; the pid is the test's own child.
        unsafe {
            libc::kill(pid, libc::SIGKILL);
        }
        until("the restart", async || proxy.state.lock().await.restarts == 1).await;
        let reply = proxy.editor_sent(&initialize).await;
        assert!(reply.as_ref().is_none_or(|reply| reply.get("result").is_none()), "{reply:?}");
        proxy.close().await;
    }

    async fn generation_of(proxy: &LspProxy) -> u64 {
        proxy.state.lock().await.generation
    }

    /// What a `cat > log` stand-in server has read so far, by method.
    fn methods_in(log: &std::path::Path) -> Vec<String> {
        let bytes = std::fs::read(log).unwrap_or_default();
        LspFramer::new()
            .push(&bytes)
            .unwrap_or_default()
            .iter()
            .map(|message| message["method"].as_str().unwrap_or_default().to_string())
            .collect()
    }

    #[tokio::test]
    async fn a_replay_passes_on_the_initialized_the_server_never_had() {
        let proxy = proxy();
        let log = proxy.session.root.join("stdin.log");
        proxy
            .adopt(fake_server(&format!("exec cat > '{}'", log.display())), "cat")
            .await;
        let initialize = serde_json::json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} });
        let initialized = serde_json::json!({ "jsonrpc": "2.0", "method": "initialized", "params": {} });
        assert_eq!(proxy.editor_sent(&initialize).await, None);
        proxy
            .forward(serde_json::json!({ "jsonrpc": "2.0", "id": 1, "result": { "capabilities": {} } }), generation_of(&proxy).await)
            .await;
        // The first editor left before its `initialized`.
        assert!(proxy.editor_sent(&initialize).await.is_some());
        assert_eq!(proxy.editor_sent(&initialized).await, None);
        until("the server to read it", async || methods_in(&log).len() >= 2).await;
        assert_eq!(methods_in(&log), ["initialize", "initialized"]);
        proxy.close().await;
    }

    fn did(method: &str, uri: &str) -> Value {
        serde_json::json!({
            "jsonrpc": "2.0",
            "method": method,
            "params": { "textDocument": { "uri": uri } },
        })
    }

    fn initialize(id: u64) -> Value {
        serde_json::json!({ "jsonrpc": "2.0", "id": id, "method": "initialize", "params": {} })
    }

    /// A server that has stopped reading: its stdin queue holds one frame
    /// and is full. The receiver drains it, when the test wants.
    async fn stalled_stdin(proxy: &LspProxy) -> tokio::sync::mpsc::Receiver<QueuedFrame> {
        let (queue, frames) = StdinQueue::new(1, STDIN_BUDGET);
        assert!(queue.send(Vec::new()).await, "room for one");
        proxy.state.lock().await.stdin = Some(queue);
        frames
    }

    /// A server that answered the first editor's initialize, and has these
    /// documents open.
    async fn initialized_with(proxy: &LspProxy, uris: &[&str]) {
        let mut state = proxy.state.lock().await;
        state.handshake.result = Some(serde_json::json!({ "capabilities": {} }));
        state.handshake.initialized_sent = true;
        for uri in uris {
            state.handshake.track(uri.to_string());
        }
    }

    #[tokio::test]
    async fn an_interrupted_replay_keeps_the_closes_it_did_not_send() {
        let proxy = proxy();
        let uris = ["file:///ws/src/a.zig", "file:///ws/src/b.zig"];
        initialized_with(&proxy, &uris).await;
        let _frames = stalled_stdin(&proxy).await;
        // The next editor's replay waits on the full queue; a newer editor
        // attaches and aborts this pump.
        let replay = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move { proxy.editor_sent(&initialize(2)).await })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        replay.abort();
        assert_eq!(proxy.state.lock().await.handshake.open_documents, uris);
    }

    #[tokio::test]
    async fn a_close_that_never_left_stays_tracked() {
        let proxy = proxy();
        let uri = "file:///ws/src/a.zig";
        initialized_with(&proxy, &[uri]).await;
        let _frames = stalled_stdin(&proxy).await;
        // The editor's close waits on the full queue; a reconnect aborts it.
        let close = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move { proxy.editor_sent(&did("textDocument/didClose", uri)).await })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        close.abort();
        // The server never had it: a replay still has to close it.
        assert_eq!(proxy.state.lock().await.handshake.open_documents, [uri]);
    }

    #[test]
    fn the_replay_ledger_is_bounded() {
        let mut handshake = Handshake::default();
        for index in 0..MAX_TRACKED_DOCUMENTS + 10 {
            handshake.track(format!("file:///ws/src/{index}.zig"));
        }
        assert_eq!(handshake.open_documents.len(), MAX_TRACKED_DOCUMENTS);
        handshake.forget("file:///ws/src/0.zig");
        handshake.track("file:///ws/src/0.zig".into());
        handshake.track("file:///ws/src/0.zig".into());
        assert_eq!(handshake.open_documents.len(), MAX_TRACKED_DOCUMENTS);
        // And by bytes, whatever the count.
        let mut handshake = Handshake::default();
        handshake.track("a".repeat(MAX_TRACKED_URI_BYTES - 10));
        handshake.track("b".repeat(11));
        handshake.track("c".repeat(10));
        assert_eq!(handshake.open_documents.len(), 2);
    }

    /// An editor's socket, attached to the proxy as `attach` leaves it: the
    /// test reads what the proxy sends the editor.
    async fn editor_socket(
        proxy: &Arc<LspProxy>,
    ) -> tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>> {
        let app = axum::Router::new().route(
            "/lsp",
            axum::routing::get({
                let proxy = Arc::clone(proxy);
                move |upgrade: axum::extract::ws::WebSocketUpgrade| async move {
                    upgrade.on_upgrade(move |socket| async move {
                        let (sink, stream) = socket.split();
                        proxy.state.lock().await.socket = Some(Arc::new(Mutex::new(sink)));
                        // Held, so the connection stays open.
                        let _stream = stream;
                        std::future::pending::<()>().await;
                    })
                }
            }),
        );
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await.unwrap();
        let address = listener.local_addr().unwrap();
        tokio::spawn(async move { axum::serve(listener, app).await.unwrap() });
        let previous = proxy.state.lock().await.socket.clone();
        let (client, _) = tokio_tungstenite::connect_async(format!("ws://{address}/lsp")).await.expect("socket");
        // This socket, not one attached before it.
        until("the socket to attach", async || {
            let state = proxy.state.lock().await;
            state.socket.as_ref().is_some_and(|socket| previous.as_ref().is_none_or(|previous| !Arc::ptr_eq(socket, previous)))
        })
        .await;
        client
    }

    /// The next message the editor receives.
    async fn received(
        editor: &mut tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>,
    ) -> Value {
        let message = tokio::time::timeout(Duration::from_secs(5), editor.next())
            .await
            .expect("nothing reached the editor");
        match message {
            Some(Ok(tokio_tungstenite::tungstenite::Message::Text(text))) => {
                serde_json::from_str(&text).expect("JSON")
            }
            other => panic!("not a message: {other:?}"),
        }
    }

    /// The next answer the editor receives, past the notifications.
    async fn received_answer(
        editor: &mut tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>,
    ) -> Value {
        loop {
            let message = received(editor).await;
            if message.get("method").is_none() {
                return message;
            }
        }
    }

    #[tokio::test]
    async fn late_output_of_a_replaced_server_leaves_the_handshake_alone() {
        let proxy = proxy();
        let mut editor = editor_socket(&proxy).await;
        proxy.adopt(fake_server("exec cat > /dev/null"), "cat").await;
        // A restart, as the exit watcher and adopt() leave it.
        let current = {
            let mut state = proxy.state.lock().await;
            state.generation += 1;
            state.handshake = Handshake::default();
            state.generation
        };
        let initialize = serde_json::json!({ "jsonrpc": "2.0", "id": 1, "method": "initialize", "params": {} });
        assert_eq!(proxy.editor_sent(&initialize).await, None);
        // The old server's reader, still draining, with the same id.
        let stale = serde_json::json!({ "jsonrpc": "2.0", "id": 1, "result": { "capabilities": { "stale": true } } });
        proxy.forward(stale, current - 1).await;
        assert!(proxy.state.lock().await.handshake.result.is_none());
        let answer = serde_json::json!({ "jsonrpc": "2.0", "id": 1, "result": { "capabilities": {} } });
        proxy.forward(answer.clone(), current).await;
        assert!(proxy.state.lock().await.handshake.result.is_some());
        // Nor does it reach the editor, which would take it for the answer
        // to its own initialize.
        assert_eq!(received(&mut editor).await, answer);
        proxy.close().await;
    }

    /// A server whose stdin the test reads, adopted as a new generation the
    /// way the exit watcher's restart leaves it, and the restart over.
    async fn server_stdin(proxy: &LspProxy) -> tokio::sync::mpsc::Receiver<QueuedFrame> {
        let (queue, frames) = StdinQueue::new(STDIN_QUEUE, STDIN_BUDGET);
        {
            let mut state = proxy.state.lock().await;
            state.generation += 1;
            state.stdin = Some(queue);
            state.restarting = false;
        }
        proxy.restarted.notify_waiters();
        frames
    }

    /// The exit watcher between a server's exit and its replacement.
    async fn between_servers(proxy: &LspProxy) {
        let mut state = proxy.state.lock().await;
        state.generation += 1;
        state.stdin = None;
        state.handshake = Handshake::default();
        state.restarting = true;
    }

    /// The next frame the server reads.
    async fn next_frame(frames: &mut tokio::sync::mpsc::Receiver<QueuedFrame>) -> Value {
        let (frame, _) = tokio::time::timeout(Duration::from_secs(5), frames.recv())
            .await
            .expect("nothing reached the server")
            .expect("the queue");
        LspFramer::new().push(&frame).expect("a frame").remove(0)
    }

    /// An initialize that arrived between a server's exit and its
    /// replacement went nowhere, and its editor waited for an answer.
    #[tokio::test]
    async fn an_initialize_between_servers_goes_to_the_replacement() {
        let proxy = proxy();
        between_servers(&proxy).await;
        let asked = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move { proxy.editor_sent(&initialize(1)).await })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!asked.is_finished(), "the initialize did not wait for the replacement");
        let mut frames = server_stdin(&proxy).await;
        let frame = next_frame(&mut frames).await;
        assert_eq!((&frame["method"], &frame["id"]), (&serde_json::json!("initialize"), &serde_json::json!(1)));
        assert_eq!(asked.await.expect("the task"), None);
        assert_eq!(proxy.state.lock().await.handshake.pending_id, Some(serde_json::json!(1)));
    }

    /// With no server and none on its way — stopped twice, or one that
    /// could not start — or a server that died before answering, the
    /// editor's initialize got no answer at all.
    #[tokio::test]
    async fn an_initialize_no_server_will_answer_is_refused() {
        let proxy = proxy();
        let reply = tokio::time::timeout(Duration::from_secs(5), proxy.editor_sent(&initialize(1)))
            .await
            .expect("the initialize hung")
            .expect("an answer");
        assert_eq!(reply["id"], 1);
        assert!(reply["error"].is_object(), "{reply}");
        // Taken by a server that then died.
        let proxy = self::proxy();
        let mut editor = editor_socket(&proxy).await;
        proxy.adopt(fake_server("exec cat > /dev/null"), "cat").await;
        proxy.state.lock().await.restarts = 1;
        assert_eq!(proxy.editor_sent(&initialize(1)).await, None);
        proxy.kill_server(generation_of(&proxy).await).await;
        let reply = received_answer(&mut editor).await;
        assert_eq!(reply["id"], 1);
        assert!(reply["error"].is_object(), "{reply}");
        proxy.close().await;
    }

    /// The protocol allows one initialize per server. An editor that left
    /// before the answer to its own left the next one to send a second.
    #[tokio::test]
    async fn a_server_is_asked_to_initialize_once_whoever_asks() {
        let proxy = proxy();
        let mut editor = editor_socket(&proxy).await;
        let mut frames = server_stdin(&proxy).await;
        assert_eq!(proxy.editor_sent(&initialize(1)).await, None);
        // That editor leaves; the next asks under an id of its own.
        assert_eq!(proxy.editor_sent(&initialize(7)).await, None);
        assert_eq!(next_frame(&mut frames).await["id"], 1);
        assert!(frames.try_recv().is_err(), "the server was asked twice");
        // The one answer goes to the editor that is waiting for it.
        let capabilities = serde_json::json!({ "capabilities": { "hoverProvider": true } });
        proxy
            .forward(serde_json::json!({ "jsonrpc": "2.0", "id": 1, "result": capabilities }), generation_of(&proxy).await)
            .await;
        let reply = received(&mut editor).await;
        assert_eq!((&reply["id"], &reply["result"]), (&serde_json::json!(7), &capabilities));
    }

    /// The editor's initialized was recorded as the server's before it was
    /// queued: a pump aborted while the server was slow to read left the
    /// mark without the notification, and the next editor's was swallowed.
    #[tokio::test]
    async fn an_initialized_that_never_left_is_not_counted() {
        let proxy = proxy();
        proxy.state.lock().await.handshake.result = Some(serde_json::json!({ "capabilities": {} }));
        let _frames = stalled_stdin(&proxy).await;
        let sent = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move {
                proxy
                    .editor_sent(&serde_json::json!({ "jsonrpc": "2.0", "method": "initialized", "params": {} }))
                    .await
            })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        sent.abort();
        assert!(!proxy.state.lock().await.handshake.initialized_sent);
    }

    /// The answer to a pending initialize, or the error for one that will
    /// never have an answer, went by id to whichever editor was attached:
    /// one that attached since, its own initialize numbered 1 as well,
    /// took another's answer for its own.
    #[tokio::test]
    async fn the_answer_to_an_initialize_goes_to_the_editor_that_asked() {
        // Answered, and the server died first.
        for dies in [false, true] {
            let proxy = proxy();
            let _asked = editor_socket(&proxy).await;
            proxy.adopt(fake_server("exec cat > /dev/null"), "cat").await;
            proxy.state.lock().await.restarts = 1;
            assert_eq!(proxy.editor_sent(&initialize(1)).await, None);
            // Another editor attaches, its own initialize not yet read.
            let mut next = editor_socket(&proxy).await;
            let generation = generation_of(&proxy).await;
            if dies {
                proxy.kill_server(generation).await;
                until("the server to be reaped", async || proxy.state.lock().await.child_pid.is_none()).await;
            } else {
                proxy
                    .forward(serde_json::json!({ "jsonrpc": "2.0", "id": 1, "result": { "capabilities": {} } }), generation)
                    .await;
            }
            // What the new editor receives next is its own business.
            let mine = serde_json::json!({ "jsonrpc": "2.0", "id": 9, "result": null });
            proxy.send_to_editor(None, None, mine.to_string()).await;
            assert_eq!(received_answer(&mut next).await, mine, "dies: {dies}");
            proxy.close().await;
        }
    }

    /// The exit watcher retires the server's stdin and takes its handshake
    /// before a replacement is adopted. An initialize, or an initialized,
    /// that had room in the retired stdin and committed in between wrote
    /// into the reset handshake: the replacement inherited a pending
    /// initialize it never received.
    #[tokio::test]
    async fn a_handshake_message_for_a_retired_stdin_is_not_recorded() {
        for method in ["initialize", "initialized"] {
            let proxy = proxy();
            proxy.state.lock().await.handshake.result = (method == "initialized").then(|| serde_json::json!({ "capabilities": {} }));
            let mut stalled = stalled_stdin(&proxy).await;
            let message = serde_json::json!({ "jsonrpc": "2.0", "id": 1, "method": method, "params": {} });
            let sent = {
                let proxy = Arc::clone(&proxy);
                let message = message.clone();
                tokio::spawn(async move { proxy.editor_sent(&message).await })
            };
            tokio::time::sleep(Duration::from_millis(50)).await;
            between_servers(&proxy).await;
            // The retired stdin moves: the message has its room.
            let _ = stalled.recv().await;
            tokio::time::sleep(Duration::from_millis(50)).await;
            {
                let state = proxy.state.lock().await;
                assert_eq!(state.handshake.pending_id, None, "{method}");
                assert!(!state.handshake.initialized_sent, "{method}");
            }
            if method == "initialize" {
                // Asked of the replacement instead.
                let mut frames = server_stdin(&proxy).await;
                assert_eq!(next_frame(&mut frames).await["method"], "initialize");
                assert_eq!(sent.await.expect("the task"), None);
            }
        }
    }

    /// An initialize that waited for room in a stdin whose writer then went
    /// was refused, though a replacement was on its way.
    #[tokio::test]
    async fn an_initialize_whose_stdin_went_asks_the_replacement() {
        let proxy = proxy();
        let stalled = stalled_stdin(&proxy).await;
        let asked = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move { proxy.editor_sent(&initialize(1)).await })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        // The watcher retires the stdin, whose writer is gone.
        between_servers(&proxy).await;
        proxy.restarted.notify_waiters();
        drop(stalled);
        tokio::time::sleep(Duration::from_millis(50)).await;
        assert!(!asked.is_finished(), "the initialize was refused while a server was on its way");
        let mut frames = server_stdin(&proxy).await;
        assert_eq!(next_frame(&mut frames).await["method"], "initialize");
        assert_eq!(asked.await.expect("the task"), None);
    }

    /// Output that passed the generation check and then waited on an editor
    /// that reads slowly was sent once the socket was free, whatever had
    /// replaced its server meanwhile.
    #[tokio::test]
    async fn output_held_up_by_the_editor_is_dropped_if_its_server_was_replaced() {
        let proxy = proxy();
        let mut editor = editor_socket(&proxy).await;
        let socket = proxy.state.lock().await.socket.clone().expect("a socket");
        let generation = generation_of(&proxy).await;
        let held = socket.lock().await;
        let late = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move {
                proxy.forward(serde_json::json!({ "jsonrpc": "2.0", "method": "stale", "params": {} }), generation).await
            })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        proxy.state.lock().await.generation += 1;
        drop(held);
        late.await.expect("the task");
        let fresh = serde_json::json!({ "jsonrpc": "2.0", "method": "fresh", "params": {} });
        proxy.forward(fresh.clone(), generation + 1).await;
        assert_eq!(received(&mut editor).await, fresh);
    }

    /// The exit watcher took the pending reply and retired the stdin, but
    /// the generation moved on only at the replacement's adoption: the old
    /// reader's last answer, drained in between, no longer matched a
    /// pending initialize and went to the attached editor as it was.
    #[tokio::test]
    async fn a_retired_servers_last_answer_reaches_no_editor() {
        let proxy = proxy();
        let mut editor = editor_socket(&proxy).await;
        proxy.adopt(fake_server("exec cat > /dev/null"), "cat").await;
        // No replacement: the gap stays open.
        proxy.state.lock().await.restarts = 1;
        assert_eq!(proxy.editor_sent(&initialize(1)).await, None);
        let generation = generation_of(&proxy).await;
        proxy.kill_server(generation).await;
        until("the server to be retired", async || proxy.state.lock().await.child_pid.is_none()).await;
        // Its reader, draining.
        proxy
            .forward(serde_json::json!({ "jsonrpc": "2.0", "id": 1, "result": { "capabilities": {} } }), generation)
            .await;
        let marker = serde_json::json!({ "jsonrpc": "2.0", "id": 9, "result": null });
        proxy.send_to_editor(None, None, marker.to_string()).await;
        loop {
            let answer = received_answer(&mut editor).await;
            if answer == marker {
                break;
            }
            // The watcher's own word that it will not be answered, only.
            assert!(answer.get("result").is_none(), "a retired server's answer reached the editor: {answer}");
        }
        proxy.close().await;
    }

    /// The exit watcher told the editor its initialize would get no answer
    /// before starting the replacement: an editor that had stopped reading
    /// held up the restart, and every initialize waiting for it.
    #[tokio::test]
    async fn an_editor_that_stops_reading_does_not_hold_up_a_restart() {
        let proxy = proxy();
        let mut editor = editor_socket(&proxy).await;
        proxy.adopt(fake_server("exec cat > /dev/null"), "cat").await;
        assert_eq!(proxy.editor_sent(&initialize(1)).await, None);
        let socket = proxy.state.lock().await.socket.clone().expect("a socket");
        let held = socket.lock().await;
        proxy.kill_server(generation_of(&proxy).await).await;
        until("the restart to run", async || {
            let state = proxy.state.lock().await;
            state.restarts == 1 && !state.restarting
        })
        .await;
        // The editor still hears that its initialize will not be answered.
        drop(held);
        let reply = received_answer(&mut editor).await;
        assert_eq!(reply["id"], 1);
        assert!(reply["error"].is_object(), "{reply}");
        proxy.close().await;
    }

    #[tokio::test]
    async fn a_replay_outlived_by_its_server_asks_the_new_one() {
        let proxy = proxy();
        initialized_with(&proxy, &["file:///ws/src/a.zig"]).await;
        let mut frames = stalled_stdin(&proxy).await;
        // The next editor's initialize: its close waits on the queue...
        let replay = {
            let proxy = Arc::clone(&proxy);
            tokio::spawn(async move { proxy.editor_sent(&initialize(2)).await })
        };
        tokio::time::sleep(Duration::from_millis(50)).await;
        // ...while the server is replaced, and the queue moves again.
        {
            let mut state = proxy.state.lock().await;
            state.generation += 1;
            state.handshake = Handshake::default();
        }
        tokio::spawn(async move { while frames.recv().await.is_some() {} });
        let reply = tokio::time::timeout(Duration::from_secs(5), replay)
            .await
            .expect("the replay hung")
            .expect("the replay task");
        // The old server's answer would tell the editor the new one is
        // initialized; the new one is asked instead.
        assert_eq!(reply, None);
        assert_eq!(proxy.state.lock().await.handshake.pending_id, Some(serde_json::json!(2)));
    }

    #[tokio::test]
    async fn a_held_up_reader_does_not_kill_the_restarted_server() {
        let proxy = proxy();
        proxy.adopt(fake_server("exec sleep 30"), "sleep").await;
        let (first, first_pid) = {
            let state = proxy.state.lock().await;
            (state.generation, state.child_pid.expect("pid"))
        };
        // The test plays the restart itself.
        proxy.state.lock().await.restarts = 1;
        // SAFETY: kill(2) touches no memory; the pid is the test's own child.
        unsafe {
            libc::kill(first_pid, libc::SIGKILL);
        }
        until("the first server to be reaped", async || proxy.state.lock().await.child_pid.is_none()).await;
        proxy.adopt(fake_server("exec sleep 30"), "sleep").await;
        let second_pid = proxy.state.lock().await.child_pid.expect("pid");
        // The first server's reader, back from a slow send, acts late.
        proxy.kill_server(first).await;
        tokio::time::sleep(Duration::from_millis(100)).await;
        // SAFETY: signal 0 only checks that the pid exists; nothing is sent.
        assert_eq!(unsafe { libc::kill(second_pid, 0) }, 0, "the restarted server was killed");
        // Its own reader's error does stop it.
        proxy.kill_server(generation_of(&proxy).await).await;
        until("the second server to be reaped", async || proxy.state.lock().await.child_pid.is_none()).await;
        proxy.close().await;
    }

    /// The queue for a server's stdin was bounded by frames alone: one that
    /// stopped reading held sixteen frames of up to 8 MiB each.
    #[tokio::test]
    async fn a_server_that_stops_reading_holds_a_bounded_number_of_bytes() {
        use futures_util::FutureExt;
        let proxy = proxy();
        // Never reads its stdin.
        proxy.adopt(fake_server("exec sleep 30"), "sleep").await;
        let change = serde_json::json!({ "method": "didChange", "text": "x".repeat(4 << 20) });
        let frame = LspFramer::frame(&change).len();
        // Each send either queues at once or waits for room, and a send that
        // waits is a socket that has stopped being read.
        let mut queued = 0;
        while queued < 32 && tokio::task::unconstrained(proxy.to_server(&change)).now_or_never().is_some() {
            queued += 1;
        }
        assert!(queued > 0, "nothing was queued");
        assert!(
            queued * frame <= 2 * MAX_LSP_MESSAGE,
            "{queued} frames of {frame} bytes queued for a server that reads nothing"
        );
        proxy.close().await;
        // The bound leaves room for a frame at the editor's own bound, even
        // behind another that is still unwritten.
        let fresh = self::proxy();
        let mut frames = server_stdin(&fresh).await;
        let open = serde_json::json!({ "method": "didOpen" });
        assert!(fresh.to_server_of(generation_of(&fresh).await, &open).await);
        let largest = serde_json::json!({ "text": "x".repeat(MAX_LSP_MESSAGE - 16) });
        let queued = tokio::task::unconstrained(fresh.to_server_of(generation_of(&fresh).await, &largest)).now_or_never();
        assert_eq!(queued, Some(true), "a frame at the editor's bound must still pass");
        assert_eq!(next_frame(&mut frames).await, open);
        assert_eq!(next_frame(&mut frames).await, largest);
    }

    /// A write to the server's stdin that failed stopped the writer and
    /// dropped what was queued, but left the handshake for a replay: the
    /// next editor was answered by a server that would never hear from it.
    #[tokio::test]
    async fn a_server_whose_stdin_fails_is_restarted_not_replayed() {
        let proxy = proxy();
        let ready = proxy.session.root.join("stdin-closed");
        // Closes its stdin, and stays.
        proxy
            .adopt(fake_server(&format!("exec 0<&-; : > '{}'; exec sleep 30", ready.display())), "sh")
            .await;
        initialized_with(&proxy, &["file:///ws/src/a.zig"]).await;
        until("the server to close its stdin", async || ready.exists()).await;
        proxy.to_server(&did("textDocument/didOpen", "file:///ws/src/b.zig")).await;
        until("the replay to be dropped", async || proxy.state.lock().await.handshake.result.is_none()).await;
        proxy.close().await;
    }

    /// The stop signals went to the stored pid, which the exit watcher
    /// clears only after reaping the server: in between, the pid may have
    /// been given to another process, and a stop then killed that one.
    #[tokio::test]
    async fn a_pid_that_names_another_process_is_never_signalled() {
        // Both ways a server is stopped: a framing error, and close().
        for close in [false, true] {
            let proxy = proxy();
            proxy.adopt(fake_server("exec sleep 30"), "sleep").await;
            until("the watcher to hold the server", async || proxy.state.lock().await.child.is_none()).await;
            // No restart: the test is about the stop alone.
            proxy.state.lock().await.restarts = 1;
            // The server's pid, as the proxy holds it, now names another
            // process — what a reap and a reuse leave behind.
            let mut decoy = fake_server("exec sleep 30");
            proxy.state.lock().await.child_pid = decoy.id().map(|pid| pid as i32);
            if close {
                proxy.close().await;
            } else {
                proxy.kill_server(generation_of(&proxy).await).await;
            }
            until("the server to be reaped", async || proxy.state.lock().await.child_pid.is_none()).await;
            assert!(matches!(decoy.try_wait(), Ok(None)), "another process was signalled");
        }
    }

    #[tokio::test]
    async fn a_framing_error_stops_the_server_so_it_restarts() {
        let proxy = proxy();
        // A header no frame may carry, then alive and silent: nobody reads
        // its stdout again, so only a kill gets it out of the way.
        proxy
            .adopt(fake_server("printf 'Content-Length: 99999999999\\r\\n\\r\\n'; exec sleep 30"), "sh")
            .await;
        let pid = proxy.state.lock().await.child_pid.expect("pid");
        until("the restart", async || proxy.state.lock().await.restarts == 1).await;
        // SAFETY: signal 0 only checks that the pid exists; nothing is sent.
        assert_ne!(unsafe { libc::kill(pid, 0) }, 0, "the server is still alive");
        proxy.close().await;
    }
}
