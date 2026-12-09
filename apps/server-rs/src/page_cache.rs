//! Gives the kernel's page cache back once the server has gone quiet.
//!
//! A container host bills the cgroup's `memory.current`, and that counts the
//! page cache: every compiler, linker, standard library and build artifact a
//! session read stays charged to the container after the session is gone.
//! Measured on Railway, a server with no sessions left, no language servers
//! and no Zig compilers still billed 1.17 GB until the platform put it to
//! sleep — almost all of it clean cache that nothing was going to read.
//! The kernel only reclaims it under memory pressure, and a container far
//! below its limit never feels any.
//!
//! `posix_fadvise(POSIX_FADV_DONTNEED)` drops a file's clean cached pages and
//! needs nothing but read access, so after a quiet spell the server walks
//! the trees sessions read from and drops them. It starts writeback of dirty
//! pages too, which the first pass cannot drop yet; a second pass a minute
//! later takes them. Pages a live process has mapped stay, so a language
//! server still running keeps its own binary.
//!
//! Off unless `ATOMIS_RELEASE_CACHE_SECS` is set: on a desktop the cache is
//! shared with everything else the person runs, nobody bills it, and the
//! next compile would only be slower for it. The container image sets it.

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, AtomicU8, Ordering};
use std::time::Duration;

/// When anything last used a toolchain or editor, in Unix milliseconds.
static LAST_ACTIVITY_MS: AtomicU64 = AtomicU64::new(0);
/// Passes made since the last activity, and the resets that guard them.
static PASSES: Passes = Passes::new();
/// Both passes made: nothing more until the next activity.
const DONE: u8 = 2;
/// Releases made since the server started, for /api/metrics.
pub static RELEASES: AtomicU64 = AtomicU64::new(0);

/// How long after the first pass the second one runs.
const SECOND_PASS_AFTER: Duration = Duration::from_secs(60);

/// The pass counter and its reset generation. One process-wide instance
/// drives the server; tests build their own, so a run started by another
/// test thread cannot reset the counter a test is asserting on.
struct Passes {
    /// Passes made since that activity: none, the first, both.
    ///
    /// A server starts with both done: nothing has been read into the
    /// cache yet, and walking the trees anyway only fills the kernel's
    /// dentry and inode caches, which the container is billed for too.
    /// Measured on Railway, where every wake from sleep is a fresh start:
    /// a boot-time pass took 2.2 s and raised the cgroup from 13 to 70 MB.
    made: AtomicU8,
    /// Bumped by every touch and rearm: a walk that finishes after one of
    /// them must not count its pass against the reset it did not see.
    generation: AtomicU64,
}

impl Passes {
    const fn new() -> Self {
        Passes { made: AtomicU8::new(DONE), generation: AtomicU64::new(0) }
    }

    fn rearm(&self) {
        self.generation.fetch_add(1, Ordering::SeqCst);
        self.made.store(0, Ordering::SeqCst);
    }

    /// Counts a finished pass, unless a touch or rearm came after the walk
    /// began: then the passes stay at zero and the next tick walks again.
    fn count(&self, generation: u64, passes: u8) {
        if self
            .made
            .compare_exchange(passes, passes + 1, Ordering::SeqCst, Ordering::SeqCst)
            .is_ok()
            && self.generation.load(Ordering::SeqCst) != generation
        {
            // A reset landed between the walk's end and the count: undo it.
            self.made.store(0, Ordering::SeqCst);
        }
    }
}

/// Records activity: a run, an editor message, a new session.
pub fn touch() {
    LAST_ACTIVITY_MS.store(crate::util::now_ms(), Ordering::Relaxed);
    rearm();
}

/// A process went away — a language server, a worker, a compile server:
/// what it had mapped could not be dropped while it ran, and can now. The
/// quiet spell goes on; its passes start over, so the next tick takes them.
pub fn rearm() {
    PASSES.rearm();
}

/// `ATOMIS_RELEASE_CACHE_SECS`: quiet seconds before the cache is released.
/// Unset, empty, `0` or `off` keeps the cache.
pub fn idle_from_env() -> Option<Duration> {
    parse_idle(std::env::var("ATOMIS_RELEASE_CACHE_SECS").ok().as_deref())
}

fn parse_idle(raw: Option<&str>) -> Option<Duration> {
    let raw = raw?.trim();
    if raw.is_empty() || raw.eq_ignore_ascii_case("off") {
        return None;
    }
    match raw.parse::<u64>() {
        Ok(0) | Err(_) => None,
        Ok(secs) => Some(Duration::from_secs(secs)),
    }
}

/// The trees to walk: `ATOMIS_RELEASE_CACHE_PATHS` (colon-separated), else
/// where toolchains, the app, sessions and the data directory live.
pub fn roots_from_env() -> Vec<PathBuf> {
    if let Ok(raw) = std::env::var("ATOMIS_RELEASE_CACHE_PATHS") {
        let roots: Vec<PathBuf> = raw
            .split(':')
            .filter(|part| !part.trim().is_empty())
            .map(PathBuf::from)
            .collect();
        if !roots.is_empty() {
            return roots;
        }
    }
    let mut roots: Vec<PathBuf> = vec!["/usr".into(), "/opt".into()];
    for var in ["ATOMIS_ROOT", "XDG_DATA_HOME", "XDG_CACHE_HOME", "HOME"] {
        if let Some(value) = std::env::var_os(var) {
            roots.push(PathBuf::from(value));
        }
    }
    roots.push(std::env::temp_dir());
    dedupe(roots)
}

/// Drops nested roots: walking /data and then /data/cache does it twice.
fn dedupe(mut roots: Vec<PathBuf>) -> Vec<PathBuf> {
    roots.sort();
    roots.dedup();
    let mut kept: Vec<PathBuf> = Vec::new();
    for root in roots {
        if !kept.iter().any(|outer| root.starts_with(outer)) {
            kept.push(root);
        }
    }
    kept
}

/// Whether a pass is due, given the quiet time so far. Runs in flight hold
/// it off whatever the clock says: an interactive program or a server in
/// "Run as a server" mode can run for an hour without new activity.
fn pass_due(quiet: Duration, idle: Duration, passes: u8, runs_in_flight: i64) -> bool {
    if runs_in_flight > 0 {
        return false;
    }
    match passes {
        0 => quiet >= idle,
        1 => quiet >= idle + SECOND_PASS_AFTER,
        DONE.. => false,
    }
}

/// Called from the server's housekeeping tick; releases when a pass is due.
pub async fn tick(idle: Duration, roots: &[PathBuf]) {
    let generation = PASSES.generation.load(Ordering::SeqCst);
    let last = LAST_ACTIVITY_MS.load(Ordering::Relaxed);
    let quiet = Duration::from_millis(crate::util::now_ms().saturating_sub(last));
    let passes = PASSES.made.load(Ordering::SeqCst);
    if !pass_due(quiet, idle, passes, crate::metrics::METRICS.runs_in_flight()) {
        return;
    }
    let roots = roots.to_vec();
    let before = crate::metrics::cgroup_memory();
    let started = std::time::Instant::now();
    // A run starting mid-walk stops it: the compiler it is about to read
    // should not be dropped from under it.
    let quiet_still = move || LAST_ACTIVITY_MS.load(Ordering::Relaxed) == last;
    let Ok(files) = tokio::task::spawn_blocking(move || release(&roots, &quiet_still)).await else {
        return;
    };
    // Activity or a process stopping during the walk starts the passes
    // over: the pass it interrupted does not count against them.
    PASSES.count(generation, passes);
    RELEASES.fetch_add(1, Ordering::Relaxed);
    let after = crate::metrics::cgroup_memory();
    let mb = |bytes: Option<u64>| bytes.map(|b| b / 1_048_576);
    tracing::info!(
        pass = passes + 1,
        files,
        ms = started.elapsed().as_millis() as u64,
        before_mb = mb(before),
        after_mb = mb(after),
        "released page cache"
    );
}

/// Walks every root and advises the kernel to drop each regular file's
/// cached pages, for as long as `go_on` says so. Returns how many files it
/// reached.
pub fn release(roots: &[PathBuf], go_on: &dyn Fn() -> bool) -> usize {
    let mut files = 0;
    let mut stack: Vec<PathBuf> = roots.to_vec();
    while let Some(path) = stack.pop() {
        if !go_on() {
            break;
        }
        let Ok(meta) = std::fs::symlink_metadata(&path) else {
            continue;
        };
        if meta.is_dir() {
            if let Ok(entries) = std::fs::read_dir(&path) {
                stack.extend(entries.flatten().map(|entry| entry.path()));
            }
        } else if meta.is_file() && advise_dontneed(&path) {
            files += 1;
        }
    }
    files
}

/// Linux only: macOS has no `posix_fadvise`, and there the desktop app is
/// the only build — nobody bills its cache.
#[cfg(not(target_os = "linux"))]
fn advise_dontneed(_path: &Path) -> bool {
    false
}

#[cfg(target_os = "linux")]
fn advise_dontneed(path: &Path) -> bool {
    use std::os::unix::fs::OpenOptionsExt;
    let Ok(file) = std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW | libc::O_NONBLOCK)
        .open(path)
    else {
        return false;
    };
    use std::os::fd::AsRawFd;
    // SAFETY: a valid open descriptor; the call only advises the kernel.
    unsafe { libc::posix_fadvise(file.as_raw_fd(), 0, 0, libc::POSIX_FADV_DONTNEED) == 0 }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn idle_is_opt_in() {
        assert_eq!(parse_idle(None), None);
        assert_eq!(parse_idle(Some("")), None);
        assert_eq!(parse_idle(Some("0")), None);
        assert_eq!(parse_idle(Some("off")), None);
        assert_eq!(parse_idle(Some("soon")), None);
        assert_eq!(parse_idle(Some(" 120 ")), Some(Duration::from_secs(120)));
    }

    #[test]
    fn two_passes_per_quiet_spell_and_none_while_running() {
        let idle = Duration::from_secs(120);
        let at = Duration::from_secs;
        assert!(!pass_due(at(119), idle, 0, 0));
        assert!(pass_due(at(120), idle, 0, 0));
        assert!(!pass_due(at(150), idle, 1, 0));
        assert!(pass_due(at(180), idle, 1, 0));
        assert!(!pass_due(at(9999), idle, 2, 0));
        assert!(!pass_due(at(9999), idle, 0, 1));
    }

    #[test]
    fn a_fresh_server_has_nothing_to_release() {
        // At start the clock says "quiet since 1970"; the passes say done.
        let since_epoch = Duration::from_millis(crate::util::now_ms());
        assert!(!pass_due(since_epoch, Duration::from_secs(120), DONE, 0));
    }

    #[test]
    fn a_reset_during_a_walk_is_not_lost() {
        // Its own counter: the process-wide one is reset by every run that
        // another test thread starts.
        let passes = Passes::new();
        // The language server stops while the second walk runs.
        passes.made.store(1, Ordering::SeqCst);
        let generation = passes.generation.load(Ordering::SeqCst);
        passes.rearm();
        passes.count(generation, 1);
        assert_eq!(passes.made.load(Ordering::SeqCst), 0);
        // A walk with nothing in between counts.
        let generation = passes.generation.load(Ordering::SeqCst);
        passes.count(generation, 0);
        assert_eq!(passes.made.load(Ordering::SeqCst), 1);
    }

    #[test]
    fn nested_roots_are_walked_once() {
        let roots = dedupe(vec!["/data/cache".into(), "/usr".into(), "/data".into(), "/usr".into()]);
        assert_eq!(roots, vec![PathBuf::from("/data"), PathBuf::from("/usr")]);
    }

    #[cfg(target_os = "linux")]
    #[test]
    fn release_reaches_regular_files_and_skips_links() {
        let dir = std::env::temp_dir().join(format!("atomis-page-cache-{}", std::process::id()));
        std::fs::create_dir_all(dir.join("nested")).unwrap();
        std::fs::write(dir.join("a"), b"a").unwrap();
        std::fs::write(dir.join("nested/b"), b"b").unwrap();
        std::os::unix::fs::symlink(dir.join("a"), dir.join("link")).unwrap();
        // A FIFO would block a plain open; it must be passed over.
        let fifo = std::ffi::CString::new(dir.join("fifo").to_str().unwrap()).unwrap();
        // SAFETY: `fifo` is a NUL-terminated path that outlives the call.
        unsafe { libc::mkfifo(fifo.as_ptr(), 0o600) };
        assert_eq!(release(std::slice::from_ref(&dir), &|| true), 2);
        // Activity mid-walk stops it before the next entry.
        assert_eq!(release(std::slice::from_ref(&dir), &|| false), 0);
        std::fs::remove_dir_all(&dir).unwrap();
    }
}
