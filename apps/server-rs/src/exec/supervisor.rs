//! Process supervision mirrored from apps/server/src/processes/
//! ProcessSupervisor.ts: spawn with an optional extra pipe on fd 3 for probe
//! NDJSON, stream stdout/stderr with byte caps, enforce timeouts, and kill
//! the whole process group on cancel/limit, with what left the group (see
//! `descendants`).


use std::os::fd::{FromRawFd, OwnedFd};
use std::process::Stdio;
use std::sync::Arc;
use std::time::{Duration, Instant};

use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio_util::sync::CancellationToken;

use super::descendants::Trace;

/// After the main process exits, how long surviving descendants may keep
/// the output pipes open before the run stops waiting for them. Long enough
/// for a backgrounded child to flush its last words, short enough that one
/// that left the group — which the group kill does not reach, and
/// `descendants` not always — cannot pin the run.
pub const DESCENDANT_DRAIN_MS: u64 = 1500;

pub struct ProcessLimits {
    pub timeout_ms: u64,
    /// Of what the program wrote: the marks that Atomis adds to it do not
    /// count here, and the pipe has room for them ([`PIPE_ROOM`]).
    pub stdout_bytes: usize,
    pub stderr_bytes: usize,
    pub probe_bytes: usize,
}

impl ProcessLimits {
    pub fn new(timeout_ms: u64, stdout_bytes: usize, stderr_bytes: usize) -> Self {
        ProcessLimits {
            timeout_ms,
            stdout_bytes,
            stderr_bytes,
            // Room for every record the probe reader keeps
            // (`ndjson::MAX_PROBE_EVENTS`) at a typical few hundred bytes
            // each: past it, fd 3 is drained and dropped.
            probe_bytes: 16 * 1024 * 1024,
        }
    }

    /// A test runner's run: its fd 3 carries test records, not a run's
    /// worth of inline values, and has no cap handler, so past
    /// [`TEST_PROBE_BYTES`] the run ends as the `probes` limit. The 16 MiB
    /// a program run keeps for its values is far more than a channel of
    /// results ever needs.
    pub fn for_test_runner(timeout_ms: u64) -> Self {
        ProcessLimits {
            probe_bytes: TEST_PROBE_BYTES,
            ..ProcessLimits::new(timeout_ms.max(3000), 512 * 1024, 512 * 1024)
        }
    }
}

/// How many times the limit of the text may come through the pipe with the
/// marks of Atomis in it. A line of ten letters brings a mark of thirty.
const PIPE_ROOM: usize = 4;

/// What a test runner's fd 3 may carry; see [`ProcessLimits::for_test_runner`].
pub const TEST_PROBE_BYTES: usize = 1024 * 1024;

#[derive(Debug, Default)]
pub struct ProcessResult {
    pub stdout: String,
    pub stderr: String,
    pub exit_code: Option<i32>,
    pub signal: Option<String>,
    pub timed_out: bool,
    pub cancelled: bool,
    pub limit: Option<&'static str>,
    pub duration_ms: f64,
    /// Set when the process never ran: the program is missing, the probe
    /// pipe or the sandbox could not be set up. The same text is in
    /// `stderr`; this is how a runner tells "the compiler is not there"
    /// from "the compiler rejected the program".
    pub start_error: Option<String>,
}

pub type TextSink<'a> = Box<dyn FnMut(&str) + Send + 'a>;
pub type BytesSink<'a> = Box<dyn FnMut(&[u8]) + Send + 'a>;

#[derive(Default)]
pub struct StreamCallbacks<'a> {
    pub stdout: Option<TextSink<'a>>,
    pub stderr: Option<TextSink<'a>>,
    pub probe: Option<BytesSink<'a>>,
    /// Called once when fd 3 passes `ProcessLimits::probe_bytes`. From then
    /// on its bytes are read and dropped, and `probe` hears nothing more:
    /// a program that probes more than a run keeps is still a correct
    /// program, and runs on. Without it (a test runner's channel) the cap
    /// ends the run as the `probes` limit.
    pub probe_capped: Option<QuietSink<'a>>,
    /// Called once each time stdout/stderr go quiet for `QUIET_MS` after
    /// output arrived: a program waiting on typed input has stopped
    /// writing, and whatever is held back for a marker should show now.
    pub quiet: Option<QuietSink<'a>>,
}

pub type QuietSink<'a> = Box<dyn FnMut() + Send + 'a>;

/// How long output must pause before `StreamCallbacks::quiet` fires.
pub const QUIET_MS: u64 = 150;

pub struct RunOptions<'a> {
    pub cwd: std::path::PathBuf,
    pub limits: ProcessLimits,
    pub cancel: CancellationToken,
    pub probe_fd: bool,
    pub env: Vec<(String, String)>,
    /// When set, the child is confined to the policy's allowlist before it
    /// execs. Every process a session spawns carries the same policy:
    /// build.zig, cargo build scripts and proc-macros are user code too.
    pub sandbox: Option<std::sync::Arc<crate::exec::sandbox::SandboxPolicy>>,
    pub callbacks: StreamCallbacks<'a>,
}

/// What a child reads on fd 0.
pub enum Stdin {
    /// /dev/null: immediate EOF. Every compiler, test run and tool.
    Null,
    /// Written whole, then closed — the run's Input text. Closing is what
    /// lets a program that reads to EOF finish instead of waiting out the
    /// timeout.
    Text(std::sync::Arc<[u8]>),
    /// Typed while the program runs: each chunk is written as it arrives,
    /// and the pipe closes on `LiveInput::Eof` or when the sender is gone.
    Live(tokio::sync::mpsc::Receiver<LiveInput>),
}

/// One message of interactive input.
#[derive(Debug, PartialEq, Eq)]
pub enum LiveInput {
    Data(Vec<u8>),
    /// Ctrl+D: the program reads end of file from here on.
    Eof,
}

/// Aborts the stdin writer when the run returns, however it returns.
struct AbortOnDrop(tokio::task::JoinHandle<()>);

impl Drop for AbortOnDrop {
    fn drop(&mut self) {
        self.0.abort();
    }
}

fn signal_name(code: i32) -> String {
    match code {
        1 => "SIGHUP",
        2 => "SIGINT",
        3 => "SIGQUIT",
        4 => "SIGILL",
        5 => "SIGTRAP",
        6 => "SIGABRT",
        8 => "SIGFPE",
        9 => "SIGKILL",
        11 => "SIGSEGV",
        13 => "SIGPIPE",
        15 => "SIGTERM",
        // Not the same number everywhere: 7 on Linux, 10 on a Mac.
        libc::SIGBUS => "SIGBUS",
        _ => return format!("SIG{code}"),
    }
    .to_string()
}

fn kill_group(pid: i32, signal: i32) {
    // SAFETY: kill(2) takes plain integers and touches no memory of ours.
    // Callers pass the group id of a child they spawned (never 0, which
    // would name our own group).
    unsafe {
        libc::kill(-pid, signal);
    }
}

/// How long a run that was told to stop may take to exit before its
/// leader is killed outright and the run returns regardless.
const TERMINATE_BACKSTOP_MS: u64 = 3000;

/// Kills the group of a run and, when the run is the user's, what left it.
fn kill_run(pid: i32, trace: Option<&Trace>) {
    kill_group(pid, libc::SIGKILL);
    if let Some(trace) = trace {
        trace.kill();
    }
}

/// Process groups of runs still in flight, so a shutdown can take them all
/// down: a drain that times out exits without unwinding, and nothing else
/// would.
static LIVE_GROUPS: std::sync::Mutex<Vec<(i32, Option<Arc<Trace>>)>> = std::sync::Mutex::new(Vec::new());

/// Kills every run's process group. Called once, on the way out.
pub fn kill_all_groups() {
    let groups = std::mem::take(&mut *LIVE_GROUPS.lock().unwrap_or_else(std::sync::PoisonError::into_inner));
    // The group only: the leader is in it while it lives, and once it is
    // reaped its bare pid may already name an unrelated process.
    for (pid, trace) in groups {
        kill_run(pid, trace.as_deref());
    }
}

/// Owns a run's process group while the run is supervised. However the
/// run ends — normally, cancelled, or its future dropped by a caller that
/// aborted the task — whatever is left of the group is killed with it:
/// `kill_on_drop` only ever reaches the direct child, and a test binary's
/// or a dependency install's own children would outlive it.
struct GroupGuard {
    pid: i32,
    trace: Option<Arc<Trace>>,
}

impl GroupGuard {
    fn new(pid: i32, trace: Option<Arc<Trace>>) -> Self {
        if pid > 0 {
            LIVE_GROUPS.lock().unwrap_or_else(std::sync::PoisonError::into_inner).push((pid, trace.clone()));
        }
        GroupGuard { pid, trace }
    }
}

impl Drop for GroupGuard {
    fn drop(&mut self) {
        if self.pid <= 0 {
            return;
        }
        let mut live = LIVE_GROUPS.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(index) = live.iter().position(|(pid, _)| *pid == self.pid) {
            live.swap_remove(index);
        }
        drop(live);
        // Members that outlived the leader (a `Popen` with its output sent
        // elsewhere, a test binary under `go test`) still hold the group.
        kill_run(self.pid, self.trace.as_deref());
    }
}

/// Variables that configure this server and mean something else, or
/// nothing good, to the programs it starts. `NODE_ENV=production` (set by
/// the image for the server) makes `npm install` skip devDependencies and
/// changes how user programs behave; the token is already taken out of the
/// environment at startup, and is listed so no later code path can bring
/// it back.
const SERVER_ONLY_ENV: &[&str] = &["ATOMIS_TOKEN", "NODE_ENV"];

/// Prepares the environment every child process inherits: drops the
/// server's own variables, then the ones an AppImage points at its bundle.
pub(crate) fn scrub_child_env(command: &mut tokio::process::Command) {
    for key in SERVER_ONLY_ENV {
        command.env_remove(key);
    }
    scrub_bundle_env(command);
}

/// Strips the variables an AppImage points at its own bundle.
///
/// The AppImage runtime exports PYTHONHOME, PERLLIB, LD_LIBRARY_PATH and a
/// dozen more so the bundled GUI finds its libraries, and every process we
/// spawn inherits them. A system toolchain that reads one then looks for its
/// own files inside our bundle: python dies with "Failed to import encodings
/// module" before running a line. Variables pointing into the bundle are
/// dropped; a colon-separated list keeps whatever entries point elsewhere.
fn scrub_bundle_env(command: &mut tokio::process::Command) {
    let Some(bundle) = std::env::var_os("APPDIR") else {
        return;
    };
    let bundle = bundle.to_string_lossy().into_owned();
    if bundle.is_empty() {
        return;
    }
    scrub_bundle_vars(command, &bundle, std::env::vars_os());
}

/// `vars_os`, never `vars`: that one panics on the first variable that is
/// not UTF-8, and a desktop session's environment can hold anything. Such
/// a value is not a path list this could edit, and is left as it is.
fn scrub_bundle_vars(
    command: &mut tokio::process::Command,
    bundle: &str,
    vars: impl Iterator<Item = (std::ffi::OsString, std::ffi::OsString)>,
) {
    for (key, value) in vars {
        let Some(value) = value.to_str() else {
            continue;
        };
        match scrub_value(value, bundle) {
            Scrubbed::Untouched => {}
            Scrubbed::Remove => {
                command.env_remove(&key);
            }
            Scrubbed::Replace(kept) => {
                command.env(&key, kept);
            }
        }
    }
}

#[derive(Debug, PartialEq, Eq)]
enum Scrubbed {
    /// Nothing in the value points into the bundle.
    Untouched,
    /// Everything did: the variable has no meaning outside the bundle.
    Remove,
    /// A path list with entries worth keeping.
    Replace(String),
}

fn scrub_value(value: &str, bundle: &str) -> Scrubbed {
    if !value.contains(bundle) {
        return Scrubbed::Untouched;
    }
    let kept: Vec<&str> = value
        .split(':')
        .filter(|entry| !entry.is_empty() && !entry.contains(bundle))
        .collect();
    if kept.is_empty() {
        Scrubbed::Remove
    } else {
        Scrubbed::Replace(kept.join(":"))
    }
}


/// One child process, start to finish (see `run_inner`), as a `process`
/// span named after the program in an ATOMIS_TRACE timeline.
pub async fn run(command: &str, args: &[String], options: RunOptions<'_>) -> ProcessResult {
    run_with_stdin(command, args, options, Stdin::Null).await
}

/// `run`, with something for the child to read: only the user's program
/// gets anything but /dev/null.
pub async fn run_with_stdin(
    command: &str,
    args: &[String],
    options: RunOptions<'_>,
    stdin: Stdin,
) -> ProcessResult {
    use tracing::Instrument;
    let program = std::path::Path::new(command)
        .file_name()
        .map_or_else(|| command.to_string(), |name| name.to_string_lossy().into_owned());
    let first_arg = args.first().map(String::as_str).unwrap_or("");
    run_inner(command, args, options, stdin)
        .instrument(tracing::info_span!("process", label = %program, arg = %first_arg))
        .await
}

/// A process that never ran: no exit code, and the reason in both
/// `start_error` and `stderr`.
fn not_started(mut result: ProcessResult, error: String) -> ProcessResult {
    result.exit_code = None;
    result.stderr.clone_from(&error);
    result.start_error = Some(error);
    result
}

async fn run_inner(
    command: &str,
    args: &[String],
    options: RunOptions<'_>,
    stdin: Stdin,
) -> ProcessResult {
    let started = Instant::now();
    let mut result = ProcessResult::default();

    let mut cmd = tokio::process::Command::new(command);
    // Before anything else: an inherited bundle path breaks system tools,
    // and the server's own variables are not the program's business.
    scrub_child_env(&mut cmd);
    cmd.args(args)
        .current_dir(&options.cwd)
        .stdin(match stdin {
            Stdin::Null => Stdio::null(),
            Stdin::Text(_) | Stdin::Live(_) => Stdio::piped(),
        })
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true)
        .process_group(0);
    // If the server dies without unwinding, the leader goes with it.
    // (PDEATHSIG fires when the spawning *thread* exits; runs are spawned
    // from the runtime's worker threads, which live as long as the server.)
    #[cfg(target_os = "linux")]
    // SAFETY: the hook runs in the child between fork and exec, where only
    // async-signal-safe calls are allowed; prctl is one syscall with
    // integer arguments and allocates nothing.
    unsafe {
        cmd.pre_exec(|| {
            libc::prctl(libc::PR_SET_PDEATHSIG, libc::SIGKILL);
            Ok(())
        });
    }
    // Sandboxed children get their toolchain caches redirected into the
    // workspace first; the runner's own variables still win.
    if let Some(policy) = &options.sandbox {
        for (key, value) in crate::exec::sandbox::child_env(policy) {
            cmd.env(key, value);
        }
    }
    for (key, value) in &options.env {
        cmd.env(key, value);
    }
    let trace = Trace::of(command, args).map(Arc::new);
    if let Some((key, value)) = trace.as_deref().map(Trace::variable) {
        cmd.env(key, value);
    }

    // fd 3: a plain pipe the instrumented runtimes write NDJSON to.
    let mut probe_reader: Option<tokio::net::unix::pipe::Receiver> = None;
    let mut probe_writer_keepalive: Option<OwnedFd> = None;
    if options.probe_fd {
        let mut fds = [0i32; 2];
        // pipe2 is Linux-only; macOS needs pipe + FD_CLOEXEC via fcntl.
        // SAFETY: `fds` is a live, writable array of the two ints pipe2
        // fills in.
        #[cfg(target_os = "linux")]
        let ok = unsafe { libc::pipe2(fds.as_mut_ptr(), libc::O_CLOEXEC) } == 0;
        // SAFETY: as above for pipe; fcntl only reads the two descriptors
        // pipe just returned.
        #[cfg(not(target_os = "linux"))]
        let ok = unsafe {
            if libc::pipe(fds.as_mut_ptr()) != 0 {
                false
            } else if libc::fcntl(fds[0], libc::F_SETFD, libc::FD_CLOEXEC) == 0
                && libc::fcntl(fds[1], libc::F_SETFD, libc::FD_CLOEXEC) == 0
            {
                true
            } else {
                // The pair is ours until it is handed to OwnedFd below: a
                // failed fcntl must not leak it.
                libc::close(fds[0]);
                libc::close(fds[1]);
                false
            }
        };
        if !ok {
            return not_started(result, "failed to create probe pipe".into());
        }
        let (read_fd, write_fd) = (fds[0], fds[1]);
        let write_raw = write_fd;
        // SAFETY: the hook runs in the child between fork and exec and only
        // calls dup2 (async-signal-safe, no allocation). `write_raw` is
        // open in the child: it is dropped in the parent only after spawn.
        unsafe {
            cmd.pre_exec(move || {
                if libc::dup2(write_raw, 3) < 0 {
                    return Err(std::io::Error::last_os_error());
                }
                Ok(())
            });
        }
        // SAFETY: both descriptors were just returned by pipe and nothing
        // else owns them; each is wrapped exactly once.
        let owned_read = unsafe { OwnedFd::from_raw_fd(read_fd) };
        // SAFETY: see above.
        let owned_write = unsafe { OwnedFd::from_raw_fd(write_fd) };
        match tokio::net::unix::pipe::Receiver::from_owned_fd(owned_read) {
            Ok(receiver) => probe_reader = Some(receiver),
            Err(error) => {
                return not_started(result, format!("probe pipe: {error}"));
            }
        }
        probe_writer_keepalive = Some(owned_write);
    }

    if let Some(policy) = &options.sandbox {
        // The ruleset is built here, in the parent: the child may only run
        // allocation-free syscalls between fork and exec. Whatever we are
        // about to exec has to be reachable, wherever it was installed.
        let policy = crate::exec::sandbox::with_program(policy, command);
        match crate::exec::sandbox::prepare(&policy, crate::exec::sandbox::detect_support()) {
            // SAFETY: `restrict` is the allocation-free child half (two
            // syscalls on a ruleset fd built here in the parent), safe to
            // run between fork and exec.
            Ok(Some(ruleset)) => unsafe {
                cmd.pre_exec(move || crate::exec::sandbox::restrict(&ruleset));
            },
            Ok(None) => {}
            Err(error) => {
                return not_started(result, format!("sandbox setup failed: {error}"));
            }
        }
    }

    let mut child = match tracing::info_span!("fork+exec").in_scope(|| cmd.spawn()) {
        Ok(child) => child,
        Err(error) => {
            result.duration_ms = started.elapsed().as_secs_f64() * 1000.0;
            return not_started(result, format!("could not start {command}: {error}"));
        }
    };
    // Close the parent's copy of the probe write end so EOF arrives.
    drop(probe_writer_keepalive);

    // Written from its own task: a child that fills its stdout pipe before
    // reading stdin would otherwise block on us while we block on it. A
    // child that exits without reading everything turns the write into
    // EPIPE, which is not an error here — the program owes us no reads.
    let _stdin_writer = match (stdin, child.stdin.take()) {
        (Stdin::Text(bytes), Some(mut pipe)) => Some(AbortOnDrop(tokio::spawn(async move {
            let _ = pipe.write_all(&bytes).await;
            let _ = pipe.shutdown().await;
        }))),
        (Stdin::Live(mut input), Some(mut pipe)) => Some(AbortOnDrop(tokio::spawn(async move {
            while let Some(LiveInput::Data(bytes)) = input.recv().await {
                // Flushed per chunk: the program is waiting on this line.
                if pipe.write_all(&bytes).await.is_err() || pipe.flush().await.is_err() {
                    break;
                }
            }
            let _ = pipe.shutdown().await;
        }))),
        _ => None,
    };

    let pid = child.id().map(|p| p as i32).unwrap_or(0);
    let _group = GroupGuard::new(pid, trace.clone());
    let mut stdout = child.stdout.take();
    let mut stderr = child.stderr.take();

    let mut callbacks = options.callbacks;
    let mut stdout_text = crate::util::TextCount::default();
    let mut stdout_bytes = 0usize;
    let mut stderr_text = crate::util::TextCount::default();
    let mut stderr_bytes = 0usize;
    let mut probe_bytes = 0usize;
    let mut terminating = false;
    // Some once the leader has exited; inside it, its status, or None when
    // the status could not be read — never mistaken for a success.
    let mut exited: Option<Option<std::process::ExitStatus>> = None;
    let deadline = tokio::time::Instant::now() + Duration::from_millis(options.limits.timeout_ms);
    // On the heap: as arrays they made every future that runs a process
    // 48 KiB larger, copied each time one of those futures moves.
    let mut stdout_buf = vec![0u8; 16 * 1024].into_boxed_slice();
    let mut stderr_buf = vec![0u8; 16 * 1024].into_boxed_slice();
    let mut probe_buf = vec![0u8; 16 * 1024].into_boxed_slice();
    let mut stdout_done = stdout.is_none();
    let mut stderr_done = stderr.is_none();
    let mut probe_done = probe_reader.is_none();
    // A multibyte character split between two reads must not become two
    // U+FFFDs: the carry joins it back up across the boundary.
    let mut stdout_decoder = crate::util::Utf8Carry::new();
    let mut stderr_decoder = crate::util::Utf8Carry::new();
    // Over the limit, reads continue (to drain the pipe) but nothing more is
    // accumulated or streamed: the cap is a cap, not a suggestion.
    let mut stdout_capped = false;
    let mut stderr_capped = false;
    let mut probe_capped = false;
    // EOF requires every copy of the pipe's write end to close, and a
    // descendant that outlives the main process holds one. Waiting on it
    // forever pins the run task — a setsid() escapee is not even reachable
    // by the group kill — so exit starts a countdown instead.
    let mut drain_deadline: Option<tokio::time::Instant> = None;
    let finished = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    // Until the leader is reaped its pid cannot be reused, so it may be
    // signalled directly — which reaches it even after it has moved itself
    // out of its process group (setpgid into ours), where the group kill no
    // longer can.
    let reaped = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    // Armed by each stdout/stderr read, when someone listens for quiet.
    let mut quiet_at: Option<tokio::time::Instant> = None;
    // Armed by `terminate`: a run that still has not exited by then is
    // killed outright, and the loop stops waiting for it.
    let mut backstop: Option<tokio::time::Instant> = None;

    let terminate = |terminating: &mut bool, backstop: &mut Option<tokio::time::Instant>| {
        if *terminating || pid == 0 {
            return;
        }
        *terminating = true;
        *backstop = Some(tokio::time::Instant::now() + Duration::from_millis(TERMINATE_BACKSTOP_MS));
        kill_group(pid, libc::SIGTERM);
        if !reaped.load(std::sync::atomic::Ordering::SeqCst) {
            // SAFETY: kill(2) touches no memory; the child is not reaped
            // yet, so its pid cannot have been reused.
            unsafe {
                libc::kill(pid, libc::SIGTERM);
            }
        }
        let kill_pid = pid;
        let trace = trace.clone();
        let finished = std::sync::Arc::clone(&finished);
        let reaped = std::sync::Arc::clone(&reaped);
        tokio::spawn(async move {
            tokio::time::sleep(Duration::from_millis(250)).await;
            // Once the run has fully wound down every pipe was closed, so
            // the group is in all likelihood gone — and its id may already
            // name someone else's processes. Only stragglers get the kill.
            if !finished.load(std::sync::atomic::Ordering::SeqCst) {
                kill_run(kill_pid, trace.as_deref());
                if !reaped.load(std::sync::atomic::Ordering::SeqCst) {
                    // SAFETY: as above: no memory involved, and the pid is
                    // still ours while the child is unreaped.
                    unsafe {
                        libc::kill(kill_pid, libc::SIGKILL);
                    }
                }
            }
        });
    };

    // The first process gets a new number from a Mac with each `exec`
    // (`python3` starts with one or two), and it can be read until it is
    // waited for: at once, and then after twice the time each time.
    let mut note_leader_after = Duration::from_millis(1);
    let mut note_leader_at = None;
    if let Some(trace) = trace.as_deref().filter(|_| cfg!(target_os = "macos") && pid > 0) {
        trace.note_leader(pid);
        note_leader_at = Some(tokio::time::Instant::now() + note_leader_after);
    }

    loop {
        tokio::select! {
            biased;
            _ = async { tokio::time::sleep_until(note_leader_at.expect("armed")).await }, if note_leader_at.is_some() && exited.is_none() => {
                if let Some(trace) = &trace {
                    trace.note_leader(pid);
                }
                note_leader_after *= 2;
                note_leader_at = Some(tokio::time::Instant::now() + note_leader_after);
            }
            _ = options.cancel.cancelled(), if !result.cancelled => {
                result.cancelled = true;
                terminate(&mut terminating, &mut backstop);
            }
            // Before the time: when the server was busy both can be there to
            // see, and a program that has ended did so before this moment.
            status = child.wait(), if exited.is_none() => {
                reaped.store(true, std::sync::atomic::Ordering::SeqCst);
                note_leader_at = None;
                exited = Some(status.inspect_err(|error| {
                    tracing::warn!(%error, command, "the exit status could not be read");
                }).ok());
                drain_deadline = Some(
                    tokio::time::Instant::now() + Duration::from_millis(DESCENDANT_DRAIN_MS),
                );
            }
            _ = tokio::time::sleep_until(deadline), if !result.timed_out && !terminating && exited.is_none() => {
                result.timed_out = true;
                terminate(&mut terminating, &mut backstop);
            }
            _ = async { tokio::time::sleep_until(quiet_at.expect("quiet armed")).await }, if quiet_at.is_some() => {
                quiet_at = None;
                if let Some(cb) = callbacks.quiet.as_mut() {
                    cb();
                }
            }
            _ = async { tokio::time::sleep_until(backstop.expect("backstop armed")).await }, if backstop.is_some() => {
                // Told to stop and still here: whatever it did to dodge the
                // signals, the run is over. The leader is killed directly
                // and nothing more is waited for.
                backstop = None;
                if exited.is_none() {
                    let _ = child.start_kill();
                }
                stdout_done = true;
                stderr_done = true;
                probe_done = true;
                if exited.is_none() {
                    exited = Some(Some(std::os::unix::process::ExitStatusExt::from_raw(libc::SIGKILL)));
                }
            }
            _ = async { tokio::time::sleep_until(drain_deadline.expect("drain armed")).await }, if drain_deadline.is_some() => {
                // The main process is gone but something it left behind
                // still holds an output pipe. Sweep the group and stop
                // reading; dropping our ends follows at return, and an
                // escapee that writes again dies of EPIPE on its own.
                terminate(&mut terminating, &mut backstop);
                stdout_done = true;
                stderr_done = true;
                probe_done = true;
            }
            read = async { stdout.as_mut().expect("stdout").read(&mut stdout_buf).await }, if !stdout_done => {
                match read {
                    Ok(0) | Err(_) => stdout_done = true,
                    Ok(n) => {
                        stdout_bytes += n;
                        if !stdout_capped {
                            let text = stdout_decoder.decode(&stdout_buf[..n]);
                            result.stdout.push_str(&text);
                            if let Some(cb) = callbacks.stdout.as_mut() {
                                cb(&text);
                            }
                            if callbacks.quiet.is_some() {
                                quiet_at = Some(tokio::time::Instant::now() + Duration::from_millis(QUIET_MS));
                            }
                            let limit = options.limits.stdout_bytes;
                            if stdout_text.add(&stdout_buf[..n]) > limit || stdout_bytes > limit * PIPE_ROOM {
                                stdout_capped = true;
                                result.limit = Some("stdout");
                                terminate(&mut terminating, &mut backstop);
                            }
                        }
                    }
                }
            }
            read = async { stderr.as_mut().expect("stderr").read(&mut stderr_buf).await }, if !stderr_done => {
                match read {
                    Ok(0) | Err(_) => stderr_done = true,
                    Ok(n) => {
                        stderr_bytes += n;
                        if !stderr_capped {
                            let text = stderr_decoder.decode(&stderr_buf[..n]);
                            result.stderr.push_str(&text);
                            if let Some(cb) = callbacks.stderr.as_mut() {
                                cb(&text);
                            }
                            if callbacks.quiet.is_some() {
                                quiet_at = Some(tokio::time::Instant::now() + Duration::from_millis(QUIET_MS));
                            }
                            let limit = options.limits.stderr_bytes;
                            if stderr_text.add(&stderr_buf[..n]) > limit || stderr_bytes > limit * PIPE_ROOM {
                                stderr_capped = true;
                                result.limit = Some("stderr");
                                terminate(&mut terminating, &mut backstop);
                            }
                        }
                    }
                }
            }
            read = async { probe_reader.as_mut().expect("probe").read(&mut probe_buf).await }, if !probe_done => {
                match read {
                    Ok(0) | Err(_) => probe_done = true,
                    Ok(n) => {
                        probe_bytes += n;
                        if !probe_capped {
                            if let Some(cb) = callbacks.probe.as_mut() {
                                cb(&probe_buf[..n]);
                            }
                            if probe_bytes > options.limits.probe_bytes {
                                probe_capped = true;
                                if let Some(cb) = callbacks.probe_capped.as_mut() {
                                    cb();
                                } else {
                                    result.limit = Some("probes");
                                    terminate(&mut terminating, &mut backstop);
                                }
                            }
                        }
                    }
                }
            }
        }
        if exited.is_some() && stdout_done && stderr_done && probe_done {
            break;
        }
    }
    finished.store(true, std::sync::atomic::Ordering::SeqCst);
    if !stdout_capped {
        let tail = stdout_decoder.finish();
        if !tail.is_empty() {
            result.stdout.push_str(&tail);
            if let Some(cb) = callbacks.stdout.as_mut() {
                cb(&tail);
            }
        }
    }
    if !stderr_capped {
        let tail = stderr_decoder.finish();
        if !tail.is_empty() {
            result.stderr.push_str(&tail);
            if let Some(cb) = callbacks.stderr.as_mut() {
                cb(&tail);
            }
        }
    }

    if let Some(Some(status)) = exited {
        use std::os::unix::process::ExitStatusExt;
        result.exit_code = status.code();
        result.signal = status.signal().map(signal_name);
    }
    result.duration_ms = started.elapsed().as_secs_f64() * 1000.0;
    result
}

#[cfg(test)]
mod tests {
    use super::{
        run, run_with_stdin, scrub_child_env, scrub_value, LiveInput, ProcessLimits, RunOptions, Scrubbed, Stdin,
        StreamCallbacks,
    };
    use std::time::Duration;
    use tokio_util::sync::CancellationToken;

    const BUNDLE: &str = "/tmp/.mount_atomisAbCdEf";

    #[test]
    fn children_never_inherit_the_servers_own_variables() {
        let mut command = tokio::process::Command::new("true");
        scrub_child_env(&mut command);
        let removed: Vec<_> = command
            .as_std()
            .get_envs()
            .filter(|(_, value)| value.is_none())
            .map(|(key, _)| key.to_string_lossy().into_owned())
            .collect();
        assert!(removed.contains(&"ATOMIS_TOKEN".to_string()), "{removed:?}");
        assert!(removed.contains(&"NODE_ENV".to_string()), "{removed:?}");
    }

    fn options(timeout_ms: u64, stdout_bytes: usize) -> RunOptions<'static> {
        RunOptions {
            cwd: std::env::temp_dir(),
            limits: ProcessLimits::new(timeout_ms, stdout_bytes, 512 * 1024),
            cancel: CancellationToken::new(),
            probe_fd: false,
            env: Vec::new(),
            sandbox: None,
            callbacks: StreamCallbacks::default(),
        }
    }

    #[test]
    fn a_running_process_keeps_its_read_buffers_off_the_future() {
        // Three 16 KiB arrays held across the read loop's awaits made the
        // future 48 KiB on their own, and every run future embeds this one.
        let future = run("true", &[], options(1000, 1024));
        let size = std::mem::size_of_val(&future);
        assert!(size < 16 * 1024, "run's future is {size} bytes");
    }

    fn have(command: &str) -> bool {
        std::process::Command::new("sh")
            .args(["-c", &format!("command -v {command}")])
            .stdout(std::process::Stdio::null())
            .status()
            .is_ok_and(|status| status.success())
    }

    #[tokio::test]
    async fn a_missing_compiler_is_a_start_failure_not_a_compiler_error() {
        // A toolchain that is not installed: the run never starts, and the
        // reason a runner shows must say so instead of "compiler error".
        let result = run("atomis-no-such-compiler", &[], options(5_000, 1024)).await;
        assert_eq!(result.exit_code, None);
        let error = result.start_error.as_deref().expect("start error");
        assert!(error.starts_with("could not start atomis-no-such-compiler:"), "{error}");
        let reason = crate::languages::common::compile_failure_reason(&result);
        assert_eq!(reason, error);
        assert_ne!(reason, "compiler error");
        // A compiler that ran and refused the program still is one.
        let refused = run("sh", &["-c".into(), "exit 1".into()], options(5_000, 1024)).await;
        assert_eq!(refused.start_error, None);
        assert_eq!(crate::languages::common::compile_failure_reason(&refused), "compiler error");
    }

    #[tokio::test]
    async fn a_program_that_cannot_start_is_reported_as_such() {
        let execution = crate::languages::common::ExecuteOutcome {
            result: run("atomis-no-such-program", &[], options(5_000, 1024)).await,
            probe_error: None,
        };
        let mut metrics = crate::protocol::RunResult::default();
        let outcome = crate::languages::common::classify_execution(&mut metrics, &execution, &CancellationToken::new())
            .expect("a start failure ends the run");
        assert_eq!(outcome.terminal_state, crate::languages::runtime::TerminalState::RuntimeError);
        let reason = outcome.result.reason.as_deref().unwrap_or_default();
        assert!(reason.starts_with("could not start atomis-no-such-program:"), "{reason}");
    }

    #[tokio::test]
    async fn a_setsid_escapee_cannot_pin_the_run() {
        if !have("setsid") {
            return;
        }
        // The escapee leaves the process group, so the group kill misses it,
        // and it inherits stdout, so EOF never comes. The run must still end.
        let script = "setsid sleep 30 & exit 7";
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run("sh", &["-c".into(), script.into()], options(30_000, 1024 * 1024)),
        )
        .await
        .expect("the run must not hang on an escaped descendant");
        assert_eq!(result.exit_code, Some(7));
        assert!(!result.timed_out, "a clean exit is not a timeout");
    }

    fn alive(pid: i32) -> bool {
        // A zombie is dead for our purposes: its reaper just has not run.
        let state = std::process::Command::new("ps").args(["-o", "stat=", "-p", &pid.to_string()]).output().expect("ps");
        let state = String::from_utf8_lossy(&state.stdout);
        !state.trim().is_empty() && !state.trim().starts_with('Z')
    }

    async fn gone(pid: i32) -> bool {
        for _ in 0..50 {
            if !alive(pid) {
                return true;
            }
            tokio::time::sleep(Duration::from_millis(20)).await;
        }
        false
    }

    #[tokio::test]
    #[cfg(target_os = "linux")]
    async fn a_leader_that_leaves_its_group_still_obeys_the_timeout() {
        if !have("python3") {
            return;
        }
        // Moved into the server's own group, the group kill misses it; the
        // timeout must still end the run.
        let script = "import os,time; os.setpgid(0, os.getpgid(os.getppid())); time.sleep(30)";
        let started = std::time::Instant::now();
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run("python3", &["-c".into(), script.into()], options(500, 1024 * 1024)),
        )
        .await
        .expect("the run must end");
        assert!(result.timed_out);
        assert!(started.elapsed() < Duration::from_secs(5), "{:?}", started.elapsed());
    }

    #[tokio::test]
    async fn what_the_group_leaves_behind_dies_with_the_run() {
        // The child sends its output elsewhere, so nothing holds the pipes
        // open and the run ends with the leader — the child must not live on.
        let result = run(
            "sh",
            &["-c".into(), "sleep 30 >/dev/null 2>&1 & echo $!".into()],
            options(10_000, 1024 * 1024),
        )
        .await;
        let pid: i32 = result.stdout.trim().parse().expect("pid");
        assert!(gone(pid).await, "the backgrounded sleep outlived its run");
    }

    /// What Python, Node and a server that makes itself a daemon do. Each
    /// line of the output is the pid of a process that left the group.
    const DETACHING: &str = r#"
import os, subprocess, sys, time
apart = dict(stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
print(subprocess.Popen([sys.executable, "-c", "import time; time.sleep(40)"], **apart).pid, flush=True)
print(subprocess.Popen(["/bin/sleep", "40"], **apart).pid, flush=True)
if os.fork() == 0:
    os.setsid()
    daemon = os.fork()
    if daemon == 0:
        quiet = os.open("/dev/null", os.O_RDWR)
        time.sleep(0.2)
        for fd in (0, 1, 2): os.dup2(quiet, fd)
        time.sleep(40)
    print(daemon, flush=True)
    os._exit(0)
os.wait()
time.sleep(float(sys.argv[1]))
"#;

    /// Runs [`DETACHING`], which itself ends after `seconds`.
    async fn detach(command: &str, before: &[&str], seconds: &str, options: RunOptions<'_>) -> (super::ProcessResult, Vec<i32>) {
        let args: Vec<String> = before.iter().copied().chain(["-c", DETACHING, seconds]).map(str::to_string).collect();
        let result = tokio::time::timeout(Duration::from_secs(15), run(command, &args, options)).await.expect("the run ends");
        let pids: Vec<i32> = result.stdout.lines().filter_map(|line| line.trim().parse().ok()).collect();
        assert_eq!(pids.len(), 3, "{result:?}");
        (result, pids)
    }

    async fn assert_gone(pids: &[i32]) {
        for (pid, kind) in pids.iter().zip(["a program", "a program of the system", "a daemon"]) {
            let gone = gone(*pid).await;
            if !gone {
                // SAFETY: a process that this test started.
                unsafe { libc::kill(*pid, libc::SIGKILL) };
            }
            assert!(gone, "{kind} outlived its run");
        }
    }

    #[tokio::test]
    async fn a_process_that_left_the_group_dies_when_the_time_is_over() {
        if !have("python3") {
            return;
        }
        let (result, pids) = detach("python3", &[], "30", options(1500, 1024 * 1024)).await;
        assert!(result.timed_out);
        assert_gone(&pids).await;
    }

    #[tokio::test]
    async fn a_process_that_left_the_group_dies_with_a_run_that_ends_well() {
        if !have("python3") {
            return;
        }
        // Through a shell that becomes python, which is a new process for a Mac.
        let shell = ["-c", "exec python3 \"$@\"", "sh"];
        let (result, pids) = detach("sh", &shell, "0.3", options(20_000, 1024 * 1024)).await;
        assert_eq!(result.exit_code, Some(0));
        assert_gone(&pids).await;
    }

    #[tokio::test]
    async fn dropping_a_run_kills_its_whole_group() {
        // How a runner cancels a test build: it aborts the task, which drops
        // the run's future mid-flight.
        let (sender, receiver) = std::sync::mpsc::channel::<String>();
        let mut opts = options(30_000, 1024 * 1024);
        opts.callbacks.stdout = Some(Box::new(move |text: &str| {
            let _ = sender.send(text.to_string());
        }));
        let script = "sleep 30 & echo $!; wait";
        let task = tokio::spawn(async move { run("sh", &["-c".into(), script.into()], opts).await });
        let pid: i32 = loop {
            if let Ok(text) = receiver.try_recv() {
                break text.trim().parse().expect("pid");
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        };
        task.abort();
        let _ = task.await;
        assert!(gone(pid).await, "the grandchild outlived the dropped run");
    }

    #[tokio::test]
    async fn a_backgrounded_child_ends_the_run_at_the_drain_window() {
        // Same group this time: the drain window closes the run and the
        // group sweep takes the straggler with it, without a false timeout.
        let script = "sleep 30 & exit 0";
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run("sh", &["-c".into(), script.into()], options(30_000, 1024 * 1024)),
        )
        .await
        .expect("the run must not wait for the background child");
        assert_eq!(result.exit_code, Some(0));
        assert!(!result.timed_out);
    }

    #[tokio::test]
    async fn a_program_that_ended_in_time_is_not_out_of_time() {
        // The child holds the output, so the run waits a little for it, and
        // the time of the program is over while it does.
        let result = run("sh", &["-c".into(), "sleep 30 & sleep 0.2; exit 3".into()], options(700, 1024)).await;
        assert_eq!(result.exit_code, Some(3));
        assert!(!result.timed_out);
        assert!(result.duration_ms > 700.0, "the time was over before the run was: {}", result.duration_ms);
    }

    #[tokio::test]
    async fn a_busy_server_does_not_say_that_a_program_is_out_of_time() {
        // Something else has the only thread while the program ends and then
        // its time: the run wakes up to both, and the program was first.
        tokio::spawn(async {
            tokio::time::sleep(Duration::from_millis(50)).await;
            std::thread::sleep(Duration::from_millis(700));
        });
        let result = run("sh", &["-c".into(), "sleep 0.2; exit 3".into()], options(500, 1024)).await;
        assert_eq!(result.exit_code, Some(3));
        assert!(!result.timed_out);
    }

    #[tokio::test]
    async fn input_text_reaches_the_program_then_eof() {
        // `cat` copies stdin until EOF: it only finishes because the input
        // is closed after the text.
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run_with_stdin(
                "cat",
                &[],
                options(5_000, 1024 * 1024),
                Stdin::Text("3\n5 7 9\n".as_bytes().into()),
            ),
        )
        .await
        .expect("EOF must reach the program");
        assert_eq!(result.exit_code, Some(0));
        assert!(!result.timed_out);
        assert_eq!(result.stdout, "3\n5 7 9\n");
    }

    #[tokio::test]
    async fn without_input_the_program_reads_eof_at_once() {
        let result = run("cat", &[], options(5_000, 1024)).await;
        assert_eq!(result.exit_code, Some(0));
        assert_eq!(result.stdout, "");
    }

    #[tokio::test]
    async fn large_input_echoed_back_does_not_deadlock() {
        // Far past both pipe buffers: if the input were written inline, cat
        // would block on a full stdout while we blocked on its full stdin.
        let input: Vec<u8> = b"0123456789abcdef".repeat(32 * 1024);
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run_with_stdin("cat", &[], options(8_000, 1024 * 1024), Stdin::Text(input.clone().into())),
        )
        .await
        .expect("a large input must not deadlock the run");
        assert_eq!(result.exit_code, Some(0));
        assert_eq!(result.stdout.len(), input.len());
    }

    #[tokio::test]
    async fn a_program_that_never_reads_still_finishes() {
        // More input than a pipe holds, never read: the write ends in EPIPE
        // when the program exits, and that is not the program's failure.
        let input: Vec<u8> = vec![b'x'; 1024 * 1024];
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run_with_stdin(
                "sh",
                &["-c".into(), "echo done".into()],
                options(5_000, 1024),
                Stdin::Text(input.into()),
            ),
        )
        .await
        .expect("unread input must not hold the run");
        assert_eq!(result.exit_code, Some(0));
        assert!(!result.timed_out);
        assert_eq!(result.stdout, "done\n");
    }

    #[tokio::test]
    async fn live_input_arrives_as_typed_and_eof_ends_it() {
        // The program answers each line before the next is sent: a reply
        // only exists if the line reached it while it was still running.
        let (tx, rx) = tokio::sync::mpsc::channel(4);
        let script = "read a; echo \"got $a\"; read b; echo \"got $b\"; cat; echo end";
        let typing = tokio::spawn(async move {
            tx.send(LiveInput::Data(b"first\n".to_vec())).await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            tx.send(LiveInput::Data(b"second\n".to_vec())).await.unwrap();
            tokio::time::sleep(Duration::from_millis(100)).await;
            tx.send(LiveInput::Eof).await.unwrap();
            // Kept alive past EOF: EOF itself must close the pipe.
            tokio::time::sleep(Duration::from_secs(2)).await;
            drop(tx);
        });
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run_with_stdin(
                "sh",
                &["-c".into(), script.into()],
                options(5_000, 1024),
                Stdin::Live(rx),
            ),
        )
        .await
        .expect("EOF must end the program's read");
        assert_eq!(result.exit_code, Some(0));
        assert!(!result.timed_out);
        assert_eq!(result.stdout, "got first\ngot second\nend\n");
        typing.abort();
    }

    #[tokio::test]
    async fn quiet_fires_when_a_program_stops_writing_to_wait() {
        // A prompt, then a pause (the program waiting for an answer), then
        // more output: quiet must come in the pause, not only at the end.
        let calls = std::sync::Arc::new(std::sync::Mutex::new(Vec::<String>::new()));
        let seen = std::sync::Arc::new(std::sync::Mutex::new(String::new()));
        let mut opts = options(5_000, 1024);
        let (c, s) = (std::sync::Arc::clone(&calls), std::sync::Arc::clone(&seen));
        opts.callbacks.stdout = Some(Box::new(move |chunk: &str| s.lock().unwrap().push_str(chunk)));
        let s = std::sync::Arc::clone(&seen);
        opts.callbacks.quiet = Some(Box::new(move || c.lock().unwrap().push(s.lock().unwrap().clone())));
        let script = "printf 'Name? '; sleep 0.6; echo later";
        let result = run("sh", &["-c".into(), script.into()], opts).await;
        assert_eq!(result.exit_code, Some(0));
        let calls = calls.lock().unwrap();
        assert_eq!(calls.first().map(String::as_str), Some("Name? "), "quiet during the pause");
    }

    #[tokio::test]
    async fn live_input_closes_when_its_sender_goes() {
        let (tx, rx) = tokio::sync::mpsc::channel::<LiveInput>(1);
        drop(tx);
        let result = run_with_stdin("cat", &[], options(5_000, 1024), Stdin::Live(rx)).await;
        assert_eq!(result.exit_code, Some(0));
        assert!(!result.timed_out);
    }

    #[tokio::test]
    async fn the_output_limit_is_a_hard_cap() {
        // `yes` writes forever; the run must stop it and keep only about the
        // limit, not everything that arrived while dying.
        let result = tokio::time::timeout(
            Duration::from_secs(10),
            run("yes", &[], options(30_000, 10_000)),
        )
        .await
        .expect("the limit must end the run");
        assert_eq!(result.limit, Some("stdout"));
        assert!(
            result.stdout.len() <= 10_000 + 16 * 1024,
            "kept {} bytes for a 10000-byte limit",
            result.stdout.len()
        );
    }

    /// Writes 40 MB to fd 3 (more than twice the cap), then says so on stdout.
    const PROBE_FLOOD: &str = "yes 0123456789abcdef0123456789abcdef | head -c 40000000 >&3; echo done";

    #[tokio::test]
    async fn past_the_probe_cap_the_program_runs_on_and_fd3_keeps_draining() {
        let forwarded = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let capped = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let (forwarded_in, capped_in) = (std::sync::Arc::clone(&forwarded), std::sync::Arc::clone(&capped));
        let mut options = options(10_000, 1024);
        options.probe_fd = true;
        options.callbacks.probe = Some(Box::new(move |chunk: &[u8]| {
            forwarded_in.fetch_add(chunk.len(), std::sync::atomic::Ordering::SeqCst);
        }));
        options.callbacks.probe_capped = Some(Box::new(move || {
            capped_in.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }));
        let result = run("sh", &["-c".into(), PROBE_FLOOD.into()], options).await;
        // Not ended, not an error: the writer blocked on a pipe nobody read
        // would never have reached its `echo`.
        assert_eq!(result.exit_code, Some(0));
        assert_eq!(result.limit, None);
        assert!(!result.timed_out);
        assert_eq!(result.stdout, "done\n");
        assert_eq!(capped.load(std::sync::atomic::Ordering::SeqCst), 1);
        let kept = forwarded.load(std::sync::atomic::Ordering::SeqCst);
        assert!(kept <= 16 * 1024 * 1024 + 16 * 1024, "forwarded {kept} bytes past the cap");
    }

    /// A program that writes 20,000 short lines, with the mark of each.
    const MARKED_LINES: &str =
        r#"awk 'BEGIN { for (i = 0; i < 20000; i++) printf "line %d\n\036ATOMIS_LOG:1:2:5:1:5:n:%d\037", i, i; print "the end" }'"#;

    #[tokio::test]
    async fn the_marks_of_atomis_do_not_count_as_what_the_program_wrote() {
        // 209 KB of text, and some 800 KB with the marks.
        let result = run("sh", &["-c".into(), MARKED_LINES.into()], options(20_000, 512 * 1024)).await;
        assert_eq!((result.exit_code, result.limit), (Some(0), None));
        assert!(result.stdout.len() > 512 * 1024, "{}", result.stdout.len());
        assert!(result.stdout.ends_with("the end\n"));

        // The text alone is too much: as ever.
        let result = run("sh", &["-c".into(), MARKED_LINES.into()], options(20_000, 100 * 1024)).await;
        assert_eq!(result.limit, Some("stdout"));
    }

    #[tokio::test]
    async fn the_pipe_has_a_limit_of_its_own() {
        // Marks and no text, for ever.
        let script = r#"yes "$(printf '\036ATOMIS_LOG:1:2:5\037')" | tr -d '\n'"#;
        let result = run("sh", &["-c".into(), script.into()], options(20_000, 100 * 1024)).await;
        assert_eq!(result.limit, Some("stdout"));
        assert!(!result.timed_out);
        assert!(result.stdout.len() < 100 * 1024 * (super::PIPE_ROOM + 1), "{}", result.stdout.len());
    }

    #[tokio::test]
    async fn without_a_cap_handler_the_probe_cap_still_ends_the_run() {
        // A test runner's channel: its records are its results, and a cut
        // one would be a wrong report rather than fewer values.
        let mut options = options(10_000, 1024);
        options.probe_fd = true;
        options.callbacks.probe = Some(Box::new(|_: &[u8]| {}));
        let result = run("sh", &["-c".into(), PROBE_FLOOD.into()], options).await;
        assert_eq!(result.limit, Some("probes"));
    }

    #[tokio::test]
    async fn a_test_runner_s_channel_stops_at_one_mib() {
        // Twice the cap, a tenth of a program run's: a test runner's channel
        // gave a runaway test sixteen times what its results need.
        let mut options = options(10_000, 1024);
        options.limits = ProcessLimits::for_test_runner(10_000);
        options.probe_fd = true;
        options.callbacks.probe = Some(Box::new(|_: &[u8]| {}));
        let flood = "yes 0123456789abcdef0123456789abcdef | head -c 2200000 >&3; echo done";
        let result = run("sh", &["-c".into(), flood.into()], options).await;
        assert_eq!(result.limit, Some("probes"));
        assert_eq!(ProcessLimits::for_test_runner(0).timeout_ms, 3000);
    }

    #[tokio::test]
    async fn split_multibyte_output_survives_the_chunk_boundary() {
        if !have("python3") {
            return;
        }
        // Two explicit writes that cut the ñ in half, so the halves are
        // guaranteed to arrive in different reads.
        let script = "import os\nos.write(1, b'a' * 100 + b'\\xc3')\nos.write(1, b'\\xb1ok')\n";
        let result = run(
            "python3",
            &["-c".into(), script.into()],
            options(10_000, 1024 * 1024),
        )
        .await;
        assert_eq!(result.exit_code, Some(0));
        assert_eq!(result.stdout, format!("{}ñok", "a".repeat(100)));
    }

    #[test]
    fn a_variable_that_only_names_the_bundle_is_dropped() {
        // What actually broke Python: PYTHONHOME pointed at the AppImage,
        // where no standard library lives.
        assert_eq!(
            scrub_value("/tmp/.mount_atomisAbCdEf/usr/", BUNDLE),
            Scrubbed::Remove
        );
        assert_eq!(
            scrub_value("/tmp/.mount_atomisAbCdEf/usr/share/pyshared/:", BUNDLE),
            Scrubbed::Remove
        );
    }

    #[test]
    fn a_path_list_keeps_the_entries_pointing_elsewhere() {
        assert_eq!(
            scrub_value(
                "/tmp/.mount_atomisAbCdEf/usr/bin:/usr/bin:/home/dev/.cargo/bin",
                BUNDLE
            ),
            Scrubbed::Replace("/usr/bin:/home/dev/.cargo/bin".to_string())
        );
    }

    /// Pre-fix `std::env::vars()` panicked on the first one, and every
    /// spawn from an AppImage with such a variable failed.
    #[test]
    fn a_variable_that_is_not_utf8_is_left_alone() {
        use std::os::unix::ffi::OsStringExt;
        let mut command = tokio::process::Command::new("true");
        let vars = [
            ("ODD".into(), std::ffi::OsString::from_vec(vec![b'/', 0xff, b'x'])),
            ("PYTHONHOME".into(), "/tmp/.mount_atomisAbCdEf/usr/".into()),
        ];
        super::scrub_bundle_vars(&mut command, BUNDLE, vars.into_iter());
        let set: Vec<_> = command.as_std().get_envs().map(|(key, value)| (key.to_owned(), value.map(ToOwned::to_owned))).collect();
        assert_eq!(set, [("PYTHONHOME".into(), None)]);
    }

    #[test]
    fn everything_else_is_left_alone() {
        assert_eq!(scrub_value("/usr/bin:/bin", BUNDLE), Scrubbed::Untouched);
        assert_eq!(scrub_value("", BUNDLE), Scrubbed::Untouched);
    }
}
