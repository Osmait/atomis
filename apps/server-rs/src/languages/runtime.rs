//! What every language's runner has in common: the event surface they
//! emit on, the outcome they return, and the generated-mirror maintenance
//! around a run. The runners themselves live one per language folder.



use std::collections::HashMap;
use std::path::Path;

use tokio::sync::mpsc::UnboundedSender;
use tokio_util::sync::CancellationToken;

use crate::languages::ndjson::RawProbeEvent;
use crate::protocol::{
    AppDiagnostic, Language, LogSourceLocation, OutputCategory, ProbeDescriptor, RunResult,
    RunState, Stream, TestCase, TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};

#[derive(Debug)]
pub enum RunnerEvent {
    State(RunState),
    Catalog(Vec<ProbeDescriptor>),
    TestCatalog(Vec<TestCase>),
    TestResult {
        test_id: Option<String>,
        name: String,
        status: TestStatus,
        duration_ms: f64,
        message: Option<String>,
    },
    TestSummary {
        passed: u32,
        failed: u32,
        skipped: u32,
        leaked: u32,
        duration_ms: f64,
    },
    Output {
        stream: Stream,
        chunk: String,
        category: OutputCategory,
        source_location: Option<LogSourceLocation>,
    },
    Diagnostic {
        owner: String,
        diagnostics: Vec<AppDiagnostic>,
    },
    Probe {
        raw: RawProbeEvent,
        path: Option<String>,
        count: u32,
    },
}

/// Unbounded, and need not be bounded: its one reader, the scheduler's
/// forwarder, moves each event on to the connection's outbox at once and
/// never waits on the socket. The outbox is where a slow socket's backlog
/// is bounded (`domain::outbox`).
pub type Events = UnboundedSender<RunnerEvent>;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TerminalState {
    Succeeded,
    CompileError,
    RuntimeError,
    TimedOut,
    Cancelled,
}

impl TerminalState {
    pub fn as_run_state(self) -> RunState {
        match self {
            TerminalState::Succeeded => RunState::Succeeded,
            TerminalState::CompileError => RunState::CompileError,
            TerminalState::RuntimeError => RunState::RuntimeError,
            TerminalState::TimedOut => RunState::TimedOut,
            TerminalState::Cancelled => RunState::Cancelled,
        }
    }
}

pub struct RunnerOutcome {
    pub result: RunResult,
    pub terminal_state: TerminalState,
}

pub const RUNTIME_FILES: [&str; 7] = [
    "runzig_runtime.zig",
    "atomis_runtime.rs",
    "atomis_runtime.go",
    "__atomis_runtime.mjs",
    "sitecustomize.py",
    "atomis_runtime.h",
    "atomis_runtime.hpp",
];

/// Clears the generated mirror while preserving every language runtime that
/// is present, so alternating runs in the same multilingual workspace never
/// destroy each other's support files.
///
/// The runtimes are never removed, not even briefly: this used to read them,
/// delete the directory and write them back, and a superseded run still
/// finishing beside the new one could read after the other's delete — both
/// then rebuilt the directory without them, and every later run of the
/// session failed on a missing runtime until the page was reloaded.
pub async fn reset_generated(root: &Path) -> std::io::Result<()> {
    let generated = root.join("generated");
    // A `generated` the program swapped for a link would have this loop
    // empty whatever the link names.
    crate::exec::beneath::create_dir_all(root, &generated).await?;
    let mut entries = tokio::fs::read_dir(&generated).await?;
    while let Some(entry) = entries.next_entry().await? {
        if RUNTIME_FILES.iter().any(|name| entry.file_name() == *name) {
            continue;
        }
        let path = entry.path();
        // Already gone means a concurrent reset got there first.
        let _ = if entry.file_type().await?.is_dir() {
            tokio::fs::remove_dir_all(&path).await
        } else {
            tokio::fs::remove_file(&path).await
        };
    }
    Ok(())
}

/// Shared instrumenter JSON response (identical across every language CLI).
#[derive(Debug, serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct InstrumentationOutput {
    pub protocol_version: u8,
    pub document_version: u64,
    #[serde(default)]
    pub generated_path: Option<String>,
    #[serde(default)]
    #[expect(dead_code, reason = "part of the instrumenter output; the runners know where they asked for the map")]
    pub source_map_path: Option<String>,
    pub probes: Vec<ProbeDescriptor>,
    #[serde(default)]
    pub parse_diagnostics: Vec<ParseDiagnostic>,
}

#[derive(Debug, serde::Deserialize)]
pub struct ParseDiagnostic {
    pub message: String,
    #[serde(default)]
    #[expect(dead_code, reason = "the instrumenters report it; a parse failure is always shown as an error")]
    pub severity: Option<String>,
    #[serde(default)]
    pub line: Option<u32>,
    #[serde(default)]
    pub column: Option<u32>,
}

pub fn cancelled_outcome(mut metrics: RunResult, reason: &str) -> RunnerOutcome {
    metrics.cancelled = true;
    metrics.reason = Some(reason.to_string());
    RunnerOutcome {
        result: metrics,
        terminal_state: TerminalState::Cancelled,
    }
}

/// Runs one language, through the pack that describes it. There is no
/// dispatch here on purpose: the language decides, and adding one does not
/// mean remembering to extend a `match` in this file.
pub async fn run_language(
    language: Language,
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: CancellationToken,
    events: Events,
) -> Option<RunnerOutcome> {
    let pack = crate::languages::packs::pack(language);
    Some((pack.execute)(session, snapshot, settings, cancel, events).await)
}

/// The notice a run gets, once, when its inline values were cut short:
/// more probe records than a run keeps (by count or by bytes). The program
/// itself ran on; this is not an error, and it is not the program's output.
/// Its own owner, which the client clears when the next run starts.
pub fn probes_truncated_notice() -> RunnerEvent {
    RunnerEvent::Diagnostic {
        owner: "probes".to_string(),
        diagnostics: vec![AppDiagnostic {
            message: "Inline values truncated: the program produced more probe values than a run keeps, so later values are not shown. The program itself ran on.".to_string(),
            path: None,
            severity: crate::protocol::Severity::Information,
            line: 1,
            column: 1,
            end_line: None,
            end_column: None,
            code: None,
            source: Some("probes".to_string()),
        }],
    }
}

/// Streaming probe forwarder shared by every runner: counts per probe id and
/// resolves the file path from the catalog.
pub struct ProbeForwarder {
    counts: HashMap<String, u32>,
    paths: HashMap<String, Option<String>>,
    events: Events,
}

impl ProbeForwarder {
    pub fn new(probes: &[ProbeDescriptor], events: Events) -> Self {
        ProbeForwarder {
            counts: HashMap::new(),
            paths: probes
                .iter()
                .map(|p| (p.probe_id.clone(), p.path.clone()))
                .collect(),
            events,
        }
    }

    pub fn forward(&mut self, raw: RawProbeEvent) {
        // A runtime that throttles says how many hits the value stands for;
        // one that does not sends every hit, and records are hits.
        let count = match raw.hits {
            Some(hits) => u32::try_from(hits).unwrap_or(u32::MAX),
            // Saturating: a stream that mixes both kinds can start from
            // `u32::MAX` (a clamped `hits`).
            None => self.counts.get(&raw.probe_id).copied().unwrap_or(0).saturating_add(1),
        };
        self.counts.insert(raw.probe_id.clone(), count);
        let path = self.paths.get(&raw.probe_id).cloned().flatten();
        let _ = self.events.send(RunnerEvent::Probe { raw, path, count });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn raw(hits: Option<u64>) -> RawProbeEvent {
        serde_json::from_value(serde_json::json!({
            "protocolVersion": 1, "kind": "probe_value", "probeId": "p", "name": "x",
            "line": 1, "column": 1, "typeName": "int", "preview": "1",
            "truncated": false, "sequence": 0, "hits": hits,
        }))
        .expect("raw probe")
    }

    #[test]
    fn the_count_is_the_runtimes_hits_when_it_sends_them() {
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        let mut forwarder = ProbeForwarder::new(&[], events);
        // An older runtime: one record per hit.
        forwarder.forward(raw(None));
        forwarder.forward(raw(None));
        // A throttled one: the last value stands for 500 hits.
        forwarder.forward(raw(Some(500)));
        let counts: Vec<u32> = std::iter::from_fn(|| match received.try_recv() {
            Ok(RunnerEvent::Probe { count, .. }) => Some(count),
            _ => None,
        })
        .collect();
        assert_eq!(counts, [1, 2, 500]);
    }

    #[test]
    fn a_count_at_its_limit_stays_there() {
        let (events, mut received) = tokio::sync::mpsc::unbounded_channel();
        let mut forwarder = ProbeForwarder::new(&[], events);
        // Clamped to u32::MAX, then a record without `hits`: it used to
        // overflow (a panic in a debug build, 0 in release).
        forwarder.forward(raw(Some(u64::MAX)));
        forwarder.forward(raw(None));
        let counts: Vec<u32> = std::iter::from_fn(|| match received.try_recv() {
            Ok(RunnerEvent::Probe { count, .. }) => Some(count),
            _ => None,
        })
        .collect();
        assert_eq!(counts, [u32::MAX, u32::MAX]);
    }

    /// Four resets at once, two hundred times: the delete-and-restore
    /// version lost the runtime within a few dozen rounds.
    #[tokio::test(flavor = "multi_thread", worker_threads = 4)]
    async fn concurrent_resets_never_lose_a_runtime() {
        let root = std::env::temp_dir().join(format!("atomis-reset-{}", crate::util::random_hex(8)));
        let generated = root.join("generated");
        tokio::fs::create_dir_all(generated.join("nested")).await.unwrap();
        tokio::fs::write(generated.join("__atomis_runtime.mjs"), "runtime").await.unwrap();
        tokio::fs::write(generated.join("main.ts"), "old").await.unwrap();
        tokio::fs::write(generated.join("nested/util.ts"), "old").await.unwrap();
        for _ in 0..200 {
            let resets: Vec<_> = (0..4)
                .map(|_| {
                    let root = root.clone();
                    tokio::spawn(async move { reset_generated(&root).await })
                })
                .collect();
            for reset in resets {
                reset.await.unwrap().unwrap();
            }
            assert_eq!(
                tokio::fs::read_to_string(generated.join("__atomis_runtime.mjs")).await.unwrap(),
                "runtime"
            );
        }
        assert!(!generated.join("main.ts").exists());
        assert!(!generated.join("nested").exists());
        let _ = tokio::fs::remove_dir_all(&root).await;
    }
}
