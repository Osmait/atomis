//! TS/JS runner mirrored from TsCompilerRunner.ts: instrument via node,
//! non-blocking tsc typecheck, run with `node --import runtime`, tests via
//! `node --test --test-reporter=tap`.

use std::sync::OnceLock;

use regex::Regex;
use tokio_util::sync::CancellationToken;

use crate::languages::packs;
use crate::protocol::{
    AppDiagnostic, Language, OutputCategory, RunResult, RunState, Severity, Stream, TestCase,
    TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};

use crate::languages::common::{
    crash_location, classify_execution, dedupe_diagnostics, editor_columns, execute_program, instrument_files, report_limit_remainder, report_timed_out_remainder,
    truncate_chars, ColumnUnit, ExecuteConfig, InstrumentConfig,
};
use crate::languages::runtime::{cancelled_outcome, reset_generated, Events, RunnerEvent, RunnerOutcome, TerminalState};

const TSC_TIMEOUT_MS: u64 = 60_000;

fn is_code(path: &str) -> bool {
    path.ends_with(".ts") || path.ends_with(".js") || path.ends_with(".mjs")
}

pub fn is_test_file(path: &str) -> bool {
    path.ends_with(".test.ts") || path.ends_with(".test.js") || path.ends_with(".test.mjs")
}

pub fn discover_ts_tests(files: &[crate::protocol::ProjectFile]) -> Vec<TestCase> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r#"^\s*(?:test|it)\s*\(\s*("(?:[^"\\]|\\.)*"|'(?:[^'\\]|\\.)*'|`[^`]*`)"#)
            .expect("static")
    });
    let mut tests = Vec::new();
    for file in files {
        if !is_test_file(&file.path) {
            continue;
        }
        for (index, line) in file.source.split('\n').enumerate() {
            let Some(capture) = re.captures(line) else {
                continue;
            };
            let raw = capture.get(1).map(|m| m.as_str()).unwrap_or("\"\"");
            let name = unescape_js_string(&raw[1..raw.len() - 1]);
            let indent = line.len() - line.trim_start().len();
            tests.push(TestCase {
                test_id: format!("{}:{}", file.path, index + 1),
                path: format!("src/{}", file.path),
                name,
                line: (index + 1) as u32,
                column: (indent + 1) as u32,
            });
        }
    }
    tests
}

/// The value of a JS string literal's body: `'a\nb'` names a test with a
/// line break in it, and dropping the backslash (`anb`) named one that
/// node never reports.
fn unescape_js_string(inner: &str) -> String {
    let mut name = String::new();
    let mut chars = inner.chars().peekable();
    while let Some(c) = chars.next() {
        if c != '\\' {
            name.push(c);
            continue;
        }
        let Some(next) = chars.next() else { break };
        let code = |chars: &mut std::iter::Peekable<std::str::Chars>, digits: usize| {
            let hex: String = (0..digits).map_while(|_| chars.next_if(char::is_ascii_hexdigit)).collect();
            u32::from_str_radix(&hex, 16).ok().and_then(char::from_u32)
        };
        let decoded = match next {
            'n' => Some('\n'),
            't' => Some('\t'),
            'r' => Some('\r'),
            'b' => Some('\u{8}'),
            'f' => Some('\u{c}'),
            'v' => Some('\u{b}'),
            '0' => Some('\0'),
            'x' => code(&mut chars, 2),
            'u' if chars.next_if_eq(&'{').is_some() => {
                let decoded = code(&mut chars, 6);
                chars.next_if_eq(&'}');
                decoded
            }
            'u' => code(&mut chars, 4),
            // A line continuation adds nothing.
            '\n' => None,
            other => Some(other),
        };
        name.extend(decoded);
    }
    name
}

/// A test name as node's TAP reporter writes it: control characters as
/// escapes, then every backslash doubled and `#` escaped. The mapping is
/// not reversible (`a\nb` and `a<newline>b` both print `a\\nb`), so the
/// catalog is matched by escaping its names, never by unescaping node's.
fn tap_escape(name: &str) -> String {
    let mut escaped = String::with_capacity(name.len());
    for c in name.chars() {
        match c {
            '\u{8}' => escaped.push_str("\\\\b"),
            '\u{c}' => escaped.push_str("\\\\f"),
            '\t' => escaped.push_str("\\\\t"),
            '\n' => escaped.push_str("\\\\n"),
            '\r' => escaped.push_str("\\\\r"),
            '\u{b}' => escaped.push_str("\\\\v"),
            '\\' => escaped.push_str("\\\\"),
            '#' => escaped.push_str("\\#"),
            other => escaped.push(other),
        }
    }
    escaped
}

/// The catalog entry each TAP result reports on. Escaping is not
/// reversible, so two tests can share a TAP name (`'a\nb'` and `'a\\nb'`
/// both print `a\\nb`); taking the first entry for both showed a failing
/// test as passed. A result with a location (node gives failures one) takes
/// the entry at it, however many results that entry already has (a test
/// declared in a loop fails once per pass); the others take, in order, the
/// first entry of their name no result has taken yet — or, past those (a
/// loop again), the first entry of their name.
fn catalog_places(catalog: &[TestCase], results: &[TapResult]) -> Vec<Option<usize>> {
    let named = |entry: &TestCase, result: &TapResult| tap_escape(&entry.name) == result.name;
    let mut taken = vec![false; catalog.len()];
    let mut matched: Vec<Option<usize>> = results
        .iter()
        .map(|result| {
            let location = result.location.as_deref()?;
            let index = catalog
                .iter()
                .enumerate()
                .position(|(_, entry)| named(entry, result) && declared_at(entry, location))?;
            taken[index] = true;
            Some(index)
        })
        .collect();
    for (result, matched) in results.iter().zip(&mut matched) {
        if matched.is_some() {
            continue;
        }
        let unclaimed = catalog.iter().enumerate().position(|(index, entry)| !taken[index] && named(entry, result));
        if let Some(index) = unclaimed {
            taken[index] = true;
        }
        *matched = unclaimed.or_else(|| catalog.iter().position(|entry| named(entry, result)));
    }
    matched
}

#[cfg(test)]
fn catalog_entries<'c>(catalog: &'c [TestCase], results: &[TapResult]) -> Vec<Option<&'c TestCase>> {
    catalog_places(catalog, results).into_iter().map(|place| place.map(|place| &catalog[place])).collect()
}

/// Whether node's `location` (`/root/src/a.test.ts:4:1`) is this entry's
/// line.
fn declared_at(entry: &TestCase, location: &str) -> bool {
    let Some((file, line)) = location.rsplit_once(':').and_then(|(rest, _column)| rest.rsplit_once(':')) else {
        return false;
    };
    line.parse() == Ok(entry.line) && (file == entry.path || file.ends_with(&format!("/{}", entry.path)))
}

/// What a TAP name reads as, for a result no catalog entry claims.
fn tap_unescape(name: &str) -> String {
    let mut unescaped = String::with_capacity(name.len());
    let mut chars = name.chars().peekable();
    while let Some(c) = chars.next() {
        match chars.peek() {
            Some(&next @ ('\\' | '#')) if c == '\\' => {
                unescaped.push(next);
                chars.next();
            }
            _ => unescaped.push(c),
        }
    }
    unescaped
}

#[derive(Clone)]
struct TapResult {
    /// As node wrote it, escapes and all.
    name: String,
    status: TestStatus,
    duration_ms: f64,
    message: Option<String>,
    /// Where the test is declared (`path:line:column`), when node says.
    location: Option<String>,
}

fn parse_tap_output(stdout: &str) -> Vec<TapResult> {
    static RESULT: OnceLock<Regex> = OnceLock::new();
    // The indent matters: node nests `describe`/`it` subtests four spaces
    // deeper per level, and reading only column 0 left every inner test
    // without a result while its suite's aggregate row pretended to be one.
    let result_re = RESULT.get_or_init(|| {
        Regex::new(r"^(\s*)(not )?ok \d+ - (.*?)(?: # (SKIP|TODO).*)?$").expect("static")
    });
    static DURATION: OnceLock<Regex> = OnceLock::new();
    let duration_re =
        DURATION.get_or_init(|| Regex::new(r"^\s*duration_ms:\s*([\d.]+)").expect("static"));
    static ERROR_HEAD: OnceLock<Regex> = OnceLock::new();
    let error_re = ERROR_HEAD.get_or_init(|| Regex::new(r"^\s*error: \|-?$").expect("static"));
    static ERROR_LINE: OnceLock<Regex> = OnceLock::new();
    // Of one line, a string of JS in the quotes that it does not have
    // inside: `error: 'No tests today'`, `error: "it's late"`.
    let error_line_re = ERROR_LINE.get_or_init(|| Regex::new(r#"^\s*error:\s*(?:'(.*)'|"(.*)"|`(.*)`)\s*$"#).expect("static"));
    static KIND: OnceLock<Regex> = OnceLock::new();
    let kind_re = KIND.get_or_init(|| Regex::new(r"^\s*type:\s*'([a-z]+)'").expect("static"));
    static LOCATION: OnceLock<Regex> = OnceLock::new();
    let location_re = LOCATION.get_or_init(|| Regex::new(r"^\s*location:\s*'(.*)'\s*$").expect("static"));

    let lines: Vec<&str> = stdout.split('\n').collect();
    let mut results = Vec::new();
    for (index, line) in lines.iter().enumerate() {
        let Some(capture) = result_re.captures(line) else {
            continue;
        };
        let row_indent = capture.get(1).map(|m| m.as_str().len()).unwrap_or(0);
        let name = capture.get(3).map(|m| m.as_str()).unwrap_or("").to_string();
        let status = if capture.get(4).is_some() {
            TestStatus::Skipped
        } else if capture.get(2).is_some() {
            TestStatus::Failed
        } else {
            TestStatus::Passed
        };
        let mut duration_ms = 0.0;
        let mut message: Option<String> = None;
        let mut location: Option<String> = None;
        // A `describe` block reports its own aggregate row (type: 'suite');
        // its children are the results, the aggregate is bookkeeping.
        let mut is_suite = false;
        for cursor in index + 1..lines.len() {
            let inner = lines[cursor];
            let inner_indent = inner.len() - inner.trim_start().len();
            if !inner.trim().is_empty() && inner_indent <= row_indent {
                break;
            }
            if inner.trim() == "..." {
                break;
            }
            if let Some(kind) = kind_re.captures(inner) {
                is_suite = kind.get(1).is_some_and(|m| m.as_str() == "suite");
            }
            // The result's own key, two spaces in from its row: a deeper
            // `location: '…'` is a line of the error message.
            let own_key = inner_indent == row_indent + 2;
            if let Some(found) = location_re.captures(inner).filter(|_| own_key) {
                // A YAML single-quoted string: `''` is one quote.
                location = found.get(1).map(|m| m.as_str().replace("''", "'"));
            }
            if let Some(duration) = duration_re.captures(inner) {
                if let Some(value) = duration.get(1).and_then(|m| m.as_str().parse().ok()) {
                    duration_ms = value;
                }
            }
            if let Some(found) = error_line_re.captures(inner).filter(|_| own_key) {
                let text = found.iter().skip(1).flatten().next().map_or("", |m| m.as_str());
                message = Some(truncate_chars(&unescape_js_string(text), 1200));
            }
            if error_re.is_match(inner) {
                let indent = inner.len() - inner.trim_start().len() + 2;
                let mut collected: Vec<String> = Vec::new();
                for &body_line in lines.iter().skip(cursor + 1) {
                    if body_line.trim().is_empty() && !collected.is_empty() {
                        collected.push(String::new());
                        continue;
                    }
                    let body_indent = body_line.len() - body_line.trim_start().len();
                    if body_indent < indent {
                        break;
                    }
                    collected.push(
                        body_line
                            .get(indent..)
                            .unwrap_or(body_line.trim_start())
                            .to_string(),
                    );
                }
                message = Some(truncate_chars(collected.join("\n").trim(), 1200));
            }
        }
        if is_suite {
            continue;
        }
        results.push(TapResult {
            name,
            status,
            duration_ms,
            message: if status == TestStatus::Failed {
                message.filter(|m| !m.is_empty())
            } else {
                None
            },
            location,
        });
    }
    results
}

/// tsc names files relative to its cwd, the session root (`src/a.ts`), or
/// absolute when it is outside it. Only `src/` under the root is the
/// project: searching for the last `/src/` mapped `src/lib/src/client.ts`
/// to `src/client.ts`, and would have claimed any package's `src/` too.
fn tsc_project_path(file: &str, root: &std::path::Path) -> Option<String> {
    let normalized = file.replace('\\', "/");
    let root = root.to_string_lossy();
    let relative = match normalized.strip_prefix(root.trim_end_matches('/')) {
        Some(rest) => rest.strip_prefix('/')?,
        None => normalized.strip_prefix("./").unwrap_or(&normalized),
    };
    relative.starts_with("src/").then(|| relative.to_string())
}

pub fn parse_tsc_diagnostics(output: &str, root: &std::path::Path) -> Vec<AppDiagnostic> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r"^(.+?)\((\d+),(\d+)\): (error|warning) TS\d+: (.+)$").expect("static")
    });
    let mut diagnostics: Vec<AppDiagnostic> = Vec::new();
    // Whether the line before was a kept diagnostic (or its continuation).
    let mut continues = false;
    for line in output.split('\n') {
        let line = line.trim_end_matches('\r');
        let Some(capture) = re.captures(line.trim()) else {
            // The indented chain under a message (`  The types of 'p.q'
            // are incompatible…`) is part of it, as the language server
            // shows it: dropped, the two no longer deduped.
            match diagnostics.last_mut() {
                Some(last) if continues && line.starts_with("  ") => {
                    last.message.push('\n');
                    last.message.push_str(line.trim_end());
                }
                _ => continues = false,
            }
            continue;
        };
        continues = false;
        let Some(normalized) = tsc_project_path(capture.get(1).map_or("", |m| m.as_str()), root) else {
            continue;
        };
        continues = true;
        diagnostics.push(AppDiagnostic {
            message: capture.get(5).map(|m| m.as_str()).unwrap_or("").to_string(),
            path: Some(normalized),
            severity: if capture.get(4).map(|m| m.as_str()) == Some("warning") {
                Severity::Warning
            } else {
                Severity::Error
            },
            line: capture
                .get(2)
                .and_then(|m| m.as_str().parse().ok())
                .unwrap_or(1),
            column: capture
                .get(3)
                .and_then(|m| m.as_str().parse().ok())
                .unwrap_or(1),
            end_line: None,
            end_column: None,
            code: None,
            source: Some("tsc".to_string()),
        });
    }
    dedupe_diagnostics(diagnostics)
}

/// The type checker's diagnostics — and, when it failed without producing
/// any about the user's files, one saying so. A tsc that could not start
/// (a missing platform package) or that stopped at a global error (a
/// `types` entry it cannot find) used to read as "no type errors".
fn typecheck_diagnostics(result: &supervisor::ProcessResult, root: &std::path::Path) -> Vec<AppDiagnostic> {
    let output = format!("{}\n{}", result.stdout, result.stderr);
    let diagnostics = parse_tsc_diagnostics(&output, root);
    if !diagnostics.is_empty() || result.exit_code == Some(0) {
        return diagnostics;
    }
    let reason: String = if result.timed_out {
        "it did not finish in time".to_string()
    } else {
        output
            .lines()
            .map(str::trim)
            .find(|line| line.starts_with("error TS"))
            .or_else(|| output.lines().map(str::trim).find(|line| !line.is_empty()))
            .unwrap_or("it exited without saying why")
            .chars()
            .take(400)
            .collect()
    };
    vec![AppDiagnostic {
        message: format!("Type checking failed: {reason}"),
        path: None,
        severity: Severity::Warning,
        line: 1,
        column: 1,
        end_line: None,
        end_column: None,
        code: None,
        source: Some("tsc".to_string()),
    }]
}

/// The compiler that checks the types: the one of the repository, or else the
/// one that the instrumenter reads the programs with, which every package has.
fn tsc_entry(root: &std::path::Path) -> std::path::PathBuf {
    const PLACES: [&str; 3] = [
        "node_modules/typescript/bin/tsc",
        "ts/instrumenter/node_modules/typescript-ast/bin/tsc",
        "node_modules/typescript-ast/bin/tsc",
    ];
    PLACES
        .iter()
        .map(|place| root.join(place))
        .find(|entry| entry.is_file())
        .unwrap_or_else(|| root.join(PLACES[0]))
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
    let test_catalog = if settings.serve { Vec::new() } else { discover_ts_tests(&snapshot.files) };
    let mut tests = (!test_catalog.is_empty()).then(|| start_tests(session, settings, test_catalog.clone(), &cancel));
    emit(RunnerEvent::TestCatalog(test_catalog.clone()));
    let _ = reset_generated(&session.root).await;
    let instrumenter = packs::instrumenter_path(Language::Ts);
    let outcome = instrument_files(
        session,
        snapshot,
        settings,
        &cancel,
        &events,
        InstrumentConfig {
            source_name: "tslive-instrument",
            instruments: &|path| is_code(path) && !is_test_file(path),
            command: "node".to_string(),
            command_prefix_args: vec![instrumenter.to_string_lossy().into_owned()],
            extra_args: &|_| Vec::new(),
            timeout_ms: 10_000,
            worker: Some(crate::languages::instrument_worker::WorkerSpec {
                program: "node".to_string(),
                script: packs::project_root().join("ts/instrumenter/worker.mjs"),
                per_session: false,
                lang: None,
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

    // Type checking surfaces diagnostics but never blocks the run: node
    // strips types regardless, matching the language's semantics. So the
    // two run side by side — they used to run one after the other, ~67 ms
    // of checking before ~49 ms of running — and the type diagnostics
    // arrive when tsc is done, not when the program is: a server runs for
    // up to an hour, and its type errors were hidden all that time.
    emit(RunnerEvent::State(RunState::Running));
    let tsc_entry = tsc_entry(&packs::project_root());
    let tsc_args: [String; 5] = [
        tsc_entry.to_string_lossy().into_owned(),
        "-p".into(),
        session.root.join("tsconfig.json").to_string_lossy().into_owned(),
        "--pretty".into(),
        "false".into(),
    ];
    let typecheck = typecheck_and_report(supervisor::run(
        "node",
        &tsc_args,
        RunOptions {
            cwd: session.root.clone(),
            limits: ProcessLimits::new(TSC_TIMEOUT_MS, 2 * 1024 * 1024, 512 * 1024),
            cancel: cancel.clone(),
            probe_fd: false,
            env: Vec::new(),
            sandbox: session.sandbox(settings),
            callbacks: StreamCallbacks::default(),
        },
    ), &session.root, &cancel, &events);
    let runtime_module = session.root.join("generated/__atomis_runtime.mjs");
    let entry = session.root.join("generated/main.ts");
    let execution = execute_program(
        &outcome.probes,
        &outcome.file_ids,
        &cancel,
        &events,
        ExecuteConfig {
            sandbox: session.program_sandbox(settings),
            command: "node".to_string(),
            args: vec![
                "--import".into(),
                format!("file://{}", runtime_module.to_string_lossy()),
                entry.to_string_lossy().into_owned(),
            ],
            cwd: session.root.join("src"),
            env: session.program_env(settings),
            timeout_ms: settings.program_timeout_ms(),
            parse_stdout_markers: true,
            stdin: session.stdin().await,
        },
    );
    let (typecheck, execution) = tokio::join!(typecheck, execution);
    metrics.compilation_ms = typecheck.duration_ms;
    if let Some(outcome) = classify_execution(&mut metrics, &execution, &cancel) {
        return outcome;
    }
    let result = &execution.result;
    if result.exit_code != Some(0) || result.signal.is_some() {
        let location =
            crash_location(&result.stderr, &session.root, &snapshot.files, "ts|js|mjs|cjs");
        let mut diagnostics = vec![AppDiagnostic {
            message: "Program threw or exited abnormally".to_string(),
            path: location.as_ref().map(|(path, _, _)| path.clone()),
            severity: Severity::Error,
            line: location.as_ref().map_or(1, |(_, line, _)| *line),
            column: location.as_ref().and_then(|(_, _, column)| *column).unwrap_or(1),
            end_line: None,
            end_column: None,
            code: None,
            source: Some("runtime".to_string()),
        }];
        editor_columns(&mut diagnostics, &session.root, &snapshot.files, ColumnUnit::Utf16, true);
        emit(RunnerEvent::Diagnostic { owner: "runtime".to_string(), diagnostics });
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

/// Waits for tsc and reports its diagnostics the moment it is done, while
/// the program it runs beside may still be going.
async fn typecheck_and_report(
    typecheck: impl std::future::Future<Output = supervisor::ProcessResult>,
    root: &std::path::Path,
    cancel: &CancellationToken,
    events: &Events,
) -> supervisor::ProcessResult {
    let typecheck = typecheck.await;
    if !typecheck.cancelled && !cancel.is_cancelled() {
        let _ = events.send(RunnerEvent::Diagnostic {
            owner: "compiler".to_string(),
            diagnostics: typecheck_diagnostics(&typecheck, root),
        });
    }
    typecheck
}

/// `node --test` for the visible test files, started with the run rather
/// than after the program: they import from `src/`, not the instrumented
/// copy, so nothing the run produces is needed. Killed if the run ends early.
struct TestRun(tokio::task::JoinHandle<TestReport>);

impl Drop for TestRun {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// What the tests gave, in one run or in several.
struct TestReport {
    /// Each result, with the place of its test in the catalog.
    results: Vec<(Option<usize>, TapResult)>,
    /// Why a test of the catalog has no result.
    without: Vec<(usize, TestStatus, String)>,
    /// The end of the first run.
    execution: supervisor::ProcessResult,
}

/// `node --test` runs each file in a process of its own, and one that ends
/// before its tests do (`process.exit` in a test, or in a timer that one
/// left) says nothing of it: the file passed, and the results that had not
/// been written are lost. So each process says when all its tests have
/// ended. Only one hook after the whole file, that does nothing with the
/// tests: what they see is what they see without Atomis.
const FILE_HOOK: &str = r#"import{after,beforeEach,afterEach}from"node:test";
const write=process.stdout.write.bind(process.stdout);
const mark=(what,name)=>write(`\x1eATOMIS_FILE:${what}:${Buffer.from(name).toString("hex")}\x1f\n`);
after(()=>{mark("ended",process.argv[1]??"")});
"#;

/// For the runs after the first, of a file that was cut: also which test
/// was running, by its name.
const TEST_HOOKS: &str = r#"beforeEach((t)=>{mark("test",t.name)});
afterEach((t)=>{mark("done",t.name)});
"#;

fn hex(text: &str) -> String {
    text.bytes().map(|byte| format!("{byte:02x}")).collect()
}

/// The marks of the hooks in a TAP output, as what and of whom.
fn file_marks(stdout: &str) -> impl Iterator<Item = (&str, &str)> {
    stdout
        .split("\x1eATOMIS_FILE:")
        .skip(1)
        .filter_map(|rest| rest.split_once('\x1f')?.0.split_once(':'))
}

/// A pattern of node for exactly these names. Whatever could have a meaning
/// in it is written as its number.
fn name_pattern(names: &[&str]) -> String {
    let escaped = |name: &str| {
        name.chars()
            .map(|c| if c.is_ascii() && !c.is_ascii_alphanumeric() { format!("\\x{:02x}", u32::from(c)) } else { c.to_string() })
            .collect::<String>()
    };
    format!("/^(?:{})$/", names.iter().map(|name| escaped(name)).collect::<Vec<_>>().join("|"))
}

/// What the process of a test file wrote around its results. Node gives it
/// as comments, before the row of the file.
fn words_of_file(stdout: &str, file: &str) -> String {
    let row = format!("# Subtest: {}", tap_escape(file));
    let mut words: Vec<String> = Vec::new();
    for line in stdout.lines() {
        if line == row {
            break;
        }
        match line.strip_prefix("# ") {
            Some(comment) if !comment.starts_with("Subtest: ") && !comment.contains("ATOMIS_FILE:") => words.push(tap_unescape(comment)),
            Some(comment) if comment.starts_with("Subtest: ") => words.clear(),
            _ => {}
        }
    }
    truncate_chars(words.join("\n").trim(), 1000)
}

fn start_tests(
    session: &Session,
    settings: &SessionSettings,
    catalog: Vec<TestCase>,
    cancel: &CancellationToken,
) -> TestRun {
    let root = session.root.clone();
    let timeout = (settings.timeout_ms + 5000).max(10_000);
    let deadline = std::time::Instant::now() + std::time::Duration::from_millis(timeout);
    let sandbox = session.program_sandbox(settings);
    let cancel = cancel.clone();
    TestRun(tokio::spawn(async move {
        let run = async |hooks: String, more: Vec<String>, files: &[String]| {
            let mut args: Vec<String> = vec![
                "--import".into(),
                // The words of an URL: only what would end it or be read
                // as something else is escaped.
                format!("data:text/javascript,{}", hooks.replace('%', "%25").replace('#', "%23").replace('\n', "%0A")),
                "--test".into(),
                "--test-reporter=tap".into(),
            ];
            args.extend(more);
            args.extend(files.iter().cloned());
            let left = deadline.saturating_duration_since(std::time::Instant::now());
            supervisor::run(
                "node",
                &args,
                RunOptions {
                    cwd: root.join("src"),
                    limits: ProcessLimits::new(u64::try_from(left.as_millis()).unwrap_or(timeout).max(1), 2 * 1024 * 1024, 512 * 1024),
                    cancel: cancel.clone(),
                    probe_fd: false,
                    env: Vec::new(),
                    sandbox: sandbox.clone(),
                    callbacks: StreamCallbacks::default(),
                },
            )
            .await
        };
        let file_of = |test: &TestCase| root.join(&test.path).to_string_lossy().into_owned();
        let mut files: Vec<String> = Vec::new();
        for test in &catalog {
            if !files.contains(&file_of(test)) {
                files.push(file_of(test));
            }
        }
        let execution = run(FILE_HOOK.to_string(), Vec::new(), &files).await;
        let mut report = TestReport { results: Vec::new(), without: Vec::new(), execution };
        // The row that stands for a whole file is not a test: node writes it
        // when the process of the file gave no result or ended badly.
        let (rows, results): (Vec<TapResult>, Vec<TapResult>) =
            parse_tap_output(&report.execution.stdout).into_iter().partition(|result| files.iter().any(|file| tap_escape(file) == result.name));
        // Gives the results to the tests that have none yet.
        let take = |results: Vec<TapResult>, among: &[usize], report: &mut TestReport| -> Vec<usize> {
            let some: Vec<TestCase> = among.iter().map(|&index| catalog[index].clone()).collect();
            let places: Vec<Option<usize>> =
                catalog_places(&some, &results).into_iter().map(|place| place.map(|place| among[place])).collect();
            report.results.extend(places.iter().copied().zip(results));
            among.iter().copied().filter(|index| !places.contains(&Some(*index))).collect()
        };
        let stopped = report.execution.timed_out || report.execution.cancelled || report.execution.limit.is_some();
        let left = take(results, &(0..catalog.len()).collect::<Vec<_>>(), &mut report);
        if stopped {
            return report;
        }
        for file in &files {
            let mut missing: Vec<usize> = left.iter().copied().filter(|&index| file_of(&catalog[index]) == *file).collect();
            let row_name = tap_escape(file);
            if missing.is_empty() {
                // All its tests are known, and the process ended badly after
                // them.
                let row = rows.iter().find(|row| row.name == row_name && row.status == TestStatus::Failed);
                report.results.extend(row.map(|row| (None, row.clone())));
                continue;
            }
            let own = hex(file);
            let (status, why) = if file_marks(&report.execution.stdout).any(|mark| mark == ("ended", own.as_str())) {
                (TestStatus::Skipped, "not run: node did not get to this test (its group is skipped, or it is not declared)".to_string())
            } else {
                // The process was cut: the tests that have no result again,
                // without the one that ends it, until all have one.
                loop {
                    let names: Vec<&str> = missing.iter().map(|&index| catalog[index].name.as_str()).collect();
                    let pattern = format!("--test-name-pattern={}", name_pattern(&names));
                    let again = run(format!("{FILE_HOOK}{TEST_HOOKS}"), vec![pattern], std::slice::from_ref(file)).await;
                    if again.cancelled {
                        return report;
                    }
                    let mut results = parse_tap_output(&again.stdout);
                    results.retain(|result| names.iter().any(|name| tap_escape(name) == result.name));
                    let before = missing.len();
                    missing = take(results, &missing, &mut report);
                    if missing.is_empty() {
                        break (TestStatus::Skipped, String::new());
                    }
                    if again.timed_out || again.limit.is_some() {
                        break (TestStatus::TimedOut, "not run: there was no time left".to_string());
                    }
                    let marks: Vec<(&str, &str)> = file_marks(&again.stdout).collect();
                    if marks.iter().any(|(what, _)| *what == "ended") {
                        break (TestStatus::Skipped, "not run: node did not get to this test".to_string());
                    }
                    if !marks.iter().any(|(what, _)| *what == "test") {
                        let words = words_of_file(&again.stdout, file);
                        break (TestStatus::Failed, format!("not run: the tests of this file did not start\n{words}").trim_end().to_string());
                    }
                    let how = exit_of_file(&again.stdout);
                    // The test that began last and did not end.
                    let running = marks.iter().rfind(|(what, name)| *what == "test" && !marks.contains(&("done", name)));
                    let place = running.and_then(|(_, name)| missing.iter().position(|&index| hex(&catalog[index].name) == *name));
                    if let Some(place) = place {
                        let words = words_of_file(&again.stdout, file);
                        let message = format!("{words}\nthe process ended while this test ran ({how})").trim_start().to_string();
                        report.without.push((missing.remove(place), TestStatus::Failed, message));
                    }
                    if missing.is_empty() || missing.len() == before {
                        break (TestStatus::Failed, format!("not run: the process of this file ended before this test ({how})"));
                    }
                }
            };
            report.without.extend(missing.into_iter().map(|index| (index, status, why.clone())));
        }
        report
    }))
}

/// How the process of a file ended, from its row: node writes no code for
/// one that ended with 0.
fn exit_of_file(stdout: &str) -> String {
    let value = |key: &str| {
        let line = stdout.lines().find_map(|line| line.trim().strip_prefix(key))?.trim().trim_matches('\'').to_string();
        (line != "~").then_some(line)
    };
    match (value("signal:"), value("exitCode:")) {
        (Some(signal), _) => format!("signal {signal}"),
        (None, Some(code)) => format!("exit code {code}"),
        (None, None) => "exit code 0".to_string(),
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
    let Ok(TestReport { results, without, execution }) = (&mut tests.0).await else {
        return;
    };
    if execution.cancelled || cancel.is_cancelled() {
        return;
    }
    if results.is_empty() && execution.exit_code != Some(0) && !execution.stderr.is_empty() {
        let _ = events.send(RunnerEvent::Output {
            stream: Stream::Stderr,
            chunk: execution.stderr.clone(),
            category: OutputCategory::Error,
            source_location: None,
        });
    }
    let mut counts = (0u32, 0u32, 0u32);
    let mut reported = std::collections::HashSet::new();
    let mut send = |place: Option<usize>, name: String, status: TestStatus, duration_ms: f64, message: Option<String>| {
        match status {
            TestStatus::Passed => counts.0 += 1,
            TestStatus::Skipped => counts.2 += 1,
            _ => counts.1 += 1,
        }
        let matched = place.map(|place| &catalog[place]);
        if let Some(matched) = matched {
            reported.insert(matched.test_id.clone());
        }
        let _ = events.send(RunnerEvent::TestResult {
            test_id: matched.map(|m| m.test_id.clone()),
            name: matched.map_or(name, |m| m.name.clone()),
            status,
            duration_ms,
            message,
        });
    };
    for (place, result) in results {
        send(place, tap_unescape(&result.name), result.status, result.duration_ms, result.message);
    }
    for (place, status, message) in without {
        send(Some(place), String::new(), status, 0.0, Some(message).filter(|message| !message.is_empty()));
    }
    if execution.timed_out {
        counts.1 += report_timed_out_remainder(catalog, &mut reported, events);
    } else if let Some(limit) = execution.limit {
        counts.1 += report_limit_remainder(limit, catalog, &mut reported, events);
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
mod typecheck_failure_tests {
    #[test]
    fn a_type_checker_that_fails_without_file_errors_says_so() {
        let mut result = crate::exec::supervisor::ProcessResult {
            exit_code: Some(2),
            stdout: "error TS2688: Cannot find type definition file for 'node'.\n".into(),
            ..Default::default()
        };
        let diagnostics = super::typecheck_diagnostics(&result, std::path::Path::new("/ws"));
        assert_eq!(diagnostics.len(), 1);
        assert!(diagnostics[0].message.contains("TS2688"), "{}", diagnostics[0].message);
        result.stdout.clear();
        result.stderr = "Error: Unable to resolve @typescript/typescript-linux-x64\n".into();
        assert!(super::typecheck_diagnostics(&result, std::path::Path::new("/ws"))[0].message.contains("Unable to resolve"));
        result.exit_code = Some(0);
        assert!(super::typecheck_diagnostics(&result, std::path::Path::new("/ws")).is_empty());
    }
}

#[cfg(test)]
mod tap_tests {
    use super::*;

    /// Verbatim shape of `node --test --test-reporter=tap` on node 22/24:
    /// nested `describe`/`it`, a failing assert, a skip, and the suite's
    /// own aggregate row.
    const REAL_TAP: &str = r#"TAP version 13
# Subtest: plain passes
ok 1 - plain passes
  ---
  duration_ms: 0.692148
  type: 'test'
  ...
# Subtest: plain fails
not ok 2 - plain fails
  ---
  duration_ms: 0.507716
  type: 'test'
  location: '/ws/src/sample.test.mjs:4:1'
  failureType: 'testCodeFailure'
  error: '1 == 2'
  code: 'ERR_ASSERTION'
  ...
# Subtest: group
    # Subtest: inner passes
    ok 1 - inner passes
      ---
      duration_ms: 0.137611
      type: 'test'
      ...
    # Subtest: inner fails
    not ok 2 - inner fails
      ---
      duration_ms: 4.907577
      type: 'test'
      failureType: 'testCodeFailure'
      error: |-
        The expression evaluated to a falsy value:

          assert.ok(false)

      code: 'ERR_ASSERTION'
      ...
    1..2
not ok 3 - group
  ---
  duration_ms: 5.295322
  type: 'suite'
  failureType: 'subtestsFailed'
  error: '1 subtest failed'
  code: 'ERR_TEST_FAILURE'
  ...
# Subtest: skipped one
ok 4 - skipped one # SKIP
  ---
  duration_ms: 0.111321
  type: 'test'
  ...
1..4
# tests 5
# pass 2
# fail 2
# skipped 1
"#;

    #[test]
    fn an_error_of_one_line_is_the_message() {
        let of = |error: &str| parse_tap_output(&format!("not ok 1 - x\n  ---\n  error: {error}\n  ...\n")).remove(0).message;
        assert_eq!(of(r"'1 == 2'").as_deref(), Some("1 == 2"));
        assert_eq!(of(r#""it's a \\ back # and""#).as_deref(), Some("it's a \\ back # and"));
        assert_eq!(of(r#"`it's "both"`"#).as_deref(), Some(r#"it's "both""#));
        assert_eq!(of("''"), None);
    }

    #[test]
    fn nested_subtests_report_and_the_suite_aggregate_does_not() {
        let results = parse_tap_output(REAL_TAP);
        let names: Vec<&str> = results.iter().map(|r| r.name.as_str()).collect();
        assert_eq!(
            names,
            vec![
                "plain passes",
                "plain fails",
                "inner passes",
                "inner fails",
                "skipped one"
            ],
            "five tests, no 'group' aggregate row"
        );
        let by_name = |name: &str| results.iter().find(|r| r.name == name).expect(name);
        assert_eq!(by_name("plain passes").status, TestStatus::Passed);
        assert_eq!(by_name("inner fails").status, TestStatus::Failed);
        assert_eq!(by_name("skipped one").status, TestStatus::Skipped);
        assert_eq!(by_name("plain fails").message.as_deref(), Some("1 == 2"));
        assert!(by_name("inner fails")
            .message
            .as_deref()
            .is_some_and(|m| m.contains("falsy value")));
        assert!(by_name("inner passes").duration_ms > 0.0);
    }
}

#[cfg(test)]
mod typecheck_tests {
    use super::*;

    /// A program that is still running (a server, an interactive prompt)
    /// must not hold back the type errors: the run side waits here for
    /// them, and only finishes once it has seen them.
    #[tokio::test]
    async fn type_errors_arrive_while_the_program_still_runs() {
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        let cancel = CancellationToken::new();
        let tsc = async {
            supervisor::ProcessResult {
                stdout: "src/main.ts(2,7): error TS2322: Type 'string' is not assignable to type 'number'.\n".into(),
                exit_code: Some(2),
                ..Default::default()
            }
        };
        let program = async {
            tokio::time::timeout(std::time::Duration::from_secs(5), async {
                loop {
                    match received.recv().await {
                        Some(RunnerEvent::Diagnostic { owner, diagnostics }) if owner == "compiler" => {
                            break diagnostics;
                        }
                        Some(_) => continue,
                        None => panic!("events closed"),
                    }
                }
            })
            .await
        };
        let (typecheck, seen) = tokio::join!(typecheck_and_report(tsc, std::path::Path::new("/ws"), &cancel, &events), program);
        assert_eq!(typecheck.exit_code, Some(2));
        let seen = seen.expect("the diagnostics must arrive before the program ends");
        assert_eq!(seen.len(), 1);
        assert_eq!(seen[0].path.as_deref(), Some("src/main.ts"));
        assert_eq!((seen[0].line, seen[0].column), (2, 7));
    }

    #[tokio::test]
    async fn a_cancelled_run_reports_no_type_errors() {
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        let cancel = CancellationToken::new();
        cancel.cancel();
        let tsc = async {
            supervisor::ProcessResult {
                stdout: "src/main.ts(2,7): error TS2322: nope\n".into(),
                ..Default::default()
            }
        };
        typecheck_and_report(tsc, std::path::Path::new("/ws"), &cancel, &events).await;
        drop(events);
        assert!(received.recv().await.is_none());
    }
}

#[cfg(test)]
mod location_tests {
    use super::*;
    use std::path::Path;

    #[test]
    fn a_nested_src_directory_keeps_its_whole_path() {
        let output = "src/lib/src/client.ts(3,7): error TS2322: Type 'string' is not assignable to type 'number'.\n\
                      /ws/src/a.ts(1,2): error TS2304: Cannot find name 'x'.\n\
                      ../node_modules/pkg/src/x.ts(1,1): error TS1005: ';' expected.\n";
        let diagnostics = parse_tsc_diagnostics(output, Path::new("/ws"));
        let paths: Vec<_> = diagnostics.iter().map(|d| d.path.as_deref().unwrap_or("")).collect();
        assert_eq!(paths, vec!["src/lib/src/client.ts", "src/a.ts"]);
    }

    #[test]
    fn the_elaboration_chain_stays_with_its_error() {
        // Verbatim `tsc --pretty false`.
        let output = "src/a.ts(2,7): error TS2322: Type '{ p: { q: string; }; }' is not assignable to type 'A'.\n  \
                      The types of 'p.q' are incompatible between these types.\n    \
                      Type 'string' is not assignable to type 'number'.\n\
                      src/a.ts(3,5): error TS2322: Type 'string' is not assignable to type 'number'.\n";
        let diagnostics = parse_tsc_diagnostics(output, Path::new("/ws"));
        assert_eq!(diagnostics.len(), 2);
        assert_eq!(
            diagnostics[0].message,
            "Type '{ p: { q: string; }; }' is not assignable to type 'A'.\n  \
             The types of 'p.q' are incompatible between these types.\n    \
             Type 'string' is not assignable to type 'number'."
        );
        assert_eq!(diagnostics[1].message, "Type 'string' is not assignable to type 'number'.");
    }

    /// Verbatim from `node --test --test-reporter=tap` (node 24): `#`, `\`
    /// and control characters come out escaped.
    const ESCAPED_TAP: &str = r#"TAP version 13
ok 1 - parses a\#b
  ---
  duration_ms: 0.4
  type: 'test'
  ...
ok 2 - C:\\tmp
  ---
  duration_ms: 0.1
  type: 'test'
  ...
ok 3 - line\\nbreak
  ---
  duration_ms: 0.1
  type: 'test'
  ...
ok 4 - tab\\there
  ---
  duration_ms: 0.1
  type: 'test'
  ...
1..4
"#;

    #[test]
    fn escaped_tap_names_find_their_catalog_rows() {
        let source = "import test from 'node:test';\n\
                      test('parses a#b', () => {});\n\
                      test(\"C:\\\\tmp\", () => {});\n\
                      test('line\\nbreak', () => {});\n\
                      test(`tab\\there`, () => {});\n";
        let catalog = discover_ts_tests(&[crate::protocol::ProjectFile {
            path: "a.test.ts".into(),
            uri: String::new(),
            source: source.into(),
        }]);
        assert_eq!(catalog.len(), 4);
        let results = parse_tap_output(ESCAPED_TAP);
        assert_eq!(results.len(), 4);
        for ((result, entry), line) in results.iter().zip(catalog_entries(&catalog, &results)).zip(2..) {
            let entry = entry.unwrap_or_else(|| panic!("no catalog row for {:?}", result.name));
            assert_eq!(entry.line, line, "{:?}", result.name);
        }
        assert_eq!(catalog[1].name, "C:\\tmp");
        assert_eq!(catalog[2].name, "line\nbreak");
        assert_eq!(tap_unescape("parses a\\#b"), "parses a#b");
        assert_eq!(tap_unescape("C:\\\\tmp"), "C:\\tmp");
    }

    /// Verbatim from node 24: `'a\nb'` and `'a\\nb'` both print `a\\nb`;
    /// only the failure says where it is.
    const COLLIDING_TAP: &str = r#"TAP version 13
# Subtest: a\\nb
ok 1 - a\\nb
  ---
  duration_ms: 0.535212
  type: 'test'
  ...
# Subtest: a\\nb
not ok 2 - a\\nb
  ---
  duration_ms: 5.715888
  type: 'test'
  location: '/ws/it''s/src/s.test.mjs:4:1'
  failureType: 'testCodeFailure'
  error: |-
    The expression evaluated to a falsy value:

      assert.ok(false)

  code: 'ERR_ASSERTION'
  ...
1..2
"#;

    #[test]
    fn tests_whose_tap_names_collide_keep_their_own_results() {
        let catalog = |source: &str| {
            discover_ts_tests(&[crate::protocol::ProjectFile {
                path: "s.test.mjs".into(),
                uri: String::new(),
                source: source.into(),
            }])
        };
        let results = parse_tap_output(COLLIDING_TAP);
        assert_eq!(results[1].location.as_deref(), Some("/ws/it's/src/s.test.mjs:4:1"));
        let lines = |catalog: &[TestCase]| -> Vec<Option<u32>> {
            catalog_entries(catalog, &results).iter().map(|entry| entry.map(|entry| entry.line)).collect()
        };
        // The passing test first, as node ran it.
        let passing_first = catalog("import test from 'node:test';\nimport assert from 'node:assert';\ntest('a\\nb', () => {});\ntest('a\\\\nb', () => { assert.ok(false) });\n");
        assert_eq!(lines(&passing_first), [Some(3), Some(4)]);
        // The failure is found at its line even when its twin comes after
        // it in the catalog (another file's, run later).
        let mut failing_first = passing_first.clone();
        failing_first.reverse();
        assert_eq!(lines(&failing_first), [Some(3), Some(4)]);
        // One declaration, run in a loop: every result is its.
        let looped = catalog("for (const i of [1, 2]) {\n  test('a\\nb', () => {});\n}\n");
        assert_eq!(lines(&looped), [Some(2), Some(2)]);
    }

    /// A test declared in a loop fails on both passes; its twin by TAP name,
    /// declared after it, passes. Both failures are the loop's.
    const LOOPED_TAP: &str = r#"TAP version 13
not ok 1 - a\\nb
  ---
  duration_ms: 0.5
  type: 'test'
  location: '/ws/src/s.test.mjs:2:3'
  failureType: 'testCodeFailure'
  error: |-
    The expression evaluated to a falsy value:
    location: '/ws/src/s.test.mjs:4:1'
  ...
not ok 2 - a\\nb
  ---
  duration_ms: 0.5
  type: 'test'
  location: '/ws/src/s.test.mjs:2:3'
  ...
ok 3 - a\\nb
  ---
  duration_ms: 0.1
  type: 'test'
  ...
1..3
"#;

    #[test]
    fn every_failure_of_a_looped_test_stays_with_it() {
        let catalog = discover_ts_tests(&[crate::protocol::ProjectFile {
            path: "s.test.mjs".into(),
            uri: String::new(),
            source: "for (const i of [1, 2]) {\n  test('a\\nb', () => { assert.ok(false) });\n}\ntest('a\\\\nb', () => {});\n".into(),
        }]);
        let results = parse_tap_output(LOOPED_TAP);
        // The error message's own `location:` line is not the test's.
        assert_eq!(results[0].location.as_deref(), Some("/ws/src/s.test.mjs:2:3"));
        let lines: Vec<Option<u32>> = catalog_entries(&catalog, &results).iter().map(|entry| entry.map(|entry| entry.line)).collect();
        assert_eq!(lines, [Some(2), Some(2), Some(4)]);
    }
}

#[cfg(test)]
mod whole_run_tests {
    use crate::languages::runtime::TerminalState;
    use crate::languages::whole_run::{column, whole_run};
    use crate::protocol::{Language, TestStatus};

    #[tokio::test]
    async fn a_test_that_ends_the_process_does_not_hide_the_others() {
        let late = r#"import test from 'node:test';
import assert from 'node:assert';
test('first', () => { setTimeout(() => process.exit(0), 0); });
test('second', async () => { await new Promise((r) => setTimeout(r, 50)); assert.ok(false, 'from second'); });
test('third', () => {});
"#;
        let direct = r#"import { describe, it, test } from 'node:test';
test('one', () => {});
describe('a group', () => {
  it('two ends it', () => { process.exit(3); });
  it("three 'fails' (+)", () => { throw new Error('from three'); });
});
"#;
        let run = whole_run(
            Language::Ts,
            &[("main.ts", "export const x = 1;\n"), ("a.test.ts", late), ("b.test.ts", direct)],
        )
        .await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        run.every_test_has_a_result();
        assert_eq!(run.summary, Some((3, 3, 0)), "{:#?}", run.tests);
        assert_eq!(run.test("first").0, TestStatus::Passed);
        let (status, message) = run.test("second");
        assert!(status == TestStatus::Failed && message.contains("from second"), "{message}");
        assert_eq!(run.test("third").0, TestStatus::Passed);
        let (status, message) = run.test("two ends it");
        assert!(status == TestStatus::Failed && message.contains("the process ended while this test ran"), "{message}");
        let (status, message) = run.test("three 'fails' (+)");
        assert!(status == TestStatus::Failed && message.contains("from three"), "{message}");
    }

    /// A group that is skipped says nothing of its tests, and a file that
    /// cannot be read says nothing of any.
    #[tokio::test]
    async fn a_test_that_did_not_run_says_so() {
        let run = whole_run(
            Language::Ts,
            &[
                ("main.ts", "export const x = 1;\n"),
                ("a.test.ts", "import { describe, it, test } from 'node:test';\ntest('runs', () => {});\ndescribe.skip('later', () => {\n  it('inside', () => {});\n});\n"),
                ("b.test.ts", "import { test } from 'node:test';\nimport './nothing.ts';\ntest('of a file that cannot start', () => {});\n"),
            ],
        )
        .await;
        run.every_test_has_a_result();
        assert_eq!(run.summary, Some((1, 1, 1)), "{:#?}", run.tests);
        let (status, message) = run.test("inside");
        assert!(status == TestStatus::Skipped && message.starts_with("not run"), "{message}");
        let (status, message) = run.test("of a file that cannot start");
        assert!(status == TestStatus::Failed && message.starts_with("not run") && message.contains("nothing.ts"), "{message}");
    }

    /// Of the file that the user wrote: the copy that runs has more text in
    /// the line, before and in the print.
    #[tokio::test]
    async fn an_error_is_where_the_user_wrote_it() {
        let source = "const none: any = undefined;\nconst a = \"ñ😀\"; console.log(a, none.x);\n";
        let run = whole_run(Language::Ts, &[("main.ts", source)]).await;
        assert_eq!(run.state, TerminalState::RuntimeError, "{}", run.output);
        let places: Vec<_> = run.diagnostics.iter().filter(|d| d.source.as_deref() == Some("runtime")).map(|d| (d.path.as_deref(), d.line, d.column)).collect();
        assert_eq!(places, [(Some("src/main.ts"), 2, column(source, 2, "x)"))], "{}", run.output);
    }
}
