//! The instrumented copies of each session's last run.
//!
//! A run instrumented every file again, one process after another, also
//! when one letter of one file was new: 110 ms for twelve files of Go. An
//! instrumenter gives the same copy for the same text and arguments, so the
//! copy of a file that did not change is written again from here.
//!
//! In memory and not in the session's folder: its program can write there,
//! and what it wrote would be compiled in the next run. Not for C and C++,
//! whose instrumenter also reads the headers (`InstrumentConfig::worker`).

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};

use crate::languages::runtime::InstrumentationOutput;

/// Of all the sessions. The one whose run is the oldest goes first.
const MAX_BYTES: usize = 32 * 1024 * 1024;

pub struct Kept {
    /// Everything that the copy depends on, besides the source.
    pub identity: Vec<String>,
    pub source: String,
    pub generated: String,
    pub answer: InstrumentationOutput,
}

impl Kept {
    fn bytes(&self) -> usize {
        // A probe has some short texts besides its own size.
        self.source.len() + self.generated.len() + self.answer.probes.len() * 256
    }
}

struct SessionCopies {
    root: PathBuf,
    files: HashMap<String, Arc<Kept>>,
}

/// The one that ran last is at the end.
static SESSIONS: Mutex<Vec<SessionCopies>> = Mutex::new(Vec::new());

fn sessions() -> MutexGuard<'static, Vec<SessionCopies>> {
    SESSIONS.lock().unwrap_or_else(PoisonError::into_inner)
}

/// A run starts: what it does not have any more is forgotten.
pub fn begin<'a>(root: &Path, paths: impl Iterator<Item = &'a str>) {
    let mut sessions = sessions();
    let Some(at) = sessions.iter().position(|session| session.root == root) else { return };
    let mut session = sessions.remove(at);
    let paths: std::collections::HashSet<&str> = paths.collect();
    session.files.retain(|path, _| paths.contains(path.as_str()));
    sessions.push(session);
}

pub fn find(root: &Path, path: &str, identity: &[String], source: &str) -> Option<Arc<Kept>> {
    let sessions = sessions();
    let kept = sessions.iter().find(|session| session.root == root)?.files.get(path)?;
    (kept.identity == identity && kept.source == source).then(|| kept.clone())
}

pub fn keep(root: &Path, path: &str, kept: Kept) {
    let mut sessions = sessions();
    if !sessions.iter().any(|session| session.root == root) {
        sessions.push(SessionCopies { root: root.to_path_buf(), files: HashMap::new() });
    }
    if let Some(session) = sessions.iter_mut().find(|session| session.root == root) {
        session.files.insert(path.to_string(), Arc::new(kept));
    }
    let bytes = |session: &SessionCopies| session.files.values().map(|kept| kept.bytes()).sum::<usize>();
    let mut total: usize = sessions.iter().map(bytes).sum();
    while total > MAX_BYTES && !sessions.is_empty() {
        total -= bytes(&sessions.remove(0));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn copy(source: &str, size: usize) -> Kept {
        let answer = serde_json::from_str(r#"{"protocolVersion":1,"documentVersion":1,"probes":[]}"#).expect("an answer");
        Kept { identity: vec!["go".into()], source: source.into(), generated: "x".repeat(size), answer }
    }

    /// One test: the sessions are of the whole process.
    #[test]
    fn a_copy_is_only_of_its_text_its_arguments_and_its_session() {
        let (a, b) = (Path::new("/cache-test/a"), Path::new("/cache-test/b"));
        let go = ["go".to_string()];
        keep(a, "main.go", copy("one", 3));
        assert_eq!(find(a, "main.go", &go, "one").expect("kept").generated, "xxx");
        assert!(find(a, "main.go", &go, "two").is_none());
        assert!(find(a, "main.go", &["go".into(), "--manual".into()], "one").is_none());
        assert!(find(a, "other.go", &go, "one").is_none());
        assert!(find(b, "main.go", &go, "one").is_none());
        // A file that is gone, and back with the same text.
        begin(a, ["other.go"].into_iter());
        assert!(find(a, "main.go", &go, "one").is_none());
        // Too much: the session that ran last stays.
        keep(a, "main.go", copy("one", MAX_BYTES / 2));
        keep(b, "main.go", copy("one", MAX_BYTES / 2));
        assert!(find(a, "main.go", &go, "one").is_none());
        assert!(find(b, "main.go", &go, "one").is_some());
        keep(b, "large.go", copy("one", MAX_BYTES));
        assert!(find(b, "main.go", &go, "one").is_none());
    }

    /// Runs the instrumenter of Go behind a script that counts its starts.
    #[tokio::test]
    async fn only_the_file_that_changed_is_instrumented_again() {
        use crate::domain::session::{SessionSettings, Snapshot};
        use crate::languages::common::{instrument_files, InstrumentConfig};
        use crate::protocol::{Language, ProjectFile};
        use std::os::unix::fs::PermissionsExt;

        let root = std::env::temp_dir().join(format!("atomis-copies-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(root.join("src/part")).expect("folder");
        let root = root.canonicalize().expect("real root");
        let (tool, starts) = (root.join("tool.sh"), root.join("starts"));
        let real = crate::languages::packs::instrumenter_path(Language::Go);
        std::fs::write(&tool, format!("#!/bin/sh\necho start >> '{}'\nexec '{}' \"$@\"\n", starts.display(), real.display())).expect("script");
        std::fs::set_permissions(&tool, std::fs::Permissions::from_mode(0o755)).expect("mode");
        let settings = SessionSettings { sandbox: false, ..SessionSettings::default() };
        let session = crate::domain::scheduler::tests::test_session_for(Language::Go, settings.clone(), root.clone());

        // The value of `b` in the second file, the version, the settings, and
        // how many files are instrumented.
        let manual = SessionSettings { auto_inspect: false, ..settings.clone() };
        for (version, b, settings, wanted) in [(1, 1, &settings, 3), (2, 1, &settings, 0), (3, 2, &settings, 1), (4, 2, &manual, 3), (5, 2, &manual, 0)] {
            let files: Vec<ProjectFile> = [("a.go", 1), ("part/b.go", b), ("z.go", 1)]
                .map(|(path, value)| ProjectFile {
                    path: path.into(),
                    uri: format!("file:///{path}"),
                    source: format!("package main\n\nfunc f() int {{\n\tn := {value}\n\treturn n\n}}\n"),
                })
                .into();
            for file in &files {
                std::fs::write(root.join("src").join(&file.path), &file.source).expect("source");
            }
            let _ = std::fs::remove_file(&starts);
            crate::languages::runtime::reset_generated(&root).await.expect("an empty folder");
            let snapshot = Snapshot { version, uri: files[0].uri.clone(), source: files[0].source.clone(), files, updated_at: 0 };
            let (events, _received) = tokio::sync::mpsc::unbounded_channel();
            let outcome = instrument_files(
                &session,
                &snapshot,
                settings,
                &tokio_util::sync::CancellationToken::new(),
                &events,
                InstrumentConfig {
                    source_name: "golive-instrument",
                    instruments: &|path| path.ends_with(".go"),
                    command: tool.to_string_lossy().into_owned(),
                    command_prefix_args: Vec::new(),
                    extra_args: &|_| Vec::new(),
                    timeout_ms: 10_000,
                    worker: None,
                },
            )
            .await;
            assert!(outcome.diagnostics.is_empty(), "{:?}", outcome.diagnostics);
            let started = std::fs::read_to_string(&starts).unwrap_or_default().lines().count();
            assert_eq!(started, wanted, "run {version}");
            let paths: Vec<_> = outcome.probes.iter().map(|probe| probe.path.as_deref().unwrap_or("")).collect();
            assert_eq!(paths, ["src/a.go", "src/part/b.go", "src/z.go"], "run {version}");
            assert_eq!(outcome.file_ids.len(), 3);
            let copy = std::fs::read_to_string(root.join("generated/part/b.go")).expect("the copy");
            assert!(copy.contains(&format!("n := {b}")), "{copy}");
            assert_eq!(copy.contains("__atomis_probe("), settings.auto_inspect, "{copy}");
        }
        let _ = std::fs::remove_dir_all(&root);
    }
}
