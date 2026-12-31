//! The copies of `src/` that a reset leaves in `.src-backup-*`.
//!
//! What the user wrote is in there, and nowhere else: the reset put other
//! files in its place. So a copy goes away only when each of its files is
//! known to be somewhere that stays:
//!
//! - in the templates that come with the server, when nobody changed them;
//! - in another copy, under the same name.
//!
//! `src/` itself does not count, for its next edit takes the text away. Nor
//! does an age or a number of copies: the oldest can be the one with a text
//! that is in no other.
//!
//! Two servers, or two sessions of one workspace, may do this at once. Of
//! two equal copies the one with the greater name stays, so the copy that
//! has it all is never one that somebody else is deleting.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};

use crate::exec::beneath;
use crate::languages::packs::PACKS;

const PREFIX: &str = ".src-backup-";

/// A tree with more than this is kept without a look into it.
const MAX_ENTRIES: usize = 4096;
/// The most that is compared of one tree.
const MAX_BYTES: u64 = 64 * 1024 * 1024;

/// A new name for a copy of `src/`.
pub fn new_path(root: &Path) -> PathBuf {
    root.join(format!("{PREFIX}{}", crate::util::random_hex(8)))
}

/// What a tree has, by relative path: the size of a file, None for a folder.
type Entries = BTreeMap<PathBuf, Option<u64>>;

struct Copy {
    path: PathBuf,
    entries: Entries,
}

/// Where else the text of a copy is.
#[derive(Clone, Copy)]
enum Source<'a> {
    Templates,
    Copy(&'a Path),
}

/// Deletes the copies that have nothing which is not somewhere else.
pub async fn prune(root: &Path) {
    let from = root.to_path_buf();
    let copies = tokio::task::spawn_blocking(move || list(&from)).await.unwrap_or_default();
    for copy in &copies {
        let templates = of_the_templates(&copy.entries).then_some(Source::Templates);
        let others = copies.iter().filter(|other| holds(other, copy)).map(|other| Source::Copy(&other.path));
        for source in templates.into_iter().chain(others) {
            if same(root, copy, source).await {
                if let Err(error) = delete(root, copy, source).await {
                    tracing::warn!(copy = %copy.path.display(), %error, "a copy of src/ could not be deleted");
                }
                break;
            }
        }
    }
}

/// The copies in `root`, without those that have something else than files
/// and folders in them, or too much: those stay.
fn list(root: &Path) -> Vec<Copy> {
    let Ok(found) = std::fs::read_dir(root) else {
        return Vec::new();
    };
    found
        .flatten()
        .filter(|entry| entry.file_name().to_string_lossy().starts_with(PREFIX))
        .filter(|entry| entry.file_type().is_ok_and(|kind| kind.is_dir()))
        .filter_map(|entry| Some(Copy { entries: entries(&entry.path())?, path: entry.path() }))
        .collect()
}

fn entries(tree: &Path) -> Option<Entries> {
    let mut entries = Entries::new();
    let mut bytes = 0;
    let mut folders = vec![PathBuf::new()];
    while let Some(folder) = folders.pop() {
        for entry in std::fs::read_dir(tree.join(&folder)).ok()? {
            let entry = entry.ok()?;
            let meta = entry.metadata().ok()?;
            let path = folder.join(entry.file_name());
            if meta.is_dir() {
                folders.push(path.clone());
                entries.insert(path, None);
            } else if meta.is_file() {
                bytes += meta.len();
                entries.insert(path, Some(meta.len()));
            } else {
                return None;
            }
            if entries.len() > MAX_ENTRIES || bytes > MAX_BYTES {
                return None;
            }
        }
    }
    Some(entries)
}

/// The text of the templates that go to `path`.
fn templates(path: &Path) -> impl Iterator<Item = &'static str> + '_ {
    all_templates().filter(move |(name, _)| Path::new(name) == path).map(|(_, text)| text)
}

fn all_templates() -> impl Iterator<Item = (&'static str, &'static str)> {
    PACKS.iter().flat_map(|pack| {
        std::iter::once((pack.entry_file, pack.default_source)).chain(pack.extra_files.iter().copied())
    })
}

/// Whether every file has the name and the size of one of a template.
fn of_the_templates(entries: &Entries) -> bool {
    entries.iter().all(|(path, size)| match size {
        Some(size) => templates(path).any(|text| text.len() as u64 == *size),
        None => all_templates().any(|(name, _)| Path::new(name).starts_with(path)),
    })
}

/// Whether `other` has all the names and sizes of `copy`, and is the one of
/// the two to stay.
fn holds(other: &Copy, copy: &Copy) -> bool {
    let more = other.entries.len() > copy.entries.len();
    (more || (other.entries.len() == copy.entries.len() && other.path > copy.path))
        && copy.entries.iter().all(|(path, size)| other.entries.get(path) == Some(size))
}

/// Whether the source has each file of `copy`, byte for byte.
async fn same(root: &Path, copy: &Copy, source: Source<'_>) -> bool {
    for (path, _) in copy.entries.iter().filter(|(_, size)| size.is_some()) {
        if !same_file(root, copy, path, source).await {
            return false;
        }
    }
    true
}

/// One that cannot be read, or is too large to, is not the same.
async fn same_file(root: &Path, copy: &Copy, path: &Path, source: Source<'_>) -> bool {
    let Ok(text) = beneath::read(root, &copy.path.join(path)).await else {
        return false;
    };
    match source {
        Source::Templates => templates(path).any(|template| template.as_bytes() == text),
        Source::Copy(other) => beneath::read(root, &other.join(path)).await.is_ok_and(|other| other == text),
    }
}

/// Deletes what was compared and nothing else. A program that still has the
/// folder open can write there, so each file is compared again just before
/// it goes, and a folder goes only when it is empty.
async fn delete(root: &Path, copy: &Copy, source: Source<'_>) -> std::io::Result<()> {
    for (path, _) in copy.entries.iter().filter(|(_, size)| size.is_some()) {
        if !same_file(root, copy, path, source).await {
            return Err(std::io::Error::other(format!("{} has changed", path.display())));
        }
        beneath::remove_file(root, &copy.path.join(path)).await?;
    }
    // What is in a folder comes after it.
    let folders = copy.entries.iter().rev().filter(|(_, size)| size.is_none()).map(|(path, _)| copy.path.join(path));
    for folder in folders.chain([copy.path.clone()]) {
        beneath::check(root, &folder)?;
        tokio::fs::remove_dir(&folder).await?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    struct Workspace(PathBuf);

    impl Workspace {
        fn new() -> Self {
            let root = std::env::temp_dir().join(format!("atomis-backups-{}", crate::util::random_hex(8)));
            std::fs::create_dir_all(root.join("src")).expect("root");
            Workspace(root)
        }

        fn copy(&self, name: &str, files: &[(&str, &str)]) -> PathBuf {
            let tree = self.0.join(format!("{PREFIX}{name}"));
            std::fs::create_dir_all(&tree).expect("tree");
            for (path, text) in files {
                let path = tree.join(path);
                std::fs::create_dir_all(path.parent().expect("parent")).expect("folder");
                std::fs::write(path, text).expect("file");
            }
            tree
        }

        async fn left(&self) -> Vec<String> {
            prune(&self.0).await;
            let mut left: Vec<String> = std::fs::read_dir(&self.0)
                .expect("root")
                .map(|entry| entry.expect("entry").file_name().to_string_lossy().into_owned())
                .filter_map(|name| name.strip_prefix(PREFIX).map(str::to_string))
                .collect();
            left.sort();
            left
        }
    }

    impl Drop for Workspace {
        fn drop(&mut self) {
            let _ = std::fs::remove_dir_all(&self.0);
        }
    }

    const ZIG: &str = crate::protocol::DEFAULT_ZIG_SOURCE;

    #[tokio::test]
    async fn a_copy_of_the_templates_goes_and_one_with_a_change_stays() {
        let w = Workspace::new();
        w.copy("untouched", &[("main.zig", ZIG)]);
        w.copy("empty", &[]);
        let same_size = ZIG.replacen(|c: char| c.is_ascii_lowercase(), "Z", 1);
        assert_eq!(same_size.len(), ZIG.len());
        w.copy("changed", &[("main.zig", &same_size)]);
        w.copy("more", &[("main.zig", ZIG), ("notes.txt", "mine")]);
        w.copy("elsewhere", &[("old/main.zig", ZIG)]);
        assert_eq!(w.left().await, ["changed", "elsewhere", "more"]);
    }

    #[tokio::test]
    async fn a_copy_goes_when_another_has_it_all_and_never_the_last_one() {
        let w = Workspace::new();
        w.copy("a", &[("main.zig", "one")]);
        w.copy("b", &[("main.zig", "one")]);
        w.copy("c", &[("main.zig", "one"), ("lib/util.zig", "two")]);
        w.copy("d", &[("main.zig", "One")]);
        w.copy("e", &[("util.zig", "two")]);
        w.copy("f", &[("lib/util.zig", "two")]);
        std::fs::write(w.0.join("src/main.zig"), "One").expect("src");
        // `d` is in src/ too, which is about to change; `e` has another name.
        assert_eq!(w.left().await, ["c", "d", "e"]);
        assert_eq!(std::fs::read_to_string(w.0.join(".src-backup-c/lib/util.zig")).expect("kept"), "two");
        assert_eq!(w.left().await, ["c", "d", "e"], "nothing more goes");
    }

    #[tokio::test]
    async fn two_at_once_leave_one() {
        for _ in 0..20 {
            let w = Workspace::new();
            for name in ["a", "b", "c", "d"] {
                w.copy(name, &[("main.zig", "one"), ("x/util.zig", "two")]);
            }
            tokio::join!(prune(&w.0), prune(&w.0), prune(&w.0));
            assert_eq!(w.left().await, ["d"]);
            assert_eq!(std::fs::read_to_string(w.0.join(".src-backup-d/x/util.zig")).expect("kept"), "two");
        }
    }

    #[tokio::test]
    async fn what_cannot_be_compared_stays() {
        let w = Workspace::new();
        w.copy("a", &[("main.zig", "one")]);
        std::os::unix::fs::symlink("main.zig", w.copy("b", &[("main.zig", "one")]).join("link")).expect("link");
        std::os::unix::fs::symlink(w.0.join("src"), w.0.join(".src-backup-c")).expect("link");
        assert_eq!(w.left().await, ["a", "b", "c"]);
    }

    #[tokio::test]
    async fn what_a_program_wrote_after_the_look_stays() {
        let w = Workspace::new();
        let tree = w.copy("a", &[("a.zig", "one"), ("main.zig", "one")]);
        w.copy("b", &[("a.zig", "one"), ("main.zig", "one")]);
        let copies = list(&w.0);
        let copy = copies.iter().find(|copy| copy.path == tree).expect("a");
        let other = w.0.join(".src-backup-b");
        std::fs::write(tree.join("late.txt"), "late").expect("late");
        assert!(delete(&w.0, copy, Source::Copy(&other)).await.is_err());
        assert_eq!(std::fs::read_to_string(tree.join("late.txt")).expect("kept"), "late");

        std::fs::write(tree.join("a.zig"), "two").expect("changed");
        std::fs::write(tree.join("main.zig"), "one").expect("again");
        assert!(delete(&w.0, copy, Source::Copy(&other)).await.is_err());
        assert_eq!(std::fs::read_to_string(tree.join("a.zig")).expect("kept"), "two");
    }
}
