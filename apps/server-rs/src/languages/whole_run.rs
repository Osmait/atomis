//! Whole runs for the tests: a project in a folder of its own, taken
//! through the real instrumenter, compiler, program and test runner of its
//! language, and everything the client would be told about it.
//!
//! A bug that is in the seam between two of them (an instrumented file that
//! does not compile, a test without a result) is not seen by the unit tests
//! of either.

use std::collections::HashMap;

use tokio_util::sync::CancellationToken;

use crate::domain::session::{SessionSettings, Snapshot};
use crate::languages::runtime::{RunnerEvent, TerminalState};
use crate::protocol::{AppDiagnostic, Language, ProjectFile, TestCase, TestStatus};

pub(crate) struct WholeRun {
    pub state: TerminalState,
    /// Everything the program and the compilers wrote, in order.
    pub output: String,
    /// The line of the source each piece of output is given to.
    pub printed: Vec<(String, Option<(String, u32)>)>,
    pub diagnostics: Vec<AppDiagnostic>,
    pub catalog: Vec<TestCase>,
    /// The id, name, status and message of each test result, in order.
    pub tests: Vec<(Option<String>, String, TestStatus, Option<String>)>,
    /// Passed, failed and skipped.
    pub summary: Option<(u32, u32, u32)>,
    /// The values of each name, in order, with their hit counts.
    pub values: HashMap<String, Vec<(String, u32)>>,
}

pub(crate) async fn whole_run(language: Language, files: &[(&str, &str)]) -> WholeRun {
    // Compilers of a machine that is busy: the limit is for a program that
    // hangs, and no test here waits for it.
    whole_run_with(language, files, SessionSettings { timeout_ms: 10_000, ..SessionSettings::default() }).await
}

pub(crate) async fn whole_run_with(language: Language, files: &[(&str, &str)], settings: SessionSettings) -> WholeRun {
    let root = std::env::temp_dir().join(format!("atomis-whole-{}", crate::util::random_hex(8)));
    // The names compilers and node report are real paths.
    std::fs::create_dir_all(&root).expect("root");
    let root = root.canonicalize().expect("real root");
    for (path, source) in files {
        let path = root.join("src").join(path);
        std::fs::create_dir_all(path.parent().expect("a folder")).expect("folder");
        std::fs::write(path, source).expect("source");
    }
    crate::languages::packs::scaffold(language, &root).await.expect("scaffold");
    let files: Vec<ProjectFile> = files
        .iter()
        .map(|(path, source)| ProjectFile {
            path: (*path).into(),
            uri: format!("file://{}/src/{path}", root.display()),
            source: (*source).into(),
        })
        .collect();
    let snapshot = Snapshot {
        version: 1,
        uri: files[0].uri.clone(),
        source: files[0].source.clone(),
        files,
        updated_at: 0,
    };
    let mut session = crate::domain::scheduler::tests::test_session_for(language, settings.clone(), root.clone());
    std::sync::Arc::get_mut(&mut session).expect("one owner").sandbox_policy =
        std::sync::Arc::new(crate::exec::sandbox::policy_for(&root, &crate::languages::packs::project_root(), None));
    let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
    let outcome = crate::languages::runtime::run_language(language, &session, &snapshot, &settings, CancellationToken::new(), events)
        .await
        .expect("an outcome");
    let mut run = WholeRun {
        state: outcome.terminal_state,
        output: String::new(),
        printed: Vec::new(),
        diagnostics: Vec::new(),
        catalog: Vec::new(),
        tests: Vec::new(),
        summary: None,
        values: HashMap::new(),
    };
    while let Some(event) = received.recv().await {
        match event {
            RunnerEvent::Output { chunk, source_location, .. } => {
                run.output.push_str(&chunk);
                run.printed.push((chunk, source_location.map(|at| (at.path.unwrap_or_default(), at.line))));
            }
            RunnerEvent::Diagnostic { diagnostics, .. } => run.diagnostics.extend(diagnostics),
            RunnerEvent::TestCatalog(catalog) => run.catalog = catalog,
            RunnerEvent::TestResult { test_id, name, status, message, .. } => run.tests.push((test_id, name, status, message)),
            RunnerEvent::TestSummary { passed, failed, skipped, .. } => run.summary = Some((passed, failed, skipped)),
            RunnerEvent::Probe { raw, count, .. } => {
                run.values.entry(raw.name).or_default().push((raw.preview, count));
            }
            RunnerEvent::State(_) | RunnerEvent::Catalog(_) => {}
        }
    }
    let _ = std::fs::remove_dir_all(&root);
    run
}
