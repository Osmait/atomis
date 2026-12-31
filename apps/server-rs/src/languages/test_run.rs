//! The test phase of the languages whose tests run in a runner of ours
//! (Zig and Python): results on fd 3, and what each test writes to stderr
//! between two marks in stderr itself.
//!
//! All the tests are in one process, so one that panics or exits takes the
//! ones after it along. The runner is then started again after that test:
//! each test runs, or says why it did not.

use std::collections::{BTreeMap, HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use tokio_util::sync::CancellationToken;

use crate::domain::session::{Session, SessionSettings};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};
use crate::languages::common::{how_it_ended, report_limit_remainder, report_not_run, report_timed_out_remainder};
use crate::languages::ndjson::{RawTestEvent, RawTestStatus, TestReader};
use crate::languages::runtime::{Events, RunnerEvent};
use crate::protocol::{OutputCategory, RunState, Stream, TestCase, TestStatus};

/// The numbers of the tests are their places in the list of the runner. From
/// here on they are of results that are not a test (a `tearDownClass` of
/// Python that failed), which say nothing of where the run is.
const NOT_A_TEST: u32 = 1 << 30;

pub struct TestRun<'a> {
    pub session: &'a Session,
    pub settings: &'a SessionSettings,
    pub catalog: &'a [TestCase],
    pub command: String,
    /// `--start N` goes after them when the runner is started again.
    pub args: Vec<String>,
    pub env: Vec<(String, String)>,
    /// The entry of the catalog that a name of the runner is.
    pub matching: for<'c> fn(&'c [TestCase], &str) -> Option<&'c TestCase>,
    /// Which part of a long message stays: `truncate_chars`, or `tail_chars`
    /// where the error is the last line.
    pub shorten: fn(&str, usize) -> String,
}

/// What each test wrote to stderr, cut by the marks of the runner:
/// `\x1eATOMIS_TEST:start:3\x1f` and `\x1eATOMIS_TEST:end:3\x1f`.
#[derive(Default)]
struct TestStderr {
    /// The begin of a mark whose end has not been read.
    unread: String,
    current: Option<u32>,
    texts: HashMap<u32, String>,
    ended: HashSet<u32>,
    /// What was written while no test ran.
    outside: String,
}

const MARK: &str = "\x1eATOMIS_TEST:";
/// `start:` and a number are never longer.
const MARK_LEN: usize = 48;

impl TestStderr {
    fn push(&mut self, chunk: &str) {
        let mut text = std::mem::take(&mut self.unread);
        text.push_str(chunk);
        let mut rest = text.as_str();
        while let Some(at) = rest.find('\x1e') {
            self.say(&rest[..at]);
            rest = &rest[at..];
            let shared = rest.len().min(MARK.len());
            let ours = rest.as_bytes()[..shared] == MARK.as_bytes()[..shared];
            match rest.find('\x1f') {
                Some(end) if ours && end < MARK_LEN => {
                    self.mark(&rest[MARK.len()..end]);
                    rest = &rest[end + 1..];
                }
                None if ours && rest.len() < MARK_LEN => {
                    self.unread = rest.to_string();
                    return;
                }
                _ => {
                    self.say("\x1e");
                    rest = &rest[1..];
                }
            }
        }
        self.say(rest);
    }

    fn say(&mut self, text: &str) {
        match self.current {
            Some(index) => self.texts.entry(index).or_default().push_str(text),
            None => self.outside.push_str(text),
        }
    }

    fn mark(&mut self, mark: &str) {
        self.current = None;
        match mark.split_once(':').map(|(what, index)| (what, index.parse())) {
            Some(("start", Ok(index))) => self.current = Some(index),
            Some(("end", Ok(index))) => _ = self.ended.insert(index),
            _ => {}
        }
    }

    fn text_of(&mut self, index: u32) -> Option<String> {
        let text = self.texts.remove(&index)?;
        let text = text.trim();
        (!text.is_empty()).then(|| text.to_string())
    }
}

struct Outcome {
    index: u32,
    name: String,
    status: TestStatus,
    duration_ms: f64,
    error: Option<String>,
}

/// One process of the runner.
#[derive(Default)]
struct Process {
    /// The tests that began and gave no result.
    started: BTreeMap<u32, String>,
    /// The place of the first test that this process did not begin.
    next: u32,
    /// Results in their order: a failure waits until all that its test
    /// wrote has been read, and the ones after it wait with it.
    waiting: VecDeque<Outcome>,
    stderr: TestStderr,
    /// The runner went through its whole list.
    finished: bool,
}

/// All the processes of one run.
struct Report<'a> {
    catalog: &'a [TestCase],
    matching: for<'c> fn(&'c [TestCase], &str) -> Option<&'c TestCase>,
    shorten: fn(&str, usize) -> String,
    events: Events,
    reported: HashSet<String>,
    /// Passed, failed, skipped and leaked.
    counts: (u32, u32, u32, u32),
}

impl Report<'_> {
    fn send(&mut self, name: String, status: TestStatus, duration_ms: f64, message: Option<String>) {
        let of_file: Vec<TestCase> = self.catalog.iter().filter(|test| test.path.strip_prefix("src/") == Some(&name)).cloned().collect();
        if !of_file.is_empty() {
            // A file that could not be read: none of its tests ran.
            let why = format!("not run: this file could not be imported\n{}", message.unwrap_or_default());
            self.counts.1 += report_not_run(&of_file, &mut self.reported, &self.events, status, why.trim_end());
            return;
        }
        let matched = (self.matching)(self.catalog, &name);
        if let Some(matched) = matched {
            self.reported.insert(matched.test_id.clone());
        }
        match status {
            TestStatus::Passed => self.counts.0 += 1,
            TestStatus::Failed | TestStatus::TimedOut => self.counts.1 += 1,
            TestStatus::Skipped => self.counts.2 += 1,
            TestStatus::Leaked => self.counts.3 += 1,
        }
        let _ = self.events.send(RunnerEvent::TestResult {
            test_id: matched.map(|m| m.test_id.clone()),
            name: matched.map_or(name, |m| m.name.clone()),
            status,
            duration_ms,
            message,
        });
    }

    fn settle(&mut self, process: &mut Process, all_is_read: bool) {
        while let Some(first) = process.waiting.front() {
            let failing = matches!(first.status, TestStatus::Failed | TestStatus::Leaked);
            if failing && !all_is_read && !process.stderr.ended.contains(&first.index) {
                return;
            }
            let Some(outcome) = process.waiting.pop_front() else { return };
            let text = process.stderr.text_of(outcome.index);
            let message = failing.then(|| text.map(|text| (self.shorten)(&text, 1200)).or(outcome.error)).flatten();
            self.send(outcome.name, outcome.status, outcome.duration_ms, message);
        }
    }

    fn event(&mut self, process: &mut Process, event: RawTestEvent) {
        match event {
            RawTestEvent::TestStart { index, name } => {
                process.started.insert(index, name);
                if index < NOT_A_TEST {
                    process.next = index + 1;
                }
            }
            RawTestEvent::TestResult { index, name, status, duration_ns, error } => {
                process.started.remove(&index);
                process.waiting.push_back(Outcome {
                    index,
                    name,
                    status: match status {
                        RawTestStatus::Passed => TestStatus::Passed,
                        RawTestStatus::Failed => TestStatus::Failed,
                        RawTestStatus::Skipped => TestStatus::Skipped,
                        RawTestStatus::Leaked => TestStatus::Leaked,
                    },
                    duration_ms: duration_ns / 1_000_000.0,
                    error,
                });
                self.settle(process, false);
            }
            RawTestEvent::TestSummary { .. } => process.finished = true,
        }
    }

    fn output(&self, chunk: String) {
        let _ = self.events.send(RunnerEvent::Output {
            stream: Stream::Stderr,
            chunk,
            category: OutputCategory::Error,
            source_location: None,
        });
    }
}

pub async fn run(run: TestRun<'_>, cancel: &CancellationToken, events: &Events) {
    if run.catalog.is_empty() || cancel.is_cancelled() {
        return;
    }
    let _ = events.send(RunnerEvent::State(RunState::Testing));
    let mut report = Report {
        catalog: run.catalog,
        matching: run.matching,
        shorten: run.shorten,
        events: events.clone(),
        reported: HashSet::new(),
        counts: (0, 0, 0, 0),
    };
    // One limit of time for all the processes: a test that ends each of them
    // must not make the run longer than one that hangs.
    let deadline = Instant::now() + Duration::from_millis(ProcessLimits::for_test_runner(run.settings.timeout_ms).timeout_ms);
    let mut duration_ms = 0.0;
    let mut start = 0;
    loop {
        let mut args = run.args.clone();
        if start > 0 {
            args.extend(["--start".to_string(), start.to_string()]);
        }
        let left = deadline.saturating_duration_since(Instant::now());
        let shared = Arc::new(Mutex::new((&mut report, Process { next: start, ..Process::default() })));
        let (execution, read_error) = {
            let reader_shared = Arc::clone(&shared);
            let mut reader = TestReader::new(Box::new(move |event| {
                let mut shared = reader_shared.lock().expect("test run");
                let (report, process) = &mut *shared;
                report.event(process, event);
            }));
            let stderr_shared = Arc::clone(&shared);
            let read = &mut reader;
            let execution = supervisor::run(
                &run.command,
                &args,
                RunOptions {
                    cwd: run.session.root.join("src"),
                    limits: ProcessLimits {
                        timeout_ms: u64::try_from(left.as_millis()).unwrap_or(u64::MAX).max(1),
                        ..ProcessLimits::for_test_runner(run.settings.timeout_ms)
                    },
                    cancel: cancel.clone(),
                    probe_fd: true,
                    env: run.env.clone(),
                    sandbox: run.session.program_sandbox(run.settings),
                    callbacks: StreamCallbacks {
                        stdout: None,
                        stderr: Some(Box::new(move |chunk: &str| {
                            let mut shared = stderr_shared.lock().expect("test run");
                            let (report, process) = &mut *shared;
                            process.stderr.push(chunk);
                            report.settle(process, false);
                        })),
                        probe: Some(Box::new(move |chunk: &[u8]| read.push(chunk))),
                        probe_capped: None,
                        quiet: None,
                    },
                },
            )
            .await;
            reader.end();
            (execution, reader.error.take())
        };
        duration_ms += execution.duration_ms;
        if execution.cancelled || cancel.is_cancelled() {
            return;
        }
        let Some(shared) = Arc::into_inner(shared) else { return };
        let (_, mut process) = shared.into_inner().expect("test run");
        report.settle(&mut process, true);
        for (index, name) in std::mem::take(&mut process.started) {
            let text = process.stderr.text_of(index);
            if execution.timed_out {
                report.send(name, TestStatus::TimedOut, 0.0, text.map(|text| (run.shorten)(&text, 1200)));
                continue;
            }
            let ended = format!("the process ended while this test ran ({})", how_it_ended(&execution));
            let message = text.map_or_else(|| ended.clone(), |text| format!("{}\n{ended}", (run.shorten)(&text, 1200)));
            report.send(name, TestStatus::Failed, 0.0, Some(message));
        }
        if let Some(message) = &read_error {
            report.output(format!("test channel error: {message}\n"));
        }
        if execution.timed_out {
            report.counts.1 += report_timed_out_remainder(run.catalog, &mut report.reported, events);
        }
        if let Some(limit) = execution.limit {
            report.counts.1 += report_limit_remainder(limit, run.catalog, &mut report.reported, events);
        }
        if execution.timed_out || execution.limit.is_some() {
            break;
        }
        if process.finished {
            // The search for tests reads the text and the compiler does not
            // take all of it (a test in a struct that nobody uses).
            report.counts.2 += report_not_run(
                run.catalog,
                &mut report.reported,
                events,
                TestStatus::Skipped,
                "not run: this test is not one of those that were built",
            );
            break;
        }
        let outside = std::mem::take(&mut process.stderr.outside);
        if !outside.trim().is_empty() {
            report.output(outside);
        }
        if read_error.is_some() || process.next == start || Instant::now() >= deadline {
            report.counts.1 += report_not_run(
                run.catalog,
                &mut report.reported,
                events,
                TestStatus::Failed,
                &format!("not run: the process of the tests ended before this test ({})", how_it_ended(&execution)),
            );
            break;
        }
        start = process.next;
    }
    let (passed, failed, skipped, leaked) = report.counts;
    let _ = events.send(RunnerEvent::TestSummary { passed, failed, skipped, leaked, duration_ms });
}

#[cfg(test)]
mod tests {
    use super::TestStderr;

    #[test]
    fn stderr_is_cut_by_test_wherever_the_chunks_end() {
        let whole = "before\x1eATOMIS_TEST:start:0\x1fone \x1e not a mark\x1f\x1eATOMIS_TEST:end:0\x1f\x1eATOMIS_TEST:start:12\x1f\x1eATOMIS_TEST:end:12\x1f\x1eATOMIS_TEST:start:13\x1flast \u{1f600}\n";
        for size in 1..whole.len() {
            let mut stderr = TestStderr::default();
            let mut chunk = String::new();
            for c in whole.chars() {
                chunk.push(c);
                if chunk.len() >= size {
                    stderr.push(&std::mem::take(&mut chunk));
                }
            }
            stderr.push(&chunk);
            assert_eq!(stderr.outside, "before", "chunks of {size}");
            assert_eq!(stderr.text_of(0).as_deref(), Some("one \x1e not a mark\x1f"), "chunks of {size}");
            assert_eq!(stderr.text_of(12), None);
            assert_eq!(stderr.text_of(13).as_deref(), Some("last \u{1f600}"), "chunks of {size}");
            assert!(stderr.ended.contains(&0) && stderr.ended.contains(&12) && !stderr.ended.contains(&13));
        }
    }
}
