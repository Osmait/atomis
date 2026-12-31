//! Rust runner mirrored from RustCompilerRunner.ts: instrument, cargo build
//! (JSON diagnostics), execute, then run libtest with --test-threads=1 and
//! fold its stdout into per-test results.

use std::sync::OnceLock;
use std::time::Instant;

use regex::Regex;
use serde_json::Value;
use tokio_util::sync::CancellationToken;

use crate::languages::fallback::{self, BuildFailed};
use crate::languages::{packs, toml};
use crate::protocol::{
    AppDiagnostic, Language, OutputCategory, RunResult, RunState, Severity, Stream, TestCase,
    TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};

use crate::languages::common::{
    crash_location, editor_columns, ColumnUnit, classify_execution, compile_failure_reason, dedupe_diagnostics, execute_program, how_it_ended, instrument_files,
    report_limit_remainder, report_not_run, report_timed_out_remainder, tail_chars, truncate_chars, ExecuteConfig, InstrumentConfig,
};
use crate::languages::runtime::{cancelled_outcome, reset_generated, Events, RunnerEvent, RunnerOutcome, TerminalState};

const COMPILE_TIMEOUT_MS: u64 = 60_000;

fn cargo_env(root: &std::path::Path) -> Vec<(String, String)> {
    cargo_env_in(root, "target")
}

/// Whether a workspace's lock file names crates that come from a registry
/// or a git repository: ones the cargo cache must hold for an offline build.
fn locks_downloaded_crates(lock: &str) -> bool {
    lock.lines().any(|line| {
        let line = line.trim();
        line.starts_with("source = \"registry+") || line.starts_with("source = \"git+")
    })
}

/// Fills the workspace's own cargo cache once, for a workspace that has
/// dependencies its cache does not hold: one whose crates were fetched into
/// the global cargo home before each workspace kept its own. Builds run
/// offline, and only adding a dependency fetches, so without this such a
/// workspace would never build again.
///
/// Done is a stamp written after a fetch succeeded, never the directory:
/// an interrupted fetch (or the background test build) leaves it behind
/// half full. The stamp holds the lock file it was written for, so a lock
/// that changed since (a `cargo add` whose fetch failed) is checked again.
/// An offline fetch first settles a cache that is complete without
/// touching the network; only a failed one goes online, and only when the
/// session allows network — otherwise the Dependencies install step is the
/// way to fetch. A failure is left to the build, which reports the missing
/// crate, and is retried on the next run.
async fn restore_cargo_cache(session: &Session, settings: &SessionSettings, cancel: &CancellationToken) {
    let stamp = session.root.join(".cargo-home").join(".atomis-restored");
    let Ok(lock) = crate::exec::beneath::read(&session.root, &session.root.join("Cargo.lock")).await else {
        return;
    };
    if !locks_downloaded_crates(&String::from_utf8_lossy(&lock)) {
        return;
    }
    if crate::exec::beneath::read(&session.root, &stamp).await.is_ok_and(|stamped| stamped == lock) {
        return;
    }
    let args = vec!["fetch".to_string()];
    let fetch = |offline: bool| {
        let mut env = crate::languages::packs::toolchain_env(crate::protocol::Language::Rust, &session.root);
        env.push(("CARGO_NET_OFFLINE".into(), offline.to_string()));
        let sandbox = session.sandbox(settings);
        supervisor::run(
            "cargo",
            &args,
            RunOptions {
                cwd: session.root.clone(),
                limits: ProcessLimits::new(180_000, 512 * 1024, 512 * 1024),
                cancel: cancel.clone(),
                probe_fd: false,
                env,
                sandbox: if offline {
                    sandbox
                } else {
                    sandbox.map(|policy| std::sync::Arc::new(crate::exec::sandbox::with_fetch_network(&policy)))
                },
                callbacks: StreamCallbacks::default(),
            },
        )
    };
    let complete = fetch(true).await.exit_code == Some(0)
        || (settings.network && !cancel.is_cancelled() && fetch(false).await.exit_code == Some(0));
    if complete && !cancel.is_cancelled() {
        let _ = crate::exec::beneath::write(&session.root, &stamp, &lock, None).await;
    }
}

/// Cargo locks its target directory for the whole build, so two builds
/// meant to overlap need one each.
fn cargo_env_in(root: &std::path::Path, target: &str) -> Vec<(String, String)> {
    let mut env = crate::languages::packs::toolchain_env(crate::protocol::Language::Rust, root);
    env.extend([
        ("CARGO_NET_OFFLINE".into(), "true".into()),
        (
            "CARGO_TARGET_DIR".into(),
            root.join(target).to_string_lossy().into_owned(),
        ),
        ("CARGO_TERM_COLOR".into(), "never".into()),
    ]);
    env
}

/// The rustc invocation `cargo build --bin atomis-session` amounts to, for
/// a session cargo has nothing else to do for: no dependencies, no build
/// script. `None` sends the build through cargo.
///
/// Cargo was ~25 of ~75 ms of every warm build: resolving, fingerprinting
/// and then running this same rustc. One codegen unit, too: for a crate
/// this small, splitting it cost more than the parallelism returned.
fn direct_rustc_args(root: &std::path::Path, manifest: &str) -> Option<Vec<String>> {
    direct_args(root, manifest, DirectBuild::Program)
}

/// What `direct_args` builds: the instrumented program, or the visible
/// source's test harness (`cargo test --bin atomis-check --no-run`).
#[derive(Clone, Copy)]
enum DirectBuild {
    Program,
    Tests,
}

impl DirectBuild {
    /// Crate name, source, target directory and output, as cargo has them.
    fn layout(self) -> (&'static str, &'static str, &'static str, &'static str) {
        match self {
            DirectBuild::Program => ("atomis_session", "generated/main.rs", "target", "debug/atomis-session"),
            DirectBuild::Tests => ("atomis_check", "src/main.rs", "target-tests", "debug/atomis-check-test"),
        }
    }
}

/// The program that runs is a copy: `file!()`, `dbg!` and a panic say the
/// path of the file that the user has.
const REMAP: &str = "--remap-path-prefix=generated=src";

/// `cargo build` of the program, with the paths of the user's files.
fn cargo_build_args(manifest_path: String) -> Vec<String> {
    let beside_a_library = manifest_path != "Cargo.toml";
    let mut args: Vec<String> = if beside_a_library {
        // The library is a crate of its own, and only flags for all of them
        // get to it. `program_manifest` puts the manifest two folders down,
        // and cargo names the files from there.
        let flags = r#"build.rustflags=["--remap-path-prefix=../../generated=src"]"#;
        vec!["build".into(), "--config".into(), flags.into()]
    } else {
        vec!["rustc".into()]
    };
    args.extend([
        "--manifest-path".into(),
        manifest_path,
        "--bin".into(),
        "atomis-session".into(),
        "--message-format=json".into(),
        "--quiet".into(),
        "--offline".into(),
    ]);
    if !beside_a_library {
        // For this crate alone: no dependency is built again.
        args.extend(["--".into(), REMAP.into()]);
    }
    args
}

fn direct_args(root: &std::path::Path, manifest: &str, build: DirectBuild) -> Option<Vec<String>> {
    if root.join("build.rs").exists() || root.join("src/lib.rs").exists() {
        return None;
    }
    let edition = edition_for_rustc(manifest)?;
    let (crate_name, source, target_dir, output) = build.layout();
    let target = root.join(target_dir);
    let mut args: Vec<String> = vec![
        "--crate-name".into(),
        crate_name.into(),
        format!("--edition={edition}"),
        source.into(),
    ];
    if matches!(build, DirectBuild::Tests) {
        args.push("--test".into());
    } else {
        args.extend(["--crate-type".into(), "bin".into(), REMAP.into()]);
    }
    args.extend([
        "--error-format=json".into(),
        "--json=diagnostic-rendered-ansi".into(),
        "-C".into(),
        "embed-bitcode=no".into(),
        "-C".into(),
        "codegen-units=1".into(),
        "-C".into(),
        "strip=debuginfo".into(),
        "-C".into(),
        format!("incremental={}", target.join("direct-incremental").to_string_lossy()),
        "-o".into(),
        target.join(output).to_string_lossy().into_owned(),
    ]);
    Some(args)
}

/// The edition of a manifest that asks for nothing but rustc. None when it
/// has a dependency of any kind, or when what it says is not clear: cargo
/// knows what to do with it, or what is wrong.
fn edition_for_rustc(manifest: &str) -> Option<String> {
    let mut edition = "2021".to_string();
    let mut plain = true;
    let whole = toml::read(manifest, &mut |path, value| match (path, value) {
        ([package, key], toml::Value::Text(text)) if package == "package" && key == "edition" => {
            edition.clone_from(text);
        }
        // `edition.workspace = true`
        ([package, key, ..], _) if package == "package" && key == "edition" => plain = false,
        // Whatever is in a table of them: `[dependencies]`, one for tests,
        // for a build script or for one system.
        ([tables @ .., _], _) if tables.iter().any(|table| table.ends_with("dependencies")) => plain = false,
        _ => {}
    });
    (whole && plain).then_some(edition)
}

/// rustc's JSON diagnostics in the envelope cargo puts them in, so the
/// parser that reads cargo's output reads these unchanged.
fn as_cargo_messages(rustc_stderr: &str) -> String {
    rustc_stderr
        .lines()
        .filter(|line| line.trim_start().starts_with('{') && line.contains("\"$message_type\":\"diagnostic\""))
        .map(|line| format!("{{\"reason\":\"compiler-message\",\"message\":{line}}}\n"))
        .collect()
}

/// A background build that is killed with the run that started it: a run
/// that ends early (a compile error, a superseding edit) does not leave a
/// cargo building tests nobody will run.
struct TestBuild(tokio::task::JoinHandle<supervisor::ProcessResult>);

impl Drop for TestBuild {
    fn drop(&mut self) {
        self.0.abort();
    }
}

/// The `Cargo.toml` of the session, or nothing when it cannot be read.
async fn read_manifest(root: &std::path::Path) -> String {
    crate::exec::beneath::read_text(root, &root.join("Cargo.toml")).await.unwrap_or_default()
}

/// Starts `cargo test --no-run` for the visible source right away. It only
/// reads `src/` — the uninstrumented `atomis-check` binary — so it can
/// build while the program is instrumented, compiled and run, instead of
/// after: that wait was ~70 ms of every warm Rust run with tests.
fn start_test_build(
    session: &Session,
    settings: &SessionSettings,
    cancel: &CancellationToken,
) -> TestBuild {
    let root = session.root.clone();
    let sandbox = session.sandbox(settings);
    let cancel = cancel.clone();
    TestBuild(tokio::spawn(async move {
        // rustc --test directly when cargo has nothing else to do, like the
        // program's build; its result dressed as cargo's for run_tests.
        let manifest = read_manifest(&root).await;
        if let Some(args) = direct_args(&root, &manifest, DirectBuild::Tests) {
            let _ = tokio::fs::create_dir_all(root.join("target-tests/debug")).await;
            let mut build = supervisor::run(
                "rustc",
                &args,
                RunOptions {
                    cwd: root.clone(),
                    limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 512 * 1024, 8 * 1024 * 1024),
                    cancel: cancel.clone(),
                    probe_fd: false,
                    env: cargo_env_in(&root, "target-tests"),
                    sandbox: sandbox.clone(),
                    callbacks: StreamCallbacks::default(),
                },
            )
            .await;
            if build.exit_code.is_some() || build.cancelled || build.timed_out {
                build.stdout = as_cargo_messages(&build.stderr);
                if build.exit_code == Some(0) {
                    let executable = root.join("target-tests").join(DirectBuild::Tests.layout().3);
                    build.stdout.push_str(&format!(
                        "{}\n",
                        serde_json::json!({
                            "reason": "compiler-artifact",
                            "profile": { "test": true },
                            "target": { "name": "atomis-check" },
                            "executable": executable.to_string_lossy(),
                        })
                    ));
                }
                return build;
            }
        }
        let mut args = vec![
            "test".into(), "--bin".into(), "atomis-check".into(),
            "--no-run".into(), "--message-format=json".into(), "--quiet".into(), "--offline".into(),
        ];
        if root.join("src/lib.rs").exists() {
            args.push("--lib".into());
        }
        supervisor::run(
            "cargo",
            &args,
            RunOptions {
                cwd: root.clone(),
                limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 8 * 1024 * 1024, 512 * 1024),
                cancel,
                probe_fd: false,
                env: cargo_env_in(&root, "target-tests"),
                sandbox,
                callbacks: StreamCallbacks::default(),
            },
        )
        .await
    }))
}

// ── test discovery (RustTestDiscovery.ts) ──

struct RustTest {
    case: TestCase,
    /// libtest omits the crate root but includes file and inline modules.
    qualified: String,
}

fn discover_rust_tests(files: &[crate::protocol::ProjectFile]) -> Vec<RustTest> {
    use proc_macro2::{Delimiter, TokenStream, TokenTree};
    let mut tests = Vec::new();
    for file in files {
        let Some(stem) = file.path.strip_suffix(".rs") else { continue };
        if !file.source.contains("test") { continue; }
        let prefix = match stem {
            "main" | "lib" => String::new(),
            _ => format!("{}::", stem.strip_suffix("/mod").unwrap_or(stem).replace('/', "::")),
        };
        // Token groups keep braces in comments, strings and function bodies
        // from changing the enclosing module of the next test.
        let Ok(stream) = file.source.parse::<TokenStream>() else { continue };
        let mut modules = vec![(prefix, stream)];
        while let Some((prefix, stream)) = modules.pop() {
            let mut tokens = stream.into_iter();
            let mut test = false;
            while let Some(token) = tokens.next() {
                match token {
                    TokenTree::Punct(p) if p.as_char() == '#' => {
                        if let Some(TokenTree::Group(attr)) = tokens.next() {
                            test |= matches!(attr.stream().into_iter().take_while(|t| !matches!(t, TokenTree::Group(_))).last(),
                                Some(TokenTree::Ident(id)) if id == "test");
                        }
                    }
                    TokenTree::Ident(id) if id == "mod" => {
                        test = false;
                        if let (Some(TokenTree::Ident(name)), Some(TokenTree::Group(body))) = (tokens.next(), tokens.next()) {
                            if body.delimiter() == Delimiter::Brace {
                                modules.push((format!("{prefix}{name}::"), body.stream()));
                            }
                        }
                    }
                    TokenTree::Ident(id) if id == "fn" && std::mem::take(&mut test) => {
                        let Some(TokenTree::Ident(name)) = tokens.next() else { continue };
                        let start = id.span().start();
                        tests.push(RustTest {
                            qualified: format!("{prefix}{name}"),
                            case: TestCase {
                                test_id: format!("{}:{}", file.path, start.line),
                                path: format!("src/{}", file.path),
                                name: name.to_string(),
                                line: start.line as u32,
                                column: (start.column + 1) as u32,
                            },
                        });
                    }
                    _ => {}
                }
            }
        }
    }
    // No token or span escapes discovery. Release the per-thread source map
    // before a long-lived runtime worker parses the next snapshot.
    proc_macro2::extra::invalidate_current_thread_spans();
    tests.sort_by(|a, b| (&a.case.path, a.case.line, a.case.column).cmp(&(&b.case.path, b.case.line, b.case.column)));
    // Preserve path:line IDs except when multiple declarations share a line.
    for index in (1..tests.len()).rev() {
        if tests[index].case.test_id == tests[index - 1].case.test_id {
            let case = &mut tests[index].case;
            case.test_id.push_str(&format!(":{}", case.column));
        }
    }
    tests
}

fn match_rust_test_name<'a>(
    catalog: &'a [RustTest], runner_name: &str, library: bool, reported: &std::collections::HashSet<String>,
) -> Option<&'a TestCase> {
    let mut candidates = catalog.iter().filter(|test| {
        !reported.contains(&test.case.test_id) && test.case.path != if library { "src/main.rs" } else { "src/lib.rs" }
    });
    if let Some(exact) = candidates.clone().find(|t| t.qualified == runner_name) {
        return Some(&exact.case);
    }
    // A custom #[path] can give the file another module name. Only fall
    // back to the short name when it identifies exactly one row.
    let title = runner_name.rsplit("::").next()?;
    let mut matches = candidates.by_ref().filter(|t| t.case.name == title);
    let first = matches.next()?;
    matches.next().is_none().then_some(&first.case)
}

// ── cargo JSON diagnostics (CargoDiagnostics.ts) ──

fn cargo_project_path(file_name: &str) -> Option<String> {
    let normalized = file_name.replace('\\', "/");
    if let Some(rest) = normalized.strip_prefix("generated/") {
        return Some(format!("src/{rest}"));
    }
    if normalized.starts_with("src/") {
        return Some(normalized);
    }
    if let Some(index) = normalized.rfind("/generated/") {
        return Some(format!("src/{}", &normalized[index + "/generated/".len()..]));
    }
    if let Some(index) = normalized.rfind("/src/") {
        return Some(normalized[index + 1..].to_string());
    }
    None
}

pub fn parse_cargo_diagnostics(stdout: &str) -> Vec<AppDiagnostic> {
    static ABORTING: OnceLock<Regex> = OnceLock::new();
    let aborting = ABORTING
        .get_or_init(|| Regex::new(r"aborting due to \d+ previous error").expect("static"));
    let mut diagnostics = Vec::new();
    for line in stdout.split('\n') {
        if !line.trim_start().starts_with('{') {
            continue;
        }
        let Ok(parsed) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if parsed.get("reason").and_then(Value::as_str) != Some("compiler-message") {
            continue;
        }
        let Some(message) = parsed.get("message") else {
            continue;
        };
        let Some(text) = message.get("message").and_then(Value::as_str) else {
            continue;
        };
        let level = message.get("level").and_then(Value::as_str).unwrap_or("");
        let severity = if level == "error" || level.starts_with("error") {
            Severity::Error
        } else if level == "warning" {
            Severity::Warning
        } else {
            continue;
        };
        if aborting.is_match(text) {
            continue;
        }
        let spans = message.get("spans").and_then(Value::as_array);
        let primary = spans.and_then(|spans| {
            spans
                .iter()
                .find(|span| span.get("is_primary").and_then(Value::as_bool) == Some(true))
                .or_else(|| spans.first())
        });
        let Some(primary) = primary else { continue };
        let Some(file_name) = primary.get("file_name").and_then(Value::as_str) else {
            continue;
        };
        let Some(line_start) = primary.get("line_start").and_then(Value::as_u64) else {
            continue;
        };
        diagnostics.push(AppDiagnostic {
            message: text.to_string(),
            path: cargo_project_path(file_name),
            severity,
            line: line_start as u32,
            column: primary
                .get("column_start")
                .and_then(Value::as_u64)
                .unwrap_or(1) as u32,
            end_line: primary
                .get("line_end")
                .and_then(Value::as_u64)
                .map(|v| v as u32),
            end_column: primary
                .get("column_end")
                .and_then(Value::as_u64)
                .map(|v| v as u32),
            code: message
                .get("code")
                .and_then(|c| c.get("code"))
                .filter(|c| c.is_string())
                .cloned(),
            source: Some("rustc".to_string()),
        });
    }
    dedupe_diagnostics(diagnostics)
}

// ── libtest output (RustTestOutput.ts) ──

/// Reads the harness's output as it comes, and gives each test its status
/// and how long it took. The harness writes `test name ... `, runs the test
/// and then writes the status: what the test itself writes around the
/// harness (a child process does) is between the two.
#[derive(Default)]
struct LibtestReader {
    whole: String,
    /// The bytes of `whole` that have been read.
    read: usize,
    /// Real result lines all precede the first failure-detail block; a block
    /// REPLAYS captured stdout, and a test that printed such a line itself
    /// must not mint phantom results.
    in_failure_details: bool,
    /// The test that has no status yet, and what its last line says.
    open: Option<(String, String)>,
    tests: Vec<LibtestResult>,
    previous_ms: f64,
}

#[derive(Debug, Clone, PartialEq)]
struct LibtestResult {
    name: String,
    status: TestStatus,
    duration_ms: f64,
    message: Option<String>,
}

fn libtest_status(rest: &str) -> Option<TestStatus> {
    match rest.trim() {
        "ok" => Some(TestStatus::Passed),
        "FAILED" => Some(TestStatus::Failed),
        rest if rest == "ignored" || rest.starts_with("ignored,") => Some(TestStatus::Skipped),
        _ => None,
    }
}

/// `test tests::adds ... ok` as its name and what follows, also for
/// `test boom - should panic ... ok`.
fn libtest_line(line: &str) -> Option<(&str, &str)> {
    let (name, rest) = line.strip_prefix("test ")?.split_once(" ... ")?;
    let name = name.strip_suffix(" - should panic").unwrap_or(name);
    (!name.is_empty() && !name.contains(char::is_whitespace)).then_some((name, rest))
}

impl LibtestReader {
    fn push(&mut self, chunk: &str, now_ms: f64) {
        self.whole.push_str(chunk);
        while let Some(newline) = self.whole[self.read..].find('\n') {
            let line = self.whole[self.read..self.read + newline].to_string();
            self.read += newline + 1;
            self.line(&line, now_ms);
        }
    }

    fn line(&mut self, line: &str, now_ms: f64) {
        if self.in_failure_details {
            return;
        }
        if line.starts_with("---- ") && line.ends_with(" ----") {
            self.in_failure_details = true;
        } else if let Some((name, rest)) = libtest_line(line) {
            self.close(now_ms);
            match libtest_status(rest) {
                Some(status) => self.result(name.to_string(), status, now_ms),
                None => self.open = Some((name.to_string(), rest.to_string())),
            }
        } else if line == "failures:" || line.starts_with("test result: ") {
            self.close(now_ms);
        } else if let Some((_, last)) = &mut self.open {
            if !line.is_empty() {
                *last = line.to_string();
            }
        }
    }

    /// The harness went on after the open test: the status was the last
    /// thing that it wrote for it, after the words of the test itself.
    fn close(&mut self, now_ms: f64) {
        if let Some((name, last)) = self.open.take() {
            let failed = last.trim_end().ends_with("FAILED");
            self.result(name, if failed { TestStatus::Failed } else { TestStatus::Passed }, now_ms);
        }
    }

    fn result(&mut self, name: String, status: TestStatus, now_ms: f64) {
        let duration_ms = (now_ms - self.previous_ms).max(0.0);
        self.previous_ms = now_ms;
        self.tests.push(LibtestResult { name, status, duration_ms, message: None });
    }

    /// The end of the process: whether the harness went through its list,
    /// and if not, the test that was running.
    fn end(&mut self) -> (bool, Option<String>) {
        if self.whole.trim_end().lines().next_back().is_some_and(|line| line.starts_with("test result: ")) {
            let mut messages = extract_failure_messages(&self.whole);
            for test in &mut self.tests {
                test.message = messages.remove(&test.name);
            }
            return (true, None);
        }
        let rest = self.whole[self.read..].to_string();
        if !rest.is_empty() {
            self.line(&rest, self.previous_ms);
        }
        (false, self.open.take().map(|(name, _)| name))
    }
}

/// The panic's own report, from the last `thread '…' panicked at` header
/// (`thread 'main' (4242) panicked at` since the Rust that numbers threads)
/// on: a path the program printed to stderr before it panicked is not where
/// it panicked, and a header is a line of its own, so a payload that merely
/// says "panicked at" does not move it. Empty when nothing panicked (an
/// abort, a signal, a plain non-zero exit): ordinary stderr is no location.
fn panic_report(stderr: &str) -> &str {
    let mut at = None;
    let mut offset = 0;
    for line in stderr.split_inclusive('\n') {
        if is_panic_header(line) {
            at = Some(offset);
        }
        offset += line.len();
    }
    at.map_or("", |at| &stderr[at..])
}

fn is_panic_header(line: &str) -> bool {
    let Some(rest) = line.strip_prefix("thread '") else {
        return false;
    };
    // The name may have a quote too, so the one that ends it is the last
    // before the words.
    let Some((name, _)) = rest.split_once(" panicked at ") else {
        return false;
    };
    name.ends_with('\'')
        || name.strip_suffix(')').is_some_and(|head| {
            let id = head.trim_end_matches(|one: char| one.is_ascii_digit());
            id.len() < head.len() && id.ends_with("' (")
        })
}

/// The attributes of the crate's root that say what a warning is, when one
/// of them makes an error of it: they count in all the modules, and the
/// instrumenter only reads one file.
fn crate_lints(files: &[crate::protocol::ProjectFile]) -> String {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r"(?m)^[ \t]*#!\[\s*(?:allow|warn|deny|forbid|expect)\s*\([^\]]*\)\s*\]").expect("static regex")
    });
    let roots = files.iter().filter(|file| matches!(file.path.as_str(), "main.rs" | "lib.rs"));
    let found: Vec<&str> = roots.flat_map(|file| re.find_iter(&file.source)).map(|found| found.as_str().trim()).collect();
    if found.iter().any(|attribute| attribute.contains("deny") || attribute.contains("forbid") || attribute.contains("expect")) {
        found.join("\n")
    } else {
        String::new()
    }
}

/// Whether any file of the project may bring a print macro of its own: a
/// `macro_rules! println`, a `use` that binds a print-family name (`use
/// custom as println;`, `pub use crate::log::println;`, which a `use
/// crate::*` elsewhere then carries), a `#[macro_use]` (an extern
/// crate's macros), or a macro that may define one on expansion (a
/// `macro_rules!` named by a metavariable, a call naming a print bare:
/// `define!(println)`). Its scope reaches other files, where the instrumenter,
/// which sees one file, must keep every print as written
/// (`--plain-prints`). Whitespace and comments may sit between the tokens;
/// a match in a comment or string only costs the single-write marker.
fn defines_print_macro(files: &[crate::protocol::ProjectFile]) -> bool {
    static RE: std::sync::OnceLock<regex::Regex> = std::sync::OnceLock::new();
    let re = RE.get_or_init(|| {
        let gap = r"(?:\s|//[^\n]*|/\*[\s\S]*?\*/)*";
        let name = r"(?:r#)?e?print(?:ln)?\b";
        regex::Regex::new(&format!(
            r"\bmacro_rules{gap}!{gap}(?:{name}|\$)|\buse\b[^;]*?[\s:{{,]{name}|#{gap}!?{gap}\[{gap}macro_use\b|!{gap}[(\[{{](?:[^;]*?[(\[{{,\s])?{name}{gap}[,)\]}}]"
        ))
        .expect("static regex")
    });
    files.iter().any(|file| file.path.ends_with(".rs") && re.is_match(&file.source))
}

#[cfg(test)]
mod libtest_line_tests {
    use super::*;

    type ReadTest = (String, TestStatus, Option<String>);

    fn read(text: &str) -> (Vec<ReadTest>, bool, Option<String>) {
        let mut reader = LibtestReader::default();
        // Cut in the middle of the lines, as a pipe does.
        let mut chars = text.chars().peekable();
        while chars.peek().is_some() {
            reader.push(&chars.by_ref().take(7).collect::<String>(), 0.0);
        }
        let (finished, open) = reader.end();
        (reader.tests.into_iter().map(|t| (t.name, t.status, t.message)).collect(), finished, open)
    }

    #[test]
    fn a_should_panic_test_gets_its_row() {
        let (tests, ..) = read("test tests::boom - should panic ... ok\ntest tests::adds ... FAILED\ntest slow ... ignored, for later\n");
        let seen: Vec<_> = tests.iter().map(|(name, status, _)| (name.as_str(), *status)).collect();
        assert_eq!(
            seen,
            [("tests::boom", TestStatus::Passed), ("tests::adds", TestStatus::Failed), ("slow", TestStatus::Skipped)]
        );
    }

    #[test]
    fn what_a_child_writes_does_not_hide_the_status() {
        let (tests, finished, open) = read(
            "\nrunning 3 tests\ntest a ... of the child\nok\ntest b ... no line endFAILED\ntest c ... ok\n\nfailures:\n\n---- b stdout ----\ntest z ... ok\nwhy\n\n\nfailures:\n    b\n\ntest result: FAILED. 2 passed; 1 failed; 0 ignored; 0 measured; 0 filtered out; finished in 0.00s\n\n",
        );
        assert_eq!(
            tests,
            [
                ("a".into(), TestStatus::Passed, None),
                ("b".into(), TestStatus::Failed, Some("test z ... ok\nwhy".into())),
                ("c".into(), TestStatus::Passed, None)
            ]
        );
        assert!(finished && open.is_none());
    }

    #[test]
    fn the_test_that_ended_the_process_is_known() {
        for last in ["test b ... ", "test b ... of the child\n", "test b ... of the child\nand more"] {
            let (tests, finished, open) = read(&format!("running 2 tests\ntest a ... ok\n{last}"));
            assert_eq!(tests.len(), 1, "{last:?}");
            assert_eq!((finished, open.as_deref()), (false, Some("b")), "{last:?}");
        }
        assert!(!read("running 2 tests\n").1);
    }
}

fn extract_failure_messages(stdout: &str) -> std::collections::HashMap<String, String> {
    // `---- name stdout ----` blocks end at the next block, `failures:` or
    // `note:` (the regex crate has no look-ahead; scan by lines instead).
    let mut messages = std::collections::HashMap::new();
    let lines: Vec<&str> = stdout.split('\n').collect();
    let mut index = 0;
    while index < lines.len() {
        let line = lines[index];
        let header = line
            .strip_prefix("---- ")
            .and_then(|rest| rest.strip_suffix(" stdout ----"));
        let Some(name) = header else {
            index += 1;
            continue;
        };
        let mut body = Vec::new();
        let mut cursor = index + 1;
        while cursor < lines.len() {
            let candidate = lines[cursor];
            if (candidate.starts_with("---- ") && candidate.ends_with(" stdout ----"))
                || candidate == "failures:"
                || candidate.starts_with("note:")
            {
                break;
            }
            body.push(candidate);
            cursor += 1;
        }
        messages.insert(
            name.to_string(),
            truncate_chars(body.join("\n").trim(), 1200),
        );
        index = cursor;
    }
    messages
}

fn find_test_executable(stdout: &str, target_name: &str) -> Option<String> {
    let mut executable = None;
    for line in stdout.split('\n') {
        if !line.trim_start().starts_with('{') {
            continue;
        }
        let Ok(parsed) = serde_json::from_str::<Value>(line) else {
            continue;
        };
        if parsed.get("reason").and_then(Value::as_str) == Some("compiler-artifact")
            && parsed
                .get("profile")
                .and_then(|p| p.get("test"))
                .and_then(Value::as_bool)
                == Some(true)
            && parsed
                .get("target")
                .and_then(|t| t.get("name"))
                .and_then(Value::as_str)
                == Some(target_name)
        {
            if let Some(path) = parsed.get("executable").and_then(Value::as_str) {
                executable = Some(path.to_string());
            }
        }
    }
    executable
}

// ── runner ──

/// Keep the editor, rust-analyzer and test builds on the original sources.
/// Only the executable's Cargo build should link the instrumented library.
async fn program_manifest(root: &std::path::Path, manifest: &str) -> std::io::Result<String> {
    use crate::exec::beneath;
    if !root.join("src/lib.rs").exists() {
        return Ok("Cargo.toml".into());
    }
    let dir = root.join("generated/.atomis");
    let mut program = manifest
        .replace(r#"path = "generated/main.rs""#, r#"path = "../../generated/main.rs""#)
        .replace(r#"path = "src/main.rs""#, r#"path = "../../src/main.rs""#);
    program.push_str("\n[lib]\npath = \"../../generated/lib.rs\"\n");
    beneath::write(root, &dir.join("Cargo.toml"), program, None).await?;
    match beneath::read(root, &root.join("Cargo.lock")).await {
        Ok(lock) => beneath::write(root, &dir.join("Cargo.lock"), lock, None).await?,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err),
    }
    Ok("generated/.atomis/Cargo.toml".into())
}

/// The program, or how the run ends without one.
async fn build_program(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: &CancellationToken,
    events: &Events,
    metrics: RunResult,
) -> Result<((), RunResult), RunnerOutcome> {
    fallback::build(session, snapshot, cancel, events, metrics, |events, metrics| {
        compile(session, snapshot, settings, cancel, events, metrics)
    })
    .await
}

/// Builds what is in `generated/`.
async fn compile(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: &CancellationToken,
    events: Events,
    mut metrics: RunResult,
) -> Result<((), RunResult), BuildFailed> {
    let emit = |event: RunnerEvent| {
        let _ = events.send(event);
    };
    let manifest = read_manifest(&session.root).await;
    let manifest_path = match program_manifest(&session.root, &manifest).await {
        Ok(path) => path,
        Err(error) => {
            emit(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: format!("Could not prepare the Rust library build: {error}\n"),
                category: OutputCategory::Error,
                source_location: None,
            });
            metrics.reason = Some("library build setup failed".into());
            let outcome = RunnerOutcome { result: metrics, terminal_state: TerminalState::CompileError };
            return Err(BuildFailed { outcome, errors: String::new() });
        }
    };
    let direct = match direct_rustc_args(&session.root, &manifest) {
        Some(args) => {
            let _ = tokio::fs::create_dir_all(session.root.join("target/debug")).await;
            let mut compile = supervisor::run(
                "rustc",
                &args,
                RunOptions {
                    cwd: session.root.clone(),
                    limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 512 * 1024, 8 * 1024 * 1024),
                    cancel: cancel.clone(),
                    probe_fd: false,
                    env: cargo_env(&session.root),
                    sandbox: session.sandbox(settings),
                    callbacks: StreamCallbacks::default(),
                },
            )
            .await;
            // A rustc that did not start at all is cargo's to try; one that
            // ran and failed has the diagnostics.
            if compile.exit_code.is_none() && !compile.cancelled && !compile.timed_out {
                None
            } else {
                compile.stdout = as_cargo_messages(&compile.stderr);
                Some(compile)
            }
        }
        None => None,
    };
    let compile = match direct {
        Some(compile) => compile,
        None => supervisor::run(
            "cargo",
            &cargo_build_args(manifest_path),
            RunOptions {
                cwd: session.root.clone(),
                limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 8 * 1024 * 1024, 512 * 1024),
                cancel: cancel.clone(),
                probe_fd: false,
                env: cargo_env(&session.root),
                sandbox: session.sandbox(settings),
                callbacks: StreamCallbacks::default(),
            },
        )
        .await,
    };
    metrics.compilation_ms = compile.duration_ms;
    // JSON on both ways, with the lines that the errors are about.
    let failed = |outcome| BuildFailed { outcome, errors: compile.stdout.clone() };
    if compile.cancelled || cancel.is_cancelled() {
        return Err(failed(cancelled_outcome(metrics, "superseded")));
    }
    let mut compile_diagnostics = parse_cargo_diagnostics(&compile.stdout);
    editor_columns(&mut compile_diagnostics, &session.root, &snapshot.files, ColumnUnit::CodePoints, true);
    emit(RunnerEvent::Diagnostic {
        owner: "compiler".to_string(),
        diagnostics: compile_diagnostics.clone(),
    });
    if compile.exit_code != Some(0) || compile.limit.is_some() {
        if compile_diagnostics.is_empty() {
            emit(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: compile.stderr.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
        }
        metrics.exit_code = compile.exit_code;
        metrics.signal = compile.signal.clone();
        metrics.timed_out = compile.timed_out;
        metrics.reason = Some(compile_failure_reason(&compile));
        return Err(failed(RunnerOutcome {
            result: metrics,
            terminal_state: TerminalState::CompileError,
        }));
    }
    Ok(((), metrics))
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
    // Before either cargo build starts, the background test build included:
    // one that raced the restore would fail offline and report no tests.
    // A populated cache costs one stat here.
    restore_cargo_cache(session, settings, &cancel).await;
    let test_catalog = discover_rust_tests(&snapshot.files);
    let mut test_build = (!test_catalog.is_empty()).then(|| start_test_build(session, settings, &cancel));
    emit(RunnerEvent::TestCatalog(test_catalog.iter().map(|t| t.case.clone()).collect()));
    let _ = reset_generated(&session.root).await;
    let instrumenter = packs::instrumenter_path(Language::Rust);
    let plain_prints = defines_print_macro(&snapshot.files);
    let lints = crate_lints(&snapshot.files);
    let outcome = instrument_files(
        session,
        snapshot,
        settings,
        &cancel,
        &events,
        InstrumentConfig {
            source_name: "rustlive-instrument",
            instruments: &|path| path.to_lowercase().ends_with(".rs"),
            command: instrumenter.to_string_lossy().into_owned(),
            command_prefix_args: Vec::new(),
            extra_args: &|path| {
                let mut args = Vec::new();
                if matches!(path, "main.rs" | "lib.rs") {
                    args.push("--entry".to_string());
                }
                if plain_prints {
                    args.push("--plain-prints".to_string());
                }
                if !lints.is_empty() && !matches!(path, "main.rs" | "lib.rs") {
                    args.extend(["--crate-attributes".to_string(), lints.clone()]);
                }
                args
            },
            timeout_ms: 5000,
            worker: None,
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

    emit(RunnerEvent::State(RunState::Compiling));
    let ((), mut metrics) = match build_program(session, snapshot, settings, &cancel, &events, metrics).await {
        Ok(built) => built,
        Err(outcome) => return outcome,
    };

    emit(RunnerEvent::State(RunState::Running));
    let executable = session.root.join("target/debug/atomis-session");
    let execution = execute_program(
        &outcome.probes,
        &outcome.file_ids,
        &cancel,
        &events,
        ExecuteConfig {
            sandbox: session.program_sandbox(settings),
            command: executable.to_string_lossy().into_owned(),
            args: Vec::new(),
            cwd: session.root.join("src"),
            env: session.program_env(settings),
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
        let location = crash_location(panic_report(&result.stderr), &session.root, &snapshot.files, "rs");
        let mut diagnostics = vec![AppDiagnostic {
            message: "Program panicked or exited abnormally".to_string(),
            path: location.as_ref().map(|(path, _, _)| path.clone()),
            severity: Severity::Error,
            line: location.as_ref().map_or(1, |(_, line, _)| *line),
            column: location.as_ref().and_then(|(_, _, column)| *column).unwrap_or(1),
            end_line: None,
            end_column: None,
            code: None,
            source: Some("runtime".to_string()),
        }];
        editor_columns(&mut diagnostics, &session.root, &snapshot.files, ColumnUnit::Display, true);
        emit(RunnerEvent::Diagnostic { owner: "runtime".to_string(), diagnostics });
        run_tests(session, settings, &test_catalog, test_build.take(), &cancel, &events).await;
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
    run_tests(session, settings, &test_catalog, test_build.take(), &cancel, &events).await;
    RunnerOutcome {
        result: metrics,
        terminal_state: TerminalState::Succeeded,
    }
}

async fn run_tests(
    session: &Session,
    settings: &SessionSettings,
    catalog: &[RustTest],
    build: Option<TestBuild>,
    cancel: &CancellationToken,
    events: &Events,
) {
    let Some(mut build) = build else { return };
    if catalog.is_empty() || cancel.is_cancelled() {
        return;
    }
    let _ = events.send(RunnerEvent::State(RunState::Testing));
    let Ok(build) = (&mut build.0).await else {
        return;
    };
    if build.cancelled || cancel.is_cancelled() {
        return;
    }
    if build.exit_code != Some(0) {
        let diagnostics = parse_cargo_diagnostics(&build.stdout);
        if diagnostics.is_empty() {
            let _ = events.send(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: build.stderr.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
        } else {
            let _ = events.send(RunnerEvent::Diagnostic {
                owner: "compiler".to_string(),
                diagnostics,
            });
        }
        let _ = events.send(RunnerEvent::TestSummary {
            passed: 0,
            failed: 0,
            skipped: 0,
            leaked: 0,
            duration_ms: build.duration_ms,
        });
        return;
    }
    let mut reported = std::collections::HashSet::new();
    let mut total = TestCounts::default();
    for (target, library) in [("atomis-check", false), ("atomis_session", true)] {
        let Some(executable) = find_test_executable(&build.stdout, target) else {
            if !library || session.root.join("src/lib.rs").exists() {
                let _ = events.send(RunnerEvent::Output {
                    stream: Stream::Stderr,
                    chunk: format!("test binary for {target} not found in cargo output\n"),
                    category: OutputCategory::Error,
                    source_location: None,
                });
            }
            continue;
        };
        let Some(counts) = run_harness(session, settings, catalog, (&executable, library), cancel, events, &mut reported).await else {
            return;
        };
        total.passed += counts.passed;
        total.failed += counts.failed;
        total.skipped += counts.skipped;
        total.duration_ms += counts.duration_ms;
        total.interrupted = total.interrupted.or(counts.interrupted);
    }
    // A module may belong to either crate. Wait for both harnesses before
    // saying of a test that neither of them ran it.
    let cases: Vec<TestCase> = catalog.iter().map(|t| t.case.clone()).collect();
    match total.interrupted {
        Some(Interrupted::TimedOut) => total.failed += report_timed_out_remainder(&cases, &mut reported, events),
        Some(Interrupted::Limit(limit)) => total.failed += report_limit_remainder(limit, &cases, &mut reported, events),
        Some(Interrupted::Ended(how)) => {
            let why = format!("not run: the process of the tests ended before this test ({how})");
            total.failed += report_not_run(&cases, &mut reported, events, TestStatus::Failed, &why);
        }
        None => {
            // `#[cfg(...)]` of another system, or in a file that no `mod` names.
            let why = "not run: this test is not one of those that were built";
            total.skipped += report_not_run(&cases, &mut reported, events, TestStatus::Skipped, why);
        }
    }
    let _ = events.send(RunnerEvent::TestSummary {
        passed: total.passed, failed: total.failed, skipped: total.skipped,
        leaked: 0, duration_ms: total.duration_ms,
    });
}

/// Why there can be tests without a result.
enum Interrupted {
    TimedOut,
    Limit(&'static str),
    /// How the process ended.
    Ended(String),
}

#[derive(Default)]
struct TestCounts {
    passed: u32,
    failed: u32,
    skipped: u32,
    duration_ms: f64,
    interrupted: Option<Interrupted>,
}

/// Runs one test binary. All its tests are in one process, so one that ends
/// it (`process::exit`, a stack that overflows, an abort) takes the ones
/// after it along: the binary is then run again without the tests that are
/// done. The ones that failed are not: the harness says why only at its end.
async fn run_harness(
    session: &Session,
    settings: &SessionSettings,
    catalog: &[RustTest],
    (executable, library): (&str, bool),
    cancel: &CancellationToken,
    events: &Events,
    reported: &mut std::collections::HashSet<String>,
) -> Option<TestCounts> {
    let timeout_ms = settings.timeout_ms.max(3000);
    let deadline = Instant::now() + std::time::Duration::from_millis(timeout_ms);
    let mut results: Vec<LibtestResult> = Vec::new();
    let mut counts = TestCounts::default();
    let mut args: Vec<String> = vec!["--test-threads=1".into(), "--exact".into()];
    loop {
        let started = Instant::now();
        let mut reader = LibtestReader::default();
        let left = deadline.saturating_duration_since(started);
        let execution = {
            let reader = &mut reader;
            supervisor::run(
                executable,
                &args,
                RunOptions {
                    cwd: session.root.join("src"),
                    limits: ProcessLimits::new(
                        u64::try_from(left.as_millis()).unwrap_or(timeout_ms).max(1),
                        1024 * 1024,
                        512 * 1024,
                    ),
                    cancel: cancel.clone(),
                    probe_fd: false,
                    env: Vec::new(),
                    sandbox: session.program_sandbox(settings),
                    callbacks: StreamCallbacks {
                        stdout: Some(Box::new(move |chunk: &str| {
                            reader.push(chunk, started.elapsed().as_secs_f64() * 1000.0);
                        })),
                        stderr: None,
                        probe: None,
                        probe_capped: None,
                        quiet: None,
                    },
                },
            )
            .await
        };
        if execution.cancelled || cancel.is_cancelled() {
            return None;
        }
        counts.duration_ms += execution.duration_ms;
        let (finished, open) = reader.end();
        for test in reader.tests {
            if test.status != TestStatus::Failed {
                args.extend(["--skip".to_string(), test.name.clone()]);
            }
            match results.iter_mut().find(|known| known.name == test.name) {
                // Failed before, and run again for its message.
                Some(known) => known.message = known.message.take().or(test.message),
                None => results.push(test),
            }
        }
        if finished {
            break;
        }
        counts.interrupted = Some(if execution.timed_out {
            Interrupted::TimedOut
        } else if let Some(limit) = execution.limit {
            Interrupted::Limit(limit)
        } else {
            Interrupted::Ended(how_it_ended(&execution))
        });
        let (Some(name), Some(Interrupted::Ended(how))) = (open, &counts.interrupted) else { break };
        let ended = format!("the process ended while this test ran ({how})");
        let said = tail_chars(execution.stderr.trim(), 1200);
        args.extend(["--skip".to_string(), name.clone()]);
        let message = Some(if said.is_empty() { ended } else { format!("{said}\n{ended}") });
        match results.iter_mut().find(|known| known.name == name) {
            Some(known) => known.message = message,
            None => results.push(LibtestResult {
                name,
                status: TestStatus::Failed,
                duration_ms: started.elapsed().as_secs_f64() * 1000.0 - reader.previous_ms,
                message,
            }),
        }
        if Instant::now() >= deadline {
            break;
        }
        counts.interrupted = None;
    }
    for test in results {
        match test.status {
            TestStatus::Passed => counts.passed += 1,
            TestStatus::Skipped => counts.skipped += 1,
            _ => counts.failed += 1,
        }
        let matched = match_rust_test_name(catalog, &test.name, library, reported);
        if let Some(matched) = matched {
            reported.insert(matched.test_id.clone());
        }
        let _ = events.send(RunnerEvent::TestResult {
            test_id: matched.map(|m| m.test_id.clone()),
            name: matched.map_or(test.name, |m| m.name.clone()),
            status: test.status,
            duration_ms: test.duration_ms,
            message: test.message,
        });
    }
    Some(counts)
}

#[cfg(test)]
mod cargo_cache_tests {
    #[test]
    fn only_registry_or_git_crates_need_the_cache() {
        let local = "[[package]]\nname = \"atomis-session\"\nversion = \"0.1.0\"\n";
        assert!(!super::locks_downloaded_crates(local));
        let registry = "[[package]]\nname = \"rand\"\nversion = \"0.8.5\"\nsource = \"registry+https://github.com/rust-lang/crates.io-index\"\n";
        assert!(super::locks_downloaded_crates(registry));
        assert!(super::locks_downloaded_crates("source = \"git+https://example.com/x#abc\""));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const TEMPLATE: &str = "[package]\nname = \"atomis_session\"\nedition = \"2021\"\n\n[[bin]]\nname = \"atomis-session\"\npath = \"generated/main.rs\"\n\n[profile.dev]\ndebug = 0\n";

    #[test]
    fn a_manifest_without_dependencies_builds_with_rustc_directly() {
        let root = std::path::Path::new("/nonexistent/session");
        let args = direct_rustc_args(root, TEMPLATE).expect("direct");
        assert!(args.contains(&"--edition=2021".to_string()));
        assert!(args.contains(&"codegen-units=1".to_string()));
        assert!(args.ends_with(&[
            "-o".to_string(),
            "/nonexistent/session/target/debug/atomis-session".to_string()
        ]));
        // An empty table is still no dependency.
        assert!(direct_rustc_args(root, &format!("{TEMPLATE}\n[dependencies]\n# none yet\n")).is_some());
        // Any dependency, in any table form, is cargo's.
        for deps in [
            "[dependencies]\nrand = \"0.8\"\n",
            "[dependencies.serde]\nversion = \"1\"\n",
            "[dev-dependencies]\nquickcheck = \"1\"\n",
        ] {
            assert!(direct_rustc_args(root, &format!("{TEMPLATE}{deps}")).is_none(), "{deps}");
        }
        let newer = direct_rustc_args(root, &TEMPLATE.replace("2021", "2024")).expect("direct");
        assert!(newer.contains(&"--edition=2024".to_string()));
    }

    #[test]
    fn a_manifest_is_read_as_toml() {
        let root = std::path::Path::new("/nonexistent/session");
        let mut wrong = Vec::new();
        // rustc alone knows of no crate.
        for (what, manifest) in [
            ("a comment after the header", format!("{TEMPLATE}[dependencies] # mine\nrand = \"0.8\"\n")),
            ("a table with a comment", format!("{TEMPLATE}[dependencies.rand] # mine\nversion = \"0.8\"\n")),
            ("spaces in the header", format!("{TEMPLATE}[ dependencies . rand ]\nversion = \"0.8\"\n")),
            ("a header in quotes", format!("{TEMPLATE}[\"dependencies\"]\nrand = \"0.8\"\n")),
            ("an inline table", format!("dependencies = {{ rand = \"0.8\" }}\n{TEMPLATE}")),
            ("a dotted key", format!("dependencies.rand = \"0.8\"\n{TEMPLATE}")),
            ("for one system", format!("{TEMPLATE}[target.'cfg(unix)'.dependencies]\nlibc = \"0.2\"\n")),
            ("inline, for one system", format!("{TEMPLATE}[target.'cfg(unix)']\ndependencies = {{ libc = \"0.2\" }}\n")),
            ("not TOML", format!("{TEMPLATE}oops\n[dependencies]\nrand = \"0.8\"\n")),
        ] {
            if direct_rustc_args(root, &manifest).is_some() {
                wrong.push(what);
            }
        }
        // And without one, cargo has nothing to do.
        for (what, manifest) in [
            ("an empty table with a comment", format!("{TEMPLATE}[dependencies] # none\n[profile.release]\nopt-level = 3\n")),
            ("a comment that says dependencies", format!("{TEMPLATE}[profile.release] # no dependencies\nopt-level = 3\n")),
            ("a list over several lines", format!("{TEMPLATE}[features]\ndefault = [\n  \"a\", # dependencies\n]\na = []\n")),
        ] {
            if direct_rustc_args(root, &manifest).is_none() {
                wrong.push(what);
            }
        }
        for (what, edition) in [("a comment", "\"2018\" # was \"2021\""), ("other quotes", "'2018'")] {
            let args = direct_rustc_args(root, &TEMPLATE.replace("\"2021\"", edition)).expect(what);
            if !args.contains(&"--edition=2018".to_string()) {
                wrong.push(what);
            }
        }
        assert_eq!(wrong, Vec::<&str>::new());
    }

    /// A program can leave one there, and it is read on each run.
    #[tokio::test]
    async fn a_pipe_in_place_of_the_manifest_does_not_hold_the_run() {
        let root = std::env::temp_dir().join(format!("atomis-rust-pipe-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&root).unwrap();
        let read = crate::exec::beneath::with_a_pipe_at(&root.join("Cargo.toml"), read_manifest(&root)).await;
        let _ = std::fs::remove_dir_all(&root);
        assert_eq!(read.as_deref(), Some(""));
    }

    #[test]
    fn duplicate_names_follow_module_paths_even_on_the_same_line() {
        let file = crate::protocol::ProjectFile {
            path: "nested/mod.rs".into(),
            uri: "file:///nested/mod.rs".into(),
            source: r#"// mod bogus { #[test] fn ignored() {}
mod z { #[test] fn same() {} } mod a { #[test] fn same() {} }"#.into(),
        };
        let catalog = discover_rust_tests(&[file]);
        assert_eq!(catalog.len(), 2);
        let mut reported = std::collections::HashSet::new();
        let a = match_rust_test_name(&catalog, "nested::a::same", false, &reported).unwrap();
        assert_eq!(a.test_id, catalog[1].case.test_id);
        reported.insert(a.test_id.clone());
        let z = match_rust_test_name(&catalog, "nested::z::same", false, &reported).unwrap();
        assert_eq!(z.test_id, "nested/mod.rs:2");
        assert_ne!(z.test_id, a.test_id);
    }

    #[test]
    fn rustc_diagnostics_read_like_cargos() {
        let rustc = r#"{"$message_type":"diagnostic","message":"mismatched types","code":null,"level":"error","spans":[{"file_name":"generated/main.rs","line_start":3,"line_end":3,"column_start":18,"column_end":22,"is_primary":true}],"children":[],"rendered":"error"}
not json
{"$message_type":"artifact","artifact":"x"}"#;
        let diagnostics = parse_cargo_diagnostics(&as_cargo_messages(rustc));
        assert_eq!(diagnostics.len(), 1);
        assert_eq!(diagnostics[0].message, "mismatched types");
        assert_eq!(diagnostics[0].line, 3);
    }

    #[test]
    fn a_print_macro_defined_in_any_file_keeps_every_print_as_written() {
        let file = |path: &str, source: &str| crate::protocol::ProjectFile {
            path: path.to_string(),
            uri: format!("file:///{path}"),
            source: source.to_string(),
        };
        let plain = file("main.rs", "mod child;\nfn main() { println!(\"x\"); }\n");
        assert!(!defines_print_macro(std::slice::from_ref(&plain)));
        for definition in [
            "macro_rules! println { ($($t:tt)*) => {} }",
            "macro_rules!\n    eprint /* mine */ { () => {} }",
            "macro_rules /* odd */ ! print { () => {} }",
        ] {
            let macros = file("macros.rs", definition);
            assert!(defines_print_macro(&[plain.clone(), macros]), "{definition}");
        }
        assert!(!defines_print_macro(&[file("macros.rs", "macro_rules! printer { () => {} }")]));
        // A rename or re-export a `use crate::*` carries into other files,
        // and an extern crate's macros.
        for import in [
            "pub(crate) use custom as println;",
            "use crate::log::{info, eprintln};",
            "pub use self::out::print;",
            "use custom\n    as /* mine */ r#println;",
            "#[macro_use]\nextern crate helpers;",
            "#![macro_use]",
            // A macro that defines macros, and a call naming a print bare:
            // its expansion may define one.
            "macro_rules! define { ($name:ident) => { macro_rules! $name { () => {} } } }",
            "define!(println);",
            "other::define! { eprint }",
        ] {
            assert!(defines_print_macro(&[plain.clone(), file("macros.rs", import)]), "{import}");
        }
        for unrelated in [
            "use std::fmt::Write;",
            "use printer::Printer;",
            "use crate::printing::*;",
            "fn f() { println!(\"{}\", 1); eprintln!(\"print\"); let v = vec![print_it(1)]; }",
        ] {
            assert!(!defines_print_macro(&[plain.clone(), file("lib.rs", unrelated)]), "{unrelated}");
        }
    }
}

#[cfg(test)]
mod panic_report_tests {
    #[test]
    fn a_path_printed_before_the_panic_is_not_its_location() {
        let stderr = "see src/main.rs:1:1\n\nthread 'main' panicked at src/main.rs:7:5:\nboom\n";
        assert!(super::panic_report(stderr).starts_with("thread 'main' panicked at src/main.rs:7:5"));
        let numbered = "noise\nthread 'main' (68479997) panicked at generated/util.rs:4:54:\nindex out of bounds\n";
        assert!(super::panic_report(numbered).starts_with("thread 'main' (68479997) panicked at generated/util.rs:4:54"));
        assert_eq!(super::panic_report("thread 'main' (soon) panicked at src/main.rs:1:1\n"), "");

        // A payload quoting the words keeps the real header.
        let quoting = "thread 'main' panicked at src/main.rs:3:5:\nit panicked at src/main.rs:9:1 earlier\n";
        assert!(super::panic_report(quoting).starts_with("thread 'main' panicked at src/main.rs:3:5"));
        // Nothing panicked: ordinary stderr is not a crash location.
        assert_eq!(super::panic_report("see src/main.rs:1:1\nAborted\n"), "");
    }
}

#[cfg(test)]
mod whole_run_tests {
    use crate::languages::runtime::TerminalState;
    use crate::languages::whole_run::{column, whole_run};
    use crate::protocol::{Language, TestStatus};

    #[tokio::test]
    async fn a_test_that_ends_the_process_does_not_hide_the_others() {
        let source = r#"fn main() {}

#[test]
fn a_passes() {}
#[test]
fn b_fails() { assert_eq!(1, 2, "from b"); }
#[test]
fn c_has_a_child() { std::process::Command::new("echo").arg("of the child").status().unwrap(); }
#[test]
fn d_ends_it() { std::process::exit(0); }
#[test]
fn e_overflows() {
    fn deep(n: u64) -> u64 { let a = [n; 64]; if n == u64::MAX { 0 } else { deep(n + 1) + a[3] } }
    println!("{}", deep(0));
}
#[test]
#[should_panic]
fn f_panics() { panic!("as it must") }
#[test]
fn g_fails() { panic!("from g") }
#[test]
#[ignore]
fn h_waits() {}
"#;
        let run = whole_run(Language::Rust, &[("main.rs", source)]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        run.every_test_has_a_result();
        assert_eq!(run.summary, Some((3, 4, 1)), "{:#?}", run.tests);
        let (status, message) = run.test("b_fails");
        assert!(status == TestStatus::Failed && message.contains("from b"), "{message}");
        assert_eq!(run.test("c_has_a_child").0, TestStatus::Passed);
        let (status, message) = run.test("d_ends_it");
        assert!(status == TestStatus::Failed && message.contains("the process ended while this test ran"), "{message}");
        let (status, message) = run.test("e_overflows");
        assert!(status == TestStatus::Failed && message.contains("overflowed its stack"), "{message}");
        assert_eq!(run.test("f_panics").0, TestStatus::Passed);
        let (status, message) = run.test("g_fails");
        assert!(status == TestStatus::Failed && message.contains("from g"), "{message}");
        assert_eq!(run.test("h_waits").0, TestStatus::Skipped);
    }

    /// Of the file that the user wrote: the copy that runs has more text in
    /// the line, before and in the print.
    #[tokio::test]
    async fn a_panic_is_where_the_user_wrote_it() {
        let source = "mod other;\nfn main() {\n\tlet v = \"日😀\"; println!(\"ñ {}\", if v.is_empty() { 1 } else { panic!(\"no\") });\n}\n";
        let run = whole_run(Language::Rust, &[("main.rs", source), ("other.rs", "")]).await;
        assert_eq!(run.state, TerminalState::RuntimeError, "{}", run.output);
        let places: Vec<_> = run.diagnostics.iter().filter(|d| d.source.as_deref() == Some("runtime")).map(|d| (d.path.as_deref(), d.line, d.column)).collect();
        assert_eq!(places, [(Some("src/main.rs"), 3, column(source, 3, "panic!"))], "{}", run.output);
        assert!(!run.output.contains("generated/"), "{}", run.output);
        // With a library cargo builds it, and with a dependency too.
        let library = "pub fn half(n: i32) -> i32 { let zero = n - n; if zero == 0 { panic!(\"half\") } zero }\n";
        let main = "fn main() {\n    let place = file!(); println!(\"{place}\");\n    atomis_session::half(3);\n}\n";
        let run = whole_run(Language::Rust, &[("main.rs", main), ("lib.rs", library)]).await;
        assert!(run.output.contains("src/main.rs\n"), "{}", run.output);
        let places: Vec<_> = run.diagnostics.iter().filter(|d| d.source.as_deref() == Some("runtime")).map(|d| (d.path.as_deref(), d.line, d.column)).collect();
        assert_eq!(places, [(Some("src/lib.rs"), 1, column(library, 1, "panic!"))], "{}", run.output);
        let run = whole_run(Language::Rust, &[("main.rs", "fn main() {\n    let place = file!();\n    assert_eq!(place, \"src/main.rs\");\n}\n")]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
    }

    /// The answer of the instrumenter is of more than 1 MiB. Patterns: they
    /// have a row in it and no code, and rustc takes 8 s for 5,000 probes.
    #[tokio::test]
    async fn a_file_of_five_thousand_lets_runs() {
        let lets = "    let (_a, _b) = (1, 2);\n".repeat(5500);
        let source = format!("fn main() {{\n{lets}    let last = 7;\n    println!(\"{{}}\", last);\n}}\n");
        let run = whole_run(Language::Rust, &[("main.rs", &source)]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        assert_eq!(run.values["last"], [("7".to_string(), 1)]);
    }

    /// Past its first hits a value keeps less, and reads the same: cut at
    /// 512 bytes and marked, and with the short name of its type.
    #[tokio::test]
    async fn the_last_value_of_a_loop_reads_like_the_first() {
        let source = "struct Hidden;\nfn main() {\n    for i in 0..150 {\n        let text = \"é\".repeat(300);\n        let exact = \"a\".repeat(510);\n        let hidden = std::sync::Arc::new(vec![Some(i)]);\n        let secret = Hidden;\n    }\n}\n";
        let run = whole_run(Language::Rust, &[("main.rs", source)]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        for (name, last) in [
            ("text", format!("\"{}…", "é".repeat(255))),
            ("exact", format!("\"{}\"", "a".repeat(510))),
            ("hidden", "[Some(149)]".to_string()),
            ("secret", "<no Debug: Hidden>".to_string()),
        ] {
            let values = &run.values[name];
            assert_eq!(values.last(), Some(&(last, 150)), "{name}");
            if name != "hidden" {
                assert_eq!(values[0].0, values[values.len() - 1].0, "{name}");
            }
        }
    }

    /// Each of these is a good program that did not compile with its probes.
    #[tokio::test]
    async fn rarer_good_programs_compile() {
        let programs = [
            "fn get() -> Option<i32> { None }\nfn main() {\n    let None = get() else { return };\n    println!(\"none\");\n}\n",
            "fn get() -> Result<i32, String> { Ok(1) }\nfn main() {\n    let Ok(_) = get() else { return };\n    let Ok(1) = get() else { return };\n    println!(\"none\");\n}\n",
            "fn main() {\n    for i in 0..1 {\n        trait Say { fn say(&self) { println!(\"none\"); } }\n        impl Say for i32 {}\n        i.say();\n    }\n}\n",
            "fn main() {\n    let mut n = 0;\n    while { println!(\"none\"); n += 1; n < 1 } {}\n    for _ in { println!(\"more\"); 0..1 } {}\n}\n",
            "fn main() {\n    for i in 0..1 {\n        struct S;\n        impl S { fn say() { println!(\"none\"); } }\n        const F: fn() = || println!(\"more\");\n        S::say(); F(); let _ = i;\n    }\n}\n",
        ];
        for source in programs {
            let run = whole_run(Language::Rust, &[("main.rs", source)]).await;
            assert_eq!(run.state, TerminalState::Succeeded, "{source}{}{:?}", run.output, run.diagnostics);
            assert!(run.output.contains("none"), "{source}{}", run.output);
        }
    }

    /// A probe is a use: with one, the program that `rustc` refuses ran.
    #[tokio::test]
    async fn an_unused_name_is_an_error_where_the_program_says_so() {
        let main = "#![deny(unused_variables)]\nmod other;\nfn main() {\n    let seen = 1; let nobody = 2;\n    for turn in 0..2 { println!(\"{seen}\"); }\n    other::run();\n}\n";
        let other = "pub fn run() {\n    let here = 1;\n}\n";
        let run = whole_run(Language::Rust, &[("main.rs", main), ("other.rs", other)]).await;
        assert_eq!(run.state, TerminalState::CompileError, "{}", run.output);
        let mut places: Vec<_> = run.diagnostics.iter().map(|d| (d.path.as_deref(), d.line, d.column)).collect();
        places.sort();
        let (main_path, other_path) = (Some("src/main.rs"), Some("src/other.rs"));
        assert_eq!(places, [(main_path, 4, column(main, 4, "nobody")), (main_path, 5, 9), (other_path, 2, 9)]);
        // Without the attribute it is a warning, and the value is shown.
        let run = whole_run(Language::Rust, &[("main.rs", &main.replace("deny", "warn")), ("other.rs", other)]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
        assert_eq!((run.values["nobody"].len(), run.values["here"].len()), (1, 1));
        // And one that is expected has to be there.
        let expects = "#![deny(warnings)]\nfn main() {\n    #[expect(unused_variables)]\n    let nobody = 2;\n    println!(\"runs\");\n}\n";
        let run = whole_run(Language::Rust, &[("main.rs", expects)]).await;
        assert_eq!(run.state, TerminalState::Succeeded, "{}", run.output);
    }
}

#[cfg(test)]
mod fallback_tests {
    use super::*;
    use crate::languages::fallback::testing::{all, assert_ran_without_values, problems, told, Fixture};
    use tokio::sync::mpsc::unbounded_channel;

    /// The call that Atomis put there is not good; the program is.
    const SOURCE: &str = r#"fn main() {
    let price = 44;
    println!("{price}");
}
"#;
    const BROKEN: &str = r#"fn main() {
    let price = 44; crate::atomis_gone!("a", 2, 9, "price", &price);
    println!("{price}");
}
#[path = "atomis_runtime.rs"]
mod __atomis_runtime;
"#;
    /// And a mistake of the user, next to a call that is good.
    const WRONG: &str = r#"fn main() {
    let price = nothing;
    println!("{price}");
}
"#;
    const WRONG_WITH_VALUES: &str = r#"fn main() {
    let price = nothing; crate::atomis_probe!("a", 2, 9, "price", &price);
    println!("{price}");
}
#[path = "atomis_runtime.rs"]
mod __atomis_runtime;
"#;

    #[tokio::test]
    async fn a_program_that_only_builds_without_values_runs_without_them() {
        let mut f = Fixture::new(Language::Rust, "main.rs", SOURCE, BROKEN).await;
        let (events, receiver) = unbounded_channel();
        let built = build_program(&f.session, &f.snapshot, &f.settings, &f.cancel, &events, RunResult::default()).await;
        let events = all(receiver);
        assert!(built.is_ok(), "{events:?}");
        assert_ran_without_values(&events);
        assert_eq!(f.output(&f.session.root.join("target/debug/atomis-session")), "44\n");

        // An error of the user is told as if there was no second build.
        f.write("main.rs", WRONG, WRONG_WITH_VALUES);
        let (events, receiver) = unbounded_channel();
        assert!(compile(&f.session, &f.snapshot, &f.settings, &f.cancel, events, RunResult::default()).await.is_err());
        let expected = all(receiver);
        assert!(problems(&expected).iter().any(|problem| problem.message.contains("nothing")), "{expected:?}");
        let (events, receiver) = unbounded_channel();
        assert!(build_program(&f.session, &f.snapshot, &f.settings, &f.cancel, &events, RunResult::default()).await.is_err());
        assert_eq!(told(&all(receiver)), told(&expected));
    }
}
