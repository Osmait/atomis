//! Preferences shared by every device that opens this server.
//!
//! The UI used to keep its settings in `localStorage`, which is per browser:
//! reaching the same Atomis from a laptop and from a tablet gave you two
//! different sets of settings. They live here instead, as one small JSON
//! object beside the workspaces. Layout state stays in the browser — a
//! tablet and a 27" monitor genuinely want different panels open.

use std::path::PathBuf;

use tokio::sync::Mutex;

const FILE: &str = "preferences.json";

/// Bounds so a client cannot grow the store without limit. The settings we
/// sync are a handful of short keys holding small JSON blobs, so these are
/// far above anything the UI produces and far below anything that hurts.
const MAX_KEYS: usize = 64;
const MAX_KEY_BYTES: usize = 128;
const MAX_VALUE_BYTES: usize = 16 * 1024;

pub use crate::protocol::{Preferences, PreferencesPatch};

/// A saved patch on its way to every open runtime socket, tagged with the
/// tab that saved it: that tab recognises its own change by the tag, not by
/// comparing values, which two saves of the same value or another device's
/// equal value would confuse.
#[derive(Clone, Debug)]
pub struct PreferenceChange {
    pub origin: Option<String>,
    pub preferences: PreferencesPatch,
}

/// Longest origin a client may tag a save with; a tab sends a UUID.
const MAX_ORIGIN_BYTES: usize = 64;

/// The client's origin tag if it is one: a short id of `[A-Za-z0-9_-]`.
/// Anything else is dropped rather than refused, and the save is broadcast
/// untagged, the same as one from a client that sends no tag at all.
pub fn valid_origin(origin: Option<String>) -> Option<String> {
    origin.filter(|origin| {
        !origin.is_empty()
            && origin.len() <= MAX_ORIGIN_BYTES
            && origin.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_' || b == b'-')
    })
}

/// Overridable with ATOMIS_PREFERENCES for tests and packaged builds.
pub fn path() -> PathBuf {
    if let Some(explicit) = std::env::var_os("ATOMIS_PREFERENCES") {
        return PathBuf::from(explicit);
    }
    crate::domain::workspace::data_root().join(FILE)
}

/// Serializes read-modify-write, so two devices saving at the same moment
/// cannot drop each other's keys.
static WRITE_LOCK: Mutex<()> = Mutex::const_new(());

/// Missing or corrupt reads as empty: a preferences file is a convenience,
/// never a reason to fail a page load. The UI falls back to its defaults.
pub async fn read() -> Preferences {
    read_at(&path()).await
}

/// Why a merge was not stored: a patch the limits refuse, or a store the
/// server failed to write — the client's fault, or the server's.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MergeError {
    Invalid(&'static str),
    Io(String),
}

impl std::fmt::Display for MergeError {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        match self {
            MergeError::Invalid(message) => f.write_str(message),
            MergeError::Io(message) => f.write_str(message),
        }
    }
}

/// Merges `patch` key by key and returns what is now stored. Merging rather
/// than replacing is what lets two devices change different settings
/// without either one clobbering the other's.
pub async fn merge(patch: PreferencesPatch) -> Result<Preferences, MergeError> {
    merge_at(&path(), patch).await
}

async fn read_at(path: &std::path::Path) -> Preferences {
    let Ok(raw) = tokio::fs::read_to_string(path).await else {
        return Preferences::new();
    };
    serde_json::from_str(&raw).unwrap_or_default()
}

/// What a merge builds on: missing is empty, but a file that is there and
/// cannot be read or parsed is not — merging onto "empty" would write back
/// only the patch and erase every other device's settings.
async fn read_for_merge(path: &std::path::Path) -> Result<Preferences, MergeError> {
    let raw = match tokio::fs::read_to_string(path).await {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Preferences::new()),
        Err(error) => return Err(MergeError::Io(format!("read {}: {error}", path.display()))),
    };
    serde_json::from_str(&raw)
        .map_err(|error| MergeError::Io(format!("{} is unreadable, not merged onto: {error}", path.display())))
}

/// The rule itself, with the file passed in so tests never have to reach
/// for a process-global env var from parallel threads.
async fn merge_at(path: &std::path::Path, patch: PreferencesPatch) -> Result<Preferences, MergeError> {
    for (key, value) in &patch {
        if key.is_empty() || key.len() > MAX_KEY_BYTES {
            return Err(MergeError::Invalid("Invalid preference key"));
        }
        if value.as_ref().is_some_and(|v| v.len() > MAX_VALUE_BYTES) {
            return Err(MergeError::Invalid("Preference value is too large"));
        }
    }

    let _guard = WRITE_LOCK.lock().await;
    let mut stored = read_for_merge(path).await?;
    for (key, value) in patch {
        match value {
            Some(value) => {
                stored.insert(key, value);
            }
            None => {
                stored.remove(&key);
            }
        }
    }
    if stored.len() > MAX_KEYS {
        return Err(MergeError::Invalid("Too many preferences"));
    }

    if let Some(parent) = path.parent() {
        tokio::fs::create_dir_all(parent)
            .await
            .map_err(|e| MergeError::Io(format!("create {}: {e}", parent.display())))?;
    }
    let raw = serde_json::to_string_pretty(&stored).map_err(|e| MergeError::Io(e.to_string()))?;
    // Write then rename: a device loading the page mid-save reads the
    // previous file, never half of the new one. Synced before the rename,
    // or a crash can leave the new name on an empty file.
    let temporary = path.with_extension("json.tmp");
    write_synced(&temporary, raw.as_bytes())
        .await
        .map_err(|e| MergeError::Io(format!("write {}: {e}", temporary.display())))?;
    tokio::fs::rename(&temporary, &path)
        .await
        .map_err(|e| MergeError::Io(format!("rename {} -> {}: {e}", temporary.display(), path.display())))?;
    Ok(stored)
}

async fn write_synced(path: &std::path::Path, bytes: &[u8]) -> std::io::Result<()> {
    use tokio::io::AsyncWriteExt;
    let mut file = tokio::fs::File::create(path).await?;
    file.write_all(bytes).await?;
    // Flushed first: tokio may still be writing in the background, and
    // `sync_all` would report the sync, not that write's failure.
    file.flush().await?;
    file.sync_all().await
}

#[cfg(test)]
mod tests {
    use super::*;

    /// A file of its own per test, so the suite's threads never collide.
    struct TempPrefs(PathBuf);

    impl TempPrefs {
        fn new(name: &str) -> Self {
            let path = std::env::temp_dir().join(format!("atomis-prefs-{name}.json"));
            let _ = std::fs::remove_file(&path);
            TempPrefs(path)
        }
    }

    impl Drop for TempPrefs {
        fn drop(&mut self) {
            let _ = std::fs::remove_file(&self.0);
        }
    }

    fn patch(pairs: &[(&str, Option<&str>)]) -> PreferencesPatch {
        pairs
            .iter()
            .map(|(key, value)| ((*key).to_string(), value.map(str::to_string)))
            .collect()
    }

    #[tokio::test]
    async fn a_missing_file_reads_as_empty() {
        let prefs = TempPrefs::new("missing");
        assert!(read_at(&prefs.0).await.is_empty());
    }

    #[tokio::test]
    async fn writes_from_two_devices_merge_instead_of_replacing() {
        let prefs = TempPrefs::new("merge");
        merge_at(&prefs.0, patch(&[("atomis.theme", Some("mocha"))]))
            .await
            .expect("first write");
        // The second device knows nothing about the first device's key.
        let stored = merge_at(&prefs.0, patch(&[("atomis.vim", Some("true"))]))
            .await
            .expect("second write");
        assert_eq!(stored.get("atomis.theme").map(String::as_str), Some("mocha"));
        assert_eq!(stored.get("atomis.vim").map(String::as_str), Some("true"));
    }

    #[tokio::test]
    async fn a_null_value_deletes_the_key() {
        let prefs = TempPrefs::new("delete");
        merge_at(&prefs.0, patch(&[("atomis.theme", Some("crust"))]))
            .await
            .expect("write");
        let stored = merge_at(&prefs.0, patch(&[("atomis.theme", None)]))
            .await
            .expect("delete");
        assert!(stored.is_empty());
    }

    #[tokio::test]
    async fn oversized_keys_and_values_are_refused() {
        let prefs = TempPrefs::new("bounds");
        let long_key = "k".repeat(MAX_KEY_BYTES + 1);
        assert!(merge_at(&prefs.0, patch(&[(long_key.as_str(), Some("x"))]))
            .await
            .is_err());
        let big = "v".repeat(MAX_VALUE_BYTES + 1);
        assert!(merge_at(&prefs.0, patch(&[("atomis.theme", Some(big.as_str()))]))
            .await
            .is_err());
        assert_eq!(
            merge_at(&prefs.0, patch(&[("", Some("x"))])).await,
            Err(MergeError::Invalid("Invalid preference key"))
        );
        // Nothing was written by the refused calls.
        assert!(read_at(&prefs.0).await.is_empty());
    }

    #[test]
    fn an_origin_is_kept_only_when_it_is_a_short_plain_id() {
        let kept = |origin: &str| valid_origin(Some(origin.to_string()));
        assert_eq!(kept("0b5e1c2a-9f3d-4c1e-8a7b-6d5e4f3a2b1c").as_deref(), Some("0b5e1c2a-9f3d-4c1e-8a7b-6d5e4f3a2b1c"));
        assert_eq!(kept("tab_1").as_deref(), Some("tab_1"));
        assert_eq!(kept(&"a".repeat(MAX_ORIGIN_BYTES)).map(|o| o.len()), Some(MAX_ORIGIN_BYTES));
        assert_eq!(kept(&"a".repeat(MAX_ORIGIN_BYTES + 1)), None);
        assert_eq!(kept(""), None);
        assert_eq!(kept("has space"), None);
        assert_eq!(kept("tab/1"), None);
        assert_eq!(kept("t\u{e9}l\u{e9}"), None);
        assert_eq!(valid_origin(None), None);
    }

    /// The server's failure, not the client's, and it says where.
    #[tokio::test]
    async fn a_store_that_cannot_be_written_is_an_io_error_naming_the_path() {
        let blocker = TempPrefs::new("blocker");
        std::fs::write(&blocker.0, "a file where a directory should be").expect("seed");
        let inside = blocker.0.join("preferences.json");
        let error = merge_at(&inside, patch(&[("atomis.theme", Some("mocha"))])).await.unwrap_err();
        let MergeError::Io(message) = error else { panic!("{error:?} is not an I/O error") };
        assert!(message.contains(&blocker.0.display().to_string()), "{message}");
    }

    #[tokio::test]
    async fn corrupt_json_reads_as_empty_rather_than_failing() {
        let prefs = TempPrefs::new("corrupt");
        std::fs::write(&prefs.0, "{not json").expect("seed");
        assert!(read_at(&prefs.0).await.is_empty());
    }

    /// A page load may fall back to the defaults; a merge may not: pre-fix
    /// it wrote back the patch alone, and every other setting was gone on
    /// every device.
    #[tokio::test]
    async fn a_merge_never_writes_over_a_file_it_cannot_read() {
        let prefs = TempPrefs::new("torn");
        for torn in ["", "{\"atomis.theme\": \"moc"] {
            std::fs::write(&prefs.0, torn).expect("seed");
            let refused = merge_at(&prefs.0, patch(&[("atomis.vim", Some("true"))])).await;
            assert!(matches!(refused, Err(MergeError::Io(_))), "{refused:?}");
            assert_eq!(std::fs::read_to_string(&prefs.0).unwrap(), torn, "left as it was");
        }
    }
}
