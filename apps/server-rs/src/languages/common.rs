//! Shared runner phases: the per-file instrumentation loop (identical across
//! languages in the Node server) and the instrumented-program execution with
//! marker parsing + probe NDJSON.

use crate::exec::beneath;
use std::collections::HashMap;

use tokio_util::sync::CancellationToken;

use crate::languages::markers::MarkerParser;
use crate::languages::ndjson::ProbeReader;
use crate::protocol::{
    AppDiagnostic, OutputCategory, ProbeDescriptor, RunResult, Severity, Stream, TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::languages::instrument_cache;
use crate::exec::supervisor::{self, ProcessLimits, ProcessResult, RunOptions, StreamCallbacks};

use crate::languages::runtime::{Events, InstrumentationOutput, ProbeForwarder, RunnerEvent};

pub struct InstrumentConfig<'a> {
    /// Diagnostic `source` name, e.g. "runzig-instrument".
    pub source_name: &'static str,
    /// Files matching are instrumented; others are copied verbatim.
    pub instruments: &'a (dyn Fn(&str) -> bool + Sync),
    /// Command to spawn: e.g. `(instrumenter, [])` or `("node", [script])`.
    pub command: String,
    pub command_prefix_args: Vec<String>,
    /// Extra per-file flags (e.g. `--entry` for main.rs, `--lang c`).
    pub extra_args: &'a (dyn Fn(&str) -> Vec<String> + Sync),
    pub timeout_ms: u64,
    /// A long-lived worker for this instrumenter, tried before spawning
    /// `command` per file (see `instrument_worker`). It gets the
    /// `extra_args` as a list.
    pub worker: Option<crate::languages::instrument_worker::WorkerSpec>,
}

pub struct InstrumentOutcome {
    pub probes: Vec<ProbeDescriptor>,
    pub diagnostics: Vec<AppDiagnostic>,
    pub file_ids: HashMap<u32, String>,
    pub cancelled: bool,
    pub duration_ms: f64,
}

fn instrument_error(source_name: &str, path: &str, message: &str) -> AppDiagnostic {
    AppDiagnostic {
        message: message.to_string(),
        path: Some(format!("src/{path}")),
        severity: Severity::Error,
        line: 1,
        column: 1,
        end_line: None,
        end_column: None,
        code: None,
        source: Some(source_name.to_string()),
    }
}

/// What an instrumenter may answer. A probe is about 235 bytes of JSON for
/// a `let` of ten: with 1 MiB, a file of 4,500 of them was refused, far
/// below the 1 MiB of source that the instrumenters take.
pub const INSTRUMENTER_STDOUT: usize = 64 * 1024 * 1024;

pub async fn instrument_files(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: &CancellationToken,
    events: &Events,
    config: InstrumentConfig<'_>,
) -> InstrumentOutcome {
    let mut outcome = InstrumentOutcome {
        probes: Vec::new(),
        diagnostics: Vec::new(),
        file_ids: HashMap::new(),
        cancelled: false,
        duration_ms: 0.0,
    };
    let mut file_id: u32 = 0;
    // An instrumenter that works inside the session reads other files than
    // the one it is given: its copies are not kept.
    let keeps = config.worker.as_ref().is_none_or(|worker| !worker.per_session);
    let tool = tool_of(&config);
    instrument_cache::begin(&session.root, snapshot.files.iter().map(|file| file.path.as_str()));
    for file in &snapshot.files {
        let source_path = session.root.join("src").join(&file.path);
        let output_path = session.root.join("generated").join(&file.path);
        if let Some(parent) = output_path.parent() {
            let _ = beneath::create_dir_all(&session.root, parent).await;
        }
        if !(config.instruments)(&file.path) {
            let _ = beneath::copy_within(&session.root, &source_path, &output_path).await;
            continue;
        }
        file_id += 1;
        outcome
            .file_ids
            .insert(file_id, format!("src/{}", file.path));
        let source_map_path = session
            .root
            .join("generated")
            .join(format!(".atomis-{file_id}.json"));
        // What the file was, and all that its copy depends on besides it.
        let mut identity = vec![tool.clone(), file.uri.clone(), file_id.to_string(), settings.auto_inspect.to_string()];
        identity.extend((config.extra_args)(&file.path));
        identity.extend(settings.manual_probe_ids.iter().cloned());
        let source = if keeps { read_text(&session.root, &source_path).await } else { None };
        if let Some(source) = &source {
            let started = std::time::Instant::now();
            if let Some(kept) = instrument_cache::find(&session.root, &file.path, &identity, source) {
                if write_private(&session.root, &output_path, &kept.generated).await.is_ok() {
                    outcome.duration_ms += started.elapsed().as_secs_f64() * 1000.0;
                    record_answer(&mut outcome, &config, &file.path, &kept.answer);
                    continue;
                }
            }
        }
        // Held until the CLI below is done: the bound on CLIs started
        // because the worker was busy.
        let mut _fallback = None;
        if let Some(spec) = &config.worker {
            let started = std::time::Instant::now();
            match instrument_with_worker(
                spec,
                session,
                &source_path,
                &output_path,
                &source_map_path,
                file,
                file_id,
                snapshot.version,
                settings,
                &(config.extra_args)(&file.path),
            )
            .await
            {
                Ok(json) => {
                    outcome.duration_ms += started.elapsed().as_secs_f64() * 1000.0;
                    if cancel.is_cancelled() {
                        outcome.cancelled = true;
                        return outcome;
                    }
                    let answer = record_metadata(&mut outcome, &config, &file.path, &json, snapshot.version);
                    keep_copy(session, &file.path, identity, source, answer).await;
                    continue;
                }
                Err(fallback) => _fallback = Some(fallback),
            }
        }
        let mut args = config.command_prefix_args.clone();
        args.extend((config.extra_args)(&file.path));
        args.extend([
            "--input".to_string(),
            source_path.to_string_lossy().into_owned(),
            "--output".to_string(),
            output_path.to_string_lossy().into_owned(),
            "--source-map".to_string(),
            source_map_path.to_string_lossy().into_owned(),
            "--uri".to_string(),
            file.uri.clone(),
            "--version".to_string(),
            snapshot.version.to_string(),
            "--file-id".to_string(),
            file_id.to_string(),
        ]);
        if !settings.auto_inspect {
            args.push("--no-auto-inspect".to_string());
        }
        for id in &settings.manual_probe_ids {
            args.push("--manual".to_string());
            args.push(id.clone());
        }
        let instrument = supervisor::run(
            &config.command,
            &args,
            RunOptions {
                cwd: session.root.clone(),
                limits: ProcessLimits::new(config.timeout_ms, INSTRUMENTER_STDOUT, 512 * 1024),
                cancel: cancel.clone(),
                probe_fd: false,
                // The node instrumenters spend more time loading their parser
                // than parsing: ~170ms of the ~186ms a TS run charges for
                // instrumentation, on every keystroke. V8's compile cache
                // halves that. It lives inside the workspace because that is
                // what the sandbox lets a session write, and because a cache
                // shared between sessions is a cache one session can poison.
                env: vec![(
                    "NODE_COMPILE_CACHE".to_string(),
                    session
                        .root
                        .join(".node-compile-cache")
                        .to_string_lossy()
                        .into_owned(),
                )],
                sandbox: session.sandbox(settings),
                callbacks: StreamCallbacks::default(),
            },
        )
        .await;
        outcome.duration_ms += instrument.duration_ms;
        if instrument.cancelled || cancel.is_cancelled() {
            outcome.cancelled = true;
            return outcome;
        }
        if instrument.exit_code != Some(0) {
            let _ = events.send(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: instrument.stderr.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
            outcome.diagnostics.push(instrument_error(
                config.source_name,
                &file.path,
                "Instrumentation failed",
            ));
            continue;
        }
        let answer = record_metadata(&mut outcome, &config, &file.path, &instrument.stdout, snapshot.version);
        keep_copy(session, &file.path, identity, source, answer).await;
    }
    outcome
}

/// The instrumenter and when it was built, so that one that is new does not
/// give the copies of the old one. A name without a folder (`node`) has a
/// worker, which is as old as the server.
fn tool_of(config: &InstrumentConfig<'_>) -> String {
    let built = std::fs::metadata(&config.command).and_then(|file| file.modified()).ok();
    format!("{} {:?} {built:?}", config.command, config.command_prefix_args)
}

async fn read_text(root: &std::path::Path, path: &std::path::Path) -> Option<String> {
    String::from_utf8(beneath::read(root, path).await.ok()?).ok()
}

/// Keeps the copy that was made of `source`, unless the file is another by
/// now: the instrumenter may have read that one.
async fn keep_copy(
    session: &Session,
    path: &str,
    identity: Vec<String>,
    source: Option<String>,
    answer: Option<InstrumentationOutput>,
) {
    let (Some(source), Some(answer)) = (source, answer) else { return };
    if answer.generated_path.is_none() {
        return;
    }
    let Some(generated) = read_text(&session.root, &session.root.join("generated").join(path)).await else { return };
    if read_text(&session.root, &session.root.join("src").join(path)).await.as_ref() == Some(&source) {
        instrument_cache::keep(&session.root, path, instrument_cache::Kept { identity, source, generated, answer });
    }
}

/// Reads one file's instrumenter answer into the outcome: its probes, or
/// the reason it produced none. Gives back an answer that could be read.
fn record_metadata(
    outcome: &mut InstrumentOutcome,
    config: &InstrumentConfig<'_>,
    path: &str,
    stdout: &str,
    version: u64,
) -> Option<InstrumentationOutput> {
    let metadata: InstrumentationOutput = match serde_json::from_str(stdout) {
        Ok(metadata) => metadata,
        Err(error) => {
            outcome.diagnostics.push(instrument_error(
                config.source_name,
                path,
                &format!("Invalid instrumenter response: {error}"),
            ));
            return None;
        }
    };
    if metadata.protocol_version != 1 || metadata.document_version != version {
        outcome.diagnostics.push(instrument_error(
            config.source_name,
            path,
            "Instrumenter protocol/version mismatch",
        ));
        return None;
    }
    record_answer(outcome, config, path, &metadata);
    Some(metadata)
}

fn record_answer(outcome: &mut InstrumentOutcome, config: &InstrumentConfig<'_>, path: &str, metadata: &InstrumentationOutput) {
    outcome.probes.extend(metadata.probes.iter().map(|probe| ProbeDescriptor {
        path: Some(format!("src/{path}")),
        ..probe.clone()
    }));
    if metadata.generated_path.is_none() {
        outcome
            .diagnostics
            .extend(metadata.parse_diagnostics.iter().map(|item| AppDiagnostic {
                message: item.message.clone(),
                path: Some(format!("src/{path}")),
                severity: Severity::Error,
                line: item.line.unwrap_or(1),
                column: item.column.unwrap_or(1),
                end_line: None,
                end_column: None,
                code: None,
                source: Some(config.source_name.to_string()),
            }));
    }
}

/// One file through the instrumenter worker, writing what the CLI would
/// have written. `Err`: the worker could not do it; use the CLI, holding
/// the fallback while it runs.
#[expect(clippy::too_many_arguments, reason = "one per-file request; splitting it is MYP-878's runner refactor")]
async fn instrument_with_worker(
    spec: &crate::languages::instrument_worker::WorkerSpec,
    session: &crate::domain::session::Session,
    source_path: &std::path::Path,
    output_path: &std::path::Path,
    source_map_path: &std::path::Path,
    file: &crate::protocol::ProjectFile,
    file_id: u32,
    version: u64,
    settings: &SessionSettings,
    args: &[String],
) -> Result<String, crate::languages::instrument_worker::CliFallback> {
    use crate::languages::instrument_worker::CliFallback;
    // The CLI refuses anything over 1 MiB with a message; let it.
    let source = beneath::read_text(&session.root, source_path).await.map_err(|_| CliFallback::default())?;
    if source.len() > 1024 * 1024 {
        return Err(CliFallback::default());
    }
    let output = output_path.to_string_lossy();
    let source_map = source_map_path.to_string_lossy();
    let input_path = source_path.to_string_lossy();
    let sandbox = session.sandbox(settings);
    let answer = crate::languages::instrument_worker::instrument(
        spec,
        &session.id,
        sandbox.as_ref(),
        &crate::languages::instrument_worker::Request {
            source: &source,
            input_path: &input_path,
            lang: spec.lang,
            uri: &file.uri,
            version,
            file_id,
            auto_inspect: settings.auto_inspect,
            manual: &settings.manual_probe_ids,
            output: &output,
            source_map: &source_map,
            args,
        },
    )
    .await?;
    if let Some(generated) = &answer.generated {
        write_private(&session.root, output_path, generated).await.map_err(|_| CliFallback::default())?;
        write_private(&session.root, source_map_path, &answer.json).await.map_err(|_| CliFallback::default())?;
    }
    Ok(answer.json)
}

/// Owner-only, like the instrumenters' own writes, and never through a
/// link the program left in `generated/`.
async fn write_private(root: &std::path::Path, path: &std::path::Path, text: &str) -> std::io::Result<()> {
    beneath::write(root, path, text, Some(0o600)).await
}

/// A parser lock: a panic while one was held already failed the run.
pub(crate) fn lock_parser<'m, 'p>(parser: &'m std::sync::Mutex<MarkerParser<'p>>) -> std::sync::MutexGuard<'m, MarkerParser<'p>> {
    parser.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

/// A run's probe reader: fed by the fd-3 callback, and truncated by the one
/// the supervisor calls when fd 3 passes its byte cap — hence the lock.
/// Either cap, by bytes or by count, sends the truncation notice once.
pub(crate) fn probe_reader<'a>(
    forwarder: &'a mut ProbeForwarder,
    events: &Events,
) -> std::sync::Mutex<ProbeReader<'a>> {
    let notice = events.clone();
    std::sync::Mutex::new(
        ProbeReader::new(Box::new(move |event| forwarder.forward(event))).on_truncated(Box::new(
            move || {
                let _ = notice.send(crate::languages::runtime::probes_truncated_notice());
            },
        )),
    )
}

pub(crate) fn lock_reader<'m, 'p>(reader: &'m std::sync::Mutex<ProbeReader<'p>>) -> std::sync::MutexGuard<'m, ProbeReader<'p>> {
    reader.lock().unwrap_or_else(std::sync::PoisonError::into_inner)
}

pub struct ExecuteConfig {
    pub command: String,
    pub sandbox: Option<std::sync::Arc<crate::exec::sandbox::SandboxPolicy>>,
    pub args: Vec<String>,
    pub cwd: std::path::PathBuf,
    pub env: Vec<(String, String)>,
    pub timeout_ms: u64,
    /// Whether stdout runs through the marker parser (non-zig languages log
    /// through stdout too); zig streams stdout as plain program output.
    pub parse_stdout_markers: bool,
    /// The session's Input text, for the program to read on stdin.
    pub stdin: supervisor::Stdin,
}

pub struct ExecuteOutcome {
    pub result: ProcessResult,
    pub probe_error: Option<String>,
}

/// Runs the instrumented program with the probe pipe on fd 3, the stderr
/// (and optionally stdout) marker parsers, and per-probe counting.
pub async fn execute_program(
    probes: &[ProbeDescriptor],
    file_ids: &HashMap<u32, String>,
    cancel: &CancellationToken,
    events: &Events,
    config: ExecuteConfig,
) -> ExecuteOutcome {
    let mut forwarder = ProbeForwarder::new(probes, events.clone());
    let stdout_events = events.clone();
    let stdout_parser = MarkerParser::new(
        Stream::Stdout,
        false,
        file_ids.clone(),
        Box::new(move |stream, chunk, category, location| {
            let _ = stdout_events.send(RunnerEvent::Output {
                stream,
                chunk: chunk.to_string(),
                category,
                source_location: location,
            });
        }),
    );
    let stderr_events = events.clone();
    let stderr_parser = MarkerParser::new(
        Stream::Stderr,
        true,
        file_ids.clone(),
        Box::new(move |stream, chunk, category, location| {
            let _ = stderr_events.send(RunnerEvent::Output {
                stream,
                chunk: chunk.to_string(),
                category,
                source_location: location,
            });
        }),
    );
    let plain_events = events.clone();
    // Shared by the stream callbacks and the quiet one, which releases what
    // both hold back once the program stops writing: a prompt waiting for
    // input, but just as much `print("computing…")` before a long sleep, or
    // a server's last startup line. Only interactive runs had it, and every
    // other run showed its latest line late — or, for a server, never.
    let stdout_parser = std::sync::Mutex::new(stdout_parser);
    let stderr_parser = std::sync::Mutex::new(stderr_parser);
    let (result, probe_error) = {
        let probe_reader = probe_reader(&mut forwarder, events);
        let stdout_ref = &stdout_parser;
        let stderr_ref = &stderr_parser;
        let reader_ref = &probe_reader;
        let parse_stdout = config.parse_stdout_markers;
        let result = supervisor::run_with_stdin(
            &config.command,
            &config.args,
            RunOptions {
                cwd: config.cwd,
                limits: ProcessLimits::new(config.timeout_ms, 512 * 1024, 512 * 1024),
                cancel: cancel.clone(),
                probe_fd: true,
                env: config.env,
                sandbox: config.sandbox,
                callbacks: StreamCallbacks {
                    stdout: Some(Box::new(move |chunk: &str| {
                        if parse_stdout {
                            lock_parser(stdout_ref).push(chunk);
                        } else {
                            let _ = plain_events.send(RunnerEvent::Output {
                                stream: Stream::Stdout,
                                chunk: chunk.to_string(),
                                category: OutputCategory::Program,
                                source_location: None,
                            });
                        }
                    })),
                    stderr: Some(Box::new(move |chunk: &str| lock_parser(stderr_ref).push(chunk))),
                    probe: Some(Box::new(move |chunk: &[u8]| lock_reader(reader_ref).push(chunk))),
                    probe_capped: Some(Box::new(move || lock_reader(reader_ref).truncate())),
                    quiet: Some(Box::new(move || {
                        lock_parser(stdout_ref).release();
                        lock_parser(stderr_ref).release();
                    })),
                },
            },
            config.stdin,
        )
        .await;
        let mut probe_reader = lock_reader(&probe_reader);
        probe_reader.end();
        (result, probe_reader.error.clone())
    };
    lock_parser(&stdout_parser).flush();
    lock_parser(&stderr_parser).flush();
    ExecuteOutcome {
        result,
        probe_error,
    }
}

/// The shared post-execution ladder: cancelled → timed_out → limit/probe
/// error. Returns Some(outcome) when the run terminates here.
pub fn classify_execution(
    metrics: &mut RunResult,
    execution: &ExecuteOutcome,
    cancel: &CancellationToken,
) -> Option<crate::languages::runtime::RunnerOutcome> {
    let result = &execution.result;
    metrics.execution_ms = result.duration_ms;
    metrics.exit_code = result.exit_code;
    metrics.signal = result.signal.clone();
    metrics.timed_out = result.timed_out;
    metrics.cancelled = result.cancelled;
    if result.cancelled || cancel.is_cancelled() {
        metrics.reason = Some("cancelled".to_string());
        return Some(crate::languages::runtime::RunnerOutcome {
            result: metrics.clone(),
            terminal_state: crate::languages::runtime::TerminalState::Cancelled,
        });
    }
    if let Some(error) = &result.start_error {
        metrics.reason = Some(error.clone());
        return Some(crate::languages::runtime::RunnerOutcome {
            result: metrics.clone(),
            terminal_state: crate::languages::runtime::TerminalState::RuntimeError,
        });
    }
    if result.timed_out {
        metrics.reason = Some("execution timeout".to_string());
        return Some(crate::languages::runtime::RunnerOutcome {
            result: metrics.clone(),
            terminal_state: crate::languages::runtime::TerminalState::TimedOut,
        });
    }
    if result.limit.is_some() || execution.probe_error.is_some() {
        metrics.reason = Some(
            execution
                .probe_error
                .clone()
                .unwrap_or_else(|| format!("{} limit exceeded", result.limit.unwrap_or("runtime"))),
        );
        return Some(crate::languages::runtime::RunnerOutcome {
            result: metrics.clone(),
            terminal_state: crate::languages::runtime::TerminalState::RuntimeError,
        });
    }
    None
}

/// Why a compile-phase process failed, shared by every compiled runner.
///
/// A timeout must say so: `exit_code: None` with no limit used to fall into
/// "compiler error", so a first cold build that outlived its budget showed
/// an empty diagnostics panel instead of the one word that explained it.
/// The caller also copies `timed_out` into its metrics — only the execution
/// phase used to, and the UI trusted it.
///
/// A compiler that never started — missing from PATH, or a sandbox that
/// could not be set up — is not a "compiler error": the OS error says what
/// is wrong, and it is not something the program can fix.
pub fn compile_failure_reason(compile: &ProcessResult) -> String {
    if let Some(error) = &compile.start_error {
        error.clone()
    } else if let Some(limit) = compile.limit {
        format!("{limit} output limit exceeded")
    } else if compile.timed_out {
        "compilation timed out".to_string()
    } else {
        "compiler error".to_string()
    }
}

pub fn truncate_chars(text: &str, max: usize) -> String {
    text.chars().take(max).collect()
}

/// The last `max` characters, for text whose end is the interesting part.
pub fn tail_chars(text: &str, max: usize) -> String {
    let total = text.chars().count();
    text.chars().skip(total.saturating_sub(max)).collect()
}

/// What to show for a test the process died in the middle of.
///
/// Per-test stderr is whatever arrived between the runner's start and result
/// records — but those records travel down a different pipe than stderr, and
/// the two are read in whatever order the kernel makes ready. When a test
/// aborts, the assertion glibc prints can be read *before* the start record
/// that clears the buffer, and the one line explaining the failure is thrown
/// away: the drawer then shows a failing test with nothing under it.
///
/// The process's whole stderr survives that race, so it stands in. Noisier
/// than the per-test slice, and infinitely better than silence.
pub fn aborted_message(per_test: &str, whole_run: &str) -> Option<String> {
    let per_test = per_test.trim();
    if !per_test.is_empty() {
        return Some(truncate_chars(per_test, 1200));
    }
    let whole_run = whole_run.trim();
    if whole_run.is_empty() {
        return None;
    }
    Some(tail_chars(whole_run, 1200))
}

/// The files of the project, as a crash report or compiler names them:
/// under the session root (absolute, possibly as a `file://` URL) or
/// relative to it, in `generated/` (the instrumented copy) or `src/`.
/// Anything else — the toolchain's own `…/go/src/runtime/sema.go`, rustc's
/// `library/alloc/src/raw_vec/mod.rs`, a header in `/usr/include` — is not
/// the project, however much of its path looks like it.
pub struct ProjectPaths<'a> {
    /// The root as given and as the filesystem resolves it (node reports
    /// real paths).
    roots: Vec<String>,
    files: &'a [crate::protocol::ProjectFile],
}

impl<'a> ProjectPaths<'a> {
    pub fn new(root: &std::path::Path, files: &'a [crate::protocol::ProjectFile]) -> Self {
        let mut roots = vec![root.to_string_lossy().trim_end_matches('/').to_string()];
        if let Ok(real) = std::fs::canonicalize(root) {
            let real = real.to_string_lossy().trim_end_matches('/').to_string();
            if !roots.contains(&real) {
                roots.push(real);
            }
        }
        ProjectPaths { roots, files }
    }

    /// `src/<path>` of the project file `path` names, if it names one.
    pub fn file(&self, path: &str) -> Option<String> {
        let normalized = path.replace('\\', "/");
        // A file URL spells `José` and `My Projects` percent-encoded.
        let decoded = normalized.strip_prefix("file://").map(|url| percent_decode(url).unwrap_or_else(|| url.to_string()));
        let normalized = decoded.as_deref().unwrap_or(&normalized);
        let relative = if normalized.starts_with('/') {
            self.roots
                .iter()
                .find_map(|root| normalized.strip_prefix(root.as_str())?.strip_prefix('/'))?
        } else {
            normalized.strip_prefix("./").unwrap_or(normalized)
        };
        let rest = relative
            .strip_prefix("generated/")
            .or_else(|| relative.strip_prefix("src/"))?;
        self.files.iter().any(|file| file.path == rest).then(|| format!("src/{rest}"))
    }
}

/// `%XX` escapes decoded; `None` when they do not make UTF-8.
fn percent_decode(text: &str) -> Option<String> {
    let bytes = text.as_bytes();
    let mut decoded = Vec::with_capacity(bytes.len());
    let mut index = 0;
    while index < bytes.len() {
        if bytes[index] == b'%' {
            let hex = text.get(index + 1..index + 3)?;
            decoded.push(u8::from_str_radix(hex, 16).ok()?);
            index += 3;
        } else {
            decoded.push(bytes[index]);
            index += 1;
        }
    }
    String::from_utf8(decoded).ok()
}

/// A path as node's `pathToFileURL` writes it.
fn percent_encode(path: &str) -> String {
    let mut encoded = String::with_capacity(path.len());
    for byte in path.bytes() {
        if byte.is_ascii_graphic() && !b"\"#<>?`{}%\\^|[]".contains(&byte) {
            encoded.push(byte as char);
        } else {
            encoded.push_str(&format!("%{byte:02X}"));
        }
    }
    encoded
}

/// Where a crash report points into the project: the earliest place in
/// `text` that spells one of the project's files (one of `extensions`, a
/// regex-free `|` list such as `"ts|js"`) under the session root — plain,
/// or as a percent-encoded file URL — or relative as `generated/…` /
/// `src/…`, followed by `:line[:column]`. The first match anywhere used to
/// win, and a Go deadlock's first frame is in the runtime; reading only up
/// to whitespace lost every location under a root like `My Projects`.
pub fn crash_location(
    text: &str,
    root: &std::path::Path,
    files: &[crate::protocol::ProjectFile],
    extensions: &str,
) -> Option<(String, u32, Option<u32>)> {
    let project = ProjectPaths::new(root, files);
    let extensions: Vec<&str> = extensions.split('|').collect();
    let mut best: Option<(usize, usize, String, u32, Option<u32>)> = None;
    // Each place that has a column: node's first line has none, and the
    // stack under it says the same place with one.
    let mut with_column: Vec<(usize, String, u32, u32)> = Vec::new();
    for file in files {
        let has_extension = file
            .path
            .rsplit_once('.')
            .is_some_and(|(_, extension)| extensions.contains(&extension));
        if !has_extension {
            continue;
        }
        let mut spellings: Vec<String> = Vec::new();
        for directory in ["generated", "src"] {
            for root in &project.roots {
                spellings.push(format!("{root}/{directory}/{}", file.path));
                spellings.push(percent_encode(&format!("{root}/{directory}/{}", file.path)));
            }
            spellings.push(format!("{directory}/{}", file.path));
            spellings.push(format!("./{directory}/{}", file.path));
        }
        for spelling in &spellings {
            for (position, _) in text.match_indices(spelling.as_str()) {
                let before = &text[..position];
                // Not the tail of some other path (`/other/src/main.go`).
                let starts_a_path = before.ends_with("file://")
                    || before.chars().next_back().is_none_or(|c| !(c.is_alphanumeric() || "/._-~%".contains(c)));
                if !starts_a_path {
                    continue;
                }
                let Some((line, column)) = line_and_column(&text[position + spelling.len()..]) else {
                    continue;
                };
                if let Some(column) = column {
                    with_column.push((position, format!("src/{}", file.path), line, column));
                }
                let better = best.as_ref().is_none_or(|(at, length, ..)| {
                    position < *at || (position == *at && spelling.len() > *length)
                });
                if better {
                    best = Some((position, spelling.len(), format!("src/{}", file.path), line, column));
                }
            }
        }
    }
    let (_, _, path, line, column) = best?;
    let column = column.or_else(|| {
        let same = with_column.iter().filter(|(_, other, at, _)| *other == path && *at == line);
        same.min_by_key(|(position, ..)| *position).map(|(_, _, _, column)| *column)
    });
    Some((path, line, column))
}

/// `:line[:column]` at the start of `rest`.
fn line_and_column(rest: &str) -> Option<(u32, Option<u32>)> {
    let digits = |text: &str| -> Option<(u32, usize)> {
        let length = text.bytes().take_while(u8::is_ascii_digit).count();
        Some((text[..length].parse().ok()?, length))
    };
    let after = rest.strip_prefix(':')?;
    let (line, length) = digits(after)?;
    let column = after[length..].strip_prefix(':').and_then(digits).map(|(column, _)| column);
    Some((line, column))
}

/// How a compiler counts columns.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum ColumnUnit {
    /// UTF-8 bytes: go, clang, zig.
    Bytes,
    /// Unicode scalar values: rustc.
    CodePoints,
    /// The editor's own: node.
    Utf16,
    /// The columns of a terminal: a panic of Rust, whose compiler counts
    /// characters in its messages.
    Display,
}

impl ColumnUnit {
    fn size(self, c: char) -> usize {
        match self {
            ColumnUnit::Bytes => c.len_utf8(),
            ColumnUnit::CodePoints => 1,
            ColumnUnit::Utf16 => c.len_utf16(),
            ColumnUnit::Display => display_width(c),
        }
    }
}

/// The width that rustc gives a character: 4 for a tab, 2 for the wide ones
/// of East Asia and the emoji, and none for what is drawn over another.
/// Without the tables of a crate, so a rare one can be a column off.
fn display_width(c: char) -> usize {
    match u32::from(c) {
        0x09 => 4,
        0x0300..=0x036f | 0x200b..=0x200f | 0x20d0..=0x20ff | 0xfe00..=0xfe0f => 0,
        0x1100..=0x115f
        | 0x2e80..=0x303e
        | 0x3041..=0xa4cf
        | 0xac00..=0xd7a3
        | 0xf900..=0xfaff
        | 0xfe30..=0xfe6f
        | 0xff00..=0xff60
        | 0xffe0..=0xffe6
        | 0x1f300..=0x1f64f
        | 0x1f680..=0x1f6ff
        | 0x1f900..=0x1f9ff
        | 0x1fa70..=0x1faff
        | 0x20000..=0x3fffd => 2,
        _ => 1,
    }
}

/// Which characters of `generated` are the characters of `source`, for a
/// line the instrumenter only inserted into: `map[g]` is the index in
/// `source` of the first source character at or after generated index `g`.
///
/// The longest common subsequence, and among those the one in the fewest
/// runs: a plain LCS is free to take the `f` of `fmt` from a probe id
/// spliced in before it (`"28df…"`), which moves a column by one. The
/// user's text stays in whole pieces and the insertions fall between them.
/// `None` when the line is too long to align cheaply.
fn align_inserted(generated: &[char], source: &[char]) -> Option<Vec<usize>> {
    let (g_len, s_len) = (generated.len(), source.len());
    let width = s_len + 1;
    if (g_len + 1).saturating_mul(width) > 1_000_000 {
        return None;
    }
    // A match is worth more than any number of runs can cost.
    let match_value = s_len as i64 + 2;
    // best[c][g * width + s]: the best score of generated[g..] against
    // source[s..], `c` = 1 when the pair just before was matched (so a
    // match here continues its run rather than starting one).
    let mut best = [vec![0i64; (g_len + 1) * width], vec![0i64; (g_len + 1) * width]];
    let at = |g: usize, s: usize| g * width + s;
    for g in (0..g_len).rev() {
        for s in (0..s_len).rev() {
            let skip = best[0][at(g + 1, s)].max(best[0][at(g, s + 1)]);
            for continuing in 0..2 {
                let take = (generated[g] == source[s]).then(|| {
                    match_value - if continuing == 1 { 0 } else { 1 } + best[1][at(g + 1, s + 1)]
                });
                best[continuing][at(g, s)] = take.map_or(skip, |take| take.max(skip));
            }
        }
    }
    let mut map = vec![s_len; g_len + 1];
    let (mut g, mut s, mut continuing) = (0, 0, 0);
    while g < g_len && s < s_len {
        let here = best[continuing][at(g, s)];
        let take = (generated[g] == source[s])
            .then(|| match_value - if continuing == 1 { 0 } else { 1 } + best[1][at(g + 1, s + 1)]);
        if take == Some(here) {
            map[g] = s;
            g += 1;
            s += 1;
            continuing = 1;
        } else if best[0][at(g + 1, s)] == here {
            map[g] = s;
            g += 1;
            continuing = 0;
        } else {
            s += 1;
            continuing = 0;
        }
    }
    Some(map)
}

/// [`align_inserted`], affordable for any line: one too long to align whole
/// is lined up on the text it has once in each line, extended to whole
/// runs, and the pieces between those runs are aligned on their own.
/// Mapping a whole long middle to where it starts instead put `nope` after
/// a probe before a long string and a print around the call at column 10
/// rather than 1229.
///
/// The text both lines start and end with is lined up first, in linear
/// time: on a line too long even to look for unique text in, the middle
/// alone falls back, and an error after it keeps its column.
fn align_line(generated: &[char], source: &[char]) -> Vec<usize> {
    if let Some(map) = align_inserted(generated, source) {
        return map;
    }
    let (g_len, s_len) = (generated.len(), source.len());
    let prefix = generated.iter().zip(source).take_while(|(g, s)| g == s).count();
    let suffix = generated[prefix..]
        .iter()
        .rev()
        .zip(source[prefix..].iter().rev())
        .take_while(|(g, s)| g == s)
        .count();
    let mut map = vec![s_len; g_len + 1];
    for (g, column) in map.iter_mut().enumerate().take(prefix) {
        *column = g;
    }
    for (g, column) in map.iter_mut().enumerate().take(g_len).skip(g_len - suffix) {
        *column = s_len - (g_len - g);
    }
    align_span(&generated[prefix..g_len - suffix], &source[prefix..s_len - suffix], prefix, prefix, &mut map, 0);
    map
}

/// Fills `map[g_at..g_at + generated.len()]` for this piece of the two
/// lines, which starts at `s_at` in the source.
fn align_span(generated: &[char], source: &[char], g_at: usize, s_at: usize, map: &mut [usize], depth: u32) {
    /// A piece left between two runs is aligned again on what is unique to
    /// it; past this, it maps to where it starts.
    const MAX_DEPTH: u32 = 4;
    /// Lines past this many characters are not worth the work.
    const MAX_CHARS: usize = 1 << 18;
    if let Some(local) = align_inserted(generated, source) {
        for (g, s) in local.into_iter().take(generated.len()).enumerate() {
            map[g_at + g] = s_at + s;
        }
        return;
    }
    let anchors = if depth < MAX_DEPTH && generated.len().max(source.len()) <= MAX_CHARS {
        unique_anchors(generated, source)
    } else {
        Vec::new()
    };
    let (mut g_done, mut s_done) = (0, 0);
    for (g, s) in anchors {
        if g < g_done || s < s_done {
            continue; // inside the run an earlier anchor grew into
        }
        let (mut g_start, mut s_start) = (g, s);
        while g_start > g_done && s_start > s_done && generated[g_start - 1] == source[s_start - 1] {
            g_start -= 1;
            s_start -= 1;
        }
        let (mut g_end, mut s_end) = (g, s);
        while g_end < generated.len() && s_end < source.len() && generated[g_end] == source[s_end] {
            g_end += 1;
            s_end += 1;
        }
        align_span(&generated[g_done..g_start], &source[s_done..s_start], g_at + g_done, s_at + s_done, map, depth + 1);
        for offset in 0..g_end - g_start {
            map[g_at + g_start + offset] = s_at + s_start + offset;
        }
        (g_done, s_done) = (g_end, s_end);
    }
    if (g_done, s_done) == (0, 0) {
        // Nothing to hold on to: past the text both start with, the piece
        // maps to where that text ends.
        let prefix = generated.iter().zip(source).take_while(|(g, s)| g == s).count();
        for (offset, column) in map[g_at..g_at + generated.len()].iter_mut().enumerate() {
            *column = s_at + offset.min(prefix);
        }
        return;
    }
    align_span(&generated[g_done..], &source[s_done..], g_at + g_done, s_at + s_done, map, depth + 1);
}

/// Where the text each line has exactly once (in stretches of a few
/// characters, so not a probe id's digit) sits in both, as (index in
/// `generated`, index in `source`) in line order: the longest chain of them
/// that is in the same order in both lines, as patience diff picks its
/// lines.
fn unique_anchors(generated: &[char], source: &[char]) -> Vec<(usize, usize)> {
    const WIDTH: usize = 8;
    const BASE: u64 = 0x100_0000_01b3;
    // Each WIDTH-character window's hash, and where it is when it is there
    // only once (`None` when more than once).
    let once = |text: &[char]| -> HashMap<u64, Option<usize>> {
        let mut seen: HashMap<u64, Option<usize>> = HashMap::new();
        let high = (1..WIDTH).fold(1u64, |power, _| power.wrapping_mul(BASE));
        let mut hash = 0u64;
        for (i, &c) in text.iter().enumerate() {
            if i >= WIDTH {
                hash = hash.wrapping_sub(u64::from(text[i - WIDTH]).wrapping_mul(high));
            }
            hash = hash.wrapping_mul(BASE).wrapping_add(u64::from(c));
            if i + 1 >= WIDTH {
                let start = i + 1 - WIDTH;
                seen.entry(hash).and_modify(|at| *at = None).or_insert(Some(start));
            }
        }
        seen
    };
    let in_source = once(source);
    let mut pairs: Vec<(usize, usize)> = once(generated)
        .into_iter()
        .filter_map(|(hash, g)| Some((g?, (*in_source.get(&hash)?)?)))
        .filter(|&(g, s)| generated[g..g + WIDTH] == source[s..s + WIDTH])
        .collect();
    pairs.sort_unstable();
    // Longest chain increasing in `s`: `tails[k]` ends the best chain of
    // length k + 1 seen so far, `previous` links each pair to its chain.
    let mut tails: Vec<usize> = Vec::new();
    let mut previous = vec![usize::MAX; pairs.len()];
    for (index, &(_, s)) in pairs.iter().enumerate() {
        let length = tails.partition_point(|&tail| pairs[tail].1 < s);
        if length > 0 {
            previous[index] = tails[length - 1];
        }
        if length == tails.len() {
            tails.push(index);
        } else {
            tails[length] = index;
        }
    }
    let mut chain = Vec::with_capacity(tails.len());
    let mut at = tails.last().copied().unwrap_or(usize::MAX);
    while at != usize::MAX {
        chain.push(pairs[at]);
        at = previous[at];
    }
    chain.reverse();
    chain
}

/// The instrumented copy of a project file, read only to line its columns
/// up with the source. Program code (a test run) can write the workspace,
/// so the read stays under the root, follows no link, refuses anything but
/// a regular file without blocking on it, and stops at a source's size.
pub(crate) fn read_generated_copy(root: &std::path::Path, rest: &str) -> Option<String> {
    use std::io::Read;
    use std::os::unix::fs::OpenOptionsExt;
    const LIMIT: u64 = 4 * 1024 * 1024;
    let path = root.join("generated").join(rest);
    crate::exec::beneath::check(root, &path).ok()?;
    let file = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(&path)
        .ok()?;
    let metadata = file.metadata().ok()?;
    if !metadata.is_file() || metadata.len() > LIMIT {
        return None;
    }
    let mut text = String::new();
    file.take(LIMIT).read_to_string(&mut text).ok()?;
    Some(text)
}

/// Rewrites compiler columns into the editor's, so a squiggle lands on its
/// token and dedupes against the language server's own entry: Monaco and
/// the language servers count UTF-16 code units of the line the user
/// wrote, while go, clang and zig count bytes — `"año 日本", x` put `x` five
/// columns off — and count them in the instrumented copy, where probe
/// calls spliced into the line pushed a column 31 to 124.
///
/// `generated`: whether the compiler read `generated/` (else the user's
/// `src/` itself, as the C family's test build does).
pub fn editor_columns(
    diagnostics: &mut [AppDiagnostic],
    root: &std::path::Path,
    files: &[crate::protocol::ProjectFile],
    unit: ColumnUnit,
    generated: bool,
) {
    let mut compiled_sources: HashMap<String, Option<String>> = HashMap::new();
    for diagnostic in diagnostics.iter_mut() {
        let Some(rest) = diagnostic.path.as_deref().and_then(|path| path.strip_prefix("src/")) else {
            continue;
        };
        let Some(file) = files.iter().find(|file| file.path == rest) else {
            continue;
        };
        let compiled = if generated {
            compiled_sources
                .entry(rest.to_string())
                .or_insert_with(|| read_generated_copy(root, rest))
                .as_deref()
        } else {
            None
        };
        let convert = |line: u32, column: u32| -> u32 {
            let Some(index) = (line as usize).checked_sub(1) else { return column };
            let Some(source_line) = file.source.split('\n').nth(index) else { return column };
            let source_line = source_line.trim_end_matches('\r');
            let compiled_line = compiled
                .and_then(|text| text.split('\n').nth(index))
                .map_or(source_line, |line| line.trim_end_matches('\r'));
            let compiled_chars: Vec<char> = compiled_line.chars().collect();
            // The column as a character index in the compiled line, and
            // how far past its end it points (an `expected ';'` at the end).
            let wanted = column.saturating_sub(1) as usize;
            let mut units = 0;
            let mut index = 0;
            while index < compiled_chars.len() && units + unit.size(compiled_chars[index]) <= wanted {
                units += unit.size(compiled_chars[index]);
                index += 1;
            }
            let past_end = if index < compiled_chars.len() { 0 } else { wanted - units };
            let source_chars: Vec<char> = source_line.chars().collect();
            let source_index = if compiled_line == source_line {
                index
            } else {
                align_line(&compiled_chars, &source_chars)[index]
            };
            let utf16: usize = source_chars[..source_index.min(source_chars.len())]
                .iter()
                .map(|c| c.len_utf16())
                .sum();
            (utf16 + past_end + 1) as u32
        };
        let line = diagnostic.line;
        diagnostic.column = convert(line, diagnostic.column);
        if let Some(end_column) = diagnostic.end_column {
            diagnostic.end_column = Some(convert(diagnostic.end_line.unwrap_or(line), end_column));
        }
    }
}

pub fn dedupe_diagnostics(diagnostics: Vec<AppDiagnostic>) -> Vec<AppDiagnostic> {
    let mut seen = std::collections::HashSet::new();
    diagnostics
        .into_iter()
        .filter(|d| {
            let key = format!(
                "{}:{}:{}:{}",
                d.path.as_deref().unwrap_or(""),
                d.line,
                d.column,
                d.message
            );
            seen.insert(key)
        })
        .collect()
}


/// Reports the tests the process died in the middle of.
///
/// A test that reported a start and never a result is one the process took
/// down with it — a failed assert, a segfault, a timeout. Zig, Python and
/// the C family each find a catalog entry by their own rules, so the lookup
/// is the caller's; the accounting, the status and the message are not, and
/// were three copies of the same seventeen lines until a bug had to be fixed
/// in all of them.
///
/// Returns how many results it sent, which is how many tests failed this way.
pub fn report_aborted_tests(
    started: Vec<String>,
    stderr_buffer: &mut String,
    whole_stderr: &str,
    timed_out: bool,
    events: &Events,
    lookup: &dyn Fn(&str) -> Option<(String, String)>,
    reported_ids: &mut std::collections::HashSet<String>,
) -> u32 {
    let mut reported = 0;
    for name in started {
        reported += 1;
        let matched = lookup(&name);
        if let Some((id, _)) = &matched {
            reported_ids.insert(id.clone());
        }
        let _ = events.send(RunnerEvent::TestResult {
            test_id: matched.as_ref().map(|(id, _)| id.clone()),
            name: matched.map(|(_, name)| name).unwrap_or(name),
            status: if timed_out {
                TestStatus::TimedOut
            } else {
                TestStatus::Failed
            },
            duration_ms: 0.0,
            message: aborted_message(stderr_buffer, whole_stderr),
        });
        stderr_buffer.clear();
    }
    reported
}

/// On a suite timeout, every catalog entry that never reported met the same
/// clock. Rust, go and ts already mark them all as timed out; zig, python
/// and the C family leaving theirs blank made half the drawer look stuck
/// for no reason. Returns how many results it sent.
/// A test run the supervisor stopped at a limit (`probes`: its fd-3
/// results outgrew the test runner's cap). Whatever arrived is real, but
/// the run is not complete: say so, and report every test that has no
/// result as failed, "not run", so the summary can never pass for a whole
/// run's. Returns how many it reported.
pub fn report_limit_remainder(
    limit: &str,
    catalog: &[crate::protocol::TestCase],
    reported_ids: &mut std::collections::HashSet<String>,
    events: &Events,
) -> u32 {
    let _ = events.send(RunnerEvent::Output {
        stream: crate::protocol::Stream::Stderr,
        chunk: format!("{limit} limit exceeded: the test run was stopped, and its results are incomplete\n"),
        category: crate::protocol::OutputCategory::Error,
        source_location: None,
    });
    let mut reported = 0;
    for test in catalog {
        // Each test gets one result, whichever stop reports it first (a
        // run can both time out and outgrow a limit).
        if !reported_ids.insert(test.test_id.clone()) {
            continue;
        }
        reported += 1;
        let _ = events.send(RunnerEvent::TestResult {
            test_id: Some(test.test_id.clone()),
            name: test.name.clone(),
            status: TestStatus::Failed,
            duration_ms: 0.0,
            message: Some(format!("not run: the test run was stopped ({limit} limit exceeded)")),
        });
    }
    reported
}

pub fn report_timed_out_remainder(
    catalog: &[crate::protocol::TestCase],
    reported_ids: &mut std::collections::HashSet<String>,
    events: &Events,
) -> u32 {
    let mut reported = 0;
    for test in catalog {
        // Each test gets one result, whichever stop reports it first (a
        // run can both time out and outgrow a limit).
        if !reported_ids.insert(test.test_id.clone()) {
            continue;
        }
        reported += 1;
        let _ = events.send(RunnerEvent::TestResult {
            test_id: Some(test.test_id.clone()),
            name: test.name.clone(),
            status: TestStatus::TimedOut,
            duration_ms: 0.0,
            message: None,
        });
    }
    reported
}

/// Gives every test of the catalog that has no result one with this status
/// and the reason: a row without a result, beside a green summary, looks
/// like a test that passed. Returns how many it sent.
pub fn report_not_run(
    catalog: &[crate::protocol::TestCase],
    reported_ids: &mut std::collections::HashSet<String>,
    events: &Events,
    status: TestStatus,
    why: &str,
) -> u32 {
    let mut reported = 0;
    for test in catalog {
        if !reported_ids.insert(test.test_id.clone()) {
            continue;
        }
        reported += 1;
        let _ = events.send(RunnerEvent::TestResult {
            test_id: Some(test.test_id.clone()),
            name: test.name.clone(),
            status,
            duration_ms: 0.0,
            message: Some(why.to_string()),
        });
    }
    reported
}

/// How a process ended, for a message: `exit code 3`, `signal SIGSEGV`.
pub fn how_it_ended(result: &supervisor::ProcessResult) -> String {
    match (&result.signal, result.exit_code) {
        (Some(signal), _) => format!("signal {signal}"),
        (None, Some(code)) => format!("exit code {code}"),
        (None, None) => "no exit code".to_string(),
    }
}

#[cfg(test)]
mod aborted_message_tests {
    use super::*;

    #[test]
    fn the_per_test_slice_wins_when_it_survived() {
        let message = aborted_message("  assertion failed: 1 == 2  ", "everything the run printed");
        assert_eq!(message.as_deref(), Some("assertion failed: 1 == 2"));
    }

    #[test]
    fn the_whole_run_stands_in_when_the_slice_was_lost() {
        // What the race looks like: the start record cleared the buffer after
        // the assertion had already been read off the other pipe.
        let whole = "hola\nbin: main_test.cpp:6: Assertion `x == y' failed.\n";
        let message = aborted_message("", whole).expect("a message");
        assert!(message.contains("Assertion"), "{message}");
    }

    #[test]
    fn a_run_that_printed_nothing_still_reports_nothing() {
        assert_eq!(aborted_message("", "   \n "), None);
    }

    #[test]
    fn the_fallback_keeps_the_end_where_the_failure_is() {
        // Noise first, verdict last: truncating from the front would drop the
        // only line worth reading.
        let whole = format!("{}\nAssertion failed at the end.", "noise ".repeat(600));
        let message = aborted_message("", &whole).expect("a message");
        assert!(message.ends_with("Assertion failed at the end."), "{message}");
        assert_eq!(message.chars().count(), 1200);
    }
}

#[cfg(test)]
mod probe_cap_tests {
    use super::*;

    struct Ran {
        outcome: Option<crate::languages::runtime::RunnerOutcome>,
        probe_error: Option<String>,
        stdout: String,
        probes: usize,
        /// The last value and hit count the client was given, per name.
        last: HashMap<String, (String, u32)>,
        notices: Vec<AppDiagnostic>,
    }

    /// Runs `command` the way every runner runs a program, and sorts what
    /// it reported.
    async fn execute(command: &str, args: Vec<String>, env: Vec<(String, String)>) -> Ran {
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        let cancel = CancellationToken::new();
        let execution = execute_program(
            &[],
            &HashMap::new(),
            &cancel,
            &events,
            ExecuteConfig {
                command: command.to_string(),
                sandbox: None,
                args,
                cwd: std::env::temp_dir(),
                env,
                timeout_ms: 30_000,
                parse_stdout_markers: true,
                stdin: supervisor::Stdin::Null,
            },
        )
        .await;
        let mut metrics = RunResult::default();
        let outcome = classify_execution(&mut metrics, &execution, &cancel);
        drop(events);
        let mut ran = Ran {
            outcome,
            probe_error: execution.probe_error,
            stdout: String::new(),
            probes: 0,
            last: HashMap::new(),
            notices: Vec::new(),
        };
        while let Some(event) = received.recv().await {
            match event {
                RunnerEvent::Probe { raw, count, .. } => {
                    ran.probes += 1;
                    ran.last.insert(raw.name, (raw.preview, count));
                }
                RunnerEvent::Output { stream: Stream::Stdout, chunk, .. } => ran.stdout.push_str(&chunk),
                RunnerEvent::Diagnostic { owner, diagnostics } if owner == "probes" => {
                    ran.notices.extend(diagnostics);
                }
                _ => {}
            }
        }
        ran
    }

    /// A probe record whose preview is `preview_bytes` long.
    fn flood(records: usize, preview_bytes: usize) -> Vec<String> {
        let line = format!(
            r#"{{"protocolVersion":1,"kind":"probe_value","probeId":"p","name":"x","line":1,"column":1,"typeName":"int","preview":"{}","truncated":false,"sequence":0}}"#,
            "1".repeat(preview_bytes)
        );
        vec!["-c".into(), format!("yes '{line}' | head -n {records} >&3; echo done")]
    }

    async fn assert_runs_on_with_one_notice(args: Vec<String>, kept_at_most: usize) {
        let ran = execute("sh", args, Vec::new()).await;
        assert!(ran.outcome.is_none(), "the run ended as {:?}", ran.outcome.map(|o| o.terminal_state));
        assert_eq!(ran.probe_error, None);
        assert_eq!(ran.stdout, "done\n");
        assert!(ran.probes > 0 && ran.probes <= kept_at_most, "{} probes kept", ran.probes);
        assert_eq!(ran.notices.len(), 1);
        assert_eq!(ran.notices[0].severity, Severity::Information);
        assert!(ran.notices[0].message.starts_with("Inline values truncated"));
    }

    #[tokio::test]
    async fn a_run_within_what_the_runtimes_send_keeps_every_record() {
        // A run's budget plus a final value for each of 150 probes, with
        // ~200-byte previews: ~4 MB. The old 1 MiB cap cut these short.
        let ran = execute("sh", flood(10_150, 200), Vec::new()).await;
        assert_eq!(ran.probes, 10_150);
        assert!(ran.notices.is_empty());
    }

    // What an unthrottled runtime in a hot loop sends. Either cap used to
    // kill the run and show it as a runtime error ("probes limit
    // exceeded"); now the program runs on and the values stop.
    #[tokio::test]
    async fn a_run_past_the_probe_count_cap_finishes_normally_with_one_notice() {
        let records = crate::languages::ndjson::MAX_PROBE_EVENTS as usize + 10_000;
        assert_runs_on_with_one_notice(flood(records, 1), crate::languages::ndjson::MAX_PROBE_EVENTS as usize).await;
    }

    #[tokio::test]
    async fn a_run_past_the_probe_byte_cap_finishes_normally_with_one_notice() {
        // 4 KB records: the 16 MiB cap comes long before the count.
        assert_runs_on_with_one_notice(flood(10_000, 4096), 16 * 1024 * 1024 / 4096).await;
    }

    /// The issue's repro, through the real Python instrumenter and runtime:
    /// 40,000 probe hits were killed around iteration 2,500.
    #[tokio::test]
    async fn the_python_probe_heavy_loop_prints_and_succeeds() {
        let have_python = std::process::Command::new("python3")
            .arg("--version")
            .output()
            .is_ok_and(|output| output.status.success());
        if !have_python {
            return;
        }
        let repo = std::path::Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
        let dir = std::env::temp_dir().join(format!("atomis-probe-cap-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(
            dir.join("source.py"),
            "def f(n): y=n*2; return y\nfor i in range(20000): x = f(i)\nprint(x)\n",
        )
        .unwrap();
        let instrumented = std::process::Command::new("python3")
            .arg(repo.join("python/instrumenter/pylive_instrument.py"))
            .args(["--input", "source.py", "--output", "main.py", "--source-map", "map.json"])
            .current_dir(&dir)
            .output()
            .unwrap();
        assert!(instrumented.status.success(), "{}", String::from_utf8_lossy(&instrumented.stderr));
        std::fs::copy(repo.join("python/runtime/sitecustomize.py"), dir.join("sitecustomize.py")).unwrap();
        let ran = execute(
            "python3",
            vec![dir.join("main.py").to_string_lossy().into_owned()],
            vec![("PYTHONPATH".into(), dir.to_string_lossy().into_owned())],
        )
        .await;
        let _ = std::fs::remove_dir_all(&dir);
        assert!(ran.outcome.is_none(), "the run ended as {:?}", ran.outcome.map(|o| o.terminal_state));
        assert_eq!(ran.probe_error, None);
        assert_eq!(ran.stdout, "39998\n");
        // The inline values are the last iteration's, with every hit
        // counted, from a few hundred records rather than 40,000.
        assert_eq!(ran.last["x"], ("39998".to_string(), 20_000));
        assert_eq!(ran.last["y"], ("39998".to_string(), 20_000));
        assert!(ran.probes < 1_000, "{} records", ran.probes);
        assert!(ran.notices.is_empty());
    }
}

#[cfg(test)]
mod quiet_release_tests {
    use super::*;
    use std::time::{Duration, Instant};

    /// `print("computing…")` before a long computation, or a server's last
    /// startup line: the most recent line is held for a marker that may
    /// follow, and only an interactive run used to let it go when the
    /// program fell silent. It must show while the program still runs.
    #[tokio::test]
    async fn the_last_line_shows_while_a_non_interactive_program_still_runs() {
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        let cancel = CancellationToken::new();
        let started = Instant::now();
        let watcher = tokio::spawn(async move {
            while let Some(event) = received.recv().await {
                if let RunnerEvent::Output { chunk, .. } = event {
                    if chunk.contains("computing") {
                        return Some(started.elapsed());
                    }
                }
            }
            None
        });
        let outcome = execute_program(
            &[],
            &HashMap::new(),
            &cancel,
            &events,
            ExecuteConfig {
                command: "/bin/sh".to_string(),
                sandbox: None,
                args: vec!["-c".into(), "echo computing...; sleep 1".into()],
                cwd: std::env::temp_dir(),
                env: Vec::new(),
                timeout_ms: 10_000,
                parse_stdout_markers: true,
                stdin: supervisor::Stdin::Null,
            },
        )
        .await;
        let finished = started.elapsed();
        drop(events);
        assert_eq!(outcome.result.exit_code, Some(0));
        let shown = watcher.await.expect("watcher").expect("the line must be shown at all");
        assert!(
            finished.saturating_sub(shown) >= Duration::from_millis(500),
            "shown at {shown:?}, the program ended at {finished:?}"
        );
    }
}

#[cfg(test)]
mod crash_location_tests {
    use super::*;
    use crate::protocol::ProjectFile;
    use std::path::Path;

    fn files(paths: &[&str]) -> Vec<ProjectFile> {
        paths
            .iter()
            .map(|path| ProjectFile { path: path.to_string(), uri: String::new(), source: String::new() })
            .collect()
    }

    const ROOT: &str = "/data/sessions/abc";

    #[test]
    fn a_go_deadlock_points_at_the_user_frame_not_the_runtime() {
        let stderr = "fatal error: all goroutines are asleep - deadlock!\n\n\
            goroutine 1 [semacquire]:\nsync.runtime_Semacquire(0xc000012345?)\n\
            \t/usr/lib/go/src/runtime/sema.go:114 +0x45\nsync.(*WaitGroup).Wait(0xc0000)\n\
            \t/usr/lib/go/src/sync/waitgroup.go:118 +0x48\nmain.main()\n\
            \t/data/sessions/abc/generated/main.go:12 +0x9d\nexit status 2\n";
        assert_eq!(
            crash_location(stderr, Path::new(ROOT), &files(&["main.go"]), "go"),
            Some(("src/main.go".to_string(), 12, None))
        );
        let rand = "panic: invalid argument to Intn\n\ngoroutine 1 [running]:\nmath/rand.(*Rand).Intn(...)\n\
            \t/usr/lib/go/src/math/rand/rand.go:180\nmain.main()\n\t/data/sessions/abc/generated/util/pick.go:7 +0x1d\n";
        assert_eq!(
            crash_location(rand, Path::new(ROOT), &files(&["main.go", "util/pick.go"]), "go"),
            Some(("src/util/pick.go".to_string(), 7, None))
        );
    }

    #[test]
    fn a_std_panic_in_rust_is_not_a_project_file() {
        let stderr = "thread 'main' panicked at library/alloc/src/raw_vec/mod.rs:28:5:\ncapacity overflow\n";
        assert_eq!(crash_location(stderr, Path::new(ROOT), &files(&["main.rs"]), "rs"), None);
        let own = "thread 'main' panicked at generated/main.rs:3:5:\nboom\n";
        assert_eq!(
            crash_location(own, Path::new(ROOT), &files(&["main.rs"]), "rs"),
            Some(("src/main.rs".to_string(), 3, Some(5)))
        );
    }

    #[test]
    fn node_and_c_report_absolute_paths_under_the_root() {
        let node = "file:///data/sessions/abc/generated/main.ts:4\n    throw new Error('x');\n\
            Error: x\n    at f (file:///data/sessions/abc/generated/lib/a.ts:4:11)\n";
        assert_eq!(
            crash_location(node, Path::new(ROOT), &files(&["main.ts", "lib/a.ts"]), "ts|js|mjs|cjs"),
            Some(("src/main.ts".to_string(), 4, None))
        );
        let c = "atomis-session: /data/sessions/abc/generated/main.c:5: main: Assertion `x' failed.\n";
        assert_eq!(
            crash_location(c, Path::new(ROOT), &files(&["main.c"]), "c|cpp|cc|h|hpp"),
            Some(("src/main.c".to_string(), 5, None))
        );
        // Not the project: another tree that merely has a `src/`.
        let other = "/usr/src/debug/glibc/assert.c:101: oops\n";
        assert_eq!(crash_location(other, Path::new(ROOT), &files(&["assert.c"]), "c"), None);
    }

    #[test]
    fn roots_and_files_with_spaces_or_accents_still_locate() {
        let root = Path::new("/home/José/My Projects/abc");
        let go = "panic: boom\n\ngoroutine 1 [running]:\nmain.main()\n\t/home/José/My Projects/abc/generated/main.go:9 +0x1d\n";
        assert_eq!(
            crash_location(go, root, &files(&["main.go"]), "go"),
            Some(("src/main.go".to_string(), 9, None))
        );
        // node writes file URLs, percent-encoded.
        let node = "Error: x\n    at f (file:///home/Jos%C3%A9/My%20Projects/abc/generated/my%20lib.ts:4:11)\n";
        assert_eq!(
            crash_location(node, root, &files(&["main.ts", "my lib.ts"]), "ts"),
            Some(("src/my lib.ts".to_string(), 4, Some(11)))
        );
        let project = ProjectPaths::new(root, &[]);
        let listed = files(&["main.ts"]);
        let project_with = ProjectPaths { files: &listed, ..project };
        assert_eq!(
            project_with.file("file:///home/Jos%C3%A9/My%20Projects/abc/generated/main.ts").as_deref(),
            Some("src/main.ts")
        );
        // A plain path keeps its `%`.
        assert_eq!(project_with.file("/home/José/My Projects/abc/src/main.ts").as_deref(), Some("src/main.ts"));
    }
}

#[cfg(test)]
mod editor_column_tests {
    use super::*;
    use crate::protocol::ProjectFile;

    fn diagnostic(line: u32, column: u32) -> AppDiagnostic {
        AppDiagnostic {
            message: String::new(),
            path: Some("src/main.go".into()),
            severity: Severity::Error,
            line,
            column,
            end_line: None,
            end_column: None,
            code: None,
            source: None,
        }
    }

    fn project(source: &str, generated: Option<&str>) -> (std::path::PathBuf, Vec<ProjectFile>) {
        let root = std::env::temp_dir().join(format!("atomis-columns-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(root.join("generated")).unwrap();
        if let Some(generated) = generated {
            std::fs::write(root.join("generated/main.go"), generated).unwrap();
        }
        let files = vec![ProjectFile { path: "main.go".into(), uri: String::new(), source: source.into() }];
        (root, files)
    }

    #[test]
    fn byte_columns_become_utf16_columns() {
        // go: `undefined: undefinedVar` at byte column 29; Monaco's is 24.
        let source = "package main\n\nfunc main() {\n\tfmt.Println(\"año 日本\", undefinedVar)\n}\n";
        let (root, files) = project(source, None);
        let mut diagnostics = vec![diagnostic(4, 29)];
        editor_columns(&mut diagnostics, &root, &files, ColumnUnit::Bytes, false);
        assert_eq!(diagnostics[0].column, 24);
        // rustc counts code points: only an astral character differs.
        let mut astral = vec![diagnostic(4, 1)];
        let (root2, files2) = project("a\nb\nc\nlet s = \"😀\"; nope\n", None);
        astral[0].column = 14;
        editor_columns(&mut astral, &root2, &files2, ColumnUnit::CodePoints, false);
        assert_eq!(astral[0].column, 15);
        let _ = std::fs::remove_dir_all(root);
        let _ = std::fs::remove_dir_all(root2);
    }

    #[test]
    fn a_generated_copy_the_program_replaced_is_never_followed_or_waited_on() {
        let source = "package main\n\nfunc main() {\n\tx := undefinedVar\n}\n";
        let (root, files) = project(source, None);
        let generated = root.join("generated");
        std::fs::create_dir_all(&generated).unwrap();
        // A FIFO in its place would block a plain read forever.
        let fifo = std::ffi::CString::new(generated.join("main.go").to_str().unwrap()).unwrap();
        // SAFETY: `fifo` is a NUL-terminated path that outlives the call.
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) }, 0);
        let (done_tx, done_rx) = std::sync::mpsc::channel();
        let (root_for_thread, files_for_thread) = (root.clone(), files.clone());
        std::thread::spawn(move || {
            let mut diagnostics = vec![diagnostic(4, 7)];
            editor_columns(&mut diagnostics, &root_for_thread, &files_for_thread, ColumnUnit::Bytes, true);
            let _ = done_tx.send(diagnostics[0].column);
        });
        let column = done_rx.recv_timeout(std::time::Duration::from_secs(5)).expect("blocked on a FIFO");
        assert_eq!(column, 7);
        // A link out of the workspace is not followed.
        std::fs::remove_file(generated.join("main.go")).unwrap();
        let outside = std::env::temp_dir().join(format!("atomis-outside-{}.go", std::process::id()));
        std::fs::write(&outside, "package main\n\nfunc main() {\n\tpadding_padding_padding; x := undefinedVar\n}\n").unwrap();
        std::os::unix::fs::symlink(&outside, generated.join("main.go")).unwrap();
        assert!(read_generated_copy(&root, "main.go").is_none());
        let _ = std::fs::remove_file(outside);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn columns_in_the_instrumented_copy_map_back_to_the_source() {
        // Verbatim golive-instrument output, and go build's two errors on it
        // (`./main.go:6:127`, `./main.go:7:57`: bytes of the generated line).
        let source = "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tx := 1; fmt.Println(x); y := undefinedVar\n\tfmt.Println(\"año 日本\", undefinedVar)\n}\n";
        let generated = "package main\n\nimport \"fmt\"\n\nfunc main() {\n\tx := 1; __atomis_probe(\"28df883d9db99ba499b6f22d0f9ad28e\", 6, 2, \"x\", x); __atomis_print(1, 1, 6, 10, fmt.Sprintln(x)); y := undefinedVar; __atomis_probe(\"562a98d7dee6f517aa13570769714db9\", 6, 26, \"y\", y)\n\t__atomis_print(1, 1, 7, 2, fmt.Sprintln(\"año 日本\", undefinedVar))\n}\n";
        let (root, files) = project(source, Some(generated));
        let mut diagnostics = vec![diagnostic(6, 127), diagnostic(7, 57)];
        editor_columns(&mut diagnostics, &root, &files, ColumnUnit::Bytes, true);
        assert_eq!((diagnostics[0].column, diagnostics[1].column), (31, 24));
        // `fmt` follows a probe whose id has an `f` in it: still `fmt`.
        let generated_line = generated.split('\n').nth(5).unwrap();
        let mut call = vec![diagnostic(6, generated_line.find("fmt.").unwrap() as u32 + 1)];
        editor_columns(&mut call, &root, &files, ColumnUnit::Bytes, true);
        assert_eq!(call[0].column, source.split('\n').nth(5).unwrap().find("fmt.").unwrap() as u32 + 1);
        // A column past the end of the line keeps its distance from it.
        let end = generated.split('\n').nth(5).unwrap().len() as u32 + 1;
        let mut at_end = vec![diagnostic(6, end)];
        editor_columns(&mut at_end, &root, &files, ColumnUnit::Bytes, true);
        assert_eq!(at_end[0].column, source.split('\n').nth(5).unwrap().len() as u32 + 1);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn the_flush_put_at_the_top_of_main_shifts_no_line_or_column() {
        // The instrumenter puts the flush right after main's brace, on the
        // same line: an error after it on that line still lands on its
        // source column, and the lines below keep their numbers.
        let source = "package main\n\nfunc main() { x := nope; _ = x }\n\nfunc f() { y := alsoNope }\n";
        let generated = "package main\n\nfunc main() { defer __atomis_flush(); x := nope; __atomis_probe(\"id\", 3, 15, \"x\", x); _ = x }\n\nfunc f() { y := alsoNope; __atomis_probe(\"id\", 5, 12, \"y\", y) }\n";
        let (root, files) = project(source, Some(generated));
        let at = |text: &str, line: usize, needle: &str| text.split('\n').nth(line).unwrap().find(needle).unwrap() as u32 + 1;
        let mut diagnostics = vec![diagnostic(3, at(generated, 2, "nope")), diagnostic(5, at(generated, 4, "alsoNope"))];
        editor_columns(&mut diagnostics, &root, &files, ColumnUnit::Bytes, true);
        assert_eq!(diagnostics[0].column, at(source, 2, "nope"));
        assert_eq!(diagnostics[1].column, at(source, 4, "alsoNope"));
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_line_too_long_to_align_whole_still_maps_its_columns() {
        let padding = "a".repeat(1200);
        let source = format!("package main\nfunc main() {{\n\tx := \"{padding}\"; fmt.Println(x, nope)\n}}\n");
        let generated = format!("package main\nfunc main() {{\n\tx := \"{padding}\"; __atomis_probe(\"id\", 3, 2, \"x\", x); __atomis_print(1, 1, 3, 20, fmt.Sprintln(x, nope))\n}}\n");
        let (root, files) = project(&source, Some(&generated));
        let generated_line = generated.split('\n').nth(2).unwrap();
        let mut diagnostics = vec![diagnostic(3, generated_line.find("nope").unwrap() as u32 + 1)];
        editor_columns(&mut diagnostics, &root, &files, ColumnUnit::Bytes, true);
        assert_eq!(diagnostics[0].column, source.split('\n').nth(2).unwrap().find("nope").unwrap() as u32 + 1);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_long_line_instrumented_on_both_sides_of_its_long_text_still_maps_its_columns() {
        // Verbatim golive-instrument output: the probe before the string and
        // the print around the call leave a middle too long to align whole.
        let padding = "a".repeat(1200);
        let source = format!("package main\n\nimport \"fmt\"\n\nfunc main() {{\n\tx := 1; fmt.Println(x, \"{padding}\", nope)\n}}\n");
        let generated = format!("package main\n\nimport \"fmt\"\n\nfunc main() {{\n\tx := 1; __atomis_probe(\"68a0d0d8e0b853b36974cf701773aafd\", 6, 2, \"x\", x); __atomis_print(1, 0, 6, 10, fmt.Sprintln(x, \"{padding}\", nope))\n}}\n");
        let (root, files) = project(&source, Some(&generated));
        let at = |text: &str, needle: &str| text.split('\n').nth(5).unwrap().find(needle).unwrap() as u32 + 1;
        let mut diagnostics = vec![diagnostic(6, at(&generated, "nope")), diagnostic(6, at(&generated, "fmt.")), diagnostic(6, at(&generated, "\"a"))];
        editor_columns(&mut diagnostics, &root, &files, ColumnUnit::Bytes, true);
        let columns: Vec<u32> = diagnostics.iter().map(|diagnostic| diagnostic.column).collect();
        assert_eq!(columns, [1229, at(&source, "fmt."), at(&source, "\"a")]);
        let _ = std::fs::remove_dir_all(root);
    }

    #[test]
    fn a_line_too_long_to_search_still_maps_what_follows_its_insertions() {
        // Verbatim golive-instrument output: a line past what is searched
        // for unique text (2^18 characters), still under the source limit.
        let padding = "a".repeat(262_144);
        let source = format!("package main\n\nfunc main() {{ x := \"{padding}\"; _ = nope }}\n");
        let generated = format!("package main\n\nfunc main() {{ defer __atomis_flush(); x := \"{padding}\"; __atomis_probe(\"c6e8b4c886e76de31bae1d8bac8273ad\", 3, 15, \"x\", x); _ = nope }}\n");
        let (root, files) = project(&source, Some(&generated));
        let at = |text: &str, needle: &str| text.split('\n').nth(2).unwrap().find(needle).unwrap() as u32 + 1;
        let mut diagnostics = vec![diagnostic(3, at(&generated, "nope"))];
        editor_columns(&mut diagnostics, &root, &files, ColumnUnit::Bytes, true);
        assert_eq!(diagnostics[0].column, at(&source, "nope"));
        let _ = std::fs::remove_dir_all(root);
    }
}
