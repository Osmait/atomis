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
    /// The same pieces, with the value of the loop that printed them.
    pub loops: Vec<(String, Option<String>)>,
    pub diagnostics: Vec<AppDiagnostic>,
    pub catalog: Vec<TestCase>,
    /// The id, name, status and message of each test result, in order.
    pub tests: Vec<(Option<String>, String, TestStatus, Option<String>)>,
    /// Passed, failed and skipped.
    pub summary: Option<(u32, u32, u32)>,
    /// The values of each name, in order, with their hit counts.
    pub values: HashMap<String, Vec<(String, u32)>>,
}

/// The column of the editor (UTF-16, from 1) where `text` is in a line.
pub(crate) fn column(source: &str, line: usize, text: &str) -> u32 {
    let line = source.lines().nth(line - 1).expect("the line");
    let at = line.find(text).expect("the text");
    u32::try_from(line[..at].encode_utf16().count()).expect("a short line") + 1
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
    // As a session has them: the toolchains write in these, and on Linux
    // they may not write anywhere else, nor read the home but for some of it.
    for folder in [".tmp", ".cache"] {
        std::fs::create_dir_all(root.join(folder)).expect("folder");
    }
    let home = std::env::var_os("HOME").map(std::path::PathBuf::from);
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
        std::sync::Arc::new(crate::exec::sandbox::policy_for(&root, &crate::languages::packs::project_root(), home.as_deref()));
    let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
    let outcome = crate::languages::runtime::run_language(language, &session, &snapshot, &settings, CancellationToken::new(), events)
        .await
        .expect("an outcome");
    let mut run = WholeRun {
        state: outcome.terminal_state,
        output: String::new(),
        printed: Vec::new(),
        loops: Vec::new(),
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
                let value = source_location.as_ref().and_then(|at| at.loop_info.as_ref()).map(|info| info.value.clone());
                run.loops.push((chunk.trim_end().to_string(), value));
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

impl WholeRun {
    /// The status and the message of the one result the test of this name has.
    pub fn test(&self, name: &str) -> (TestStatus, String) {
        let found: Vec<_> = self.tests.iter().filter(|(_, test, ..)| test == name).collect();
        assert_eq!(found.len(), 1, "results of {name}: {:#?}\n{}", self.tests, self.output);
        (found[0].2, found[0].3.clone().unwrap_or_default())
    }

    /// Each test of the catalog has one result, there is no other, and the
    /// summary counts them. A part of a test (`TestA/part` in Go) is told
    /// beside its test and not counted.
    pub fn every_test_has_a_result(&self) {
        for test in &self.catalog {
            let results = self.tests.iter().filter(|(id, name, ..)| id.as_deref() == Some(test.test_id.as_str()) && *name == test.name).count();
            assert_eq!(results, 1, "results of {}: {:#?}\n{}", test.name, self.tests, self.output);
        }
        let whole = self.tests.iter().filter(|(_, name, ..)| !name.contains('/')).count();
        assert_eq!(whole, self.catalog.len(), "{:#?}\n{}", self.tests, self.output);
        let (passed, failed, skipped) = self.summary.expect("a summary");
        assert_eq!(passed + failed + skipped, u32::try_from(whole).expect("few tests"), "{:?} {:#?}", self.summary, self.tests);
    }
}
