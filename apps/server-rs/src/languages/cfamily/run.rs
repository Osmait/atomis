//! C/C++ runner mirrored from CFamilyCompilerRunner.ts + CFamilyDiscovery.ts:
//! instrument via the clang-AST node script, compile with -include runtime,
//! execute, then build and run the generated test main.

use std::sync::{Arc, Mutex as StdMutex, OnceLock};

use regex::Regex;
use tokio_util::sync::CancellationToken;

use crate::languages::ndjson::{RawTestEvent, RawTestStatus, TestReader};
use crate::languages::fallback::{self, BuildFailed};
use crate::languages::packs;
use crate::protocol::{
    AppDiagnostic, Language, OutputCategory, ProjectFile, RunResult, RunState, Severity, Stream,
    TestCase, TestStatus,
};
use crate::domain::session::{Session, SessionSettings, Snapshot};
use crate::exec::supervisor::{self, ProcessLimits, RunOptions, StreamCallbacks};

use crate::languages::common::report_aborted_tests;
use crate::languages::common::{
    crash_location, editor_columns, ColumnUnit, classify_execution, compile_failure_reason, dedupe_diagnostics, execute_program, instrument_files,
    ExecuteConfig, InstrumentConfig,
};
use crate::languages::runtime::{cancelled_outcome, reset_generated, Events, RunnerEvent, RunnerOutcome, TerminalState};

const COMPILE_TIMEOUT_MS: u64 = 60_000;

/// The test build's objects, one `clang -c` per user source (renaming its
/// `main`). Built after the program, inside the run, as they always were:
/// they read `src/` together with the test sources the link reads, and no
/// compiler outlives the run that holds the root. Side by side, though.
enum ObjectsBuilt {
    /// Every object, in the order of the sources.
    Ready(Vec<String>),
    /// The first source, in that order, that did not compile.
    Failed(supervisor::ProcessResult),
    Cancelled,
}

/// What the object compiles need.
struct ObjectBuild {
    compiler: String,
    std: &'static str,
    root: std::path::PathBuf,
    sources: Vec<std::path::PathBuf>,
    object_dir: std::path::PathBuf,
    sandbox: Option<Arc<crate::exec::sandbox::SandboxPolicy>>,
    cancel: CancellationToken,
}

/// At most this many compiles at once per run: a project may have 64
/// files, and a run is not the machine's only work.
fn object_jobs() -> usize {
    std::thread::available_parallelism().map_or(2, std::num::NonZero::get).clamp(2, 8)
}

async fn compile_objects(build: ObjectBuild) -> ObjectsBuilt {
    use futures_util::StreamExt;
    let _ = tokio::fs::create_dir_all(&build.object_dir).await;
    // Futures of this one, not spawned tasks: dropping it drops them with
    // their process groups.
    let stop = build.cancel.child_token();
    let compiles: Vec<_> = build.sources.iter().enumerate().map(|(index, source)| {
        let object = build.object_dir.join(format!("{index}.o"));
        let mut args = vec![
            format!("-std={}", build.std),
            "-g".into(),
            "-O0".into(),
            "-Dmain=__atomis_user_main".into(),
            "-c".into(),
            source.to_string_lossy().into_owned(),
            "-o".into(),
            object.to_string_lossy().into_owned(),
        ];
        args.extend(thread_args().iter().map(|arg| arg.to_string()));
        let options = RunOptions {
            cwd: build.root.clone(),
            limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 256 * 1024, 1024 * 1024),
            cancel: stop.clone(),
            probe_fd: false,
            env: Vec::new(),
            sandbox: build.sandbox.clone(),
            callbacks: StreamCallbacks::default(),
        };
        let compiler = build.compiler.clone();
        let cancel = stop.clone();
        async move {
            // A queued compile that comes up after the run was stopped is
            // never started: the token only reaches a child once it runs.
            if cancel.is_cancelled() {
                return (object, supervisor::ProcessResult { cancelled: true, ..Default::default() });
            }
            let compile = supervisor::run(&compiler, &args, options).await;
            (object, compile)
        }
    }).collect();
    // Taken in source order as they finish. The first failure (or a stop)
    // decides, stops those that run and keeps the queued ones from starting.
    // They are still waited for: the next build writes the same objects, so
    // each of these has ended before this returns.
    let mut built = futures_util::stream::iter(compiles).buffered(object_jobs());
    let mut objects = Vec::with_capacity(build.sources.len());
    let mut ended = None;
    while let Some((object, compile)) = built.next().await {
        if ended.is_some() {
            continue;
        }
        if compile.cancelled || build.cancel.is_cancelled() {
            ended = Some(ObjectsBuilt::Cancelled);
        } else if compile.exit_code != Some(0) {
            ended = Some(ObjectsBuilt::Failed(compile));
        } else {
            objects.push(object.to_string_lossy().into_owned());
            continue;
        }
        stop.cancel();
    }
    ended.unwrap_or(ObjectsBuilt::Ready(objects))
}

fn lang_flag(config: &CFamilyConfig) -> &'static str {
    if config.language == Language::C {
        "c"
    } else {
        "cpp"
    }
}

/// A file of the runtime, compiled once for a session.
pub struct RuntimeCode {
    compiler: &'static str,
    std: &'static str,
    file: &'static str,
}

/// Every file of the runtime: a change of any of them makes what was built
/// from it stale.
const RUNTIME_SOURCES: [&str; 4] =
    ["atomis_runtime.h", "atomis_runtime.hpp", "atomis_runtime.c", "atomis_stream.cpp"];

#[derive(Clone, Copy)]
pub struct CFamilyConfig {
    pub language: Language,
    pub compiler: &'static str,
    pub std: &'static str,
    pub runtime_header: &'static str,
    /// The code behind that header, in the order it is linked in: before
    /// the program's, so it is ready before any of it runs and the last
    /// values are sent after all of it.
    pub runtime_code: &'static [RuntimeCode],
    /// What `-x` calls this header when precompiling it.
    pub header_language: &'static str,
    pub test_main_name: &'static str,
}

pub const C_CONFIG: CFamilyConfig = CFamilyConfig {
    language: Language::C,
    compiler: "clang",
    // gnu17, not c17: strdup, getline and CLOCK_MONOTONIC are there without
    // asking for them, as with plain `clang`.
    std: "gnu17",
    runtime_header: "atomis_runtime.h",
    runtime_code: &[RuntimeCode { compiler: "clang", std: "gnu17", file: "atomis_runtime.c" }],
    header_language: "c-header",
    test_main_name: "__atomis_test_main.c",
};

pub const CPP_CONFIG: CFamilyConfig = CFamilyConfig {
    language: Language::Cpp,
    compiler: "clang++",
    std: "c++20",
    runtime_header: "atomis_runtime.hpp",
    runtime_code: &[
        RuntimeCode { compiler: "clang", std: "gnu17", file: "atomis_runtime.c" },
        RuntimeCode { compiler: "clang++", std: "c++20", file: "atomis_stream.cpp" },
    ],
    header_language: "c++-header",
    test_main_name: "__atomis_test_main.cpp",
};

impl CFamilyConfig {
    fn is_code(&self, path: &str) -> bool {
        match self.language {
            Language::C => path.ends_with(".c"),
            _ => path.ends_with(".cpp") || path.ends_with(".cc"),
        }
    }

    fn is_test(&self, path: &str) -> bool {
        match self.language {
            Language::C => path.ends_with("_test.c"),
            _ => path.ends_with("_test.cpp") || path.ends_with("_test.cc"),
        }
    }
}

/// Which lines the compiler reads: not the ones inside of a block comment,
/// nor of an `#if 0`. A test there does not exist, and naming it in the test
/// main breaks the build of all the others.
fn compiled_lines(source: &str) -> Vec<bool> {
    let mut in_comment = false;
    // For each `#if` that is open: whether it was `#if 0` and is still off.
    let mut conditions: Vec<bool> = Vec::new();
    source
        .split('\n')
        .map(|line| {
            let starts_in_comment = in_comment;
            let mut rest = line;
            loop {
                if in_comment {
                    let Some(end) = rest.find("*/") else { break };
                    in_comment = false;
                    rest = &rest[end + 2..];
                } else {
                    let Some(start) = rest.find("/*") else { break };
                    if rest.find("//").is_some_and(|line_comment| line_comment < start) {
                        break;
                    }
                    in_comment = true;
                    rest = &rest[start + 2..];
                }
            }
            if starts_in_comment {
                return false;
            }
            if let Some(directive) = line.trim_start().strip_prefix('#') {
                let mut words = directive.split_whitespace();
                match words.next() {
                    Some("if") => conditions.push(words.next() == Some("0")),
                    Some("ifdef" | "ifndef") => conditions.push(false),
                    Some("else" | "elif" | "elifdef" | "elifndef") => {
                        if let Some(last) = conditions.last_mut() {
                            *last = false;
                        }
                    }
                    Some("endif") => {
                        conditions.pop();
                    }
                    _ => {}
                }
            }
            !conditions.contains(&true)
        })
        .collect()
}

pub fn discover_cfamily_tests(files: &[ProjectFile], config: &CFamilyConfig) -> Vec<TestCase> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE
        .get_or_init(|| Regex::new(r"^\s*void\s+(test_\w+)\s*\(\s*(?:void)?\s*\)").expect("static"));
    let mut tests = Vec::new();
    for file in files {
        if !config.is_test(&file.path) {
            continue;
        }
        let compiled = compiled_lines(&file.source);
        for (index, line) in file.source.split('\n').enumerate() {
            let Some(capture) = re.captures(line).filter(|_| compiled[index]) else {
                continue;
            };
            tests.push(TestCase {
                test_id: format!("{}:{}", file.path, index + 1),
                path: format!("src/{}", file.path),
                name: capture.get(1).map(|m| m.as_str()).unwrap_or("").to_string(),
                line: (index + 1) as u32,
                column: 1,
            });
        }
    }
    tests
}

/// Compiles the code of the runtime, once for a session, and gives back the
/// objects in the order to link them; `Err` is a compile that failed, or was
/// stopped.
///
/// It is not a part of the header that goes before the program: what it
/// needs of the system (`read`, `write`, `struct timespec`, all of the
/// streams of C++) would come with it, and a program may have those names.
async fn runtime_objects(
    session: &Session,
    settings: &SessionSettings,
    config: &CFamilyConfig,
    cancel: &CancellationToken,
) -> Result<(Vec<String>, f64), supervisor::ProcessResult> {
    let sources = crate::languages::packs::project_root().join("cfamily/runtime");
    let target = session.root.join("target");
    let _ = crate::exec::beneath::create_dir_all(&session.root, &target).await;
    let builds = config.runtime_code.iter().map(|code| {
        let source = sources.join(code.file);
        let object = target.join(format!("{}.o", code.file));
        let stamp_path = target.join(format!("{}.o.toolchain", code.file));
        async move {
            let stamp = runtime_stamp(code.compiler, &source);
            let path = object.to_string_lossy().into_owned();
            if is_fresh(&session.root, &object, &stamp_path, &stamp).await {
                return Ok((path, 0.0));
            }
            let _ = crate::exec::beneath::remove_file(&session.root, &stamp_path).await;
            let result = supervisor::run(
                code.compiler,
                &runtime_code_args(code, &source, &object),
                RunOptions {
                    cwd: session.root.clone(),
                    limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 256 * 1024, 1024 * 1024),
                    cancel: cancel.clone(),
                    probe_fd: false,
                    env: Vec::new(),
                    sandbox: session.sandbox(settings),
                    callbacks: StreamCallbacks::default(),
                },
            )
            .await;
            if result.exit_code != Some(0) || result.cancelled {
                return Err(result);
            }
            let _ = crate::exec::beneath::write(&session.root, &stamp_path, &stamp, None).await;
            Ok((path, result.duration_ms))
        }
    });
    let mut objects = Vec::new();
    let mut duration_ms: f64 = 0.0;
    for built in futures_util::future::join_all(builds).await {
        let (object, took) = built?;
        objects.push(object);
        duration_ms = duration_ms.max(took);
    }
    Ok((objects, duration_ms))
}

fn runtime_code_args(code: &RuntimeCode, source: &std::path::Path, object: &std::path::Path) -> Vec<String> {
    vec![
        format!("-std={}", code.std),
        "-O2".into(),
        // A loop of ours that copies bytes stays a loop: a call of `memcpy`
        // would go to the program's, when it has one.
        "-fno-builtin".into(),
        "-c".into(),
        source.to_string_lossy().into_owned(),
        "-o".into(),
        object.to_string_lossy().into_owned(),
    ]
}

/// How everything that goes into a program is compiled, and read by the
/// instrumenter (`THREAD_ARGS` there). `-pthread` also
/// changes what the compiler defines, and clang refuses a precompiled
/// header that was built without it for a program that is built with it.
fn thread_args() -> &'static [&'static str] {
    if cfg!(target_os = "linux") {
        &["-pthread"]
    } else {
        &[]
    }
}

/// What the runtime needs of the system. Before glibc 2.34 threads and
/// `dlsym` were libraries of their own; on a Mac all is in the one of the
/// system.
fn runtime_libraries() -> &'static [&'static str] {
    if cfg!(target_os = "linux") {
        &["-pthread", "-ldl", "-lm"]
    } else {
        &["-lm"]
    }
}

/// The directives that a file starts with, up to its last `#include <…>`:
/// what its precompiled header is made of. The first line that is anything
/// else but a comment or a one-line `#define` ends them, a file of the
/// project included too: what comes after it may depend on it.
///
/// The compiler reads these lines again after the precompiled header. By
/// then the headers are there, and a `#define` with the same text is no
/// redefinition.
fn leading_directives(source: &str) -> Vec<String> {
    let mut lines = Vec::new();
    let mut in_comment = false;
    for line in source.lines() {
        let mut line = line.trim();
        if in_comment {
            let Some(end) = line.find("*/") else { continue };
            in_comment = false;
            line = line[end + 2..].trim_start();
        }
        if line.starts_with("/*") {
            match line.find("*/") {
                // Something after a comment is read as anything else.
                Some(end) => line = line[end + 2..].trim_start(),
                None => {
                    in_comment = true;
                    continue;
                }
            }
        }
        if line.is_empty() || line.starts_with("//") {
            continue;
        }
        let Some(directive) = line.strip_prefix('#').map(str::trim_start) else { break };
        if let Some(header) = system_header(directive) {
            lines.push(format!("#include <{header}>"));
        } else if directive.starts_with("define ") && !line.ends_with('\\') && !line.contains("/*") {
            lines.push(line.to_string());
        } else {
            break;
        }
    }
    let last = lines.iter().rposition(|line| line.starts_with("#include"));
    lines.truncate(last.map_or(0, |last| last + 1));
    lines
}

/// The header of an `include <…>` with nothing after it but a comment.
fn system_header(directive: &str) -> Option<&str> {
    let (header, rest) = directive.strip_prefix("include")?.trim_start().strip_prefix('<')?.split_once('>')?;
    let rest = rest.trim();
    let plain = !header.is_empty() && !header.contains(['"', '\\']);
    (plain && (rest.is_empty() || rest.starts_with("//"))).then_some(header)
}

/// Every system header that the files name, wherever they do.
fn system_headers<'a>(files: impl Iterator<Item = &'a ProjectFile>) -> Vec<&'a str> {
    let mut headers: Vec<&str> = Vec::new();
    for file in files {
        for line in file.source.lines() {
            let Some(directive) = line.trim_start().strip_prefix('#') else { continue };
            let Some((header, _)) = directive
                .trim_start()
                .strip_prefix("include")
                .and_then(|rest| rest.trim_start().strip_prefix('<'))
                .and_then(|rest| rest.split_once('>'))
            else {
                continue;
            };
            if !header.is_empty() && !header.contains(['"', '\\']) && !headers.contains(&header) {
                headers.push(header);
            }
        }
    }
    headers
}

/// The precompiled headers of a run.
#[derive(Default)]
struct Precompiled {
    /// To compile with: exactly what the files start with, after the
    /// runtime's header. None when they start in different ways, for one
    /// compiler takes all of them.
    program: Option<std::path::PathBuf>,
    /// To read the program with, for its instrumenter: only the types have
    /// to be there, so it may have more headers than a file names.
    reading: Option<std::path::PathBuf>,
    duration_ms: f64,
}

/// Makes the precompiled headers of the program, or takes the ones of the
/// run before. The headers of the library are most of the work of a small
/// program: <iostream> takes 0.4 s, for the compiler and then again for the
/// instrumenter, on each run.
///
/// One that cannot be made is not there, and the caller includes the header
/// the ordinary way: a slower run beats a broken one.
async fn precompile(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    config: &CFamilyConfig,
    cancel: &CancellationToken,
) -> Precompiled {
    let mut made = Precompiled::default();
    let mut starts = snapshot
        .files
        .iter()
        .filter(|file| config.is_code(&file.path) && !config.is_test(&file.path))
        .map(|file| leading_directives(&file.source));
    let first = starts.next().unwrap_or_default();
    let common = !first.is_empty() && starts.all(|other| other == first);
    let program = common.then(|| {
        // The program's own `#define`s before its first header come before
        // ours too: they may set how all of the library is read.
        let (before, after) = first.split_at(first.iter().position(|line| line.starts_with("#include")).unwrap_or(0));
        format!("{}#include \"{}\"\n{}", lines(before), runtime_header(config).display(), lines(after))
    });
    let headers = system_headers(snapshot.files.iter().filter(|file| !config.is_test(&file.path)));
    if let Some(text) = &program {
        let (pch, took) = precompiled_header(session, settings, config, cancel, text).await;
        made.program = pch;
        made.duration_ms += took;
        if headers.iter().all(|header| first.contains(&format!("#include <{header}>"))) {
            made.reading = made.program.clone();
        }
    }
    if made.reading.is_none() && !headers.is_empty() && !cancel.is_cancelled() {
        let text: String = headers
            .iter()
            .map(|header| format!("#if __has_include(<{header}>)\n#include <{header}>\n#endif\n"))
            .collect();
        let (pch, took) = precompiled_header(session, settings, config, cancel, &text).await;
        made.reading = pch;
        made.duration_ms += took;
    }
    made
}

fn lines(lines: &[String]) -> String {
    lines.iter().flat_map(|line| [line.as_str(), "\n"]).collect()
}

/// The repository's copy, not the session's: `generated/` is written again
/// for each session, and clang refuses a precompiled header with a newer
/// file under it.
fn runtime_header(config: &CFamilyConfig) -> std::path::PathBuf {
    crate::languages::packs::project_root().join("cfamily/runtime").join(config.runtime_header)
}

/// How many precompiled headers a session keeps. One of C++ takes 20 MB; a
/// line of includes that is being written makes one for each pause.
const KEPT_HEADERS: usize = 4;

/// The precompiled header of `text`, from the session's `target/` when it
/// is there, and how long it took to make.
async fn precompiled_header(
    session: &Session,
    settings: &SessionSettings,
    config: &CFamilyConfig,
    cancel: &CancellationToken,
    text: &str,
) -> (Option<std::path::PathBuf>, f64) {
    use std::hash::{Hash, Hasher};
    let mut hasher = std::hash::DefaultHasher::new();
    (config.compiler, config.std, text).hash(&mut hasher);
    let target = session.root.join("target");
    if crate::exec::beneath::create_dir_all(&session.root, &target).await.is_err() {
        return (None, 0.0);
    }
    let header = target.join(format!("headers-{:016x}.h", hasher.finish()));
    let pch = header.with_extension("h.pch");
    let stamp_path = header.with_extension("h.pch.toolchain");
    // A persistent workspace outlives upgrades of clang, which refuses the
    // PCH of another one with an error that names no line of the program.
    let stamp = format!("{}\n{text}", runtime_stamp(config.compiler, &runtime_header(config)));
    if is_fresh(&session.root, &pch, &stamp_path, &stamp).await {
        let touched = stamp_path.clone();
        // The ones used last are the ones to keep.
        let _ = tokio::task::spawn_blocking(move || {
            use std::os::unix::fs::OpenOptionsExt;
            let mut options = std::fs::File::options();
            options.append(true).custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK);
            options.open(touched)?.set_modified(std::time::SystemTime::now())
        })
        .await;
        return (Some(pch), 0.0);
    }
    // A cancelled or failed build can leave a partial PCH: never with the
    // stamp of an old success next to it.
    let _ = crate::exec::beneath::remove_file(&session.root, &stamp_path).await;
    drop_old_headers(&session.root, &target).await;
    if crate::exec::beneath::write(&session.root, &header, text, None).await.is_err() {
        return (None, 0.0);
    }
    let mut args = vec![
        format!("-std={}", config.std),
        "-g".into(),
        "-O0".into(),
        "-x".into(),
        config.header_language.into(),
        header.to_string_lossy().into_owned(),
        "-o".into(),
        pch.to_string_lossy().into_owned(),
    ];
    args.extend(thread_args().iter().map(|arg| arg.to_string()));
    let result = supervisor::run(
        config.compiler,
        &args,
        RunOptions {
            cwd: session.root.clone(),
            limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 256 * 1024, 1024 * 1024),
            cancel: cancel.clone(),
            probe_fd: false,
            env: Vec::new(),
            sandbox: session.sandbox(settings),
            callbacks: StreamCallbacks::default(),
        },
    )
    .await;
    if result.exit_code != Some(0) || result.cancelled {
        return (None, result.duration_ms);
    }
    let _ = crate::exec::beneath::write(&session.root, &stamp_path, &stamp, None).await;
    (Some(pch), result.duration_ms)
}

/// Makes room for one more precompiled header, and takes away what older
/// versions of Atomis left. Only files with the names of ours.
async fn drop_old_headers(root: &std::path::Path, target: &std::path::Path) {
    let Ok(mut entries) = tokio::fs::read_dir(target).await else { return };
    let mut kept = Vec::new();
    while let Ok(Some(entry)) = entries.next_entry().await {
        let name = entry.file_name().to_string_lossy().into_owned();
        if name.starts_with("atomis_runtime.h") && name.contains("-runtime.pch") {
            let _ = crate::exec::beneath::remove_file(root, &entry.path()).await;
        } else if name.starts_with("headers-") && name.ends_with(".h") {
            let stamp = entry.path().with_extension("h.pch.toolchain");
            let used = tokio::fs::metadata(&stamp).await.and_then(|meta| meta.modified()).ok();
            kept.push((used, entry.path()));
        }
    }
    kept.sort();
    let extra = (kept.len() + 1).saturating_sub(KEPT_HEADERS);
    for (_, header) in kept.into_iter().take(extra) {
        drop_header(root, &header.with_extension("h.pch")).await;
    }
}

/// Takes a precompiled header away, its stamp first.
async fn drop_header(root: &std::path::Path, pch: &std::path::Path) {
    for path in [pch.with_extension("pch.toolchain"), pch.to_path_buf(), pch.with_extension("")] {
        let _ = crate::exec::beneath::remove_file(root, &path).await;
    }
}

/// `-fuse-ld=lld` when lld is installed: it links a session's program in
/// ~25 ms where the system linker takes ~40, on every run. Looked up once;
/// without it clang uses its default linker as before.
fn linker_args() -> &'static [&'static str] {
    static LLD: std::sync::OnceLock<bool> = std::sync::OnceLock::new();
    let available = *LLD.get_or_init(|| {
        std::env::var_os("PATH").is_some_and(|path| {
            std::env::split_paths(&path).any(|dir| dir.join("ld.lld").is_file())
        })
    });
    if available {
        &["-fuse-ld=lld"]
    } else {
        &[]
    }
}

/// Whether clang refused a precompiled header rather than the program.
fn pch_is_stale(stderr: &str) -> bool {
    stderr.contains("has been modified since the precompiled header")
        || stderr.contains("PCH file")
        || stderr.contains("precompiled header")
        || stderr.contains("in precompiled file")
}

/// Whether what was built is there, and from what `stamp` says.
async fn is_fresh(root: &std::path::Path, built: &std::path::Path, stamp_path: &std::path::Path, stamp: &str) -> bool {
    tokio::fs::metadata(built).await.is_ok_and(|meta| meta.is_file())
        && crate::exec::beneath::read_text(root, stamp_path).await.is_ok_and(|stored| stored == stamp)
}

/// Identity of the compiler binary itself (size + mtime of what PATH
/// resolves), so an upgraded clang invalidates PCHs without a per-run
/// `--version` probe eating the time the PCH exists to save.
fn compiler_stamp(compiler: &str) -> String {
    let resolved = std::env::var_os("PATH").and_then(|path| {
        std::env::split_paths(&path)
            .map(|dir| dir.join(compiler))
            .find(|candidate| candidate.is_file())
    });
    match resolved.and_then(|p| std::fs::metadata(p).ok()) {
        Some(meta) => {
            let modified = meta
                .modified()
                .ok()
                .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
                .map(|d| d.as_secs())
                .unwrap_or(0);
            format!("{}:{}", meta.len(), modified)
        }
        None => "unknown".to_string(),
    }
}

/// What a file built from the runtime depends on. The PCH records the path
/// of its header, and a persistent workspace can outlive that path when
/// Atomis moves between an AppImage and a repository/service install, so the
/// path belongs in the stamp alongside the compiler's identity; and so does
/// every file of the runtime, for they include each other.
fn runtime_stamp(compiler: &str, file: &std::path::Path) -> String {
    let file = std::fs::canonicalize(file).unwrap_or_else(|_| file.to_path_buf());
    let mut stamp = format!("{} {}\n{}", compiler_stamp(compiler), thread_args().join(" "), file.display());
    for name in RUNTIME_SOURCES {
        let meta = std::fs::metadata(file.with_file_name(name)).ok();
        let modified = meta
            .as_ref()
            .and_then(|meta| meta.modified().ok())
            .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
            .map_or(0, |time| time.as_nanos());
        stamp.push_str(&format!("\n{name}:{}:{modified}", meta.map_or(0, |meta| meta.len())));
    }
    stamp
}

/// What clang reported, read against the project.
pub struct ClangDiagnostics {
    pub diagnostics: Vec<AppDiagnostic>,
    /// Some error or warning was reported in a file outside the project
    /// (a system header, mostly): its list entry, if any, is a pointer into
    /// the user's code, and the full report says the rest — the candidate
    /// notes that explain a template error live only there.
    pub outside_project: bool,
}

impl ClangDiagnostics {
    /// Whether the raw compiler output should be shown too.
    pub fn show_raw(&self) -> bool {
        self.diagnostics.is_empty() || self.outside_project
    }
}

/// `a/b/../c` → `a/c`: clang names libstdc++ headers through the driver's
/// directory (`/usr/bin/../lib64/gcc/…/../../../../include/c++/16/vector`).
fn lexically_normal(path: &str) -> String {
    let mut parts: Vec<&str> = Vec::new();
    for part in path.split('/') {
        match part {
            "." => {}
            ".." if parts.last().is_some_and(|last| !last.is_empty() && *last != "..") => {
                parts.pop();
            }
            _ => parts.push(part),
        }
    }
    parts.join("/")
}

/// Reads clang's diagnostics into the project's files.
///
/// An error inside a header (`std::sort` on a type without `<`: every error
/// is in `stl_heap.h`) used to keep the header's line number and no path —
/// which the UI reads as "the entry file", so it pointed at `main.cpp:237`.
/// Such an error now lands where the user's code is involved: the
/// `note: in instantiation of … requested here` in the project, else the
/// project line whose `#include` led there, with the header's own location
/// kept in the message. One with neither is left to the raw output.
pub fn parse_clang_diagnostics(stderr: &str, root: &std::path::Path, files: &[ProjectFile]) -> ClangDiagnostics {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| {
        Regex::new(r"^(.+?):(\d+):(\d+): (error|warning|fatal error|note): (.+)$").expect("static")
    });
    static INCLUDED: OnceLock<Regex> = OnceLock::new();
    let included = INCLUDED.get_or_init(|| {
        Regex::new(r"^(?:In file included from|\s+from) (.+?):(\d+)[:,]$").expect("static")
    });
    let lines: Vec<&str> = stderr.split('\n').map(|line| line.trim_end_matches('\r')).collect();
    let project = crate::languages::common::ProjectPaths::new(root, files);
    let mut diagnostics = Vec::new();
    let mut outside_project = false;
    for (index, line) in lines.iter().enumerate() {
        let Some(capture) = re.captures(line.trim()) else {
            continue;
        };
        let severity_text = capture.get(4).map_or("error", |m| m.as_str());
        if severity_text == "note" {
            continue;
        }
        let file = capture.get(1).map_or("", |m| m.as_str());
        let line_number = capture.get(2).and_then(|m| m.as_str().parse().ok()).unwrap_or(1);
        let column = capture.get(3).and_then(|m| m.as_str().parse().ok()).unwrap_or(1);
        let message = capture.get(5).map_or("", |m| m.as_str());
        let located = match project.file(file) {
            Some(path) => Some((path, line_number, column, message.to_string())),
            None => {
                outside_project = true;
                // The notes that follow, up to the next diagnostic: the
                // instantiation the user's code requested, else any note
                // in the project.
                let mut notes = lines[index + 1..]
                    .iter()
                    .map_while(|next| match re.captures(next.trim()) {
                        Some(note) if note.get(4).is_some_and(|m| m.as_str() != "note") => None,
                        other => Some(other),
                    })
                    .flatten()
                    .filter_map(|note| {
                        let path = project.file(note.get(1)?.as_str())?;
                        let line = note.get(2)?.as_str().parse().ok()?;
                        let column = note.get(3)?.as_str().parse().ok()?;
                        Some((path, line, column, note.get(5)?.as_str().contains("requested here")))
                    })
                    .collect::<Vec<_>>();
                notes.sort_by_key(|note| !note.3);
                let from_note = notes.into_iter().next().map(|(path, line, column, _)| (path, line, column));
                // Else the include chain printed just above it, nearest first.
                let from_include = || {
                    lines[..index]
                        .iter()
                        .rev()
                        .map_while(|previous| included.captures(previous))
                        .find_map(|include| {
                            let path = project.file(include.get(1)?.as_str())?;
                            Some((path, include.get(2)?.as_str().parse().ok()?, 1))
                        })
                };
                from_note.or_else(from_include).map(|(path, user_line, user_column)| {
                    let header = lexically_normal(&file.replace('\\', "/"));
                    (path, user_line, user_column, format!("{message} (in {header}:{line_number}:{column})"))
                })
            }
        };
        let Some((path, line, column, message)) = located else {
            continue;
        };
        diagnostics.push(AppDiagnostic {
            message,
            path: Some(path),
            severity: if severity_text == "warning" {
                Severity::Warning
            } else {
                Severity::Error
            },
            line,
            column,
            end_line: None,
            end_column: None,
            code: None,
            source: Some("clang".to_string()),
        });
    }
    ClangDiagnostics {
        diagnostics: dedupe_diagnostics(diagnostics),
        outside_project,
    }
}

/// The tests did not build, so none ran: that is always a problem of some
/// line, or a summary of 0 passed and 0 failed looks as if all was well.
fn tests_not_built(mut diagnostics: Vec<AppDiagnostic>, stderr: &str, catalog: &[TestCase]) -> RunnerEvent {
    if !diagnostics.iter().any(|one| matches!(one.severity, Severity::Error)) {
        let lines = || stderr.lines().map(str::trim).filter(|line| !line.is_empty());
        let reason = lines()
            .find(|line| line.contains("error:"))
            .or_else(|| lines().next())
            .unwrap_or("the compiler did not say why");
        diagnostics.push(AppDiagnostic {
            message: format!("The tests did not build, so none ran: {}", reason.chars().take(400).collect::<String>()),
            path: catalog.first().map(|test| test.path.clone()),
            severity: Severity::Error,
            line: catalog.first().map_or(1, |test| test.line),
            column: 1,
            end_line: None,
            end_column: None,
            code: None,
            source: Some("clang".to_string()),
        });
    }
    RunnerEvent::Diagnostic { owner: "compiler".to_string(), diagnostics }
}

/// Generates the test main translation unit. It runs the tests in order,
/// from the one its argument names: see [`run_tests`].
///
/// It calls nothing that a program is likely to have a function of its own
/// for (`write`, `strlen`): the linker would give it the program's.
pub fn build_test_main(tests: &[TestCase], config: &CFamilyConfig) -> String {
    let declarations: String = tests
        .iter()
        .map(|test| {
            if config.language == Language::C {
                format!("void {}(void);", test.name)
            } else {
                format!("void {}();", test.name)
            }
        })
        .collect::<Vec<_>>()
        .join("\n");
    let entries: String = tests
        .iter()
        .map(|test| format!("\t{{\"{}\", {}}},", test.name, test.name))
        .collect::<Vec<_>>()
        .join("\n");
    format!(
        r#"#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <dlfcn.h>
#include <stdio.h>
#include <time.h>
#include <unistd.h>

{declarations}

struct __atomis_test {{
	const char *name;
	void (*fn)(void);
}};

static struct __atomis_test __atomis_tests[] = {{
{entries}
}};

typedef ssize_t (*__atomis_writer)(int, const void *, size_t);

static void __atomis_write(const char *record, int length) {{
	__atomis_writer writer = (__atomis_writer)dlsym(RTLD_NEXT, "write");
	ssize_t written = (writer ? writer : write)(3, record, (size_t)length);
	(void)written;
}}

static long long __atomis_now(void) {{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return (long long)ts.tv_sec * 1000000000LL + ts.tv_nsec;
}}

int main(int argc, char **argv) {{
	char record[512];
	int total = (int)(sizeof __atomis_tests / sizeof __atomis_tests[0]);
	int first = 0;
	for (const char *digit = argc > 1 ? argv[1] : ""; *digit != '\0'; digit++)
		first = first * 10 + (*digit - '0');
	for (int index = first; index < total; index++) {{
		__atomis_write(record, snprintf(record, sizeof record,
			"{{\"protocolVersion\":1,\"kind\":\"test_start\",\"index\":%d,\"name\":\"%.300s\"}}\n",
			index, __atomis_tests[index].name));
		long long started = __atomis_now();
		__atomis_tests[index].fn();
		long long elapsed = __atomis_now() - started;
		__atomis_write(record, snprintf(record, sizeof record,
			"{{\"protocolVersion\":1,\"kind\":\"test_result\",\"index\":%d,\"status\":\"passed\",\"durationNs\":%lld,\"name\":\"%.300s\"}}\n",
			index, elapsed, __atomis_tests[index].name));
	}}
	return 0;
}}
"#
    )
}

/// What of the runtime goes into a program.
#[derive(Clone, Copy)]
struct Runtime<'a> {
    /// Its header, precompiled with the ones of the program.
    header: Option<&'a std::path::Path>,
    objects: &'a [String],
}

/// Builds what is in `generated/`.
async fn compile(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: &CancellationToken,
    (config, runtime): (&CFamilyConfig, Runtime<'_>),
    events: Events,
    mut metrics: RunResult,
) -> Result<(std::path::PathBuf, RunResult), BuildFailed> {
    let emit = |event: RunnerEvent| {
        let _ = events.send(event);
    };
    let code_files: Vec<&ProjectFile> = snapshot
        .files
        .iter()
        .filter(|f| config.is_code(&f.path) && !config.is_test(&f.path))
        .collect();
    let executable = session
        .root
        .join("target")
        .join(format!("{}-bin", lang_flag(config)));
    let compile_with = |pch: Option<&std::path::Path>| {
        let mut compile_args = vec![format!("-std={}", config.std), "-g".into(), "-O0".into()];
        match pch {
            Some(pch) => {
                compile_args.push("-include-pch".into());
                compile_args.push(pch.to_string_lossy().into_owned());
            }
            None => {
                compile_args.push("-include".into());
                compile_args.push(
                    session
                        .root
                        .join("generated")
                        .join(config.runtime_header)
                        .to_string_lossy()
                        .into_owned(),
                );
            }
        }
        compile_args.extend(runtime.objects.iter().cloned());
        for file in &code_files {
            compile_args.push(
                session
                    .root
                    .join("generated")
                    .join(&file.path)
                    .to_string_lossy()
                    .into_owned(),
            );
        }
        compile_args.extend(linker_args().iter().map(|arg| arg.to_string()));
        compile_args.push("-o".into());
        compile_args.push(executable.to_string_lossy().into_owned());
        compile_args.extend(runtime_libraries().iter().map(|arg| arg.to_string()));
        let options = RunOptions {
            cwd: session.root.clone(),
            limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 512 * 1024, 1024 * 1024),
            cancel: cancel.clone(),
            probe_fd: false,
            env: Vec::new(),
            sandbox: session.sandbox(settings),
            callbacks: StreamCallbacks::default(),
        };
        async move { supervisor::run(config.compiler, &compile_args, options).await }
    };
    // The attempt before this one may have dropped it.
    let header = runtime.header.filter(|header| header.exists());
    let mut compile = compile_with(header).await;
    // A system header updated under a persistent workspace (a libc or
    // libstdc++ upgrade without a clang one) makes clang refuse the PCH;
    // its stamp only knows the compiler. Drop it and compile with the
    // header itself — the next run rebuilds it.
    if let Some(stale) = header.filter(|_| compile.exit_code != Some(0) && pch_is_stale(&compile.stderr)) {
        drop_header(&session.root, stale).await;
        let retry = compile_with(None).await;
        compile = supervisor::ProcessResult { duration_ms: compile.duration_ms + retry.duration_ms, ..retry };
    }
    metrics.compilation_ms += compile.duration_ms;
    let failed = |outcome| BuildFailed { outcome, errors: compile.stderr.clone() };
    if compile.cancelled || cancel.is_cancelled() {
        return Err(failed(cancelled_outcome(metrics, "superseded")));
    }
    let mut compile_diagnostics = parse_clang_diagnostics(&compile.stderr, &session.root, &snapshot.files);
    editor_columns(&mut compile_diagnostics.diagnostics, &session.root, &snapshot.files, ColumnUnit::Bytes, true);
    emit(RunnerEvent::Diagnostic {
        owner: "compiler".to_string(),
        diagnostics: compile_diagnostics.diagnostics.clone(),
    });
    if compile.exit_code != Some(0) || compile.limit.is_some() {
        if compile_diagnostics.show_raw() {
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
    Ok((executable, metrics))
}

pub async fn run(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    cancel: CancellationToken,
    events: Events,
    config: CFamilyConfig,
) -> RunnerOutcome {
    let mut metrics = RunResult::default();
    let emit = |event: RunnerEvent| {
        let _ = events.send(event);
    };

    emit(RunnerEvent::State(RunState::Instrumenting));
    let test_catalog = discover_cfamily_tests(&snapshot.files, &config);
    emit(RunnerEvent::TestCatalog(test_catalog.clone()));
    let _ = reset_generated(&session.root).await;
    let (headers, objects) = tokio::join!(
        precompile(session, snapshot, settings, &config, &cancel),
        runtime_objects(session, settings, &config, &cancel),
    );
    if cancel.is_cancelled() {
        return cancelled_outcome(metrics, "superseded");
    }
    let instrumenter = packs::instrumenter_path(config.language);
    let lang_flag = lang_flag(&config);
    let outcome = instrument_files(
        session,
        snapshot,
        settings,
        &cancel,
        &events,
        InstrumentConfig {
            source_name: "clive-instrument",
            instruments: &|path| config.is_code(path) && !config.is_test(path),
            command: "node".to_string(),
            command_prefix_args: vec![
                instrumenter.to_string_lossy().into_owned(),
                "--lang".to_string(),
                lang_flag.to_string(),
            ],
            extra_args: &|_| match &headers.reading {
                Some(pch) => vec!["--pch".to_string(), pch.to_string_lossy().into_owned()],
                None => Vec::new(),
            },
            timeout_ms: 15_000,
            // Its own worker per session, inside the session's sandbox:
            // the instrumenter runs clang on the user's file.
            worker: Some(crate::languages::instrument_worker::WorkerSpec {
                program: "node".to_string(),
                script: packs::project_root().join("cfamily/instrumenter/worker.mjs"),
                per_session: true,
                lang: Some(lang_flag),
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

    emit(RunnerEvent::State(RunState::Compiling));
    let (objects, objects_ms) = match objects {
        Ok(built) => built,
        Err(failed) if failed.cancelled || cancel.is_cancelled() => return cancelled_outcome(metrics, "superseded"),
        Err(failed) => {
            emit(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: format!("Atomis could not compile its own runtime with this {}:\n{}", config.compiler, failed.stderr),
                category: OutputCategory::Error,
                source_location: None,
            });
            metrics.compilation_ms = failed.duration_ms;
            metrics.exit_code = failed.exit_code;
            metrics.signal = failed.signal.clone();
            metrics.timed_out = failed.timed_out;
            metrics.reason = Some(compile_failure_reason(&failed));
            return RunnerOutcome { result: metrics, terminal_state: TerminalState::CompileError };
        }
    };
    // Building the headers counts as compiling: it is time the person waits.
    metrics.compilation_ms = headers.duration_ms.max(objects_ms);
    let runtime = Runtime { header: headers.program.as_deref(), objects: &objects };
    let built = fallback::build(session, snapshot, &cancel, &events, metrics, |events, metrics| {
        compile(session, snapshot, settings, &cancel, (&config, runtime), events, metrics)
    })
    .await;
    let (executable, mut metrics) = match built {
        Ok(built) => built,
        Err(outcome) => return outcome,
    };

    emit(RunnerEvent::State(RunState::Running));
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
        let location =
            crash_location(&result.stderr, &session.root, &snapshot.files, "c|cpp|cc|h|hpp");
        emit(RunnerEvent::Diagnostic {
            owner: "runtime".to_string(),
            diagnostics: vec![AppDiagnostic {
                message: "Program crashed or exited abnormally".to_string(),
                path: location.as_ref().map(|(path, _, _)| path.clone()),
                severity: Severity::Error,
                line: location.as_ref().map_or(1, |(_, line, _)| *line),
                column: 1,
                end_line: None,
                end_column: None,
                code: None,
                source: Some("runtime".to_string()),
            }],
        });
        run_tests(session, snapshot, settings, &test_catalog, &cancel, &events, &config).await;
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
    run_tests(session, snapshot, settings, &test_catalog, &cancel, &events, &config).await;
    RunnerOutcome {
        result: metrics,
        terminal_state: TerminalState::Succeeded,
    }
}

async fn run_tests(
    session: &Session,
    snapshot: &Snapshot,
    settings: &SessionSettings,
    catalog: &[TestCase],
    cancel: &CancellationToken,
    events: &Events,
    config: &CFamilyConfig,
) {
    if catalog.is_empty() || cancel.is_cancelled() {
        return;
    }
    let _ = events.send(RunnerEvent::State(RunState::Testing));
    let lang_flag = lang_flag(config);
    let test_main_path = session.root.join("generated").join(config.test_main_name);
    let _ = crate::exec::beneath::write(&session.root, &test_main_path, build_test_main(catalog, config), None).await;
    // The run's snapshot, not `session.current()`: an edit landing during
    // the Running phase must not swap the file list under a catalog whose
    // ids were already announced for the old one.
    let test_sources: Vec<&ProjectFile> = snapshot
        .files
        .iter()
        .filter(|f| config.is_test(&f.path))
        .collect();
    let empty_summary = |duration: f64| RunnerEvent::TestSummary {
        passed: 0,
        failed: 0,
        skipped: 0,
        leaked: 0,
        duration_ms: duration,
    };
    let built = compile_objects(ObjectBuild {
        compiler: config.compiler.to_string(),
        std: config.std,
        root: session.root.clone(),
        sources: snapshot
            .files
            .iter()
            .filter(|f| config.is_code(&f.path) && !config.is_test(&f.path))
            .map(|f| session.root.join("src").join(&f.path))
            .collect(),
        object_dir: session.root.join("target").join(format!("{lang_flag}-obj")),
        sandbox: session.sandbox(settings),
        cancel: cancel.clone(),
    })
    .await;
    let objects = match built {
        ObjectsBuilt::Ready(objects) => objects,
        ObjectsBuilt::Cancelled => return,
        ObjectsBuilt::Failed(compile) => {
            let mut parsed = parse_clang_diagnostics(&compile.stderr, &session.root, &snapshot.files);
            // The test build compiles `src/` itself, not the instrumented copy.
            editor_columns(&mut parsed.diagnostics, &session.root, &snapshot.files, ColumnUnit::Bytes, false);
            if parsed.show_raw() {
                let _ = events.send(RunnerEvent::Output {
                    stream: Stream::Stderr,
                    chunk: compile.stderr.clone(),
                    category: OutputCategory::Error,
                    source_location: None,
                });
            }
            let _ = events.send(tests_not_built(parsed.diagnostics, &compile.stderr, catalog));
            let _ = events.send(empty_summary(compile.duration_ms));
            return;
        }
    };
    let test_executable = session
        .root
        .join("target")
        .join(format!("{lang_flag}-test-bin"));
    let mut link_args: Vec<String> = vec![
        format!("-std={}", config.std),
        "-g".into(),
        "-O0".into(),
    ];
    link_args.extend(objects);
    for file in &test_sources {
        link_args.push(
            session
                .root
                .join("src")
                .join(&file.path)
                .to_string_lossy()
                .into_owned(),
        );
    }
    link_args.push(test_main_path.to_string_lossy().into_owned());
    link_args.extend(linker_args().iter().map(|arg| arg.to_string()));
    link_args.push("-o".into());
    link_args.push(test_executable.to_string_lossy().into_owned());
    link_args.extend(runtime_libraries().iter().map(|arg| arg.to_string()));
    let link = supervisor::run(
        config.compiler,
        &link_args,
        RunOptions {
            cwd: session.root.clone(),
            limits: ProcessLimits::new(COMPILE_TIMEOUT_MS, 256 * 1024, 1024 * 1024),
            cancel: cancel.clone(),
            probe_fd: false,
            env: Vec::new(),
            sandbox: session.sandbox(settings),
            callbacks: StreamCallbacks::default(),
        },
    )
    .await;
    if link.cancelled || cancel.is_cancelled() {
        return;
    }
    if link.exit_code != Some(0) {
        let mut parsed = parse_clang_diagnostics(&link.stderr, &session.root, &snapshot.files);
        editor_columns(&mut parsed.diagnostics, &session.root, &snapshot.files, ColumnUnit::Bytes, false);
        if parsed.show_raw() {
            let _ = events.send(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: link.stderr.clone(),
                category: OutputCategory::Error,
                source_location: None,
            });
        }
        let _ = events.send(tests_not_built(parsed.diagnostics, &link.stderr, catalog));
        let _ = events.send(empty_summary(link.duration_ms));
        return;
    }

    run_test_binary(session, settings, catalog, cancel, events, &test_executable).await;
}

/// How a process ended, for a test that ended with it.
fn ending(execution: &supervisor::ProcessResult) -> String {
    match (&execution.signal, execution.exit_code) {
        (Some(signal), _) => format!("with {signal}"),
        (None, Some(code)) => format!("with code {code}"),
        (None, None) => "early".to_string(),
    }
}

/// Runs the tests of `catalog`, which are the ones of the binary in the
/// same order.
///
/// They share a process, as they always did. One that takes it down (a
/// failed assert, a bad pointer, an `exit`) is a failed test, and another
/// process goes on with the one after it. All of them share one time.
async fn run_test_binary(
    session: &Session,
    settings: &SessionSettings,
    catalog: &[TestCase],
    cancel: &CancellationToken,
    events: &Events,
    test_executable: &std::path::Path,
) {
    #[derive(Default)]
    struct TestState {
        running: Option<usize>,
        passed: u32,
        failed: u32,
        /// What the running test wrote to stderr.
        stderr: String,
        reported: std::collections::HashSet<String>,
    }
    let state = Arc::new(StdMutex::new(TestState::default()));
    let timeout_ms = ProcessLimits::for_test_runner(settings.timeout_ms).timeout_ms;
    let mut duration_ms = 0.0;
    let mut first = 0;
    loop {
        let reader_state = Arc::clone(&state);
        let mut reader = TestReader::new(Box::new(move |event| {
            let mut state = reader_state.lock().expect("cfamily test state");
            match event {
                RawTestEvent::TestStart { index, .. } => {
                    state.running = Some(index as usize);
                    state.stderr.clear();
                }
                RawTestEvent::TestResult { index, status, duration_ns, .. } => {
                    state.running = None;
                    state.stderr.clear();
                    let Some(test) = catalog.get(index as usize) else { return };
                    // A child that the test forked and that came back out of
                    // it runs the rest too: each test has one result.
                    if !state.reported.insert(test.test_id.clone()) {
                        return;
                    }
                    let passed = matches!(status, RawTestStatus::Passed);
                    if passed {
                        state.passed += 1;
                    } else {
                        state.failed += 1;
                    }
                    let _ = events.send(RunnerEvent::TestResult {
                        test_id: Some(test.test_id.clone()),
                        name: test.name.clone(),
                        status: if passed { TestStatus::Passed } else { TestStatus::Failed },
                        duration_ms: duration_ns / 1_000_000.0,
                        message: None,
                    });
                }
                RawTestEvent::TestSummary { .. } => {}
            }
        }));
        let stderr_state = Arc::clone(&state);
        let execution = {
            let mut limits = ProcessLimits::for_test_runner(settings.timeout_ms);
            limits.timeout_ms = timeout_ms.saturating_sub(duration_ms as u64).max(1);
            let reader = &mut reader;
            supervisor::run(
                &test_executable.to_string_lossy(),
                &[first.to_string()],
                RunOptions {
                    cwd: session.root.join("src"),
                    limits,
                    cancel: cancel.clone(),
                    probe_fd: true,
                    env: Vec::new(),
                    sandbox: session.program_sandbox(settings),
                    callbacks: StreamCallbacks {
                        stdout: None,
                        stderr: Some(Box::new(move |chunk: &str| {
                            stderr_state.lock().expect("cfamily stderr").stderr.push_str(chunk);
                        })),
                        probe: Some(Box::new(move |chunk: &[u8]| reader.push(chunk))),
                        probe_capped: None,
                        quiet: None,
                    },
                },
            )
            .await
        };
        reader.end();
        let read_error = reader.error.take();
        drop(reader);
        duration_ms += execution.duration_ms;
        if execution.cancelled || cancel.is_cancelled() {
            return;
        }
        let state = &mut *state.lock().expect("cfamily test state");
        let stopped = state.running.take().and_then(|index| Some((index, catalog.get(index)?)));
        if let Some((_, test)) = stopped {
            let mut said = std::mem::take(&mut state.stderr);
            let how = format!("The test ended the program {}", ending(&execution));
            let whole = if execution.timed_out {
                execution.stderr.clone()
            } else {
                // Under what it wrote: a bad pointer says nothing of its own.
                if !said.trim().is_empty() {
                    said = format!("{}\n{how}", said.trim_end());
                }
                format!("{}\n{how}", execution.stderr.trim_end())
            };
            state.failed += report_aborted_tests(
                vec![test.name.clone()],
                &mut said,
                &whole,
                execution.timed_out,
                events,
                &|_| Some((test.test_id.clone(), test.name.clone())),
                &mut state.reported,
            );
        }
        if execution.timed_out {
            state.failed +=
                crate::languages::common::report_timed_out_remainder(catalog, &mut state.reported, events);
        }
        if let Some(limit) = execution.limit {
            state.failed +=
                crate::languages::common::report_limit_remainder(limit, catalog, &mut state.reported, events);
        }
        if let Some(message) = &read_error {
            let _ = events.send(RunnerEvent::Output {
                stream: Stream::Stderr,
                chunk: format!("test channel error: {message}\n"),
                category: OutputCategory::Error,
                source_location: None,
            });
        }
        let complete = !execution.timed_out && execution.limit.is_none() && read_error.is_none();
        // Always further on, whatever the program wrote on that channel.
        if let Some((index, _)) = stopped.filter(|(index, _)| complete && *index >= first && index + 1 < catalog.len()) {
            first = index + 1;
            continue;
        }
        // The process ended with no test running: before the first one (a
        // constructor), or between two.
        for test in catalog {
            if !state.reported.insert(test.test_id.clone()) {
                continue;
            }
            state.failed += 1;
            let why = format!("not run: the tests ended {}\n{}", ending(&execution), execution.stderr.trim());
            let _ = events.send(RunnerEvent::TestResult {
                test_id: Some(test.test_id.clone()),
                name: test.name.clone(),
                status: TestStatus::Failed,
                duration_ms: 0.0,
                message: crate::languages::common::aborted_message(&why, ""),
            });
        }
        let _ = events.send(RunnerEvent::TestSummary {
            passed: state.passed,
            failed: state.failed,
            skipped: 0,
            leaked: 0,
            duration_ms,
        });
        return;
    }
}

#[cfg(test)]
mod clang_diagnostic_tests {
    use super::*;
    use std::path::Path;

    fn files(paths: &[&str]) -> Vec<ProjectFile> {
        paths
            .iter()
            .map(|path| ProjectFile { path: path.to_string(), uri: String::new(), source: String::new() })
            .collect()
    }

    /// The first 40 lines of clang++ 22 on `struct P{int x;};
    /// std::vector<P> v{{1},{2}}; std::sort(v.begin(), v.end());`, the
    /// session root rewritten to `/ws`. Every error is in a libstdc++ header.
    const SORT_WITHOUT_LESS: &str = r#"In file included from /ws/generated/main.cpp:2:
In file included from /usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/algorithm:63:
In file included from /usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_algo.h:61:
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_heap.h:237:8: error: no matching function for call to object of type 'std::less<void>'
  237 |           if (__comp(*(__first + __secondChild),
      |               ^~~~~~
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_heap.h:357:9: note: in instantiation of function template specialization 'std::__adjust_heap<__gnu_cxx::__normal_iterator<P *, std::vector<P>>, long, P, std::less<void>>' requested here
  357 |           std::__adjust_heap(__first, __parent, __len, _GLIBCXX_MOVE(__value),
      |                ^
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_algo.h:1593:12: note: in instantiation of function template specialization 'std::__make_heap<__gnu_cxx::__normal_iterator<P *, std::vector<P>>, std::less<void>>' requested here
 1593 |       std::__make_heap(__first, __middle, __comp);
      |            ^
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_algo.h:1876:12: note: in instantiation of function template specialization 'std::__heap_select<__gnu_cxx::__normal_iterator<P *, std::vector<P>>, std::less<void>>' requested here
 1876 |       std::__heap_select(__first, __middle, __last, __comp);
      |            ^
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_algo.h:1892:13: note: in instantiation of function template specialization 'std::__partial_sort<__gnu_cxx::__normal_iterator<P *, std::vector<P>>, std::less<void>>' requested here
 1892 |               std::__partial_sort(__first, __last, __last, __comp);
      |                    ^
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_algo.h:1913:9: note: in instantiation of function template specialization 'std::__introsort_loop<__gnu_cxx::__normal_iterator<P *, std::vector<P>>, long, std::less<void>>' requested here
 1913 |           std::__introsort_loop(__first, __last,
      |                ^
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_algo.h:4817:12: note: in instantiation of function template specialization 'std::__sort<__gnu_cxx::__normal_iterator<P *, std::vector<P>>, std::less<void>>' requested here
 4817 |       std::__sort(__first, __last, __gnu_cxx::__ops::less());
      |            ^
/ws/generated/main.cpp:6:35: note: in instantiation of function template specialization 'std::sort<__gnu_cxx::__normal_iterator<P *, std::vector<P>>>' requested here
    6 |   std::vector<P> v{{1},{2}}; std::sort(v.begin(), v.end());
      |                                   ^
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_function.h:598:2: note: candidate template ignored: substitution failure [with _Tp = P &, _Up = P &]: invalid operands to binary expression ('P' and 'P')
  598 |         operator()(_Tp&& __t, _Up&& __u) const
      |         ^
  599 |         noexcept(noexcept(std::forward<_Tp>(__t) < std::forward<_Up>(__u)))
  600 |         -> decltype(std::forward<_Tp>(__t) < std::forward<_Up>(__u))
      |                                            ~
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_function.h:615:2: note: candidate template ignored: could not match '_Tp *' against 'P'
  615 |         operator()(_Tp* __t, _Up* __u) const noexcept
      |         ^
In file included from /ws/generated/main.cpp:2:
In file included from /usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/algorithm:63:
In file included from /usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_algo.h:61:
/usr/bin/../lib64/gcc/x86_64-pc-linux-gnu/16/../../../../include/c++/16/bits/stl_heap.h:147:15: error: no matching function for call to object of type 'std::less<void>'
"#;

    #[test]
    fn a_header_error_lands_on_the_line_that_instantiated_it() {
        let parsed = parse_clang_diagnostics(SORT_WITHOUT_LESS, Path::new("/ws"), &files(&["main.cpp"]));
        assert!(parsed.outside_project);
        assert!(parsed.show_raw(), "the full report carries the candidate notes");
        let first = &parsed.diagnostics[0];
        assert_eq!(first.path.as_deref(), Some("src/main.cpp"));
        assert_eq!((first.line, first.column), (6, 35), "the std::sort call, not stl_heap.h:237");
        assert!(
            first.message.ends_with("(in /usr/include/c++/16/bits/stl_heap.h:237:8)"),
            "{}",
            first.message
        );
        assert!(parsed.diagnostics.iter().all(|d| d.path.as_deref() == Some("src/main.cpp")));
    }

    #[test]
    fn without_a_note_the_include_line_stands_in_and_without_either_nothing_does() {
        let included = "In file included from /ws/generated/main.c:3:\n\
                        In file included from /ws/generated/util.h:1:\n\
                        /usr/include/stdio.h:12:1: error: unknown type name 'oops'\n";
        let parsed = parse_clang_diagnostics(included, Path::new("/ws"), &files(&["main.c", "util.h"]));
        let only = &parsed.diagnostics[0];
        assert_eq!((only.path.as_deref(), only.line), (Some("src/util.h"), 1), "the nearest project include");

        // The runtime header is not the project, and the entry file is no
        // stand-in: nothing in the list, the raw output instead.
        let stray = "/ws/generated/atomis_runtime.h:9:2: error: boom\n";
        let parsed = parse_clang_diagnostics(stray, Path::new("/ws"), &files(&["main.c"]));
        assert!(parsed.diagnostics.is_empty());
        assert!(parsed.show_raw());

        // Ordinary errors are untouched and keep the raw output hidden.
        let plain = "/ws/generated/main.c:4:5: error: use of undeclared identifier 'y'\n";
        let parsed = parse_clang_diagnostics(plain, Path::new("/ws"), &files(&["main.c"]));
        assert_eq!(parsed.diagnostics[0].path.as_deref(), Some("src/main.c"));
        assert_eq!((parsed.diagnostics[0].line, parsed.diagnostics[0].column), (4, 5));
        assert!(!parsed.show_raw());
    }
}

#[cfg(test)]
mod tests {
    use super::{
        build_test_main, compile_objects, compiler_stamp, discover_cfamily_tests, pch_is_stale,
        runtime_code_args, runtime_libraries, is_fresh, leading_directives, runtime_stamp, system_headers, tests_not_built, CFamilyConfig, ObjectBuild, ObjectsBuilt, C_CONFIG,
        CPP_CONFIG,
    };
    use crate::protocol::ProjectFile;
    use std::path::Path;

    /// A compiler that only finishes once every source has started: run
    /// one after another, the first waits for the second until it gives
    /// up. A source named `bad*` then fails, as a compile error would.
    fn rendezvous_compiler(dir: &Path, sources: usize) -> String {
        let script = dir.join("cc.sh");
        std::fs::write(
            &script,
            format!(
                "#!/bin/sh\n\
                 src=$6; out=$8\n\
                 touch \"$out.started\"\n\
                 tries=0\n\
                 while [ \"$(ls \"$(dirname \"$out\")\" | grep -c '\\.started$')\" -lt {sources} ]; do\n\
                 \ttries=$((tries + 1)); [ $tries -gt 100 ] && {{ echo \"$src: waited alone\" >&2; exit 3; }}\n\
                 \tsleep 0.05\n\
                 done\n\
                 case \"$(basename \"$src\")\" in bad*) echo \"$src: error: no\" >&2; exit 1;; esac\n\
                 touch \"$out\"\n"
            ),
        )
        .unwrap();
        std::fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        script.to_string_lossy().into_owned()
    }

    fn object_build(root: &Path, compiler: String, sources: &[&str]) -> ObjectBuild {
        ObjectBuild {
            compiler,
            std: "c17",
            root: root.to_path_buf(),
            sources: sources.iter().map(|name| root.join("src").join(name)).collect(),
            object_dir: root.join("target/c-obj"),
            sandbox: None,
            cancel: tokio_util::sync::CancellationToken::new(),
        }
    }

    #[tokio::test]
    async fn test_objects_compile_side_by_side_in_source_order() {
        let fixture = PchFixture(std::env::temp_dir().join(format!("atomis-objects-{}", crate::util::random_hex(8))));
        std::fs::create_dir_all(&fixture.0).unwrap();
        let compiler = rendezvous_compiler(&fixture.0, 2);
        match compile_objects(object_build(&fixture.0, compiler, &["a.c", "b.c"])).await {
            ObjectsBuilt::Ready(objects) => {
                let names: Vec<_> = objects
                    .iter()
                    .map(|object| Path::new(object).file_name().unwrap().to_string_lossy().into_owned())
                    .collect();
                assert_eq!(names, ["0.o", "1.o"]);
            }
            ObjectsBuilt::Failed(compile) => panic!("compiled one at a time: {}", compile.stderr),
            ObjectsBuilt::Cancelled => panic!("cancelled"),
        }
    }

    /// A stopped run must not leave a compiler writing `target/c-obj/`
    /// under the next run, which uses the same object names.
    #[tokio::test]
    async fn no_object_compile_outlives_a_stopped_build() {
        let fixture = PchFixture(std::env::temp_dir().join(format!("atomis-objects-{}", crate::util::random_hex(8))));
        std::fs::create_dir_all(&fixture.0).unwrap();
        let script = fixture.0.join("cc.sh");
        // The second one takes a moment to end, and says that it did: the
        // build must wait for it, and not only for the first.
        let compiler = r#"#!/bin/sh
case $8 in
*/1.o)
    trap 'sleep 0.1; echo ended > "$8.end"; exit 1' TERM
    sleep 30 &
    echo $$ > "$8.pid"
    wait ;;
*)
    echo $$ > "$8.pid"
    exec sleep 30 ;;
esac
"#;
        std::fs::write(&script, compiler).unwrap();
        std::fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        let build = object_build(&fixture.0, script.to_string_lossy().into_owned(), &["a.c", "b.c"]);
        let cancel = build.cancel.clone();
        let object_dir = build.object_dir.clone();
        let pids = |dir: &Path| -> Vec<i32> {
            (0..2)
                .filter_map(|index| std::fs::read_to_string(dir.join(format!("{index}.o.pid"))).ok())
                .filter_map(|pid| pid.trim().parse().ok())
                .collect()
        };
        let stop = async {
            for _ in 0..200 {
                if pids(&object_dir).len() == 2 {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            // Which processes they are, while they still run.
            let started: Vec<(i32, Option<u64>)> = pids(&object_dir).into_iter().map(|pid| (pid, start_time(pid))).collect();
            cancel.cancel();
            started
        };
        let (built, started) = tokio::join!(compile_objects(build), stop);
        assert!(matches!(built, ObjectsBuilt::Cancelled));
        assert_eq!(started.len(), 2, "both compiles ran side by side");
        assert!(object_dir.join("1.o.end").exists(), "the build returned before its second compiler ended");
        for (pid, start) in started {
            // Each has had its SIGKILL. The kernel ends it a moment after,
            // and who reaps the ones that the build dropped is tokio, later.
            for _ in 0..100 {
                if !still_running(pid, start) {
                    break;
                }
                tokio::time::sleep(std::time::Duration::from_millis(10)).await;
            }
            assert!(!still_running(pid, start), "compiler {pid} outlived the build");
        }
    }

    /// When the process `pid` started, in clock ticks since boot (field 22
    /// of `/proc/<pid>/stat`); `None` without a `/proc`.
    fn start_time(pid: i32) -> Option<u64> {
        let stat = std::fs::read_to_string(format!("/proc/{pid}/stat")).ok()?;
        // After the command name, which may hold spaces and parentheses.
        stat.rsplit_once(')')?.1.split_whitespace().nth(19)?.parse().ok()
    }

    /// Whether the process that had `pid` and started at `start` still
    /// exists (a zombie included). `kill(pid, 0)` alone failed the test
    /// when, under load, the kernel had handed the pid to another test's
    /// process.
    fn still_running(pid: i32, start: Option<u64>) -> bool {
        match start {
            Some(start) => start_time(pid) == Some(start),
            None => {
                // SAFETY: signal 0 only checks that the pid exists; nothing is sent.
                unsafe { libc::kill(pid, 0) == 0 }
            }
        }
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn a_reused_pid_is_not_the_process_that_had_it() {
        let mut child = std::process::Command::new("sleep").arg("30").spawn().unwrap();
        let pid = child.id() as i32;
        let start = start_time(pid);
        assert!(start.is_some(), "no /proc/{pid}/stat");
        assert!(still_running(pid, start));
        // The same pid on a process that started at another time: another
        // process, as after the kernel reused the pid.
        let other = start.map(|start| start + 1);
        assert!(!still_running(pid, other), "a reused pid read as the old process");
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(!still_running(pid, start));
    }

    #[tokio::test]
    async fn a_failure_or_a_stop_starts_no_further_compile() {
        let fixture = PchFixture(std::env::temp_dir().join(format!("atomis-objects-{}", crate::util::random_hex(8))));
        std::fs::create_dir_all(&fixture.0).unwrap();
        // Records every start; a source named bad* fails at once, the rest
        // take a moment, so a queue longer than the job limit is still
        // waiting when the first failure comes back.
        let script = fixture.0.join("cc.sh");
        std::fs::write(
            &script,
            "#!/bin/sh\ntouch \"$8.started\"\ncase \"$(basename \"$6\")\" in bad*) exit 1;; esac\nsleep 0.3\ntouch \"$8\"\n",
        )
        .unwrap();
        std::fs::set_permissions(&script, std::os::unix::fs::PermissionsExt::from_mode(0o755)).unwrap();
        let compiler = script.to_string_lossy().into_owned();
        let mut names = vec!["bad.c".to_string()];
        names.extend((0..24).map(|index| format!("ok{index}.c")));
        let names: Vec<&str> = names.iter().map(String::as_str).collect();
        let build = object_build(&fixture.0, compiler.clone(), &names);
        let object_dir = build.object_dir.clone();
        assert!(matches!(compile_objects(build).await, ObjectsBuilt::Failed(_)));
        let started = |dir: &Path| std::fs::read_dir(dir).map_or(0, |entries| {
            entries.filter(|entry| entry.as_ref().is_ok_and(|e| e.file_name().to_string_lossy().ends_with(".started"))).count()
        });
        assert!(started(&object_dir) <= super::object_jobs(), "{} compiles started after the first failed", started(&object_dir));
        // Stopped before it began: nothing starts at all.
        let build = object_build(&fixture.0.join("stopped"), compiler, &["a.c", "b.c"]);
        build.cancel.cancel();
        let object_dir = build.object_dir.clone();
        assert!(matches!(compile_objects(build).await, ObjectsBuilt::Cancelled));
        assert_eq!(started(&object_dir), 0);
    }

    #[tokio::test]
    async fn the_first_source_that_fails_is_the_one_reported() {
        let fixture = PchFixture(std::env::temp_dir().join(format!("atomis-objects-{}", crate::util::random_hex(8))));
        std::fs::create_dir_all(&fixture.0).unwrap();
        let compiler = rendezvous_compiler(&fixture.0, 2);
        match compile_objects(object_build(&fixture.0, compiler, &["bad1.c", "bad2.c"])).await {
            ObjectsBuilt::Failed(compile) => assert!(compile.stderr.contains("bad1.c: error"), "{}", compile.stderr),
            _ => panic!("a source that does not compile fails the build"),
        }
    }

    struct PchFixture(std::path::PathBuf);

    impl Drop for PchFixture {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    // Use real clang PCHs: both headers predate the cache, just like AppImage
    // resources that retain their packaging timestamps across launches.
    async fn check_pch_relocation(config: CFamilyConfig) {
        let fixture = PchFixture(std::env::temp_dir().join(format!(
            "atomis-pch-{}", crate::util::random_hex(8)
        )));
        let old_dir = fixture.0.join("mount-old");
        let new_dir = fixture.0.join("mount-new");
        std::fs::create_dir_all(&old_dir).unwrap();
        std::fs::create_dir_all(&new_dir).unwrap();
        let old_header = old_dir.join(config.runtime_header);
        let new_header = new_dir.join(config.runtime_header);
        for header in [&old_header, &new_header] {
            std::fs::write(header, "#define ATOMIS_PCH_TEST 42\n").unwrap();
        }
        let pch = fixture.0.join("runtime.pch");
        let stamp_path = fixture.0.join("runtime.pch.toolchain");
        let build = |header: &Path| {
            let output = std::process::Command::new(config.compiler)
                .arg(format!("-std={}", config.std))
                .args(["-x", config.header_language])
                .arg(header).arg("-o").arg(&pch).output()
                .expect("C/C++ PCH regression tests require clang and clang++");
            assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        };
        build(&old_header);
        let old_stamp = runtime_stamp(config.compiler, &old_header);
        let new_stamp = runtime_stamp(config.compiler, &new_header);
        std::fs::write(&stamp_path, &old_stamp).unwrap();
        assert!(is_fresh(&fixture.0, &pch, &stamp_path, &old_stamp).await);

        std::fs::remove_dir_all(&old_dir).unwrap();
        assert!(!is_fresh(&fixture.0, &pch, &stamp_path, &new_stamp).await);

        // Older desktop builds only stamped the compiler, not the header path.
        std::fs::write(&stamp_path, compiler_stamp(config.compiler)).unwrap();
        assert!(!is_fresh(&fixture.0, &pch, &stamp_path, &new_stamp).await);

        build(&new_header);
        std::fs::write(&stamp_path, &new_stamp).unwrap();
        assert!(is_fresh(&fixture.0, &pch, &stamp_path, &new_stamp).await);
        let source = fixture.0.join(if config.compiler == "clang" { "main.c" } else { "main.cpp" });
        std::fs::write(&source, "int main(void) { return ATOMIS_PCH_TEST == 42 ? 0 : 1; }\n").unwrap();
        let output = std::process::Command::new(config.compiler)
            .arg(format!("-std={}", config.std))
            .arg("-include-pch").arg(&pch).arg("-fsyntax-only").arg(&source)
            .output().unwrap();
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));

        // An interrupted rebuild must not make a newer, partial file reusable.
        std::fs::remove_file(&stamp_path).unwrap();
        std::fs::write(&pch, "partial PCH").unwrap();
        assert!(!is_fresh(&fixture.0, &pch, &stamp_path, &new_stamp).await);
    }

    #[tokio::test]
    async fn c_pch_rejects_previous_mount_and_legacy_cache() {
        check_pch_relocation(C_CONFIG).await;
    }

    #[tokio::test]
    async fn cpp_pch_rejects_previous_mount_and_legacy_cache() {
        check_pch_relocation(CPP_CONFIG).await;
    }

    /// What a run compiles of ours, with the compiler of this machine: with
    /// the one of Apple no C++ program built, and no test of C did.
    #[test]
    fn the_runtime_header_and_the_test_main_compile_here() {
        let dir = std::env::temp_dir().join(format!("atomis-ours-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&dir).unwrap();
        let _fixture = PchFixture(dir.clone());
        let runtime = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../cfamily/runtime");
        for (config, entry, test) in [(C_CONFIG, "main.c", "a_test.c"), (CPP_CONFIG, "main.cpp", "a_test.cpp")] {
            let files = [ProjectFile { path: test.to_string(), uri: String::new(), source: "void test_one(void) {}\n".to_string() }];
            let main = dir.join(entry);
            std::fs::write(&main, build_test_main(&discover_cfamily_tests(&files, &config), &config)).unwrap();
            let source = dir.join(test);
            std::fs::write(&source, &files[0].source).unwrap();
            let header = runtime.join(config.runtime_header).to_string_lossy().into_owned();
            let tests = [&main, &source].map(|path| path.to_string_lossy().into_owned());
            let binary = dir.join("tests").to_string_lossy().into_owned();
            let compile = |args: &[&str]| {
                let output = std::process::Command::new(config.compiler)
                    .arg(format!("-std={}", config.std))
                    .args(args)
                    .output()
                    .expect("clang");
                assert!(output.status.success(), "{entry}: {}", String::from_utf8_lossy(&output.stderr));
            };
            compile(&["-fsyntax-only", "-x", config.header_language, &header]);
            compile(&[&tests[0], &tests[1], "-o", &binary, "-lm"]);
            let mut program = vec!["-include".to_string(), header.clone()];
            for code in config.runtime_code {
                let object = dir.join(format!("{}.o", code.file));
                let output = std::process::Command::new(code.compiler)
                    .args(runtime_code_args(code, &runtime.join(code.file), &object))
                    .output()
                    .expect("clang");
                assert!(output.status.success(), "{}: {}", code.file, String::from_utf8_lossy(&output.stderr));
                program.push(object.to_string_lossy().into_owned());
            }
            let source = dir.join(format!("own-{entry}"));
            std::fs::write(&source, "int read(void) { int count = 1; __atomis_probe(\"id\", 1, 1, \"count\", count); return count; }\nint main(void) { return read() - 1; }\n").unwrap();
            program.extend([source.to_string_lossy().into_owned(), "-o".into(), binary.clone()]);
            program.extend(runtime_libraries().iter().map(|arg| arg.to_string()));
            compile(&program.iter().map(String::as_str).collect::<Vec<_>>());
            assert!(std::process::Command::new(&binary).status().unwrap().success());
        }
    }

    /// Only what is sure to be read the same way before the program as at
    /// its own place.
    #[test]
    fn a_precompiled_header_has_the_lines_a_file_starts_with() {
        let start = |source: &str| leading_directives(source);
        assert_eq!(
            start("// A program\r\n/* of\n two */\n\n#define _GNU_SOURCE\r\n# include <stdio.h> // printf\r\n#define N 5\n#include<time.h>\n#define LAST 1\nint main(void) {}\n#include <late.h>\n"),
            ["#define _GNU_SOURCE", "#include <stdio.h>", "#define N 5", "#include <time.h>"],
        );
        let nothing: [&str; 0] = [];
        for ends in ["int x;", "#include \"own.h\"", "#ifdef X", "#pragma once", "#undef A", "#define A \\", "#define A /*", "/* a */ int x;", "#include <vec"] {
            assert_eq!(start(&format!("{ends}\n#include <stdio.h>\n")), nothing, "{ends}");
            assert_eq!(start(&format!("#include <a.h>\n{ends}\n#include <stdio.h>\n")), ["#include <a.h>"], "{ends}");
        }
        assert_eq!(start("#define ONLY 1\nint x;\n"), nothing);
        let files = ["#include <a>\nint x;\n # include <b>\n#include \"c\"\n", "#include <b>\n#include <d\n#include <e>\n"]
            .map(|source| ProjectFile { path: String::new(), uri: String::new(), source: source.to_string() });
        assert_eq!(system_headers(files.iter()), ["a", "b", "e"]);
    }

    #[test]
    fn a_test_that_is_not_compiled_is_not_named() {
        let source = "void test_a(void) {}\n#if 0\nvoid test_off(void) {}\n#ifdef X\n#endif\nvoid test_off_too(void) {}\n#else\nvoid test_b(void) {}\n#endif\n/* old:\nvoid test_old(void) {}\n*/\nvoid test_c(void) {} // not /* a start\nvoid test_d(void) {}\n";
        let files = [ProjectFile { path: "a_test.c".to_string(), uri: String::new(), source: source.to_string() }];
        let names: Vec<_> = discover_cfamily_tests(&files, &C_CONFIG).into_iter().map(|test| (test.name, test.line)).collect();
        assert_eq!(names, [("test_a".into(), 1), ("test_b".into(), 8), ("test_c".into(), 13), ("test_d".into(), 14)]);
    }

    #[test]
    fn tests_that_do_not_build_are_a_problem_of_a_line() {
        let files = [ProjectFile { path: "a_test.c".to_string(), uri: String::new(), source: "\nvoid test_one(void);\n".to_string() }];
        let catalog = discover_cfamily_tests(&files, &C_CONFIG);
        let crate::languages::runtime::RunnerEvent::Diagnostic { diagnostics, .. } =
            tests_not_built(Vec::new(), "ld: warning: x\nmain.c:3:1: error: no such thing\n", &catalog)
        else {
            panic!("not a diagnostic");
        };
        assert_eq!(diagnostics.len(), 1);
        assert_eq!((diagnostics[0].path.as_deref(), diagnostics[0].line), (Some("src/a_test.c"), 2));
        assert!(diagnostics[0].message.contains("no such thing"), "{}", diagnostics[0].message);
    }

    /// The runtime header comes first, as the server compiles: a program's
    /// own `#define _GNU_SOURCE` came too late under c17.
    #[test]
    fn a_program_asking_for_gnu_extensions_builds_after_the_runtime_header() {
        let dir = std::env::temp_dir().join(format!("atomis-gnu-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&dir).unwrap();
        let fixture = PchFixture(dir.clone());
        let main = dir.join("main.c");
        std::fs::write(
            &main,
            "#define _GNU_SOURCE\n#include <string.h>\n#include <time.h>\nint main(void) {\n    struct timespec t;\n    clock_gettime(CLOCK_MONOTONIC, &t);\n    char *s = strdup(\"x\");\n    return s[0] == 'x' ? 0 : 1;\n}\n",
        )
        .unwrap();
        let header = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../cfamily/runtime").join(C_CONFIG.runtime_header);
        let output = std::process::Command::new(C_CONFIG.compiler)
            .arg(format!("-std={}", C_CONFIG.std))
            .args(["-Werror=implicit-function-declaration", "-fsyntax-only", "-include"])
            .arg(&header)
            .arg(&main)
            .output()
            .expect("clang");
        assert!(output.status.success(), "{}", String::from_utf8_lossy(&output.stderr));
        drop(fixture);
    }

    #[test]
    fn a_refused_header_is_told_from_a_broken_program() {
        assert!(pch_is_stale("fatal error: file '/usr/include/stdio.h' has been modified since the precompiled header '/x/target/atomis_runtime.h-runtime.pch' was built: mtime changed"));
        assert!(pch_is_stale("error: POSIX thread support was disabled in precompiled file '/x/target/atomis_runtime.h-runtime.pch' but is currently enabled"));
        assert!(!pch_is_stale("generated/main.c:3:5: error: use of undeclared identifier 'y'"));
    }

    #[test]
    fn pch_stamp_changes_when_the_runtime_header_moves() {
        let appimage = runtime_stamp(
            "compiler-that-does-not-exist",
            Path::new(
                "/tmp/.mount_atomis/usr/lib/atomis/resources/cfamily/runtime/atomis_runtime.hpp",
            ),
        );
        let service = runtime_stamp(
            "compiler-that-does-not-exist",
            Path::new("/home/user/atomis/cfamily/runtime/atomis_runtime.hpp"),
        );

        assert_ne!(appimage, service);
    }
}

/// Whole runs, as a session makes them: instrumented, built, run, tested.
#[cfg(test)]
mod session_tests {
    use super::{run, CFamilyConfig, RunnerOutcome, C_CONFIG, CPP_CONFIG};
    use crate::domain::session::{Session, SessionSettings, Snapshot};
    use crate::languages::runtime::{RunnerEvent, TerminalState};
    use crate::protocol::ProjectFile;
    use std::sync::Arc;

    struct Workspace {
        session: Arc<Session>,
        config: CFamilyConfig,
        settings: SessionSettings,
    }

    impl Drop for Workspace {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.session.root);
        }
    }

    struct Ran {
        outcome: RunnerOutcome,
        events: Vec<RunnerEvent>,
    }

    impl Workspace {
        async fn new(config: CFamilyConfig) -> Workspace {
            let root = std::env::temp_dir().join(format!("atomis-cfamily-{}", crate::util::random_hex(8)));
            for folder in ["src", ".tmp", ".cache"] {
                std::fs::create_dir_all(root.join(folder)).unwrap();
            }
            let settings = SessionSettings { timeout_ms: 10_000, ..SessionSettings::default() };
            let session =
                crate::domain::scheduler::tests::test_session_for(config.language, settings.clone(), root.clone());
            crate::languages::packs::scaffold(config.language, &root).await.expect("scaffold");
            Workspace { session, config, settings }
        }

        async fn run(&self, files: &[(&str, &str)]) -> Ran {
            let files: Vec<ProjectFile> = files
                .iter()
                .map(|(path, source)| {
                    let full = self.session.root.join("src").join(path);
                    std::fs::create_dir_all(full.parent().unwrap()).unwrap();
                    std::fs::write(&full, source).unwrap();
                    ProjectFile {
                        path: path.to_string(),
                        uri: format!("file://{}", full.display()),
                        source: source.to_string(),
                    }
                })
                .collect();
            let snapshot = Snapshot {
                version: 1,
                uri: files[0].uri.clone(),
                source: files[0].source.clone(),
                files,
                updated_at: 0,
            };
            let (sender, mut receiver) = tokio::sync::mpsc::unbounded_channel();
            let cancel = tokio_util::sync::CancellationToken::new();
            let outcome = run(&self.session, &snapshot, &self.settings, cancel, sender, self.config).await;
            let mut events = Vec::new();
            while let Ok(event) = receiver.try_recv() {
                events.push(event);
            }
            Ran { outcome, events }
        }
    }

    /// Its name, how it ended and what it says.
    type ShownTest = (String, &'static str, String);

    impl Ran {
        fn output(&self) -> String {
            self.events
                .iter()
                .filter_map(|event| match event {
                    RunnerEvent::Output { chunk, .. } => Some(chunk.as_str()),
                    _ => None,
                })
                .collect()
        }

        /// The last value of a variable, and how many it had.
        fn value(&self, name: &str) -> Option<(String, u32)> {
            self.events.iter().rev().find_map(|event| match event {
                RunnerEvent::Probe { raw, count, .. } if raw.name == name => Some((raw.preview.clone(), *count)),
                _ => None,
            })
        }

        /// Each test with how it ended and what it says, in order; and the
        /// summary's passed and failed.
        fn tests(&self) -> (Vec<ShownTest>, (u32, u32)) {
            let mut results = Vec::new();
            let mut summary = (0, 0);
            for event in &self.events {
                match event {
                    RunnerEvent::TestResult { test_id, name, status, message, .. } => {
                        assert!(test_id.is_some(), "{name} is not in the catalog");
                        let status = match status {
                            crate::protocol::TestStatus::Passed => "passed",
                            crate::protocol::TestStatus::Failed => "failed",
                            crate::protocol::TestStatus::TimedOut => "timed out",
                            _ => "skipped",
                        };
                        results.push((name.clone(), status, message.clone().unwrap_or_default()));
                    }
                    RunnerEvent::TestSummary { passed, failed, .. } => summary = (*passed, *failed),
                    _ => {}
                }
            }
            (results, summary)
        }

        #[track_caller]
        fn assert_state(&self, state: TerminalState) {
            let problems: Vec<_> = self
                .events
                .iter()
                .filter_map(|event| match event {
                    RunnerEvent::Diagnostic { diagnostics, .. } => Some(diagnostics.iter()),
                    _ => None,
                })
                .flatten()
                .map(|one| format!("{}:{} {}", one.path.as_deref().unwrap_or("?"), one.line, one.message))
                .collect();
            assert_eq!(self.outcome.terminal_state, state, "{problems:#?}\n{}", self.output());
        }
    }

    /// The program's own `read` and `count`, which the runtime header used
    /// to bring from the system's; and what is built of the runtime is
    /// built once.
    #[tokio::test]
    async fn a_program_with_names_of_the_system_runs() {
        let c = "#include <stdio.h>\nint read(void) { return 20; }\nint write(int count) { return count * 2; }\nint main(void) {\n\tint total = write(read()) + 2;\n\tprintf(\"%d\\n\", total);\n\treturn 0;\n}\n";
        let cpp = "#include <iostream>\nusing namespace std;\nint thread = 21;\nint main() {\n\tint total = thread * 2;\n\tcout << total << endl;\n}\n";
        for (config, name, source) in [(C_CONFIG, "main.c", c), (CPP_CONFIG, "main.cpp", cpp)] {
            let workspace = Workspace::new(config).await;
            let objects = || -> Vec<_> {
                config
                    .runtime_code
                    .iter()
                    .map(|code| workspace.session.root.join("target").join(format!("{}.o", code.file)))
                    .map(|object| std::fs::metadata(object).unwrap().modified().unwrap())
                    .collect()
            };
            let first = workspace.run(&[(name, source)]).await;
            first.assert_state(TerminalState::Succeeded);
            let built = objects();
            assert_eq!((first.output(), first.value("total")), ("42\n".to_string(), Some(("42".to_string(), 1))));
            let second = workspace.run(&[(name, source)]).await;
            second.assert_state(TerminalState::Succeeded);
            assert_eq!(second.output(), "42\n");
            assert_eq!(objects(), built, "the runtime was compiled again");
            println!(
                "{name}: {:.0} ms to compile at first, {:.0} ms later, {:.0} ms to instrument",
                first.outcome.result.compilation_ms, second.outcome.result.compilation_ms, second.outcome.result.instrumentation_ms,
            );
        }
    }

    /// A test that takes its process down is one failed test, with its
    /// reason, and the ones after it still run.
    #[tokio::test]
    async fn a_test_that_crashes_does_not_take_the_others_with_it() {
        let main = "int main(void) { return 0; }\nvoid write(int number) { (void)number; }\n";
        let test = "#include <assert.h>\n#include <stdio.h>\n#include <stdlib.h>\nvoid test_a(void) {}\nvoid test_b(void) { assert(1 == 2); }\nvoid test_c(void) { fprintf(stderr, \"only talk\\n\"); }\nvoid test_d(void) { int *volatile nowhere = 0; *nowhere = 1; }\nvoid test_e(void) { exit(3); }\nvoid test_f(void) {}\nvoid test_g(void) { abort(); }\n";
        for (config, name, test_name) in [(C_CONFIG, "main.c", "a_test.c"), (CPP_CONFIG, "main.cpp", "a_test.cpp")] {
            let workspace = Workspace::new(config).await;
            let ran = workspace.run(&[(name, main), (test_name, test)]).await;
            ran.assert_state(TerminalState::Succeeded);
            let (results, summary) = ran.tests();
            let states: Vec<_> = results.iter().map(|(name, status, _)| (name.as_str(), *status)).collect();
            assert_eq!(
                states,
                [
                    ("test_a", "passed"), ("test_b", "failed"), ("test_c", "passed"), ("test_d", "failed"),
                    ("test_e", "failed"), ("test_f", "passed"), ("test_g", "failed"),
                ],
                "{results:?}",
            );
            assert_eq!(summary, (3, 4));
            assert!(results[1].2.contains("1 == 2"), "{:?}", results[1]);
            assert!(results[3].2.contains("SIG"), "{:?}", results[3]);
            assert!(results[4].2.contains("code 3"), "{:?}", results[4]);
            assert!(results[6].2.contains("SIGABRT"), "{:?}", results[6]);
        }
    }

    /// What never started says so, and one time covers all the processes.
    #[tokio::test]
    async fn tests_that_did_not_run_say_so() {
        let mut workspace = Workspace::new(C_CONFIG).await;
        let main = "int main(void) { return 0; }\n";
        let early = "#include <stdlib.h>\n__attribute__((constructor)) static void early(void) { abort(); }\nvoid test_a(void) {}\nvoid test_b(void) {}\n";
        let ran = workspace.run(&[("main.c", main), ("a_test.c", early)]).await;
        let (results, summary) = ran.tests();
        assert_eq!((results.len(), summary), (2, (0, 2)), "{results:?}");
        assert!(results.iter().all(|one| one.1 == "failed" && one.2.contains("not run") && one.2.contains("SIGABRT")), "{results:?}");

        workspace.settings.timeout_ms = 3000;
        let slow = "#include <stdlib.h>\n#include <unistd.h>\nvoid test_a(void) { sleep(2); abort(); }\nvoid test_b(void) { sleep(2); }\nvoid test_c(void) {}\n";
        let ran = workspace.run(&[("main.c", main), ("a_test.c", slow)]).await;
        let (results, summary) = ran.tests();
        let states: Vec<_> = results.iter().map(|(name, status, _)| (name.as_str(), *status)).collect();
        assert_eq!(states, [("test_a", "failed"), ("test_b", "timed out"), ("test_c", "timed out")]);
        assert_eq!(summary, (0, 3));
        // The time of the tests and not of the compiler, which a busy machine
        // makes as long as it likes.
        let took = ran.events.iter().find_map(|event| match event {
            RunnerEvent::TestSummary { duration_ms, .. } => Some(*duration_ms),
            _ => None,
        });
        assert!(took.is_some_and(|ms| ms < 5000.0), "{took:?}");
    }

    /// The types of the library are known, in every file; and what a run
    /// makes of the headers serves the next ones.
    /// A name of the runtime that the program may not say, so what Atomis
    /// puts into it does not compile.
    #[tokio::test]
    async fn a_program_that_only_builds_without_values_runs_without_them() {
        use crate::languages::fallback::{testing::assert_ran_without_values, NOTICE};
        for (config, name) in [(C_CONFIG, "main.c"), (CPP_CONFIG, "main.cpp")] {
            let w = Workspace::new(config).await;
            let good = "#include <stdio.h>\n#pragma GCC poison __atomis_probe\nint main(void) {\n\tint price = 44;\n\tprintf(\"%d\\n\", price);\n\treturn 0;\n}\n";
            let ran = w.run(&[(name, good)]).await;
            ran.assert_state(TerminalState::Succeeded);
            assert_eq!(ran.output(), format!("{NOTICE}44\n"));
            let running = ran.events.iter().position(|event| matches!(event, RunnerEvent::State(crate::protocol::RunState::Running)));
            assert_ran_without_values(&ran.events[..running.expect("it runs")]);
            assert!(w.session.probes.lock().await.is_empty());

            // An error of the user, with and without it.
            let wrong = good.replace("44", "nothing");
            let told = |ran: &Ran| {
                ran.assert_state(TerminalState::CompileError);
                let diagnostics: Vec<_> = ran.events.iter().filter_map(|event| match event {
                    RunnerEvent::Diagnostic { diagnostics, .. } => Some(diagnostics.iter()),
                    _ => None,
                }).collect();
                diagnostics.into_iter().flatten().map(|d| (d.line, d.column, d.message.clone())).collect::<Vec<_>>()
            };
            let ran = w.run(&[(name, &wrong.replace("#pragma GCC poison __atomis_probe", ""))]).await;
            assert_eq!(told(&ran), [(4, 14, "use of undeclared identifier 'nothing'".to_string())]);
            assert!(!ran.output().contains(NOTICE));
            let ran = w.run(&[(name, &wrong)]).await;
            assert!(told(&ran).contains(&(4, 14, "use of undeclared identifier 'nothing'".to_string())));
        }
    }

    /// 13,300 short lines were too many: the marks of Atomis counted.
    #[tokio::test]
    async fn a_program_may_write_twenty_thousand_lines() {
        let w = Workspace::new(C_CONFIG).await;
        let source = "#include <stdio.h>\nint main(void) {\n\tfor (int n = 0; n < 20000; n++) {\n\t\tprintf(\"line %d\\n\", n);\n\t}\n\tprintf(\"the end\\n\");\n\treturn 0;\n}\n";
        let ran = w.run(&[("main.c", source)]).await;
        ran.assert_state(TerminalState::Succeeded);
        let output = ran.output();
        assert!(output.contains("line 19999\n") && output.ends_with("the end\n"), "{} bytes", output.len());
    }

    #[tokio::test]
    async fn the_types_of_the_library_have_values() {
        let main = "#define NDEBUG\n#include <cassert>\n#include <iostream>\n#include <vector>\n#include \"list.hpp\"\nint main() {\n\tassert(false);\n\tstd::vector<int> v = {1, 2};\n\tfor (size_t i = 0; i < v.size(); i++) std::cout << v[i];\n\treturn sum(v) - 3;\n}\n";
        let list = "#pragma once\n#include <vector>\nint sum(const std::vector<int> &);\n";
        let other = "#include \"list.hpp\"\n#include <numeric>\nint sum(const std::vector<int> &all) {\n\tstd::vector<int> copy = all;\n\tint total = std::accumulate(copy.begin(), copy.end(), 0);\n\treturn total;\n}\n";
        let workspace = Workspace::new(CPP_CONFIG).await;
        let made = || {
            std::fs::read_dir(workspace.session.root.join("target"))
                .unwrap()
                .filter(|entry| entry.as_ref().unwrap().file_name().to_string_lossy().ends_with(".pch"))
                .count()
        };
        for run in 0..2 {
            let ran = workspace.run(&[("main.cpp", main), ("list.hpp", list), ("list.cpp", other)]).await;
            ran.assert_state(TerminalState::Succeeded);
            assert_eq!(ran.output(), "12");
            assert_eq!(ran.value("v"), Some(("{1, 2}".to_string(), 1)));
            assert_eq!(ran.value("copy"), Some(("{1, 2}".to_string(), 1)));
            assert_eq!(ran.value("total"), Some(("3".to_string(), 1)));
            assert_eq!(made(), 1, "files that start in different ways share the one to read with");
            println!("two files, run {run}: {:.0} ms to compile", ran.outcome.result.compilation_ms);
        }
        let single = main.replace("#include \"list.hpp\"\n", "").replace("sum(v) - 3", "0");
        for run in 0..2 {
            let ran = workspace.run(&[("main.cpp", &single)]).await;
            ran.assert_state(TerminalState::Succeeded);
            assert_eq!((ran.output(), ran.value("v")), ("12".to_string(), Some(("{1, 2}".to_string(), 1))));
            assert_eq!(made(), 2);
            println!("main.cpp, run {run}: {:.0} ms to compile", ran.outcome.result.compilation_ms);
        }
        // One header more each time, as when somebody writes.
        for header in ["array", "deque", "list", "map"] {
            let ran = workspace.run(&[("main.cpp", &format!("#include <{header}>\n{single}"))]).await;
            ran.assert_state(TerminalState::Succeeded);
        }
        assert_eq!(made(), super::KEPT_HEADERS);
        // A header that is not there is the program's error, on its line.
        let ran = workspace.run(&[("main.cpp", &format!("#include <vecto>\n{single}"))]).await;
        ran.assert_state(TerminalState::CompileError);
        assert!(ran.events.iter().any(|event| matches!(event, RunnerEvent::Diagnostic { diagnostics, .. }
            if diagnostics.iter().any(|one| one.line == 1 && one.message.contains("'vecto' file not found")))));
    }
}
