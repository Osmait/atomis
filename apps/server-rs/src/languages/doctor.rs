//! /api/doctor mirrored from doctor.ts: informative toolchain checks plus a
//! native compile/run, temp-storage and fd-3 smoke test.


use serde::Serialize;

#[derive(Debug, Clone, Serialize)]
pub struct DoctorCheck {
    pub name: String,
    pub ok: bool,
    pub detected: String,
    pub expected: String,
    pub command: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub help: Option<String>,
    /// A failed optional check degrades one language; it does not fail the
    /// doctor as a whole.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub optional: bool,
}

/// Each probe gets this long: one hung tool must not hang `/api/doctor`.
const PROBE_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(10);

async fn command(
    command: &str,
    args: &[&str],
    cwd: Option<&std::path::Path>,
) -> (Option<i32>, String, String) {
    let mut cmd = tokio::process::Command::new(command);
    cmd.args(args)
        .stdin(std::process::Stdio::null())
        .stdout(std::process::Stdio::piped())
        .stderr(std::process::Stdio::piped())
        .kill_on_drop(true);
    if let Some(cwd) = cwd {
        cmd.current_dir(cwd);
    }
    match tokio::time::timeout(PROBE_TIMEOUT, cmd.output()).await {
        Ok(Ok(output)) => (
            output.status.code(),
            String::from_utf8_lossy(&output.stdout).to_string(),
            String::from_utf8_lossy(&output.stderr).to_string(),
        ),
        Ok(Err(error)) => (None, String::new(), error.to_string()),
        Err(_) => (None, String::new(), format!("no answer within {} s", PROBE_TIMEOUT.as_secs())),
    }
}

/// Starts a language server the way a session does and waits for its answer
/// to `initialize`. A version flag proves little: the TS server printed one
/// with no tsserver to load, and pyright's probe is a different binary from
/// the server a session starts.
async fn lsp_initializes(language: crate::protocol::Language, command: &str) -> Result<(), String> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let root = std::env::temp_dir().join(format!("atomis-doctor-lsp-{}", crate::util::random_hex(6)));
    tokio::fs::create_dir_all(&root).await.map_err(|error| error.to_string())?;
    let outcome = async {
        let mut child = tokio::process::Command::new(command)
            .args(crate::languages::packs::lsp_args(language, &root))
            .current_dir(&root)
            .stdin(std::process::Stdio::piped())
            .stdout(std::process::Stdio::piped())
            .stderr(std::process::Stdio::null())
            .kill_on_drop(true)
            .spawn()
            .map_err(|error| error.to_string())?;
        let uri = format!("file://{}", root.to_string_lossy());
        let body = serde_json::json!({
            "jsonrpc": "2.0",
            "id": 1,
            "method": "initialize",
            "params": {
                "processId": null,
                "rootUri": uri,
                "capabilities": {},
                "workspaceFolders": [{ "uri": uri, "name": "doctor" }],
            },
        })
        .to_string();
        let mut stdin = child.stdin.take().ok_or("no stdin")?;
        stdin
            .write_all(format!("Content-Length: {}\r\n\r\n{body}", body.len()).as_bytes())
            .await
            .map_err(|error| error.to_string())?;
        let mut stdout = child.stdout.take().ok_or("no stdout")?;
        let mut framer = crate::ws::lsp::LspFramer::new();
        let mut buffer = [0u8; 8192];
        let answered = tokio::time::timeout(PROBE_TIMEOUT, async {
            loop {
                let n = stdout.read(&mut buffer).await.unwrap_or(0);
                if n == 0 {
                    return Err("exited before answering initialize".to_string());
                }
                // Whole frames only: a read can end anywhere, mid-message
                // included. Servers log through notifications first; the
                // answer is the message that carries our id.
                for message in framer.push(&buffer[..n])? {
                    if message.get("id") != Some(&serde_json::json!(1)) {
                        continue;
                    }
                    return match (message.get("result"), message.get("error")) {
                        (Some(_), None) => Ok(()),
                        (_, Some(error)) => Err(format!(
                            "initialize failed: {}",
                            error.get("message").and_then(serde_json::Value::as_str).unwrap_or("no message")
                        )),
                        (None, None) => Err("initialize answered with neither result nor error".to_string()),
                    };
                }
            }
        })
        .await;
        drop(stdin);
        let _ = child.start_kill();
        answered.unwrap_or_else(|_| Err(format!("no answer to initialize within {} s", PROBE_TIMEOUT.as_secs())))
    }
    .await;
    let _ = tokio::fs::remove_dir_all(&root).await;
    outcome
}

fn language_label(language: crate::protocol::Language) -> &'static str {
    use crate::protocol::Language;
    match language {
        Language::Zig => "Zig",
        Language::Rust => "Rust",
        Language::Go => "Go",
        Language::Ts => "TS",
        Language::Py => "Python",
        Language::C => "C",
        Language::Cpp => "C++",
    }
}

/// One optional tool: version probe judged by the same rule sessions use,
/// plus, for a language server, a real start.
async fn optional_check(
    group: &'static str,
    check: &'static crate::languages::packs::ToolCheck,
    server: Option<(crate::protocol::Language, &'static str)>,
) -> DoctorCheck {
    let (code, stdout, stderr) = command(check.command, check.args, None).await;
    let first_line = stdout.trim().lines().next().unwrap_or("").to_string();
    let detected = if !first_line.is_empty() {
        first_line.clone()
    } else if !stderr.trim().is_empty() {
        stderr.trim().lines().next().unwrap_or("").to_string()
    } else {
        "not found".to_string()
    };
    let mut ok = code == Some(0) && (check.compatible)(&first_line);
    let mut detected = detected;
    if ok {
        if let Some((language, server)) = server {
            if let Err(error) = lsp_initializes(language, server).await {
                ok = false;
                detected = format!("{detected}; {server} does not start: {error}");
            }
        }
    }
    DoctorCheck {
        name: format!("{group} {}", server.map_or(check.command, |(_, server)| server)),
        ok,
        detected: if ok { detected } else { format!("{detected} — {group} support degraded") },
        expected: format!("{} (optional)", check.expected),
        command: format!("{} {}", check.command, check.args.join(" ")),
        help: None,
        optional: true,
    }
}

/// A package manager the Dependencies tab runs.
async fn manager_check(group: &'static str, tool: &'static str) -> DoctorCheck {
    let (code, stdout, stderr) = command(tool, &["--version"], None).await;
    let detected = stdout
        .trim()
        .lines()
        .next()
        .filter(|line| !line.is_empty())
        .or_else(|| stderr.trim().lines().next())
        .unwrap_or("not found")
        .to_string();
    DoctorCheck {
        name: format!("{group} {tool}"),
        ok: code == Some(0),
        detected,
        expected: format!("any (optional, enables {group} dependencies)"),
        command: format!("{tool} --version"),
        help: None,
        optional: true,
    }
}

/// How old an answer of the doctor may be: enough for a page that asks two
/// times, and little for a person who installs a tool and asks again.
const FRESH: std::time::Duration = std::time::Duration::from_secs(10);

/// The answer of the doctor for whoever asks now. It starts all toolchains
/// and language servers, so it never runs two times at once: who comes while
/// it runs gets the same answer.
pub async fn shared_doctor() -> Vec<DoctorCheck> {
    static LAST: Shared<Vec<DoctorCheck>> = Shared::new();
    LAST.get(FRESH, run_doctor).await
}

struct Shared<T>(tokio::sync::Mutex<Option<(std::time::Instant, T)>>);

impl<T: Clone> Shared<T> {
    const fn new() -> Self {
        Shared(tokio::sync::Mutex::const_new(None))
    }

    /// The last value, or a new one when that is older than `fresh`. When
    /// who waits for it goes away, the work stops and the next one starts it.
    async fn get<F: std::future::Future<Output = T>>(&self, fresh: std::time::Duration, make: impl FnOnce() -> F) -> T {
        let mut last = self.0.lock().await;
        if let Some((_, value)) = last.as_ref().filter(|(at, _)| at.elapsed() < fresh) {
            return value.clone();
        }
        let value = make().await;
        *last = Some((std::time::Instant::now(), value.clone()));
        value
    }
}

pub async fn run_doctor() -> Vec<DoctorCheck> {
    let mut checks = Vec::new();

    // The Node.js check becomes informative: the Rust server does not need
    // Node itself, but the TS/C instrumenters and TS sessions spawn `node`.
    let (code, stdout, stderr) = command("node", &["--version"], None).await;
    let detected = if stdout.trim().is_empty() {
        if stderr.trim().is_empty() {
            "not found".to_string()
        } else {
            stderr.trim().to_string()
        }
    } else {
        stdout.trim().to_string()
    };
    let node_major: u32 = detected
        .trim_start_matches('v')
        .split('.')
        .next()
        .and_then(|v| v.parse().ok())
        .unwrap_or(0);
    let _ = node_major;
    checks.push(DoctorCheck {
        name: "Node.js".to_string(),
        // The rule a TS session is judged by, so the two never disagree.
        ok: code == Some(0) && crate::languages::packs::node_compatible(&detected),
        detected: detected.trim_start_matches('v').to_string(),
        expected: "22.18+ (TS sessions run on its type stripping)".to_string(),
        command: "node --version".to_string(),
        help: Some("Install Node 22.18 or newer, then run: corepack enable && pnpm run doctor".to_string()),
        optional: false,
    });

    let sandbox = crate::exec::sandbox::detect_support();
    checks.push(DoctorCheck {
        name: "Sandbox".to_string(),
        // Informational: Atomis runs without it, degraded to "your code has
        // your permissions".
        ok: true,
        detected: match sandbox {
            crate::exec::sandbox::SandboxSupport::FilesAndNetwork => {
                "Landlock: workspace-only files, no TCP (UDP not covered)".to_string()
            }
            crate::exec::sandbox::SandboxSupport::FilesOnly => {
                "Landlock: workspace-only files (kernel < 6.7: TCP not confined)".to_string()
            }
            crate::exec::sandbox::SandboxSupport::Unsupported => {
                "unavailable — code runs with your permissions".to_string()
            }
        },
        expected: "Linux 6.7+ with Landlock (optional, enables Settings → Sandbox)".to_string(),
        command: "landlock_create_ruleset(ABI)".to_string(),
        help: (!sandbox.available()).then(|| {
            "Enable CONFIG_SECURITY_LANDLOCK and add landlock to lsm= on the kernel command line"
                .to_string()
        }),
        optional: false,
    });

    for tool in ["zig", "zls"] {
        let args: &[&str] = if tool == "zig" {
            &["version"]
        } else {
            &["--version"]
        };
        let (code, stdout, stderr) = command(tool, args, None).await;
        let detected = if !stdout.trim().is_empty() {
            stdout.trim().to_string()
        } else if !stderr.trim().is_empty() {
            stderr.trim().to_string()
        } else {
            "not found".to_string()
        };
        checks.push(DoctorCheck {
            name: if tool == "zig" {
                "Zig compiler".to_string()
            } else {
                "ZLS language server".to_string()
            },
            ok: code == Some(0) && detected.starts_with("0.17."),
            detected,
            expected: "0.17.x".to_string(),
            command: format!("{tool} {}", args.join(" ")),
            help: Some(format!(
                "Install {tool} 0.17.x on PATH. Atomis never downloads it automatically."
            )),
            optional: false,
        });
    }

    // Every optional tool at once, each under its own timeout. The rules
    // are the packs' own, so the doctor and a session never disagree.
    let mut probes: Vec<std::pin::Pin<Box<dyn std::future::Future<Output = DoctorCheck> + Send>>> = Vec::new();
    for pack in crate::languages::packs::PACKS.iter() {
        if pack.id == crate::protocol::Language::Zig {
            continue;
        }
        let group = language_label(pack.id);
        // C and C++ share clangd; checked once.
        let shares_server = pack.id == crate::protocol::Language::Cpp;
        probes.push(Box::pin(optional_check(group, &pack.run, None)));
        if let (Some(lsp), Some(server)) = (pack.lsp.as_ref(), pack.lsp_command) {
            if !shares_server {
                probes.push(Box::pin(optional_check(group, lsp, Some((pack.id, server)))));
            }
        }
    }
    probes.push(Box::pin(manager_check("TS", "npm")));
    probes.push(Box::pin(manager_check("Python", "uv")));
    checks.extend(futures_util::future::join_all(probes).await);

    // Native compile/run + writable temp storage.
    let directory = std::env::temp_dir().join(format!(
        "atomis-doctor-{}",
        crate::util::random_hex(6)
    ));
    let _ = tokio::fs::create_dir_all(&directory).await;
    let _ = tokio::fs::write(directory.join("main.zig"), "pub fn main() void {}\n").await;
    let (compile_code, _, compile_stderr) = command(
        "zig",
        &["build-exe", "main.zig", "-femit-bin=doctor-bin"],
        Some(&directory),
    )
    .await;
    let execute = if compile_code == Some(0) {
        command(
            &directory.join("doctor-bin").to_string_lossy(),
            &[],
            Some(&directory),
        )
        .await
    } else {
        (None, String::new(), "compile failed".to_string())
    };
    checks.push(DoctorCheck {
        name: "Native compile/run".to_string(),
        ok: compile_code == Some(0) && execute.0 == Some(0),
        detected: if compile_code == Some(0) {
            format!("exit {:?}", execute.0.unwrap_or(-1))
        } else {
            compile_stderr.trim().to_string()
        },
        expected: "temporary binary exits 0".to_string(),
        command: "zig build-exe main.zig -femit-bin=doctor-bin".to_string(),
        help: Some("Check compiler/linker availability and executable temp mounts.".to_string()),
        optional: false,
    });
    let writable = tokio::fs::write(directory.join(".probe"), "x").await.is_ok();
    checks.push(DoctorCheck {
        name: "Temporary storage".to_string(),
        ok: writable,
        detected: directory.to_string_lossy().to_string(),
        expected: "writable".to_string(),
        command: format!("test -w {}", directory.to_string_lossy()),
        help: None,
        optional: false,
    });

    // Probe descriptor fd 3 through the supervisor's own pipe machinery.
    let probe_result = {
        use crate::exec::supervisor::{run, ProcessLimits, RunOptions, StreamCallbacks};
        use std::sync::{Arc, Mutex};
        let script = directory.join("fd3.sh");
        let _ = tokio::fs::write(&script, "#!/bin/sh\nprintf 'probe\\n' >&3\n").await;
        let _ = command("chmod", &["+x", &script.to_string_lossy()], None).await;
        let captured: Arc<Mutex<Vec<u8>>> = Arc::new(Mutex::new(Vec::new()));
        let sink = Arc::clone(&captured);
        let result = run(
            &script.to_string_lossy(),
            &[],
            RunOptions {
                cwd: directory.clone(),
                limits: ProcessLimits::new(3000, 65536, 65536),
                cancel: tokio_util::sync::CancellationToken::new(),
                probe_fd: true,
                env: Vec::new(),
                sandbox: None,
                callbacks: StreamCallbacks {
                    stdout: None,
                    stderr: None,
                    probe: Some(Box::new(move |chunk: &[u8]| {
                        sink.lock().expect("probe sink").extend_from_slice(chunk);
                    })),
                    probe_capped: None,
                    quiet: None,
                },
            },
        )
        .await;
        let probe = String::from_utf8_lossy(&captured.lock().expect("probe sink")).to_string();
        (result.exit_code, probe)
    };
    checks.push(DoctorCheck {
        name: "Probe descriptor fd 3".to_string(),
        ok: probe_result.0 == Some(0) && probe_result.1 == "probe\n",
        detected: format!(
            "{{\"code\":{:?},\"probe\":{:?}}}",
            probe_result.0, probe_result.1
        ),
        expected: "separate inherited pipe".to_string(),
        command: "sh fd3.sh (fd 3 = pipe)".to_string(),
        help: None,
        optional: false,
    });
    let _ = tokio::fs::remove_dir_all(&directory).await;
    checks
}

#[cfg(test)]
mod shared_tests {
    use super::Shared;
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::time::Duration;

    #[tokio::test]
    async fn who_asks_at_the_same_time_gets_the_same_answer() {
        let shared = Shared::new();
        let runs = AtomicUsize::new(0);
        let make = || async {
            tokio::time::sleep(Duration::from_millis(30)).await;
            runs.fetch_add(1, Ordering::SeqCst)
        };
        let fresh = Duration::from_secs(60);
        assert_eq!(tokio::join!(shared.get(fresh, make), shared.get(fresh, make), shared.get(fresh, make)), (0, 0, 0));
        assert_eq!(shared.get(fresh, make).await, 0);
        assert_eq!(shared.get(Duration::ZERO, make).await, 1, "an old answer is not given");

        // One that goes away in the middle does not stop the others.
        let gone = tokio::time::timeout(Duration::from_millis(5), shared.get(Duration::ZERO, make)).await;
        assert!(gone.is_err());
        assert_eq!(shared.get(Duration::ZERO, make).await, 2);
    }
}
