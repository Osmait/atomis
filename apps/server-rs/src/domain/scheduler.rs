//! RunScheduler mirrored from RunScheduler.ts: debounced auto-runs, run
//! cancellation/supersession, and translation of runner events into wire
//! events gated on the run still being current.


use std::sync::Arc;

use tokio::sync::mpsc::UnboundedSender;
use tokio::sync::Mutex;
use tokio_util::sync::CancellationToken;
use tracing::Instrument;

use crate::protocol::{Language, RunState, ServerEvent};
use crate::languages::runtime::{self, RunnerEvent};
use crate::domain::session::Session;
use crate::util::{now_ms, random_uuid};

pub use crate::domain::outbox::Outbox;

/// How many runs may compile or execute at once, across every session:
/// `ATOMIS_MAX_CONCURRENT_RUNS`, unlimited when unset or `0`.
///
/// A hard ceiling for small plans, off by default because measuring it
/// argued against it: on 2 vCPUs with 8 people, one slot per CPU tripled
/// the median run (a 40 ms Python run queued behind 1-2 s Zig builds,
/// where the scheduler used to interleave them) and still did not beat
/// unlimited at the tail. What had pushed memory to the container's limit
/// under load was every new session rebuilding Go's standard library,
/// fixed by sharing its cache; unlimited now peaks under 1 GB with 16.
fn run_slots(raw: Option<&str>) -> usize {
    raw.and_then(|value| value.trim().parse::<usize>().ok())
        .filter(|slots| *slots > 0)
        .unwrap_or(tokio::sync::Semaphore::MAX_PERMITS)
}

static RUN_SLOTS: std::sync::LazyLock<tokio::sync::Semaphore> = std::sync::LazyLock::new(|| {
    tokio::sync::Semaphore::new(run_slots(
        std::env::var("ATOMIS_MAX_CONCURRENT_RUNS").ok().as_deref(),
    ))
});

/// One run at a time per project directory, across every session in it.
///
/// Every session of a persistent workspace has the workspace as its root,
/// and a run is not self-contained there: it clears `generated/` and
/// rebuilds into `target/`, `.zig-cache`, `zig-out`, the C PCH and Go's
/// `importcfg`. A scheduler only waits for its own superseded run, so two
/// tabs on one workspace with Auto Run used to build at once, one run's
/// reset deleting the sources the other had just instrumented.
///
/// A run holds its root from before its reset to the end of its program:
/// an interpreted program reads `generated/` for as long as it runs (Node
/// loads its entry after the runner reports Running, Python imports
/// lazily), so no earlier point is safe to let go at. A server or an
/// interactive program may run for an hour or wait on a person, so one of
/// those yields the root to any run that waits for it — the newest run in
/// a root wins, as it already does within one session — and its tab is
/// told why it stopped.
struct RootLock {
    run: Arc<Mutex<()>>,
    state: std::sync::Mutex<RootState>,
}

#[derive(Default)]
struct RootState {
    /// Runs waiting for the root.
    waiting: usize,
    /// Stops the run holding the root, when that one runs until stopped.
    yield_holder: Option<Box<dyn Fn() + Send + Sync>>,
}

impl RootLock {
    fn state(&self) -> std::sync::MutexGuard<'_, RootState> {
        self.state.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
    }

    /// Waits for the root, asking a long-running holder to yield it.
    /// `None` when `cancel` fires first — or had already fired: a run
    /// stopped before its task first ran must not stop another tab's
    /// server for a root it will never use.
    async fn acquire(self: &Arc<Self>, cancel: &CancellationToken) -> Option<RootHold> {
        struct Waiting<'a>(&'a RootLock);
        impl Drop for Waiting<'_> {
            fn drop(&mut self) {
                self.0.state().waiting -= 1;
            }
        }
        let waiting = {
            let mut state = self.state();
            if cancel.is_cancelled() {
                return None;
            }
            state.waiting += 1;
            if let Some(yield_holder) = state.yield_holder.take() {
                yield_holder();
            }
            Waiting(self)
        };
        let guard = tokio::select! {
            biased;
            () = cancel.cancelled() => return None,
            guard = Arc::clone(&self.run).lock_owned() => guard,
        };
        drop(waiting);
        Some(RootHold { lock: Arc::clone(self), _guard: guard })
    }
}

struct RootHold {
    lock: Arc<RootLock>,
    _guard: tokio::sync::OwnedMutexGuard<()>,
}

impl RootHold {
    /// For a run that lasts until stopped: `stop` ends it as soon as
    /// another run waits for the root — at once, if one already does.
    fn yield_when_wanted(&self, stop: Box<dyn Fn() + Send + Sync>) {
        let mut state = self.lock.state();
        if state.waiting > 0 {
            drop(state);
            stop();
        } else {
            state.yield_holder = Some(stop);
        }
    }
}

impl Drop for RootHold {
    fn drop(&mut self) {
        self.lock.state().yield_holder = None;
    }
}

/// Weak, so an entry lives only while a run holds or waits for it: the
/// unique root of every scratch session would otherwise stay here forever.
static ROOT_LOCKS: std::sync::LazyLock<
    std::sync::Mutex<std::collections::HashMap<std::path::PathBuf, std::sync::Weak<RootLock>>>,
> = std::sync::LazyLock::new(Default::default);

fn root_lock(root: &std::path::Path) -> Arc<RootLock> {
    let mut locks = ROOT_LOCKS
        .lock()
        .unwrap_or_else(std::sync::PoisonError::into_inner);
    if let Some(lock) = locks.get(root).and_then(std::sync::Weak::upgrade) {
        return lock;
    }
    locks.retain(|_, lock| lock.strong_count() > 0);
    let lock = Arc::new(RootLock {
        run: Arc::new(Mutex::new(())),
        state: std::sync::Mutex::new(RootState::default()),
    });
    locks.insert(root.to_path_buf(), Arc::downgrade(&lock));
    lock
}

/// What actually executes a run. Injected so the scheduler's gating —
/// supersession, cancellation, panic recovery — is testable without a
/// toolchain on the machine.
pub(crate) type RunnerFuture = std::pin::Pin<
    Box<dyn std::future::Future<Output = Option<runtime::RunnerOutcome>> + Send>,
>;
pub(crate) type Runner = Arc<
    dyn Fn(
            Language,
            Arc<Session>,
            crate::domain::session::Snapshot,
            crate::domain::session::SessionSettings,
            CancellationToken,
            UnboundedSender<RunnerEvent>,
        ) -> RunnerFuture
        + Send
        + Sync,
>;

/// How long a new run waits for the one it superseded to wind down. A
/// cancelled run's processes get SIGTERM, then SIGKILL 250 ms later; this
/// only bounds a runner that ignores its token.
const SUPERSEDED_GRACE: std::time::Duration = std::time::Duration::from_secs(3);

/// An interactive run waits on a person, not a program, so the per-run
/// timeout (at most 10 s) does not fit it; Stop ends one sooner.
pub const INTERACTIVE_TIMEOUT_MS: u64 = 5 * 60 * 1000;

/// A server's hard ceiling. It normally ends sooner: at the next edit, at
/// Stop, or after SERVER_IDLE_MS without a request.
pub const SERVER_TIMEOUT_MS: u64 = 60 * 60 * 1000;

/// A server nobody has called for this long is stopped: on a host billed
/// by the minute, a forgotten tab must not keep one running all day.
pub const SERVER_IDLE_MS: u64 = 15 * 60 * 1000;

type LiveSender = tokio::sync::mpsc::Sender<crate::exec::supervisor::LiveInput>;

/// Typed input queued for a program that has not read it yet. A message is
/// at most 64 KiB, so this bounds what one that never reads can pin.
const LIVE_INPUT_BACKLOG: usize = 64;

/// Whether a server last called at `last` (ms) has idled out by `now`.
fn server_idle(last: u64, now: u64) -> bool {
    now.saturating_sub(last) >= SERVER_IDLE_MS
}

struct Inner {
    /// The pending auto run, tagged so its own task can tell it is still
    /// the pending one.
    debounce: Option<(u64, tokio::task::JoinHandle<()>)>,
    debounce_seq: u64,
    cancel: Option<CancellationToken>,
    active_run: Option<String>,
    last_language: Language,
    /// Fires once the latest run's task has ended, however it ended.
    finished: Option<CancellationToken>,
    /// The interactive run's input, while it runs. Dropping it closes the
    /// program's stdin.
    live_input: Option<LiveSender>,
}

/// When a run was asked for.
#[derive(Clone, Copy)]
struct Asked {
    /// The Stop generation.
    stops: u64,
    /// Its number, when it came from `request_run`.
    request: Option<u64>,
}

pub struct RunScheduler {
    /// Bumped by every Stop (and by `close`): a run that was already on its
    /// way to starting when one arrived — waiting for the run it replaces,
    /// or for the start lock — sees the change and does not start.
    stops: std::sync::atomic::AtomicU64,
    /// Counts `request_run`: of those that wait only the last one starts.
    requests: std::sync::atomic::AtomicU64,
    /// Set once the socket that owns this scheduler is gone: nothing starts
    /// after that, whoever asks (an install that finished late, say).
    closed: std::sync::atomic::AtomicBool,
    session: Arc<Session>,
    outbox: Outbox,
    inner: Mutex<Inner>,
    runner: Runner,
    /// Held from cancelling the previous run to spawning the next, so two
    /// starts (a debounced auto run and a manual one) cannot interleave.
    start: Mutex<()>,
}

impl RunScheduler {
    pub fn new(session: Arc<Session>, outbox: Outbox) -> Arc<Self> {
        Self::with_runner(
            session,
            outbox,
            Arc::new(|language, session, snapshot, settings, cancel, events| {
                Box::pin(async move {
                    runtime::run_language(language, &session, &snapshot, &settings, cancel, events)
                        .await
                }) as RunnerFuture
            }),
        )
    }

    pub(crate) fn with_runner(session: Arc<Session>, outbox: Outbox, runner: Runner) -> Arc<Self> {
        let language = session.language;
        Arc::new(RunScheduler {
            stops: std::sync::atomic::AtomicU64::new(0),
            requests: std::sync::atomic::AtomicU64::new(0),
            closed: std::sync::atomic::AtomicBool::new(false),
            session,
            outbox,
            inner: Mutex::new(Inner {
                debounce: None,
                debounce_seq: 0,
                cancel: None,
                active_run: None,
                last_language: language,
                finished: None,
                live_input: None,
            }),
            runner,
            start: Mutex::new(()),
        })
    }

    fn send(&self, event: ServerEvent) {
        let _ = self.outbox.send(event);
    }

    pub async fn document_updated(self: &Arc<Self>, language: Option<Language>) {
        self.cancel_internal().await;
        let (version, debounce_ms, auto_run, target) = {
            let version = self.session.version().await;
            let settings = self.session.settings.lock().await;
            let inner = self.inner.lock().await;
            (
                version,
                settings.debounce_ms,
                settings.auto_run,
                language.unwrap_or(inner.last_language),
            )
        };
        if !auto_run {
            self.send(ServerEvent::RunStateEvent {
                document_version: version,
                run_id: None,
                state: RunState::Idle,
            });
            return;
        }
        self.send(ServerEvent::RunStateEvent {
            document_version: version,
            run_id: None,
            state: RunState::Debouncing,
        });
        let scheduler = Arc::clone(self);
        // Held across the spawn, so the task cannot look for its tag before
        // it is stored.
        let mut inner = self.inner.lock().await;
        inner.debounce_seq += 1;
        let tag = inner.debounce_seq;
        let handle = tokio::spawn(async move {
            tokio::time::sleep(std::time::Duration::from_millis(debounce_ms)).await;
            // From here on this task IS the run's start: it leaves the pending
            // slot first, or starting the run — which cancels whatever auto
            // run is pending — would abort the very task doing it, the moment
            // it waits for the superseded run.
            // The Stop generation is read where the slot is left: a Stop
            // bumps it under this same lock, so it either took the slot
            // (and this task returns) or comes after, and the run is refused.
            let stops = {
                let mut inner = scheduler.inner.lock().await;
                if inner.debounce.as_ref().map(|(pending, _)| *pending) != Some(tag) {
                    return;
                }
                inner.debounce = None;
                scheduler.stops.load(std::sync::atomic::Ordering::SeqCst)
            };
            scheduler.start_run(version, Some(target), false, Asked { stops, request: None }).await;
        });
        inner.debounce = Some((tag, handle));
    }

    pub async fn run(self: &Arc<Self>, version: u64, language: Option<Language>) {
        let stops = self.stops.load(std::sync::atomic::Ordering::SeqCst);
        self.start_run(version, language, false, Asked { stops, request: None }).await;
    }

    /// `run`, without waiting until it starts: it waits for the run before
    /// it to end, for up to [`SUPERSEDED_GRACE`]. A Stop or an edit that
    /// comes meanwhile takes it back, and so does the next one asked for.
    pub fn request_run(self: &Arc<Self>, version: u64, language: Option<Language>) {
        use std::sync::atomic::Ordering::SeqCst;
        // Both read here: what comes after this call is after this request.
        let stops = self.stops.load(SeqCst);
        let request = self.requests.fetch_add(1, SeqCst) + 1;
        let scheduler = Arc::clone(self);
        let asked = Asked { stops, request: Some(request) };
        tokio::spawn(async move { scheduler.start_run(version, language, false, asked).await });
    }

    /// A run whose program reads what the user types (`write_stdin`)
    /// instead of the Input text, with time to wait for it.
    pub async fn run_interactive(self: &Arc<Self>, version: u64, language: Option<Language>) {
        let stops = self.stops.load(std::sync::atomic::Ordering::SeqCst);
        self.start_run(version, language, true, Asked { stops, request: None }).await;
    }

    /// Stops a server nobody calls: once SERVER_IDLE_MS pass without a
    /// request through the proxy (counted from its start), the run is
    /// cancelled as if Stop were pressed, and the client is told why.
    fn watch_idle_server(
        self: &Arc<Self>,
        run_id: String,
        version: u64,
        cancelled: CancellationToken,
        finished: CancellationToken,
    ) {
        let scheduler = Arc::clone(self);
        let started = crate::util::now_ms();
        tokio::spawn(async move {
            loop {
                tokio::select! {
                    _ = cancelled.cancelled() => return,
                    _ = finished.cancelled() => return,
                    _ = tokio::time::sleep(std::time::Duration::from_secs(60)) => {}
                }
                let last = scheduler.session.last_http_ms.load(std::sync::atomic::Ordering::Relaxed).max(started);
                if !server_idle(last, crate::util::now_ms()) {
                    continue;
                }
                let ours = scheduler.inner.lock().await.active_run.as_deref() == Some(run_id.as_str());
                if ours {
                    scheduler.cancel_internal().await;
                    scheduler.send(ServerEvent::RunStateEvent {
                        document_version: version,
                        run_id: None,
                        state: RunState::Cancelled,
                    });
                    scheduler.send(ServerEvent::ServerError {
                        recoverable: true,
                        message: format!(
                            "The server stopped after {} minutes without a request — Run starts it again",
                            SERVER_IDLE_MS / 60_000
                        ),
                        details: None,
                    });
                }
                return;
            }
        });
    }

    /// Hands typed input to the interactive run's program.
    pub async fn write_stdin(&self, input: crate::exec::supervisor::LiveInput) -> Result<(), String> {
        use tokio::sync::mpsc::error::TrySendError;
        let mut inner = self.inner.lock().await;
        let eof = input == crate::exec::supervisor::LiveInput::Eof;
        let sent = match inner.live_input.as_ref() {
            None => Err("No program is waiting for input"),
            Some(sender) => match sender.try_send(input) {
                Ok(()) => Ok(()),
                // Dropping the sender below closes the pipe once the
                // queue drains: the same end of file.
                Err(TrySendError::Full(_)) if eof => Ok(()),
                Err(TrySendError::Full(_)) => Err("The program is not reading its input: the input buffer is full"),
                Err(TrySendError::Closed(_)) => Err("No program is waiting for input"),
            },
        };
        if eof {
            inner.live_input = None;
        }
        sent.map_err(str::to_string)
    }

    /// Whether a run asked for then may still start.
    fn may_start(&self, asked: Asked) -> bool {
        use std::sync::atomic::Ordering::SeqCst;
        !self.closed.load(SeqCst)
            && self.stops.load(SeqCst) == asked.stops
            && asked.request.is_none_or(|request| self.requests.load(SeqCst) == request)
    }

    async fn start_run(self: &Arc<Self>, version: u64, language: Option<Language>, interactive: bool, asked: Asked) {
        let _start = self.start.lock().await;
        if !self.may_start(asked) {
            return;
        }
        let snapshot = self.session.current().await;
        if snapshot.version != version {
            return;
        }
        let target = {
            let inner = self.inner.lock().await;
            language.unwrap_or(inner.last_language)
        };
        if !self
            .session
            .support
            .get(&target)
            .is_some_and(|support| support.present)
        {
            self.send(ServerEvent::ServerError {
                recoverable: true,
                message: format!("No runner available for {}", target.as_str()),
                details: None,
            });
            return;
        }
        self.cancel_internal().await;
        // Cancelling only asks. The superseded run may still be winding down
        // — its processes dying, its runner short of its next check — and it
        // shares generated/ with this one: started alongside it, this run had
        // its freshly written sources deleted by the old run's reset.
        // Cloned, not taken: a close() meanwhile must still find the run
        // it has to wait for.
        let previous = self.inner.lock().await.finished.clone();
        if let Some(previous) = previous {
            if tokio::time::timeout(SUPERSEDED_GRACE, previous.cancelled())
                .await
                .is_err()
            {
                tracing::warn!("a superseded run outlived its grace; starting anyway");
            }
            // The wait may have outlasted the edit this run was for, or a
            // Stop may have arrived while nothing was registered to cancel.
            if self.session.version().await != version || !self.may_start(asked) {
                return;
            }
        }
        let run_id = random_uuid();
        let token = CancellationToken::new();
        let finished = CancellationToken::new();
        // Every run sets the slot, so a receiver left by an interactive run
        // cancelled before its program started cannot reach a later one.
        let (live_sender, live_receiver) = if interactive {
            let (sender, receiver) = tokio::sync::mpsc::channel(LIVE_INPUT_BACKLOG);
            (Some(sender), Some(receiver))
        } else {
            (None, None)
        };
        *self.session.live_stdin.lock().await = live_receiver;
        {
            let mut inner = self.inner.lock().await;
            // Checked where the token is registered: a Stop bumps the count
            // before it takes this lock, so it either is seen here or finds
            // the token to cancel — never neither.
            if !self.may_start(asked) {
                return;
            }
            inner.last_language = target;
            inner.cancel = Some(token.clone());
            inner.active_run = Some(run_id.clone());
            inner.finished = Some(finished.clone());
            inner.live_input = live_sender;
        }
        if interactive {
            self.send(ServerEvent::StdinOpen {
                document_version: version,
                run_id: run_id.clone(),
            });
        }

        let scheduler = Arc::clone(self);
        let session = Arc::clone(&self.session);
        let mut settings = session.settings.lock().await.clone();
        settings.interactive = interactive;
        // A server runs until stopped and an interactive program waits on a
        // person: either yields its root to a run that wants it.
        let long_running = interactive || settings.serve;
        if settings.serve {
            self.watch_idle_server(run_id.clone(), version, token.clone(), finished.clone());
        }
        let watchdog_run = run_id.clone();
        // The run's row in an ATOMIS_TRACE timeline; everything below lands
        // on it, the phases included.
        let run_span = tracing::info_span!(
            "run",
            run = %run_id.get(..8).unwrap_or(&run_id),
            language = target.as_str(),
            version,
        );
        let run_task = tokio::spawn(async move {
            let phase_parent = tracing::Span::current();
            let (events_tx, mut events_rx) = tokio::sync::mpsc::unbounded_channel::<RunnerEvent>();
            let forward_scheduler = Arc::clone(&scheduler);
            let forward_session = Arc::clone(&session);
            let forward_run = run_id.clone();
            let forward_token = token.clone();
            let forwarder = tokio::spawn(async move {
                // One span per state the runner reports, each closed by the
                // next: the phases, as the runner itself sees them.
                let mut phase: Option<tracing::Span> = None;
                while let Some(event) = events_rx.recv().await {
                    if let RunnerEvent::State(state) = &event {
                        phase = Some(tracing::info_span!(parent: &phase_parent, "phase", label = ?state));
                    }
                    let current = {
                        let inner = forward_scheduler.inner.lock().await;
                        !forward_token.is_cancelled()
                            && inner.active_run.as_deref() == Some(forward_run.as_str())
                    } && forward_session.version().await == version;
                    if !current {
                        continue;
                    }
                    forward_scheduler.send(translate(
                        event,
                        version,
                        &forward_run,
                        &forward_session.id,
                    ));
                }
                drop(phase);
            });

            let started = std::time::Instant::now();
            // Waiting for a slot is part of the wait the person sees, so it
            // stays inside the measured run; a run superseded while queued
            // leaves the queue without ever starting.
            let queued = crate::metrics::METRICS.run_queued();
            // The root first: a run waiting for another session's build
            // must not sit on one of the global slots meanwhile. Either
            // wait ends at Stop or a superseding edit.
            let root = root_lock(&session.root);
            let slot = async {
                let root = root.acquire(&token).await?;
                tokio::select! {
                    slot = RUN_SLOTS.acquire() => slot.ok().map(|slot| (root, slot)),
                    () = token.cancelled() => None,
                }
            }
            .instrument(tracing::info_span!("queued"))
            .await;
            drop(queued);
            let in_flight = slot.as_ref().map(|_| crate::metrics::METRICS.run_started());
            let outcome = match slot {
                Some((root, _slot)) => {
                    if long_running {
                        let scheduler = Arc::downgrade(&scheduler);
                        let run_id = run_id.clone();
                        root.yield_when_wanted(Box::new(move || {
                            let scheduler = scheduler.clone();
                            let run_id = run_id.clone();
                            tokio::spawn(async move {
                                if let Some(scheduler) = scheduler.upgrade() {
                                    scheduler.yield_root(&run_id, version).await;
                                }
                            });
                        }));
                    }
                    let outcome = (scheduler.runner)(
                        target,
                        Arc::clone(&session),
                        snapshot,
                        settings,
                        token.clone(),
                        events_tx.clone(),
                    )
                    .instrument(tracing::info_span!("runner"))
                    .await;
                    drop(root);
                    outcome
                }
                None => None,
            };
            drop(events_tx);
            let _ = forwarder.instrument(tracing::info_span!("drain events")).await;
            drop(in_flight);
            // Counted whether or not anyone is still waiting for it: a
            // superseded run cost the same CPU as one that was shown.
            if let Some(outcome) = &outcome {
                crate::metrics::METRICS.run_finished(
                    target,
                    outcome.terminal_state,
                    started.elapsed().as_secs_f64(),
                    &outcome.result,
                );
            }

            let current = {
                let inner = scheduler.inner.lock().await;
                !token.is_cancelled() && inner.active_run.as_deref() == Some(run_id.as_str())
            } && session.version().await == version;
            if let Some(outcome) = outcome {
                if current {
                    scheduler.send(ServerEvent::RunStateEvent {
                        document_version: version,
                        run_id: Some(run_id.clone()),
                        state: outcome.terminal_state.as_run_state(),
                    });
                    scheduler.send(ServerEvent::RunFinished {
                        document_version: version,
                        run_id: run_id.clone(),
                        result: outcome.result,
                    });
                }
            } else if current {
                scheduler.send(ServerEvent::ServerError {
                    recoverable: true,
                    message: format!("No runner available for {}", target.as_str()),
                    details: None,
                });
            }
            let mut inner = scheduler.inner.lock().await;
            if inner.active_run.as_deref() == Some(run_id.as_str()) {
                inner.active_run = None;
                inner.cancel = None;
                inner.live_input = None;
            }
        }.instrument(run_span));

        // A panic anywhere in the runner unwinds past every cleanup above:
        // the slot stays taken and the UI stays on Compiling forever. The
        // watchdog is outside the blast radius.
        let watchdog = Arc::clone(self);
        tokio::spawn(async move {
            let ended = run_task.await;
            finished.cancel();
            if ended.is_err() {
                let mut inner = watchdog.inner.lock().await;
                let ours = inner.active_run.as_deref() == Some(watchdog_run.as_str());
                if ours {
                    inner.active_run = None;
                    inner.cancel = None;
                }
                drop(inner);
                if ours {
                    watchdog.send(ServerEvent::RunStateEvent {
                        document_version: version,
                        run_id: Some(watchdog_run.clone()),
                        state: RunState::Idle,
                    });
                    watchdog.send(ServerEvent::ServerError {
                        recoverable: true,
                        message: "The run crashed inside the server and was reset".to_string(),
                        details: None,
                    });
                }
            }
        });
    }

    /// Stops a long-running run because another run in its root wants the
    /// root, and tells its tab why: nothing else would, since a cancelled
    /// run says nothing when it ends.
    async fn yield_root(&self, run_id: &str, version: u64) {
        {
            let mut inner = self.inner.lock().await;
            if inner.active_run.as_deref() != Some(run_id) {
                return;
            }
            if let Some(token) = inner.cancel.take() {
                token.cancel();
            }
            inner.active_run = None;
            inner.live_input = None;
        }
        self.send(ServerEvent::RunStateEvent {
            document_version: version,
            run_id: None,
            state: RunState::Cancelled,
        });
        self.send(ServerEvent::ServerError {
            recoverable: true,
            message: "Stopped: another tab on this workspace started a run — Run starts it again".to_string(),
            details: None,
        });
    }

    async fn cancel_internal(&self) {
        let mut inner = self.inner.lock().await;
        Self::cancel_locked(&mut inner);
    }

    fn cancel_locked(inner: &mut Inner) {
        if let Some((_, handle)) = inner.debounce.take() {
            handle.abort();
        }
        if let Some(token) = inner.cancel.take() {
            token.cancel();
        }
        inner.active_run = None;
        inner.live_input = None;
    }

    pub async fn cancel(&self) {
        self.stop().await;
    }

    /// Stops everything and waits for the last run to wind down, so the
    /// next connection to the session never starts beside it — a server
    /// slow to take its SIGTERM would still hold the port its replacement
    /// binds. Bounded like the wait for a superseded run.
    pub async fn close(&self) {
        self.closed.store(true, std::sync::atomic::Ordering::SeqCst);
        self.stop().await;
        let finished = self.inner.lock().await.finished.clone();
        if let Some(finished) = finished {
            if tokio::time::timeout(SUPERSEDED_GRACE, finished.cancelled()).await.is_err() {
                tracing::warn!("a run outlived its socket's grace; closing anyway");
            }
        }
    }

    /// A new Stop generation, bumped under the lock a debounced run leaves
    /// its slot under (see `schedule`), and everything pending cancelled.
    async fn stop(&self) {
        // One critical section: a debounced run leaving its slot between
        // the bump and the cancel would read the new generation and start.
        let mut inner = self.inner.lock().await;
        self.stops.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        Self::cancel_locked(&mut inner);
    }
}

fn translate(event: RunnerEvent, version: u64, run_id: &str, session_id: &str) -> ServerEvent {
    match event {
        RunnerEvent::State(state) => ServerEvent::RunStateEvent {
            document_version: version,
            run_id: Some(run_id.to_string()),
            state,
        },
        RunnerEvent::Catalog(probes) => ServerEvent::ProbeCatalog {
            document_version: version,
            probes,
        },
        RunnerEvent::TestCatalog(tests) => ServerEvent::TestCatalog {
            document_version: version,
            tests,
        },
        RunnerEvent::TestResult {
            test_id,
            name,
            status,
            duration_ms,
            message,
        } => ServerEvent::TestResult {
            document_version: version,
            run_id: run_id.to_string(),
            test_id,
            name,
            status,
            duration_ms,
            message,
        },
        RunnerEvent::TestSummary {
            passed,
            failed,
            skipped,
            leaked,
            duration_ms,
        } => ServerEvent::TestSummary {
            document_version: version,
            run_id: run_id.to_string(),
            passed,
            failed,
            skipped,
            leaked,
            duration_ms,
        },
        RunnerEvent::Output {
            stream,
            chunk,
            category,
            source_location,
        } => ServerEvent::Output {
            document_version: version,
            run_id: run_id.to_string(),
            stream,
            category,
            chunk,
            source_location,
        },
        RunnerEvent::Diagnostic { owner, diagnostics } => ServerEvent::Diagnostics {
            document_version: version,
            owner,
            diagnostics,
        },
        RunnerEvent::Probe { raw, path, count } => ServerEvent::ProbeValue {
            protocol_version: 1,
            kind: "probe_value",
            session_id: session_id.to_string(),
            run_id: run_id.to_string(),
            document_version: version,
            probe_id: raw.probe_id,
            path,
            name: raw.name,
            line: raw.line,
            column: raw.column,
            type_name: raw.type_name,
            preview: raw.preview,
            truncated: raw.truncated,
            sequence: raw.sequence,
            timestamp: now_ms(),
            count,
            bits: raw.bits,
            size_bytes: raw.size_bytes,
            align_bytes: raw.align_bytes,
            fields: raw.fields,
        },
    }
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;
    use crate::domain::session::{LanguageSupport, SessionSettings, Snapshot};
    use crate::protocol::ProjectFile;
    use std::collections::HashMap;
    use std::sync::atomic::{AtomicUsize, Ordering};

    /// A root of its own: runs in one root wait for each other, and tests
    /// sharing one would wait on each other's runners.
    fn test_session(settings: SessionSettings) -> Arc<Session> {
        test_session_in(
            settings,
            std::env::temp_dir().join(format!("atomis-sched-test-{}", crate::util::random_hex(8))),
        )
    }

    pub(crate) fn test_session_in(settings: SessionSettings, root: std::path::PathBuf) -> Arc<Session> {
        test_session_for(Language::Zig, settings, root)
    }

    pub(crate) fn test_session_for(language: Language, settings: SessionSettings, root: std::path::PathBuf) -> Arc<Session> {
        let mut support = HashMap::new();
        support.insert(
            language,
            LanguageSupport {
                present: true,
                run: true,
                lsp: false,
            },
        );
        Arc::new(Session {
            id: "test-session".into(),
            token: "t".into(),
            language,
            entry_path: "main.zig".into(),
            root: root.clone(),
            source_root: root.join("src"),
            document_uri: "file:///x/main.zig".into(),
            snapshot: Mutex::new(Snapshot {
                version: 1,
                uri: "file:///x/main.zig".into(),
                source: String::new(),
                files: vec![ProjectFile {
                    path: "main.zig".into(),
                    uri: "file:///x/main.zig".into(),
                    source: String::new(),
                }],
                updated_at: 0,
            }),
            settings: Mutex::new(settings),
            probes: Mutex::new(Vec::new()),
            support,
            runtime_connected: std::sync::atomic::AtomicBool::new(false),
            runtime_seat: crate::domain::session::RuntimeSeat::default(),
            attach_generation: std::sync::atomic::AtomicU64::new(0),
            catalog_revision: std::sync::atomic::AtomicU64::new(u64::MAX),
            lsp_sockets: std::sync::atomic::AtomicUsize::new(0),
            created_ms: 0,
            // The one of a real session: on Linux what it leaves out fails.
            sandbox_policy: std::sync::Arc::new(crate::exec::sandbox::policy_for(
                &root,
                &crate::languages::packs::project_root(),
                std::env::var_os("HOME").map(std::path::PathBuf::from).as_deref(),
            )),
            workspace_id: None,
            input: tokio::sync::Mutex::new(Arc::from("")),
            live_stdin: tokio::sync::Mutex::new(None),
            http_port: 20_000,
            last_http_ms: std::sync::atomic::AtomicU64::new(0),
            pending_dependencies: std::sync::Mutex::new(Vec::new()),
            closed: std::sync::atomic::AtomicBool::new(false),
        })
    }

    fn counting_runner(runs: Arc<AtomicUsize>) -> Runner {
        Arc::new(move |_, _, _, _, _, _| {
            runs.fetch_add(1, Ordering::SeqCst);
            Box::pin(async { None }) as RunnerFuture
        })
    }

    #[tokio::test]
    async fn a_cancelled_run_finishing_late_says_nothing() {
        let session = test_session(SessionSettings::default());
        let (tx, mut rx) = crate::domain::outbox::channel();
        let gate = Arc::new(tokio::sync::Notify::new());
        let release = Arc::clone(&gate);
        let runner: Runner = Arc::new(move |_, _, _, _, _, _| {
            let release = Arc::clone(&release);
            Box::pin(async move {
                release.notified().await;
                None
            }) as RunnerFuture
        });
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run(1, Some(Language::Zig)).await;
        while rx.try_recv().is_ok() {} // the run's own state events
        scheduler.cancel().await;
        gate.notify_waiters();
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        // The dead run finished after supersession: it must say nothing —
        // no RunFinished, no "no runner" error over the current state.
        let mut leaked = 0;
        while let Ok(event) = rx.try_recv() {
            if matches!(
                event,
                ServerEvent::RunFinished { .. } | ServerEvent::ServerError { .. }
            ) {
                leaked += 1;
            }
        }
        assert_eq!(leaked, 0, "a superseded run must stay silent");
    }

    #[tokio::test]
    async fn a_new_run_starts_only_after_the_superseded_one_has_wound_down() {
        // Run 1 takes a while to let go once cancelled, as a runner past its
        // last check does; run 2 must not start under it — they share
        // generated/, and the old run's cleanup would delete the new run's
        // sources.
        let session = test_session(SessionSettings::default());
        let (tx, _rx) = crate::domain::outbox::channel();
        let log = Arc::new(std::sync::Mutex::new(Vec::<&'static str>::new()));
        let calls = Arc::new(AtomicUsize::new(0));
        let runner: Runner = {
            let log = Arc::clone(&log);
            Arc::new(move |_, _, _, _, cancel: CancellationToken, _| {
                let log = Arc::clone(&log);
                let first = calls.fetch_add(1, Ordering::SeqCst) == 0;
                Box::pin(async move {
                    if first {
                        cancel.cancelled().await;
                        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
                        log.lock().unwrap().push("first ended");
                    } else {
                        log.lock().unwrap().push("second started");
                    }
                    None
                }) as RunnerFuture
            })
        };
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run(1, Some(Language::Zig)).await;
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        scheduler.run(1, Some(Language::Zig)).await;
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(*log.lock().unwrap(), ["first ended", "second started"]);
    }

    #[tokio::test]
    async fn an_interactive_run_reads_what_is_typed_and_has_time_for_it() {
        use crate::exec::supervisor::{LiveInput, Stdin};
        let session = test_session(SessionSettings::default());
        let (tx, _rx) = crate::domain::outbox::channel();
        let (seen_tx, mut seen) = tokio::sync::mpsc::unbounded_channel::<(u64, Vec<u8>)>();
        let runner: Runner = Arc::new(move |_, session: Arc<Session>, _, settings: SessionSettings, _, _| {
            let seen_tx = seen_tx.clone();
            Box::pin(async move {
                if let Stdin::Live(mut input) = session.stdin().await {
                    while let Some(LiveInput::Data(bytes)) = input.recv().await {
                        let _ = seen_tx.send((settings.program_timeout_ms(), bytes));
                    }
                }
                None
            }) as RunnerFuture
        });
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        assert!(
            scheduler.write_stdin(LiveInput::Data(b"early".to_vec())).await.is_err(),
            "nothing is waiting before the run"
        );
        scheduler.run_interactive(1, Some(Language::Zig)).await;
        scheduler.write_stdin(LiveInput::Data(b"42\n".to_vec())).await.unwrap();
        let (timeout, bytes) = tokio::time::timeout(std::time::Duration::from_secs(2), seen.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(bytes, b"42\n");
        assert_eq!(timeout, INTERACTIVE_TIMEOUT_MS);
        scheduler.write_stdin(LiveInput::Eof).await.unwrap();
        assert!(
            scheduler.write_stdin(LiveInput::Data(b"late".to_vec())).await.is_err(),
            "after EOF there is nothing to write to"
        );
    }

    /// A program that never reads its stdin: pre-fix every message typed
    /// at it queued in memory for as long as it ran, up to five minutes.
    #[tokio::test]
    async fn typed_input_a_program_never_reads_is_bounded() {
        use crate::exec::supervisor::LiveInput;
        let session = test_session(SessionSettings::default());
        let (tx, _rx) = crate::domain::outbox::channel();
        // Runs until the test ends, and never takes its input.
        let runner: Runner = Arc::new(|_, _, _, _, _, _| Box::pin(std::future::pending()) as RunnerFuture);
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run_interactive(1, Some(Language::Zig)).await;
        for _ in 0..LIVE_INPUT_BACKLOG {
            scheduler.write_stdin(LiveInput::Data(b"x\n".to_vec())).await.unwrap();
        }
        let refused = scheduler.write_stdin(LiveInput::Data(b"one too many\n".to_vec())).await;
        assert!(refused.is_err_and(|error| error.contains("buffer is full")));
        // End of file still ends it: the queue closes behind what it holds.
        scheduler.write_stdin(LiveInput::Eof).await.unwrap();
        assert!(scheduler.write_stdin(LiveInput::Data(b"late".to_vec())).await.is_err());
    }

    #[tokio::test]
    async fn a_plain_run_never_inherits_an_interactive_runs_input() {
        use crate::exec::supervisor::Stdin;
        let session = test_session(SessionSettings::default());
        let (tx, _rx) = crate::domain::outbox::channel();
        let (kinds_tx, mut kinds) = tokio::sync::mpsc::unbounded_channel::<&'static str>();
        let calls = Arc::new(AtomicUsize::new(0));
        let started = Arc::new(tokio::sync::Notify::new());
        let first_started = Arc::clone(&started);
        let runner: Runner = Arc::new(move |_, session: Arc<Session>, _, _, cancel: CancellationToken, _| {
            let kinds_tx = kinds_tx.clone();
            let first_started = Arc::clone(&first_started);
            let first = calls.fetch_add(1, Ordering::SeqCst) == 0;
            Box::pin(async move {
                if first {
                    first_started.notify_one();
                    // Cancelled before its program started: the receiver
                    // is still in the session.
                    cancel.cancelled().await;
                    return None;
                }
                let kind = match session.stdin().await {
                    Stdin::Live(_) => "live",
                    Stdin::Text(_) => "text",
                    Stdin::Null => "null",
                };
                let _ = kinds_tx.send(kind);
                None
            }) as RunnerFuture
        });
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run_interactive(1, Some(Language::Zig)).await;
        started.notified().await;
        scheduler.run(1, Some(Language::Zig)).await;
        let kind = tokio::time::timeout(std::time::Duration::from_secs(2), kinds.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(kind, "null");
    }

    #[test]
    fn a_server_idles_out_only_after_the_full_window() {
        let start = 1_000_000;
        assert!(!server_idle(start, start + SERVER_IDLE_MS - 1));
        assert!(server_idle(start, start + SERVER_IDLE_MS));
        // A clock that steps back never reads as idle.
        assert!(!server_idle(start, start - 5));
    }

    #[tokio::test]
    async fn a_panicking_runner_frees_the_slot_and_tells_the_client() {
        let session = test_session(SessionSettings::default());
        let (tx, mut rx) = crate::domain::outbox::channel();
        let runner: Runner = Arc::new(|_, _, _, _, _, _| {
            Box::pin(async {
                panic!("runner exploded");
                #[expect(unreachable_code, reason = "the value only gives the future its output type")]
                None
            }) as RunnerFuture
        });
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run(1, Some(Language::Zig)).await;

        let mut saw_error = false;
        let mut saw_idle = false;
        for _ in 0..100 {
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            while let Ok(event) = rx.try_recv() {
                match event {
                    ServerEvent::ServerError { .. } => saw_error = true,
                    ServerEvent::RunStateEvent {
                        state: RunState::Idle,
                        ..
                    } => saw_idle = true,
                    _ => {}
                }
            }
            if saw_error && saw_idle {
                break;
            }
        }
        assert!(saw_error, "the client must hear that the run died");
        assert!(saw_idle, "the spinner must be released");
        assert!(
            scheduler.inner.lock().await.active_run.is_none(),
            "the slot must be free for the next run"
        );
    }

    #[test]
    fn runs_are_unlimited_unless_a_ceiling_is_configured() {
        let unlimited = tokio::sync::Semaphore::MAX_PERMITS;
        assert_eq!(run_slots(None), unlimited);
        assert_eq!(run_slots(Some(" 4 ")), 4);
        // Zero would queue every run forever; it means "no ceiling".
        assert_eq!(run_slots(Some("0")), unlimited);
        assert_eq!(run_slots(Some("many")), unlimited);
    }

    #[tokio::test]
    async fn a_burst_of_edits_runs_once_after_the_debounce() {
        let settings = SessionSettings {
            debounce_ms: 30,
            ..SessionSettings::default()
        };
        let session = test_session(settings);
        let (tx, _rx) = crate::domain::outbox::channel();
        let runs = Arc::new(AtomicUsize::new(0));
        let scheduler =
            RunScheduler::with_runner(session, tx, counting_runner(Arc::clone(&runs)));
        for _ in 0..3 {
            scheduler.document_updated(None).await;
        }
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        assert_eq!(runs.load(Ordering::SeqCst), 1, "one run per burst");
    }

    #[tokio::test]
    async fn an_auto_run_starts_even_when_the_run_it_supersedes_is_slow_to_go() {
        // The debounced run's own task starts it, and starting cancels the
        // pending auto run: that must not be the task itself, or it dies
        // while waiting for the old run and nothing ever runs.
        let settings = SessionSettings {
            debounce_ms: 30,
            ..SessionSettings::default()
        };
        let session = test_session(settings);
        let (tx, _rx) = crate::domain::outbox::channel();
        let calls = Arc::new(AtomicUsize::new(0));
        let started = Arc::new(tokio::sync::Notify::new());
        let runner: Runner = {
            let calls = Arc::clone(&calls);
            let started = Arc::clone(&started);
            Arc::new(move |_, _, _, _, cancel: CancellationToken, _| {
                let first = calls.fetch_add(1, Ordering::SeqCst) == 0;
                let started = Arc::clone(&started);
                Box::pin(async move {
                    if first {
                        started.notify_one();
                        cancel.cancelled().await;
                        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
                    }
                    None
                }) as RunnerFuture
            })
        };
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run(1, Some(Language::Zig)).await;
        started.notified().await;
        scheduler.document_updated(None).await;
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        assert_eq!(calls.load(Ordering::SeqCst), 2, "the auto run must start");
    }

    /// Stop while the debounced run waits for the one it replaces: nothing
    /// is registered to cancel yet, so the Stop must still win once the
    /// wait ends. Likewise nothing starts after the socket closed.
    #[tokio::test]
    async fn a_stop_during_the_superseded_wait_and_a_close_both_win() {
        let settings = SessionSettings {
            debounce_ms: 30,
            ..SessionSettings::default()
        };
        let session = test_session(settings);
        let (tx, _rx) = crate::domain::outbox::channel();
        let calls = Arc::new(AtomicUsize::new(0));
        let started = Arc::new(tokio::sync::Notify::new());
        let runner: Runner = {
            let calls = Arc::clone(&calls);
            let started = Arc::clone(&started);
            Arc::new(move |_, _, _, _, cancel: CancellationToken, _| {
                let first = calls.fetch_add(1, Ordering::SeqCst) == 0;
                let started = Arc::clone(&started);
                Box::pin(async move {
                    if first {
                        started.notify_one();
                        cancel.cancelled().await;
                        tokio::time::sleep(std::time::Duration::from_millis(300)).await;
                    }
                    None
                }) as RunnerFuture
            })
        };
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run(1, Some(Language::Zig)).await;
        started.notified().await;
        scheduler.document_updated(None).await;
        // The debounce has fired and its run waits for the first to go.
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        scheduler.cancel().await;
        tokio::time::sleep(std::time::Duration::from_millis(500)).await;
        assert_eq!(calls.load(Ordering::SeqCst), 1, "Stop must keep the auto run from starting");

        scheduler.close().await;
        scheduler.run(1, Some(Language::Zig)).await;
        tokio::time::sleep(std::time::Duration::from_millis(50)).await;
        assert_eq!(calls.load(Ordering::SeqCst), 1, "nothing starts once closed");
    }

    fn shared_root() -> std::path::PathBuf {
        std::env::temp_dir().join(format!("atomis-shared-root-{}", crate::util::random_hex(8)))
    }

    /// Runs `hold` until cancelled, logging when it starts and ends; with
    /// `server`, it reports its program running first, as a runner does.
    fn holding_runner(log: Arc<std::sync::Mutex<Vec<String>>>, name: &'static str, server: bool) -> Runner {
        Arc::new(move |_, _, _, _, cancel: CancellationToken, events: UnboundedSender<RunnerEvent>| {
            let log = Arc::clone(&log);
            Box::pin(async move {
                log.lock().unwrap().push(format!("{name} started"));
                if server {
                    let _ = events.send(RunnerEvent::State(RunState::Running));
                }
                cancel.cancelled().await;
                log.lock().unwrap().push(format!("{name} ended"));
                None
            }) as RunnerFuture
        })
    }

    /// A run's output into a socket that reads nothing: pre-fix all of it
    /// queued, run after run. Past the connection's budget it is dropped
    /// with a notice, the run is never held up, and its end still arrives.
    #[tokio::test]
    async fn output_for_a_socket_that_is_behind_is_bounded() {
        const LIMIT: usize = 1024 * 1024;
        let session = test_session(SessionSettings::default());
        let (tx, mut rx) = crate::domain::outbox::channel_with_limit(LIMIT);
        let done = Arc::new(AtomicUsize::new(0));
        let finished = Arc::clone(&done);
        let runner: Runner = Arc::new(move |_, _, _, _, _, events: UnboundedSender<RunnerEvent>| {
            let finished = Arc::clone(&finished);
            Box::pin(async move {
                for _ in 0..4096 {
                    let _ = events.send(RunnerEvent::Output {
                        stream: crate::protocol::Stream::Stdout,
                        chunk: "x".repeat(1024),
                        category: crate::protocol::OutputCategory::Program,
                        source_location: None,
                    });
                }
                finished.store(1, Ordering::SeqCst);
                None
            }) as RunnerFuture
        });
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run(1, Some(Language::Zig)).await;
        // Nothing read until the run is over, as from a socket far behind.
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while done.load(Ordering::SeqCst) == 0 || scheduler.inner.lock().await.active_run.is_some() {
            assert!(tokio::time::Instant::now() < deadline, "the run was held up");
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
        let (mut output, mut notices) = (0, 0);
        loop {
            let event = tokio::time::timeout(std::time::Duration::from_secs(5), rx.recv())
                .await
                .expect("the run's end arrives")
                .expect("an event");
            match event {
                ServerEvent::Output { chunk, .. } => output += chunk.len(),
                ServerEvent::ServerError { message, .. } if message.starts_with("No runner") => break,
                ServerEvent::ServerError { message, .. } if message.contains("fell behind") => notices += 1,
                _ => {}
            }
        }
        assert!(output <= LIMIT, "{output} bytes of output queued for a socket that read none");
        assert!(output > 0, "output within the budget is kept");
        assert_eq!(notices, 1, "the gap is announced once");
    }

    async fn until(what: &str, condition: impl Fn() -> bool) {
        let deadline = tokio::time::Instant::now() + std::time::Duration::from_secs(5);
        while !condition() {
            assert!(tokio::time::Instant::now() < deadline, "timed out waiting until {what}");
            tokio::time::sleep(std::time::Duration::from_millis(10)).await;
        }
    }

    /// Two tabs on one workspace: each session has its own scheduler, so
    /// only the root can keep one run's reset of generated/ from deleting
    /// what the other has just instrumented.
    #[tokio::test]
    async fn sessions_sharing_a_root_never_run_at_once() {
        let root = shared_root();
        let log = Arc::new(std::sync::Mutex::new(Vec::new()));
        let (tx, _rx) = crate::domain::outbox::channel();
        let first = RunScheduler::with_runner(
            test_session_in(SessionSettings::default(), root.clone()),
            tx.clone(),
            holding_runner(Arc::clone(&log), "first", false),
        );
        let second = RunScheduler::with_runner(
            test_session_in(SessionSettings::default(), root),
            tx,
            holding_runner(Arc::clone(&log), "second", false),
        );
        first.run(1, Some(Language::Zig)).await;
        until("the first run starts", || log.lock().unwrap().len() == 1).await;
        second.run(1, Some(Language::Zig)).await;
        tokio::time::sleep(std::time::Duration::from_millis(150)).await;
        assert_eq!(*log.lock().unwrap(), ["first started"], "the second waits for the root");

        first.cancel().await;
        until("the second run starts", || log.lock().unwrap().len() == 3).await;
        assert_eq!(*log.lock().unwrap(), ["first started", "first ended", "second started"]);
        second.cancel().await;
    }

    /// Stop must not wait out another session's run, and a run stopped while
    /// it waited never starts after it.
    #[tokio::test]
    async fn a_run_waiting_for_the_root_stops_at_once() {
        let root = shared_root();
        let log = Arc::new(std::sync::Mutex::new(Vec::new()));
        let (tx, _rx) = crate::domain::outbox::channel();
        let first = RunScheduler::with_runner(
            test_session_in(SessionSettings::default(), root.clone()),
            tx.clone(),
            holding_runner(Arc::clone(&log), "first", false),
        );
        let second = RunScheduler::with_runner(
            test_session_in(SessionSettings::default(), root),
            tx,
            holding_runner(Arc::clone(&log), "second", false),
        );
        first.run(1, Some(Language::Zig)).await;
        until("the first run starts", || log.lock().unwrap().len() == 1).await;
        second.run(1, Some(Language::Zig)).await;
        let waiting = second.inner.lock().await.finished.clone().unwrap();
        second.cancel().await;
        tokio::time::timeout(std::time::Duration::from_secs(1), waiting.cancelled())
            .await
            .expect("the waiting run ends while the root is still taken");

        first.cancel().await;
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(*log.lock().unwrap(), ["first started", "first ended"]);
    }

    /// A server's program reads the root for as long as it runs (Node loads
    /// its entry after Running is reported), so it holds the root to the
    /// end — and, since that may be an hour, yields it to a run in another
    /// session that wants it, telling its own tab why it stopped. A session
    /// with a root of its own neither waits nor stops anything.
    #[tokio::test]
    async fn a_server_holds_its_root_until_another_run_wants_it() {
        let root = shared_root();
        let log = Arc::new(std::sync::Mutex::new(Vec::new()));
        let (server_tx, mut server_rx) = crate::domain::outbox::channel();
        let (tx, _rx) = crate::domain::outbox::channel();
        let server = RunScheduler::with_runner(
            test_session_in(SessionSettings { serve: true, ..SessionSettings::default() }, root.clone()),
            server_tx,
            holding_runner(Arc::clone(&log), "server", true),
        );
        let neighbour = RunScheduler::with_runner(
            test_session_in(SessionSettings::default(), root),
            tx.clone(),
            holding_runner(Arc::clone(&log), "neighbour", false),
        );
        let scratch = RunScheduler::with_runner(
            test_session(SessionSettings::default()),
            tx,
            holding_runner(Arc::clone(&log), "scratch", false),
        );
        server.run(1, Some(Language::Zig)).await;
        until("the server starts", || log.lock().unwrap().len() == 1).await;
        scratch.run(1, Some(Language::Zig)).await;
        until("the scratch run starts beside it", || log.lock().unwrap().len() == 2).await;
        while server_rx.try_recv().is_ok() {}

        neighbour.run(1, Some(Language::Zig)).await;
        until("the neighbour runs", || log.lock().unwrap().len() == 4).await;
        assert_eq!(
            *log.lock().unwrap(),
            ["server started", "scratch started", "server ended", "neighbour started"],
            "the neighbour never runs beside the server"
        );
        let (mut cancelled, mut told) = (false, false);
        while let Ok(event) = server_rx.try_recv() {
            match event {
                ServerEvent::RunStateEvent { state: RunState::Cancelled, .. } => cancelled = true,
                ServerEvent::ServerError { message, .. } => told = message.contains("another tab"),
                _ => {}
            }
        }
        assert!(cancelled && told, "the server's tab hears that it stopped, and why");
        for scheduler in [&neighbour, &scratch] {
            scheduler.cancel().await;
        }
    }

    /// A run stopped before its task first polled never needs the root, so
    /// it must not stop the server holding it.
    #[tokio::test]
    async fn a_run_already_cancelled_does_not_stop_the_server_holding_the_root() {
        let root = root_lock(&shared_root());
        let server = root.acquire(&CancellationToken::new()).await.expect("a free root");
        let stopped = Arc::new(std::sync::atomic::AtomicBool::new(false));
        let flag = Arc::clone(&stopped);
        server.yield_when_wanted(Box::new(move || flag.store(true, Ordering::SeqCst)));

        let cancelled = CancellationToken::new();
        cancelled.cancel();
        assert!(root.acquire(&cancelled).await.is_none());
        assert!(!stopped.load(Ordering::SeqCst), "the server keeps running");

        // A live request still has it yield.
        let live = CancellationToken::new();
        let waiter = {
            let root = Arc::clone(&root);
            tokio::spawn(async move { root.acquire(&live).await.is_some() })
        };
        until("the server is asked to stop", || stopped.load(Ordering::SeqCst)).await;
        drop(server);
        assert!(waiter.await.unwrap());
    }

    /// close() while a debounced run waits for the run it superseded: the
    /// superseded run is still going, and close must wait for it, or the
    /// session goes to the next connection with it still running.
    #[tokio::test]
    async fn close_waits_for_a_run_superseded_by_a_waiting_start() {
        let settings = SessionSettings {
            debounce_ms: 30,
            ..SessionSettings::default()
        };
        let session = test_session(settings);
        let (tx, _rx) = crate::domain::outbox::channel();
        let log = Arc::new(std::sync::Mutex::new(Vec::<&'static str>::new()));
        let calls = Arc::new(AtomicUsize::new(0));
        let runner: Runner = {
            let log = Arc::clone(&log);
            Arc::new(move |_, _, _, _, cancel: CancellationToken, _| {
                let log = Arc::clone(&log);
                let first = calls.fetch_add(1, Ordering::SeqCst) == 0;
                Box::pin(async move {
                    if first {
                        log.lock().unwrap().push("first started");
                        cancel.cancelled().await;
                        tokio::time::sleep(std::time::Duration::from_millis(400)).await;
                        log.lock().unwrap().push("first ended");
                    }
                    None
                }) as RunnerFuture
            })
        };
        let scheduler = RunScheduler::with_runner(session, tx, runner);
        scheduler.run(1, Some(Language::Zig)).await;
        until("the first run starts", || log.lock().unwrap().len() == 1).await;
        scheduler.document_updated(None).await;
        // The debounce has fired and its start waits for the first run.
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        scheduler.close().await;
        assert_eq!(*log.lock().unwrap(), ["first started", "first ended"]);
    }

    #[tokio::test]
    async fn auto_run_off_reports_idle_and_runs_nothing() {
        let settings = SessionSettings {
            auto_run: false,
            ..SessionSettings::default()
        };
        let session = test_session(settings);
        let (tx, mut rx) = crate::domain::outbox::channel();
        let runs = Arc::new(AtomicUsize::new(0));
        let scheduler =
            RunScheduler::with_runner(session, tx, counting_runner(Arc::clone(&runs)));
        scheduler.document_updated(None).await;
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert_eq!(runs.load(Ordering::SeqCst), 0);
        let mut saw_idle = false;
        while let Ok(event) = rx.try_recv() {
            if matches!(
                event,
                ServerEvent::RunStateEvent {
                    state: RunState::Idle,
                    ..
                }
            ) {
                saw_idle = true;
            }
        }
        assert!(saw_idle, "the client is told the edit will not run");
    }
}

