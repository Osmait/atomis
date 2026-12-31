//! Runtime output marker parsing mirrored from
//! apps/server/src/compiler/RuntimeOutputParser.ts: strips
//! `\x1eATOMIS_LOG:…\x1f` markers and annotates the preceding text with the
//! marker's source location; stderr gets panic/error heuristics.
//!
//! Known limit, by design: the markers travel IN-BAND on the program's own
//! stdout/stderr (and probe/test NDJSON on an inherited fd 3), so the
//! program can print a well-formed marker — or write NDJSON to fd 3 — and
//! forge inline values or test results. This is unpreventable in-process:
//! the code that could forge a "passed" could as easily make the test pass.
//! It only matters where someone reads results they did not write, i.e.
//! shared workspaces — treat a collaborator's code as code, not as proof.


use std::collections::HashMap;
use std::sync::LazyLock;

use regex::Regex;

use crate::protocol::{LogSourceLocation, LoopInfo, OutputCategory, Stream};

pub type OutputEmit<'a> =
    Box<dyn FnMut(Stream, &str, OutputCategory, Option<LogSourceLocation>) + Send + 'a>;

pub struct MarkerParser<'a> {
    stream: Stream,
    detect_errors: bool,
    file_ids: HashMap<u32, String>,
    emit: OutputEmit<'a>,
    buffer: String,
    error_block: ErrorBlock,
    log_counts: HashMap<String, u32>,
}

const MARKER_START: char = '\u{1e}';
const MARKER_END: char = '\u{1f}';
const MARKER_PREFIX: &str = crate::util::MARK_PREFIX;
/// A real marker is well under this; a \x1e followed by this much text with
/// no \x1f is program output that happens to contain a control character,
/// not a marker forever in transit. The largest real one is Zig's loop
/// marker: a value of up to 4 KiB plus its header (~4.3 KiB); Python's and
/// TS's 512-character values are at most 2 KiB of UTF-8. (The cap only
/// decides anything once a pending marker spans a line break — the line
/// holdback keeps the rest — but it must not be smaller than a marker.)
const MAX_PENDING_MARKER: usize = crate::util::MAX_MARK;

/// Plain lines that come together are sent one by one up to this many, for
/// each is a row of the output. More are a flood, and go as one: a client
/// keeps 500 rows, and 512 KiB of short lines were 87,000 messages.
const MAX_LINES_APART: usize = 100;

/// Whether stderr is in the middle of an error report, whose every line is
/// shown as an error and none as the output of a source line.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum ErrorBlock {
    /// Ordinary output.
    None,
    /// A crash report (a panic, a failed assertion). Its stack dump has no
    /// shape worth parsing, so it lasts until the stream goes quiet: a
    /// report is written in one burst, and a thread's panic does not end
    /// the process — what it prints a while later is ordinary output again.
    Crash,
    /// A Python traceback's frames, up to the exception line: everything
    /// indented under `Traceback (most recent call last):`.
    TracebackFrames,
    /// Past a traceback's exception line, which ends it unless a chained
    /// exception (`During handling of the above exception…`) follows. A
    /// server that logs a handled exception and goes on serving used to
    /// show every later line of the run as an error.
    TracebackEnd,
}

/// Where the streamable prefix of the buffer ends: everything before the
/// most recent complete line. See the note in [`MarkerParser::push`].
fn line_holdback(buffer: &str) -> usize {
    let Some(last) = buffer.rfind('\n') else { return 0 };
    match buffer[..last].rfind('\n') {
        Some(previous) => previous + 1,
        None => 0,
    }
}

struct ParsedMarker {
    start: usize,
    end: usize,
    file_id: u32,
    line: u32,
    column: u32,
    loop_info: Option<LoopInfo>,
}

fn find_marker(buffer: &str) -> Option<ParsedMarker> {
    let mut search_from = 0;
    while let Some(offset) = buffer[search_from..].find(MARKER_PREFIX) {
        let start = search_from + offset;
        let body_start = start + MARKER_PREFIX.len();
        let end_offset = buffer[body_start..].find(MARKER_END)?;
        let body = &buffer[body_start..body_start + end_offset];
        let end = body_start + end_offset + MARKER_END.len_utf8();
        if let Some(parsed) = parse_body(body, start, end) {
            return Some(parsed);
        }
        search_from = start + MARKER_PREFIX.len();
    }
    None
}

fn parse_body(body: &str, start: usize, end: usize) -> Option<ParsedMarker> {
    // fid:line:col[:loop_line:loop_col:variable:value]
    let mut rest = body;
    let take_number = |rest: &mut &str| -> Option<u32> {
        let digits: String = rest.chars().take_while(|c| c.is_ascii_digit()).collect();
        if digits.is_empty() {
            return None;
        }
        *rest = &rest[digits.len()..];
        digits.parse().ok()
    };
    let file_id = take_number(&mut rest)?;
    rest = rest.strip_prefix(':')?;
    let line = take_number(&mut rest)?;
    rest = rest.strip_prefix(':')?;
    let column = take_number(&mut rest)?;
    let mut loop_info = None;
    if let Some(mut tail) = rest.strip_prefix(':') {
        let loop_line = take_number(&mut tail)?;
        tail = tail.strip_prefix(':')?;
        let loop_column = take_number(&mut tail)?;
        tail = tail.strip_prefix(':')?;
        // The name runs to the next `:` (no identifier has one, the value
        // may): `año`, `$el` and `r#type` are names too, and reading only
        // ASCII word characters rejected the whole frame and showed it raw.
        let (variable, value) = tail.split_once(':')?;
        if variable.is_empty() || variable.chars().any(|c| c.is_whitespace() || c.is_control()) {
            return None;
        }
        loop_info = Some(LoopInfo {
            line: loop_line,
            column: loop_column,
            variable: variable.to_string(),
            value: value.to_string(),
        });
    } else if !rest.is_empty() {
        return None;
    }
    Some(ParsedMarker {
        start,
        end,
        file_id,
        line,
        column,
        loop_info,
    })
}

/// A line that starts a crash report: a Rust or Go panic, a Python
/// traceback, a failed assertion. One case-insensitive regex instead of a
/// lowercased copy of every stderr line and a hand-copied matcher: the
/// matcher it replaces also took `thread 12panic:` for a panic.
fn is_panic_line(line: &str) -> bool {
    static PANIC: LazyLock<Regex> = LazyLock::new(|| {
        Regex::new(r"(?i)panicked at|traceback \(most recent call last\)|assertion .*failed|(?:^|\s)panic:")
            .expect("static")
    });
    PANIC.is_match(line)
}

/// `error:` at the start of the line or after whitespace, in any case.
fn line_has_error(line: &str) -> bool {
    static ERROR: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?i)(?:^|\s)error:").expect("static"));
    ERROR.is_match(line)
}

impl<'a> MarkerParser<'a> {
    pub fn new(
        stream: Stream,
        detect_errors: bool,
        file_ids: HashMap<u32, String>,
        emit: OutputEmit<'a>,
    ) -> Self {
        MarkerParser {
            stream,
            detect_errors,
            file_ids,
            emit,
            buffer: String::new(),
            error_block: ErrorBlock::None,
            log_counts: HashMap::new(),
        }
    }

    fn emit_text(&mut self, text: &str, location: Option<&LogSourceLocation>) {
        // A line with a place says what that place wrote, and an error is
        // told from what is around it: only the others can go together.
        let flood = location.is_none() && text.bytes().filter(|byte| *byte == b'\n').count() > MAX_LINES_APART;
        let mut plain = String::new();
        // Split into lines keeping trailing newlines: /[^\n]*\n|[^\n]+/g
        let mut rest = text;
        while !rest.is_empty() {
            let line = match rest.find('\n') {
                Some(index) => {
                    let (line, tail) = rest.split_at(index + 1);
                    rest = tail;
                    line
                }
                None => {
                    let line = rest;
                    rest = "";
                    line
                }
            };
            let in_block = self.detect_errors && self.advance_error_block(line);
            let line_is_error = self.detect_errors && (in_block || line_has_error(line));
            if flood && !line_is_error {
                plain.push_str(line);
                continue;
            }
            self.emit_plain(&mut plain);
            let source = if in_block { None } else { location.cloned() };
            (self.emit)(
                self.stream,
                line,
                if line_is_error {
                    OutputCategory::Error
                } else {
                    OutputCategory::Program
                },
                source,
            );
        }
        self.emit_plain(&mut plain);
    }

    fn emit_plain(&mut self, plain: &mut String) {
        if !plain.is_empty() {
            (self.emit)(self.stream, plain, OutputCategory::Program, None);
            plain.clear();
        }
    }

    /// Moves the error-report state past `line`; whether the line is part
    /// of a report.
    fn advance_error_block(&mut self, line: &str) -> bool {
        let text = line.trim_end_matches(['\n', '\r']);
        // A crash report runs to the quiet, whatever it quotes: a panic
        // message holding a traceback header must not end it at the next
        // unindented line.
        if self.error_block == ErrorBlock::Crash {
            return true;
        }
        if text.to_lowercase().contains("traceback (most recent call last)") {
            self.error_block = ErrorBlock::TracebackFrames;
            return true;
        }
        match self.error_block {
            ErrorBlock::Crash => unreachable!("handled above"),
            ErrorBlock::TracebackFrames => {
                // Frames and their source lines are indented; the first line
                // that is not is the exception itself, the block's last.
                if !text.is_empty() && !text.starts_with(char::is_whitespace) {
                    self.error_block = ErrorBlock::TracebackEnd;
                }
                return true;
            }
            ErrorBlock::TracebackEnd => {
                if text.trim().is_empty()
                    || text.starts_with("During handling of the above exception")
                    || text.starts_with("The above exception was the direct cause")
                {
                    return true;
                }
                self.error_block = ErrorBlock::None;
            }
            ErrorBlock::None => {}
        }
        if is_panic_line(line) {
            self.error_block = ErrorBlock::Crash;
            return true;
        }
        false
    }

    pub fn push(&mut self, chunk: &str) {
        self.buffer.push_str(chunk);
        // Worked through by offset and drained once at the end: draining
        // per marker moved the rest of the buffer each time, and a chunk of
        // short instrumented lines carries hundreds of markers.
        let buffer = std::mem::take(&mut self.buffer);
        let mut consumed = 0;
        while let Some(marker) = find_marker(&buffer[consumed..]) {
            let path = self.file_ids.get(&marker.file_id).cloned();
            let count_key = format!(
                "{}:{}:{}",
                path.as_deref().unwrap_or("unknown"),
                marker.line,
                marker.column
            );
            let execution_index = self.log_counts.get(&count_key).copied().unwrap_or(0) + 1;
            self.log_counts.insert(count_key, execution_index);
            let location = LogSourceLocation {
                path,
                line: marker.line,
                column: marker.column,
                execution_index,
                loop_info: marker.loop_info,
            };
            self.emit_text(&buffer[consumed..consumed + marker.start], Some(&location));
            consumed += marker.end;
        }
        // What stays buffered, and why: a marker annotates the text just
        // before it, and instrumented output writes the two adjacently, so
        // the freshest line may still be waiting for its marker in the next
        // chunk — hold the partial line, the most recent complete line, and
        // any half-arrived marker. Everything older streams out NOW: output
        // with no markers at all (a raw progress loop, a subprocess) used
        // to sit here until the process died, looking hung the whole way.
        let rest = &buffer[consumed..];
        let marker_hold = match rest.rfind(MARKER_START) {
            Some(index)
                if !rest[index..].contains(MARKER_END)
                    && rest.len() - index <= MAX_PENDING_MARKER =>
            {
                index
            }
            _ => rest.len(),
        };
        let hold_from = line_holdback(rest).min(marker_hold);
        if hold_from > 0 {
            self.emit_text(&rest[..hold_from], None);
        }
        self.buffer = buffer;
        self.buffer.drain(..consumed + hold_from);
    }

    /// Emits what is held back for a marker that may still arrive — except
    /// a marker already half-arrived, which would show as garbage. For when
    /// the program has gone quiet: a prompt with no newline (`input("Name?
    /// ")`) is held until the next line otherwise, which is after it was
    /// answered. A marker arriving later then annotates nothing.
    ///
    /// Quiet also ends an error report: one is written in a single burst,
    /// and what a still-running program prints after a pause is its own.
    pub fn release(&mut self) {
        let hold = match self.buffer.rfind(MARKER_START) {
            Some(index) if !self.buffer[index..].contains(MARKER_END) => index,
            _ => self.buffer.len(),
        };
        if hold > 0 {
            let ready: String = self.buffer.drain(..hold).collect();
            self.emit_text(&ready, None);
        }
        self.error_block = ErrorBlock::None;
    }

    pub fn flush(&mut self) {
        let rest = std::mem::take(&mut self.buffer);
        self.emit_text(&rest, None);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::{Arc, Mutex};

    type Emitted = (String, OutputCategory, Option<LogSourceLocation>);

    #[test]
    fn crash_and_error_lines_match_their_documented_patterns() {
        for line in [
            "thread 'main' panicked at src/main.rs:2:5:",
            "panic: runtime error: index out of range [5] with length 3",
            "goroutine 1 [running]: panic: boom",
            "thread 12 panic: boom",
            "Traceback (most recent call last):",
            "ASSERTION `x > 0' FAILED",
            "assertion failed: left == right",
        ] {
            assert!(is_panic_line(line), "{line}");
        }
        for line in ["thread 12panic: boom", "nopanic: here", "no crash at all", "assertion holds"] {
            assert!(!is_panic_line(line), "{line}");
        }
        for line in ["error: expected ';'", "main.zig:1:1: error: bad", "ERROR: x", "\terror: tab"] {
            assert!(line_has_error(line), "{line}");
        }
        for line in ["myerror: no", "errors: none", "no problem"] {
            assert!(!line_has_error(line), "{line}");
        }
    }

    fn collect(chunks: &[&str], detect_errors: bool) -> Vec<Emitted> {
        let sink: Arc<Mutex<Vec<Emitted>>> = Arc::new(Mutex::new(Vec::new()));
        let out = Arc::clone(&sink);
        let mut file_ids = HashMap::new();
        file_ids.insert(1, "src/main.zig".to_string());
        let mut parser = MarkerParser::new(
            Stream::Stderr,
            detect_errors,
            file_ids,
            Box::new(move |_, chunk, category, location| {
                out.lock()
                    .expect("sink")
                    .push((chunk.to_string(), category, location));
            }),
        );
        for chunk in chunks {
            parser.push(chunk);
        }
        parser.flush();
        drop(parser);
        Arc::try_unwrap(sink).expect("sink").into_inner().expect("sink")
    }

    #[test]
    fn a_flood_of_plain_lines_goes_together_and_nothing_else_does() {
        let lines = |count: usize| (0..count).map(|n| format!("{n}\n")).collect::<String>();
        // A few are a row each, as ever.
        assert_eq!(collect(&[&lines(50)], true).len(), 50);

        let text = format!("{}main.c:1:1: error: bad\n{}", lines(3000), lines(2000));
        let found = collect(&[&text], true);
        assert_eq!(found.iter().map(|(chunk, ..)| chunk.as_str()).collect::<String>(), text);
        let errors: Vec<_> = found.iter().filter(|(_, category, _)| *category == OutputCategory::Error).collect();
        assert_eq!(errors.len(), 1);
        assert_eq!(errors[0].0, "main.c:1:1: error: bad\n");
        assert!(found.len() <= 5, "{}", found.len());

        // What a place wrote stays apart, however much it is.
        let marked = format!("{}\u{1e}ATOMIS_LOG:1:4:9\u{1f}", lines(300));
        let found = collect(&[&marked], false);
        assert_eq!(found.iter().filter(|(_, _, place)| place.is_some()).count(), 300);
        // And so do the lines of a crash.
        let crash = format!("thread 'main' panicked at src/main.rs:2:5:\n{}", lines(300));
        assert_eq!(collect(&[&crash], true).len(), 301);
    }

    #[test]
    fn release_shows_a_waiting_prompt_but_keeps_a_half_arrived_marker() {
        let sink: Arc<Mutex<Vec<String>>> = Arc::new(Mutex::new(Vec::new()));
        let out = Arc::clone(&sink);
        let mut parser = MarkerParser::new(
            Stream::Stdout,
            false,
            HashMap::new(),
            Box::new(move |_, chunk, _, _| out.lock().expect("sink").push(chunk.to_string())),
        );
        // A prompt with no newline is held: a marker could still follow it.
        parser.push("Name? ");
        assert!(sink.lock().unwrap().is_empty());
        parser.release();
        assert_eq!(sink.lock().unwrap().concat(), "Name? ");
        // A marker cut in half stays held: released, it would print garbage.
        parser.push("ok\n\u{1e}ATOMIS_LOG:1:4");
        parser.release();
        assert_eq!(sink.lock().unwrap().concat(), "Name? ok\n");
    }

    #[test]
    fn markers_annotate_preceding_text_and_count_executions() {
        let lines = collect(
            &["hola\n\u{1e}ATOMIS_LOG:1:4:9\u{1f}", "otra\n\u{1e}ATOMIS_LOG:1:4:9\u{1f}"],
            false,
        );
        assert_eq!(lines.len(), 2);
        let first = lines[0].2.as_ref().expect("location");
        assert_eq!((first.line, first.column, first.execution_index), (4, 9, 1));
        let second = lines[1].2.as_ref().expect("location");
        assert_eq!(second.execution_index, 2);
    }

    #[test]
    fn loop_markers_carry_variable_and_value() {
        let lines = collect(&["iter 1\n\u{1e}ATOMIS_LOG:1:3:5:2:5:i:1\u{1f}"], false);
        let info = lines[0].2.as_ref().and_then(|l| l.loop_info.as_ref()).expect("loop");
        assert_eq!((info.line, info.column, info.variable.as_str(), info.value.as_str()), (2, 5, "i", "1"));
    }

    #[test]
    fn panics_turn_sticky_error() {
        let lines = collect(&["thread 1 panic: boom\nsiguiente\n"], true);
        assert!(lines.iter().all(|(_, category, _)| *category == OutputCategory::Error));
    }

    #[test]
    fn markerless_output_streams_before_the_process_ends() {
        // A raw progress loop must not look hung until exit: only the most
        // recent line may wait (its marker could still be in flight).
        let sink: Arc<Mutex<Vec<Emitted>>> = Arc::new(Mutex::new(Vec::new()));
        let out = Arc::clone(&sink);
        let mut parser = MarkerParser::new(
            Stream::Stdout,
            false,
            HashMap::new(),
            Box::new(move |_, chunk, category, location| {
                out.lock().expect("sink").push((chunk.to_string(), category, location));
            }),
        );
        parser.push("progress 1\nprogress 2\nprogress 3\n");
        let streamed = sink.lock().expect("sink").len();
        assert!(
            streamed >= 2,
            "older lines must stream before flush, streamed {streamed}"
        );
        parser.flush();
        assert_eq!(sink.lock().expect("sink").len(), 3);
    }

    #[test]
    fn a_marker_split_between_chunks_still_annotates_its_line() {
        let lines = collect(&["hola\n\u{1e}ATOMIS", "_LOG:1:4:9\u{1f}"], false);
        assert_eq!(lines.len(), 1);
        let location = lines[0].2.as_ref().expect("the split marker must land");
        assert_eq!((location.line, location.column), (4, 9));
    }

    #[test]
    fn a_stray_control_character_is_not_a_marker_in_transit() {
        // \x1e in program output with no terminator: after the pending cap
        // it must stream as ordinary text instead of buffering forever.
        let noise = format!("\u{1e}{}\n", "x".repeat(MAX_PENDING_MARKER + 1000));
        let lines = collect(&[noise.as_str()], false);
        assert!(!lines.is_empty());
        assert!(lines.iter().all(|(_, _, location)| location.is_none()));
    }

    #[test]
    fn a_handled_traceback_ends_at_its_exception_line() {
        // A FastAPI server logs a handled exception and keeps serving: the
        // lines after the traceback are ordinary logs again.
        let text = "ERROR:    Exception in ASGI application\n\
                    Traceback (most recent call last):\n  File \"app.py\", line 3, in f\n    raise KeyError('x')\n\
                    KeyError: 'x'\n\
                    \n\
                    During handling of the above exception, another exception occurred:\n\
                    \n\
                    Traceback (most recent call last):\n  File \"app.py\", line 5, in g\n    raise ValueError('y')\n\
                    ValueError: y\n\
                    INFO:     127.0.0.1:5000 - \"GET / HTTP/1.1\" 500\n\
                    hola\n\u{1e}ATOMIS_LOG:1:7:5\u{1f}";
        let lines = collect(&[text], true);
        let by_text = |needle: &str| lines.iter().find(|(line, _, _)| line.contains(needle)).expect(needle);
        for needle in ["Exception in ASGI", "line 3", "KeyError: 'x'", "During handling", "line 5", "ValueError: y"] {
            assert_eq!(by_text(needle).1, OutputCategory::Error, "{needle}");
        }
        assert_eq!(by_text("INFO:").1, OutputCategory::Program);
        let hola = by_text("hola");
        assert_eq!(hola.1, OutputCategory::Program);
        assert_eq!(hola.2.as_ref().map(|l| l.line), Some(7), "annotated again");
    }

    #[test]
    fn a_crash_report_lasts_until_the_stream_goes_quiet() {
        // A Rust thread's panic does not end the process: its report is
        // one burst, and what the program prints after a pause is its own.
        let sink: Arc<Mutex<Vec<Emitted>>> = Arc::new(Mutex::new(Vec::new()));
        let out = Arc::clone(&sink);
        let mut parser = MarkerParser::new(
            Stream::Stderr,
            true,
            HashMap::new(),
            Box::new(move |_, chunk, category, location| {
                out.lock().expect("sink").push((chunk.to_string(), category, location));
            }),
        );
        parser.push("thread 'worker' panicked at src/main.rs:3:5:\nboom\nnote: run with `RUST_BACKTRACE=1`\n");
        parser.release();
        parser.push("still serving\n");
        parser.flush();
        let lines = sink.lock().expect("sink").clone();
        assert!(lines[..3].iter().all(|(_, category, _)| *category == OutputCategory::Error), "{lines:?}");
        assert_eq!((lines[3].0.as_str(), lines[3].1), ("still serving\n", OutputCategory::Program));
    }

    #[test]
    fn loop_variables_may_be_any_identifier() {
        for name in ["año", "$el", "r#type", "日本"] {
            let marker = format!("x\n\u{1e}ATOMIS_LOG:1:3:5:2:1:{name}:2020\u{1f}");
            let lines = collect(&[marker.as_str()], false);
            assert_eq!(lines.len(), 1, "{name}: {lines:?}");
            let info = lines[0].2.as_ref().and_then(|l| l.loop_info.as_ref()).expect(name);
            assert_eq!((info.variable.as_str(), info.value.as_str()), (name, "2020"));
        }
        // The value may hold colons; the name never does.
        let lines = collect(&["x\n\u{1e}ATOMIS_LOG:1:3:5:2:1:t:12:30:00\u{1f}"], false);
        let info = lines[0].2.as_ref().and_then(|l| l.loop_info.as_ref()).expect("loop");
        assert_eq!((info.variable.as_str(), info.value.as_str()), ("t", "12:30:00"));
    }

    #[test]
    fn a_zig_sized_loop_marker_split_late_is_still_a_marker() {
        // Zig's loop marker carries up to 4 KiB of value plus its header;
        // line breaks inside it are what let the line holdback release a
        // pending marker, so the cap is the only thing keeping it whole.
        let value = format!("{}\n\n{}", "7".repeat(2048), "7".repeat(2046));
        let marker = format!("row\n\u{1e}ATOMIS_LOG:1:3:5:2:1:i:{value}\u{1f}");
        let split = marker.len() - 10;
        let lines = collect(&[&marker[..split], &marker[split..]], false);
        assert!(
            lines.iter().all(|(line, _, _)| !line.contains("ATOMIS_LOG")),
            "half a marker streamed out as text"
        );
    }

    #[test]
    fn a_panic_quoting_a_traceback_header_stays_a_crash() {
        let lines = collect(
            &["thread 'main' panicked at src/main.rs:2:5:\nTraceback (most recent call last):\nExit\nmore of the dump\n"],
            true,
        );
        assert!(lines.iter().all(|(_, category, _)| *category == OutputCategory::Error), "{lines:?}");
    }
}
