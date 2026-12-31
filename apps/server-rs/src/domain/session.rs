//! Sessions and the versioned document store, mirrored from
//! apps/server/src/sessions/{SessionManager,DocumentStore}.ts.


use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::atomic::AtomicBool;
use std::sync::Arc;

use serde_json::{json, Map, Value};
use tokio::sync::Mutex;

use crate::exec::beneath;
use crate::languages::packs::{self, PACKS};
use crate::protocol::{
    CreateSessionResponse, Language, ProbeDescriptor, ProjectFile, MAX_PROJECT_BYTES,
    MAX_PROJECT_FILES,
};
use crate::util::{now_ms, path_to_file_url, random_base64url, random_hex, timing_safe_eq};

#[derive(Debug, Clone)]
pub struct SessionSettings {
    pub auto_run: bool,
    pub auto_inspect: bool,
    pub debounce_ms: u64,
    pub timeout_ms: u64,
    pub manual_probe_ids: Vec<String>,
    /// Confine every process this session spawns to its workspace. On by
    /// default wherever the kernel can enforce it.
    pub sandbox: bool,
    /// Let the program itself open outbound connections. Off by default:
    /// a playground that can phone home is a different tool.
    pub network: bool,
    /// Set on the run's own copy, never by the client: the program reads
    /// what the user types, so it gets time to wait for it.
    pub interactive: bool,
    /// Run the program as a server: it gets PORT, may listen there (and
    /// nowhere else), and runs until stopped, edited or idle — reached
    /// through the session's HTTP proxy.
    pub serve: bool,
}

impl SessionSettings {
    /// The user program's time budget. Everything else — compilers, test
    /// runs — keeps `timeout_ms` even in an interactive run.
    pub fn program_timeout_ms(&self) -> u64 {
        if self.serve {
            crate::domain::scheduler::SERVER_TIMEOUT_MS
        } else if self.interactive {
            crate::domain::scheduler::INTERACTIVE_TIMEOUT_MS
        } else {
            self.timeout_ms
        }
    }
}

/// Where sessions' servers listen: below Linux's ephemeral range
/// (32768–60999), where an outgoing connection could be holding the port.
const HTTP_PORTS: std::ops::Range<u16> = 20_000..30_000;

/// A port for a new session's server: free right now and no other
/// session's. Checked by binding it, so another process on the machine is
/// not handed out either.
fn allocate_http_port(taken: &std::collections::HashSet<u16>) -> Option<u16> {
    use rand::RngExt;
    let free = |port: u16| {
        !taken.contains(&port) && std::net::TcpListener::bind(("127.0.0.1", port)).is_ok()
    };
    let mut rng = rand::rng();
    for _ in 0..64 {
        let port = rng.random_range(HTTP_PORTS);
        if free(port) {
            return Some(port);
        }
    }
    // Exhausted: no port at all, rather than one that is somebody's.
    HTTP_PORTS.clone().find(|port| free(*port))
}

/// A session that no socket has attached to within this long is gone: the
/// tab closed while it loaded, a crawler, a `curl` loop.
const UNATTACHED_TTL_MS: u64 = 10 * 60 * 1000;

impl Default for SessionSettings {
    fn default() -> Self {
        SessionSettings {
            auto_run: true,
            auto_inspect: true,
            debounce_ms: 400,
            timeout_ms: 2000,
            sandbox: crate::exec::sandbox::detect_support().available(),
            network: false,
            manual_probe_ids: Vec::new(),
            interactive: false,
            serve: false,
        }
    }
}

#[derive(Debug, Clone, Copy)]
pub struct LanguageSupport {
    pub present: bool,
    pub run: bool,
    /// Also when its version was not known yet: see
    /// `SessionManager::can_start_language_server`.
    pub lsp: bool,
}

#[derive(Debug, Clone)]
pub struct Snapshot {
    pub version: u64,
    pub uri: String,
    pub source: String,
    pub files: Vec<ProjectFile>,
    pub updated_at: u64,
}

pub struct Session {
    pub id: String,
    pub token: String,
    pub language: Language,
    /// The workspace language's entry file: the one file that cannot be
    /// renamed or deleted, since every commit requires it. Other languages'
    /// `main.*` are ordinary files — a main.c added to a Zig workspace is
    /// the user's to remove.
    pub entry_path: String,
    pub root: PathBuf,
    pub source_root: PathBuf,
    #[expect(dead_code, reason = "set at creation; the client is sent the URI in CreateSessionResponse")]
    pub document_uri: String,
    pub snapshot: Mutex<Snapshot>,
    pub settings: Mutex<SessionSettings>,
    pub probes: Mutex<Vec<ProbeDescriptor>>,
    pub support: HashMap<Language, LanguageSupport>,
    pub runtime_connected: AtomicBool,
    /// Which runtime socket holds the session: the newest one to attach.
    pub runtime_seat: RuntimeSeat,
    /// Bumped every time a runtime socket attaches. A disconnect schedules
    /// the teardown against the value it saw, so a session that has been
    /// picked up again in the meantime is left alone.
    pub attach_generation: std::sync::atomic::AtomicU64,
    /// Last workspace revision reflected in the snapshot. Accessed under
    /// the shared edit lock. MAX denotes a catalog not synchronized yet.
    pub catalog_revision: std::sync::atomic::AtomicU64,
    /// Language server sockets connected now, counted by `LspAttachment`.
    /// One counts itself before it checks that the session is still
    /// registered; the reaper of unattached sessions reads the count under
    /// the lock it removes under, so one of the two always sees the other.
    pub lsp_sockets: std::sync::atomic::AtomicUsize,
    /// When the session was created, for reaping one nobody attached to.
    pub created_ms: u64,
    /// Allowlist handed to every child process while the sandbox is on.
    pub sandbox_policy: std::sync::Arc<crate::exec::sandbox::SandboxPolicy>,
    /// Set when the session is attached to a persistent workspace, whose
    /// directory must survive the disconnect that ends the session.
    pub workspace_id: Option<String>,
    /// The Input text, piped to the program's stdin on every run.
    pub input: Mutex<Arc<str>>,
    /// Where this session's program listens when run as a server.
    pub http_port: u16,
    /// When the proxy last carried a request, in ms since the epoch: what
    /// keeps an idle server from running for nothing.
    pub last_http_ms: std::sync::atomic::AtomicU64,
    /// Installed when the runtime socket attaches, before the first run.
    pub pending_dependencies: std::sync::Mutex<Vec<crate::protocol::DependencyName>>,
    /// Set by the scheduler for an interactive run: what the user types,
    /// taken by the program's spawn in place of the Input text.
    pub live_stdin: Mutex<Option<tokio::sync::mpsc::Receiver<crate::exec::supervisor::LiveInput>>>,
    /// Set as the session leaves the manager's map, before anything of it
    /// is torn down: a language server socket that authenticated just
    /// before must not start a server once the session's own are stopped.
    pub closed: AtomicBool,
}

/// Renames `tree` to `src/`, which is not there. A program that runs in the
/// workspace can make it again at any moment, and a folder with something in
/// it cannot be replaced: that one is kept as a copy like the others.
async fn put_in_place(root: &std::path::Path, tree: &std::path::Path, source_root: &std::path::Path) -> std::io::Result<()> {
    let mut tries = 0;
    loop {
        let Err(error) = tokio::fs::rename(tree, source_root).await else {
            return Ok(());
        };
        tries += 1;
        if tries > 3 || tokio::fs::rename(source_root, crate::domain::backups::new_path(root)).await.is_err() {
            return Err(error);
        }
    }
}

impl Session {
    /// The policy for this session's children, or `None` when the user
    /// turned the sandbox off.
    pub fn sandbox(
        &self,
        settings: &SessionSettings,
    ) -> Option<std::sync::Arc<crate::exec::sandbox::SandboxPolicy>> {
        if !settings.sandbox {
            return None;
        }
        // Widening happens here, once, so every spawn of the session agrees
        // on what the program is allowed to reach — and, as a server, on the
        // one port it may listen on.
        let mut policy = std::borrow::Cow::Borrowed(&*self.sandbox_policy);
        if settings.network {
            policy = std::borrow::Cow::Owned(crate::exec::sandbox::with_outbound_network(&policy));
        }
        if settings.serve {
            policy = std::borrow::Cow::Owned(crate::exec::sandbox::with_listen_port(&policy, self.http_port));
        }
        Some(match policy {
            std::borrow::Cow::Borrowed(_) => std::sync::Arc::clone(&self.sandbox_policy),
            std::borrow::Cow::Owned(widened) => std::sync::Arc::new(widened),
        })
    }

    /// The policy for spawns that run the user's code rather than a
    /// toolchain: the shared compiler cache is read-only there (see
    /// `without_shared_cache_writes`).
    pub fn program_sandbox(
        &self,
        settings: &SessionSettings,
    ) -> Option<std::sync::Arc<crate::exec::sandbox::SandboxPolicy>> {
        self.sandbox(settings).map(|policy| {
            std::sync::Arc::new(crate::exec::sandbox::without_shared_cache_writes(&policy))
        })
    }

    /// What the program's environment adds: where to listen, as a server.
    /// `PORT` is what most frameworks read; `HOST` keeps it off other
    /// interfaces, since the proxy reaches it on loopback.
    pub fn program_env(&self, settings: &SessionSettings) -> Vec<(String, String)> {
        if !settings.serve {
            return Vec::new();
        }
        vec![
            ("PORT".to_string(), self.http_port.to_string()),
            ("HOST".to_string(), "127.0.0.1".to_string()),
        ]
    }

    /// What the next run's program reads on stdin.
    pub async fn stdin(&self) -> crate::exec::supervisor::Stdin {
        if let Some(live) = self.live_stdin.lock().await.take() {
            return crate::exec::supervisor::Stdin::Live(live);
        }
        let text = Arc::clone(&*self.input.lock().await);
        if text.is_empty() {
            crate::exec::supervisor::Stdin::Null
        } else {
            crate::exec::supervisor::Stdin::Text(Arc::from(text.as_bytes()))
        }
    }

    /// Replaces the Input text. A persistent workspace keeps it on disk, so
    /// it is there again on the next open. Returns whether it changed.
    pub async fn set_input(&self, text: String) -> Result<bool, String> {
        let mut input = self.input.lock().await;
        if *input.as_ref() == text {
            return Ok(false);
        }
        if self.workspace_id.is_some() {
            write_input(&self.root, &text).await.map_err(|error| format!(".atomis/stdin.txt: {error}"))?;
        }
        *input = Arc::from(text);
        Ok(true)
    }

    pub async fn current(&self) -> Snapshot {
        self.snapshot.lock().await.clone()
    }

    /// The document version alone: `current()` copies every file (up to
    /// `MAX_PROJECT_BYTES`), which a check of the version has no use for.
    pub async fn version(&self) -> u64 {
        self.snapshot.lock().await.version
    }

    /// Caller holds the workspace edit lock. Keep the per-connection version,
    /// but refresh the file catalog before validating a shared mutation/run.
    ///
    /// The entry is read before anything else, so a `src/` bigger than a
    /// snapshot never loses it. One that cannot be read at all (removed,
    /// made binary or unreadable behind the server's back) keeps the last
    /// text the store had: failing here failed every edit and run, the
    /// edit to the entry that would put it back included.
    pub async fn refresh_files(&self) -> Result<Snapshot, String> {
        if self.workspace_id.is_none() { return Ok(self.current().await); }
        let mut snapshot = self.snapshot.lock().await;
        self.reload_files(&mut snapshot).await?;
        Ok(snapshot.clone())
    }

    /// `refresh_files` for a caller with no use for the result: the
    /// catalog is re-read, but not copied out again.
    pub async fn sync_files(&self) -> Result<(), String> {
        if self.workspace_id.is_none() { return Ok(()); }
        let mut snapshot = self.snapshot.lock().await;
        self.reload_files(&mut snapshot).await
    }

    async fn reload_files(&self, snapshot: &mut Snapshot) -> Result<(), String> {
        let mut files: Vec<ProjectFile> =
            crate::domain::workspace::read_sources(&self.root, &self.source_root, &self.entry_path)
                .await
                .files
                .into_iter()
                .map(|(path, source)| self.project_file(&path, source))
                .collect();
        if !files.iter().any(|file| file.path == self.entry_path) {
            if let Some(entry) = snapshot.files.iter().find(|file| file.path == self.entry_path) {
                // Room for it under both limits, or the next save of a file
                // the same size is refused as "exceeds 8 MiB": the last files
                // by path give way, as they would have in the read itself.
                let mut bytes: usize = files.iter().map(|file| file.source.len()).sum();
                while files.len() >= MAX_PROJECT_FILES || bytes + entry.source.len() > MAX_PROJECT_BYTES {
                    let Some(dropped) = files.pop() else { break };
                    bytes -= dropped.source.len();
                }
                files.push(entry.clone());
            }
        }
        let version = snapshot.version;
        self.commit(snapshot, version, files)
    }

    /// Stage a complete replacement before moving the current source tree.
    /// Used for an explicit reset or restoring a newly created session only.
    pub async fn replace_files(&self, version: u64, sources: &[crate::protocol::SourceFile]) -> Result<Snapshot, String> {
        crate::protocol::validate_source_files(sources)?;
        if !sources.iter().any(|file| file.path == packs::pack(self.language).entry_file) {
            return Err("Recovery is missing the language entry file".into());
        }
        let mut snapshot = self.snapshot.lock().await;
        if version < snapshot.version { return Err("Regressive reset version".into()); }
        let staging = self.root.join(format!(".src-stage-{}", random_hex(8)));
        let backup = crate::domain::backups::new_path(&self.root);
        let at = |what: String| move |error: std::io::Error| format!("{what}: {error}");
        let swapped = async {
            tokio::fs::create_dir_all(&staging).await.map_err(at(format!("create {}", staging.display())))?;
            for file in sources {
                let destination = staging.join(&file.path);
                if let Some(parent) = destination.parent() {
                    tokio::fs::create_dir_all(parent).await.map_err(at(format!("create {}", parent.display())))?;
                }
                tokio::fs::write(&destination, &file.source).await.map_err(at(format!("write {}", destination.display())))?;
            }
            tokio::fs::rename(&self.source_root, &backup)
                .await
                .map_err(at(format!("rename {} -> {}", self.source_root.display(), backup.display())))?;
            if let Err(error) = put_in_place(&self.root, &staging, &self.source_root).await {
                let failed = format!("rename {} -> {}: {error}", staging.display(), self.source_root.display());
                // The text is still there, and the log says where.
                return Err(match put_in_place(&self.root, &backup, &self.source_root).await {
                    Ok(()) => failed,
                    Err(error) => format!("{failed}; and the files from before are in {}: {error}", backup.display()),
                });
            }
            Ok(())
        }
        .await;
        // A staging tree that never became src/ is nobody's: gone with the
        // failure rather than left beside the workspace for good.
        if let Err(detail) = swapped {
            let _ = tokio::fs::remove_dir_all(&staging).await;
            // The detail names the workspace root and the staging and
            // backup folders: the log's to keep, not a client's to read.
            tracing::error!(session = %self.id, error = %detail, "replacing the project files failed");
            return Err("The project files could not be replaced on disk; the server log has the details".into());
        }
        let files = sources.iter().map(|file| self.project_file(&file.path, file.source.clone())).collect();
        self.commit(&mut snapshot, version, files)?;
        // The previous source tree remains recoverable on disk, unless it
        // says nothing of its own. In a scratch session it is removed with
        // the session, like the compiler caches.
        let root = self.root.clone();
        tokio::spawn(async move { crate::domain::backups::prune(&root).await });
        Ok(snapshot.clone())
    }

    pub async fn reset_files(&self, version: u64, scaffold: crate::protocol::WorkspaceScaffold) -> Result<Snapshot, String> {
        Self::assert_version(&self.current().await, version)?;
        let mut sources = Vec::new();
        for pack in &PACKS {
            if !self.support.get(&pack.id).is_some_and(|support| support.present) { continue; }
            if scaffold == crate::protocol::WorkspaceScaffold::Minimal && pack.id != self.language { continue; }
            sources.push(crate::protocol::SourceFile { path: pack.entry_file.into(), source: pack.default_source.into() });
            if scaffold == crate::protocol::WorkspaceScaffold::Demo {
                for (path, source) in pack.extra_files {
                    sources.push(crate::protocol::SourceFile { path: (*path).into(), source: (*source).into() });
                }
            }
        }
        self.replace_files(version, &sources).await
    }

    fn project_file(&self, path: &str, source: String) -> ProjectFile {
        ProjectFile {
            path: path.to_string(),
            uri: path_to_file_url(&self.source_root.join(path)),
            source,
        }
    }

    fn assert_version(snapshot: &Snapshot, version: u64) -> Result<(), String> {
        if version <= snapshot.version {
            Err(format!(
                "Regressive document version {version}; current is {}",
                snapshot.version
            ))
        } else {
            Ok(())
        }
    }

    fn assert_project_size(files: &[ProjectFile]) -> Result<(), String> {
        let bytes: usize = files.iter().map(|f| f.source.len()).sum();
        if bytes > MAX_PROJECT_BYTES {
            Err(format!("Project source exceeds {MAX_PROJECT_BYTES} bytes"))
        } else {
            Ok(())
        }
    }

    fn commit(&self, snapshot: &mut Snapshot, version: u64, mut files: Vec<ProjectFile>) -> Result<(), String> {
        files.sort_by(|l, r| crate::util::locale_compare(&l.path, &r.path));
        let primary = &self.entry_path;
        let main = files
            .iter()
            .find(|f| &f.path == primary)
            .ok_or_else(|| format!("Project entry point {primary} is missing"))?;
        snapshot.version = version;
        snapshot.uri = main.uri.clone();
        snapshot.source = main.source.clone();
        snapshot.files = files;
        snapshot.updated_at = now_ms();
        Ok(())
    }

    /// Refuses a create or rename onto anything already on disk at `path`:
    /// a file outside the catalog (binary, past the cap), a directory, or —
    /// on a case-insensitive file system — another file spelled
    /// differently, which the rename would silently replace. `moving` is a
    /// rename's source: finding that very file is a case-only rename of it,
    /// and allowed.
    fn assert_vacant(&self, path: &str, moving: Option<&str>) -> Result<(), String> {
        use std::os::unix::fs::MetadataExt;
        let target = self.source_root.join(path);
        match std::fs::symlink_metadata(&target) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(()),
            Err(error) => Err(format!("src/{path}: {error}")),
            Ok(found) => {
                let same = moving
                    .and_then(|from| std::fs::symlink_metadata(self.source_root.join(from)).ok())
                    .is_some_and(|source| source.dev() == found.dev() && source.ino() == found.ino());
                if same {
                    Ok(())
                } else {
                    Err(format!("Something already exists at src/{path}"))
                }
            }
        }
    }

    /// Through `beneath`: the program can swap any directory of its own
    /// workspace for a symlink, and the server must not follow it.
    async fn atomic_write(&self, path: &str, source: &str) -> Result<(), String> {
        beneath::write(&self.root, &self.source_root.join(path), source, None)
            .await
            .map_err(|e| format!("src/{path}: {e}"))
    }

    /// One file's new text: the keystroke path. The entry is replaced in
    /// place — the set of paths, so their order and the entry point, cannot
    /// change — and nothing else in the project is copied. Returns the
    /// committed version.
    pub async fn update(&self, version: u64, path: &str, source: String) -> Result<u64, String> {
        let mut snapshot = self.snapshot.lock().await;
        Self::assert_version(&snapshot, version)?;
        let Some(index) = snapshot.files.iter().position(|f| f.path == path) else {
            return Err(format!("File does not exist: {path}"));
        };
        let bytes: usize = snapshot
            .files
            .iter()
            .enumerate()
            .map(|(other, f)| if other == index { source.len() } else { f.source.len() })
            .sum();
        if bytes > MAX_PROJECT_BYTES {
            return Err(format!("Project source exceeds {MAX_PROJECT_BYTES} bytes"));
        }
        self.atomic_write(path, &source).await?;
        if path == self.entry_path {
            snapshot.source.clone_from(&source);
        }
        snapshot.files[index].source = source;
        snapshot.version = version;
        snapshot.updated_at = now_ms();
        Ok(version)
    }

    pub async fn create_file(
        &self,
        version: u64,
        path: &str,
        source: &str,
    ) -> Result<Snapshot, String> {
        let mut snapshot = self.snapshot.lock().await;
        Self::assert_version(&snapshot, version)?;
        if snapshot.files.len() >= MAX_PROJECT_FILES {
            return Err(format!(
                "A project can contain at most {MAX_PROJECT_FILES} files"
            ));
        }
        if let Some(conflict) = path_conflict(&snapshot.files, path, None) {
            return Err(conflict);
        }
        self.assert_vacant(path, None)?;
        let mut files = snapshot.files.clone();
        files.push(self.project_file(path, source.to_string()));
        Self::assert_project_size(&files)?;
        self.atomic_write(path, source).await?;
        self.commit(&mut snapshot, version, files)?;
        Ok(snapshot.clone())
    }

    pub async fn rename_file(
        &self,
        version: u64,
        path: &str,
        new_path: &str,
    ) -> Result<Snapshot, String> {
        let mut snapshot = self.snapshot.lock().await;
        Self::assert_version(&snapshot, version)?;
        if self.entry_path == path {
            return Err(format!("{path} cannot be renamed"));
        }
        let Some(current) = snapshot.files.iter().find(|f| f.path == path).cloned() else {
            return Err(format!("File does not exist: {path}"));
        };
        if let Some(conflict) = path_conflict(&snapshot.files, new_path, Some(path)) {
            return Err(conflict);
        }
        self.assert_vacant(new_path, Some(path))?;
        beneath::rename(&self.root, &self.source_root.join(path), &self.source_root.join(new_path))
            .await
            .map_err(|e| format!("rename src/{path} -> src/{new_path}: {e}"))?;
        let files: Vec<ProjectFile> = snapshot
            .files
            .iter()
            .map(|f| {
                if f.path == path {
                    self.project_file(new_path, current.source.clone())
                } else {
                    f.clone()
                }
            })
            .collect();
        self.commit(&mut snapshot, version, files)?;
        Ok(snapshot.clone())
    }

    pub async fn delete_file(&self, version: u64, path: &str) -> Result<Snapshot, String> {
        let mut snapshot = self.snapshot.lock().await;
        Self::assert_version(&snapshot, version)?;
        if self.entry_path == path {
            return Err(format!("{path} cannot be deleted"));
        }
        if !snapshot.files.iter().any(|f| f.path == path) {
            return Err(format!("File does not exist: {path}"));
        }
        // A file already gone counts as deleted; a removal refused (a
        // directory swapped for a link out of the workspace) is not, and
        // the snapshot must not say otherwise.
        match beneath::remove_file(&self.root, &self.source_root.join(path)).await {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => return Err(format!("src/{path}: {error}")),
            _ => {}
        }
        let files: Vec<ProjectFile> = snapshot
            .files
            .iter()
            .filter(|f| f.path != path)
            .cloned()
            .collect();
        self.commit(&mut snapshot, version, files)?;
        Ok(snapshot.clone())
    }
}

/// A path as a case-insensitive file system (macOS, Windows) compares it:
/// `Main.py` and `main.py` are one file there, and a create or rename that
/// only the case tells apart replaces the other.
fn folded(path: &str) -> String {
    path.to_lowercase()
}

/// Why no new or renamed file can take `path`, given the files the store
/// holds: one of them already is it (in any case), lives under it as a
/// folder, or is a file where `path` needs a folder. `renaming` is the file
/// being renamed, which may take a case variant of its own name.
fn path_conflict(files: &[ProjectFile], path: &str, renaming: Option<&str>) -> Option<String> {
    let target = folded(path);
    let as_folder = format!("{target}/");
    for file in files {
        let existing = folded(&file.path);
        if existing == target && renaming != Some(file.path.as_str()) {
            return Some(format!("File already exists: {}", file.path));
        }
        if existing.starts_with(&as_folder) {
            return Some(format!("{path} is a folder"));
        }
        if target.starts_with(&format!("{existing}/")) {
            return Some(format!("{} is a file, not a folder", file.path));
        }
    }
    None
}

/// How many destroyed sessions are remembered per workspace for a
/// replacement to continue. Per workspace, so sessions of other workspaces
/// never push out the proof one of its own tabs still needs: evicting it
/// takes this many sessions of the same workspace retiring after it.
const MAX_RETIRED_PER_WORKSPACE: usize = 32;

struct Retired {
    id: String,
    token: String,
    /// The replacement that claimed it last.
    successor: Option<String>,
}

struct PortReservation<'a> {
    ports: &'a std::sync::Mutex<std::collections::HashSet<u16>>,
    port: u16,
}

impl Drop for PortReservation<'_> {
    fn drop(&mut self) {
        self.ports
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .remove(&self.port);
    }
}

/// Who holds a session's runtime socket. The newest connection wins: a
/// tablet that lost its network asleep leaves a half-open socket behind —
/// no FIN, no RST, the server's read never returns — and refusing the
/// socket it opens on waking would lock it out of its own session until
/// TCP gave up on the old one, many minutes later.
///
/// A tab is told when a different tab takes its seat (4409), and stays
/// down. That close frame can be lost — the network cut just then — and
/// the tab would see an ordinary drop, reconnect, and take the session back
/// from its successor. So the seat remembers which tabs it took from
/// another one, and turns their retries away itself while a connection
/// holds it.
#[derive(Default)]
pub struct RuntimeSeat {
    /// The connection holding the seat, or the one waiting to take it.
    holder: Arc<std::sync::Mutex<SeatHolders>>,
    /// Held by a connection from taking the seat until it has torn down,
    /// so the next one never runs alongside the last one's teardown.
    lease: Arc<Mutex<()>>,
    /// Set for good when the session's workspace is deleted: no
    /// connection takes the seat after that.
    evicted: AtomicBool,
}

/// How many displaced tabs a seat remembers. A session is one tab's, now
/// and then a duplicate's: a handful is already more than it meets.
const MAX_DISPLACED_TABS: usize = 16;

#[derive(Default)]
struct SeatHolders {
    /// The connection holding the seat, or the newest waiting to take it;
    /// cleared when it lets go.
    current: Option<SeatHolder>,
    /// Tabs another tab took the seat from, oldest first.
    displaced: std::collections::VecDeque<String>,
    /// Numbers the connections, so one letting go clears only itself.
    taken: u64,
}

struct SeatHolder {
    replaced: tokio_util::sync::CancellationToken,
    /// The tab it came from, when it said.
    tab: Option<String>,
    number: u64,
}

impl SeatHolders {
    /// Whether `tab` is one another tab took the seat from, while that
    /// other one still holds it. With nobody holding the seat there is
    /// nobody to take it back from: a replaced tab may come back then.
    fn refuses(&self, tab: Option<&str>) -> bool {
        self.current.is_some() && tab.is_some_and(|tab| self.displaced.iter().any(|displaced| displaced == tab))
    }
}

/// Why a connection did not get the seat.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SeatRefusal {
    /// A newer connection took over while this one waited.
    Replaced,
    /// Another tab took the seat from this tab earlier: it stays down.
    Displaced,
    /// The session's workspace is being deleted.
    Evicted,
}

/// A connection's hold on the seat; dropping it lets the next one in.
pub struct RuntimeLease {
    /// Cancelled when a newer connection takes the seat.
    pub replaced: tokio_util::sync::CancellationToken,
    holders: Arc<std::sync::Mutex<SeatHolders>>,
    number: u64,
    _lease: tokio::sync::OwnedMutexGuard<()>,
}

impl Drop for RuntimeLease {
    fn drop(&mut self) {
        let mut holders = self.holders.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if holders.current.as_ref().is_some_and(|holder| holder.number == self.number) {
            holders.current = None;
        }
    }
}

impl RuntimeSeat {
    /// Takes the seat from whoever holds it: tells that connection it was
    /// replaced, then waits until it has let go. `tab` is the tab the
    /// connection comes from: the same tab reconnecting takes the seat back
    /// from its own stale socket, while a tab some other tab took the seat
    /// from is refused for good.
    pub async fn take(&self, tab: Option<&str>) -> Result<RuntimeLease, SeatRefusal> {
        let replaced = tokio_util::sync::CancellationToken::new();
        let (previous, number) = {
            let mut holders = self.holder.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if holders.refuses(tab) {
                return Err(SeatRefusal::Displaced);
            }
            if let Some(tab) = tab {
                holders.displaced.retain(|displaced| displaced != tab);
            }
            holders.taken += 1;
            let number = holders.taken;
            let previous = holders.current.replace(SeatHolder { replaced: replaced.clone(), tab: tab.map(str::to_string), number });
            if let Some(previous_tab) = previous.as_ref().and_then(|previous| previous.tab.clone()) {
                if tab != Some(previous_tab.as_str()) {
                    if holders.displaced.len() >= MAX_DISPLACED_TABS {
                        holders.displaced.pop_front();
                    }
                    holders.displaced.push_back(previous_tab);
                }
            }
            (previous, number)
        };
        if let Some(previous) = previous {
            previous.replaced.cancel();
        }
        let lease = tokio::select! {
            lease = Arc::clone(&self.lease).lock_owned() => Some(lease),
            () = replaced.cancelled() => None,
        };
        match lease {
            _ if self.is_evicted() => Err(SeatRefusal::Evicted),
            Some(lease) if !replaced.is_cancelled() => {
                Ok(RuntimeLease { replaced, holders: Arc::clone(&self.holder), number, _lease: lease })
            }
            _ => Err(SeatRefusal::Replaced),
        }
    }

    /// Whether `take` would refuse `tab` as displaced: checked before a
    /// connection counts as attaching at all.
    pub fn displaced(&self, tab: Option<&str>) -> bool {
        self.holder.lock().unwrap_or_else(std::sync::PoisonError::into_inner).refuses(tab)
    }

    /// Takes the seat for good, for deleting the session's workspace: the
    /// connection holding it is told to go (and, seeing `is_evicted`, tells
    /// its client why), and this waits until it has torn down — its run
    /// stopped, its program no longer writing into the directory or
    /// listening on the session's port. Every later `take` is refused.
    pub async fn evict(&self) {
        self.evicted.store(true, std::sync::atomic::Ordering::SeqCst);
        let holder = self.holder.lock().unwrap_or_else(std::sync::PoisonError::into_inner).current.take();
        if let Some(holder) = holder {
            holder.replaced.cancel();
        }
        drop(Arc::clone(&self.lease).lock_owned().await);
    }

    /// Whether the session's workspace is being deleted.
    pub fn is_evicted(&self) -> bool {
        self.evicted.load(std::sync::atomic::Ordering::SeqCst)
    }
}

/// A language server socket connected to a session, for as long as it is:
/// a session nothing else ever attached to is released once the last one
/// is gone.
pub struct LspAttachment(Arc<Session>);

impl LspAttachment {
    pub fn new(session: Arc<Session>) -> Self {
        session.lsp_sockets.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        LspAttachment(session)
    }
}

impl Drop for LspAttachment {
    fn drop(&mut self) {
        self.0.lsp_sockets.fetch_sub(1, std::sync::atomic::Ordering::SeqCst);
    }
}

pub struct SessionManager {
    sessions: Mutex<HashMap<String, Arc<Session>>>,
    /// Workspace sessions destroyed lately. A replacement proves it
    /// continues one with the old token.
    retired: std::sync::Mutex<HashMap<String, std::collections::VecDeque<Retired>>>,
    /// Ports picked for sessions still being created: they are not in
    /// `sessions` until the scaffold is done, and a concurrent create must
    /// not pick the same one.
    reserved_ports: std::sync::Mutex<std::collections::HashSet<u16>>,
    /// Workspaces being deleted, or waiting to be: no session of theirs is
    /// created, nor registered by a creation that checked the workspace
    /// before. Each has a gate letting one deletion of it through at a time
    /// — a second DELETE must not find the sessions gone while the first is
    /// still stopping them, and remove the directory under them — while
    /// deletions of different workspaces go side by side: stopping a
    /// workspace's sessions can take a while, and another workspace's
    /// deletion has no reason to wait for it.
    deletions: std::sync::Mutex<HashMap<String, DeletionGate>>,
    pub root: PathBuf,
    /// The versions of the tools that run programs.
    toolchain: tokio::sync::OnceCell<HashMap<String, ProbeResult>>,
    /// The one of each language server, by its command. No session waits
    /// for them: only the socket of a server waits for its own.
    lsp_versions: HashMap<&'static str, Arc<tokio::sync::OnceCell<ProbeResult>>>,
}

/// How long deleting a workspace waits for a runtime connection of one of
/// its sessions to tear down. Its teardown is bounded on its own (the run's
/// grace, the install gate, the close frame); this only keeps a deletion
/// from hanging on one that is not.
const EVICT_WAIT: std::time::Duration = std::time::Duration::from_secs(15);

/// One workspace's deletions: the gate they pass one at a time, and how
/// many of them hold it or wait for it.
struct DeletionGate {
    gate: Arc<Mutex<()>>,
    deletions: usize,
}

/// A deletion of a workspace, from the moment it is asked for: counted in
/// `SessionManager::deletions` until dropped — a request dropped while it
/// waits for the gate included — and the workspace's entry removed with
/// the last one.
struct DeletionTicket<'a> {
    manager: &'a SessionManager,
    workspace: String,
    gate: Arc<Mutex<()>>,
}

impl<'a> DeletionTicket<'a> {
    fn new(manager: &'a SessionManager, workspace: &str) -> Self {
        let mut deletions = manager.deletions.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let entry = deletions
            .entry(workspace.to_string())
            .or_insert_with(|| DeletionGate { gate: Arc::new(Mutex::new(())), deletions: 0 });
        entry.deletions += 1;
        DeletionTicket { manager, workspace: workspace.to_string(), gate: Arc::clone(&entry.gate) }
    }
}

impl Drop for DeletionTicket<'_> {
    fn drop(&mut self) {
        let mut deletions = self.manager.deletions.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        if let Some(entry) = deletions.get_mut(&self.workspace) {
            entry.deletions -= 1;
            if entry.deletions == 0 {
                deletions.remove(&self.workspace);
            }
        }
    }
}

/// A workspace deletion under way, from `SessionManager::delete_workspace`
/// until dropped: sessions of the workspace are refused meanwhile.
pub struct WorkspaceDeletion<'a> {
    _gate: tokio::sync::OwnedMutexGuard<()>,
    ticket: DeletionTicket<'a>,
}

impl WorkspaceDeletion<'_> {
    /// Ends every session of the workspace: first their runtime
    /// connections, so no program is writing into the directory or holding
    /// the session's port when it goes back to the pool; then the sessions
    /// themselves — compile servers, instrumenter workers. Returns their
    /// ids, for the caller to close their language servers.
    pub async fn end_sessions(&self) -> Vec<String> {
        let manager = self.ticket.manager;
        let workspace = self.ticket.workspace.as_str();
        let of_workspace = |sessions: &HashMap<String, Arc<Session>>| -> Vec<Arc<Session>> {
            sessions
                .values()
                .filter(|session| session.workspace_id.as_deref() == Some(workspace))
                .cloned()
                .collect()
        };
        let attached = of_workspace(&*manager.sessions.lock().await);
        for session in &attached {
            if tokio::time::timeout(EVICT_WAIT, session.runtime_seat.evict()).await.is_err() {
                tracing::warn!(session = %session.id, "a runtime connection outlived the wait for it; deleting anyway");
            }
        }
        // Still in the map until now, so their ports were not handed out
        // while their programs could be listening on them.
        let taken: Vec<(String, Option<Arc<Session>>)> = {
            let mut sessions = manager.sessions.lock().await;
            of_workspace(&sessions)
                .into_iter()
                .map(|session| {
                    let taken = manager.take_locked(&mut sessions, &session.id);
                    (session.id.clone(), taken)
                })
                .collect()
        };
        let mut ids = Vec::with_capacity(taken.len());
        for (id, session) in taken {
            SessionManager::clean_up(&id, session).await;
            ids.push(id);
        }
        ids
    }
}

type ProbeResult = Result<String, String>;

async fn command_version(command: &str, args: &[&str]) -> ProbeResult {
    let mut probe = tokio::process::Command::new(command);
    probe.args(args).stdin(std::process::Stdio::null()).kill_on_drop(true);
    let output = tokio::time::timeout(std::time::Duration::from_secs(5), probe.output()).await;
    let reason = match output {
        Ok(Ok(out)) if out.status.success() => {
            return Ok(String::from_utf8_lossy(&out.stdout).trim().lines().next().unwrap_or("").to_owned());
        }
        Ok(Ok(out)) => String::from_utf8_lossy(&out.stderr).trim().lines().next()
            .map(|line| line.chars().filter(|c| !c.is_control()).take(300).collect())
            .unwrap_or_else(|| out.status.to_string()),
        Ok(Err(err)) if err.kind() == std::io::ErrorKind::NotFound => "not installed".to_owned(),
        Ok(Err(err)) => err.to_string(),
        Err(_) => "version check timed out".to_owned(),
    };
    tracing::warn!(command, %reason, "toolchain check failed");
    Err(reason)
}

#[tokio::test]
async fn version_probes_distinguish_missing_tools_from_failed_commands() {
    assert_eq!(command_version("/missing/atomis-probe", &[]).await.unwrap_err(), "not installed");
    let reason = command_version("sh", &["-c", "echo mismatch >&2; echo ignored >&2; exit 1"]).await.unwrap_err();
    assert_eq!(reason, "mismatch");
}

/// A session directory outlives its session when the process dies without
/// running `destroy` — a kill, a crash, a machine losing power. Each one
/// carries a build cache, so on a server that stays up they are the thing
/// that fills the disk.
pub const STALE_AFTER_MS: u64 = 24 * 60 * 60 * 1000;

/// Removes session directories untouched for `max_age_ms`, sparing the ids
/// in `keep`. Returns how many went, and never fails: a directory that
/// resists deletion is not worth refusing to start over.
///
/// `keep` matters because the age is read off the directory's own mtime,
/// and editing `src/whatever` never touches the root's: a session left open
/// across a long weekend looks a day cold while someone is typing in it.
/// The manager knows which sessions are alive; those are simply not
/// candidates. (After a restart the map is empty, and rightly so — a
/// scratch session cannot be resumed once its in-memory token is gone.)
pub async fn sweep_stale(
    root: &Path,
    max_age_ms: u64,
    keep: &std::collections::HashSet<String>,
) -> usize {
    let cutoff = now_ms().saturating_sub(max_age_ms);
    let Ok(mut entries) = tokio::fs::read_dir(root).await else {
        return 0;
    };
    let mut removed = 0;
    while let Ok(Some(entry)) = entries.next_entry().await {
        if entry
            .file_name()
            .to_str()
            .is_some_and(|name| keep.contains(name))
        {
            continue;
        }
        let Ok(meta) = entry.metadata().await else {
            continue;
        };
        let modified = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok())
            .map(|d| d.as_millis() as u64)
            .unwrap_or(u64::MAX);
        if meta.is_dir() && modified < cutoff && tokio::fs::remove_dir_all(entry.path()).await.is_ok()
        {
            removed += 1;
        }
    }
    removed
}

impl SessionManager {
    pub fn new() -> Self {
        // Per user, not shared: a fixed /tmp/atomis on a multi-user machine
        // is a directory anyone can pre-create world-writable and then swap
        // session contents under another user's build.
        // SAFETY: getuid(2) takes nothing, touches no memory and cannot fail.
        let uid = unsafe { libc::getuid() };
        SessionManager {
            sessions: Mutex::new(HashMap::new()),
            retired: std::sync::Mutex::new(HashMap::new()),
            reserved_ports: std::sync::Mutex::new(std::collections::HashSet::new()),
            deletions: std::sync::Mutex::new(HashMap::new()),
            root: std::env::temp_dir().join(format!("atomis-{uid}")),
            toolchain: tokio::sync::OnceCell::new(),
            lsp_versions: PACKS.iter().filter_map(|pack| pack.lsp.as_ref()).map(|lsp| (lsp.command, Arc::default())).collect(),
        }
    }

    pub async fn initialize(&self) -> std::io::Result<()> {
        tokio::fs::create_dir_all(&self.root).await?;
        self.sweep().await;
        Ok(())
    }

    /// Sweeps stale session directories, never touching a live session.
    /// Destroys the sessions nothing ever attached to — no runtime socket,
    /// no language server — older than the grace a slow page load gets:
    /// only a socket's disconnect destroys a session, and these never had
    /// one. Returns their ids, so their idle proxies can go too.
    pub async fn reap_unattached(&self) -> Vec<String> {
        let cutoff = now_ms().saturating_sub(UNATTACHED_TTL_MS);
        let reaped: Vec<(String, Option<Arc<Session>>)> = {
            let mut sessions = self.sessions.lock().await;
            let ids: Vec<String> = sessions
                .values()
                .filter(|session| {
                    session.created_ms < cutoff
                        && session.attach_generation.load(std::sync::atomic::Ordering::SeqCst) == 0
                        && session.lsp_sockets.load(std::sync::atomic::Ordering::SeqCst) == 0
                })
                .map(|session| session.id.clone())
                .collect();
            ids.into_iter().map(|id| { let session = self.take_locked(&mut sessions, &id); (id, session) }).collect()
        };
        let mut ids = Vec::with_capacity(reaped.len());
        for (id, session) in reaped {
            Self::clean_up(&id, session).await;
            ids.push(id);
        }
        ids
    }

    pub async fn sweep(&self) -> usize {
        let keep: std::collections::HashSet<String> =
            self.sessions.lock().await.keys().cloned().collect();
        sweep_stale(&self.root, STALE_AFTER_MS, &keep).await
    }

    async fn detect_toolchain(&self) -> &HashMap<String, ProbeResult> {
        self.toolchain
            .get_or_init(|| async {
                let mut checks: Vec<(&str, &[&str])> = PACKS.iter().map(|pack| (pack.run.command, pack.run.args)).collect();
                checks.sort();
                checks.dedup();
                let probes = checks
                    .into_iter()
                    .map(|(command, args)| async move { (command.to_string(), command_version(command, args).await) })
                    .collect();
                futures::join_all(probes).await.into_iter().collect()
            })
            .await
    }

    /// Asks the language servers for their versions, in the background.
    fn ask_language_servers(&self) {
        for lsp in PACKS.iter().filter_map(|pack| pack.lsp.as_ref()) {
            let cell = Arc::clone(&self.lsp_versions[lsp.command]);
            if !cell.initialized() {
                tokio::spawn(async move {
                    cell.get_or_init(|| command_version(lsp.command, lsp.args)).await;
                });
            }
        }
    }

    /// What is known of a language server now, with no wait: its version,
    /// or why it cannot be used, or `None` while it was not told.
    fn lsp_version_now(&self, command: &str) -> Option<ProbeResult> {
        let told = self.lsp_versions.get(command).and_then(|cell| cell.get().cloned());
        told.or_else(|| (!crate::exec::sandbox::is_installed(command)).then(|| Err("not installed".to_owned())))
    }

    /// Whether the language server can be started. A session that began
    /// before its version was known says it can, and its socket asks here.
    pub async fn can_start_language_server(&self, language: Language) -> bool {
        let Some(lsp) = &packs::pack(language).lsp else { return false };
        let version = self.lsp_versions[lsp.command].get_or_init(|| command_version(lsp.command, lsp.args)).await;
        version.as_ref().is_ok_and(|version| (lsp.compatible)(version))
    }

    pub async fn create(
        &self,
        preferred: Language,
        scaffold: crate::protocol::WorkspaceScaffold,
        workspace: Option<String>,
    ) -> Result<CreateSessionResponse, String> {
        // Toolchain probes and the scaffold copy read into the page cache
        // even if no socket ever opens: that is activity to release after.
        crate::page_cache::touch();
        let id = random_hex(16);
        let token = random_base64url(32);
        let http_port = {
            let sessions = self.sessions.lock().await;
            let mut reserved = self.reserved_ports.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let taken = sessions
                .values()
                .map(|session| session.http_port)
                .chain(reserved.iter().copied())
                .collect();
            let port = allocate_http_port(&taken).ok_or("No free port is left for a session's server")?;
            reserved.insert(port);
            port
        };
        // Released once the session is in the map (or creation failed).
        let _reservation = PortReservation { ports: &self.reserved_ports, port: http_port };
        // A persistent workspace keeps its own directory; an ephemeral
        // session gets a fresh one under the temp root.
        let workspace_meta = match &workspace {
            Some(workspace_id) => {
                let dir = crate::domain::workspace::workspace_dir(workspace_id)
                    .ok_or("Invalid workspace id")?;
                // Not "unknown": the deletion may yet fail, and a client
                // told the workspace is gone forgets it.
                if self.is_deleting(workspace_id) {
                    return Err(crate::domain::workspace::WorkspaceError::Deleting.to_string());
                }
                let meta = crate::domain::workspace::open_meta(&dir).await.map_err(|error| error.to_string())?;
                Some((dir, meta))
            }
            None => None,
        };
        let root = match &workspace_meta {
            Some((dir, _)) => dir.clone(),
            None => self.root.join(&id),
        };
        let source_root = root.join("src");
        // A scratch session's root does not exist yet, and everything below
        // is checked against it: it is made first, under the sessions root.
        if workspace_meta.is_none() {
            beneath::create_dir_all(&self.root, &root)
                .await
                .map_err(|e| e.to_string())?;
        }
        for dir in [
            &source_root,
            &root.join("generated"),
            &root.join(".zig-cache"),
            // Sandboxed toolchains write their caches here (see sandbox.rs).
            &root.join(".tmp"),
            &root.join(".cache"),
        ] {
            beneath::create_dir_all(&root, dir)
                .await
                .map_err(|e| e.to_string())?;
        }

        let versions = self.detect_toolchain().await;
        self.ask_language_servers();
        let mut support = HashMap::new();
        let mut toolchains = Map::new();
        let mut degraded = Map::new();
        for pack in PACKS.iter() {
            let run_probe = versions.get(pack.run.command);
            let lsp_probe = pack.lsp.as_ref().and_then(|l| self.lsp_version_now(l.command));
            let run_version = run_probe.and_then(|p| p.as_deref().ok()).unwrap_or("unavailable");
            let lsp_version = match &lsp_probe {
                Some(probe) => probe.as_deref().unwrap_or("unavailable"),
                None if pack.lsp.is_some() => "checking",
                None => "unavailable",
            };
            let run = (pack.run.compatible)(run_version);
            let lsp = run
                && pack
                    .lsp
                    .as_ref()
                    .is_some_and(|l| lsp_probe.is_none() || (l.compatible)(lsp_version));
            support.insert(
                pack.id,
                LanguageSupport {
                    present: pack.scaffold_always || run,
                    run,
                    lsp,
                },
            );
            toolchains.insert(
                pack.id.as_str().to_string(),
                json!({ "run": run_version, "lsp": lsp_version }),
            );
            if !run {
                degraded.insert(
                    pack.id.as_str().to_string(),
                    json!(format!(
                        "Expected {}, detected {}",
                        pack.run.expected, run_probe.and_then(|p| p.as_deref().err()).map_or(run_version, String::as_str)
                    )),
                );
            } else if let Some(lsp_check) = &pack.lsp {
                if !lsp {
                    let message = match &lsp_probe {
                        Some(Err(reason)) => format!("{} {reason} · editor completion disabled (optional)", lsp_check.expected),
                        _ => format!("{} incompatible ({lsp_version})", lsp_check.expected),
                    };
                    degraded.insert(format!("{}-lsp", pack.id.as_str()), json!(message));
                }
            }
        }

        // Bilingual-by-extension workspace: scaffold and create the entry file
        // of every supported language; the preferred one becomes the first tab.
        let included: Vec<&'static crate::languages::packs::LanguagePack> = PACKS
            .iter()
            .filter(|p| support.get(&p.id).is_some_and(|s| s.present))
            .collect();
        for pack in &included {
            packs::scaffold(pack.id, &root)
                .await
                .map_err(|e| format!("scaffold {}: {e}", pack.id.as_str()))?;
        }
        let preferred = workspace_meta
            .as_ref()
            .map(|(_, meta)| meta.language)
            .unwrap_or(preferred);
        let language = if included.iter().any(|p| p.id == preferred) {
            preferred
        } else {
            Language::Zig
        };
        // Visible src/ files: the demo scaffold carries every language's
        // example; minimal starts with just the chosen language's entry.
        // Language templates outside src/ are staged either way, so files
        // of any supported language can be created and run later.
        let entry = packs::pack(language).entry_file;
        let (existing, omitted_notice) = match &workspace_meta {
            Some(_) => {
                let read = crate::domain::workspace::read_sources(&root, &source_root, entry).await;
                let notice = read.notice();
                (read.files, notice)
            }
            None => (Vec::new(), None),
        };
        // An entry that is there but could not be read (its permissions, or
        // not UTF-8) is the user's file: the scaffold below would be renamed
        // over it, whether the rest of src/ read as empty or not.
        if workspace_meta.is_some()
            && !existing.iter().any(|(path, _)| path == entry)
            && std::fs::symlink_metadata(source_root.join(entry)).is_ok()
        {
            return Err(format!("{entry} exists but cannot be read"));
        }
        // Said once, where the status bar keeps it: the editor shows a
        // part of src/, and edits and runs carry on.
        if let Some(notice) = omitted_notice {
            degraded.insert("workspace".to_string(), json!(notice));
        }
        let mut sources: Vec<(String, String)> = Vec::new();
        let minimal = scaffold == crate::protocol::WorkspaceScaffold::Minimal;
        for pack in &included {
            if minimal && pack.id != language {
                continue;
            }
            if !sources.iter().any(|(p, _)| p == pack.entry_file) {
                sources.push((pack.entry_file.to_string(), pack.default_source.to_string()));
            }
            if minimal {
                continue;
            }
            for (path, content) in pack.extra_files {
                if !sources.iter().any(|(p, _)| p == path) {
                    sources.push((path.to_string(), content.to_string()));
                }
            }
        }
        // Attaching to a workspace that already has sources never rewrites
        // them; only a brand new one gets the scaffold.
        if !existing.is_empty() {
            sources = existing;
            // Every store mutation refuses to commit without the entry file,
            // so a workspace whose entry vanished from disk (an external
            // sync, a stray rm) would open fine and then reject every edit
            // for good. Restore the scaffold entry instead.
            // (Only an entry that is really gone: one there but unreadable
            // was refused above.)
            if !sources.iter().any(|(path, _)| path == entry) {
                let source = packs::pack(language).default_source.to_string();
                beneath::write(&root, &source_root.join(entry), &source, None)
                    .await
                    .map_err(|e| e.to_string())?;
                sources.push((entry.to_string(), source));
            }
        } else {
            // A workspace whose src/ read as empty may still hold files that
            // are not sources (binary, unreadable): never written over.
            if workspace_meta.is_some() {
                sources.retain(|(path, _)| std::fs::symlink_metadata(source_root.join(path)).is_err());
            }
            for (entry, source) in &sources {
                beneath::write(&root, &source_root.join(entry), source, None)
                    .await
                    .map_err(|e| e.to_string())?;
                beneath::write(&root, &root.join("generated").join(entry), source, None)
                    .await
                    .map_err(|e| e.to_string())?;
            }
        }
        let entry_path = packs::pack(language).entry_file.to_string();
        let mut initial_files: Vec<ProjectFile> = sources
            .iter()
            .map(|(path, source)| ProjectFile {
                path: path.clone(),
                uri: path_to_file_url(&source_root.join(path)),
                source: source.clone(),
            })
            .collect();
        initial_files.sort_by(|l, r| crate::util::locale_compare(&l.path, &r.path));
        let document_uri = path_to_file_url(&source_root.join(&entry_path));
        let initial_source = sources
            .iter()
            .find(|(p, _)| *p == entry_path)
            .map(|(_, s)| s.clone())
            .unwrap_or_else(|| crate::protocol::DEFAULT_ZIG_SOURCE.to_string());

        let input = if workspace.is_some() { read_input(&root).await } else { String::new() };
        let sandbox_policy = std::sync::Arc::new(crate::exec::sandbox::policy_for(
            &root,
            &crate::languages::packs::project_root(),
            std::env::var_os("HOME")
                .map(std::path::PathBuf::from)
                .as_deref(),
        ));
        let session = Arc::new(Session {
            id: id.clone(),
            token: token.clone(),
            language,
            entry_path,
            root,
            source_root,
            document_uri: document_uri.clone(),
            snapshot: Mutex::new(Snapshot {
                version: 1,
                uri: document_uri.clone(),
                source: initial_source.clone(),
                files: initial_files.clone(),
                updated_at: now_ms(),
            }),
            settings: Mutex::new(SessionSettings::default()),
            probes: Mutex::new(Vec::new()),
            support,
            runtime_connected: AtomicBool::new(false),
            runtime_seat: RuntimeSeat::default(),
            attach_generation: std::sync::atomic::AtomicU64::new(0),
            catalog_revision: std::sync::atomic::AtomicU64::new(u64::MAX),
            lsp_sockets: std::sync::atomic::AtomicUsize::new(0),
            created_ms: now_ms(),
            sandbox_policy,
            workspace_id: workspace.clone(),
            input: Mutex::new(Arc::from(input.as_str())),
            http_port,
            last_http_ms: std::sync::atomic::AtomicU64::new(0),
            pending_dependencies: std::sync::Mutex::new(Vec::new()),
            live_stdin: Mutex::new(None),
            closed: AtomicBool::new(false),
        });
        self.admit(session, workspace_meta.as_ref().map(|(dir, _)| dir.as_path())).await?;
        if let Some(workspace_id) = &workspace {
            crate::domain::workspace::touch(workspace_id).await;
        }

        let run_of = |lang: &str| -> String {
            toolchains
                .get(lang)
                .and_then(|v| v.get("run"))
                .and_then(Value::as_str)
                .unwrap_or("unavailable")
                .to_string()
        };
        let lsp_of = |lang: &str| -> String {
            toolchains
                .get(lang)
                .and_then(|v| v.get("lsp"))
                .and_then(Value::as_str)
                .unwrap_or("unavailable")
                .to_string()
        };
        Ok(CreateSessionResponse {
            session_id: id,
            auth_token: token,
            language,
            document_uri,
            zig_version: run_of("zig"),
            zls_version: lsp_of("zig"),
            rustc_version: run_of("rust"),
            cargo_version: run_of("rust"),
            rust_analyzer_version: lsp_of("rust"),
            toolchains,
            initial_source,
            files: initial_files,
            degraded,
            sandbox_support: crate::exec::sandbox::detect_support().as_str().to_string(),
            sandbox: crate::exec::sandbox::detect_support().available(),
            workspace: workspace_meta.map(|(_, meta)| meta),
            input,
            http_port,
        })
    }

    pub async fn authenticate(&self, id: &str, token: &str) -> Option<Arc<Session>> {
        if id.len() != 32 || !id.chars().all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase()) {
            return None;
        }
        if token.len() > 128 {
            return None;
        }
        let sessions = self.sessions.lock().await;
        let session = sessions.get(id)?;
        if timing_safe_eq(&session.token, token) {
            Some(Arc::clone(session))
        } else {
            None
        }
    }

    /// Live sessions, for the metrics endpoint.
    pub async fn count(&self) -> usize {
        self.sessions.lock().await.len()
    }

    /// Takes a session out of the map, retiring a workspace one in the
    /// same step: from the moment it answers 404, a replacement can prove
    /// it continues it. Called with the map locked.
    fn take_locked(&self, sessions: &mut HashMap<String, Arc<Session>>, id: &str) -> Option<Arc<Session>> {
        let session = sessions.remove(id)?;
        session.closed.store(true, std::sync::atomic::Ordering::SeqCst);
        if let Some(workspace) = &session.workspace_id {
            let mut retired = self.retired.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            let retired = retired.entry(workspace.clone()).or_default();
            if retired.len() >= MAX_RETIRED_PER_WORKSPACE {
                retired.pop_front();
            }
            retired.push_back(Retired { id: session.id.clone(), token: session.token.clone(), successor: None });
        }
        Some(session)
    }

    pub async fn destroy(&self, id: &str) {
        let session = {
            let mut sessions = self.sessions.lock().await;
            self.take_locked(&mut sessions, id)
        };
        Self::clean_up(id, session).await;
    }

    /// Starts deleting `workspace`, once any other deletion of it is done:
    /// from here until the returned guard is dropped, no session of it is
    /// created or registered. End its sessions with `end_sessions`.
    pub async fn delete_workspace(&self, workspace: &str) -> WorkspaceDeletion<'_> {
        let ticket = DeletionTicket::new(self, workspace);
        let gate = Arc::clone(&ticket.gate).lock_owned().await;
        WorkspaceDeletion { _gate: gate, ticket }
    }

    /// Registers a session just created. One of a workspace is checked
    /// again here, where it is registered: the workspace may have been
    /// deleted, or be being deleted, since `create` opened it — and a
    /// deletion sweeps the map under this same lock.
    async fn admit(&self, session: Arc<Session>, workspace_dir: Option<&Path>) -> Result<(), String> {
        let mut sessions = self.sessions.lock().await;
        if let (Some(workspace), Some(dir)) = (session.workspace_id.as_deref(), workspace_dir) {
            if self.is_deleting(workspace) {
                return Err(crate::domain::workspace::WorkspaceError::Deleting.to_string());
            }
            if !crate::domain::workspace::meta_exists(dir) {
                return Err(crate::domain::workspace::WorkspaceError::Unknown.to_string());
            }
        }
        sessions.insert(session.id.clone(), session);
        Ok(())
    }

    fn is_deleting(&self, workspace: &str) -> bool {
        self.deletions
            .lock()
            .unwrap_or_else(std::sync::PoisonError::into_inner)
            .contains_key(workspace)
    }

    /// Destroys the session only if no socket attached since `generation`
    /// and none is attached now — checked under the map lock, so a client
    /// reattaching while the teardown is under way either keeps the
    /// session or finds it gone (and recovers), never a removed session
    /// still wired to its socket. Returns whether it was destroyed.
    pub async fn destroy_if_idle(&self, id: &str, generation: u64) -> bool {
        let session = {
            let mut sessions = self.sessions.lock().await;
            let idle = sessions.get(id).is_some_and(|session| {
                session.attach_generation.load(std::sync::atomic::Ordering::SeqCst) == generation
                    && !session.runtime_connected.load(std::sync::atomic::Ordering::SeqCst)
            });
            if !idle {
                return false;
            }
            self.take_locked(&mut sessions, id)
        };
        Self::clean_up(id, session).await;
        true
    }

    #[cfg(test)]
    pub(crate) async fn register(&self, session: Arc<Session>) {
        self.sessions.lock().await.insert(session.id.clone(), session);
    }

    /// Whether this very session is still the one registered under its id.
    pub async fn is_registered(&self, session: &Arc<Session>) -> bool {
        self.sessions
            .lock()
            .await
            .get(&session.id)
            .is_some_and(|registered| Arc::ptr_eq(registered, session))
    }

    async fn clean_up(id: &str, session: Option<Arc<Session>>) {
        crate::languages::zig::compile_server::forget(id).await;
        crate::languages::instrument_worker::forget(id).await;
        if let Some(session) = session {
            crate::languages::go::direct::forget(&session.root).await;
            if let Some(workspace_id) = &session.workspace_id {
                // Persistent: the files stay, only the in-memory session goes.
                crate::domain::workspace::touch(workspace_id).await;
                return;
            }
            let _ = tokio::fs::remove_dir_all(&session.root).await;
        }
    }

    /// When `credentials` name a destroyed session of `workspace`: the
    /// session whose run of writes `successor` now continues — the retired
    /// one, or the replacement an earlier claim made (a retry after its
    /// response was lost; that replacement was never used).
    pub fn claim_retired(
        &self,
        credentials: &crate::protocol::SessionCredentials,
        workspace: &str,
        successor: &str,
    ) -> Option<String> {
        let mut retired = self.retired.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
        let entry = retired.get_mut(workspace)?.iter_mut().find(|entry| {
            entry.id == credentials.session_id && timing_safe_eq(&entry.token, &credentials.auth_token)
        })?;
        let from = entry.successor.replace(successor.to_string()).unwrap_or_else(|| entry.id.clone());
        Some(from)
    }

    pub async fn close(&self) {
        let ids: Vec<String> = self.sessions.lock().await.keys().cloned().collect();
        for id in ids {
            self.destroy(&id).await;
        }
    }
}

mod futures {
    /// Minimal join_all to avoid pulling the futures crate.
    pub async fn join_all<F, T>(futures: Vec<F>) -> Vec<T>
    where
        F: std::future::Future<Output = T> + Send + 'static,
        T: Send + 'static,
    {
        let handles: Vec<_> = futures.into_iter().map(tokio::spawn).collect();
        let mut out = Vec::with_capacity(handles.len());
        for handle in handles {
            if let Ok(value) = handle.await {
                out.push(value);
            }
        }
        out
    }
}

/// Where a persistent workspace keeps its Input text: beside src/, never in
/// it, so it is not a project file.
fn input_path(root: &std::path::Path) -> PathBuf {
    root.join(".atomis").join("stdin.txt")
}

/// The saved Input text, or empty. Anything unreadable or oversized counts
/// as no input rather than a session that will not open.
async fn read_input(root: &std::path::Path) -> String {
    match beneath::read(root, &input_path(root)).await.map(String::from_utf8) {
        Ok(Ok(text)) if text.len() <= crate::protocol::MAX_INPUT_BYTES => text,
        _ => String::new(),
    }
}

/// Written beside and renamed over, so a crash mid-write leaves the old text
/// rather than half of the new one. An empty input removes the file.
async fn write_input(root: &std::path::Path, text: &str) -> std::io::Result<()> {
    let path = input_path(root);
    if text.is_empty() {
        return match beneath::remove_file(root, &path).await {
            Err(error) if error.kind() != std::io::ErrorKind::NotFound => Err(error),
            _ => Ok(()),
        };
    }
    beneath::write(root, &path, text, None).await
}

#[cfg(test)]
mod create_tests {
    /// Every session starts here. A check against a root that did not
    /// exist yet failed every scratch session, and only the browser tests
    /// went through this path.
    #[tokio::test]
    async fn a_scratch_session_can_be_created_and_destroyed() {
        let mut manager = super::SessionManager::new();
        // Never the real sessions root: initialize() sweeps it, and a
        // running server's sessions live there.
        manager.root = std::env::temp_dir().join(format!("atomis-create-test-{}", crate::util::random_hex(8)));
        manager.initialize().await.expect("sessions root");
        let created = manager
            .create(crate::protocol::Language::Py, crate::protocol::WorkspaceScaffold::Minimal, None)
            .await
            .expect("a scratch session");
        let root = manager.root.join(&created.session_id);
        assert!(root.join("src").is_dir());
        manager.destroy(&created.session_id).await;
        assert!(!root.exists());
        let _ = std::fs::remove_dir_all(&manager.root);
    }

    /// The first session of the server waited for the slowest of all the
    /// language servers to say its version, whatever its language.
    #[tokio::test]
    async fn a_session_does_not_wait_for_the_language_servers() {
        use crate::languages::packs::PACKS;
        use crate::protocol::{Language, WorkspaceScaffold};
        let mut manager = super::SessionManager::new();
        manager.root = std::env::temp_dir().join(format!("atomis-create-test-{}", crate::util::random_hex(8)));
        manager.initialize().await.expect("sessions root");
        // Servers that answer when they are told to, and what they are not.
        let (tell, told) = tokio::sync::watch::channel(false);
        for cell in manager.lsp_versions.values() {
            let (cell, mut told) = (std::sync::Arc::clone(cell), told.clone());
            tokio::spawn(async move {
                cell.get_or_init(|| async {
                    let _ = told.wait_for(|told| *told).await;
                    Err("it is broken".to_owned())
                })
                .await;
            });
        }
        tokio::task::yield_now().await;
        let create = || manager.create(Language::Py, WorkspaceScaffold::Minimal, None);
        let first = tokio::time::timeout(std::time::Duration::from_secs(30), create()).await.expect("it waits").expect("a session");
        let session = manager.authenticate(&first.session_id, &first.auth_token).await.expect("registered");
        let state_of = |made: &crate::protocol::CreateSessionResponse, language: Language| {
            let said = made.degraded.get(&format!("{}-lsp", language.as_str())).and_then(|why| why.as_str());
            (made.toolchains[language.as_str()]["lsp"].as_str().unwrap().to_string(), said.map(str::to_string))
        };
        let with_server = || PACKS.iter().filter(|pack| pack.lsp.is_some() && session.support[&pack.id].run);
        for pack in with_server() {
            let (version, why) = state_of(&first, pack.id);
            let here = crate::exec::sandbox::is_installed(pack.lsp.as_ref().unwrap().command);
            assert_eq!(session.support[&pack.id].lsp, here, "{:?}", pack.id);
            if here {
                assert_eq!((version.as_str(), why), ("checking", None));
            } else {
                assert_eq!(version, "unavailable");
                assert!(why.is_some_and(|why| why.contains("not installed")));
            }
        }
        // The socket of a server is who waits, and hears that it is broken.
        let asks = manager.can_start_language_server(Language::Py);
        tokio::pin!(asks);
        tokio::select! {
            biased;
            _ = &mut asks => panic!("it does not wait"),
            () = tokio::task::yield_now() => {}
        }
        tell.send(true).unwrap();
        assert!(!asks.await);
        // From then on a session says it too.
        for pack in with_server() {
            assert!(!manager.can_start_language_server(pack.id).await);
        }
        let second = create().await.expect("a session");
        for pack in with_server() {
            let (version, why) = state_of(&second, pack.id);
            assert_eq!(version, "unavailable");
            assert!(why.is_some_and(|why| why.contains("it is broken")));
        }
        for made in [&first, &second] {
            manager.destroy(&made.session_id).await;
        }
        let _ = std::fs::remove_dir_all(&manager.root);
    }
}

#[cfg(test)]
mod continuation_tests {
    use super::*;

    #[test]
    fn a_continuation_needs_the_token_and_survives_a_retry() {
        let manager = SessionManager::new();
        manager.retired.lock().unwrap().entry("w".into()).or_default().push_back(Retired {
            id: "a".into(),
            token: "secret".into(),
            successor: None,
        });
        let wrong = crate::protocol::SessionCredentials { session_id: "a".into(), auth_token: "guess".into() };
        assert_eq!(manager.claim_retired(&wrong, "w", "c"), None);
        let proof = crate::protocol::SessionCredentials { session_id: "a".into(), auth_token: "secret".into() };
        assert_eq!(manager.claim_retired(&proof, "other", "c"), None);
        assert_eq!(manager.claim_retired(&proof, "w", "c").as_deref(), Some("a"));
        // The answer naming c was lost; the retry hands c's run on to d.
        assert_eq!(manager.claim_retired(&proof, "w", "d").as_deref(), Some("c"));
    }
}

#[cfg(test)]
mod reap_tests {
    use super::*;

    #[tokio::test]
    async fn deleting_a_workspace_ends_its_sessions_and_only_those() {
        let manager = SessionManager::new();
        let root = std::env::temp_dir().join(format!("atomis-destroy-ws-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let make = |id: &str, workspace: Option<&str>| {
            let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
            let mut session = Arc::try_unwrap(session).ok().expect("fresh session");
            session.id = id.to_string();
            session.workspace_id = workspace.map(str::to_string);
            Arc::new(session)
        };
        for session in [make("a1", Some("ws-a")), make("a2", Some("ws-a")), make("b1", Some("ws-b")), make("s1", None)] {
            manager.register(session).await;
        }
        let mut ended = manager.delete_workspace("ws-a").await.end_sessions().await;
        ended.sort();
        assert_eq!(ended, ["a1", "a2"]);
        let left: Vec<String> = {
            let mut ids: Vec<String> = manager.sessions.lock().await.keys().cloned().collect();
            ids.sort();
            ids
        };
        assert_eq!(left, ["b1", "s1"]);
        let _ = std::fs::remove_dir_all(&root);
    }

    fn workspace_session(root: &Path, id: &str, workspace: &str) -> Arc<Session> {
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.to_path_buf());
        let mut session = Arc::try_unwrap(session).ok().expect("fresh session");
        session.id = id.to_string();
        session.workspace_id = Some(workspace.to_string());
        Arc::new(session)
    }

    /// A session opened before a deletion swept the map, and registered
    /// after it, used to be registered — against a workspace being removed,
    /// or already gone.
    #[tokio::test]
    async fn a_session_of_a_workspace_being_deleted_or_gone_is_not_registered() {
        let manager = SessionManager::new();
        let dir = std::env::temp_dir().join(format!("atomis-admit-{}", random_hex(8)));
        std::fs::create_dir_all(&dir).unwrap();
        std::fs::write(dir.join("atomis.json"), "{}").unwrap();

        let deletion = manager.delete_workspace("ws").await;
        let refused = manager.admit(workspace_session(&dir, "during", "ws"), Some(&dir)).await;
        // Not "unknown" yet: the deletion may fail, and a client told the
        // workspace is gone forgets it.
        assert_eq!(refused.unwrap_err(), "This workspace is being deleted");
        std::fs::remove_dir_all(&dir).unwrap();
        drop(deletion);
        // Deleted by then: its metadata is gone.
        let refused = manager.admit(workspace_session(&dir, "after", "ws"), Some(&dir)).await;
        assert_eq!(refused.unwrap_err(), "Unknown workspace");
        assert_eq!(manager.count().await, 0);
    }

    /// A second DELETE used to find the sessions already out of the map
    /// while the first was still stopping them, and remove the directory
    /// under them.
    #[tokio::test]
    async fn a_second_deletion_waits_for_the_first() {
        let manager = Arc::new(SessionManager::new());
        let first = manager.delete_workspace("ws").await;
        let second = tokio::spawn({
            let manager = Arc::clone(&manager);
            async move {
                drop(manager.delete_workspace("ws").await);
            }
        });
        tokio::time::sleep(std::time::Duration::from_millis(100)).await;
        assert!(!second.is_finished(), "the second deletion ran alongside the first");
        drop(first);
        tokio::time::timeout(std::time::Duration::from_secs(5), second).await.expect("in time").expect("task");
        assert!(!manager.is_deleting("ws"), "the deletion is over once its guard goes");
    }

    /// Every deletion used to pass one server-wide gate, held while the
    /// workspace's sessions stopped (up to 15 s each): deleting one
    /// workspace held up deleting any other.
    #[tokio::test]
    async fn deletions_of_different_workspaces_do_not_wait_for_each_other() {
        let manager = SessionManager::new();
        let first = manager.delete_workspace("ws-a").await;
        let second = tokio::time::timeout(std::time::Duration::from_secs(1), manager.delete_workspace("ws-b"))
            .await
            .expect("not held up by another workspace's deletion");
        assert!(manager.is_deleting("ws-a") && manager.is_deleting("ws-b"));
        drop(second);
        assert!(!manager.is_deleting("ws-b"));
        assert!(manager.is_deleting("ws-a"));
        // A request for the same workspace that gave up while it waited
        // (its client went away) leaves nothing behind.
        let gave_up = tokio::time::timeout(std::time::Duration::from_millis(50), manager.delete_workspace("ws-a")).await;
        assert!(gave_up.is_err(), "the same workspace still waits");
        drop(first);
        assert!(!manager.is_deleting("ws-a"));
    }

    #[tokio::test]
    async fn a_session_with_a_language_server_is_never_reaped() {
        let manager = SessionManager::new();
        let root = std::env::temp_dir().join(format!("atomis-reap-{}", std::process::id()));
        std::fs::create_dir_all(&root).unwrap();
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
        let first = LspAttachment::new(Arc::clone(&session));
        let second = LspAttachment::new(Arc::clone(&session));
        manager.sessions.lock().await.insert(session.id.clone(), Arc::clone(&session));
        assert!(manager.reap_unattached().await.is_empty());
        drop(first);
        // Another editor socket is still connected.
        assert!(manager.reap_unattached().await.is_empty());
        assert!(manager.is_registered(&session).await);

        // The last one gone, the session is released like any other.
        drop(second);
        assert_eq!(manager.reap_unattached().await, vec![session.id.clone()]);
        assert!(!manager.is_registered(&session).await);
        assert!(!root.exists());
    }
}

#[cfg(test)]
mod sweep_tests {
    use super::*;

    #[tokio::test]
    async fn sweep_removes_only_what_has_gone_cold() {
        let root = std::env::temp_dir().join(format!("atomis-sweep-{}", random_hex(8)));
        tokio::fs::create_dir_all(root.join("cold")).await.unwrap();
        tokio::fs::write(root.join("loose-file"), b"x").await.unwrap();

        // Age is measured from the last write, so waiting is what makes "cold"
        // cold; the window here is milliseconds instead of a day.
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        tokio::fs::create_dir_all(root.join("warm")).await.unwrap();

        let keep = std::collections::HashSet::new();
        assert_eq!(sweep_stale(&root, 100, &keep).await, 1);
        assert!(!root.join("cold").exists());
        assert!(root.join("warm").exists());
        // Only directories are sessions; a stray file is left where it is.
        assert!(root.join("loose-file").exists());

        // A root that does not exist yet is not an error worth reporting.
        assert_eq!(sweep_stale(&root.join("missing"), 100, &keep).await, 0);
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn a_live_session_is_never_swept_however_cold_its_root_looks() {
        // Editing src/ never touches the root directory's mtime, so a
        // session in active use can look a day old. Being alive is what
        // spares it, not its timestamp.
        let root = std::env::temp_dir().join(format!("atomis-sweep-{}", random_hex(8)));
        tokio::fs::create_dir_all(root.join("live").join("src"))
            .await
            .unwrap();
        tokio::time::sleep(std::time::Duration::from_millis(200)).await;
        // A recent write below the root; the root's own mtime stays old.
        tokio::fs::write(root.join("live").join("src").join("main.zig"), b"x")
            .await
            .unwrap();

        let keep: std::collections::HashSet<String> = ["live".to_string()].into_iter().collect();
        assert_eq!(sweep_stale(&root, 100, &keep).await, 0);
        assert!(root.join("live").exists());
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }
}

#[cfg(test)]
mod update_tests {
    use super::*;

    #[tokio::test]
    async fn a_keystroke_replaces_its_file_in_place() {
        let root = std::env::temp_dir().join(format!("atomis-update-test-{}", random_hex(8)));
        std::fs::create_dir_all(root.join("src")).expect("src");
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
        session.snapshot.lock().await.files.push(ProjectFile {
            path: "util.zig".into(),
            uri: "file:///x/util.zig".into(),
            source: "pub const x = 1;".into(),
        });
        let untouched = session.snapshot.lock().await.files[1].source.as_ptr();

        assert_eq!(session.update(2, "main.zig", "const a = 1;".to_string()).await, Ok(2));
        {
            let snapshot = session.snapshot.lock().await;
            assert_eq!(snapshot.version, 2);
            assert_eq!(snapshot.source, "const a = 1;", "the entry's text is the snapshot's source");
            assert_eq!(snapshot.files[0].source, "const a = 1;");
            assert_eq!(snapshot.files[1].source, "pub const x = 1;");
            // The keystroke path used to rebuild the file list, copying
            // every other file of the project on every character.
            assert_eq!(snapshot.files[1].source.as_ptr(), untouched, "another file was copied");
        }
        assert_eq!(session.version().await, 2);
        assert_eq!(std::fs::read_to_string(root.join("src/main.zig")).expect("written"), "const a = 1;");

        assert_eq!(session.update(3, "util.zig", "pub const x = 2;".to_string()).await, Ok(3));
        assert_eq!(session.current().await.source, "const a = 1;", "only the entry is the source");
        assert!(session.update(3, "util.zig", "stale".to_string()).await.is_err());
        assert!(session.update(4, "missing.zig", "x".to_string()).await.is_err());
        let too_big = "x".repeat(MAX_PROJECT_BYTES);
        assert!(session.update(4, "util.zig", too_big).await.is_err(), "the project limit counts every file");
        assert_eq!(session.current().await.files[1].source, "pub const x = 2;");
        let _ = std::fs::remove_dir_all(&root);
    }
}

#[cfg(test)]
mod big_workspace_tests {
    use super::*;

    /// A workspace-backed session over `root`, its store holding `files`.
    pub(crate) fn workspace_session(root: &Path, files: &[(&str, &str)]) -> Session {
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.to_path_buf());
        let mut session = Arc::try_unwrap(session).ok().expect("sole owner");
        session.workspace_id = Some("0123456789abcdef0123456789abcdef".into());
        let files: Vec<ProjectFile> = files.iter().map(|(path, source)| session.project_file(path, (*source).to_string())).collect();
        session.snapshot.get_mut().files = files;
        session
    }

    #[tokio::test]
    async fn a_src_past_the_file_cap_still_edits_and_runs() {
        let root = std::env::temp_dir().join(format!("atomis-big-{}", random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(&src).await.unwrap();
        for extra in 0..1000 {
            tokio::fs::write(src.join(format!("a{extra:03}.zig")), b"x").await.unwrap();
        }
        tokio::fs::write(src.join("main.zig"), b"pub fn main() void {}").await.unwrap();
        let session = workspace_session(&root, &[("main.zig", "pub fn main() void {}")]);

        // Pre-fix: "Project entry point main.zig is missing", before every
        // edit, run and file operation.
        let snapshot = session.refresh_files().await.expect("refresh");
        assert_eq!(snapshot.files.len(), MAX_PROJECT_FILES);
        assert_eq!(snapshot.source, "pub fn main() void {}");
        let version = snapshot.version + 1;
        session.delete_file(version, "a000.zig").await.expect("delete");
        assert!(!src.join("a000.zig").exists());

        // An entry gone from disk keeps the store's text instead of failing
        // every commit; the next save of it writes it back.
        tokio::fs::remove_file(src.join("main.zig")).await.unwrap();
        let snapshot = session.refresh_files().await.expect("refresh without the entry");
        assert!(snapshot.files.iter().any(|file| file.path == "main.zig"));
        assert!(snapshot.files.len() <= MAX_PROJECT_FILES);
        session.update(version + 1, "main.zig", "pub fn main() void {}\n".to_string()).await.expect("save");
        assert!(src.join("main.zig").exists());
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn a_kept_entry_fits_the_byte_limit_too() {
        let root = std::env::temp_dir().join(format!("atomis-big-bytes-{}", random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(&src).await.unwrap();
        // src/ fills the 8 MiB on its own; the entry is gone from disk.
        let chunk = "x".repeat(MAX_PROJECT_BYTES / 8);
        for index in 0..8 {
            tokio::fs::write(src.join(format!("data{index}.txt")), &chunk).await.unwrap();
        }
        let entry = "y".repeat(1024 * 1024 - 1);
        let session = workspace_session(&root, &[("main.zig", &entry)]);
        let snapshot = session.refresh_files().await.expect("refresh");
        let bytes: usize = snapshot.files.iter().map(|file| file.source.len()).sum();
        assert!(bytes <= MAX_PROJECT_BYTES, "{bytes}");
        assert_eq!(snapshot.source, entry);
        // Pre-fix: "Project source exceeds 8388608 bytes" for a save of the
        // same size, from a snapshot that was already over.
        let saved = format!("{}z", &entry[1..]);
        session.update(snapshot.version + 1, "main.zig", saved).await.expect("same-size save");
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }
}

#[cfg(test)]
mod file_conflict_tests {
    use super::*;

    #[tokio::test]
    async fn creates_and_renames_never_land_on_another_file() {
        let root = std::env::temp_dir().join(format!("atomis-conflict-{}", random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(src.join("lib")).await.unwrap();
        for (path, source) in [("main.zig", "main"), ("lib/a.zig", "a"), ("util.zig", "util")] {
            tokio::fs::write(src.join(path), source).await.unwrap();
        }
        // Not a source (binary), so never in the store: still a file.
        tokio::fs::write(src.join("blob.bin"), [0xff, 0x00]).await.unwrap();
        let session = super::big_workspace_tests::workspace_session(
            &root,
            &[("main.zig", "main"), ("lib/a.zig", "a"), ("util.zig", "util")],
        );
        let mut version = 1;
        let mut next = || {
            version += 1;
            version
        };

        // A folder of the project, and a path through a file: pre-fix the
        // write failed with EISDIR / ENOTDIR only after the client applied it.
        let error = session.create_file(next(), "lib", "").await.unwrap_err();
        assert!(error.contains("is a folder"), "{error}");
        let error = session.create_file(next(), "main.zig/x.zig", "").await.unwrap_err();
        assert!(error.contains("is a file"), "{error}");
        // A case variant is the same file on macOS: refused everywhere, so a
        // project behaves the same on every machine.
        let error = session.create_file(next(), "MAIN.zig", "").await.unwrap_err();
        assert!(error.contains("already exists"), "{error}");
        let error = session.rename_file(next(), "util.zig", "Main.zig").await.unwrap_err();
        assert!(error.contains("already exists"), "{error}");
        assert_eq!(std::fs::read_to_string(src.join("main.zig")).unwrap(), "main");
        // Whatever is on disk outside the store is not overwritten either.
        let error = session.create_file(next(), "blob.bin", "text").await.unwrap_err();
        assert!(error.contains("already exists"), "{error}");
        let error = session.rename_file(next(), "util.zig", "blob.bin").await.unwrap_err();
        assert!(error.contains("already exists"), "{error}");
        assert_eq!(std::fs::read(src.join("blob.bin")).unwrap(), [0xff, 0x00]);

        // A file may change the case of its own name.
        let snapshot = session.rename_file(next(), "util.zig", "Util.zig").await.expect("case-only rename");
        assert!(snapshot.files.iter().any(|file| file.path == "Util.zig"));
        assert_eq!(std::fs::read_to_string(src.join("Util.zig")).unwrap(), "util");
        // And an ordinary create still works.
        session.create_file(next(), "lib/b.zig", "b").await.expect("create");
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }
}

#[cfg(test)]
mod document_store_tests {
    use super::*;

    /// A session over a fresh root whose store and `src/` both hold
    /// `files`; the entry is `main.zig`, the store is at version 1.
    async fn store(files: &[(&str, &str)]) -> (Arc<Session>, PathBuf) {
        let root = std::env::temp_dir().join(format!("atomis-store-{}", random_hex(8)));
        tokio::fs::create_dir_all(root.join("src")).await.unwrap();
        for (path, source) in files {
            tokio::fs::write(root.join("src").join(path), source).await.unwrap();
        }
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
        let files = files.iter().map(|(path, source)| session.project_file(path, (*source).to_string())).collect();
        session.snapshot.lock().await.files = files;
        (session, root)
    }

    fn paths(snapshot: &Snapshot) -> Vec<&str> {
        snapshot.files.iter().map(|file| file.path.as_str()).collect()
    }

    #[tokio::test]
    async fn an_update_must_move_the_version_forward() {
        let (session, root) = store(&[("main.zig", "old")]).await;
        for stale in [0, 1] {
            let refused = session.update(stale, "main.zig", "stale".into()).await.unwrap_err();
            assert!(refused.starts_with("Regressive document version"), "{refused}");
        }
        let saved = session.update(2, "main.zig", "new".into()).await.expect("update");
        assert_eq!(saved, 2);
        assert_eq!(tokio::fs::read_to_string(root.join("src/main.zig")).await.unwrap(), "new");
        // The same version twice is a replay, not a new edit.
        assert!(session.update(2, "main.zig", "again".into()).await.is_err());
        // A file the store does not hold is not created by an update.
        assert_eq!(session.update(3, "ghost.zig", "x".into()).await.unwrap_err(), "File does not exist: ghost.zig");
        assert!(!root.join("src/ghost.zig").exists());
        let current = session.current().await;
        assert_eq!((current.version, current.source.as_str()), (2, "new"));
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn the_entry_file_can_be_neither_renamed_nor_deleted() {
        let (session, root) = store(&[("main.zig", "x"), ("util.zig", "y")]).await;
        assert_eq!(session.rename_file(2, "main.zig", "other.zig").await.unwrap_err(), "main.zig cannot be renamed");
        assert_eq!(session.delete_file(2, "main.zig").await.unwrap_err(), "main.zig cannot be deleted");
        assert!(root.join("src/main.zig").exists());
        assert_eq!(session.current().await.version, 1);
        // Without its entry no snapshot can be committed at all.
        let mut snapshot = session.snapshot.lock().await;
        let others = vec![session.project_file("util.zig", "y".into())];
        assert_eq!(
            session.commit(&mut snapshot, 2, others).unwrap_err(),
            "Project entry point main.zig is missing"
        );
        assert_eq!(snapshot.version, 1);
        drop(snapshot);
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn create_rename_and_delete_move_the_store_and_the_disk_together() {
        let (session, root) = store(&[("main.zig", "x")]).await;
        let created = session.create_file(2, "util.zig", "u").await.expect("create");
        assert_eq!(paths(&created), ["main.zig", "util.zig"]);
        assert_eq!(tokio::fs::read_to_string(root.join("src/util.zig")).await.unwrap(), "u");

        let renamed = session.rename_file(3, "util.zig", "lib.zig").await.expect("rename");
        assert_eq!(paths(&renamed), ["lib.zig", "main.zig"]);
        assert!(!root.join("src/util.zig").exists());
        assert_eq!(tokio::fs::read_to_string(root.join("src/lib.zig")).await.unwrap(), "u");
        // Stale, and onto a file that exists: both refused, nothing moves.
        assert!(session.rename_file(3, "lib.zig", "other.zig").await.is_err());
        assert!(session.rename_file(4, "lib.zig", "main.zig").await.is_err());
        assert!(root.join("src/lib.zig").exists());

        let deleted = session.delete_file(4, "lib.zig").await.expect("delete");
        assert_eq!(paths(&deleted), ["main.zig"]);
        assert_eq!(deleted.version, 4);
        assert!(!root.join("src/lib.zig").exists());
        assert_eq!(session.delete_file(5, "lib.zig").await.unwrap_err(), "File does not exist: lib.zig");
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn the_file_count_and_byte_limits_refuse_before_anything_is_written() {
        let mut files = vec![("main.zig".to_string(), "x".to_string())];
        files.extend((1..MAX_PROJECT_FILES).map(|n| (format!("f{n}.zig"), String::new())));
        let borrowed: Vec<(&str, &str)> = files.iter().map(|(p, s)| (p.as_str(), s.as_str())).collect();
        let (session, root) = store(&borrowed).await;
        let refused = session.create_file(2, "one-more.zig", "").await.unwrap_err();
        assert_eq!(refused, format!("A project can contain at most {MAX_PROJECT_FILES} files"));
        assert!(!root.join("src/one-more.zig").exists());

        let huge = "x".repeat(MAX_PROJECT_BYTES + 1);
        let refused = session.update(2, "main.zig", huge).await.unwrap_err();
        assert_eq!(refused, format!("Project source exceeds {MAX_PROJECT_BYTES} bytes"));
        assert_eq!(tokio::fs::read_to_string(root.join("src/main.zig")).await.unwrap(), "x");
        assert_eq!(session.current().await.version, 1);
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }
}

#[cfg(test)]
mod http_port_tests {
    use super::*;

    #[test]
    fn a_port_is_never_one_reserved_or_bound_by_someone_else() {
        // Two ports of the range that are free right now: one we hold.
        let mut free = HTTP_PORTS.clone().filter_map(|port| std::net::TcpListener::bind(("127.0.0.1", port)).ok());
        let held = free.next().expect("a free port");
        let other = free.next().expect("another free port");
        let other_port = other.local_addr().unwrap().port();
        drop(other);
        let held_port = held.local_addr().unwrap().port();
        let taken: std::collections::HashSet<u16> =
            HTTP_PORTS.clone().filter(|port| *port != held_port && *port != other_port).collect();
        // Every other port reserved, `held` bound: only `other` remains.
        assert_eq!(allocate_http_port(&taken), Some(other_port));
        drop(held);
        let everything: std::collections::HashSet<u16> = HTTP_PORTS.clone().collect();
        assert_eq!(allocate_http_port(&everything), None);
    }
}

#[cfg(test)]
mod store_error_tests {
    use super::*;

    /// Names in the workspace that start with `.src-`.
    fn hidden(root: &std::path::Path) -> Vec<String> {
        let names = std::fs::read_dir(root).unwrap().map(|entry| entry.unwrap().file_name().to_string_lossy().into_owned());
        names.filter(|name| name.starts_with(".src-")).collect()
    }

    /// Each reset left one more copy, the one of an untouched template too.
    #[tokio::test]
    async fn resets_keep_what_the_user_wrote_and_no_more() {
        let root = std::env::temp_dir().join(format!("atomis-store-resets-{}", random_hex(8)));
        tokio::fs::create_dir_all(root.join("src")).await.unwrap();
        tokio::fs::write(root.join("src/main.zig"), "mine").await.unwrap();
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
        let template = [crate::protocol::SourceFile { path: "main.zig".into(), source: crate::protocol::DEFAULT_ZIG_SOURCE.into() }];
        for version in 2..6 {
            session.replace_files(version, &template).await.unwrap();
        }
        // It is done after the answer.
        for _ in 0..100 {
            if hidden(&root).len() == 1 {
                break;
            }
            tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        }
        let left = hidden(&root);
        assert_eq!(left.len(), 1, "{left:?}");
        assert_eq!(std::fs::read_to_string(root.join(&left[0]).join("main.zig")).unwrap(), "mine");
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    /// A program that runs there can make a new `src/` between the two
    /// renames: then neither the new tree nor the old one could go in.
    #[tokio::test]
    async fn a_src_that_comes_back_in_the_middle_of_a_reset_is_moved_away_too() {
        let root = std::env::temp_dir().join(format!("atomis-store-back-{}", random_hex(8)));
        for (path, text) in [("src/data.txt", "of the program"), (".src-stage-x/main.zig", "new")] {
            std::fs::create_dir_all(root.join(path).parent().unwrap()).unwrap();
            std::fs::write(root.join(path), text).unwrap();
        }
        put_in_place(&root, &root.join(".src-stage-x"), &root.join("src")).await.unwrap();
        assert_eq!(std::fs::read_to_string(root.join("src/main.zig")).unwrap(), "new");
        let left = hidden(&root);
        assert_eq!(left.len(), 1, "{left:?}");
        assert_eq!(std::fs::read_to_string(root.join(&left[0]).join("data.txt")).unwrap(), "of the program");
        std::fs::remove_dir_all(&root).unwrap();
    }

    /// Pre-fix every failed reset left its `.src-stage-*` behind for good.
    #[tokio::test]
    async fn a_failed_reset_leaves_no_staging_tree() {
        let root = std::env::temp_dir().join(format!("atomis-store-stage-{}", random_hex(8)));
        tokio::fs::create_dir_all(&root).await.unwrap();
        // No src/ to move aside: the swap fails after staging was written.
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
        let sources = [crate::protocol::SourceFile { path: "main.zig".into(), source: "x".into() }];
        assert!(session.replace_files(2, &sources).await.is_err());
        let mut left = Vec::new();
        let mut entries = tokio::fs::read_dir(&root).await.unwrap();
        while let Some(entry) = entries.next_entry().await.unwrap() {
            left.push(entry.file_name().to_string_lossy().into_owned());
        }
        assert!(left.iter().all(|name| !name.starts_with(".src-stage-")), "{left:?}");
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    /// A reset that fails on disk used to send the client the workspace
    /// root and the staging and backup paths, verbatim.
    #[tokio::test]
    async fn a_failed_reset_names_no_server_path() {
        let root = std::env::temp_dir().join(format!("atomis-store-redact-{}", random_hex(8)));
        tokio::fs::create_dir_all(&root).await.unwrap();
        // No src/ to move aside: the swap fails.
        let session = crate::domain::scheduler::tests::test_session_in(SessionSettings::default(), root.clone());
        let sources = [crate::protocol::SourceFile { path: "main.zig".into(), source: "x".into() }];
        let error = session.replace_files(2, &sources).await.unwrap_err();
        for leak in [root.display().to_string(), ".src-stage-".to_string(), ".src-backup-".to_string()] {
            assert!(!error.contains(&leak), "{error:?} contains {leak:?}");
        }
        // The store's own refusals still say what was wrong.
        let refused = session.replace_files(0, &sources).await.unwrap_err();
        assert_eq!(refused, "Regressive reset version");
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    /// Pre-fix the client read "Is a directory (os error 21)" and had to
    /// guess which file it was about.
    #[tokio::test]
    async fn a_failed_write_names_the_file() {
        let root = std::env::temp_dir().join(format!("atomis-store-error-{}", random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(&src).await.unwrap();
        tokio::fs::write(src.join("main.zig"), "main").await.unwrap();
        tokio::fs::write(src.join("util.zig"), "util").await.unwrap();
        let session = super::big_workspace_tests::workspace_session(&root, &[("main.zig", "main"), ("util.zig", "util")]);
        // Behind the store's back, the file became a folder: the write's
        // rename onto it fails.
        tokio::fs::remove_file(src.join("util.zig")).await.unwrap();
        tokio::fs::create_dir_all(src.join("util.zig").join("inner")).await.unwrap();
        let error = session.update(2, "util.zig", "new".to_string()).await.unwrap_err();
        assert!(error.starts_with("src/util.zig: "), "{error}");
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }
}
