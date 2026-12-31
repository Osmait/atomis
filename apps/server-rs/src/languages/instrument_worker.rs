//! Long-lived instrumenter processes.
//!
//! A Node or Python instrumenter spends most of its time starting up and
//! loading its parser, and a few ms instrumenting; spawned per file, that
//! start-up was most of a run's instrumentation time. A worker starts once
//! and answers JSON-line requests.
//!
//! Two kinds:
//!
//! * Shared (TypeScript, Python): one process per interpreter and script for
//!   every session. It is given source text and returns generated text,
//!   never opening a file, so it needs no sandbox: the files are read and
//!   written here, as the session would have. Stopped after `IDLE` without
//!   a request, like the per-session ones: a live interpreter keeps its
//!   pages resident, which the page cache release counts on being gone.
//! * Per session (C/C++): its instrumenter runs clang on the session's file,
//!   and clang follows #include lines, so the worker runs inside that
//!   session's sandbox (inherited by clang), is stopped with the session,
//!   and after `IDLE` without a request.
//!
//! Any failure — a crash, a malformed answer, a timeout — drops the worker
//! and returns `Err`, and the caller instruments the classic way; the next
//! request starts a fresh worker. Each worker has its own lock, so sessions
//! with workers of their own never wait on each other; a request that
//! waits too long for a shared one (another session's parse hung, say)
//! uses the CLI rather than queueing behind it — as long as a CLI slot is
//! free (`CLI_FALLBACKS`): past that, it goes on waiting for the worker or
//! a slot, whichever frees first.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::{Arc, LazyLock};
use std::time::{Duration, Instant};

use tokio::io::{AsyncBufReadExt, AsyncWriteExt, BufReader};
use tokio::process::{Child, ChildStdin, ChildStdout};
use tokio::sync::{Mutex, OwnedSemaphorePermit, Semaphore};

use crate::exec::sandbox::SandboxPolicy;

/// Far above a normal answer (single-digit ms, a clang AST dump for C); a
/// stuck parse is dropped.
const ANSWER_TIMEOUT: Duration = Duration::from_secs(10);
/// How long a worker may sit unused before it is stopped. Starting the
/// shared ones again costs ~170 ms, once, after this long.
pub const IDLE: Duration = Duration::from_secs(600);
/// How long a request waits for a worker busy with someone else's before
/// it uses the CLI instead. Answers take milliseconds; a stuck one holds
/// the worker up to `ANSWER_TIMEOUT`.
const SLOT_WAIT: Duration = Duration::from_secs(1);

/// CLI instrumenters started because a worker was busy, across every
/// session: one per core. Each request that waited `SLOT_WAIT` used to
/// start its own, so a burst of sessions behind one busy worker started as
/// many processes as there were sessions.
static CLI_FALLBACKS: LazyLock<Arc<Semaphore>> = LazyLock::new(|| {
    Arc::new(Semaphore::new(
        std::thread::available_parallelism().map_or(4, std::num::NonZero::get),
    ))
});

/// What the caller does when the worker gave no answer: instrument with
/// the CLI, holding this for as long as that CLI runs.
#[derive(Default)]
pub struct CliFallback {
    /// One of `CLI_FALLBACKS`, when the worker was busy; the other
    /// fallbacks (a failed or disabled worker) take none.
    _permit: Option<OwnedSemaphorePermit>,
}

/// Which worker to use for an instrumenter.
#[derive(Clone, Debug)]
pub struct WorkerSpec {
    /// The interpreter, e.g. `node`.
    pub program: String,
    pub script: PathBuf,
    /// One per session inside its sandbox, rather than one shared.
    pub per_session: bool,
    /// Passed to the worker for instrumenters that take a language.
    pub lang: Option<&'static str>,
}

struct Worker {
    _child: Child,
    stdin: ChildStdin,
    stdout: BufReader<ChildStdout>,
    next_id: u64,
    last_used: Instant,
    /// The sandbox it was confined with; a session that changes its own
    /// sandbox settings gets a new worker.
    confinement: String,
}

type Slot = Arc<Mutex<Option<Worker>>>;

/// Interpreter, script and — for per-session workers — session.
type Key = (String, PathBuf, String);

static WORKERS: LazyLock<Mutex<HashMap<Key, Slot>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

#[derive(serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Request<'a> {
    pub source: &'a str,
    /// The file on disk, for workers that hand it to another program.
    pub input_path: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub lang: Option<&'a str>,
    pub uri: &'a str,
    pub version: u64,
    pub file_id: u32,
    pub auto_inspect: bool,
    pub manual: &'a [String],
    pub output: &'a str,
    pub source_map: &'a str,
    /// What the CLI gets as `extra_args`.
    #[serde(skip_serializing_if = "<[String]>::is_empty")]
    pub args: &'a [String],
}

pub struct Answer {
    /// What the CLI prints on stdout.
    pub json: String,
    /// The instrumented source, absent when the input did not parse.
    pub generated: Option<String>,
}

#[derive(serde::Deserialize)]
struct Wire {
    id: Option<u64>,
    json: Option<String>,
    generated: Option<String>,
    error: Option<String>,
}

/// Instruments one file through the worker `spec` names; `Err` means "use
/// the CLI instead", holding what it carries until the CLI is done.
/// `session` and `sandbox` matter only to per-session workers.
pub async fn instrument(
    spec: &WorkerSpec,
    session: &str,
    sandbox: Option<&Arc<SandboxPolicy>>,
    request: &Request<'_>,
) -> Result<Answer, CliFallback> {
    use tracing::Instrument;
    instrument_inner(spec, session, sandbox, request, &CLI_FALLBACKS)
        .instrument(tracing::info_span!("worker", label = %spec.program))
        .await
}

async fn instrument_inner(
    spec: &WorkerSpec,
    session: &str,
    sandbox: Option<&Arc<SandboxPolicy>>,
    request: &Request<'_>,
    fallbacks: &Arc<Semaphore>,
) -> Result<Answer, CliFallback> {
    // An escape hatch, and the A side of any comparison with the CLI. Read
    // once: this runs for every instrumented file.
    static DISABLED: std::sync::LazyLock<bool> = std::sync::LazyLock::new(|| {
        std::env::var("ATOMIS_INSTRUMENT_WORKERS").is_ok_and(|value| value.trim() == "0")
    });
    if *DISABLED {
        return Err(CliFallback::default());
    }
    let scope = if spec.per_session { session.to_string() } else { String::new() };
    let confinement = if spec.per_session {
        sandbox.map_or_else(|| "none".to_string(), |policy| format!("{:?}", policy.as_ref()))
    } else {
        String::new()
    };
    let slot = {
        let mut workers = WORKERS.lock().await;
        Arc::clone(workers.entry((spec.program.clone(), spec.script.clone(), scope)).or_default())
    };
    let mut slot = match tokio::time::timeout(SLOT_WAIT, slot.lock()).await {
        Ok(slot) => slot,
        // Busy: the CLI, if one may start; otherwise whichever frees first.
        Err(_) => tokio::select! {
            slot = slot.lock() => slot,
            permit = Arc::clone(fallbacks).acquire_owned() => {
                tracing::warn!("instrumenter worker busy; using the CLI");
                return Err(CliFallback { _permit: permit.ok() });
            }
        },
    };
    if slot.as_ref().is_some_and(|worker| worker.confinement != confinement) {
        *slot = None;
    }
    if slot.is_none() {
        let confine = if spec.per_session { sandbox } else { None };
        match spawn(&spec.program, &spec.script, confine, confinement) {
            Ok(worker) => *slot = Some(worker),
            Err(error) => {
                tracing::warn!(%error, "instrumenter worker failed to start");
                return Err(CliFallback::default());
            }
        }
    }
    let worker = slot.as_mut().ok_or_else(CliFallback::default)?;
    worker.last_used = Instant::now();
    match tokio::time::timeout(ANSWER_TIMEOUT, exchange(worker, request)).await {
        Ok(Ok(answer)) => Ok(answer),
        Ok(Err(error)) => {
            tracing::warn!(%error, "instrumenter worker failed; using the CLI");
            *slot = None;
            Err(CliFallback::default())
        }
        Err(_) => {
            tracing::warn!("instrumenter worker timed out; using the CLI");
            *slot = None;
            Err(CliFallback::default())
        }
    }
}

/// Stops a session's own workers, when the session goes.
pub async fn forget(session: &str) {
    let mut workers = WORKERS.lock().await;
    workers.retain(|(_, _, scope), _| scope != session);
}

/// Stops workers unused for `idle`, shared ones included: the next request
/// starts a fresh one. One busy with a request is not idle and is skipped.
pub async fn reap_idle(idle: Duration) -> usize {
    let slots: Vec<Slot> = WORKERS.lock().await.values().map(Arc::clone).collect();
    let mut stopped = 0;
    for slot in slots {
        let Ok(mut slot) = slot.try_lock() else { continue };
        if slot.as_ref().is_some_and(|worker| worker.last_used.elapsed() >= idle) {
            *slot = None;
            stopped += 1;
        }
    }
    stopped
}

fn spawn(
    program: &str,
    script: &Path,
    sandbox: Option<&Arc<SandboxPolicy>>,
    confinement: String,
) -> Result<Worker, String> {
    let mut command = tokio::process::Command::new(program);
    crate::exec::supervisor::scrub_child_env(&mut command);
    command
        .arg(script)
        .current_dir(script.parent().unwrap_or(Path::new("/")))
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .kill_on_drop(true);
    if let Some(policy) = sandbox {
        // The confinement the per-file CLI ran under, for the worker and
        // everything it starts.
        for (name, value) in crate::exec::sandbox::child_env(policy) {
            command.env(name, value);
        }
        let policy = crate::exec::sandbox::with_program(policy, program);
        match crate::exec::sandbox::prepare(&policy, crate::exec::sandbox::detect_support()) {
            // SAFETY: `restrict` is the allocation-free child half (two
            // syscalls on a ruleset fd built here in the parent), safe to
            // run between fork and exec.
            Ok(Some(ruleset)) => unsafe {
                command.pre_exec(move || crate::exec::sandbox::restrict(&ruleset));
            },
            Ok(None) => {}
            Err(error) => return Err(format!("sandbox setup failed: {error}")),
        }
    }
    #[cfg(target_os = "linux")]
    // SAFETY: the hook runs in the child between fork and exec; prctl is
    // one async-signal-safe syscall with integer arguments.
    unsafe {
        command.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        });
    }
    let mut child = command.spawn().map_err(|error| error.to_string())?;
    let stdin = child.stdin.take().ok_or("no stdin")?;
    let stdout = BufReader::new(child.stdout.take().ok_or("no stdout")?);
    Ok(Worker {
        _child: child,
        stdin,
        stdout,
        next_id: 0,
        last_used: Instant::now(),
        confinement,
    })
}

async fn exchange(worker: &mut Worker, request: &Request<'_>) -> Result<Answer, String> {
    worker.next_id += 1;
    let id = worker.next_id;
    let mut line = serde_json::to_value(request).map_err(|error| error.to_string())?;
    line["id"] = id.into();
    let mut bytes = line.to_string().into_bytes();
    bytes.push(b'\n');
    worker.stdin.write_all(&bytes).await.map_err(|error| error.to_string())?;
    worker.stdin.flush().await.map_err(|error| error.to_string())?;
    let mut answer = String::new();
    if worker.stdout.read_line(&mut answer).await.map_err(|error| error.to_string())? == 0 {
        return Err("worker exited".to_string());
    }
    let wire: Wire = serde_json::from_str(&answer).map_err(|error| error.to_string())?;
    if wire.id != Some(id) {
        return Err(format!("answer for {:?}, expected {id}", wire.id));
    }
    if let Some(error) = wire.error {
        return Err(error);
    }
    Ok(Answer {
        json: wire.json.ok_or("answer without json")?,
        generated: wire.generated,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A worker that starts and then waits on its stdin, answering nothing:
    /// enough to occupy a slot. Its own script, so its key is no other
    /// test's.
    fn idle_script() -> PathBuf {
        let dir = std::env::temp_dir().join(format!("atomis-worker-test-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&dir).expect("dir");
        let script = dir.join("worker.sh");
        std::fs::write(&script, "cat >/dev/null\n").expect("script");
        script
    }

    async fn shared_slot(script: &Path) -> Slot {
        let mut workers = WORKERS.lock().await;
        Arc::clone(workers.entry(("sh".to_string(), script.to_path_buf(), String::new())).or_default())
    }

    fn request() -> Request<'static> {
        Request {
            source: "",
            input_path: "",
            lang: None,
            uri: "",
            version: 1,
            file_id: 0,
            auto_inspect: true,
            manual: &[],
            output: "",
            source_map: "",
            args: &[],
        }
    }

    #[tokio::test]
    async fn an_idle_shared_worker_is_stopped_too() {
        let script = idle_script();
        let slot = shared_slot(&script).await;
        *slot.lock().await = Some(spawn("sh", &script, None, String::new()).expect("worker"));
        // Every other idle worker in the process goes as well; that is
        // what a reap is for, and they start again on their next request.
        reap_idle(Duration::ZERO).await;
        assert!(slot.lock().await.is_none(), "the shared worker outlived its idle time");
        let _ = std::fs::remove_dir_all(script.parent().expect("dir"));
    }

    #[tokio::test]
    async fn a_request_behind_a_hung_worker_falls_back_to_the_cli() {
        let script = idle_script();
        let slot = shared_slot(&script).await;
        // Another session's request, stuck mid-parse.
        let _busy = slot.lock().await;
        let spec = WorkerSpec { program: "sh".to_string(), script: script.clone(), per_session: false, lang: None };
        let started = Instant::now();
        let answer = tokio::time::timeout(
            SLOT_WAIT + Duration::from_secs(4),
            instrument(&spec, "session", None, &request()),
        )
        .await;
        assert!(matches!(answer, Ok(Err(_))), "the request queued behind the hung worker");
        assert!(started.elapsed() >= SLOT_WAIT);
        let _ = std::fs::remove_dir_all(script.parent().expect("dir"));
    }

    /// Every request that waited `SLOT_WAIT` on a busy worker used to start
    /// a CLI of its own, however many were running already. With no CLI
    /// slot free, it waits for the worker instead, and is answered there.
    #[tokio::test]
    async fn with_every_cli_slot_taken_a_request_waits_for_the_worker() {
        let dir = std::env::temp_dir().join(format!("atomis-worker-test-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&dir).expect("dir");
        let script = dir.join("worker.sh");
        // Answers its first request, then waits.
        std::fs::write(&script, "read line\nprintf '%s\\n' '{\"id\":1,\"json\":\"{}\"}'\ncat >/dev/null\n").expect("script");
        let slot = shared_slot(&script).await;
        let busy = slot.lock().await;
        let none_free = Arc::new(Semaphore::new(0));
        let spec = WorkerSpec { program: "sh".to_string(), script: script.clone(), per_session: false, lang: None };
        let request = tokio::spawn({
            let none_free = Arc::clone(&none_free);
            async move { instrument_inner(&spec, "session", None, &request(), &none_free).await }
        });
        tokio::time::sleep(SLOT_WAIT + Duration::from_millis(500)).await;
        assert!(!request.is_finished(), "a CLI was started with no slot free");
        drop(busy);
        let answer = tokio::time::timeout(Duration::from_secs(5), request).await.expect("answered").expect("task");
        assert_eq!(answer.ok().map(|answer| answer.json).as_deref(), Some("{}"), "the worker answers it");
        let _ = std::fs::remove_dir_all(&dir);
    }

    /// A CLI slot freed while the request waits is taken, as before.
    #[tokio::test]
    async fn a_cli_slot_freed_while_waiting_is_used() {
        let script = idle_script();
        let slot = shared_slot(&script).await;
        let _busy = slot.lock().await;
        let fallbacks = Arc::new(Semaphore::new(1));
        let held = Arc::clone(&fallbacks).acquire_owned().await.expect("permit");
        let spec = WorkerSpec { program: "sh".to_string(), script: script.clone(), per_session: false, lang: None };
        let request = tokio::spawn({
            let fallbacks = Arc::clone(&fallbacks);
            async move { instrument_inner(&spec, "session", None, &request(), &fallbacks).await.is_err() }
        });
        tokio::time::sleep(SLOT_WAIT + Duration::from_millis(300)).await;
        assert!(!request.is_finished());
        drop(held);
        let fell_back = tokio::time::timeout(Duration::from_secs(5), request).await.expect("in time").expect("task");
        assert!(fell_back, "the freed slot goes to the waiting request");
        assert_eq!(fallbacks.available_permits(), 1, "and back once its CLI is done");
        let _ = std::fs::remove_dir_all(script.parent().expect("dir"));
    }
}
