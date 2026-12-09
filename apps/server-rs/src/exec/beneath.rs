//! File operations the server performs inside a session's root, kept there.
//!
//! The sandboxed program can write anywhere in its own workspace, which
//! includes replacing any directory with a symlink: `rm -r src/lib && ln -s
//! ~ src/lib`. The server is not sandboxed, so a plain `write("src/lib/x")`
//! would then land in the user's home, a `remove_dir_all("generated/…")`
//! would empty whatever the link names, and a copy of a linked source would
//! hand the program a file its sandbox denies it.
//!
//! Every helper here checks that the directory it is about to touch
//! resolves inside `root` (comparing canonical paths, so symlinks *above*
//! the root — `/tmp` on macOS, `/home` on some distributions — do not
//! matter), never follows a symlink in the final component, and writes
//! through a fresh, exclusively created temporary file that is then
//! renamed into place (a rename replaces a link instead of following it).
//!
//! A program racing the server between the check and the write can still
//! win; closing that needs `openat2(RESOLVE_BENEATH)` and `*at` calls
//! throughout. What is closed is the planted link that waits for the
//! user's next edit or the next run.

use std::io;
use std::path::{Path, PathBuf};

fn escaped(path: &Path) -> io::Error {
    io::Error::new(
        io::ErrorKind::PermissionDenied,
        format!("{} leaves the workspace through a symlink", path.display()),
    )
}

/// The deepest existing ancestor of `path` (itself excluded), canonical.
fn existing_ancestor(path: &Path) -> io::Result<PathBuf> {
    let mut current = path.parent();
    while let Some(dir) = current {
        match std::fs::canonicalize(dir) {
            Ok(canonical) => return Ok(canonical),
            Err(error) if error.kind() == io::ErrorKind::NotFound => current = dir.parent(),
            Err(error) => return Err(error),
        }
    }
    Err(io::Error::new(io::ErrorKind::NotFound, format!("{} has no existing ancestor", path.display())))
}

/// Whether `path` is the root itself, however it is spelled — but never a
/// symlink inside it that points back at it: `generated -> .` would
/// otherwise pass as the root, and emptying "generated" would empty the
/// workspace.
fn is_root(canonical_root: &Path, path: &Path) -> bool {
    if !std::fs::canonicalize(path).is_ok_and(|real| real == canonical_root) {
        return false;
    }
    // An alias of the root from outside it (`/tmp` → `/private/tmp`) is
    // the root; a link planted inside it is not.
    let link = std::fs::symlink_metadata(path).is_ok_and(|meta| meta.file_type().is_symlink());
    let planted = link
        && path
            .parent()
            .and_then(|parent| std::fs::canonicalize(parent).ok())
            .is_some_and(|parent| parent.starts_with(canonical_root));
    !planted
}

/// Errors unless every existing directory on the way to `path` resolves
/// inside `root`. `path` itself may be anything, a symlink included.
pub fn check(root: &Path, path: &Path) -> io::Result<()> {
    let root = std::fs::canonicalize(root)?;
    if is_root(&root, path) {
        return Ok(());
    }
    if !existing_ancestor(path)?.starts_with(&root) {
        return Err(escaped(path));
    }
    Ok(())
}

/// Like `check`, and `path` must not itself be a symlink.
pub fn check_no_follow(root: &Path, path: &Path) -> io::Result<()> {
    if is_root(&std::fs::canonicalize(root)?, path) {
        return Ok(());
    }
    check(root, path)?;
    match std::fs::symlink_metadata(path) {
        Ok(meta) if meta.file_type().is_symlink() => Err(escaped(path)),
        _ => Ok(()),
    }
}

/// `create_dir_all`, refusing to create anything outside `root`.
pub async fn create_dir_all(root: &Path, dir: &Path) -> io::Result<()> {
    check_no_follow(root, dir)?;
    tokio::fs::create_dir_all(dir).await?;
    check_no_follow(root, dir)
}

/// Writes `bytes` to `path` atomically, through a fresh temporary file in
/// the same directory. The parent is created when missing. `mode` applies
/// to the new file (`None`: the process default).
pub async fn write(root: &Path, path: &Path, bytes: impl AsRef<[u8]>, mode: Option<u32>) -> io::Result<()> {
    write_with(root, path, bytes.as_ref(), mode, false).await
}

/// [`write`], with the data synced to disk before the rename: a crash then
/// leaves the old file or the new one, never the new name on an empty
/// file. For the few small files whose loss costs more than an fsync.
pub async fn write_synced(root: &Path, path: &Path, bytes: impl AsRef<[u8]>) -> io::Result<()> {
    write_with(root, path, bytes.as_ref(), None, true).await
}

async fn write_with(root: &Path, path: &Path, bytes: &[u8], mode: Option<u32>, sync: bool) -> io::Result<()> {
    use tokio::io::AsyncWriteExt;
    let parent = path
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no parent"))?;
    create_dir_all(root, parent).await?;
    let temporary = parent.join(format!(
        ".atomis-{}-{}.tmp",
        std::process::id(),
        crate::util::random_hex(8)
    ));
    let mut options = tokio::fs::OpenOptions::new();
    // create_new is O_CREAT|O_EXCL: it fails on any existing name, a
    // planted link included, instead of following it.
    options.write(true).create_new(true);
    if let Some(mode) = mode {
        options.mode(mode);
    }
    let result = async {
        let mut file = options.open(&temporary).await?;
        file.write_all(bytes).await?;
        file.flush().await?;
        if sync {
            file.sync_all().await?;
        }
        drop(file);
        tokio::fs::rename(&temporary, path).await
    }
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&temporary).await;
    }
    result
}

/// Reads a file under `root` without following a symlink anywhere on the
/// way, the file itself included.
pub async fn read(root: &Path, path: &Path) -> io::Result<Vec<u8>> {
    use tokio::io::AsyncReadExt;
    check(root, path)?;
    let mut file = tokio::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(path)
        .await?;
    let mut bytes = Vec::new();
    file.read_to_end(&mut bytes).await?;
    Ok(bytes)
}

/// Streams an open file to `to` under `root`, through the same fresh
/// temporary file and rename as `write` — never the whole file in memory:
/// a program can grow a tracked file to any size before the next copy.
async fn copy_from(root: &Path, mut source: tokio::fs::File, to: &Path) -> io::Result<()> {
    use tokio::io::AsyncWriteExt;
    let parent = to
        .parent()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidInput, "path has no parent"))?;
    create_dir_all(root, parent).await?;
    let temporary = parent.join(format!(
        ".atomis-{}-{}.tmp",
        std::process::id(),
        crate::util::random_hex(8)
    ));
    let result = async {
        let mut file = tokio::fs::OpenOptions::new()
            .write(true)
            .create_new(true)
            .open(&temporary)
            .await?;
        tokio::io::copy(&mut source, &mut file).await?;
        file.flush().await?;
        drop(file);
        tokio::fs::rename(&temporary, to).await
    }
    .await;
    if result.is_err() {
        let _ = tokio::fs::remove_file(&temporary).await;
    }
    result
}

/// Copies a file the server trusts (a template, a runtime) to `to` under
/// `root`.
pub async fn copy_in(root: &Path, from: &Path, to: &Path) -> io::Result<()> {
    copy_from(root, tokio::fs::File::open(from).await?, to).await
}

/// Copies a file from under `root` to elsewhere under `root`; neither side
/// is followed through a symlink.
pub async fn copy_within(root: &Path, from: &Path, to: &Path) -> io::Result<()> {
    check(root, from)?;
    let source = tokio::fs::OpenOptions::new()
        .read(true)
        .custom_flags(libc::O_NOFOLLOW)
        .open(from)
        .await?;
    copy_from(root, source, to).await
}

/// Removes a file (or the symlink itself, never its target).
pub async fn remove_file(root: &Path, path: &Path) -> io::Result<()> {
    check(root, path)?;
    tokio::fs::remove_file(path).await
}

/// Renames within `root`; a symlink at `from` moves as the link it is.
pub async fn rename(root: &Path, from: &Path, to: &Path) -> io::Result<()> {
    check(root, from)?;
    if let Some(parent) = to.parent() {
        create_dir_all(root, parent).await?;
    }
    check(root, to)?;
    tokio::fs::rename(from, to).await
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    fn scratch(name: &str) -> (PathBuf, PathBuf, PathBuf) {
        let base = std::env::temp_dir().join(format!("atomis-beneath-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&base);
        let root = base.join("root");
        let outside = base.join("outside");
        std::fs::create_dir_all(root.join("src")).expect("root");
        std::fs::create_dir_all(&outside).expect("outside");
        (base, root, outside)
    }

    #[test]
    fn a_link_back_to_the_root_is_not_the_root() {
        let (base, root, _) = scratch("rootlink");
        symlink(".", root.join("generated")).expect("link");
        assert!(check_no_follow(&root, &root.join("generated")).is_err());
        assert!(check_no_follow(&root, &root).is_ok());
        let _ = std::fs::remove_dir_all(base);
    }

    #[tokio::test]
    async fn writes_stay_inside_and_never_through_a_planted_link() {
        let (base, root, outside) = scratch("write");
        write(&root, &root.join("src/lib/x.py"), "ok", None).await.expect("plain write");
        assert_eq!(std::fs::read_to_string(root.join("src/lib/x.py")).expect("read"), "ok");

        // A directory swapped for a link to somewhere else.
        std::fs::remove_dir_all(root.join("src/lib")).expect("rm");
        symlink(&outside, root.join("src/lib")).expect("link");
        assert!(write(&root, &root.join("src/lib/x.py"), "pwned", None).await.is_err());
        assert!(write(&root, &root.join("src/lib/deeper/x.py"), "pwned", None).await.is_err());
        assert!(remove_file(&root, &root.join("src/lib/x.py")).await.is_err());
        assert_eq!(std::fs::read_dir(&outside).expect("outside").count(), 0, "nothing landed outside");

        // A file swapped for a link: replaced, never written through.
        let victim = outside.join("victim");
        std::fs::write(&victim, "precious").expect("victim");
        symlink(&victim, root.join("src/main.py")).expect("link");
        write(&root, &root.join("src/main.py"), "new", None).await.expect("replace link");
        assert_eq!(std::fs::read_to_string(&victim).expect("victim"), "precious");
        assert!(!std::fs::symlink_metadata(root.join("src/main.py")).expect("meta").file_type().is_symlink());

        // Reads and copies refuse a linked source.
        symlink(&victim, root.join("src/secret.txt")).expect("link");
        assert!(read(&root, &root.join("src/secret.txt")).await.is_err());
        assert!(copy_within(&root, &root.join("src/secret.txt"), &root.join("generated/secret.txt")).await.is_err());
        assert!(!root.join("generated/secret.txt").exists());

        std::fs::remove_dir_all(&base).ok();
    }

    #[tokio::test]
    async fn a_root_reached_through_a_symlink_is_still_inside() {
        let (base, root, _) = scratch("aliased");
        let alias = base.join("alias");
        symlink(&root, &alias).expect("alias");
        write(&alias, &alias.join("src/a.txt"), "ok", None).await.expect("write via alias");
        write(&root, &alias.join("src/b.txt"), "ok", None).await.expect("mixed spellings");
        // A file directly in the root: its parent is the root itself.
        write(&root, &root.join("meta.json"), "{}", None).await.expect("file in the root");
        create_dir_all(&alias, &alias).await.expect("the root through its alias");
        std::fs::remove_dir_all(&base).ok();
    }
}
