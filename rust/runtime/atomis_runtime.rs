//! Atomis session runtime for Rust: reports probe values as NDJSON on fd 3
//! and stderr source markers for instrumented log statements, mirroring the
//! Zig `runzig_runtime.zig` protocol. Injected as a module at the end of the
//! generated entry file; never part of the visible sources.
#![allow(dead_code)]

use std::fs::File;
use std::io::Write;
use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};
use std::sync::{Mutex, OnceLock};
use std::time::{Duration, Instant};

const MAX_PREVIEW: usize = 512;

static SEQUENCE: AtomicU64 = AtomicU64::new(0);
static LOCK: Mutex<()> = Mutex::new(());

/// A probe in a hot loop must not send every hit: that was a record (a
/// write, server work) per iteration, and the server cut the run off. Each
/// probe sends its first hits as they happen; past those it keeps only its
/// latest value (formatted, so bounded), sent at most every FLUSH_INTERVAL
/// while the program hits probes and once more when `main` returns or
/// unwinds (the instrumenter puts a `FlushGuard` there), so the editor ends
/// on the last value with the true hit count. MAX_RECORDS bounds what a
/// run sends while it runs (a program with very many probes); the final
/// flush is one per probe. `process::exit`, an abort or a signal lose what
/// is still waiting.
const MAX_HITS_PER_PROBE: u64 = 100;
const MAX_RECORDS: u32 = 10_000;
const FLUSH_INTERVAL: Duration = Duration::from_millis(100);
static RECORDS: AtomicU32 = AtomicU32::new(0);
/// Every site with a value waiting or sent late, so a flush finds them.
static SITES: Mutex<Vec<&'static Site>> = Mutex::new(Vec::new());
static START: OnceLock<Instant> = OnceLock::new();
/// Nanoseconds since START at which the next periodic flush is due.
static NEXT_FLUSH: AtomicU64 = AtomicU64::new(0);

/// One probe site: a static in its `atomis_probe!` expansion, so there is
/// no lookup by id. A static inside a generic function is still one item,
/// shared by every instantiation, like the site.
pub struct Site {
    hits: AtomicU64,
    listed: AtomicBool,
    pending: Mutex<Waiting>,
    /// The highest hit written to fd 3, moved only under LOCK: a record
    /// is checked against it where it is written, so a site's records
    /// leave in hit order. Taking a hit in order is not enough — two
    /// flushes, or a first hit still formatting, write in any order.
    written: AtomicU64,
}

/// A site's latest hit not yet sent, with its number: its value and its
/// count are one snapshot. `sent` is the highest number sent, so a late
/// snapshot of an older hit is never sent after a newer one.
struct Waiting {
    hit: Option<(u64, Hit)>,
    sent: u64,
}

pub struct Hit {
    pub probe_id: &'static str,
    pub name: &'static str,
    pub line: u32,
    pub column: u32,
    pub preview: String,
    /// With its whole path: made short when it is sent, and most hits of a
    /// loop never are.
    pub type_name: &'static str,
    pub size: usize,
    pub align: usize,
}

impl Site {
    #[allow(clippy::new_without_default)]
    pub const fn new() -> Self {
        Site {
            hits: AtomicU64::new(0),
            listed: AtomicBool::new(false),
            pending: Mutex::new(Waiting { hit: None, sent: 0 }),
            written: AtomicU64::new(0),
        }
    }

    /// Sends the hit now while the probe is in its first hits, else keeps
    /// it as the site's latest.
    pub fn record(&'static self, hit: Hit) {
        let hits = self.hits.fetch_add(1, Ordering::Relaxed) + 1;
        if hits <= MAX_HITS_PER_PROBE
            && RECORDS.load(Ordering::Relaxed) < MAX_RECORDS
            && RECORDS.fetch_add(1, Ordering::Relaxed) < MAX_RECORDS
        {
            emit_probe(self, hit, hits);
            return;
        }
        if let Ok(mut waiting) = self.pending.lock() {
            // (No `Option::is_none_or`: the user's toolchain may predate it.)
            let newer = hits > waiting.sent
                && match &waiting.hit {
                    Some((number, _)) => *number < hits,
                    None => true,
                };
            if newer {
                waiting.hit = Some((hits, hit));
            }
        }
        if !self.listed.swap(true, Ordering::Relaxed) {
            if let Ok(mut sites) = SITES.lock() {
                sites.push(self);
            }
        }
        let now = START.get_or_init(Instant::now).elapsed().as_nanos() as u64;
        let due = NEXT_FLUSH.load(Ordering::Relaxed);
        // One thread wins each tick; the others go on.
        if now >= due
            && NEXT_FLUSH
                .compare_exchange(due, now + FLUSH_INTERVAL.as_nanos() as u64, Ordering::Relaxed, Ordering::Relaxed)
                .is_ok()
        {
            flush(false);
        }
    }
}

/// Sends the latest value of every site that has one waiting: within the
/// run's budget while the program runs, all of them at the end.
fn flush(final_flush: bool) {
    let sites = match SITES.lock() {
        Ok(sites) => sites.clone(),
        Err(_) => return,
    };
    for site in sites {
        if !final_flush && RECORDS.fetch_add(1, Ordering::Relaxed) >= MAX_RECORDS {
            return;
        }
        let hit = site.pending.lock().ok().and_then(|mut waiting| {
            let (number, hit) = waiting.hit.take()?;
            waiting.sent = number;
            Some((number, hit))
        });
        match hit {
            Some((number, hit)) => emit_probe(site, hit, number),
            None if !final_flush => {
                RECORDS.fetch_sub(1, Ordering::Relaxed);
            }
            None => {}
        }
    }
}

/// Put at the top of `main` by the instrumenter: dropped last, when main
/// returns or unwinds, it sends what the probes still hold.
pub struct FlushGuard;

impl Drop for FlushGuard {
    fn drop(&mut self) {
        flush(true);
    }
}

/// No `unsafe` anywhere in here: this module becomes part of the user's
/// crate, and `#![forbid(unsafe_code)]` there would refuse it. The probe
/// descriptor is reopened by path (/dev/fd works on Linux and macOS alike)
/// instead of adopted from its number.
fn write_fd(fd: i32, bytes: &[u8]) {
    static PROBES: OnceLock<Option<Mutex<File>>> = OnceLock::new();
    match fd {
        1 => {
            let mut out = std::io::stdout().lock();
            let _ = out.write_all(bytes);
            let _ = out.flush();
        }
        2 => {
            let _ = std::io::stderr().lock().write_all(bytes);
        }
        _ => {
            let file = PROBES.get_or_init(|| {
                std::fs::OpenOptions::new()
                    .append(true)
                    .open("/dev/fd/3")
                    .ok()
                    .map(Mutex::new)
            });
            if let Some(file) = file {
                if let Ok(mut file) = file.lock() {
                    let _ = file.write_all(bytes);
                    let _ = file.flush();
                }
            }
        }
    }
}

fn push_json_escaped(out: &mut String, value: &str) {
    for ch in value.chars() {
        match ch {
            '"' => out.push_str("\\\""),
            '\\' => out.push_str("\\\\"),
            '\n' => out.push_str("\\n"),
            '\r' => out.push_str("\\r"),
            '\t' => out.push_str("\\t"),
            c if (c as u32) < 0x20 => out.push_str(&format!("\\u{:04x}", c as u32)),
            c => out.push(c),
        }
    }
}

fn short_type(name: &str) -> String {
    let mut out = String::new();
    let mut segment = String::new();
    for ch in name.chars() {
        if ch.is_alphanumeric() || ch == '_' || ch == ':' {
            segment.push(ch);
        } else {
            out.push_str(segment.rsplit("::").next().unwrap_or(&segment));
            segment.clear();
            out.push(ch);
        }
    }
    out.push_str(segment.rsplit("::").next().unwrap_or(&segment));
    out
}

fn truncate_preview(preview: String) -> (String, bool) {
    if preview.len() <= MAX_PREVIEW {
        return (preview, false);
    }
    let mut end = MAX_PREVIEW;
    while !preview.is_char_boundary(end) {
        end -= 1;
    }
    (format!("{}…", &preview[..end]), true)
}

pub struct Wrap<T>(pub T);

pub trait DebugProbe {
    fn atomis_preview(&self) -> (String, &'static str);
}
pub trait FallbackProbe {
    fn atomis_preview(&self) -> (String, &'static str);
}

/// Collects formatted text up to a bound, then refuses the rest: `{:?}` of
/// a ten-million-element Vec used to build ~100 MB to keep 512 bytes of it,
/// and in a loop that was quadratic. A little more than the preview, so the
/// cut is still seen (and marked) by `truncate_preview`.
struct Bounded(String);

impl std::fmt::Write for Bounded {
    fn write_str(&mut self, text: &str) -> std::fmt::Result {
        let room = (MAX_PREVIEW + 4).saturating_sub(self.0.len());
        if text.len() <= room {
            self.0.push_str(text);
            return Ok(());
        }
        let mut end = room;
        while !text.is_char_boundary(end) {
            end -= 1;
        }
        self.0.push_str(&text[..end]);
        Err(std::fmt::Error)
    }
}

fn bounded_debug<T: std::fmt::Debug + ?Sized>(value: &T) -> String {
    use std::fmt::Write as _;
    let mut out = Bounded(String::new());
    // An error here is our own refusal; what was kept is the preview.
    let _ = write!(out, "{value:?}");
    out.0
}

impl<T: std::fmt::Debug> DebugProbe for Wrap<&T> {
    fn atomis_preview(&self) -> (String, &'static str) {
        (bounded_debug(self.0), std::any::type_name::<T>())
    }
}
impl<T> FallbackProbe for &Wrap<&T> {
    fn atomis_preview(&self) -> (String, &'static str) {
        let name = std::any::type_name::<T>();
        (format!("<no Debug: {}>", short_type(name)), name)
    }
}

fn emit_probe(site: &Site, hit: Hit, hits: u64) {
    let (preview, truncated) = truncate_preview(hit.preview);
    let mut record = String::with_capacity(preview.len() + 200);
    record.push_str("{\"protocolVersion\":1,\"kind\":\"probe_value\",\"probeId\":\"");
    push_json_escaped(&mut record, hit.probe_id);
    record.push_str("\",\"name\":\"");
    push_json_escaped(&mut record, hit.name);
    record.push_str(&format!("\",\"line\":{},\"column\":{},\"typeName\":\"", hit.line, hit.column));
    push_json_escaped(&mut record, &short_type(hit.type_name));
    record.push_str("\",\"preview\":\"");
    push_json_escaped(&mut record, &preview);
    let guard = LOCK.lock();
    // An older hit than one already written comes too late: the editor
    // shows the last record of a probe, which must be its newest.
    if site.written.load(Ordering::Relaxed) >= hits {
        return;
    }
    site.written.store(hits, Ordering::Relaxed);
    // Numbered under the write lock, so records leave in sequence order.
    let sequence = SEQUENCE.fetch_add(1, Ordering::Relaxed);
    record.push_str(&format!(
        "\",\"sizeBytes\":{},\"alignBytes\":{},\"truncated\":{truncated},\"hits\":{hits},\"sequence\":{sequence}}}\n",
        hit.size, hit.align,
    ));
    write_fd(3, record.as_bytes());
    drop(guard);
}

pub fn emit_log(fd: i32, file_id: u32, line: u32, column: u32) {
    let marker = format!("\u{1e}ATOMIS_LOG:{file_id}:{line}:{column}\u{1f}");
    // No LOCK here: stdout/stderr have their own, and holding ours while
    // waiting for theirs deadlocked against a thread that held stdout and
    // then reached a probe.
    write_fd(fd, marker.as_bytes());
}

fn log_marker(file_id: u32, line: u32, column: u32) -> String {
    format!("\u{1e}ATOMIS_LOG:{file_id}:{line}:{column}\u{1f}")
}

#[allow(clippy::too_many_arguments)]
fn loop_marker(
    file_id: u32,
    line: u32,
    column: u32,
    loop_line: u32,
    loop_column: u32,
    variable: &str,
    value_preview: String,
) -> String {
    let (preview, _) = truncate_preview(value_preview);
    // The marker travels in-band: a preview carrying the marker's own
    // delimiters (or a newline) would cut the frame short and leak the rest
    // of it as phantom program output.
    let preview = preview
        .replace('\u{1e}', "?")
        .replace('\u{1f}', "?")
        .replace('\n', "\\n");
    format!(
        "\u{1e}ATOMIS_LOG:{file_id}:{line}:{column}:{loop_line}:{loop_column}:{variable}:{preview}\u{1f}"
    )
}

/// An instrumented `print!`-family call: the text is formatted first (a
/// `Display` that prints runs before any lock is taken), then written with
/// its marker in one `write_fd`, under the stream's own lock. Printed
/// apart, another thread's line could land between a text and its marker.
pub fn emit_marked(fd: i32, marker: String, newline: bool, text: std::fmt::Arguments<'_>) {
    let mut bytes = std::fmt::format(text);
    if newline {
        bytes.push('\n');
    }
    bytes.push_str(&marker);
    write_marked(fd, bytes.as_bytes());
}

/// `write_fd` for a print's own text: a failed write panics the way
/// `println!` does ("failed printing to stdout: …") — the program asked
/// for that print, and quietly dropping it changed what it did. The flush
/// only hurries the marker along: `print!` never surfaced its errors.
fn write_marked(fd: i32, bytes: &[u8]) {
    if fd == 2 {
        if let Err(error) = std::io::stderr().lock().write_all(bytes) {
            panic!("failed printing to stderr: {error}");
        }
        return;
    }
    let mut out = std::io::stdout().lock();
    if let Err(error) = out.write_all(bytes) {
        drop(out);
        panic!("failed printing to stdout: {error}");
    }
    let _ = out.flush();
}

#[allow(clippy::too_many_arguments)]
pub fn emit_marked_loop(
    fd: i32,
    file_id: u32,
    line: u32,
    column: u32,
    loop_line: u32,
    loop_column: u32,
    variable: &str,
    value_preview: String,
    newline: bool,
    text: std::fmt::Arguments<'_>,
) {
    let marker = loop_marker(file_id, line, column, loop_line, loop_column, variable, value_preview);
    emit_marked(fd, marker, newline, text);
}

pub fn emit_marked_plain(fd: i32, file_id: u32, line: u32, column: u32, newline: bool, text: std::fmt::Arguments<'_>) {
    emit_marked(fd, log_marker(file_id, line, column), newline, text);
}

pub fn emit_log_loop(
    fd: i32,
    file_id: u32,
    line: u32,
    column: u32,
    loop_line: u32,
    loop_column: u32,
    variable: &str,
    value_preview: String,
) {
    let marker = loop_marker(file_id, line, column, loop_line, loop_column, variable, value_preview);
    write_fd(fd, marker.as_bytes());
}

#[macro_export]
macro_rules! atomis_probe {
    ($id:expr, $line:expr, $col:expr, $name:expr, $val:expr) => {{
        static __ATOMIS_SITE: $crate::__atomis_runtime::Site = $crate::__atomis_runtime::Site::new();
        #[allow(unused_imports)]
        use $crate::__atomis_runtime::{DebugProbe as _, FallbackProbe as _};
        let (preview, type_name) = (&$crate::__atomis_runtime::Wrap($val)).atomis_preview();
        __ATOMIS_SITE.record($crate::__atomis_runtime::Hit {
            probe_id: $id,
            name: $name,
            line: $line,
            column: $col,
            preview,
            type_name,
            size: ::std::mem::size_of_val($val),
            align: ::std::mem::align_of_val($val),
        });
    }};
}

#[macro_export]
macro_rules! atomis_log {
    ($fd:expr, $file:expr, $line:expr, $col:expr) => {
        $crate::__atomis_runtime::emit_log($fd, $file, $line, $col)
    };
}

#[macro_export]
macro_rules! atomis_log_loop {
    // `captured`: the preview was taken at the top of the loop body (see
    // atomis_loop_capture!), before any statement could move the variable —
    // referencing the variable itself here was a use-after-move whenever
    // the body consumed it before printing.
    ($fd:expr, $file:expr, $line:expr, $col:expr, $lline:expr, $lcol:expr, $var:expr, captured $val:expr) => {{
        $crate::__atomis_runtime::emit_log_loop(
            $fd,
            $file,
            $line,
            $col,
            $lline,
            $lcol,
            $var,
            ::std::clone::Clone::clone($val),
        );
    }};
    ($fd:expr, $file:expr, $line:expr, $col:expr, $lline:expr, $lcol:expr, $var:expr, $val:expr) => {{
        #[allow(unused_imports)]
        use $crate::__atomis_runtime::{DebugProbe as _, FallbackProbe as _};
        let (preview, _) = (&$crate::__atomis_runtime::Wrap($val)).atomis_preview();
        $crate::__atomis_runtime::emit_log_loop($fd, $file, $line, $col, $lline, $lcol, $var, preview);
    }};
}

/// An instrumented `print!`, `println!`, `eprint!` or `eprintln!`: see
/// `emit_marked`. `$newline` is whether it was a `…ln!`.
#[macro_export]
macro_rules! atomis_print {
    ($fd:expr, $newline:expr, $file:expr, $line:expr, $col:expr;) => {
        $crate::__atomis_runtime::emit_marked_plain($fd, $file, $line, $col, $newline, ::std::format_args!(""))
    };
    ($fd:expr, $newline:expr, $file:expr, $line:expr, $col:expr; $($arg:tt)+) => {
        $crate::__atomis_runtime::emit_marked_plain($fd, $file, $line, $col, $newline, ::std::format_args!($($arg)+))
    };
}

/// `atomis_print!` inside a loop: the marker carries the loop variable's
/// preview, captured at the top of the body (see `atomis_log_loop!`).
#[macro_export]
macro_rules! atomis_print_loop {
    ($fd:expr, $newline:expr, $file:expr, $line:expr, $col:expr, $lline:expr, $lcol:expr, $var:expr, captured $val:expr;) => {
        $crate::__atomis_runtime::emit_marked_loop(
            $fd, $file, $line, $col, $lline, $lcol, $var,
            ::std::clone::Clone::clone($val), $newline, ::std::format_args!(""),
        )
    };
    ($fd:expr, $newline:expr, $file:expr, $line:expr, $col:expr, $lline:expr, $lcol:expr, $var:expr, captured $val:expr; $($arg:tt)+) => {
        $crate::__atomis_runtime::emit_marked_loop(
            $fd, $file, $line, $col, $lline, $lcol, $var,
            ::std::clone::Clone::clone($val), $newline, ::std::format_args!($($arg)+),
        )
    };
}

/// Formats a probe-style preview of `$val` RIGHT NOW, yielding the String.
/// Spliced at the top of a loop body so later moves cannot invalidate it.
#[macro_export]
macro_rules! atomis_loop_capture {
    ($val:expr) => {{
        #[allow(unused_imports)]
        use $crate::__atomis_runtime::{DebugProbe as _, FallbackProbe as _};
        let (preview, _) = (&$crate::__atomis_runtime::Wrap($val)).atomis_preview();
        preview
    }};
}
