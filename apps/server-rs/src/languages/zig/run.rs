//! Zig runner mirrored from CompilerRunner.ts: instrument every .zig file,
//! compile `zig build instrumented [tests]`, execute with probe fd 3 and
//! marker-parsed stderr, then run the custom test runner.

use std::collections::HashMap;
use std::sync::{Arc, Mutex};

use tokio_util::sync::CancellationToken;

use crate::languages::common::{compile_failure_reason, report_aborted_tests, truncate_chars};
use crate::languages::markers::MarkerParser;
use crate::languages::ndjson::{RawTestEvent, RawTestStatus, TestReader};
use crate::languages::packs;
use crate::protocol::{
    AppDiagnostic, Language, OutputCategory, ProbeDescriptor, RunResult, RunState, Severity,
    Stream, TestCase, TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};

use crate::languages::runtime::{
    cancelled_outcome, reset_generated, Events, InstrumentationOutput, ProbeForwarder,
    RunnerEvent, RunnerOutcome, TerminalState,
};
use crate::languages::zig::compile_server;
use crate::languages::zig::diagnostics::{discover_tests, match_runner_name, parse_compiler_diagnostics_with_origin};

fn instrument_error(path: &str, message: &str) -> AppDiagnostic {
    AppDiagnostic {
        message: message.to_string(),
        path: Some(format!("src/{path}")),
        severity: Severity::Error,
        line: 1,
        column: 1,
        end_line: None,
        end_column: None,
        code: None,
        source: Some("runzig-instrument".to_string()),
    }
}

pub async fn run(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: CancellationToken,
    events: Events,
) -> RunnerOutcome {
    let generated_path = session.root.join("generated").join("main.zig");
    let generated_path_str = generated_path.to_string_lossy().to_string();
    let mut metrics = RunResult::default();
    let emit = |event: RunnerEvent| {
        let _ = events.send(event);
    };

    emit(RunnerEvent::State(RunState::Instrumenting));
    let test_catalog = discover_tests(&snapshot.files);
    emit(RunnerEvent::TestCatalog(test_catalog.clone()));
    let test_imports: String = snapshot
        .files
        .iter()
        .filter(|f| f.path.to_lowercase().ends_with(".zig"))
        .map(|f| format!("    _ = @import(\"src/{}\");\n", f.path.replace('"', "\\\"")))
        .collect();
    if crate::exec::beneath::write(
        &session.root,
        &session.root.join("test_root.zig"),
        format!("comptime {{\n{test_imports}}}\n"),
        None,
    )
    .await
    .is_err()
    {
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::CompileError,
        };
    }
    let _ = reset_generated(&session.root).await;

    let mut probes: Vec<ProbeDescriptor> = Vec::new();
    let mut instrument_diagnostics: Vec<AppDiagnostic> = Vec::new();
    let mut file_ids: HashMap<u32, String> = HashMap::new();
    let mut file_id: u32 = 0;
    let instrumenter = packs::instrumenter_path(Language::Zig);
    for file in &snapshot.files {
        let source_path = session.root.join("src").join(&file.path);
        let output_path = session.root.join("generated").join(&file.path);
        if let Some(parent) = output_path.parent() {
            let _ = crate::exec::beneath::create_dir_all(&session.root, parent).await;
        }
        if !file.path.to_lowercase().ends_with(".zig") {
            let _ = crate::exec::beneath::copy_within(&session.root, &source_path, &output_path).await;
            continue;
        }
        file_id += 1;
        file_ids.insert(file_id, format!("src/{}", file.path));
        let source_map_path = session
            .root
            .join("generated")
            .join(format!(".atomis-{file_id}.json"));
        let mut args: Vec<String> = vec![
            "--input".into(),
            source_path.to_string_lossy().into_owned(),
            "--output".into(),
            output_path.to_string_lossy().into_owned(),
            "--source-map".into(),
            source_map_path.to_string_lossy().into_owned(),
            "--uri".into(),
            file.uri.clone(),
            "--version".into(),
            snapshot.version.to_string(),
            "--file-id".into(),
            file_id.to_string(),
            // The runtime is only at the top of `generated/`, and Zig
            // resolves an import from the file that has it.
            "--runtime-import".into(),
            format!("{}runzig_runtime.zig", "../".repeat(file.path.matches('/').count())),
        ];
        if !settings.auto_inspect {
            args.push("--no-auto-inspect".into());
        }
        for id in &settings.manual_probe_ids {
            args.push("--manual".into());
            args.push(id.clone());
        }
        let instrument = supervisor::run(
            &instrumenter.to_string_lossy(),
            &args,
            RunOptions {
                cwd: session.root.clone(),
                limits: ProcessLimits::new(5000, 1024 * 1024, 512 * 1024),
                cancel: cancel.clone(),
                probe_fd: false,
                env: Vec::new(),
                sandbox: session.sandbox(settings),
                callbacks: StreamCallbacks::default(),
            },
        )
        .await;
        metrics.instrumentation_ms += instrument.duration_ms;
        if instrument.cancelled || cancel.is_cancelled() {
            return cancelled_outcome(metrics, "superseded");
        }
        if instrument.exit_code != Some(0) {
            emit(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: instrument.stderr.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
            instrument_diagnostics.push(instrument_error(&file.path, "Instrumentation failed"));
            continue;
        }
        let metadata: InstrumentationOutput = match serde_json::from_str(&instrument.stdout) {
            Ok(metadata) => metadata,
            Err(error) => {
                instrument_diagnostics.push(instrument_error(
                    &file.path,
                    &format!("Invalid instrumenter response: {error}"),
                ));
                continue;
            }
        };
        if metadata.protocol_version != 1 || metadata.document_version != snapshot.version {
            instrument_diagnostics.push(instrument_error(
                &file.path,
                "Instrumenter protocol/version mismatch",
            ));
            continue;
        }
        probes.extend(metadata.probes.into_iter().map(|mut probe| {
            probe.path = Some(format!("src/{}", file.path));
            probe
        }));
        if metadata.generated_path.is_none() {
            instrument_diagnostics.extend(metadata.parse_diagnostics.into_iter().map(|item| {
                AppDiagnostic {
                    message: item.message,
                    path: Some(format!("src/{}", file.path)),
                    severity: Severity::Error,
                    line: item.line.unwrap_or(1),
                    column: item.column.unwrap_or(1),
                    end_line: None,
                    end_column: None,
                    code: None,
                    source: Some("runzig-instrument".to_string()),
                }
            }));
        }
    }
    *session.probes.lock().await = probes.clone();
    emit(RunnerEvent::Catalog(probes.clone()));
    emit(RunnerEvent::Diagnostic {
        owner: "atomis-instrumenter".to_string(),
        diagnostics: instrument_diagnostics.clone(),
    });
    if !instrument_diagnostics.is_empty() {
        metrics.reason = Some("instrumentation error".to_string());
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::CompileError,
        };
    }

    emit(RunnerEvent::State(RunState::Compiling));
    // The incremental compile server first, when the session qualifies;
    // `None` from it means "build the classic way", silently.
    let compile_started = std::time::Instant::now();
    let fast = if compile_server::eligible(&session.id, &session.root).await {
        fast_compile(session, settings, !test_catalog.is_empty(), &cancel).await
    } else {
        None
    };
    if cancel.is_cancelled() {
        metrics.compilation_ms = compile_started.elapsed().as_secs_f64() * 1000.0;
        return cancelled_outcome(metrics, "superseded");
    }
    let (executable, test_executable) = match fast {
        Some(Ok(built)) => {
            metrics.compilation_ms = compile_started.elapsed().as_secs_f64() * 1000.0;
            emit(RunnerEvent::Diagnostic {
                owner: "compiler".to_string(),
                diagnostics: Vec::new(),
            });
            built
        }
        Some(Err(errors)) => {
            metrics.compilation_ms = compile_started.elapsed().as_secs_f64() * 1000.0;
            // What the classic build would have streamed on stderr.
            emit(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: errors.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
            emit(RunnerEvent::Diagnostic {
                owner: "compiler".to_string(),
                diagnostics: editor_diagnostics(parse_compiler_diagnostics_with_origin(&errors, &generated_path_str), session, &snapshot.files),
            });
            metrics.exit_code = Some(1);
            metrics.reason = Some("compiler error".to_string());
            return RunnerOutcome {
                result: metrics,
                terminal_state: TerminalState::CompileError,
            };
        }
        None => match classic_compile(session, settings, &snapshot.files, &test_catalog, &cancel, &events, &generated_path_str, &mut metrics).await {
            Ok(executable) => (executable, session.root.join("zig-out/bin/atomis-tests")),
            Err(outcome) => return outcome,
        },
    };

    run_executable(
        session,
        settings,
        Executables { program: executable, tests: test_executable },
        probes,
        file_ids,
        &test_catalog,
        cancel,
        events,
        generated_path_str,
        metrics,
    )
    .await
}

struct Executables {
    program: std::path::PathBuf,
    tests: std::path::PathBuf,
}

/// The program and, when there are tests, the test binary, each from its
/// compile server, in parallel. `None`: build the classic way instead.
/// `Some(Err)`: the compiler's errors, in its text format.
async fn fast_compile(
    session: &Session,
    settings: &SessionSettings,
    has_tests: bool,
    cancel: &CancellationToken,
) -> Option<Result<(std::path::PathBuf, std::path::PathBuf), String>> {
    use compile_server::{Kind, Update};
    // The compiler needs none of what Network or Serve widen, and a policy
    // that changed with them restarted both servers (and their warm cache)
    // on every toggle.
    let sandbox = settings.sandbox.then(|| std::sync::Arc::clone(&session.sandbox_policy));
    let program = compile_server::update(&session.id, Kind::Program, &session.root, sandbox.as_ref(), cancel);
    let tests = async {
        if has_tests {
            compile_server::update(&session.id, Kind::Tests, &session.root, sandbox.as_ref(), cancel).await
        } else {
            // Never run: a placeholder that reads as "built".
            Some(Update::Built(session.root.join("zig-out/bin/atomis-tests")))
        }
    };
    match tokio::join!(program, tests) {
        (Some(Update::Built(program)), Some(Update::Built(tests))) => Some(Ok((program, tests))),
        // The program's errors first; a test-only error (in a file the
        // program does not import) after them. Both come from the same
        // sources, so most errors appear in both — the parser dedupes.
        (Some(program), Some(tests)) => {
            let mut errors = String::new();
            for update in [program, tests] {
                if let Update::Failed(text) = update {
                    errors.push_str(&text);
                }
            }
            Some(Err(errors))
        }
        _ => None,
    }
}

/// `zig build instrumented [tests]`: the path for tests, package
/// dependencies, libc, other systems, and whenever the compile server
/// cannot be used. On failure, the finished outcome to return.
/// Zig counts byte columns; the editor counts UTF-16 of the source (see
/// `editor_columns`). Only a position in the instrumented copy is mapped
/// through its insertions: the test build compiles `src/` itself, and its
/// columns mapped through the longer generated line landed elsewhere.
fn editor_diagnostics(
    diagnostics: Vec<(crate::protocol::AppDiagnostic, bool)>,
    session: &Session,
    files: &[crate::protocol::ProjectFile],
) -> Vec<crate::protocol::AppDiagnostic> {
    diagnostics
        .into_iter()
        .map(|(diagnostic, generated)| {
            let mut one = [diagnostic];
            crate::languages::common::editor_columns(
                &mut one,
                &session.root,
                files,
                crate::languages::common::ColumnUnit::Bytes,
                generated,
            );
            let [diagnostic] = one;
            diagnostic
        })
        .collect()
}

#[expect(clippy::too_many_arguments, reason = "the run's state, threaded through; splitting it is MYP-878's runner refactor")]
async fn classic_compile(
    session: &Session,
    settings: &SessionSettings,
    files: &[crate::protocol::ProjectFile],
    test_catalog: &[TestCase],
    cancel: &CancellationToken,
    events: &Events,
    generated_path_str: &str,
    metrics: &mut RunResult,
) -> Result<std::path::PathBuf, RunnerOutcome> {
    let mut compile_args: Vec<String> = vec!["build".into(), "instrumented".into()];
    if !test_catalog.is_empty() {
        compile_args.push("tests".into());
    }
    compile_args.push("--color".into());
    compile_args.push("off".into());
    let compile_events = events.clone();
    let compile = supervisor::run(
        "zig",
        &compile_args,
        RunOptions {
            cwd: session.root.clone(),
            limits: ProcessLimits::new(30_000, 512 * 1024, 512 * 1024),
            cancel: cancel.clone(),
            probe_fd: false,
            env: Vec::new(),
            sandbox: session.sandbox(settings),
            callbacks: StreamCallbacks {
                stdout: Some(Box::new({
                    let events = compile_events.clone();
                    move |chunk: &str| {
                        let _ = events.send(RunnerEvent::Output {
                            stream: Stream::Stdout,
                            chunk: chunk.to_string(),
                            category: OutputCategory::Program,
                            source_location: None,
                        });
                    }
                })),
                stderr: Some(Box::new({
                    let events = compile_events.clone();
                    move |chunk: &str| {
                        let _ = events.send(RunnerEvent::Output {
                            stream: Stream::Stderr,
                            chunk: chunk.to_string(),
                            category: OutputCategory::Error,
                            source_location: None,
                        });
                    }
                })),
                probe: None,
                probe_capped: None,
                quiet: None,
            },
        },
    )
    .await;
    metrics.compilation_ms = compile.duration_ms;
    if compile.cancelled || cancel.is_cancelled() {
        return Err(cancelled_outcome(metrics.clone(), "superseded"));
    }
    let emit = |event: RunnerEvent| {
        let _ = events.send(event);
    };
    if compile.exit_code != Some(0) || compile.limit.is_some() {
        emit(RunnerEvent::Diagnostic {
            owner: "compiler".to_string(),
            diagnostics: editor_diagnostics(parse_compiler_diagnostics_with_origin(&compile.stderr, generated_path_str), session, files),
        });
        metrics.exit_code = compile.exit_code;
        metrics.signal = compile.signal.clone();
        metrics.timed_out = compile.timed_out;
        // `zig build` has no offline switch: it fetches missing packages
        // itself, and with the network sandboxed away that dies as an
        // opaque build failure. Name the problem and the way out.
        let stderr_lower = compile.stderr.to_lowercase();
        metrics.reason = Some(
            if stderr_lower.contains("unable to fetch")
                || stderr_lower.contains("failed to fetch")
                || (stderr_lower.contains("fetch") && stderr_lower.contains("connect"))
            {
                "dependency sources are not in the local cache — add the package again from the Dependencies panel to fetch them".to_string()
            } else {
                compile_failure_reason(&compile)
            },
        );
        return Err(RunnerOutcome {
            result: metrics.clone(),
            terminal_state: TerminalState::CompileError,
        });
    }
    emit(RunnerEvent::Diagnostic {
        owner: "compiler".to_string(),
        diagnostics: Vec::new(),
    });
    Ok(session.root.join("zig-out/bin/atomis-session"))
}

#[expect(clippy::too_many_arguments, reason = "the run's state, threaded through; splitting it is MYP-878's runner refactor")]
async fn run_executable(
    session: &Session,
    settings: &SessionSettings,
    executables: Executables,
    probes: Vec<ProbeDescriptor>,
    file_ids: HashMap<u32, String>,
    test_catalog: &[TestCase],
    cancel: CancellationToken,
    events: Events,
    generated_path_str: String,
    mut metrics: RunResult,
) -> RunnerOutcome {
    let emit = |event: RunnerEvent| {
        let _ = events.send(event);
    };

    emit(RunnerEvent::State(RunState::Running));
    let mut forwarder = ProbeForwarder::new(&probes, events.clone());
    let marker_events = events.clone();
    // Shared with the quiet callback, which releases what is held back once
    // the program stops writing — a prompt before it waits for input, a
    // line before a long computation (see `execute_program`).
    let stderr_parser = std::sync::Mutex::new(MarkerParser::new(
        Stream::Stderr,
        true,
        file_ids.clone(),
        Box::new(move |stream, chunk, category, location| {
            let _ = marker_events.send(RunnerEvent::Output {
                stream,
                chunk: chunk.to_string(),
                category,
                source_location: location,
            });
        }),
    ));
    let lock = crate::languages::common::lock_parser;
    let run_events = events.clone();
    let execution = {
        let probe_reader = crate::languages::common::probe_reader(&mut forwarder, &events);
        let parser = &stderr_parser;
        let reader = &probe_reader;
        let lock_reader = crate::languages::common::lock_reader;
        let stdin = session.stdin().await;
        let execution = supervisor::run_with_stdin(
            &executables.program.to_string_lossy(),
            &[],
            RunOptions {
                cwd: session.root.join("src"),
                limits: ProcessLimits::new(settings.program_timeout_ms(), 512 * 1024, 512 * 1024),
                cancel: cancel.clone(),
                probe_fd: true,
                env: session.program_env(settings),
                sandbox: session.program_sandbox(settings),
                callbacks: StreamCallbacks {
                    stdout: Some(Box::new({
                        let events = run_events.clone();
                        move |chunk: &str| {
                            let _ = events.send(RunnerEvent::Output {
                                stream: Stream::Stdout,
                                chunk: chunk.to_string(),
                                category: OutputCategory::Program,
                                source_location: None,
                            });
                        }
                    })),
                    stderr: Some(Box::new(move |chunk: &str| lock(parser).push(chunk))),
                    probe: Some(Box::new(move |chunk: &[u8]| lock_reader(reader).push(chunk))),
                    probe_capped: Some(Box::new(move || lock_reader(reader).truncate())),
                    quiet: Some(Box::new(move || lock(parser).release())),
                },
            },
            stdin,
        )
        .await;
        let mut probe_reader = lock_reader(&probe_reader);
        probe_reader.end();
        (execution, probe_reader.error.clone())
    };
    let (execution, probe_error) = execution;
    lock(&stderr_parser).flush();
    metrics.execution_ms = execution.duration_ms;
    metrics.exit_code = execution.exit_code;
    metrics.signal = execution.signal.clone();
    metrics.timed_out = execution.timed_out;
    metrics.cancelled = execution.cancelled;
    if execution.cancelled || cancel.is_cancelled() {
        metrics.reason = Some("cancelled".to_string());
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::Cancelled,
        };
    }
    // As in `common::classify_execution`: a program that never started.
    if let Some(error) = &execution.start_error {
        metrics.reason = Some(error.clone());
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::RuntimeError,
        };
    }
    if execution.timed_out {
        metrics.reason = Some("execution timeout".to_string());
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::TimedOut,
        };
    }
    if execution.limit.is_some() || probe_error.is_some() {
        metrics.reason = Some(
            probe_error
                .unwrap_or_else(|| format!("{} limit exceeded", execution.limit.unwrap_or("runtime"))),
        );
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::RuntimeError,
        };
    }
    if execution.exit_code != Some(0) || execution.signal.is_some() {
        let location = find_runtime_location(&execution.stderr, &generated_path_str);
        emit(RunnerEvent::Diagnostic {
            owner: "runtime".to_string(),
            diagnostics: vec![AppDiagnostic {
                message: "Program panicked or exited abnormally".to_string(),
                path: None,
                severity: Severity::Error,
                line: location.map(|l| l.0).unwrap_or(1),
                column: location.map(|l| l.1).unwrap_or(1),
                end_line: None,
                end_column: None,
                code: None,
                source: Some("runtime".to_string()),
            }],
        });
        run_tests(session, settings, test_catalog, &executables.tests, &cancel, &events).await;
        metrics.reason = Some("abnormal exit".to_string());
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::RuntimeError,
        };
    }
    emit(RunnerEvent::Diagnostic {
        owner: "runtime".to_string(),
        diagnostics: Vec::new(),
    });
    run_tests(session, settings, test_catalog, &executables.tests, &cancel, &events).await;
    RunnerOutcome {
        result: metrics,
        terminal_state: TerminalState::Succeeded,
    }
}

fn find_runtime_location(stderr: &str, generated_path: &str) -> Option<(u32, u32)> {
    let needle = format!("{generated_path}:");
    let index = stderr.find(&needle)?;
    let rest = &stderr[index + needle.len()..];
    let line: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    let rest = rest.strip_prefix(&line)?.strip_prefix(':')?;
    let column: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
    Some((line.parse().ok()?, column.parse().ok()?))
}

struct TestRunState {
    started: HashMap<u32, String>,
    counts: (u32, u32, u32, u32),
    stderr_buffer: String,
        reported: std::collections::HashSet<String>,
    summary: Option<(u32, u32, u32, u32)>,
}

async fn run_tests(
    session: &Session,
    settings: &SessionSettings,
    catalog: &[TestCase],
    executable: &std::path::Path,
    cancel: &CancellationToken,
    events: &Events,
) {
    if catalog.is_empty() || cancel.is_cancelled() {
        return;
    }
    let _ = events.send(RunnerEvent::State(RunState::Testing));
    let state = Arc::new(Mutex::new(TestRunState {
        started: HashMap::new(),
        counts: (0, 0, 0, 0),
        stderr_buffer: String::new(),
        reported: std::collections::HashSet::new(),
        summary: None,
    }));
    let read_error: Arc<Mutex<Option<String>>> = Arc::new(Mutex::new(None));

    let reader_state = Arc::clone(&state);
    let reader_events = events.clone();
    let catalog_owned = catalog.to_vec();
    let mut reader = TestReader::new(Box::new(move |event| {
        let mut state = reader_state.lock().expect("test state");
        match event {
            RawTestEvent::TestStart { index, name } => {
                state.started.insert(index, name);
                state.stderr_buffer.clear();
            }
            RawTestEvent::TestResult {
                index,
                name,
                status,
                duration_ns,
                error,
            } => {
                state.started.remove(&index);
                match status {
                    RawTestStatus::Passed => state.counts.0 += 1,
                    RawTestStatus::Failed => state.counts.1 += 1,
                    RawTestStatus::Skipped => state.counts.2 += 1,
                    RawTestStatus::Leaked => state.counts.3 += 1,
                }
                let matched = match_runner_name(&catalog_owned, &name);
                if let Some(matched) = matched {
                    state.reported.insert(matched.test_id.clone());
                }
                let failing =
                    matches!(status, RawTestStatus::Failed | RawTestStatus::Leaked);
                let tail = state.stderr_buffer.trim().to_string();
                let message = if failing {
                    if tail.is_empty() {
                        error
                    } else {
                        Some(truncate_chars(&tail, 1200))
                    }
                } else {
                    None
                };
                let _ = reader_events.send(RunnerEvent::TestResult {
                    test_id: matched.map(|m| m.test_id.clone()),
                    name: matched.map(|m| m.name.clone()).unwrap_or(name),
                    status: match status {
                        RawTestStatus::Passed => TestStatus::Passed,
                        RawTestStatus::Failed => TestStatus::Failed,
                        RawTestStatus::Skipped => TestStatus::Skipped,
                        RawTestStatus::Leaked => TestStatus::Leaked,
                    },
                    duration_ms: duration_ns / 1_000_000.0,
                    message,
                });
                state.stderr_buffer.clear();
            }
            RawTestEvent::TestSummary {
                passed,
                failed,
                skipped,
                leaked,
            } => {
                state.summary = Some((passed, failed, skipped, leaked));
            }
        }
    }));

    let stderr_state = Arc::clone(&state);
    let execution = supervisor::run(
        &executable.to_string_lossy(),
        &[],
        RunOptions {
            cwd: session.root.join("src"),
            limits: ProcessLimits::for_test_runner(settings.timeout_ms),
            cancel: cancel.clone(),
            probe_fd: true,
            env: Vec::new(),
            sandbox: session.program_sandbox(settings),
            callbacks: StreamCallbacks {
                stdout: None,
                stderr: Some(Box::new(move |chunk: &str| {
                    stderr_state
                        .lock()
                        .expect("test stderr")
                        .stderr_buffer
                        .push_str(chunk);
                })),
                probe: Some(Box::new({
                    let error = Arc::clone(&read_error);
                    move |chunk: &[u8]| {
                        reader.push(chunk);
                        if let Some(message) = reader.error.clone() {
                            error.lock().expect("read error").get_or_insert(message);
                        }
                    }
                })),
                probe_capped: None,
                quiet: None,
            },
        },
    )
    .await;
    if execution.cancelled || cancel.is_cancelled() {
        return;
    }
    let mut state = state.lock().expect("test state");
    let started: Vec<String> = state.started.values().cloned().collect();
    let state = &mut *state;
    state.counts.1 += report_aborted_tests(
        started,
        &mut state.stderr_buffer,
        &execution.stderr,
        execution.timed_out,
        events,
        &|name| match_runner_name(catalog, name).map(|c| (c.test_id.clone(), c.name.clone())),
        &mut state.reported,
    );
    if execution.timed_out {
        state.counts.1 += crate::languages::common::report_timed_out_remainder(
            catalog,
            &mut state.reported,
            events,
        );
    }
    if let Some(limit) = execution.limit {
        // Stopped at a limit: what the runner summed up so far is not the
        // run's result.
        state.counts.1 += crate::languages::common::report_limit_remainder(limit, catalog, &mut state.reported, events);
        state.summary = None;
    }
    if let Some(message) = read_error.lock().expect("read error").clone() {
        let _ = events.send(RunnerEvent::Output {
            stream: Stream::Stderr,
            chunk: format!("test channel error: {message}\n"),
            category: OutputCategory::Error,
            source_location: None,
        });
    }
    let (passed, failed, skipped, leaked) = state.summary.unwrap_or(state.counts);
    let _ = events.send(RunnerEvent::TestSummary {
        passed,
        failed,
        skipped,
        leaked,
        duration_ms: execution.duration_ms,
    });
}

#[cfg(test)]
mod whole_run_tests {
    use crate::languages::runtime::TerminalState;
    use crate::languages::whole_run::whole_run;
    use crate::protocol::Language;

    #[tokio::test]
    async fn files_in_folders_find_the_runtime() {
        let run = whole_run(
            Language::Zig,
            &[
                (
                    "main.zig",
                    "const math = @import(\"utils/math.zig\");\npub fn main() void {\n    const sum = math.add(2, 3);\n    _ = sum;\n}\n",
                ),
                (
                    "utils/math.zig",
                    "const std = @import(\"std\");\nconst twice = @import(\"deep/er/twice.zig\");\npub fn add(a: i32, b: i32) i32 {\n    const added = a + b;\n    std.debug.print(\"added\\n\", .{});\n    for (0..2) |turn| {\n        std.debug.print(\"turn {d}\\n\", .{turn});\n    }\n    return twice.of(added);\n}\n",
                ),
                ("utils/deep/er/twice.zig", "pub fn of(x: i32) i32 {\n    const doubled = x * 2;\n    return doubled;\n}\n"),
            ],
        )
        .await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        assert_eq!(run.values["added"], [("5".to_string(), 1)]);
        assert_eq!(run.values["doubled"], [("10".to_string(), 1)]);
        assert_eq!(run.values["sum"], [("10".to_string(), 1)]);
        assert!(run.printed.contains(&("added\n".to_string(), Some(("src/utils/math.zig".to_string(), 5)))), "{:?}", run.printed);
    }
}
