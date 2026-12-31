//! Persistent workspaces: named project directories that survive
//! disconnects, restarts and reboots, so files (and later, downloaded
//! dependencies) stay put.
//!
//! Ephemeral sessions keep living under the OS temp dir and are still
//! reaped; a persistent workspace instead lives under the XDG data home and
//! is only ever removed when the user asks. Each carries an `atomis.json`
//! next to its `src/`, so the directory is self-describing: no central
//! index to corrupt or keep in sync.

use std::ffi::OsString;
use std::path::{Path, PathBuf};

use tokio::sync::Mutex;

pub use crate::protocol::WorkspaceMeta;
use crate::util::now_ms;

const META_FILE: &str = "atomis.json";
const MAX_NAME_CHARS: usize = 64;

/// Serializes every meta read-modify-write. `touch` and `rename` both do
/// read → modify → write; interleaved, the slower one resurrects what the
/// faster one just wrote (a rename undone by a timestamp update).
static META_LOCK: Mutex<()> = Mutex::const_new(());

/// `$XDG_DATA_HOME/atomis`, falling back to `~/.local/share/atomis`:
/// everything Atomis keeps between runs lives under here.
pub fn data_root() -> PathBuf {
    data_root_from(std::env::var_os("XDG_DATA_HOME"), std::env::var_os("HOME"))
}

/// The rule, with the environment passed in: tests check it without
/// `set_var`, which races every other test thread reading the environment.
fn data_root_from(xdg_data_home: Option<OsString>, home: Option<OsString>) -> PathBuf {
    let data_home = xdg_data_home
        .map(PathBuf::from)
        .or_else(|| home.map(PathBuf::from).map(|home| home.join(".local/share")))
        .unwrap_or_else(std::env::temp_dir);
    data_home.join("atomis")
}

/// `$XDG_DATA_HOME/atomis/workspaces`, falling back to `~/.local/share`.
/// Overridable with ATOMIS_WORKSPACES for tests and packaged builds.
pub fn workspaces_root() -> PathBuf {
    workspaces_root_from(std::env::var_os("ATOMIS_WORKSPACES"), data_root)
}

fn workspaces_root_from(explicit: Option<OsString>, data_root: impl FnOnce() -> PathBuf) -> PathBuf {
    match explicit {
        Some(explicit) => PathBuf::from(explicit),
        None => data_root().join("workspaces"),
    }
}

/// Ids are generated, never user input; validating them keeps a crafted id
/// from walking out of the workspaces root.
pub fn valid_id(id: &str) -> bool {
    id.len() == 32
        && id
            .chars()
            .all(|c| c.is_ascii_digit() || ('a'..='f').contains(&c))
}

/// Trims and bounds a display name. Control characters are dropped so a
/// name can never smuggle escape sequences into a terminal or the UI.
pub fn sanitize_name(raw: &str) -> Option<String> {
    let name: String = raw
        .chars()
        .filter(|c| !c.is_control())
        .collect::<String>()
        .trim()
        .chars()
        .take(MAX_NAME_CHARS)
        .collect();
    (!name.is_empty()).then_some(name)
}

pub fn workspace_dir(id: &str) -> Option<PathBuf> {
    valid_id(id).then(|| workspaces_root().join(id))
}

/// Whether `dir` has its metadata file, without reading it: cheap enough
/// to ask under a lock. Only a file that is not there counts as absent: an
/// I/O error is not "this workspace was deleted", which a client acts on by
/// forgetting it, so the request goes on and fails on its own terms.
pub fn meta_exists(dir: &Path) -> bool {
    match std::fs::symlink_metadata(dir.join(META_FILE)) {
        Ok(_) => true,
        Err(error) => error.kind() != std::io::ErrorKind::NotFound,
    }
}

pub async fn read_meta(dir: &Path) -> Option<WorkspaceMeta> {
    let raw = crate::exec::beneath::read_text(dir, &dir.join(META_FILE)).await.ok()?;
    serde_json::from_str(&raw).ok()
}

/// Why a workspace operation failed: whether the workspace is gone, the
/// request was wrong, or the server failed — which a client must tell
/// apart, since only "gone" lets it forget the workspace.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum WorkspaceError {
    /// An id that could never name a workspace.
    InvalidId,
    /// Confirmed absent.
    Unknown,
    /// Its metadata is there but cannot be read or parsed right now.
    Unreadable,
    /// A deletion of it is under way, which may yet fail: ask again.
    Deleting,
    /// The request cannot be honoured as made.
    Invalid(&'static str),
    /// The server failed doing it; says what, and where.
    Io(String),
}

impl std::fmt::Display for WorkspaceError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            WorkspaceError::InvalidId => f.write_str("Invalid workspace id"),
            WorkspaceError::Unknown => f.write_str("Unknown workspace"),
            WorkspaceError::Unreadable => f.write_str("Workspace metadata unreadable"),
            WorkspaceError::Deleting => f.write_str("This workspace is being deleted"),
            WorkspaceError::Invalid(message) => f.write_str(message),
            WorkspaceError::Io(message) => f.write_str(message),
        }
    }
}

/// The meta of a workspace a session is opening. "Unknown workspace" only
/// when its directory is confirmed absent: the client forgets a workspace
/// on that answer, so a meta that is merely unreadable for a moment (a
/// permission hiccup, a disk error) must say something it can retry.
pub async fn open_meta(dir: &Path) -> Result<WorkspaceMeta, WorkspaceError> {
    if let Some(meta) = read_meta(dir).await {
        return Ok(meta);
    }
    // No directory, or a directory with no metadata at all (a delete that
    // stopped halfway): gone, and the client may forget it. A metadata file
    // that is there but cannot be read or parsed right now is retryable —
    // answering "gone" would make the client drop a workspace that exists.
    match tokio::fs::try_exists(dir.join(META_FILE)).await {
        Ok(false) => Err(WorkspaceError::Unknown),
        _ => Err(WorkspaceError::Unreadable),
    }
}

pub async fn write_meta(dir: &Path, meta: &WorkspaceMeta) -> Result<(), String> {
    let raw = serde_json::to_string_pretty(meta).map_err(|e| e.to_string())?;
    // Write then rename, like preferences: a concurrent `list()` reads the
    // meta at all, and the workspace vanishes from the picker). Synced: a
    // crash must not leave it empty, which reads as unreadable until it is
    // repaired by hand. Through `beneath`, because a program run in this
    // workspace could have planted a link at any fixed name here.
    let path = dir.join(META_FILE);
    crate::exec::beneath::write_synced(dir, &path, raw)
        .await
        .map_err(|e| format!("write {}: {e}", path.display()))
}

/// Every workspace on disk, most recently used first.
pub async fn list() -> Vec<WorkspaceMeta> {
    let root = workspaces_root();
    let mut found = Vec::new();
    let Ok(mut entries) = tokio::fs::read_dir(&root).await else {
        return found;
    };
    while let Ok(Some(entry)) = entries.next_entry().await {
        let path = entry.path();
        // Not `Path::is_dir`: a blocking stat on the runtime's thread.
        if !tokio::fs::metadata(&path).await.is_ok_and(|meta| meta.is_dir()) {
            continue;
        }
        if let Some(meta) = read_meta(&path).await {
            found.push(meta);
        }
    }
    found.sort_by_key(|meta| std::cmp::Reverse(meta.updated_at));
    found
}

pub async fn touch(id: &str) {
    let Some(dir) = workspace_dir(id) else { return };
    let _guard = META_LOCK.lock().await;
    if let Some(mut meta) = read_meta(&dir).await {
        meta.updated_at = now_ms();
        let _ = write_meta(&dir, &meta).await;
    }
}

pub async fn rename(id: &str, name: &str) -> Result<WorkspaceMeta, WorkspaceError> {
    let dir = workspace_dir(id).ok_or(WorkspaceError::InvalidId)?;
    let name = sanitize_name(name).ok_or(WorkspaceError::Invalid("A workspace needs a name"))?;
    let _guard = META_LOCK.lock().await;
    let mut meta = open_meta(&dir).await?;
    meta.name = name;
    meta.updated_at = now_ms();
    write_meta(&dir, &meta).await.map_err(WorkspaceError::Io)?;
    Ok(meta)
}

pub async fn delete(id: &str) -> Result<(), WorkspaceError> {
    let dir = workspace_dir(id).ok_or(WorkspaceError::InvalidId)?;
    open_meta(&dir).await?;
    remove_settling(&dir).await.map_err(WorkspaceError::Io)
}

/// `remove_dir_all`, retried while what was writing into the directory
/// winds down: a compile server or a run that has just been told to stop
/// can still add a file after the walk listed its folder, and the walk
/// then fails with "Directory not empty".
async fn remove_settling(dir: &Path) -> Result<(), String> {
    const ATTEMPTS: u32 = 30;
    let mut attempt = 0;
    loop {
        match tokio::fs::remove_dir_all(dir).await {
            Ok(()) => return Ok(()),
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
            Err(error) => {
                attempt += 1;
                if attempt >= ATTEMPTS {
                    return Err(format!("remove {}: {error}", dir.display()));
                }
                tokio::time::sleep(std::time::Duration::from_millis(100)).await;
            }
        }
    }
}

/// How many directory entries a scan of `src/` looks at before it gives
/// up: listing is cheap, but a program can fill `src/` with anything.
const MAX_SCANNED_ENTRIES: usize = 16 * 1024;

/// What `read_sources` found: the files a snapshot holds, and how many
/// more there were that the store's limits left out.
#[derive(Debug, Default)]
pub struct Sources {
    pub files: Vec<(String, String)>,
    /// Files left out by `MAX_PROJECT_FILES` / `MAX_PROJECT_BYTES`. Symlinks
    /// never count; binary files do once past the file cap, where nothing
    /// is read to tell.
    pub omitted: usize,
    /// The scan of `src/` stopped at `MAX_SCANNED_ENTRIES`: more was left
    /// out than `omitted` counts, how much is not known.
    pub scan_truncated: bool,
}

impl Sources {
    /// What the UI says about a workspace bigger than a snapshot can hold.
    pub fn notice(&self) -> Option<String> {
        use crate::protocol::{MAX_PROJECT_BYTES, MAX_PROJECT_FILES};
        let limits = format!("{MAX_PROJECT_FILES} files, {} MiB", MAX_PROJECT_BYTES / (1024 * 1024));
        if self.scan_truncated {
            return Some(format!(
                "src/ holds more than a project can show ({limits}): over {MAX_SCANNED_ENTRIES} entries, only part of it was looked at"
            ));
        }
        (self.omitted > 0).then(|| {
            format!(
                "src/ holds more than a project can show ({limits}): {} file{} left out of the editor",
                self.omitted,
                if self.omitted == 1 { "" } else { "s" },
            )
        })
    }
}

/// A `beneath::write` temporary a crash left before its rename:
/// `.atomis-{pid}-{16 hex}.tmp` exactly, never a file of the project,
/// whatever it holds. A user's `.atomis-notes.tmp` is not one.
fn is_write_leftover(name: &std::ffi::OsStr) -> bool {
    let Some(middle) = name
        .to_str()
        .and_then(|name| name.strip_prefix(".atomis-"))
        .and_then(|name| name.strip_suffix(".tmp"))
    else {
        return false;
    };
    let Some((pid, hex)) = middle.split_once('-') else {
        return false;
    };
    !pid.is_empty()
        && pid.bytes().all(|b| b.is_ascii_digit())
        && hex.len() == 16
        && hex.bytes().all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
}

/// Visible sources of a workspace, as the session snapshot wants them.
/// Anything unreadable as UTF-8 is skipped (binary assets are mirrored by
/// the runners, not edited in the browser).
///
/// `entry` is read first and never falls to the limits: every store commit
/// requires it, so a workspace with more files than a snapshot holds lost
/// it to readdir order and then refused every edit and run. The rest fill
/// the limits in path order, so which files make the cut does not change
/// from one refresh to the next.
///
/// Symlinks are skipped outright: `src/x → /etc/anything` must not come
/// back as the "content" of a project file, and the store's own limits
/// apply here the same as they do to every later edit — a snapshot too big
/// to ever commit is not worth building. `source_root` itself must resolve
/// inside `root`: a program can replace `src` with a link to anywhere.
pub async fn read_sources(root: &Path, source_root: &Path, entry: &str) -> Sources {
    read_sources_scanning(root, source_root, entry, MAX_SCANNED_ENTRIES).await
}

async fn read_sources_scanning(root: &Path, source_root: &Path, entry: &str, max_scanned: usize) -> Sources {
    use crate::protocol::{MAX_PROJECT_BYTES, MAX_PROJECT_FILES};
    let mut sources = Sources::default();
    if crate::exec::beneath::check_no_follow(root, source_root).is_err() {
        return sources;
    }
    let mut candidates: Vec<(String, PathBuf)> = Vec::new();
    let mut scanned = 0usize;
    let mut pending = vec![source_root.to_path_buf()];
    'scan: while let Some(dir) = pending.pop() {
        let Ok(mut entries) = tokio::fs::read_dir(&dir).await else {
            continue;
        };
        while let Ok(Some(dir_entry)) = entries.next_entry().await {
            scanned += 1;
            if scanned > max_scanned {
                sources.scan_truncated = true;
                break 'scan;
            }
            let path = dir_entry.path();
            let Ok(kind) = dir_entry.file_type().await else {
                continue;
            };
            if kind.is_symlink() {
                continue;
            }
            if kind.is_dir() {
                pending.push(path);
                continue;
            }
            if is_write_leftover(&dir_entry.file_name()) {
                continue;
            }
            let Some(relative) = path
                .strip_prefix(source_root)
                .ok()
                .and_then(Path::to_str)
                .map(str::to_string)
            else {
                continue;
            };
            candidates.push((relative, path));
        }
    }
    candidates.sort_by(|left, right| crate::util::locale_compare(&left.0, &right.0));
    // The entry by name, not by whatever the scan reached: a symlink fails
    // the no-follow read like any other.
    candidates.retain(|(relative, _)| relative != entry);
    candidates.insert(0, (entry.to_string(), source_root.join(entry)));
    let mut total_bytes = 0usize;
    for (relative, path) in candidates {
        if sources.files.len() >= MAX_PROJECT_FILES {
            sources.omitted += 1;
            continue;
        }
        let source = match crate::exec::beneath::read_text(root, &path).await {
            Ok(source) => source,
            Err(error) => {
                if error.kind() == std::io::ErrorKind::FileTooLarge {
                    sources.omitted += 1;
                }
                continue;
            }
        };
        if total_bytes + source.len() > MAX_PROJECT_BYTES {
            sources.omitted += 1;
            continue;
        }
        total_bytes += source.len();
        sources.files.push((relative, source));
    }
    sources
        .files
        .sort_by(|left, right| crate::util::locale_compare(&left.0, &right.0));
    sources
}

#[cfg(test)]
mod tests {
    #[tokio::test]
    async fn a_directory_still_being_written_is_removed_once_the_writer_stops() {
        let dir = std::env::temp_dir().join(format!("atomis-settling-{}", crate::util::random_hex(8)));
        let deep = dir.join("cache").join("o");
        std::fs::create_dir_all(&deep).unwrap();
        let writer = {
            let deep = deep.clone();
            std::thread::spawn(move || {
                let until = std::time::Instant::now() + std::time::Duration::from_millis(400);
                let mut n = 0u32;
                while std::time::Instant::now() < until {
                    let _ = std::fs::create_dir_all(&deep);
                    let _ = std::fs::write(deep.join(format!("f{n}")), b"x");
                    n += 1;
                }
            })
        };
        let removed = remove_settling(&dir).await;
        writer.join().unwrap();
        // The writer may have recreated the folder after a removal that won
        // the race; what matters is that the call itself did not give up.
        assert_eq!(removed, Ok(()));
        let _ = std::fs::remove_dir_all(&dir);
    }

    use super::*;

    #[test]
    fn only_the_writers_own_temporaries_are_leftovers() {
        let leftover = |name: &str| is_write_leftover(std::ffi::OsStr::new(name));
        assert!(leftover(".atomis-4242-0123456789abcdef.tmp"));
        for user_file in [".atomis-notes.tmp", ".atomis-.tmp", ".atomis-12-xyz.tmp", ".atomis-12-0123456789ABCDEF.tmp", ".atomis-a-0123456789abcdef.tmp"] {
            assert!(!leftover(user_file), "{user_file}");
        }
    }

    #[test]
    fn ids_must_be_generated_hex() {
        assert!(valid_id("0123456789abcdef0123456789abcdef"));
        assert!(!valid_id("0123456789ABCDEF0123456789abcdef"));
        assert!(!valid_id("short"));
        // The reason this check exists at all:
        assert!(!valid_id("../../../etc"));
        assert!(workspace_dir("../../etc").is_none());
    }

    #[test]
    fn names_are_trimmed_bounded_and_control_free() {
        assert_eq!(sanitize_name("  aoc 2026 "), Some("aoc 2026".to_string()));
        assert_eq!(sanitize_name("a\u{1b}[31mred"), Some("a[31mred".to_string()));
        assert_eq!(sanitize_name("   "), None);
        assert_eq!(sanitize_name(""), None);
        assert_eq!(
            sanitize_name(&"x".repeat(200)).map(|name| name.len()),
            Some(MAX_NAME_CHARS)
        );
    }

    #[test]
    fn the_root_follows_xdg_and_the_override() {
        // No `set_var`: while it ran, every other test that opened a
        // workspace read `/custom/place` or `/data` as the root.
        let os = |value: &str| Some(OsString::from(value));
        let data = || data_root_from(os("/data"), os("/home/me"));
        assert_eq!(workspaces_root_from(os("/custom/place"), data), PathBuf::from("/custom/place"));
        assert_eq!(workspaces_root_from(None, data), PathBuf::from("/data/atomis/workspaces"));
        assert_eq!(data_root_from(None, os("/home/me")), PathBuf::from("/home/me/.local/share/atomis"));
        assert_eq!(data_root_from(None, None), std::env::temp_dir().join("atomis"));
    }

    #[tokio::test]
    async fn a_reader_racing_a_meta_write_never_sees_half_a_file() {
        let dir = std::env::temp_dir().join(format!("atomis-meta-{}", crate::util::random_hex(8)));
        tokio::fs::create_dir_all(&dir).await.unwrap();
        let meta = |name: &str| WorkspaceMeta {
            id: "0123456789abcdef0123456789abcdef".into(),
            name: name.into(),
            language: crate::protocol::Language::Zig,
            created_at: 1,
            updated_at: 1,
        };
        write_meta(&dir, &meta("first")).await.unwrap();
        let writer_dir = dir.clone();
        let writer = tokio::spawn(async move {
            for turn in 0..200u32 {
                let name = "x".repeat(1 + (turn as usize % 40));
                write_meta(&writer_dir, &meta(&name)).await.unwrap();
            }
        });
        for _ in 0..200 {
            // Pre-fix this raced a plain `fs::write` and read torn JSON,
            // which parses as "no such workspace".
            assert!(read_meta(&dir).await.is_some(), "meta must always parse");
        }
        writer.await.unwrap();
        tokio::fs::remove_dir_all(&dir).await.unwrap();
    }

    #[tokio::test]
    async fn only_a_missing_workspace_is_an_unknown_workspace() {
        let dir = std::env::temp_dir().join(format!("atomis-open-{}", crate::util::random_hex(8)));
        assert_eq!(open_meta(&dir).await.unwrap_err(), WorkspaceError::Unknown);

        // A directory with no metadata at all is what a half-finished
        // delete leaves: gone too.
        tokio::fs::create_dir_all(&dir).await.unwrap();
        assert_eq!(open_meta(&dir).await.unwrap_err(), WorkspaceError::Unknown);
        // Metadata there but unreadable: retryable, never "gone".
        tokio::fs::write(dir.join(META_FILE), b"{ torn").await.unwrap();
        assert_eq!(open_meta(&dir).await.unwrap_err(), WorkspaceError::Unreadable);

        let meta = WorkspaceMeta {
            id: "0123456789abcdef0123456789abcdef".into(),
            name: "ok".into(),
            language: crate::protocol::Language::Zig,
            created_at: 1,
            updated_at: 1,
        };
        write_meta(&dir, &meta).await.unwrap();
        assert_eq!(open_meta(&dir).await.unwrap().name, "ok");
        tokio::fs::remove_dir_all(&dir).await.unwrap();
    }

    #[tokio::test]
    async fn read_sources_skips_symlinks_and_keeps_the_store_limits() {
        let root = std::env::temp_dir().join(format!("atomis-src-{}", crate::util::random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(&src).await.unwrap();
        let secret = root.join("outside.txt");
        tokio::fs::write(&secret, b"not a project file").await.unwrap();
        tokio::fs::write(src.join("main.zig"), b"real").await.unwrap();
        tokio::fs::symlink(&secret, src.join("sneaky.txt")).await.unwrap();

        let sources = read_sources(&root, &src, "main.zig").await.files;
        assert!(
            !sources.iter().any(|(path, _)| path == "sneaky.txt"),
            "a symlink's target is not workspace content"
        );
        assert!(sources.iter().any(|(path, _)| path == "main.zig"));

        // More files than a project may hold; whichever make the cut, the
        // snapshot never exceeds what the store would later accept.
        for extra in 0..crate::protocol::MAX_PROJECT_FILES + 5 {
            tokio::fs::write(src.join(format!("extra{extra:03}.txt")), b"x")
                .await
                .unwrap();
        }
        let sources = read_sources(&root, &src, "main.zig").await;
        assert_eq!(sources.files.len(), crate::protocol::MAX_PROJECT_FILES);
        assert_eq!(sources.omitted, 6);
        assert!(sources.notice().is_some());
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn the_entry_survives_a_src_bigger_than_a_snapshot() {
        let root = std::env::temp_dir().join(format!("atomis-src-{}", crate::util::random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(&src).await.unwrap();
        // Far more files than a snapshot holds, beside the entry: pre-fix
        // the scan stopped at the cap in readdir order, and the entry was
        // almost never among the first 64.
        for extra in 0..1000 {
            tokio::fs::write(src.join(format!("a{extra:03}.py")), b"x").await.unwrap();
        }
        tokio::fs::write(src.join("main.py"), b"print(1)").await.unwrap();
        // Binary assets are not sources, and not "left out" either.
        tokio::fs::write(src.join("logo.bin"), [0xff, 0xfe, 0x00]).await.unwrap();

        let first = read_sources(&root, &src, "main.py").await;
        assert_eq!(first.files.len(), crate::protocol::MAX_PROJECT_FILES);
        assert!(first.files.iter().any(|(path, source)| path == "main.py" && source == "print(1)"));
        assert_eq!(first.omitted, 1002 - crate::protocol::MAX_PROJECT_FILES);
        // The same files make the cut every time: the first ones by path.
        let second = read_sources(&root, &src, "main.py").await;
        assert_eq!(
            first.files.iter().map(|(path, _)| path).collect::<Vec<_>>(),
            second.files.iter().map(|(path, _)| path).collect::<Vec<_>>()
        );
        assert!(first.files.iter().any(|(path, _)| path == "a000.py"));
        assert!(!first.files.iter().any(|(path, _)| path == "a999.py"));
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn a_scan_cut_short_says_so_even_with_nothing_counted() {
        let root = std::env::temp_dir().join(format!("atomis-src-{}", crate::util::random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(&src).await.unwrap();
        for extra in 0..12 {
            tokio::fs::write(src.join(format!("a{extra:02}.py")), b"x").await.unwrap();
        }
        // Few files reach the read, so none are counted as left out: pre-fix
        // that read as "nothing to report".
        let sources = read_sources_scanning(&root, &src, "main.py", 5).await;
        assert!(sources.scan_truncated);
        assert_eq!(sources.omitted, 0);
        assert!(sources.notice().is_some_and(|notice| notice.contains("only part")));
        assert!(read_sources(&root, &src, "main.py").await.notice().is_none());
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    /// A save interrupted by a crash leaves its temporary beside the file;
    /// pre-fix it came back as a file of the project.
    #[tokio::test]
    async fn a_write_left_half_done_is_not_a_project_file() {
        let root = std::env::temp_dir().join(format!("atomis-src-{}", crate::util::random_hex(8)));
        let src = root.join("src");
        tokio::fs::create_dir_all(&src).await.unwrap();
        tokio::fs::write(src.join("main.zig"), b"real").await.unwrap();
        tokio::fs::write(src.join(".atomis-4242-0123456789abcdef.tmp"), b"real, half").await.unwrap();
        let paths: Vec<String> = read_sources(&root, &src, "main.zig").await.files.into_iter().map(|(path, _)| path).collect();
        assert_eq!(paths, ["main.zig"]);
        tokio::fs::remove_dir_all(&root).await.unwrap();
    }

    #[tokio::test]
    async fn a_src_swapped_for_a_link_reads_as_empty() {
        let root = std::env::temp_dir().join(format!("atomis-src-{}", crate::util::random_hex(8)));
        let outside = root.with_extension("outside");
        tokio::fs::create_dir_all(&root).await.unwrap();
        tokio::fs::create_dir_all(&outside).await.unwrap();
        tokio::fs::write(outside.join("id_rsa"), b"secret").await.unwrap();
        tokio::fs::symlink(&outside, root.join("src")).await.unwrap();
        assert!(read_sources(&root, &root.join("src"), "main.zig").await.files.is_empty());
        tokio::fs::remove_dir_all(&root).await.unwrap();
        tokio::fs::remove_dir_all(&outside).await.unwrap();
    }
}
