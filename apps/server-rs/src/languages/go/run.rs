//! Go runner mirrored from GoCompilerRunner.ts: instrument non-test .go
//! files, `go build ./generated`, execute, then `go test -json ./src`.

use std::sync::OnceLock;

use regex::Regex;
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::languages::packs;
use crate::protocol::{
    AppDiagnostic, Language, OutputCategory, RunResult, RunState, Severity, Stream, TestCase,
    TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};

use crate::languages::common::{
    crash_location, editor_columns, ColumnUnit, classify_execution, compile_failure_reason, dedupe_diagnostics, execute_program, instrument_files, truncate_chars,
    ExecuteConfig, InstrumentConfig,
};
use crate::languages::runtime::{cancelled_outcome, reset_generated, Events, RunnerEvent, RunnerOutcome, TerminalState};

const COMPILE_TIMEOUT_MS: u64 = 60_000;

/// The build cache every session shares, like Zig's global cache beside it
/// in the toolchain cache (granted to the sandbox for the same reason).
///
/// A per-session cache rebuilt the runtime and the standard library for
/// every new session: 2.5-4 s and about 9 CPU-seconds before the first run
/// of each one. Go's cache is content-addressed, safe for concurrent
/// `go` processes, and trims itself. Falls back to the session directory
/// when the shared one cannot be created.
fn go_cache(root: &std::path::Path) -> std::path::PathBuf {
    let shared = crate::exec::sandbox::toolchain_cache_root().join("go-build");
    if std::fs::create_dir_all(&shared).is_ok() {
        shared
    } else {
        root.join(".gocache")
    }
}

/// Linker flags for every binary a run builds: no symbol table and no
/// DWARF. The Go linker was the largest steady-state cost of a Go run in
/// the CPU profile, and the debug info it wrote was never read — a panic is
/// located through the runtime's pclntab, which these flags keep.
const LDFLAGS: &str = "-ldflags=-s -w";

/// `go test` for the visible source, started with the run rather than after
/// it: it reads only `src/`, so it can build and run while the program is
/// instrumented, compiled and executed. Killed if the run ends early.
struct TestRun(tokio::task::JoinHandle<supervisor::ProcessResult>);

impl Drop for TestRun {
    fn drop(&mut self) {
        self.0.abort();
    }
}

fn start_tests(session: &Session, settings: &SessionSettings, cancel: &CancellationToken) -> TestRun {
    let root = session.root.clone();
    // Compiling writes the shared build cache; running the tests is the
    // user's code and must not (see `without_shared_cache_writes`). `go
    // test` does both in one process tree, so it is split in two: `go test
    // -c`, then the binary under test2json, which is what `go test -json`
    // runs it under.
    let compile_sandbox = session.sandbox(settings);
    let run_sandbox = session.program_sandbox(settings);
    let cancel = cancel.clone();
    let timeout = (settings.timeout_ms + COMPILE_TIMEOUT_MS).max(10_000);
    TestRun(tokio::spawn(async move {
        let options = |sandbox, cwd: std::path::PathBuf| RunOptions {
            cwd,
            limits: ProcessLimits::new(timeout, 4 * 1024 * 1024, 512 * 1024),
            cancel: cancel.clone(),
            probe_fd: false,
            env: go_env(&root),
            sandbox,
            callbacks: StreamCallbacks::default(),
        };
        let test2json = match super::direct::prebuilt_tool("test2json").await {
            Some(path) => Some(path),
            // Built (once, into the build cache) by the go command, which
            // is a compile step; `-n` only prints where the binary is.
            None => {
                let built = supervisor::run(
                    "go",
                    &["tool".into(), "-n".into(), "test2json".into()],
                    options(compile_sandbox.clone(), root.clone()),
                )
                .await;
                built
                    .stdout
                    .lines()
                    .last()
                    .map(|line| std::path::PathBuf::from(line.trim()))
                    .filter(|path| built.exit_code == Some(0) && path.is_absolute())
            }
        };
        let Some(test2json) = test2json else {
            // No tool directory: the single step, as before.
            return supervisor::run(
                "go",
                &["test".into(), "-json".into(), "-count=1".into(), "-vet=off".into(), LDFLAGS.into(), "./src".into()],
                options(run_sandbox, root.clone()),
            )
            .await;
        };
        let binary = root.join("target").join("atomis-go.test");
        // `go test -c` with nothing to build succeeds without writing a
        // binary: an old one left here would run in its place.
        match crate::exec::beneath::remove_file(&root, &binary).await {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
                return supervisor::ProcessResult {
                    exit_code: Some(1),
                    stderr: format!("could not clear the previous test binary: {error}"),
                    ..Default::default()
                };
            }
            _ => {}
        }
        let compile = supervisor::run(
            "go",
            &[
                "test".into(),
                "-c".into(),
                "-vet=off".into(),
                LDFLAGS.into(),
                "-o".into(),
                binary.to_string_lossy().into_owned(),
                "./src".into(),
            ],
            options(compile_sandbox, root.clone()),
        )
        .await;
        if compile.exit_code != Some(0) || !binary.exists() {
            return compile;
        }
        supervisor::run(
            &test2json.to_string_lossy(),
            &[
                // -t: timestamps, which carry each test's elapsed time.
                "-t".into(),
                binary.to_string_lossy().into_owned(),
                "-test.v=test2json".into(),
                "-test.count=1".into(),
                "-test.paniconexit0".into(),
            ],
            // `go test` runs a package's tests in its own directory.
            options(run_sandbox, root.join("src")),
        )
        .await
    }))
}

fn go_env(root: &std::path::Path) -> Vec<(String, String)> {
    let mut env = crate::languages::packs::toolchain_env(crate::protocol::Language::Go, root);
    env.extend([
        ("GOCACHE".into(), go_cache(root).to_string_lossy().into_owned()),
        // Sessions can live below a parent Git worktree whose status is not
        // readable from the sandbox. Build metadata is irrelevant for these
        // temporary binaries, so do not let VCS stamping block compilation.
        ("GOFLAGS".into(), "-mod=mod -buildvcs=false".into()),
        // Builds never fetch. `GOPROXY=off` alone is not that: a non-empty
        // GONOPROXY (defaulting to GOPRIVATE, from the environment or
        // `go env -w`) opens a direct route around it, and a go.sum line
        // that is missing sends go to the checksum database. A pattern no
        // module path matches closes the first; what is cached was checked
        // when it was fetched, so the second has nothing to add offline.
        ("GOPROXY".into(), "off".into()),
        ("GONOPROXY".into(), crate::languages::deps::GO_NO_MODULE.into()),
        ("GOSUMDB".into(), "off".into()),
        ("GO111MODULE".into(), "on".into()),
        ("CGO_ENABLED".into(), "0".into()),
    ]);
    env
}

pub fn discover_go_tests(files: &[crate::protocol::ProjectFile]) -> Vec<TestCase> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| Regex::new(r"^func (Test[A-Za-z0-9_]*)\s*\(").expect("static"));
    let mut tests = Vec::new();
    for file in files {
        if !file.path.ends_with("_test.go") {
            continue;
        }
        for (index, line) in file.source.split('\n').enumerate() {
            let Some(capture) = re.captures(line) else {
                continue;
            };
            let name = capture.get(1).map(|m| m.as_str()).unwrap_or("");
            // TestMain is the harness hook, not a test: `go test` never
            // reports it, so a catalog row for it can only ever sit there
            // unreported (and get a phantom TimedOut on a suite timeout).
            if name == "TestMain" {
                continue;
            }
            tests.push(TestCase {
                test_id: format!("{}:{}", file.path, index + 1),
                path: format!("src/{}", file.path),
                name: name.to_string(),
                line: (index + 1) as u32,
                column: 1,
            });
        }
    }
    tests
}

fn go_project_path(file: &str) -> Option<String> {
    let normalized = file.replace('\\', "/");
    if let Some(rest) = normalized.strip_prefix("generated/") {
        return Some(format!("src/{rest}"));
    }
    if normalized.starts_with("src/") {
        return Some(normalized);
    }
    if let Some(index) = normalized.rfind("/generated/") {
        return Some(format!("src/{}", &normalized[index + "/generated/".len()..]));
    }
    if let Some(index) = normalized.rfind("/src/") {
        return Some(normalized[index + 1..].to_string());
    }
    None
}

pub fn parse_go_diagnostics(stderr: &str) -> Vec<AppDiagnostic> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE
        .get_or_init(|| Regex::new(r"^(.+?\.go):(\d+)(?::(\d+))?: (.+)$").expect("static"));
    let mut diagnostics: Vec<AppDiagnostic> = Vec::new();
    // Whether the line before was a diagnostic (or its continuation).
    let mut continues = false;
    for line in stderr.split('\n') {
        if line.starts_with('#') || line.trim().is_empty() {
            continues = false;
            continue;
        }
        let Some(capture) = re.captures(line.trim()) else {
            // `\thave (number)` / `\twant (int, error)` belong to the error
            // above: without them the message says what is wrong and not
            // how, and differs from gopls's, so Problems listed both.
            match diagnostics.last_mut() {
                Some(last) if continues && line.starts_with('\t') => {
                    last.message.push('\n');
                    last.message.push_str(line.trim_end());
                }
                _ => continues = false,
            }
            continue;
        };
        continues = true;
        let file = capture.get(1).map(|m| m.as_str()).unwrap_or("");
        let line_number: u32 = capture
            .get(2)
            .and_then(|m| m.as_str().parse().ok())
            .unwrap_or(1);
        let column: u32 = capture
            .get(3)
            .and_then(|m| m.as_str().parse().ok())
            .unwrap_or(1);
        let message = capture.get(4).map(|m| m.as_str()).unwrap_or("");
        diagnostics.push(AppDiagnostic {
            message: message.to_string(),
            path: go_project_path(file),
            severity: Severity::Error,
            line: line_number,
            column,
            end_line: None,
            end_column: None,
            code: None,
            source: Some("go".to_string()),
        });
    }
    dedupe_diagnostics(diagnostics)
}

struct GoTestResult {
    name: String,
    status: TestStatus,
    duration_ms: f64,
    message: Option<String>,
}

fn parse_go_test_events(stdout: &str) -> Vec<GoTestResult> {
    static BANNER: OnceLock<Regex> = OnceLock::new();
    let banner = BANNER.get_or_init(|| {
        Regex::new(r"^(=== RUN|--- (FAIL|PASS|SKIP)|=== (PAUSE|CONT))").expect("static")
    });
    let mut output: std::collections::HashMap<String, Vec<String>> =
        std::collections::HashMap::new();
    let mut results = Vec::new();
    for line in stdout.split('\n') {
        if !line.trim_start().starts_with('{') {
            continue;
        }
        let Ok(event) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        let Some(test) = event.get("Test").and_then(Value::as_str) else {
            continue;
        };
        let action = event.get("Action").and_then(Value::as_str).unwrap_or("");
        if action == "output" {
            if let Some(text) = event.get("Output").and_then(Value::as_str) {
                if !banner.is_match(text.trim()) {
                    output
                        .entry(test.to_string())
                        .or_default()
                        .push(text.trim_end().to_string());
                }
            }
        } else if action == "pass" || action == "fail" || action == "skip" {
            let status = match action {
                "pass" => TestStatus::Passed,
                "fail" => TestStatus::Failed,
                _ => TestStatus::Skipped,
            };
            let message = if status == TestStatus::Failed {
                output.get(test).map(|lines| {
                    truncate_chars(
                        &lines
                            .iter()
                            .map(|item| item.trim())
                            .filter(|item| !item.is_empty())
                            .collect::<Vec<_>>()
                            .join("\n"),
                        1200,
                    )
                })
            } else {
                None
            };
            results.push(GoTestResult {
                name: test.to_string(),
                status,
                duration_ms: event.get("Elapsed").and_then(Value::as_f64).unwrap_or(0.0) * 1000.0,
                message: message.filter(|m| !m.is_empty()),
            });
        }
    }
    results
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
    let test_catalog = discover_go_tests(&snapshot.files);
    let mut tests = (!test_catalog.is_empty()).then(|| start_tests(session, settings, &cancel));
    emit(RunnerEvent::TestCatalog(test_catalog.clone()));
    let _ = reset_generated(&session.root).await;
    let instrumenter = packs::instrumenter_path(Language::Go);
    let outcome = instrument_files(
        session,
        snapshot,
        settings,
        &cancel,
        &events,
        InstrumentConfig {
            source_name: "golive-instrument",
            instruments: &|path| {
                path.to_lowercase().ends_with(".go") && !path.ends_with("_test.go")
            },
            command: instrumenter.to_string_lossy().into_owned(),
            command_prefix_args: Vec::new(),
            extra_args: &|_| Vec::new(),
            timeout_ms: 5000,
            worker: None,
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

    emit(RunnerEvent::State(RunState::Compiling));
    let executable = session.root.join("target/go-bin");
    let _ = tokio::fs::create_dir_all(session.root.join("target")).await;
    // The compiler and linker directly when the session qualifies (see
    // direct.rs); `go build` otherwise, or when that path gives up.
    let direct = super::direct::build(&super::direct::Build {
        root: &session.root,
        executable: &executable,
        env: go_env(&session.root),
        sandbox: session.sandbox(settings),
        cancel: &cancel,
        timeout_ms: COMPILE_TIMEOUT_MS,
        ldflags: &["-s", "-w"],
    })
    .await;
    let compile = match direct {
        Some(compile) => compile,
        None => {
            supervisor::run(
                "go",
                &[
                    "build".into(),
                    LDFLAGS.into(),
                    "-o".into(),
                    executable.to_string_lossy().into_owned(),
                    "./generated".into(),
                ],
                RunOptions {
                    cwd: session.root.clone(),
                    limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 512 * 1024, 1024 * 1024),
                    cancel: cancel.clone(),
                    probe_fd: false,
                    env: go_env(&session.root),
                    sandbox: session.sandbox(settings),
                    callbacks: StreamCallbacks::default(),
                },
            )
            .await
        }
    };
    metrics.compilation_ms = compile.duration_ms;
    if compile.cancelled || cancel.is_cancelled() {
        return cancelled_outcome(metrics, "superseded");
    }
    let mut compile_diagnostics = parse_go_diagnostics(&compile.stderr);
    editor_columns(&mut compile_diagnostics, &session.root, &snapshot.files, ColumnUnit::Bytes, true);
    emit(RunnerEvent::Diagnostic {
        owner: "compiler".to_string(),
        diagnostics: compile_diagnostics.clone(),
    });
    if compile.exit_code != Some(0) || compile.limit.is_some() {
        if compile_diagnostics.is_empty() {
            emit(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: compile.stderr.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
        }
        metrics.exit_code = compile.exit_code;
        metrics.signal = compile.signal.clone();
        metrics.timed_out = compile.timed_out;
        metrics.reason = Some(compile_failure_reason(&compile));
        return RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::CompileError,
        };
    }

    emit(RunnerEvent::State(RunState::Running));
    let execution = execute_program(
        &outcome.probes,
        &outcome.file_ids,
        &cancel,
        &events,
        ExecuteConfig {
            sandbox: session.program_sandbox(settings),
            command: executable.to_string_lossy().into_owned(),
            args: Vec::new(),
            cwd: session.root.join("src"),
            env: session.program_env(settings),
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
        let location = crash_location(&result.stderr, &session.root, &snapshot.files, "go");
        emit(RunnerEvent::Diagnostic {
            owner: "runtime".to_string(),
            diagnostics: vec![AppDiagnostic {
                message: "Program panicked or exited abnormally".to_string(),
                path: location.as_ref().map(|(path, _, _)| path.clone()),
                severity: Severity::Error,
                line: location.as_ref().map_or(1, |(_, line, _)| *line),
                column: 1,
                end_line: None,
                end_column: None,
                code: None,
                source: Some("runtime".to_string()),
            }],
        });
        run_tests(&test_catalog, tests.take(), &cancel, &events).await;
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
    run_tests(&test_catalog, tests.take(), &cancel, &events).await;
    RunnerOutcome {
        result: metrics,
        terminal_state: TerminalState::Succeeded,
    }
}

async fn run_tests(
    catalog: &[TestCase],
    tests: Option<TestRun>,
    cancel: &CancellationToken,
    events: &Events,
) {
    let Some(mut tests) = tests else { return };
    if catalog.is_empty() || cancel.is_cancelled() {
        return;
    }
    let _ = events.send(RunnerEvent::State(RunState::Testing));
    let Ok(execution) = (&mut tests.0).await else {
        return;
    };
    if execution.cancelled || cancel.is_cancelled() {
        return;
    }
    let results = parse_go_test_events(&execution.stdout);
    if results.is_empty() && execution.exit_code != Some(0) {
        let joined_output: String = execution
            .stdout
            .split('\n')
            .filter(|line| line.trim_start().starts_with('{'))
            .filter_map(|line| {
                serde_json::from_str::<Value>(line)
                    .ok()
                    .and_then(|v| v.get("Output").and_then(Value::as_str).map(str::to_string))
            })
            .collect();
        let diagnostics =
            parse_go_diagnostics(&format!("{}\n{}", execution.stderr, joined_output));
        if diagnostics.is_empty() {
            let _ = events.send(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: execution.stderr.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
        } else {
            let _ = events.send(RunnerEvent::Diagnostic {
                owner: "compiler".to_string(),
                diagnostics,
            });
        }
    }
    let mut counts = (0u32, 0u32, 0u32);
    let mut reported = std::collections::HashSet::new();
    for result in &results {
        match result.status {
            TestStatus::Passed => counts.0 += 1,
            TestStatus::Failed => counts.1 += 1,
            _ => counts.2 += 1,
        }
        // `t.Run` subtests report as `TestParent/case`; the catalog only
        // knows the parent (it is read off `func Test…` declarations), so
        // that is the row a subtest belongs to.
        let matched = catalog.iter().find(|c| c.name == result.name).or_else(|| {
            let parent = result.name.split('/').next().unwrap_or(&result.name);
            catalog.iter().find(|c| c.name == parent)
        });
        if let Some(matched) = matched {
            reported.insert(matched.test_id.clone());
        }
        let _ = events.send(RunnerEvent::TestResult {
            test_id: matched.map(|m| m.test_id.clone()),
            name: result.name.clone(),
            status: result.status,
            duration_ms: result.duration_ms,
            message: result.message.clone(),
        });
    }
    if execution.timed_out {
        for test in catalog {
            if reported.contains(&test.test_id) {
                continue;
            }
            counts.1 += 1;
            let _ = events.send(RunnerEvent::TestResult {
                test_id: Some(test.test_id.clone()),
                name: test.name.clone(),
                status: TestStatus::TimedOut,
                duration_ms: 0.0,
                message: None,
            });
        }
    }
    let _ = events.send(RunnerEvent::TestSummary {
        passed: counts.0,
        failed: counts.1,
        skipped: counts.2,
        leaked: 0,
        duration_ms: execution.duration_ms,
    });
}

#[cfg(test)]
mod tests {
    use super::go_env;

    #[test]
    fn temporary_builds_disable_vcs_stamping() {
        let env = go_env(std::path::Path::new("/tmp/atomis-go"));
        let goflags = env
            .iter()
            .find_map(|(name, value)| (name == "GOFLAGS").then_some(value.as_str()));

        assert_eq!(goflags, Some("-mod=mod -buildvcs=false"));
    }

    #[test]
    fn builds_have_no_route_to_the_network() {
        let env = go_env(std::path::Path::new("/tmp/atomis-go"));
        let value = |key: &str| env.iter().rev().find_map(|(name, value)| (name == key).then_some(value.as_str()));
        assert_eq!(value("GOPROXY"), Some("off"));
        assert_eq!(value("GONOPROXY"), Some(crate::languages::deps::GO_NO_MODULE));
        assert_eq!(value("GOSUMDB"), Some("off"));
        assert_eq!(value("GOTOOLCHAIN"), Some("local"));
    }

    /// Against go itself: a module whose path the GONOPROXY pattern
    /// matched was fetched straight from its host, GOPROXY=off or not.
    #[test]
    fn go_fetches_no_module_directly_whatever_its_path() {
        if std::process::Command::new("go").arg("version").output().is_err() {
            eprintln!("go not installed: skipping");
            return;
        }
        let dir = std::env::temp_dir().join(format!("atomis-gonoproxy-{}", crate::util::random_hex(8)));
        let module = dir.join("m");
        std::fs::create_dir_all(&module).unwrap();
        std::fs::write(module.join("go.mod"), "module example.com/m\n\ngo 1.22\n\nrequire atomis.invalid/x v1.0.0\n").unwrap();
        std::fs::write(module.join("main.go"), "package main\n\nimport _ \"atomis.invalid/x\"\n\nfunc main() {}\n").unwrap();
        let output = std::process::Command::new("go")
            .args(["build", "."])
            .current_dir(&module)
            .envs(go_env(&dir))
            // As a `go env -w GOPRIVATE` would: GONOPROXY must override it.
            .env("GOPRIVATE", "atomis.invalid")
            .env("GOMODCACHE", dir.join("modcache"))
            .output()
            .unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        let _ = std::fs::remove_dir_all(&dir);
        assert!(stderr.contains("module lookup disabled by GOPROXY=off"), "{stderr}");
        assert!(!stderr.contains("https fetch"), "{stderr}");
    }

    #[test]
    fn the_build_cache_outlives_the_session() {
        let root = std::path::Path::new("/tmp/atomis-go-session");
        let env = go_env(root);
        let cache = env
            .iter()
            .find_map(|(name, value)| (name == "GOCACHE").then_some(value.as_str()))
            .expect("GOCACHE");
        assert!(!cache.starts_with("/tmp/atomis-go-session"), "{cache}");
        assert!(cache.ends_with("go-build"), "{cache}");
    }
}

#[cfg(test)]
mod diagnostic_tests {
    use super::parse_go_diagnostics;

    #[test]
    fn have_and_want_stay_with_their_error() {
        // Verbatim `go build` output (go 1.25).
        let stderr = "# command-line-arguments\n\
                      generated/main.go:4:9: not enough return values\n\
                      \thave (number)\n\
                      \twant (int, error)\n\
                      generated/main.go:7:2: undefined: nope\n";
        let diagnostics = parse_go_diagnostics(stderr);
        assert_eq!(diagnostics.len(), 2);
        assert_eq!(diagnostics[0].message, "not enough return values\n\thave (number)\n\twant (int, error)");
        assert_eq!(diagnostics[1].message, "undefined: nope");
    }
}
