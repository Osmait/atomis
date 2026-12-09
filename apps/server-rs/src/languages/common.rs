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
    /// `command` per file (see `instrument_worker`). Only for instrumenters
    /// that take no `extra_args`.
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
        if let Some(spec) = &config.worker {
            let started = std::time::Instant::now();
            if let Some(json) = instrument_with_worker(
                spec,
                session,
                &source_path,
                &output_path,
                &source_map_path,
                file,
                file_id,
                snapshot.version,
                settings,
            )
            .await
            {
                outcome.duration_ms += started.elapsed().as_secs_f64() * 1000.0;
                if cancel.is_cancelled() {
                    outcome.cancelled = true;
                    return outcome;
                }
                record_metadata(&mut outcome, &config, &file.path, &json, snapshot.version);
                continue;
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
                limits: ProcessLimits::new(config.timeout_ms, 1024 * 1024, 512 * 1024),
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
        record_metadata(&mut outcome, &config, &file.path, &instrument.stdout, snapshot.version);
    }
    outcome
}

/// Reads one file's instrumenter answer into the outcome: its probes, or
/// the reason it produced none.
fn record_metadata(
    outcome: &mut InstrumentOutcome,
    config: &InstrumentConfig<'_>,
    path: &str,
    stdout: &str,
    version: u64,
) {
    let metadata: InstrumentationOutput = match serde_json::from_str(stdout) {
        Ok(metadata) => metadata,
        Err(error) => {
            outcome.diagnostics.push(instrument_error(
                config.source_name,
                path,
                &format!("Invalid instrumenter response: {error}"),
            ));
            return;
        }
    };
    if metadata.protocol_version != 1 || metadata.document_version != version {
        outcome.diagnostics.push(instrument_error(
            config.source_name,
            path,
            "Instrumenter protocol/version mismatch",
        ));
        return;
    }
    outcome
        .probes
        .extend(metadata.probes.into_iter().map(|mut probe| {
            probe.path = Some(format!("src/{path}"));
            probe
        }));
    if metadata.generated_path.is_none() {
        outcome
            .diagnostics
            .extend(metadata.parse_diagnostics.into_iter().map(|item| AppDiagnostic {
                message: item.message,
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
/// have written. `None`: the worker could not do it; use the CLI.
#[allow(clippy::too_many_arguments)]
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
) -> Option<String> {
    // The CLI refuses anything over 1 MiB with a message; let it.
    let source = tokio::fs::read_to_string(source_path).await.ok()?;
    if source.len() > 1024 * 1024 {
        return None;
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
        },
    )
    .await?;
    if let Some(generated) = &answer.generated {
        write_private(&session.root, output_path, generated).await.ok()?;
        write_private(&session.root, source_map_path, &answer.json).await.ok()?;
    }
    Some(answer.json)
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
    // both hold back while an interactive program waits for input.
    let stdout_parser = std::sync::Mutex::new(stdout_parser);
    let stderr_parser = std::sync::Mutex::new(stderr_parser);
    let interactive = matches!(config.stdin, supervisor::Stdin::Live(_));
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
                    quiet: interactive.then(|| -> supervisor::QuietSink<'_> {
                        Box::new(move || {
                            lock_parser(stdout_ref).release();
                            lock_parser(stderr_ref).release();
                        })
                    }),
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
pub fn compile_failure_reason(compile: &ProcessResult) -> String {
    if let Some(limit) = compile.limit {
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
pub fn report_timed_out_remainder(
    catalog: &[crate::protocol::TestCase],
    reported_ids: &std::collections::HashSet<String>,
    events: &Events,
) -> u32 {
    let mut reported = 0;
    for test in catalog {
        if reported_ids.contains(&test.test_id) {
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
