//! Wire types mirrored from packages/protocol (TypeScript). Additive and
//! field-for-field identical JSON: the frontend must not distinguish the
//! Rust backend from the Node one.


use serde::{Deserialize, Serialize};

#[expect(dead_code, reason = "the wire version, mirrored from packages/protocol; nothing negotiates it yet")]
pub const PROTOCOL_VERSION: u8 = 1;
pub const MAX_SOURCE_BYTES: usize = 1024 * 1024;
pub const MAX_PROJECT_FILES: usize = 64;
pub const MAX_PROJECT_BYTES: usize = 8 * 1024 * 1024;
pub const MAX_RUNTIME_MESSAGE_BYTES: usize = MAX_SOURCE_BYTES + 64 * 1024;
/// The Input text piped to a program's stdin: an Advent of Code input is a
/// few dozen KiB, and it has to fit a runtime message.
pub const MAX_INPUT_BYTES: usize = 512 * 1024;
/// One message of interactive input: a typed (or pasted) line.
pub const MAX_TYPED_INPUT_BYTES: usize = 64 * 1024;
/// The close code of a runtime socket that a newer one for the same
/// session replaced: the client must not reconnect and take it back.
pub const RUNTIME_REPLACED_CLOSE_CODE: u16 = 4409;
/// The close code of a runtime socket whose session's workspace is being
/// deleted. Not the end: the deletion can still fail. The client goes on
/// as after any drop, and recovering the session tells it how it ended —
/// the workspace gone (404), or there after all, in a new session.
pub const WORKSPACE_DELETING_CLOSE_CODE: u16 = 4411;

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "lowercase")]
pub enum Language {
    Zig,
    Rust,
    Go,
    Ts,
    Py,
    C,
    Cpp,
}

pub const LANGUAGES: [Language; 7] = [
    Language::Zig,
    Language::Rust,
    Language::Go,
    Language::Ts,
    Language::Py,
    Language::C,
    Language::Cpp,
];

impl Language {
    pub fn as_str(self) -> &'static str {
        match self {
            Language::Zig => "zig",
            Language::Rust => "rust",
            Language::Go => "go",
            Language::Ts => "ts",
            Language::Py => "py",
            Language::C => "c",
            Language::Cpp => "cpp",
        }
    }

    pub fn parse(value: &str) -> Option<Language> {
        LANGUAGES.iter().copied().find(|l| l.as_str() == value)
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "snake_case")]
pub enum RunState {
    Idle,
    Debouncing,
    Instrumenting,
    Compiling,
    Running,
    Testing,
    Succeeded,
    CompileError,
    RuntimeError,
    TimedOut,
    Cancelled,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct SourceRange {
    pub start_line: u32,
    pub start_column: u32,
    pub end_line: u32,
    pub end_column: u32,
    #[cfg_attr(test, ts(type = "number"))]
    pub start_byte: u64,
    #[cfg_attr(test, ts(type = "number"))]
    pub end_byte: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct ProbeDescriptor {
    pub probe_id: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub path: Option<String>,
    pub name: String,
    pub supported: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub reason: Option<String>,
    pub original_range: SourceRange,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    #[cfg_attr(test, ts(type = "number"))]
    pub insertion_byte: Option<u64>,
    pub mode: ProbeMode,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "lowercase")]
pub enum ProbeMode {
    Auto,
    Manual,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct TestCase {
    pub test_id: String,
    pub path: String,
    pub name: String,
    pub line: u32,
    pub column: u32,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "snake_case")]
pub enum TestStatus {
    Passed,
    Failed,
    Skipped,
    Leaked,
    TimedOut,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "lowercase")]
pub enum Severity {
    Error,
    Warning,
    Information,
    Hint,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct AppDiagnostic {
    pub message: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub path: Option<String>,
    pub severity: Severity,
    pub line: u32,
    pub column: u32,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub end_line: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub end_column: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    #[cfg_attr(test, ts(type = "string | number"))]
    pub code: Option<serde_json::Value>,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub source: Option<String>,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
pub struct ProjectFile {
    pub path: String,
    pub uri: String,
    pub source: String,
}

#[derive(Debug, Clone, Serialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
#[cfg_attr(not(test), expect(dead_code, reason = "exported to TypeScript by the bindings test; the server still builds the map as JSON (MYP-877)"))]
pub struct ToolchainVersions {
    pub run: String,
    pub lsp: String,
}

#[derive(Debug, Clone, Serialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct CreateSessionResponse {
    pub session_id: String,
    pub auth_token: String,
    pub language: Language,
    pub document_uri: String,
    pub zig_version: String,
    pub zls_version: String,
    pub rustc_version: String,
    pub cargo_version: String,
    pub rust_analyzer_version: String,
    // Deliberately untyped on this side: the doctor fills it per language.
    // `lsp` is "checking" in a session that began before the language
    // server said its version; its socket is refused if it is of no use.
    #[cfg_attr(test, ts(type = "Partial<Record<string, { run: string, lsp: string }>>"))]
    pub toolchains: serde_json::Map<String, serde_json::Value>,
    pub initial_source: String,
    pub files: Vec<ProjectFile>,
    #[cfg_attr(test, ts(type = "Partial<Record<string, string>>"))]
    pub degraded: serde_json::Map<String, serde_json::Value>,
    /// What this kernel can enforce: "files+network", "files" or
    /// "unsupported".
    /// One of "files+network", "files" or "unsupported".
    #[cfg_attr(test, ts(type = "\"files+network\" | \"files\" | \"unsupported\""))]
    pub sandbox_support: String,
    /// Whether new sessions start sandboxed (true wherever it is available).
    pub sandbox: bool,
    /// The persistent workspace this session is attached to, if any.
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub workspace: Option<WorkspaceMeta>,
    /// The text piped to the program's stdin on every run; the workspace's
    /// saved one, or empty.
    pub input: String,
    /// The port the program listens on when run as a server (its PORT).
    pub http_port: u16,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "lowercase")]
pub enum WorkspaceScaffold {
    /// Every supported language's example files (the original workspace).
    #[default]
    Demo,
    /// Only the chosen language's entry file.
    Minimal,
}

#[derive(Debug, Clone, Deserialize, Default)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(deny_unknown_fields)]
pub struct CreateSessionRequest {
    #[cfg_attr(test, ts(optional))]
    pub language: Option<Language>,
    #[cfg_attr(test, ts(optional))]
    pub scaffold: Option<WorkspaceScaffold>,
    /// Attach to a persistent workspace instead of a throwaway session.
    #[cfg_attr(test, ts(optional))]
    pub workspace: Option<String>,
    /// Restore a local mirror into a NEW scratch session only.
    #[cfg_attr(test, ts(optional))]
    pub files: Option<Vec<SourceFile>>,
    /// The new scratch session's Input text (a demo's). Never a workspace's:
    /// that one keeps its own.
    #[cfg_attr(test, ts(optional))]
    pub input: Option<String>,
    /// Packages the new scratch session installs when its runtime socket
    /// attaches, before its first run (a demo built on a framework). Each is
    /// what the Dependencies view would take; `name[a,b]` asks Cargo for
    /// features a and b.
    #[cfg_attr(test, ts(optional))]
    pub dependencies: Option<Vec<String>>,
    /// The expired session of the same workspace this one replaces, with
    /// its token as proof: the workspace's run of writes from that session
    /// continues as this one's, so replaying edits whose acknowledgement
    /// was lost is not mistaken for a conflict.
    #[cfg_attr(test, ts(optional))]
    pub continues: Option<SessionCredentials>,
}

#[derive(Debug, Clone, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
pub struct SessionCredentials {
    pub session_id: String,
    pub auth_token: String,
}

/// At most this many dependencies in a new session.
pub const MAX_SESSION_DEPENDENCIES: usize = 16;

/// A dependency as the user typed it, trimmed once and checked here: the
/// value that reaches the command line and the manifest edit is the very
/// one that was checked.
///
/// It is passed as an argv entry, never through a shell, so the real guard
/// is that it cannot start with `-` (an option); the rest keeps it bounded
/// and free of anything that only makes sense to a shell. Version
/// specifiers are names here: `requests>=2.31`, `fastapi[standard]>=0.115`.
#[derive(Debug, Clone, PartialEq, Eq, Deserialize)]
#[serde(try_from = "String")]
pub struct DependencyName(String);

impl TryFrom<String> for DependencyName {
    type Error = String;

    fn try_from(raw: String) -> Result<Self, String> {
        let name = raw.trim();
        if name.is_empty() || name.len() > 214 {
            return Err("dependency name length".into());
        }
        if name.starts_with('-') {
            return Err("dependency name may not start with '-'".into());
        }
        if name
            .chars()
            .any(|c| c.is_control() || c.is_whitespace() || "\"'`$;&|()".contains(c))
        {
            return Err("dependency name has invalid characters".into());
        }
        Ok(DependencyName(name.to_string()))
    }
}

impl DependencyName {
    pub fn as_str(&self) -> &str {
        &self.0
    }
}

impl std::fmt::Display for DependencyName {
    fn fmt(&self, formatter: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        formatter.write_str(&self.0)
    }
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
pub struct SourceFile {
    pub path: String,
    pub source: String,
}

pub fn validate_source_files(files: &[SourceFile]) -> Result<(), String> {
    if files.is_empty() || files.len() > MAX_PROJECT_FILES {
        return Err("A project must contain 1..64 files".into());
    }
    let mut seen = std::collections::HashSet::new();
    let mut bytes = 0;
    for file in files {
        valid_project_path(&file.path)?;
        if !seen.insert(&file.path) { return Err("Duplicate file path".into()); }
        if file.source.len() > MAX_SOURCE_BYTES { return Err("Source exceeds 1 MiB".into()); }
        bytes += file.source.len();
    }
    if bytes > MAX_PROJECT_BYTES { return Err("Project source exceeds 8 MiB".into()); }
    for file in files {
        if files.iter().any(|other| other.path.starts_with(&format!("{}/", file.path))) {
            return Err("A file cannot also be a directory".into());
        }
    }
    Ok(())
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct ProbeFieldLayout {
    pub name: String,
    pub type_name: String,
    pub offset: u32,
    pub size: u32,
    pub preview: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct LoopInfo {
    pub line: u32,
    pub column: u32,
    pub variable: String,
    pub value: String,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct LogSourceLocation {
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub path: Option<String>,
    pub line: u32,
    pub column: u32,
    pub execution_index: u32,
    #[serde(rename = "loop", skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub loop_info: Option<LoopInfo>,
}

#[derive(Debug, Clone, Serialize, Default)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct RunResult {
    pub instrumentation_ms: f64,
    pub compilation_ms: f64,
    pub execution_ms: f64,
    pub exit_code: Option<i32>,
    pub signal: Option<String>,
    pub timed_out: bool,
    pub cancelled: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub reason: Option<String>,
}

// ── Client → server messages — strict, validated here. (The zod schemas
// in packages/protocol are looser in places — UTF-16 counts vs bytes,
// unchecked control characters — and the web client does not run them at
// runtime; THIS validation is the contract.) ──

#[derive(Debug, Clone, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(tag = "type")]
pub enum RuntimeClientMessage {
    #[serde(rename = "document.update")]
    DocumentUpdate {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "number"))]
        version: u64,
        #[serde(default = "default_entry_path")]
        path: String,
        source: String,
        /// The workspace revision this edit was built on. Absent from a
        /// scratch session, and from a client that has not been told one.
        #[serde(default, rename = "baseRevision")]
        #[cfg_attr(test, ts(optional, type = "number"))]
        base_revision: Option<u64>,
    },
    #[serde(rename = "file.create")]
    FileCreate {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "number"))]
        version: u64,
        path: String,
        source: String,
        #[serde(default, rename = "baseRevision")]
        #[cfg_attr(test, ts(optional, type = "number"))]
        base_revision: Option<u64>,
    },
    #[serde(rename = "file.rename")]
    FileRename {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "number"))]
        version: u64,
        path: String,
        #[serde(rename = "newPath")]
        new_path: String,
        #[serde(default, rename = "baseRevision")]
        #[cfg_attr(test, ts(optional, type = "number"))]
        base_revision: Option<u64>,
    },
    #[serde(rename = "file.delete")]
    FileDelete {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "number"))]
        version: u64,
        path: String,
        #[serde(default, rename = "baseRevision")]
        #[cfg_attr(test, ts(optional, type = "number"))]
        base_revision: Option<u64>,
    },
    #[serde(rename = "workspace.reset")]
    WorkspaceReset {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "number"))]
        version: u64,
        scaffold: WorkspaceScaffold,
        #[serde(default, rename = "baseRevision")]
        #[cfg_attr(test, ts(optional, type = "number"))]
        base_revision: Option<u64>,
    },
    /// Replaces the Input text: what the program reads on stdin from the
    /// next run on. Reruns like an edit when Auto Run is on.
    #[serde(rename = "input.update")]
    InputUpdate {
        #[serde(rename = "sessionId")]
        session_id: String,
        text: String,
    },
    #[serde(rename = "run.request")]
    RunRequest {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "number"))]
        version: u64,
        #[expect(dead_code, reason = "sent by the client for every run; no run branches on why it was asked for")]
        reason: RunReason,
        #[cfg_attr(test, ts(optional))]
        language: Option<Language>,
        /// The program reads what the user types (stdin.write) rather than
        /// the Input text, with minutes rather than seconds to wait for it.
        #[serde(default)]
        #[cfg_attr(test, ts(optional))]
        interactive: Option<bool>,
    },
    /// Typed input for the interactive run's program; `eof` closes its
    /// stdin after `data`.
    #[serde(rename = "stdin.write")]
    StdinWrite {
        #[serde(rename = "sessionId")]
        session_id: String,
        data: String,
        #[serde(default)]
        #[cfg_attr(test, ts(optional))]
        eof: Option<bool>,
    },
    #[serde(rename = "run.cancel")]
    RunCancel {
        #[serde(rename = "sessionId")]
        session_id: String,
    },
    #[serde(rename = "settings.update")]
    SettingsUpdate {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[serde(rename = "autoRun")]
        auto_run: bool,
        #[serde(rename = "autoInspect")]
        auto_inspect: bool,
        #[serde(rename = "debounceMs")]
        #[cfg_attr(test, ts(type = "number"))]
        debounce_ms: u64,
        #[serde(rename = "timeoutMs")]
        #[cfg_attr(test, ts(type = "number"))]
        timeout_ms: u64,
        #[serde(rename = "manualProbeIds")]
        manual_probe_ids: Vec<String>,
        #[serde(default)]
        #[cfg_attr(test, ts(optional))]
        sandbox: Option<bool>,
        #[serde(default)]
        #[cfg_attr(test, ts(optional))]
        network: Option<bool>,
        /// Run the program as a server, reached through the HTTP proxy.
        #[serde(default)]
        #[cfg_attr(test, ts(optional))]
        serve: Option<bool>,
    },
    #[serde(rename = "deps.list")]
    DepsList {
        #[serde(rename = "sessionId")]
        session_id: String,
    },
    #[serde(rename = "deps.add")]
    DepsAdd {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "string"))]
        name: DependencyName,
    },
    #[serde(rename = "deps.remove")]
    DepsRemove {
        #[serde(rename = "sessionId")]
        session_id: String,
        #[cfg_attr(test, ts(type = "string"))]
        name: DependencyName,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "snake_case")]
pub enum DepsState {
    Idle,
    Installing,
    Removing,
    Failed,
}

fn default_entry_path() -> String {
    "main.zig".to_string()
}

#[derive(Debug, Clone, Copy, Deserialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "lowercase")]
pub enum RunReason {
    Manual,
    Auto,
}

impl RuntimeClientMessage {
    /// The document version an edit or file operation was sent at.
    pub fn mutation_version(&self) -> Option<u64> {
        match self {
            RuntimeClientMessage::DocumentUpdate { version, .. }
            | RuntimeClientMessage::FileCreate { version, .. }
            | RuntimeClientMessage::FileRename { version, .. }
            | RuntimeClientMessage::FileDelete { version, .. }
            | RuntimeClientMessage::WorkspaceReset { version, .. } => Some(*version),
            _ => None,
        }
    }

    /// Whether this creates, renames or deletes a file: what a client
    /// applies ahead of the answer and must undo on a refusal.
    pub fn is_file_operation(&self) -> bool {
        matches!(
            self,
            RuntimeClientMessage::FileCreate { .. }
                | RuntimeClientMessage::FileRename { .. }
                | RuntimeClientMessage::FileDelete { .. }
        )
    }

    pub fn session_id(&self) -> &str {
        match self {
            RuntimeClientMessage::DocumentUpdate { session_id, .. }
            | RuntimeClientMessage::FileCreate { session_id, .. }
            | RuntimeClientMessage::FileRename { session_id, .. }
            | RuntimeClientMessage::FileDelete { session_id, .. }
            | RuntimeClientMessage::WorkspaceReset { session_id, .. }
            | RuntimeClientMessage::InputUpdate { session_id, .. }
            | RuntimeClientMessage::StdinWrite { session_id, .. }
            | RuntimeClientMessage::RunRequest { session_id, .. }
            | RuntimeClientMessage::RunCancel { session_id }
            | RuntimeClientMessage::SettingsUpdate { session_id, .. }
            | RuntimeClientMessage::DepsList { session_id }
            | RuntimeClientMessage::DepsAdd { session_id, .. }
            | RuntimeClientMessage::DepsRemove { session_id, .. } => session_id,
        }
    }

    /// zod-parity validation beyond serde's shape checks.
    pub fn validate(&self) -> Result<(), String> {
        let check_version = |version: u64| -> Result<(), String> {
            if version == 0 {
                Err("version must be positive".into())
            } else {
                Ok(())
            }
        };
        match self {
            // Checked as they were parsed (`DependencyName`).
            RuntimeClientMessage::DepsAdd { .. }
            | RuntimeClientMessage::DepsRemove { .. }
            | RuntimeClientMessage::DepsList { .. } => Ok(()),
            RuntimeClientMessage::DocumentUpdate {
                version,
                path,
                source,
                ..
            }
            | RuntimeClientMessage::FileCreate {
                version,
                path,
                source,
                ..
            } => {
                check_version(*version)?;
                valid_project_path(path)?;
                if source.len() > MAX_SOURCE_BYTES {
                    return Err("Source exceeds 1 MiB".into());
                }
                Ok(())
            }
            RuntimeClientMessage::FileRename {
                version,
                path,
                new_path,
                ..
            } => {
                check_version(*version)?;
                valid_project_path(path)?;
                valid_project_path(new_path)
            }
            RuntimeClientMessage::FileDelete { version, path, .. } => {
                check_version(*version)?;
                valid_project_path(path)
            }
            RuntimeClientMessage::RunRequest { version, .. }
            | RuntimeClientMessage::WorkspaceReset { version, .. } => check_version(*version),
            RuntimeClientMessage::RunCancel { .. } => Ok(()),
            RuntimeClientMessage::InputUpdate { text, .. } => {
                if text.len() > MAX_INPUT_BYTES {
                    return Err("Input exceeds 512 KiB".into());
                }
                Ok(())
            }
            RuntimeClientMessage::StdinWrite { data, .. } => {
                if data.len() > MAX_TYPED_INPUT_BYTES {
                    return Err("Typed input exceeds 64 KiB".into());
                }
                Ok(())
            }
            RuntimeClientMessage::SettingsUpdate {
                debounce_ms,
                timeout_ms,
                manual_probe_ids,
                ..
            } => {
                if !(100..=500).contains(debounce_ms) {
                    return Err("debounceMs outside 100..500".into());
                }
                if !(100..=10_000).contains(timeout_ms) {
                    return Err("timeoutMs outside 100..10000".into());
                }
                if manual_probe_ids.len() > 1000
                    || manual_probe_ids
                        .iter()
                        .any(|id| id.is_empty() || id.len() > 128)
                {
                    return Err("invalid manualProbeIds".into());
                }
                Ok(())
            }
        }
    }
}

pub fn valid_project_path(value: &str) -> Result<(), String> {
    let ok = !value.is_empty()
        && value.len() <= 240
        && !value.starts_with('/')
        && !value.contains('\\')
        && !value.chars().any(|c| (c as u32) < 0x20)
        && value
            .split('/')
            .all(|part| !part.is_empty() && part != "." && part != "..");
    if ok {
        Ok(())
    } else {
        Err("Invalid project-relative path".into())
    }
}

/// A persistent workspace as the UI sees it. Declared here rather than in
/// the module that manages workspaces: this is a shape on the wire, and the
/// wire module is the one thing nothing else may depend on.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq, Eq)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct WorkspaceMeta {
    pub id: String,
    pub name: String,
    pub language: Language,
    #[cfg_attr(test, ts(type = "number"))]
    pub created_at: u64,
    #[cfg_attr(test, ts(type = "number"))]
    pub updated_at: u64,
}

/// One entry of a workspace's dependency manifest.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "camelCase")]
pub struct Dependency {
    pub name: String,
    /// Version as declared; empty when the manifest does not pin one.
    pub version: String,
    /// Required only through another module, as far as the manifest says
    /// (Go's `// indirect`). Absent otherwise.
    #[serde(skip_serializing_if = "Option::is_none")]
    #[cfg_attr(test, ts(optional))]
    pub indirect: Option<bool>,
}

/// The UI settings shared across devices, and a patch against them where a
/// `None` deletes the key.
pub type Preferences = std::collections::BTreeMap<String, String>;
pub type PreferencesPatch = std::collections::BTreeMap<String, Option<String>>;

// ── Server → client events ──

#[derive(Debug, Clone, Serialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(tag = "type")]
pub enum ServerEvent {
    #[serde(rename = "document.saved", rename_all = "camelCase")]
    DocumentSaved {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
    },
    #[serde(rename = "project.changed", rename_all = "camelCase")]
    ProjectChanged {
        files: Vec<ProjectFile>,
        #[cfg_attr(test, ts(type = "number"))]
        revision: u64,
    },
    #[serde(rename = "run.state", rename_all = "camelCase")]
    RunStateEvent {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        run_id: Option<String>,
        state: RunState,
    },
    /// How many sessions have this persistent workspace open, this one
    /// included. Sent only to workspace-backed sessions.
    #[serde(rename = "workspace.peers", rename_all = "camelCase")]
    WorkspacePeers { count: u32 },
    /// Another session sharing this workspace changed a file.
    #[serde(rename = "document.changed", rename_all = "camelCase")]
    DocumentChanged {
        path: String,
        source: String,
        #[cfg_attr(test, ts(type = "number"))]
        revision: u64,
    },
    /// The edit or file operation sent at `document_version` was not applied
    /// (a conflict, or an error reported beside this). The client stops
    /// holding it as unsaved work: it will never be acknowledged, and
    /// keeping it made every later recovery treat the session as dirty.
    ///
    /// A refused file operation (create, rename, delete) carries the files
    /// the store holds, so the client can undo what it applied ahead of the
    /// answer: a phantom file left active takes every keystroke into a
    /// file the server does not have.
    #[serde(rename = "document.refused", rename_all = "camelCase")]
    DocumentRefused {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        files: Option<Vec<ProjectFile>>,
    },
    /// A write was refused because the workspace moved on underneath it.
    #[serde(rename = "document.conflict", rename_all = "camelCase")]
    DocumentConflict {
        path: String,
        #[cfg_attr(test, ts(type = "number"))]
        revision: u64,
    },
    /// A setting changed on some device sharing this server.
    #[serde(rename = "preferences.changed", rename_all = "camelCase")]
    PreferencesChanged {
        /// Only the keys that changed; a null value means the key was removed.
        preferences: PreferencesPatch,
        /// The id the saving tab sent with its save, so that tab knows the
        /// change for its own; absent when the save carried none.
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        origin: Option<String>,
    },
    #[serde(rename = "project.files", rename_all = "camelCase")]
    ProjectFiles {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        files: Vec<ProjectFile>,
    },
    /// What the workspace declares, plus what the language supports.
    #[serde(rename = "deps.catalog", rename_all = "camelCase")]
    DepsCatalog {
        language: Language,
        /// None when the language has no package manager Atomis drives.
        supported: bool,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        manifest: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        input_hint: Option<String>,
        /// Installing runs code written by the package author (npm).
        runs_untrusted_code: bool,
        dependencies: Vec<Dependency>,
    },
    /// Progress of an install or removal, with its streamed output.
    #[serde(rename = "deps.state", rename_all = "camelCase")]
    DepsState {
        state: DepsState,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        name: Option<String>,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        error: Option<String>,
    },
    #[serde(rename = "deps.output", rename_all = "camelCase")]
    DepsOutput { stream: Stream, chunk: String },
    #[serde(rename = "probe.catalog", rename_all = "camelCase")]
    ProbeCatalog {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        probes: Vec<ProbeDescriptor>,
    },
    #[serde(rename = "test.catalog", rename_all = "camelCase")]
    TestCatalog {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        tests: Vec<TestCase>,
    },
    #[serde(rename = "test.result", rename_all = "camelCase")]
    TestResult {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        run_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        test_id: Option<String>,
        name: String,
        status: TestStatus,
        duration_ms: f64,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        message: Option<String>,
    },
    #[serde(rename = "test.summary", rename_all = "camelCase")]
    TestSummary {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        run_id: String,
        passed: u32,
        failed: u32,
        skipped: u32,
        leaked: u32,
        duration_ms: f64,
    },
    #[serde(rename = "probe_value", rename_all = "camelCase")]
    ProbeValue {
        /// Always 1; the client narrows on it.
        #[cfg_attr(test, ts(type = "1"))]
        protocol_version: u8,
        #[cfg_attr(test, ts(type = "\"probe_value\""))]
        kind: &'static str,
        session_id: String,
        run_id: String,
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        probe_id: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        path: Option<String>,
        name: String,
        line: u32,
        column: u32,
        type_name: String,
        preview: String,
        truncated: bool,
        #[cfg_attr(test, ts(type = "number"))]
        sequence: u64,
        #[cfg_attr(test, ts(type = "number"))]
        timestamp: u64,
        count: u32,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        bits: Option<u32>,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        #[cfg_attr(test, ts(type = "number"))]
        size_bytes: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        #[cfg_attr(test, ts(type = "number"))]
        align_bytes: Option<u64>,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        fields: Option<Vec<ProbeFieldLayout>>,
    },
    #[serde(rename = "output", rename_all = "camelCase")]
    Output {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        run_id: String,
        stream: Stream,
        category: OutputCategory,
        chunk: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        source_location: Option<LogSourceLocation>,
    },
    #[serde(rename = "diagnostics", rename_all = "camelCase")]
    Diagnostics {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        owner: String,
        diagnostics: Vec<AppDiagnostic>,
    },
    /// This run's program reads typed input (stdin.write) while it runs.
    #[serde(rename = "stdin.open", rename_all = "camelCase")]
    StdinOpen {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        run_id: String,
    },
    #[serde(rename = "run.finished", rename_all = "camelCase")]
    RunFinished {
        #[cfg_attr(test, ts(type = "number"))]
        document_version: u64,
        run_id: String,
        result: RunResult,
    },
    #[serde(rename = "server.error", rename_all = "camelCase")]
    ServerError {
        recoverable: bool,
        message: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        #[cfg_attr(test, ts(optional))]
        details: Option<String>,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "lowercase")]
pub enum Stream {
    Stdout,
    Stderr,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize)]
#[cfg_attr(test, derive(ts_rs::TS))]
#[cfg_attr(test, ts(export, export_to = "../../../packages/protocol/src/generated/"))]
#[serde(rename_all = "lowercase")]
pub enum OutputCategory {
    Program,
    Error,
}

// ── Default sources (byte-identical to packages/protocol) ──

pub const DEFAULT_ZIG_SOURCE: &str = r#"const std = @import("std");

pub fn main() void {
    const price: i32 = 40;
    const tax: i32 = 3;
    const total = price + tax;
    const values = [_]i32{ price, tax, total };

    _ = values;
}

fn applyTax(price: i32, tax: i32) i32 {
    return price + tax;
}

// Test blocks run after main(): check the tests panel →
test "applyTax adds the tax" {
    try std.testing.expectEqual(@as(i32, 43), applyTax(40, 3));
}

test "applyTax with zero tax" {
    try std.testing.expectEqual(@as(i32, 40), applyTax(40, 0));
}
"#;

pub const DEFAULT_RUST_SOURCE: &str = r#"fn main() {
    let price: i32 = 40;
    let tax: i32 = 3;
    let total = apply_tax(price, tax);
    let values = [price, tax, total];

    let _ = values;
}

fn apply_tax(price: i32, tax: i32) -> i32 {
    price + tax
}

// #[test] blocks run after main(): check the tests panel →
#[test]
fn apply_tax_adds_the_tax() {
    assert_eq!(43, apply_tax(40, 3));
}

#[test]
fn apply_tax_with_zero_tax() {
    assert_eq!(40, apply_tax(40, 0));
}
"#;

pub const DEFAULT_GO_SOURCE: &str = r#"package main

import "fmt"

func main() {
	price := 40
	tax := 3
	total := applyTax(price, tax)
	values := []int{price, tax, total}

	fmt.Println("total:", values[2])
}

func applyTax(price int, tax int) int {
	return price + tax
}
"#;

pub const DEFAULT_GO_TEST_SOURCE: &str = r#"package main

import "testing"

// TestXxx functions run after main(): check the tests panel →
func TestApplyTaxAddsTheTax(t *testing.T) {
	if applyTax(40, 3) != 43 {
		t.Fatalf("esperado 43, recibido %d", applyTax(40, 3))
	}
}

func TestApplyTaxWithZeroTax(t *testing.T) {
	if applyTax(40, 0) != 40 {
		t.Fatalf("esperado 40, recibido %d", applyTax(40, 0))
	}
}
"#;

pub const DEFAULT_TS_SOURCE: &str = r#"export function applyTax(price: number, tax: number): number {
	return price + tax;
}

const price: number = 40;
const tax: number = 3;
const total = applyTax(price, tax);
const values = [price, tax, total];

console.log("total:", values[2]);
"#;

pub const DEFAULT_TS_TEST_SOURCE: &str = r#"import { test } from "node:test";
import assert from "node:assert/strict";
import { applyTax } from "./main.ts";

// node:test tests run after the program: check the panel →
test("applyTax adds the tax", () => {
	assert.equal(applyTax(40, 3), 43);
});

test("applyTax with zero tax", () => {
	assert.equal(applyTax(40, 0), 40);
});
"#;

pub const DEFAULT_PY_SOURCE: &str = r#"def apply_tax(price, tax):
    return price + tax


price = 40
tax = 3
total = apply_tax(price, tax)
values = [price, tax, total]

print("total:", values[2])
"#;

pub const DEFAULT_PY_TEST_SOURCE: &str = r#"from main import apply_tax


# test_* functions run after the program: check the panel →
def test_apply_tax_adds_the_tax():
    assert apply_tax(40, 3) == 43


def test_apply_tax_with_zero_tax():
    assert apply_tax(40, 0) == 40
"#;

pub const DEFAULT_C_SOURCE: &str = "#include <stdio.h>\n\nint apply_tax(int price, int tax) {\n\treturn price + tax;\n}\n\nint main(void) {\n\tint price = 40;\n\tint tax = 3;\n\tint total = apply_tax(price, tax);\n\tint values[3] = {price, tax, total};\n\n\tprintf(\"total: %d\\n\", values[2]);\n\treturn 0;\n}\n";

pub const DEFAULT_C_TEST_SOURCE: &str = "#include <assert.h>\n\nint apply_tax(int price, int tax);\n\n// test_* functions run after main(): check the tests panel →\nvoid test_apply_tax_adds_the_tax(void) {\n\tassert(apply_tax(40, 3) == 43);\n}\n\nvoid test_apply_tax_with_zero_tax(void) {\n\tassert(apply_tax(40, 0) == 40);\n}\n";

pub const DEFAULT_CPP_SOURCE: &str = "#include <iostream>\n#include <string>\n\nint apply_tax(int price, int tax) {\n\treturn price + tax;\n}\n\nint main() {\n\tint price = 40;\n\tint tax = 3;\n\tint total = apply_tax(price, tax);\n\tstd::string label = \"total\";\n\n\tstd::cout << label << \": \" << total << \"\\n\";\n\treturn 0;\n}\n";

pub const DEFAULT_CPP_TEST_SOURCE: &str = "#include <cassert>\n\nint apply_tax(int price, int tax);\n\n// test_* functions run after main(): check the tests panel →\nvoid test_apply_tax_adds_the_tax() {\n\tassert(apply_tax(40, 3) == 43);\n}\n\nvoid test_apply_tax_with_zero_tax() {\n\tassert(apply_tax(40, 0) == 40);\n}\n";

#[cfg(test)]
mod dependency_name_tests {
    use super::*;

    #[test]
    fn names_take_version_specifiers_and_are_trimmed_once() {
        let parse = |raw: &str| DependencyName::try_from(raw.to_string()).map(|name| name.to_string());
        // Pre-fix `<` and `>` were refused: uv's ranges could not be added.
        assert_eq!(parse("requests>=2.31").as_deref(), Ok("requests>=2.31"));
        assert_eq!(parse("fastapi[standard]>=0.115,<1").as_deref(), Ok("fastapi[standard]>=0.115,<1"));
        // What reaches argv is what was checked.
        assert_eq!(parse("  serde@1.0 ").as_deref(), Ok("serde@1.0"));
        assert!(parse(" --index-url=x").is_err());
        assert!(parse("a b").is_err());
        assert!(parse("x;rm").is_err());
        assert!(parse("$(x)").is_err());
        assert!(parse("   ").is_err());

        let message: RuntimeClientMessage =
            serde_json::from_str(r#"{"type":"deps.remove","sessionId":"s","name":"  clap "}"#).expect("parses");
        let RuntimeClientMessage::DepsRemove { name, .. } = message else { panic!("deps.remove") };
        assert_eq!(name.as_str(), "clap");
        assert!(serde_json::from_str::<RuntimeClientMessage>(r#"{"type":"deps.add","sessionId":"s","name":"-x"}"#).is_err());
    }
}
