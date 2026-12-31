//! Language pack registry mirrored from apps/server/src/languages/registry.ts:
//! per-language metadata, toolchain checks, scaffolding and instrumenter paths.


use crate::exec::beneath;
use std::path::{Path, PathBuf};

use crate::protocol::Language;

pub struct ToolCheck {
    pub command: &'static str,
    pub args: &'static [&'static str],
    pub compatible: fn(&str) -> bool,
    pub expected: &'static str,
}

/// A boxed run, because each `async fn` has its own opaque type and a pack
/// needs one shared shape to hold.
pub type RunFuture<'a> = std::pin::Pin<
    Box<dyn std::future::Future<Output = crate::languages::runtime::RunnerOutcome> + Send + 'a>,
>;

pub type RunFn = for<'a> fn(
    &'a crate::domain::session::Session,
    &'a crate::domain::session::Snapshot,
    &'a crate::domain::session::SessionSettings,
    tokio_util::sync::CancellationToken,
    crate::languages::runtime::Events,
) -> RunFuture<'a>;

pub struct LanguagePack {
    pub id: Language,
    pub extensions: &'static [&'static str],
    pub entry_file: &'static str,
    pub default_source: &'static str,
    pub extra_files: &'static [(&'static str, &'static str)],
    pub scaffold_always: bool,
    pub run: ToolCheck,
    pub lsp: Option<ToolCheck>,
    pub lsp_command: Option<&'static str>,
    /// How a file of this language is compiled and run.
    pub execute: RunFn,
    /// The instrumenter binary or script, relative to the project root.
    pub instrumenter: &'static str,
    /// Extra arguments the language server wants, given the session root.
    pub lsp_args: fn(&Path) -> Vec<String>,
    /// How a dependency is added, when the language has a package manager.
    pub deps: Option<&'static crate::languages::deps::DepsSupport>,
}

pub fn project_root() -> PathBuf {
    match std::env::var("ATOMIS_ROOT") {
        Ok(root) => PathBuf::from(root),
        // Dev fallback: this crate lives at <root>/apps/server-rs.
        Err(_) => Path::new(env!("CARGO_MANIFEST_DIR")).join("../.."),
    }
}

fn zig_compatible(version: &str) -> bool {
    version.starts_with("0.17.")
}

fn zls_compatible(version: &str) -> bool {
    version.starts_with("0.17.")
}

pub fn cargo_compatible(version: &str) -> bool {
    let Some(rest) = version.strip_prefix("cargo ") else {
        return false;
    };
    let mut parts = rest.split(['.', ' ', '-']);
    let major: u32 = parts.next().and_then(|p| p.parse().ok()).unwrap_or(0);
    let minor: u32 = parts.next().and_then(|p| p.parse().ok()).unwrap_or(0);
    major > 1 || (major == 1 && minor >= 75)
}

fn rust_analyzer_compatible(version: &str) -> bool {
    version.starts_with("rust-analyzer")
}

fn go_compatible(version: &str) -> bool {
    let Some(index) = version.find("go version go1.") else {
        return false;
    };
    let rest = &version[index + "go version go1.".len()..];
    let minor: u32 = rest
        .chars()
        .take_while(|c| c.is_ascii_digit())
        .collect::<String>()
        .parse()
        .unwrap_or(0);
    minor >= 22
}

fn gopls_compatible(version: &str) -> bool {
    version.to_lowercase().contains("gopls")
}

pub fn node_compatible(version: &str) -> bool {
    let Some(rest) = version.strip_prefix('v') else {
        return false;
    };
    let mut parts = rest.split('.');
    let major: u32 = parts.next().and_then(|p| p.parse().ok()).unwrap_or(0);
    let minor: u32 = parts.next().and_then(|p| p.parse().ok()).unwrap_or(0);
    major >= 23 || (major == 22 && minor >= 18)
}

fn any_digit(version: &str) -> bool {
    version.chars().any(|c| c.is_ascii_digit())
}

fn python_compatible(version: &str) -> bool {
    let Some(index) = version.find("Python 3.") else {
        return false;
    };
    let rest = &version[index + "Python 3.".len()..];
    let minor: u32 = rest
        .chars()
        .take_while(|c| c.is_ascii_digit())
        .collect::<String>()
        .parse()
        .unwrap_or(0);
    minor >= 9
}

fn clang_compatible(version: &str) -> bool {
    let Some(index) = version.find("clang version ") else {
        return false;
    };
    let rest = &version[index + "clang version ".len()..];
    let major: u32 = rest
        .chars()
        .take_while(|c| c.is_ascii_digit())
        .collect::<String>()
        .parse()
        .unwrap_or(0);
    major >= 15
}

fn clangd_compatible(version: &str) -> bool {
    version.to_lowercase().contains("clangd")
}

fn no_args(_root: &Path) -> Vec<String> {
    Vec::new()
}

fn stdio_args(_root: &Path) -> Vec<String> {
    vec!["--stdio".into()]
}

fn zls_config_args(root: &Path) -> Vec<String> {
    vec![
        "--config-path".into(),
        format!("{}/zls.json", root.to_string_lossy()),
    ]
}

pub static PACKS: [LanguagePack; 7] = [
    LanguagePack {
        id: Language::Zig,
        extensions: &[".zig"],
        entry_file: "main.zig",
        default_source: crate::protocol::DEFAULT_ZIG_SOURCE,
        extra_files: &[],
        scaffold_always: true,
        run: ToolCheck {
            command: "zig",
            args: &["version"],
            compatible: zig_compatible,
            expected: "Zig 0.17.x",
        },
        lsp: Some(ToolCheck {
            command: "zls",
            args: &["--version"],
            compatible: zls_compatible,
            expected: "ZLS 0.17.x",
        }),
        lsp_command: Some("zls"),
        execute: crate::languages::zig::boxed_run,
        instrumenter: "zig-out/bin/runzig-instrument",
        lsp_args: zls_config_args,
        deps: Some(&crate::languages::deps::ZIG),
    },
    LanguagePack {
        id: Language::Rust,
        extensions: &[".rs"],
        entry_file: "main.rs",
        default_source: crate::protocol::DEFAULT_RUST_SOURCE,
        extra_files: &[],
        scaffold_always: false,
        run: ToolCheck {
            command: "cargo",
            args: &["--version"],
            compatible: cargo_compatible,
            expected: "Rust 1.75+",
        },
        lsp: Some(ToolCheck {
            command: "rust-analyzer",
            args: &["--version"],
            compatible: rust_analyzer_compatible,
            expected: "rust-analyzer",
        }),
        lsp_command: Some("rust-analyzer"),
        execute: crate::languages::rust::boxed_run,
        instrumenter: "rust/instrumenter/target/release/rustlive-instrument",
        lsp_args: no_args,
        deps: Some(&crate::languages::deps::RUST),
    },
    LanguagePack {
        id: Language::Go,
        extensions: &[".go"],
        entry_file: "main.go",
        default_source: crate::protocol::DEFAULT_GO_SOURCE,
        extra_files: &[("main_test.go", crate::protocol::DEFAULT_GO_TEST_SOURCE)],
        scaffold_always: false,
        run: ToolCheck {
            command: "go",
            args: &["version"],
            compatible: go_compatible,
            expected: "Go 1.22+",
        },
        lsp: Some(ToolCheck {
            command: "gopls",
            args: &["version"],
            compatible: gopls_compatible,
            expected: "gopls",
        }),
        lsp_command: Some("gopls"),
        execute: crate::languages::go::boxed_run,
        instrumenter: "go/instrumenter/bin/golive-instrument",
        lsp_args: no_args,
        deps: Some(&crate::languages::deps::GO),
    },
    LanguagePack {
        id: Language::Ts,
        extensions: &[".ts", ".js", ".mjs"],
        entry_file: "main.ts",
        default_source: crate::protocol::DEFAULT_TS_SOURCE,
        extra_files: &[("main.test.ts", crate::protocol::DEFAULT_TS_TEST_SOURCE)],
        scaffold_always: false,
        run: ToolCheck {
            command: "node",
            args: &["--version"],
            compatible: node_compatible,
            expected: "Node 22.18+ (type stripping)",
        },
        lsp: Some(ToolCheck {
            command: "typescript-language-server",
            args: &["--version"],
            compatible: any_digit,
            expected: "typescript-language-server",
        }),
        lsp_command: Some("typescript-language-server"),
        execute: crate::languages::ts::boxed_run,
        instrumenter: "ts/instrumenter/instrument.mjs",
        lsp_args: stdio_args,
        deps: Some(&crate::languages::deps::TS),
    },
    LanguagePack {
        id: Language::Py,
        extensions: &[".py"],
        entry_file: "main.py",
        default_source: crate::protocol::DEFAULT_PY_SOURCE,
        extra_files: &[("main_test.py", crate::protocol::DEFAULT_PY_TEST_SOURCE)],
        scaffold_always: false,
        run: ToolCheck {
            command: "python3",
            args: &["--version"],
            compatible: python_compatible,
            expected: "Python 3.9+",
        },
        // `pyright-langserver` has no --version: without --stdio it exits
        // with an error, so probing it marked Python's editor features
        // unavailable on every machine. `pyright` ships in the same package
        // and answers with the version both of them are.
        lsp: Some(ToolCheck {
            command: "pyright",
            args: &["--version"],
            compatible: any_digit,
            expected: "pyright",
        }),
        lsp_command: Some("pyright-langserver"),
        execute: crate::languages::py::boxed_run,
        instrumenter: "python/instrumenter/pylive_instrument.py",
        lsp_args: stdio_args,
        deps: Some(&crate::languages::deps::PY),
    },
    LanguagePack {
        id: Language::C,
        extensions: &[".c"],
        entry_file: "main.c",
        default_source: crate::protocol::DEFAULT_C_SOURCE,
        extra_files: &[("main_test.c", crate::protocol::DEFAULT_C_TEST_SOURCE)],
        scaffold_always: false,
        run: ToolCheck {
            command: "clang",
            args: &["--version"],
            compatible: clang_compatible,
            expected: "clang 15+",
        },
        lsp: Some(ToolCheck {
            command: "clangd",
            args: &["--version"],
            compatible: clangd_compatible,
            expected: "clangd",
        }),
        lsp_command: Some("clangd"),
        execute: crate::languages::cfamily::boxed_run_c,
        instrumenter: "cfamily/instrumenter/clive-instrument.mjs",
        lsp_args: no_args,
        deps: None,
    },
    LanguagePack {
        id: Language::Cpp,
        extensions: &[".cpp", ".cc"],
        entry_file: "main.cpp",
        default_source: crate::protocol::DEFAULT_CPP_SOURCE,
        extra_files: &[("main_test.cpp", crate::protocol::DEFAULT_CPP_TEST_SOURCE)],
        scaffold_always: false,
        run: ToolCheck {
            command: "clang++",
            args: &["--version"],
            compatible: clang_compatible,
            expected: "clang++ 15+",
        },
        lsp: Some(ToolCheck {
            command: "clangd",
            args: &["--version"],
            compatible: clangd_compatible,
            expected: "clangd",
        }),
        lsp_command: Some("clangd"),
        execute: crate::languages::cfamily::boxed_run_cpp,
        instrumenter: "cfamily/instrumenter/clive-instrument.mjs",
        lsp_args: no_args,
        deps: None,
    },
];

pub fn pack(language: Language) -> &'static LanguagePack {
    PACKS
        .iter()
        .find(|p| p.id == language)
        .expect("pack registered for every language")
}

pub fn pack_for_path(path: &str) -> Option<&'static LanguagePack> {
    PACKS
        .iter()
        .find(|p| p.extensions.iter().any(|ext| path.ends_with(ext)))
}

pub fn instrumenter_path(language: Language) -> PathBuf {
    project_root().join(pack(language).instrumenter)
}

/// Variables every process of a `language` session needs, sandboxed or
/// not: the runner, dependency commands and the language server alike, so
/// they agree on where things are.
///
/// * Go never switches toolchains. A module that wants a newer Go made
///   `go get` download one into the workspace and rewrite go.mod's `go`
///   line; every later build (offline) then asked for a toolchain it could
///   not fetch, and the workspace stayed broken. With `local` the add fails
///   instead, saying which Go the module needs.
/// * Cargo keeps its registry in the workspace. The image's CARGO_HOME is
///   root-owned, and the sandbox already redirected it here: without the
///   sandbox `cargo fetch` failed on it, and rust-analyzer (which did not
///   get the redirect) could not load any workspace with a dependency.
pub fn toolchain_env(language: Language, root: &Path) -> Vec<(String, String)> {
    match language {
        Language::Go => vec![("GOTOOLCHAIN".into(), "local".into())],
        Language::Rust => vec![(
            "CARGO_HOME".into(),
            root.join(".cargo-home").to_string_lossy().into_owned(),
        )],
        _ => Vec::new(),
    }
}

pub fn lsp_args(language: Language, root: &Path) -> Vec<String> {
    (pack(language).lsp_args)(root)
}

/// The template's `requires-python` floor, exactly as shipped.
const TEMPLATE_PYTHON_FLOOR: &str = "requires-python = \">=3.9\"";

/// `text` with the template floor raised to `version` ("3.13"), or `None`
/// when the line is not the template's any more (the user's to keep).
fn with_python_floor(text: &str, version: &str) -> Option<String> {
    let floor = format!("requires-python = \">={version}\"");
    if floor == TEMPLATE_PYTHON_FLOOR || !text.lines().any(|line| line.trim() == TEMPLATE_PYTHON_FLOOR) {
        return None;
    }
    Some(
        text.lines()
            .map(|line| if line.trim() == TEMPLATE_PYTHON_FLOOR { floor.as_str() } else { line })
            .collect::<Vec<_>>()
            .join("\n")
            + if text.ends_with('\n') { "\n" } else { "" },
    )
}

/// The `major.minor` of the python3 sessions run, asked once.
async fn python_minor() -> Option<&'static str> {
    static VERSION: tokio::sync::OnceCell<Option<String>> = tokio::sync::OnceCell::const_new();
    VERSION
        .get_or_init(|| async {
            let output = tokio::process::Command::new("python3")
                .args(["-c", "import sys; print('%d.%d' % sys.version_info[:2])"])
                .output()
                .await
                .ok()?;
            let version = String::from_utf8(output.stdout).ok()?.trim().to_string();
            (output.status.success()
                && version.split('.').count() == 2
                && version.split('.').all(|part| !part.is_empty() && part.bytes().all(|b| b.is_ascii_digit())))
            .then_some(version)
        })
        .await
        .as_deref()
}

/// Copies the per-language session template files into a fresh session root.
/// Files Atomis owns are refreshed on every attach so a workspace picks up
/// template fixes. Manifests are NOT: they are where dependencies live, and
/// overwriting one would silently drop everything the user added.
/// Leaves whatever is there — a link included, which is never followed.
async fn copy_once(root: &Path, from: PathBuf, to: PathBuf) -> std::io::Result<()> {
    if tokio::fs::symlink_metadata(&to).await.is_ok() {
        return Ok(());
    }
    beneath::copy_in(root, &from, &to).await
}

/// Writes `bytes` to `to` — atomically, through `beneath` — unless it
/// already holds exactly them. Every session that opens a shared workspace
/// runs the scaffold, and rewriting what a peer's build or install is
/// reading at that moment bumps mtimes (a rebuild) for nothing.
async fn write_if_changed(root: &Path, to: &Path, bytes: &[u8]) -> std::io::Result<()> {
    if holds_exactly(root, to, bytes).await {
        return Ok(());
    }
    beneath::write(root, to, bytes, None).await
}

/// Whether `to` is a regular file holding exactly `bytes`. Whatever the
/// program left there, this neither blocks nor reads more than one byte
/// past the template: the open is O_NONBLOCK (a FIFO would otherwise wait
/// for a writer forever, stalling the session's creation) and O_NOFOLLOW,
/// the type is checked on the open file, and the read is bounded (an
/// 8 GiB sparse file is not read into memory to say "no").
async fn holds_exactly(root: &Path, to: &Path, bytes: &[u8]) -> bool {
    use tokio::io::AsyncReadExt;
    if beneath::check(root, to).is_err() {
        return false;
    }
    let Ok(file) = tokio::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(to)
        .await
    else {
        return false;
    };
    match file.metadata().await {
        Ok(meta) if meta.is_file() && meta.len() == bytes.len() as u64 => {}
        _ => return false,
    }
    let mut existing = Vec::with_capacity(bytes.len() + 1);
    file.take(bytes.len() as u64 + 1).read_to_end(&mut existing).await.is_ok() && existing == bytes
}

pub async fn scaffold(language: Language, root: &Path) -> std::io::Result<()> {
    let source = project_root();
    // Every write lands through `beneath`: these names are fixed, and a
    // program run in the workspace could have left a link at any of them.
    // Templates are a few KiB, read whole to compare.
    let copy = |from: PathBuf, to: PathBuf| async move {
        let bytes = tokio::fs::read(&from).await?;
        write_if_changed(root, &to, &bytes).await
    };
    match language {
        Language::Zig => {
            copy(
                source.join("zig/session-template/build.zig"),
                root.join("build.zig"),
            )
            .await?;
            copy_once(
                root,
                source.join("zig/session-template/build.zig.zon"),
                root.join("build.zig.zon"),
            )
            .await?;
            copy(
                source.join("zig/session-template/zls.json"),
                root.join("zls.json"),
            )
            .await?;
            copy(
                source.join("zig/runtime/runzig_runtime.zig"),
                root.join("generated/runzig_runtime.zig"),
            )
            .await?;
            copy(
                source.join("zig/test-runner/runzig_test_runner.zig"),
                root.join("runzig_test_runner.zig"),
            )
            .await?;
            write_if_changed(root, &root.join("test_root.zig"), b"comptime {}\n").await?;
        }
        Language::Rust => {
            copy_once(
                root,
                source.join("rust/session-template/Cargo.toml"),
                root.join("Cargo.toml"),
            )
            .await?;
            copy(
                source.join("rust/runtime/atomis_runtime.rs"),
                root.join("generated/atomis_runtime.rs"),
            )
            .await?;
        }
        Language::Go => {
            copy_once(
                root,
                source.join("go/session-template/go.mod"),
                root.join("go.mod"),
            )
            .await?;
            copy(
                source.join("go/runtime/atomis_runtime.go"),
                root.join("generated/atomis_runtime.go"),
            )
            .await?;
        }
        Language::Ts => {
            copy_once(
                root,
                source.join("ts/session-template/package.json"),
                root.join("package.json"),
            )
            .await?;
            copy(
                source.join("ts/runtime/atomis_runtime.mjs"),
                root.join("generated/__atomis_runtime.mjs"),
            )
            .await?;
            let type_roots = source
                .join("node_modules/@types")
                .to_string_lossy()
                .replace('\\', "/");
            let tsconfig = format!(
                "{}\n",
                serde_json::to_string_pretty(&serde_json::json!({
                    "compilerOptions": {
                        "strict": true,
                        "noEmit": true,
                        "target": "ES2023",
                        "module": "nodenext",
                        "moduleResolution": "nodenext",
                        "allowImportingTsExtensions": true,
                        "skipLibCheck": true,
                        "allowJs": true,
                        "typeRoots": [type_roots],
                        "types": ["node"],
                    },
                    "include": ["src"],
                }))
                .expect("static json")
                .replace("  ", "\t")
            );
            write_if_changed(root, &root.join("tsconfig.json"), tsconfig.as_bytes()).await?;
        }
        Language::Py => {
            copy(
                source.join("python/runtime/sitecustomize.py"),
                root.join("generated/sitecustomize.py"),
            )
            .await?;
            copy_once(
                root,
                source.join("python/session-template/pyproject.toml"),
                root.join("pyproject.toml"),
            )
            .await?;
            // The template's floor is the oldest Python Atomis runs on, which
            // made uv resolve for every version since: a package that needs
            // a newer one was "unsatisfiable" on a machine that has it. The
            // floor becomes the interpreter actually here — also in
            // workspaces made before, as long as the line is still ours.
            let manifest = root.join("pyproject.toml");
            if let (Some(version), Ok(text)) = (python_minor().await, beneath::read(root, &manifest).await) {
                let text = String::from_utf8_lossy(&text);
                if let Some(updated) = with_python_floor(&text, version) {
                    beneath::write(root, &manifest, updated, None).await?;
                }
            }
            // pyright looks for packages in the interpreter it finds, not in
            // the workspace's venv, so everything the Dependencies tab
            // installed showed as unresolved.
            beneath::write(
                root,
                &root.join("pyrightconfig.json"),
                "{\n\t\"venvPath\": \".\",\n\t\"venv\": \".venv\"\n}\n",
                None,
            )
            .await?;
        }
        Language::C => {
            copy(
                source.join("cfamily/runtime/atomis_runtime.h"),
                root.join("generated/atomis_runtime.h"),
            )
            .await?;
        }
        Language::Cpp => {
            // The one of C++ includes the one of C.
            copy(
                source.join("cfamily/runtime/atomis_runtime.h"),
                root.join("generated/atomis_runtime.h"),
            )
            .await?;
            copy(
                source.join("cfamily/runtime/atomis_runtime.hpp"),
                root.join("generated/atomis_runtime.hpp"),
            )
            .await?;
        }
    }
    Ok(())
}

#[cfg(test)]
mod scaffold_tests {
    #[tokio::test]
    async fn a_second_scaffold_rewrites_nothing_that_is_already_right() {
        let root = std::env::temp_dir().join(format!("atomis-scaffold-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&root).unwrap();
        super::scaffold(super::Language::Zig, &root).await.expect("scaffold");
        let modified = |name: &str| std::fs::metadata(root.join(name)).and_then(|meta| meta.modified()).unwrap();
        let before = (modified("build.zig"), modified("test_root.zig"));
        std::thread::sleep(std::time::Duration::from_millis(20));
        // Pre-fix every file was replaced again: a peer's build reading
        // build.zig saw it swapped under it, and every mtime moved.
        super::scaffold(super::Language::Zig, &root).await.expect("again");
        assert_eq!((modified("build.zig"), modified("test_root.zig")), before);
        // A file that drifted from the template is still put right.
        std::fs::write(root.join("build.zig"), "stale").unwrap();
        super::scaffold(super::Language::Zig, &root).await.expect("repair");
        assert_ne!(std::fs::read_to_string(root.join("build.zig")).unwrap(), "stale");
        std::fs::remove_dir_all(&root).unwrap();
    }

    #[tokio::test]
    async fn a_fifo_or_a_huge_file_at_a_scaffold_target_is_replaced_without_waiting() {
        let root = std::env::temp_dir().join(format!("atomis-scaffold-odd-{}", crate::util::random_hex(8)));
        std::fs::create_dir_all(&root).unwrap();
        // A FIFO: pre-fix the comparison's open waited for a writer forever.
        let fifo = std::ffi::CString::new(root.join("build.zig").into_os_string().into_encoded_bytes()).unwrap();
        // SAFETY: `fifo` is a NUL-terminated path that outlives the call.
        assert_eq!(unsafe { libc::mkfifo(fifo.as_ptr(), 0o644) }, 0);
        // A sparse 8 GiB file: pre-fix read whole into memory to compare.
        std::fs::File::create(root.join("zls.json")).unwrap().set_len(8 << 30).unwrap();
        let scaffolded = tokio::time::timeout(
            std::time::Duration::from_secs(10),
            super::scaffold(super::Language::Zig, &root),
        )
        .await;
        if scaffolded.is_err() {
            // Let a blocked open go, so the test can end and report.
            use std::os::unix::fs::OpenOptionsExt;
            let _ = std::fs::OpenOptions::new()
                .write(true)
                .custom_flags(libc::O_NONBLOCK)
                .open(root.join("build.zig"));
        }
        scaffolded.expect("scaffold stalled").expect("scaffold");
        for name in ["build.zig", "zls.json"] {
            let meta = std::fs::symlink_metadata(root.join(name)).unwrap();
            assert!(meta.is_file() && meta.len() < 1 << 20, "{name} replaced by the template");
        }
        std::fs::remove_dir_all(&root).unwrap();
    }
}

#[cfg(test)]
mod python_floor_tests {
    #[test]
    fn the_template_python_floor_follows_the_interpreter_and_a_users_is_kept() {
        let template = "[project]\nname = \"x\"\nrequires-python = \">=3.9\"\ndependencies = []\n";
        assert_eq!(
            super::with_python_floor(template, "3.13").as_deref(),
            Some("[project]\nname = \"x\"\nrequires-python = \">=3.13\"\ndependencies = []\n")
        );
        assert_eq!(super::with_python_floor(template, "3.9"), None);
        assert_eq!(super::with_python_floor("requires-python = \">=3.11\"\n", "3.13"), None);
    }
}

/// The gates that switch a whole language on or off from what its
/// toolchain's `--version` printed.
#[cfg(test)]
mod version_gate_tests {
    use super::*;

    #[test]
    fn go_needs_1_22() {
        assert!(go_compatible("go version go1.22.3 linux/amd64"));
        assert!(go_compatible("go version go1.27.5 darwin/arm64"));
        assert!(go_compatible("go version go1.22rc1 linux/amd64"));
        assert!(!go_compatible("go version go1.21.9 linux/amd64"));
        // Two digits compared as a number, not as text.
        assert!(!go_compatible("go version go1.9.7 linux/amd64"));
        assert!(!go_compatible("go: command not found"));
    }

    #[test]
    fn node_needs_22_18_for_type_stripping() {
        assert!(node_compatible("v22.18.0"));
        assert!(node_compatible("v22.23.3\n"));
        assert!(node_compatible("v24.1.0"));
        assert!(!node_compatible("v22.17.1"));
        assert!(!node_compatible("v20.19.0"));
        assert!(!node_compatible("22.18.0"));
    }

    #[test]
    fn python_needs_3_9() {
        assert!(python_compatible("Python 3.9.18"));
        assert!(python_compatible("Python 3.13.1"));
        assert!(!python_compatible("Python 3.8.10"));
        assert!(!python_compatible("Python 2.7.18"));
    }

    #[test]
    fn clang_needs_15_whoever_built_it() {
        assert!(clang_compatible("clang version 15.0.7"));
        assert!(clang_compatible("Ubuntu clang version 18.1.3 (1ubuntu1)"));
        assert!(clang_compatible("Apple clang version 16.0.0 (clang-1600.0.26.6)"));
        assert!(!clang_compatible("Debian clang version 14.0.6"));
        assert!(!clang_compatible("gcc (GCC) 14.2.1"));
    }

    #[test]
    fn cargo_needs_1_75() {
        assert!(cargo_compatible("cargo 1.75.0 (1d8b05cdd 2023-11-20)"));
        assert!(cargo_compatible("cargo 1.96.0 (abcdef 2026-10-01)"));
        assert!(cargo_compatible("cargo 1.100.0-nightly"));
        assert!(!cargo_compatible("cargo 1.74.1 (ecb9851af 2023-10-18)"));
        assert!(!cargo_compatible("rustc 1.80.0"));
    }

    #[test]
    fn zig_and_zls_need_0_17() {
        assert!(zig_compatible("0.17.1"));
        assert!(zls_compatible("0.17.1"));
        assert!(!zig_compatible("0.16.0"));
        assert!(!zig_compatible("0.18.0-dev.1+abc"));
    }
}
