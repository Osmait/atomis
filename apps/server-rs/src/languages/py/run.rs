//! Python runner mirrored from PyCompilerRunner.ts: instrument via python3,
//! run `python3 -u generated/main.py` with the sitecustomize runtime on
//! PYTHONPATH, tests via the custom stdlib runner emitting NDJSON on fd 3.

use tokio_util::sync::CancellationToken;

use crate::languages::packs;
use crate::languages::test_run::{self, TestRun};
use crate::protocol::{
    AppDiagnostic, Language, RunResult, RunState, Severity, TestCase,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};

use crate::languages::common::{
    classify_execution, execute_program, instrument_files, tail_chars, ExecuteConfig,
    InstrumentConfig,
};
use crate::languages::runtime::{cancelled_outcome, reset_generated, Events, RunnerEvent, RunnerOutcome, TerminalState};

pub fn is_py_test_file(path: &str) -> bool {
    let name = path.rsplit('/').next().unwrap_or(path);
    (name.starts_with("test_") && name.ends_with(".py")) || name.ends_with("_test.py")
}

/// A class at the left margin of a file, as its text says.
struct PyClass {
    file: usize,
    line: u32,
    name: String,
    /// The last word of each base: `TestCase` of `unittest.TestCase`.
    bases: Vec<String>,
    /// The test methods of its own body, with their lines.
    methods: Vec<(String, u32)>,
}

/// Whether the runner takes the tests of a class.
#[derive(Clone, Copy, PartialEq)]
enum IsTestCase {
    Yes,
    No,
    /// A base is of a library.
    Perhaps,
}

/// `from shared.cases import Base as Other`.
struct PyImport {
    file: usize,
    line: u32,
    /// The last word of the module: `cases`.
    module: String,
    name: String,
    /// The name it has in this file.
    known_as: String,
}

struct PyClasses<'a> {
    files: &'a [crate::protocol::ProjectFile],
    classes: Vec<PyClass>,
    imports: Vec<PyImport>,
}

impl PyClasses<'_> {
    /// The base with this name: of the same file, or of another one, with
    /// the name that it has there.
    fn base(&self, of: usize, name: &str) -> Option<usize> {
        let file = self.classes[of].file;
        let here = self.classes.iter().enumerate().position(|(index, class)| index != of && class.file == file && class.name == name);
        here.or_else(|| match self.imports.iter().find(|import| import.file == file && import.known_as == name) {
            Some(import) => self.imported(import),
            None => self.classes.iter().position(|class| class.file != file && class.name == name),
        })
    }

    fn imported(&self, import: &PyImport) -> Option<usize> {
        let mut found = self.classes.iter().enumerate().filter(|(_, class)| class.file != import.file && class.name == import.name);
        let of_module = |class: &PyClass| {
            let path = self.files[class.file].path.trim_end_matches("/__init__.py").trim_end_matches(".py");
            path.rsplit('/').next() == Some(&import.module)
        };
        found.clone().find(|(_, class)| of_module(class)).or_else(|| found.next()).map(|(index, _)| index)
    }

    /// The class and its bases, each one once, in the order in which Python
    /// looks for a method (without what a diamond changes).
    fn line_of(&self, class: usize, seen: &mut Vec<usize>) {
        if seen.contains(&class) {
            return;
        }
        seen.push(class);
        for name in &self.classes[class].bases {
            if let Some(base) = self.base(class, name) {
                self.line_of(base, seen);
            }
        }
    }

    fn is_test_case(&self, line: &[usize]) -> IsTestCase {
        let mut found = IsTestCase::No;
        for &class in line {
            for name in self.classes[class].bases.iter().filter(|name| self.base(class, name).is_none()) {
                if name.ends_with("TestCase") {
                    return IsTestCase::Yes;
                }
                if name != "object" && name != "ABC" {
                    found = IsTestCase::Perhaps;
                }
            }
        }
        found
    }
}

/// The name that `rest` begins with, and what follows it.
fn py_name(rest: &str) -> (&str, &str) {
    rest.split_at(rest.find(|c: char| !(c.is_alphanumeric() || c == '_')).unwrap_or(rest.len()))
}

/// The runner executes module-level `test_*` functions and the methods of
/// `unittest.TestCase` classes, the inherited ones too. An inherited test
/// has its row at the class that runs it: one that fails in one class and
/// passes in another needs two.
pub fn discover_py_tests(files: &[crate::protocol::ProjectFile]) -> Vec<TestCase> {
    let mut tests = Vec::new();
    let mut row = |file: usize, line: u32, name: String, suffix: &str| {
        let path = &files[file].path;
        tests.push((
            file,
            TestCase { test_id: format!("{path}:{line}{suffix}"), path: format!("src/{path}"), name, line, column: 1 },
        ));
    };
    let mut classes = PyClasses { files, classes: Vec::new(), imports: Vec::new() };
    for (file, source) in files.iter().enumerate().filter(|(_, file)| file.path.ends_with(".py")) {
        let is_test_file = is_py_test_file(&source.path);
        let lines: Vec<&str> = source.source.split('\n').collect();
        let mut in_class = false;
        for (index, line) in lines.iter().enumerate() {
            let number = (index + 1) as u32;
            if let Some(rest) = line.strip_prefix("class ") {
                let (name, rest) = py_name(rest.trim_start());
                in_class = !name.is_empty();
                if in_class {
                    // `class A(B, unittest.TestCase):`, perhaps of more lines.
                    let mut header = rest.to_string();
                    for more in lines.iter().skip(index + 1).take(20) {
                        if !header.trim_start().starts_with('(') || header.contains(')') {
                            break;
                        }
                        header.push_str(more.split('#').next().unwrap_or(""));
                    }
                    let bases = header.trim_start().strip_prefix('(').and_then(|rest| rest.split_once(')')).map_or("", |(bases, _)| bases);
                    classes.classes.push(PyClass {
                        file,
                        line: number,
                        name: name.to_string(),
                        bases: bases
                            .split(',')
                            .filter(|base| !base.contains('=') && !base.trim().is_empty())
                            .map(|base| py_name(base.trim().rsplit('.').next().unwrap_or("")).0.to_string())
                            .collect(),
                        methods: Vec::new(),
                    });
                }
                continue;
            }
            if let Some((module, names)) = line.strip_prefix("from ").and_then(|rest| rest.split_once(" import ")) {
                // `from a import (b, c as d)`, perhaps of more lines.
                let mut text = names.to_string();
                for more in lines.iter().skip(index + 1).take(40) {
                    if !text.trim_start().starts_with('(') || text.contains(')') {
                        break;
                    }
                    text.push_str(more.split('#').next().unwrap_or(""));
                }
                let module = module.trim().rsplit('.').next().unwrap_or("").to_string();
                for item in text.split('#').next().unwrap_or("").split([',', '(', ')']).map(str::trim).filter(|item| !item.is_empty()) {
                    let (name, known_as) = item.split_once(" as ").unwrap_or((item, item));
                    classes.imports.push(PyImport {
                        file,
                        line: number,
                        module: module.clone(),
                        name: name.trim().to_string(),
                        known_as: known_as.trim().to_string(),
                    });
                }
            }
            let trimmed = line.trim_start();
            // Any statement back at column 0 ends the class body; the end of
            // its own header does not.
            if !line.is_empty() && trimmed.len() == line.len() && !line.starts_with([')', '#', '@']) {
                in_class = false;
            }
            let definition = trimmed.strip_prefix("async ").map_or(trimmed, str::trim_start);
            let Some((name, after)) = definition.strip_prefix("def ").map(|rest| py_name(rest.trim_start())) else {
                continue;
            };
            // `def test[T](…)` has its types before the arguments.
            if !name.starts_with("test") || !after.trim_start().starts_with(['(', '[']) {
                continue;
            }
            if trimmed.len() == line.len() {
                // A module-level function must start with `test_` exactly.
                if is_test_file && name.starts_with("test_") {
                    row(file, number, name.to_string(), "");
                }
            } else if let Some(class) = classes.classes.last_mut().filter(|_| in_class) {
                class.methods.push((name.to_string(), number));
            }
        }
    }
    let ancestors: Vec<Vec<usize>> = (0..classes.classes.len())
        .map(|class| {
            let mut line = Vec::new();
            classes.line_of(class, &mut line);
            line
        })
        .collect();
    for (index, class) in classes.classes.iter().enumerate().filter(|(_, class)| is_py_test_file(&files[class.file].path)) {
        let is_test_case = classes.is_test_case(&ancestors[index]);
        // A class that only lends its tests to others has none of its own.
        let lends = ancestors.iter().enumerate().any(|(other, line)| {
            other != index && line.contains(&index) && classes.is_test_case(line) != IsTestCase::No
        });
        if is_test_case == IsTestCase::No && lends {
            continue;
        }
        let mut seen = std::collections::HashSet::new();
        for (name, line) in &class.methods {
            if seen.insert(name) {
                row(class.file, *line, format!("{}.{name}", class.name), "");
            }
        }
        if is_test_case == IsTestCase::No {
            continue;
        }
        for &base in &ancestors[index][1..] {
            for (name, _) in &classes.classes[base].methods {
                if seen.insert(name) {
                    row(class.file, class.line, format!("{}.{name}", class.name), &format!(":{name}"));
                }
            }
        }
    }
    // A `TestCase` of a file that has no tests of its own runs where a file
    // of tests imports it. The row is there.
    let mut shared = std::collections::HashSet::new();
    for import in classes.imports.iter().filter(|import| is_py_test_file(&files[import.file].path)) {
        let Some(class) = classes.imported(import).filter(|&class| !is_py_test_file(&files[classes.classes[class].file].path)) else {
            continue;
        };
        if classes.is_test_case(&ancestors[class]) == IsTestCase::No || !shared.insert((import.file, class)) {
            continue;
        }
        let mut seen = std::collections::HashSet::new();
        for &base in &ancestors[class] {
            for (name, _) in &classes.classes[base].methods {
                if seen.insert(name) {
                    let name = format!("{}.{name}", classes.classes[class].name);
                    let suffix = format!(":{name}");
                    row(import.file, import.line, name, &suffix);
                }
            }
        }
    }
    tests.sort_by_key(|(file, test)| (*file, test.line));
    tests.into_iter().map(|(_, test)| test).collect()
}

/// The runner names a test by its file and its place there:
/// `pkg.test_shapes.SquareTests.test_area` is `SquareTests.test_area` of
/// `src/pkg/test_shapes.py`.
pub fn match_py_test_name<'a>(catalog: &'a [TestCase], runner_name: &str) -> Option<&'a TestCase> {
    let of_name = |test: &&TestCase| {
        let module = runner_name.strip_suffix(&test.name).and_then(|head| head.strip_suffix('.'));
        let path = test.path.strip_prefix("src/").unwrap_or(&test.path);
        module.is_some_and(|module| path.strip_suffix(".py").is_some_and(|path| path.replace('/', ".") == module))
    };
    catalog.iter().find(of_name)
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
    let runner = packs::project_root().join("python/test-runner/atomis_test_runner.py");
    let mut args: Vec<String> = vec!["-u".into(), runner.to_string_lossy().into_owned()];
    let mut seen = std::collections::HashSet::new();
    for test in catalog {
        let path = session.root.join(&test.path).to_string_lossy().into_owned();
        if seen.insert(path.clone()) {
            args.push(path);
        }
    }
    test_run::run(
        TestRun {
            session,
            settings,
            catalog,
            command: python_command(&session.root),
            args,
            env: py_env(&session.root, false),
            matching: match_py_test_name,
            shorten: tail_chars,
        },
        cancel,
        events,
    )
    .await;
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

#[cfg(test)]
mod whole_run_tests {
    use crate::languages::runtime::TerminalState;
    use crate::languages::whole_run::whole_run;
    use crate::protocol::{Language, TestStatus};

    #[tokio::test]
    async fn a_test_that_ends_the_process_does_not_hide_the_others() {
        let source = r#"import os, sys
import unittest

def test_a_passes(): pass
def test_b_says():
    print("from b", file=sys.stderr)
    assert 1 == 2
def test_c_ends_it(): os._exit(0)
def test_d_quiet(): sys.exit(4)

class Shared(unittest.TestCase):
    @classmethod
    def setUpClass(cls): cls.value = 7
    def test_e_ends_it(self):
        print("last words", file=sys.stderr)
        os._exit(3)
    def test_f_uses_it(self): self.assertEqual(self.value, 7)

def test_g_fails(): raise ValueError("g")
"#;
        let run = whole_run(Language::Py, &[("main.py", "x = 1\n"), ("test_main.py", source)]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        run.every_test_has_a_result();
        assert_eq!(run.summary, Some((2, 5, 0)), "{:#?}", run.tests);
        assert_eq!(run.test("test_a_passes").0, TestStatus::Passed);
        let (status, message) = run.test("test_b_says");
        assert!(status == TestStatus::Failed && message.starts_with("from b") && message.ends_with("AssertionError"), "{message}");
        let (status, message) = run.test("test_c_ends_it");
        assert!(status == TestStatus::Failed && message.contains("the process ended while this test ran"), "{message}");
        assert_eq!(run.test("test_d_quiet"), (TestStatus::Failed, "SystemExit(4)".into()));
        assert_eq!(
            run.test("Shared.test_e_ends_it"),
            (TestStatus::Failed, "last words\nthe process ended while this test ran (exit code 3)".into())
        );
        assert_eq!(run.test("Shared.test_f_uses_it").0, TestStatus::Passed);
        let (_, message) = run.test("test_g_fails");
        assert!(message.ends_with("ValueError: g") && !message.contains("last words"), "{message}");
    }

    #[tokio::test]
    async fn inherited_tests_run_once_in_each_class() {
        let shared = r#"import unittest

class Contract:
    def test_area(self): self.assertEqual(self.area(), self.expected)
    def test_name(self): self.assertTrue(type(self).__name__)

class Base(unittest.TestCase):
    side = 1
    def test_side(self): self.assertEqual(self.side, 1)
"#;
        let shapes = r#"import unittest
from shared import Contract, Base as TheBase
from test_other import OtherTests, test_other

class SquareTests(Contract, unittest.TestCase):
    expected = 4
    def area(self): return 4

class WrongTests(
    Contract,
    unittest.TestCase,
):
    expected = 4
    def area(self): return 5
    def test_name(self): pass

class SideTests(TheBase):
    side = 2

class AsyncTests(unittest.IsolatedAsyncioTestCase):
    async def test_waits(self): self.assertTrue(True)

async def test_alone(): assert 1 == 2
"#;
        let other = "import unittest\n\nclass OtherTests(unittest.TestCase):\n    def test_o(self): pass\n\ndef test_other(): pass\n";
        let run = whole_run(
            Language::Py,
            &[("main.py", "x = 1\n"), ("shared.py", shared), ("test_other.py", other), ("test_shapes.py", shapes)],
        )
        .await;
        run.every_test_has_a_result();
        assert_eq!(run.summary, Some((7, 3, 0)), "{:#?}", run.tests);
        let mut seen: Vec<(&str, TestStatus)> = run.tests.iter().map(|(_, name, status, _)| (name.as_str(), *status)).collect();
        seen.sort_by_key(|(name, _)| *name);
        assert_eq!(
            seen,
            [
                ("AsyncTests.test_waits", TestStatus::Passed),
                // `unittest` runs a TestCase of a shared file too.
                ("Base.test_side", TestStatus::Passed),
                ("OtherTests.test_o", TestStatus::Passed),
                ("SideTests.test_side", TestStatus::Failed),
                ("SquareTests.test_area", TestStatus::Passed),
                ("SquareTests.test_name", TestStatus::Passed),
                ("WrongTests.test_area", TestStatus::Failed),
                ("WrongTests.test_name", TestStatus::Passed),
                ("test_alone", TestStatus::Failed),
                ("test_other", TestStatus::Passed),
            ]
        );
        assert!(run.test("WrongTests.test_area").1.contains("5 != 4"), "{:?}", run.test("WrongTests.test_area"));
    }

    #[tokio::test]
    async fn tests_of_all_the_folders_run_and_a_file_that_cannot_be_imported_says_so() {
        let run = whole_run(
            Language::Py,
            &[
                ("main.py", "def add(a, b): return a + b\n"),
                ("test_main.py", "from main import add\nfrom shapes.helper import name\ndef test_add(): assert add(1, 2) == 3\ndef test_same(): assert name == 'shapes'\n"),
                ("shapes/helper.py", "name = 'shapes'\n"),
                ("shapes/test_same.py", "from main import add\nimport helper\ndef test_same(): assert helper.name == 'shapes'\n"),
                ("words/helper.py", "name = 'words'\n"),
                ("words/test_same.py", "import helper\nfrom .helper import name\ndef test_same(): assert (helper.name, name) == ('words', 'words'), helper.name\n"),
                ("words/test_broken.py", "from main import nothing_like_this\ndef test_one(): pass\nclass Two: pass\n"),
                ("words/test_typo.py", "def test_typo(): pass\nx = = 1\n"),
                ("words/test_exits.py", "import sys\nsys.exit(3)\ndef test_after_exit(): pass\n"),
                ("words/test_z.py", "def test_last(): pass\n"),
            ],
        )
        .await;
        run.every_test_has_a_result();
        assert_eq!(run.summary, Some((5, 3, 0)), "{:#?}", run.tests);
        for (id, _, status, message) in run.tests.iter().filter(|(_, name, ..)| name == "test_same") {
            assert_eq!(*status, TestStatus::Passed, "{id:?} {message:?}");
        }
        let (status, message) = run.test("test_one");
        assert!(status == TestStatus::Failed && message.starts_with("not run") && message.contains("nothing_like_this"), "{message}");
        let (status, message) = run.test("test_typo");
        assert!(status == TestStatus::Failed && message.contains("SyntaxError"), "{message}");
        let (status, message) = run.test("test_after_exit");
        assert!(status == TestStatus::Failed && message.contains("SystemExit: 3"), "{message}");
        assert_eq!(run.test("test_last").0, TestStatus::Passed);
    }

    /// The end of a traceback says what happened; a long one was cut there.
    #[tokio::test]
    async fn the_message_ends_with_the_error() {
        let source = "def deep(n):\n    if n == 0: raise ValueError('at the bottom')\n    (deep)(n - 1); return 'a line that is long enough to fill the message of the test'\ndef other(n): deep(n)\ndef test_deep():\n    try: other(1)\n    except ValueError as e: raise KeyError('x' * 1500) from e\n";
        let run = whole_run(Language::Py, &[("main.py", "x = 1\n"), ("test_main.py", source)]).await;
        let (_, message) = run.test("test_deep");
        assert!(message.contains("KeyError") || message.trim_end().ends_with("x'"), "{message}");
        assert!(!message.contains("atomis_test_runner"), "{message}");
    }
}
