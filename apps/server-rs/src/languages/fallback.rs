//! What to do when a program does not build because of what Atomis put into
//! it: build it as the user wrote it, and run it without values.
//!
//! It is a net for the mistakes of the instrumenters, which are not known
//! before somebody has the program that shows them. A build that succeeds
//! pays nothing for it, and an error of the user is shown as ever.

use tokio_util::sync::CancellationToken;

use crate::domain::session::{Session, Snapshot};
use crate::exec::beneath;
use crate::languages::common::read_generated_copy;
use crate::languages::runtime::{Events, RunnerEvent, RunnerOutcome};
use crate::protocol::{AppDiagnostic, OutputCategory, RunResult, Stream};

pub const NOTICE: &str = "Atomis could not put its values into this program, so it runs without them.\n";

/// A build that failed: how the run ends, and what the compiler wrote, if it
/// is not in the events.
pub struct BuildFailed {
    pub outcome: RunnerOutcome,
    pub errors: String,
}

/// Builds the program with `attempt`, and once more without what Atomis put
/// into it when the first build fails for that. `attempt` builds what is in
/// `generated/` and sends its events to what it is given. With them it says
/// what is wrong, or that nothing is: the last word counts.
pub async fn build<T, F>(
    session: &Session,
    snapshot: &Snapshot,
    cancel: &CancellationToken,
    events: &Events,
    metrics: RunResult,
    mut attempt: impl FnMut(Events, RunResult) -> F,
) -> Result<(T, RunResult), RunnerOutcome>
where
    F: std::future::Future<Output = Result<(T, RunResult), BuildFailed>>,
{
    let send = |held: Vec<RunnerEvent>| held.into_iter().for_each(|event| drop(events.send(event)));
    let (held, mut waiting) = tokio::sync::mpsc::unbounded_channel();
    let built = attempt(held.clone(), metrics.clone()).await;
    let mut first = take(&mut waiting);
    let failed = match built {
        Ok(built) => {
            send(first);
            return Ok(built);
        }
        Err(failed) => failed,
    };
    let named = problems(&first).any(|problem| names_atomis(&problem.message));
    let again = !cancel.is_cancelled()
        && !failed.outcome.result.timed_out
        && (named || may_be_ours(&failed.errors, &first, session, snapshot))
        && put_originals(session, snapshot).await;
    if !again {
        send(first);
        return Err(failed.outcome);
    }
    // It is most likely the user's mistake, and they do not wait for it: it is
    // taken back if the original builds. What the compiler wrote waits, for
    // that cannot be taken back.
    if !named {
        let (told, written) = first.into_iter().partition(|event| matches!(event, RunnerEvent::Diagnostic { .. }));
        send(told);
        first = written;
    }
    let spent = failed.outcome.result.compilation_ms - metrics.compilation_ms;
    match attempt(held, metrics).await {
        Ok((built, mut metrics)) => {
            tracing::warn!(session = %session.id, "the instrumented program does not build: running it without values");
            // Nothing is there to give them a value.
            session.probes.lock().await.clear();
            let _ = events.send(RunnerEvent::Catalog(Vec::new()));
            send(take(&mut waiting));
            let _ = events.send(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: NOTICE.to_string(),
                category: OutputCategory::Program,
                source_location: None,
            });
            metrics.compilation_ms += spent;
            Ok((built, metrics))
        }
        // A Stop or an edit ended it: that is how the run ends.
        Err(second) if cancel.is_cancelled() => Err(second.outcome),
        // The user's own mistake, as the first build told it; or as this one
        // does, when the first had something of Atomis among it.
        Err(second) => {
            let took = second.outcome.result.compilation_ms + spent;
            let mut outcome = if named { second.outcome } else { failed.outcome };
            send(if named { take(&mut waiting) } else { first });
            outcome.result.compilation_ms = took;
            Err(outcome)
        }
    }
}

fn take(waiting: &mut tokio::sync::mpsc::UnboundedReceiver<RunnerEvent>) -> Vec<RunnerEvent> {
    std::iter::from_fn(|| waiting.try_recv().ok()).collect()
}

fn problems(events: &[RunnerEvent]) -> impl Iterator<Item = &AppDiagnostic> {
    let diagnostics = events.iter().filter_map(|event| match event {
        RunnerEvent::Diagnostic { diagnostics, .. } => Some(diagnostics),
        _ => None,
    });
    diagnostics.flatten()
}

/// Whether a text has something in it that only Atomis writes.
fn names_atomis(text: &str) -> bool {
    ["__atomis", "::atomis_", "runzig_runtime"].iter().any(|name| text.contains(name))
}

/// Whether an error can come from what Atomis put into the program: it names
/// it, or is on a line that is not as the user wrote it. Not all compilers
/// show the line, and an inserted name can be the wrong one of the user's.
fn may_be_ours(errors: &str, held: &[RunnerEvent], session: &Session, snapshot: &Snapshot) -> bool {
    let written = held.iter().any(|event| matches!(event, RunnerEvent::Output { chunk, .. } if names_atomis(chunk)));
    if written || names_atomis(errors) {
        return true;
    }
    let mut places: Vec<(&str, u32)> = problems(held)
        .filter_map(|problem| Some((problem.path.as_deref()?.strip_prefix("src/")?, problem.line)))
        .collect();
    places.sort_unstable();
    places.dedup();
    places.chunk_by(|one, other| one.0 == other.0).any(|lines| {
        let path = lines[0].0;
        let Some(file) = snapshot.files.iter().find(|file| file.path == path) else { return false };
        let Some(copy) = read_generated_copy(&session.root, path) else { return false };
        let (copy, source): (Vec<&str>, Vec<&str>) = (copy.split('\n').collect(), file.source.split('\n').collect());
        lines.iter().any(|(_, line)| {
            let index = (*line as usize).saturating_sub(1);
            copy.get(index) != source.get(index)
        })
    })
}

/// Puts the sources as the user wrote them in the place of the instrumented
/// ones. False when there is none, or it cannot be done.
async fn put_originals(session: &Session, snapshot: &Snapshot) -> bool {
    let mut changed = false;
    for file in &snapshot.files {
        let instrumented = read_generated_copy(&session.root, &file.path)
            .is_some_and(|copy| copy != file.source && names_atomis(&copy));
        if !instrumented {
            continue;
        }
        let copy = session.root.join("generated").join(&file.path);
        if beneath::write(&session.root, &copy, &file.source, None).await.is_err() {
            return false;
        }
        changed = true;
    }
    changed
}

/// For the tests of each language: a session whose `generated/` is made by
/// hand, for no known program breaks an instrumenter for good.
#[cfg(test)]
pub(crate) mod testing {
    use super::*;
    use crate::domain::session::SessionSettings;
    use crate::protocol::{Language, ProjectFile, Severity};
    use std::sync::Arc;

    pub struct Fixture {
        pub session: Arc<Session>,
        pub snapshot: Snapshot,
        pub settings: SessionSettings,
        pub cancel: CancellationToken,
    }

    impl Drop for Fixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.session.root);
        }
    }

    impl Fixture {
        /// `source` is what the user wrote in `path`, and `generated` what an
        /// instrumenter made of it.
        pub async fn new(language: Language, path: &str, source: &str, generated: &str) -> Fixture {
            let root = std::env::temp_dir().join(format!("atomis-fallback-{}", crate::util::random_hex(8)));
            std::fs::create_dir_all(root.join("src")).unwrap();
            std::fs::create_dir_all(root.join("generated")).unwrap();
            let root = root.canonicalize().unwrap();
            crate::languages::packs::scaffold(language, &root).await.expect("scaffold");
            let settings = SessionSettings { sandbox: false, ..SessionSettings::default() };
            let mut session = crate::domain::scheduler::tests::test_session_for(language, settings.clone(), root);
            // A compile server is kept for each.
            Arc::get_mut(&mut session).unwrap().id = format!("fallback-{}", crate::util::random_hex(8));
            let snapshot = Snapshot { version: 1, uri: String::new(), source: String::new(), files: Vec::new(), updated_at: 0 };
            let mut fixture = Fixture { session, snapshot, settings, cancel: CancellationToken::new() };
            fixture.write(path, source, generated);
            fixture
        }

        pub fn write(&mut self, path: &str, source: &str, generated: &str) {
            std::fs::write(self.session.root.join("src").join(path), source).unwrap();
            std::fs::write(self.session.root.join("generated").join(path), generated).unwrap();
            let file = ProjectFile { path: path.into(), uri: format!("file:///{path}"), source: source.into() };
            self.snapshot.source = source.into();
            self.snapshot.uri.clone_from(&file.uri);
            self.snapshot.files = vec![file];
        }

        /// What the program that was built writes, stdout and stderr.
        pub fn output(&self, program: &std::path::Path) -> String {
            let ran = std::process::Command::new(program).output().expect("the program runs");
            assert!(ran.status.success(), "{ran:?}");
            format!("{}{}", String::from_utf8_lossy(&ran.stdout), String::from_utf8_lossy(&ran.stderr))
        }
    }

    pub fn all(mut receiver: tokio::sync::mpsc::UnboundedReceiver<RunnerEvent>) -> Vec<RunnerEvent> {
        take(&mut receiver)
    }

    /// What the compiler said last.
    pub fn problems(events: &[RunnerEvent]) -> &[AppDiagnostic] {
        let last = events.iter().rev().find_map(|event| match event {
            RunnerEvent::Diagnostic { owner, diagnostics } if owner == "compiler" => Some(diagnostics.as_slice()),
            _ => None,
        });
        last.expect("it always says something")
    }

    /// What was written and which errors were told, in whatever pieces it came.
    pub fn told(events: &[RunnerEvent]) -> (String, String) {
        let written = events.iter().filter_map(|event| match event {
            RunnerEvent::Output { chunk, .. } => Some(chunk.as_str()),
            _ => None,
        });
        (written.collect(), format!("{:?}", problems(events)))
    }

    /// One plain line says it, and nothing of the build that failed.
    pub fn assert_ran_without_values(events: &[RunnerEvent]) {
        assert!(!problems(events).iter().any(|problem| problem.severity == Severity::Error), "{events:?}");
        let written: Vec<&str> = events
            .iter()
            .filter_map(|event| match event {
                RunnerEvent::Output { chunk, category: OutputCategory::Program, .. } => Some(chunk.as_str()),
                RunnerEvent::Output { .. } => panic!("{event:?}"),
                _ => None,
            })
            .collect();
        assert_eq!(written, [NOTICE]);
        assert!(events.iter().any(|event| matches!(event, RunnerEvent::Catalog(probes) if probes.is_empty())));
    }
}

#[cfg(test)]
mod tests {
    use super::testing::{all, assert_ran_without_values, Fixture};
    use super::*;
    use crate::languages::runtime::TerminalState;
    use crate::protocol::{Language, RunState, Severity};

    const SOURCE: &str = "one\ntwo\nthree\n";
    const GENERATED: &str = "one\ntwo; __atomis_probe(two)\nthree\n\nmod __atomis_runtime;\n";

    fn error(line: u32, message: &str) -> RunnerEvent {
        RunnerEvent::Diagnostic {
            owner: "compiler".into(),
            diagnostics: if message.is_empty() { Vec::new() } else { vec![AppDiagnostic {
                message: message.into(),
                path: Some("src/main.go".into()),
                severity: Severity::Error,
                line,
                column: 1,
                end_line: None,
                end_column: None,
                code: None,
                source: None,
            }] },
        }
    }

    fn messages(events: &[RunnerEvent]) -> Vec<Vec<&str>> {
        let told = events.iter().filter_map(|event| match event {
            RunnerEvent::Diagnostic { diagnostics, .. } => Some(diagnostics),
            _ => None,
        });
        told.map(|told| told.iter().map(|problem| problem.message.as_str()).collect()).collect()
    }

    /// How a build that is not one answers: fails with these events and
    /// errors as long as the instrumented text is there, and then with the
    /// others, or not at all. Gives the result, the events and the attempts.
    async fn builds(
        cancelled: bool,
        instrumented: Option<(u32, &str, &str)>,
        original: Option<(u32, &str, &str)>,
    ) -> (Result<RunResult, RunnerOutcome>, Vec<RunnerEvent>, u32) {
        let fixture = Fixture::new(Language::Go, "main.go", SOURCE, GENERATED).await;
        let (events, receiver) = tokio::sync::mpsc::unbounded_channel();
        if cancelled {
            fixture.cancel.cancel();
        }
        let copy = fixture.session.root.join("generated/main.go");
        let sent = &events;
        let attempts = std::cell::Cell::new(0);
        let metrics = RunResult { instrumentation_ms: 3.0, ..RunResult::default() };
        let built = build(&fixture.session, &fixture.snapshot, &fixture.cancel, &events, metrics, async |events: Events, mut metrics: RunResult| {
            attempts.set(attempts.get() + 1);
            metrics.compilation_ms = 10.0;
            let answer = if std::fs::read_to_string(&copy).unwrap() == SOURCE {
                // To see what was told before it.
                let _ = sent.send(RunnerEvent::State(RunState::Compiling));
                original
            } else {
                instrumented
            };
            let (line, message, errors) = answer.unwrap_or_default();
            let _ = events.send(error(line, message));
            if answer.is_none() {
                return Ok(((), metrics));
            }
            let _ = events.send(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: errors.into(),
                category: OutputCategory::Error,
                source_location: None,
            });
            metrics.exit_code = Some(1);
            metrics.reason = Some("compiler error".into());
            let outcome = RunnerOutcome { result: metrics, terminal_state: TerminalState::CompileError };
            Err(BuildFailed { outcome, errors: errors.into() })
        })
        .await;
        (built.map(|((), metrics)| metrics), all(receiver), attempts.get())
    }

    #[tokio::test]
    async fn a_program_that_builds_is_built_once() {
        let (built, events, attempts) = builds(false, None, None).await;
        assert_eq!(built.unwrap_or_else(|_| panic!("failed")).compilation_ms, 10.0);
        assert_eq!((messages(&events), events.len()), (vec![vec![]], 1));
        assert_eq!(attempts, 1);
    }

    #[tokio::test]
    async fn what_atomis_broke_is_built_as_the_user_wrote_it() {
        for (line, message, errors) in [
            // It is named in the message, or in what the compiler shows.
            (1, "no __atomis_probe", ""),
            (1, "wrong", "main.go:1: wrong\n  note: __atomis_probe is no constant"),
            // It is not, but the line is not the user's any more.
            (2, "undefined: j", "main.go:2: undefined: j"),
            // Past the end of what the user wrote.
            (5, "unexpected end", ""),
        ] {
            let (built, events, attempts) = builds(false, Some((line, message, errors)), None).await;
            let metrics = built.unwrap_or_else(|_| panic!("{message}"));
            assert_ran_without_values(&events);
            // Not told when it is sure, and taken back when it was not.
            let told = messages(&events);
            assert_eq!(told, if message.contains("__atomis") { vec![vec![]] } else { vec![vec![message], vec![]] });
            assert_eq!(attempts, 2);
            assert_eq!((metrics.instrumentation_ms, metrics.compilation_ms), (3.0, 20.0));
            assert_eq!((metrics.exit_code, metrics.reason), (None, None), "nothing of the first is left");
        }
    }

    #[tokio::test]
    async fn an_error_of_the_user_is_shown_as_ever() {
        // On a line that nobody touched: no second build.
        let (built, events, attempts) = builds(false, Some((1, "theirs", "main.go:1: theirs")), None).await;
        let outcome = built.expect_err("fails");
        assert_eq!((attempts, outcome.result.compilation_ms), (1, 10.0));
        assert_eq!((messages(&events), events.len()), (vec![vec!["theirs"]], 2));
        // On one with a probe: the original does not build either, and what
        // it says of the program is not shown twice.
        let (built, events, attempts) =
            builds(false, Some((2, "theirs", "main.go:2: theirs")), Some((2, "again", "main.go:2: again"))).await;
        let outcome = built.expect_err("fails");
        assert_eq!((attempts, outcome.result.compilation_ms), (2, 20.0));
        assert_eq!(outcome.result.reason.as_deref(), Some("compiler error"));
        assert_eq!((messages(&events), events.len()), (vec![vec!["theirs"]], 3));
        assert!(
            matches!(events[..], [RunnerEvent::Diagnostic { .. }, RunnerEvent::State(_), RunnerEvent::Output { .. }]),
            "it waited for the second build: {events:?}"
        );
        // With one of Atomis beside it: the original has only theirs.
        let (built, events, attempts) =
            builds(false, Some((2, "no __atomis_probe", "main.go:2")), Some((2, "theirs", "main.go:2: theirs"))).await;
        assert_eq!((built.expect_err("fails").result.compilation_ms, attempts), (20.0, 2));
        assert_eq!(messages(&events), [["theirs"]]);
    }

    #[tokio::test]
    async fn a_run_that_was_stopped_is_not_built_again() {
        let (built, _, attempts) = builds(true, Some((2, "wrong", "__atomis_probe")), None).await;
        assert!(built.is_err());
        assert_eq!(attempts, 1);
    }
}
