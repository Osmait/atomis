//! Python runner mirrored from PyCompilerRunner.ts: instrument via python3,
//! run `python3 -u generated/main.py` with the sitecustomize runtime on
//! PYTHONPATH, tests via the custom stdlib runner emitting NDJSON on fd 3.

use std::sync::{Arc, Mutex as StdMutex};

use tokio_util::sync::CancellationToken;

use crate::languages::ndjson::{RawTestEvent, RawTestStatus, TestReader};
use crate::languages::packs;
use crate::protocol::{
    AppDiagnostic, Language, OutputCategory, RunResult, RunState, Severity, Stream, TestCase,
    TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};

use crate::languages::common::report_aborted_tests;
use crate::languages::common::{
    classify_execution, execute_program, instrument_files, truncate_chars, ExecuteConfig,
    InstrumentConfig,
};
use crate::languages::runtime::{cancelled_outcome, reset_generated, Events, RunnerEvent, RunnerOutcome, TerminalState};

pub fn is_py_test_file(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path);
    (name.starts_with("test_") && name.ends_with(".py")) || name.ends_with("_test.py")
}

pub fn discover_py_tests(files: &[crate::protocol::ProjectFile]) -> Vec<TestCase> {
    let mut tests = Vec::new();
    for file in files {
        if !is_py_test_file(&file.path) {
            continue;
        }
        // The runner executes module-level `test_*` functions AND the
        // methods of `unittest.TestCase` classes; the catalog has to know
        // both or class-based tests report as rows with no source line.
        let mut current_class: Option<String> = None;
        for (index, line) in file.source.split('\n').enumerate() {
            if let Some(rest) = line.strip_prefix("class ") {
                let name: String = rest
                    .chars()
                    .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
                    .collect();
                current_class = (!name.is_empty()).then_some(name);
                continue;
            }
            // Any statement back at column 0 ends the class body.
            if !line.is_empty() && !line.starts_with(char::is_whitespace) {
                current_class = None;
            }
            let trimmed = line.trim_start();
            let indent = line.len() - trimmed.len();
            let Some(rest) = trimmed.strip_prefix("def test") else {
                continue;
            };
            let name: String = rest
                .chars()
                .take_while(|c| c.is_ascii_alphanumeric() || *c == '_')
                .collect();
            let after = &rest[name.len()..];
            if !after.trim_start().starts_with('(') {
                continue;
            }
            let qualified = match (&current_class, indent) {
                // A module-level function must start with `test_` exactly.
                (_, 0) if name.starts_with('_') => format!("test{name}"),
                (_, 0) => continue,
                (Some(class), _) => format!("{class}.test{name}"),
                (None, _) => continue,
            };
            tests.push(TestCase {
                test_id: format!("{}:{}", file.path, index + 1),
                path: format!("src/{}", file.path),
                name: qualified,
                line: (index + 1) as u32,
                column: 1,
            });
        }
    }
    tests
}

pub fn match_py_test_name<'a>(catalog: &'a [TestCase], runner_name: &str) -> Option<&'a TestCase> {
    // The runner reports `module.test_x` or `module.Class.test_x`; the
    // catalog knows `test_x` and `Class.test_x`. Match by dotted suffix,
    // then break ties between files on the module stem.
    let by_suffix: Vec<&TestCase> = catalog
        .iter()
        .filter(|c| {
            runner_name == c.name
                || runner_name
                    .strip_suffix(&c.name)
                    .is_some_and(|head| head.ends_with('.'))
        })
        .collect();
    if by_suffix.len() <= 1 {
        return by_suffix.first().copied();
    }
    by_suffix
        .iter()
        .find(|candidate| {
            let stem = candidate
                .path
                .strip_prefix("src/")
                .unwrap_or(&candidate.path)
                .strip_suffix(".py")
                .unwrap_or(&candidate.path)
                .rsplit('/')
                .next()
                .unwrap_or("");
            runner_name
                .strip_suffix(&candidate.name)
                .and_then(|head| head.strip_suffix('.'))
                == Some(stem)
        })
        .copied()
        .or_else(|| by_suffix.first().copied())
}

/// The interpreter a run should use: the workspace's own virtualenv when
/// `uv add` has created one, so installed packages are importable, and the
/// system python otherwise.
fn python_command(root: &std::path::Path) -> String {
    let venv = root.join(".venv/bin/python");
    if venv.exists() {
        venv.to_string_lossy().into_owned()
    } else {
        "python3".to_string()
    }
}

fn py_env(root: &std::path::Path, with_runtime: bool) -> Vec<(String, String)> {
    let mut env = vec![
        // Bytecode goes to one cache in the workspace, never beside the
        // sources (no __pycache__ in the file tree), and is written. With a
        // prefix set Python looks for *every* module's bytecode there, the
        // standard library's included, so a prefix nobody writes means
        // compiling json, reprlib and the rest from source on every run:
        // ~90 ms of a ~110 ms run. Writing it, a run imports in ~30 ms.
        (
            "PYTHONPYCACHEPREFIX".into(),
            root.join(".pycache").to_string_lossy().into_owned(),
        ),
        // Python 3.13 colours its own tracebacks, and honours FORCE_COLOR
        // from whatever launched us — which buries the "File …, line N"
        // frame in escape codes and costs us the error's location. This
        // setting outranks both FORCE_COLOR and NO_COLOR, and touches only
        // the interpreter's own output: colours the program prints itself
        // still reach the terminal.
        ("PYTHON_COLORS".into(), "0".into()),
    ];
    if with_runtime {
        env.push((
            "PYTHONPATH".into(),
            root.join("generated").to_string_lossy().into_owned(),
        ));
    }
    env
}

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
    // Not as a server: the tests import main, which would start the server
    // a second time and fight it for its port.
    let test_catalog = if settings.serve { Vec::new() } else { discover_py_tests(&snapshot.files) };
    emit(RunnerEvent::TestCatalog(test_catalog.clone()));
    let _ = reset_generated(&session.root).await;
    let instrumenter = packs::instrumenter_path(Language::Py);
    let outcome = instrument_files(
        session,
        snapshot,
        settings,
        &cancel,
        &events,
        InstrumentConfig {
            source_name: "pylive-instrument",
            instruments: &|path| path.ends_with(".py") && !is_py_test_file(path),
            command: python_command(&session.root),
            command_prefix_args: vec![instrumenter.to_string_lossy().into_owned()],
            extra_args: &|_| Vec::new(),
            timeout_ms: 10_000,
            // The shared worker runs the system interpreter, whose `ast`
            // may not match a session venv's Python; those use the CLI.
            worker: (python_command(&session.root) == "python3").then(|| {
                crate::languages::instrument_worker::WorkerSpec {
                    program: "python3".to_string(),
                    script: packs::project_root().join("python/instrumenter/pylive_worker.py"),
                    per_session: false,
                    lang: None,
                }
            }),
        },
    )
    .await;
    metrics.instrumentation_ms = outcome.duration_ms;
    if outcome.cancelled {
        return cancelled_outcome(metrics, "superseded");
    }
    *session.probes.lock().await = outcome.probes.clone();
    emit(RunnerEvent::Catalog(outcome.probes.clone()));
    emit(RunnerEvent::Diagnostic {
        owner: "atomis-instrumenter".to_string(),
        diagnostics: outcome.diagnostics.clone(),
    });
    if !outcome.diagnostics.is_empty() {
        metrics.reason = Some("instrumentation error".to_string());
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::CompileError,
        };
    }

    emit(RunnerEvent::State(RunState::Running));
    let entry = session.root.join("generated/main.py");
    let execution = execute_program(
        &outcome.probes,
        &outcome.file_ids,
        &cancel,
        &events,
        ExecuteConfig {
            sandbox: session.program_sandbox(settings),
            command: python_command(&session.root),
            args: vec!["-u".into(), entry.to_string_lossy().into_owned()],
            cwd: session.root.join("src"),
            env: [py_env(&session.root, true), session.program_env(settings)].concat(),
            timeout_ms: settings.program_timeout_ms(),
            parse_stdout_markers: true,
            stdin: session.stdin().await,
        },
    )
    .await;
    if let Some(outcome) = classify_execution(&mut metrics, &execution, &cancel) {
        return outcome;
    }
    let result = &execution.result;
    if result.exit_code != Some(0) || result.signal.is_some() {
        let location = last_py_location(&result.stderr);
        emit(RunnerEvent::Diagnostic {
            owner: "runtime".to_string(),
            diagnostics: vec![AppDiagnostic {
                message: "Program raised or exited abnormally".to_string(),
                path: location.as_ref().map(|(path, _)| format!("src/{path}")),
                severity: Severity::Error,
                line: location.as_ref().map(|(_, line)| *line).unwrap_or(1),
                column: 1,
                end_line: None,
                end_column: None,
                code: None,
                source: Some("runtime".to_string()),
            }],
        });
        run_tests(session, settings, &test_catalog, &cancel, &events).await;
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
    run_tests(session, settings, &test_catalog, &cancel, &events).await;
    RunnerOutcome {
        result: metrics,
        terminal_state: TerminalState::Succeeded,
    }
}

/// Last `File "…/generated|src/x.py", line N` occurrence in a traceback.
///
/// `PYTHON_COLORS=0` keeps the interpreter from painting the frame, but the
/// escapes are stripped here too: a traceback can also reach us through a
/// wrapper that colours it, and losing the location is silent — the error
/// just stops pointing anywhere.
fn last_py_location(stderr: &str) -> Option<(String, u32)> {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    static ANSI: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    let re = RE.get_or_init(|| {
        regex::Regex::new(r#"File "(?:.*[/\\])?(?:generated|src)[/\\]([\w./-]+\.py)", line (\d+)"#)
            .expect("static")
    });
    let ansi = ANSI.get_or_init(|| regex::Regex::new(r"\x1b\[[0-9;]*m").expect("static"));
    let stderr = ansi.replace_all(stderr, "");
    re.captures_iter(&stderr)
        .last()
        .and_then(|capture| {
            Some((
                capture.get(1)?.as_str().to_string(),
                capture.get(2)?.as_str().parse().ok()?,
            ))
        })
}

async fn run_tests(
    session: &Session,
    settings: &SessionSettings,
    catalog: &[TestCase],
    cancel: &CancellationToken,
    events: &Events,
) {
    if catalog.is_empty() || cancel.is_cancelled() {
        return;
    }
    let _ = events.send(RunnerEvent::State(RunState::Testing));

    struct TestState {
        started: std::collections::HashMap<u32, String>,
        counts: (u32, u32, u32),
        stderr_buffer: String,
        reported: std::collections::HashSet<String>,
        summary: Option<(u32, u32, u32)>,
    }
    let state = Arc::new(StdMutex::new(TestState {
        started: std::collections::HashMap::new(),
        counts: (0, 0, 0),
        stderr_buffer: String::new(),
        reported: std::collections::HashSet::new(),
        summary: None,
    }));

    let reader_state = Arc::clone(&state);
    let reader_events = events.clone();
    let catalog_owned = catalog.to_vec();
    let mut reader = TestReader::new(Box::new(move |event| {
        let mut state = reader_state.lock().expect("py test state");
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
                let status = match status {
                    RawTestStatus::Passed => TestStatus::Passed,
                    RawTestStatus::Skipped => TestStatus::Skipped,
                    _ => TestStatus::Failed,
                };
                match status {
                    TestStatus::Passed => state.counts.0 += 1,
                    TestStatus::Failed => state.counts.1 += 1,
                    _ => state.counts.2 += 1,
                }
                let matched = match_py_test_name(&catalog_owned, &name);
                if let Some(matched) = matched {
                    state.reported.insert(matched.test_id.clone());
                }
                let tail = state.stderr_buffer.trim().to_string();
                let message = if status == TestStatus::Failed {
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
                    status,
                    duration_ms: duration_ns / 1_000_000.0,
                    message,
                });
                state.stderr_buffer.clear();
            }
            RawTestEvent::TestSummary {
                passed,
                failed,
                skipped,
                ..
            } => {
                state.summary = Some((passed, failed, skipped));
            }
        }
    }));

    let runner = packs::project_root().join("python/test-runner/atomis_test_runner.py");
    let mut args: Vec<String> = vec!["-u".into(), runner.to_string_lossy().into_owned()];
    let mut seen = std::collections::HashSet::new();
    for test in catalog {
        let path = session.root.join(&test.path).to_string_lossy().into_owned();
        if seen.insert(path.clone()) {
            args.push(path);
        }
    }
    let stderr_state = Arc::clone(&state);
    let execution = {
        let reader_ref = &mut reader;
        supervisor::run(
            &python_command(&session.root),
            &args,
            RunOptions {
                cwd: session.root.join("src"),
                limits: ProcessLimits::for_test_runner(settings.timeout_ms),
                cancel: cancel.clone(),
                probe_fd: true,
                env: py_env(&session.root, false),
                sandbox: session.program_sandbox(settings),
                callbacks: StreamCallbacks {
                    stdout: None,
                    stderr: Some(Box::new(move |chunk: &str| {
                        stderr_state
                            .lock()
                            .expect("py stderr")
                            .stderr_buffer
                            .push_str(chunk);
                    })),
                    probe: Some(Box::new(move |chunk: &[u8]| reader_ref.push(chunk))),
                    probe_capped: None,
                    quiet: None,
                },
            },
        )
        .await
    };
    reader.end();
    let read_error = reader.error.clone();
    if execution.cancelled || cancel.is_cancelled() {
        return;
    }
    let mut state = state.lock().expect("py test state");
    let started: Vec<String> = state.started.values().cloned().collect();
    let state = &mut *state;
    state.counts.1 += report_aborted_tests(
        started,
        &mut state.stderr_buffer,
        &execution.stderr,
        execution.timed_out,
        events,
        &|name| match_py_test_name(catalog, name).map(|c| (c.test_id.clone(), c.name.clone())),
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
    if state.summary.is_none()
        && execution.exit_code != Some(0)
        && !state.stderr_buffer.trim().is_empty()
    {
        let _ = events.send(RunnerEvent::Output {
            stream: Stream::Stderr,
            chunk: state.stderr_buffer.clone(),
            category: OutputCategory::Error,
            source_location: None,
        });
    }
    if let Some(message) = read_error {
        let _ = events.send(RunnerEvent::Output {
            stream: Stream::Stderr,
            chunk: format!("test channel error: {message}\n"),
            category: OutputCategory::Error,
            source_location: None,
        });
    }
    let (passed, failed, skipped) = state.summary.unwrap_or(state.counts);
    let _ = events.send(RunnerEvent::TestSummary {
        passed,
        failed,
        skipped,
        leaked: 0,
        duration_ms: execution.duration_ms,
    });
}

#[cfg(test)]
mod tests {
    use super::{discover_py_tests, last_py_location, match_py_test_name};
    use crate::protocol::TestCase;

    #[test]
    fn the_traceback_location_survives_a_coloured_frame() {
        // Exactly what Python 3.13 writes when something upstream exported
        // FORCE_COLOR: the path and the line number are wrapped in escapes.
        let coloured = "Traceback (most recent call last):\n  File \u{1b}[35m\"/tmp/atomis/abc/generated/main.py\"\u{1b}[0m, line \u{1b}[35m2\u{1b}[0m, in \u{1b}[35m<module>\u{1b}[0m\n\u{1b}[1;35mValueError\u{1b}[0m: \u{1b}[35mboom\u{1b}[0m\n";
        assert_eq!(
            last_py_location(coloured),
            Some(("main.py".to_string(), 2))
        );
    }

    #[test]
    fn the_deepest_frame_wins_and_plain_output_still_maps() {
        let plain = concat!(
            "Traceback (most recent call last):\n",
            "  File \"/tmp/atomis/abc/generated/main.py\", line 7, in <module>\n",
            "  File \"/tmp/atomis/abc/generated/helper.py\", line 3, in run\n",
            "ValueError: boom\n"
        );
        assert_eq!(
            last_py_location(plain),
            Some(("helper.py".to_string(), 3))
        );
        assert_eq!(last_py_location("no traceback here"), None);
    }

    #[test]
    fn the_catalog_knows_functions_and_testcase_methods() {
        let files = vec![crate::protocol::ProjectFile {
            path: "sample_test.py".into(),
            uri: "file:///sample_test.py".into(),
            source: concat!(
                "import unittest\n",
                "def test_plain():\n",
                "    assert True\n",
                "class TestThings(unittest.TestCase):\n",
                "    def test_case_passes(self):\n",
                "        self.assertEqual(2, 2)\n",
                "def helper():\n",
                "    pass\n",
                "def not_a_test():\n",
                "    pass\n",
            )
            .into(),
        }];
        let catalog = discover_py_tests(&files);
        let names: Vec<&str> = catalog.iter().map(|c| c.name.as_str()).collect();
        assert_eq!(names, vec!["test_plain", "TestThings.test_case_passes"]);
        assert_eq!(catalog[1].line, 5);
    }

    #[test]
    fn runner_names_map_back_to_both_shapes() {
        let case = |name: &str, path: &str| TestCase {
            test_id: format!("{path}:{name}"),
            path: format!("src/{path}"),
            name: name.into(),
            line: 1,
            column: 1,
        };
        let catalog = vec![
            case("test_plain", "sample_test.py"),
            case("TestThings.test_case_passes", "sample_test.py"),
            case("test_plain", "other_test.py"),
        ];
        let hit = match_py_test_name(&catalog, "sample_test.TestThings.test_case_passes")
            .expect("class method matches");
        assert_eq!(hit.name, "TestThings.test_case_passes");
        // Two files share a function name: the module stem decides.
        let hit = match_py_test_name(&catalog, "other_test.test_plain").expect("matches");
        assert_eq!(hit.path, "src/other_test.py");
        assert!(match_py_test_name(&catalog, "sample_test.test_unknown").is_none());
    }
}

#[cfg(test)]
mod probe_limit_tests {
    use crate::domain::session::SessionSettings;
    use crate::languages::runtime::RunnerEvent;
    use crate::protocol::{Language, ProjectFile, TestStatus};

    /// A suite of passing tests whose results outgrow the test runner's
    /// 1 MiB channel: the run is stopped, and its summary must not read as
    /// a passing run of whatever finished before the stop.
    #[tokio::test]
    async fn a_run_stopped_at_the_probe_cap_reports_its_unrun_tests() {
        let root = std::env::temp_dir().join(format!("atomis-py-cap-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(root.join("src")).unwrap();
        let padding = "a".repeat(300);
        let source: String = (0..4000).map(|n| format!("def test_{n}_{padding}():\n    pass\n")).collect();
        std::fs::write(root.join("src/test_many.py"), &source).unwrap();
        let file = ProjectFile { path: "test_many.py".into(), uri: "file:///x/test_many.py".into(), source };
        let catalog = super::discover_py_tests(std::slice::from_ref(&file));
        assert_eq!(catalog.len(), 4000);
        let mut session = crate::domain::scheduler::tests::test_session_for(Language::Py, SessionSettings::default(), root.clone());
        // The runner script lives in the repository, as it does when served.
        std::sync::Arc::get_mut(&mut session).expect("one owner").sandbox_policy =
            std::sync::Arc::new(crate::exec::sandbox::policy_for(&root, &crate::languages::packs::project_root(), None));
        let settings = SessionSettings::default();
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        super::run_tests(&session, &settings, &catalog, &tokio_util::sync::CancellationToken::new(), &events).await;
        drop(events);
        let _ = std::fs::remove_dir_all(&root);
        let (mut results, mut passed, mut not_run, mut summary, mut said) = (0, 0, 0, None, false);
        while let Some(event) = received.recv().await {
            match event {
                RunnerEvent::TestResult { status, message, .. } => {
                    results += 1;
                    if status == TestStatus::Passed {
                        passed += 1;
                    }
                    if status == TestStatus::Failed && message.as_deref().is_some_and(|m| m.starts_with("not run")) {
                        not_run += 1;
                    }
                }
                RunnerEvent::TestSummary { passed, failed, .. } => summary = Some((passed, failed)),
                RunnerEvent::Output { chunk, .. } if chunk.contains("probes limit exceeded") => said = true,
                _ => {}
            }
        }
        assert!(passed < 4000, "the cap never stopped the run ({passed} passed)");
        assert!(said, "the stop was not reported");
        assert!(not_run > 0, "no test reported as not run");
        assert_eq!(results, 4000, "every test gets a result");
        let (summary_passed, summary_failed) = summary.expect("a summary");
        assert_eq!(summary_passed + summary_failed, 4000);
        assert!(summary_failed >= not_run);
    }

    /// A run that times out and, while stopping, outgrows its stdout limit
    /// (a SIGTERM handler that prints): both stops are real, and each test
    /// left without a result still gets exactly one.
    #[tokio::test]
    async fn a_run_stopped_twice_reports_each_test_once() {
        let root = std::env::temp_dir().join(format!("atomis-py-twice-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(root.join("src")).unwrap();
        let source = "import os, signal, sys, time\n\
def flood(*_):\n    sys.stdout.write('x' * 2_000_000)\n    sys.stdout.flush()\n    os._exit(1)\n\
signal.signal(signal.SIGTERM, flood)\n\
def test_slow():\n    time.sleep(30)\n\
def test_never():\n    pass\n"
            .to_string();
        std::fs::write(root.join("src/test_twice.py"), &source).unwrap();
        let file = ProjectFile { path: "test_twice.py".into(), uri: "file:///x/test_twice.py".into(), source };
        let catalog = super::discover_py_tests(std::slice::from_ref(&file));
        assert_eq!(catalog.len(), 2);
        let mut session = crate::domain::scheduler::tests::test_session_for(Language::Py, SessionSettings::default(), root.clone());
        std::sync::Arc::get_mut(&mut session).expect("one owner").sandbox_policy =
            std::sync::Arc::new(crate::exec::sandbox::policy_for(&root, &crate::languages::packs::project_root(), None));
        let settings = SessionSettings { timeout_ms: 1000, ..SessionSettings::default() };
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        super::run_tests(&session, &settings, &catalog, &tokio_util::sync::CancellationToken::new(), &events).await;
        drop(events);
        let _ = std::fs::remove_dir_all(&root);
        let (mut results, mut summary, mut limited) = (Vec::new(), None, false);
        while let Some(event) = received.recv().await {
            match event {
                RunnerEvent::TestResult { name, status, .. } => results.push((name, status)),
                RunnerEvent::TestSummary { passed, failed, .. } => summary = Some((passed, failed)),
                RunnerEvent::Output { chunk, .. } if chunk.contains("limit exceeded") => limited = true,
                _ => {}
            }
        }
        assert!(limited, "the limit went unreported: {results:?}");
        assert_eq!(results.len(), 2, "{results:?}");
        assert_eq!(summary, Some((0, 2)));
    }

}
