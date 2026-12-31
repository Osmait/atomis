//! Zig runner mirrored from CompilerRunner.ts: instrument every .zig file,
//! compile `zig build instrumented [tests]`, execute with probe fd 3 and
//! marker-parsed stderr, then run the custom test runner.

use std::collections::HashMap;

use tokio_util::sync::CancellationToken;

use crate::languages::common::{compile_failure_reason, crash_location, editor_columns, instrument_files, truncate_chars, ColumnUnit, InstrumentConfig};
use crate::languages::markers::MarkerParser;
use crate::languages::fallback::{self, BuildFailed};
use crate::languages::packs;
use crate::languages::test_run::{self, TestRun};
use crate::protocol::{
    AppDiagnostic, Language, OutputCategory, ProbeDescriptor, RunResult, RunState, Severity,
    Stream, TestCase,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};

use crate::languages::runtime::{
    cancelled_outcome, reset_generated, Events, ProbeForwarder,
    RunnerEvent, RunnerOutcome, TerminalState,
};
use crate::languages::zig::compile_server;
use crate::languages::zig::diagnostics::{discover_tests, match_runner_name, parse_compiler_diagnostics_with_origin};

pub async fn run(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: CancellationToken,
    events: Events,
) -> RunnerOutcome {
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

    let instrumenter = packs::instrumenter_path(Language::Zig);
    let outcome = instrument_files(
        session,
        snapshot,
        settings,
        &cancel,
        &events,
        InstrumentConfig {
            source_name: "runzig-instrument",
            instruments: &|path| path.to_lowercase().ends_with(".zig"),
            command: instrumenter.to_string_lossy().into_owned(),
            command_prefix_args: Vec::new(),
            // The runtime is only at the top of `generated/`, and Zig
            // resolves an import from the file that has it.
            extra_args: &|path| {
                let up = "../".repeat(path.matches('/').count());
                vec!["--runtime-import".into(), format!("{up}runzig_runtime.zig")]
            },
            timeout_ms: 5000,
            worker: None,
        },
    )
    .await;
    metrics.instrumentation_ms = outcome.duration_ms;
    if outcome.cancelled {
        return cancelled_outcome(metrics, "superseded");
    }
    let probes = outcome.probes;
    let file_ids = outcome.file_ids;
    *session.probes.lock().await = probes.clone();
    emit(RunnerEvent::Catalog(probes.clone()));
    let failed = !outcome.diagnostics.is_empty();
    emit(RunnerEvent::Diagnostic {
        owner: "atomis-instrumenter".to_string(),
        diagnostics: outcome.diagnostics,
    });
    if failed {
        metrics.reason = Some("instrumentation error".to_string());
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::CompileError,
        };
    }

    emit(RunnerEvent::State(RunState::Compiling));
    let (executables, metrics) = match build_program(session, snapshot, settings, &test_catalog, &cancel, &events, metrics).await {
        Ok(built) => built,
        Err(outcome) => return outcome,
    };

    run_executable(
        session,
        settings,
        executables,
        probes,
        file_ids,
        &test_catalog,
        cancel,
        events,
        &snapshot.files,
        metrics,
    )
    .await
}

/// The program and its tests, or how the run ends without them.
async fn build_program(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    test_catalog: &[TestCase],
    cancel: &CancellationToken,
    events: &Events,
    metrics: RunResult,
) -> Result<(Executables, RunResult), RunnerOutcome> {
    fallback::build(session, snapshot, cancel, events, metrics, async |events, metrics| {
        compile(session, snapshot, settings, test_catalog, cancel.clone(), events, metrics)
            .await
            // What the compiler wrote is in the events.
            .map_err(|outcome| BuildFailed { outcome, errors: String::new() })
    })
    .await
}

/// Builds what is in `generated/`, and the tests when there are any.
async fn compile(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    test_catalog: &[TestCase],
    cancel: CancellationToken,
    events: Events,
    mut metrics: RunResult,
) -> Result<(Executables, RunResult), RunnerOutcome> {
    let generated_path_str = session.root.join("generated/main.zig").to_string_lossy().to_string();
    let emit = |event: RunnerEvent| {
        let _ = events.send(event);
    };
    // The incremental compile server first, or the compiler alone, when the
    // session qualifies; `None` means "build the classic way", silently.
    let compile_started = std::time::Instant::now();
    let way = if compile_server::eligible(&session.id, &session.root).await {
        Some(FastWay::Server)
    } else if compile_server::direct(&session.root).await {
        Some(FastWay::Once)
    } else {
        None
    };
    let fast = match way {
        Some(way) => fast_compile(way, session, settings, !test_catalog.is_empty(), &cancel).await,
        None => None,
    };
    if cancel.is_cancelled() {
        metrics.compilation_ms = compile_started.elapsed().as_secs_f64() * 1000.0;
        return Err(cancelled_outcome(metrics, "superseded"));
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
        Some(Err(Refused { errors, timed_out })) => {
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
            metrics.timed_out = timed_out;
            metrics.exit_code = (!timed_out).then_some(1);
            metrics.reason = Some(if timed_out { "compilation timed out" } else { "compiler error" }.to_string());
            return Err(RunnerOutcome {
                result: metrics,
                terminal_state: TerminalState::CompileError,
            });
        }
        None => match classic_compile(session, settings, &snapshot.files, test_catalog, &cancel, &events, &generated_path_str, &mut metrics).await {
            Ok(executable) => (executable, session.root.join("zig-out/bin/atomis-tests")),
            Err(outcome) => return Err(outcome),
        },
    };
    Ok((Executables { program: executable, tests: test_executable }, metrics))
}

struct Executables {
    program: std::path::PathBuf,
    tests: std::path::PathBuf,
}

#[derive(Clone, Copy)]
enum FastWay {
    /// The compile server of the session.
    Server,
    /// A compiler for this build only.
    Once,
}

/// A program that did not compile: the errors in the compiler's text format.
struct Refused {
    errors: String,
    timed_out: bool,
}

/// The program and, when there are tests, the test binary, each from its
/// compiler, in parallel. `None`: build the classic way instead.
async fn fast_compile(
    way: FastWay,
    session: &Session,
    settings: &SessionSettings,
    has_tests: bool,
    cancel: &CancellationToken,
) -> Option<Result<(std::path::PathBuf, std::path::PathBuf), Refused>> {
    use compile_server::{Kind, Update};
    // The compiler needs none of what Network or Serve widen, and a policy
    // that changed with them restarted both servers (and their warm cache)
    // on every toggle.
    let sandbox = settings.sandbox.then(|| std::sync::Arc::clone(&session.sandbox_policy));
    let build = async |kind| match way {
        FastWay::Server => compile_server::update(&session.id, kind, &session.root, sandbox.as_ref(), cancel).await,
        FastWay::Once => compile_server::build_once(kind, &session.root, sandbox.as_ref(), cancel).await,
    };
    let program = build(Kind::Program);
    let tests = async {
        if has_tests {
            build(Kind::Tests).await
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
            let mut refused = Refused { errors: String::new(), timed_out: false };
            for update in [program, tests] {
                match update {
                    Update::Failed(text) => refused.errors.push_str(&text),
                    Update::TimedOut => refused.timed_out = true,
                    Update::Built(_) => {}
                }
            }
            Some(Err(refused))
        }
        _ => None,
    }
}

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

/// `zig build instrumented [tests]`: the path for package dependencies, for
/// libc on Linux, and whenever the compiler alone cannot be used. On
/// failure, the finished outcome to return.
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
    files: &[crate::protocol::ProjectFile],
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
        let location = crash_location(&execution.stderr, &session.root, files, "zig");
        let mut diagnostics = vec![AppDiagnostic {
            message: "Program panicked or exited abnormally".to_string(),
            path: location.as_ref().map(|(path, _, _)| path.clone()),
            severity: Severity::Error,
            line: location.as_ref().map_or(1, |(_, line, _)| *line),
            column: location.as_ref().and_then(|(_, _, column)| *column).unwrap_or(1),
            end_line: None,
            end_column: None,
            code: None,
            source: Some("runtime".to_string()),
        }];
        editor_columns(&mut diagnostics, &session.root, files, ColumnUnit::Bytes, true);
        emit(RunnerEvent::Diagnostic { owner: "runtime".to_string(), diagnostics });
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

async fn run_tests(
    session: &Session,
    settings: &SessionSettings,
    catalog: &[TestCase],
    executable: &std::path::Path,
    cancel: &CancellationToken,
    events: &Events,
) {
    test_run::run(
        TestRun {
            session,
            settings,
            catalog,
            command: executable.to_string_lossy().into_owned(),
            args: Vec::new(),
            env: Vec::new(),
            matching: match_runner_name,
            // A panic says what happened first, and then where.
            shorten: truncate_chars,
        },
        cancel,
        events,
    )
    .await;
}

#[cfg(test)]
mod whole_run_tests {
    use crate::languages::runtime::TerminalState;
    use crate::languages::whole_run::{column, whole_run};
    use crate::domain::session::{SessionSettings, Snapshot};
    use crate::languages::runtime::RunnerEvent;
    use crate::protocol::{Language, Severity, TestStatus};
    use tokio_util::sync::CancellationToken;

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

    #[tokio::test]
    async fn a_test_that_ends_the_process_does_not_hide_the_others() {
        let source = r#"const std = @import("std");
pub fn main() void {}
test "a passes" {}
test "b says" {
    try std.testing.expectEqual(@as(u8, 3), 4);
}
test "c is quiet" {
    return error.Quiet;
}
test "d panics" {
    @panic("boom");
}
test "e says" {
    try std.testing.expectEqual(@as(u8, 5), 6);
}
test "f ends it" {
    std.process.exit(0);
}
test "g passes and prints" {
    std.debug.print("not for h\n", .{});
}
test "h is quiet" {
    return error.Last;
}
"#;
        let run = whole_run(Language::Zig, &[("main.zig", source)]).await;
        run.every_test_has_a_result();
        assert_eq!(run.summary, Some((2, 6, 0)), "{:#?}", run.tests);
        assert_eq!(run.test("a passes").0, TestStatus::Passed);
        assert_eq!(run.test("b says"), (TestStatus::Failed, "expected 3, found 4".into()));
        assert_eq!(run.test("c is quiet"), (TestStatus::Failed, "Quiet".into()));
        let (status, message) = run.test("d panics");
        assert!(status == TestStatus::Failed && message.contains("boom") && !message.contains("expected"), "{message}");
        assert_eq!(run.test("e says"), (TestStatus::Failed, "expected 5, found 6".into()));
        let (status, message) = run.test("f ends it");
        assert!(status == TestStatus::Failed && message.contains("the process ended while this test ran"), "{message}");
        assert_eq!(run.test("g passes and prints").0, TestStatus::Passed);
        assert_eq!(run.test("h is quiet"), (TestStatus::Failed, "Last".into()));
    }

    /// A probe is a use, and `_ = &x` might change `x`: the copy compiled and
    /// ran what the compiler refuses.
    #[tokio::test]
    async fn what_the_compiler_refuses_does_not_run() {
        let source = "const std = @import(\"std\");\npub fn main() void {\n    var never: u8 = 1;\n    const used = 3;\n    _ = used;\n    std.debug.print(\"{d}\\n\", .{used + never});\n}\n";
        let run = whole_run(Language::Zig, &[("main.zig", source)]).await;
        assert_eq!(run.state, TerminalState::CompileError, "{}", run.output);
        let mut said: Vec<_> = run.diagnostics.iter().filter(|d| d.severity == Severity::Error).map(|d| (d.path.as_deref(), d.line, d.column, d.message.as_str())).collect();
        said.sort();
        let path = Some("src/main.zig");
        assert_eq!(
            said,
            [
                (path, 3, 9, "local variable is never mutated"),
                (path, 5, 9, "pointless discard of local constant"),
            ]
        );
    }

    #[tokio::test]
    async fn a_name_in_quotes_is_shown() {
        let source = "const std = @import(\"std\");\npub fn main() void {\n    const @\"type\": u32 = 4;\n    const @\"a \\\"b\\\"\": u32 = 5;\n    for (0..2) |@\"for\"| std.debug.print(\"{d} {d}\\n\", .{ @\"type\" + @\"for\", @\"a \\\"b\\\"\" });\n}\n";
        let run = whole_run(Language::Zig, &[("main.zig", source)]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        assert_eq!(run.values["type"], [("4".to_string(), 1)]);
        assert_eq!(run.values["a \"b\""], [("5".to_string(), 1)]);
    }

    /// It said 1:1 and no file when another file, or a long line, was the place.
    #[tokio::test]
    async fn a_panic_is_where_the_user_wrote_it() {
        let math = "pub fn half(n: u32) u32 {\n    const zero = n - n; if (zero == 0) @panic(\"half\"); return zero;\n}\n";
        let main = "const math = @import(\"utils/math.zig\");\npub fn main() void {\n    const n = math.half(3); _ = n;\n}\n";
        let run = whole_run(Language::Zig, &[("main.zig", main), ("utils/math.zig", math)]).await;
        let places: Vec<_> = run.diagnostics.iter().filter(|d| d.source.as_deref() == Some("runtime")).map(|d| (d.path.as_deref(), d.line, d.column)).collect();
        assert_eq!(places, [(Some("src/utils/math.zig"), 2, column(math, 2, "@panic"))], "{}", run.output);
    }

    #[tokio::test]
    async fn what_compile_log_writes_is_said() {
        let source = "pub fn main() void {\n    @compileLog(\"size\", @sizeOf(u64));\n}\n";
        let run = whole_run(Language::Zig, &[("main.zig", source)]).await;
        assert_eq!(run.state, TerminalState::CompileError);
        let all = format!("{} {:?}", run.output, run.diagnostics);
        assert!(all.contains("@as(comptime_int, 8)"), "{all}");
    }

    /// Nobody uses the name, but it is written to see its value.
    #[tokio::test]
    async fn a_name_that_nobody_uses_has_its_value() {
        for (source, name, value) in [("pub fn main() void { const x: i32 = 7; }\n", "x", "7"), ("pub fn main() void { const answer = 9; }\n", "answer", "9")] {
            let run = whole_run(Language::Zig, &[("main.zig", source)]).await;
            assert_eq!(run.state, TerminalState::Succeeded, "{} {:?}", run.output, run.diagnostics);
            assert_eq!(run.values[name], [(value.to_string(), 1)]);
        }
    }

    /// Runs `main.zig` in the session of `root` with this input.
    async fn run_in(root: &std::path::Path, main: &str, input: &str) -> (TerminalState, Vec<RunnerEvent>) {
        // The sandbox of Linux is not what is looked at here.
        let settings = SessionSettings { sandbox: false, ..SessionSettings::default() };
        std::fs::write(root.join("src/main.zig"), main).unwrap();
        let session = crate::domain::scheduler::tests::test_session_for(Language::Zig, settings.clone(), root.to_path_buf());
        session.set_input(input.to_string()).await.unwrap();
        let uri = format!("file://{}/src/main.zig", root.display());
        let files = vec![crate::protocol::ProjectFile { path: "main.zig".into(), uri: uri.clone(), source: main.into() }];
        let snapshot = Snapshot { version: 1, uri, source: main.into(), files, updated_at: 0 };
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        let outcome = super::run(&session, &snapshot, &settings, CancellationToken::new(), events).await;
        let mut all = Vec::new();
        while let Some(event) = received.recv().await {
            all.push(event);
        }
        (outcome.terminal_state, all)
    }

    fn value(events: &[RunnerEvent], name: &str) -> Option<String> {
        events.iter().find_map(|event| match event {
            RunnerEvent::Probe { raw, .. } if raw.name == name => Some(raw.preview.clone()),
            _ => None,
        })
    }

    /// `zig build` compiles the program of `build.zig` in each new session:
    /// three seconds that only a session with packages needs.
    #[tokio::test]
    async fn only_a_session_with_packages_needs_zig_build() {
        let root = std::env::temp_dir().join(format!("atomis-zig-direct-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(root.join("src")).unwrap();
        let root = root.canonicalize().unwrap();
        crate::languages::packs::scaffold(Language::Zig, &root).await.unwrap();
        // Kept over the runs: `zig build` is seen by the folder it installs in.
        let built = || root.join("zig-out").exists();

        // The input is another one and the text the same.
        let reads = "const std = @import(\"std\");\npub fn main() void {\n    var byte: [1]u8 = .{0};\n    const count = std.posix.read(0, &byte) catch 9;\n    const read = byte[0] + count * 100;\n    _ = read;\n}\ntest \"t\" {}\n";
        for (input, want) in [("A", "165"), ("B", "166"), ("", "0")] {
            let (state, events) = run_in(&root, reads, input).await;
            assert_eq!((state, value(&events, "read").as_deref()), (TerminalState::Succeeded, Some(want)), "{input:?}");
            assert!(events.iter().any(|event| matches!(event, RunnerEvent::TestSummary { passed: 1, failed: 0, .. })));
        }
        // What the compiler refuses, in the program and in a test only.
        for (source, line) in [("pub fn main() void {\n    const a: u8 = 300;\n    _ = a;\n}\n", 2), ("pub fn main() void {}\ntest \"t\" {\n    const a: u8 = 300;\n    _ = a;\n}\n", 3)] {
            let (state, events) = run_in(&root, source, "").await;
            assert_eq!(state, TerminalState::CompileError);
            let found: Vec<_> = events
                .iter()
                .filter_map(|event| match event {
                    RunnerEvent::Diagnostic { owner, diagnostics } if owner == "compiler" => Some(diagnostics),
                    _ => None,
                })
                .flatten()
                .map(|d| (d.path.as_deref(), d.line, d.column))
                .collect();
            assert_eq!(found, [(Some("src/main.zig"), line, 19)]);
        }
        #[cfg(not(target_os = "linux"))]
        assert!(!built(), "zig build was used");

        let pack = root.join("pack");
        std::fs::create_dir_all(&pack).unwrap();
        std::fs::write(pack.join("pack.zig"), "pub fn seven() u32 {\n    return 7;\n}\n").unwrap();
        std::fs::write(pack.join("build.zig"), "pub fn build(b: *@import(\"std\").Build) void {\n    _ = b.addModule(\"pack\", .{ .root_source_file = b.path(\"pack.zig\") });\n}\n").unwrap();
        let manifest = std::fs::read_to_string(root.join("build.zig.zon")).unwrap();
        std::fs::write(root.join("build.zig.zon"), manifest.replacen(".paths", ".dependencies = .{ .pack = .{ .path = \"pack\" } },\n    .paths", 1)).unwrap();
        let (state, events) = run_in(&root, "const pack = @import(\"pack\");\npub fn main() void {\n    const got = pack.seven();\n    _ = got;\n}\n", "").await;
        assert_eq!((state, value(&events, "got").as_deref()), (TerminalState::Succeeded, Some("7")));
        assert!(built());
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[cfg(test)]
mod fallback_tests {
    use super::*;
    use crate::languages::fallback::testing::{all, assert_ran_without_values, problems, told, Fixture};
    use tokio::sync::mpsc::unbounded_channel;

    /// The call that Atomis put there is not good; the program is.
    const SOURCE: &str = r#"const std = @import("std");
pub fn main() void {
    const price: i32 = 44;
    std.debug.print("{d}\n", .{price});
}
"#;
    const BROKEN: &str = r#"const std = @import("std");
pub fn main() void {
    const price: i32 = 44; @import("runzig_runtime.zig").gone("a", price);
    std.debug.print("{d}\n", .{price});
}
"#;
    /// And a mistake of the user, next to a call that is good.
    const WRONG: &str = r#"const std = @import("std");
pub fn main() void {
    const price: i32 = nothing;
    std.debug.print("{d}\n", .{price});
}
"#;
    const WRONG_WITH_VALUES: &str = r#"const std = @import("std");
pub fn main() void {
    const price: i32 = nothing; @import("runzig_runtime.zig").probe("a", price, .{ .line = 3, .column = 11, .name = "price" });
    std.debug.print("{d}\n", .{price});
}
"#;

    #[tokio::test]
    async fn a_program_that_only_builds_without_values_runs_without_them() {
        if std::process::Command::new("zig").arg("version").output().is_err() {
            return; // No Zig on this machine: nothing to build with.
        }
        let mut f = Fixture::new(Language::Zig, "main.zig", SOURCE, BROKEN).await;
        let (events, receiver) = unbounded_channel();
        let built = build_program(&f.session, &f.snapshot, &f.settings, &[], &f.cancel, &events, RunResult::default()).await;
        let events = all(receiver);
        assert!(built.is_ok(), "{events:?}");
        assert_ran_without_values(&events);
        assert_eq!(f.output(&built.unwrap_or_else(|_| panic!("built")).0.program), "44\n");

        // An error of the user is told as if there was no second build.
        f.write("main.zig", WRONG, WRONG_WITH_VALUES);
        let (events, receiver) = unbounded_channel();
        assert!(compile(&f.session, &f.snapshot, &f.settings, &[], f.cancel.clone(), events, RunResult::default()).await.is_err());
        let expected = all(receiver);
        assert!(problems(&expected).iter().any(|problem| problem.message.contains("nothing")), "{expected:?}");
        let (events, receiver) = unbounded_channel();
        assert!(build_program(&f.session, &f.snapshot, &f.settings, &[], &f.cancel, &events, RunResult::default()).await.is_err());
        assert_eq!(told(&all(receiver)), told(&expected));
        compile_server::forget(&f.session.id).await;
    }
}
