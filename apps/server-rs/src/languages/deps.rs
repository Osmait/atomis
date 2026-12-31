//! Dependency management: reading what a workspace declares, and the
//! per-language commands that add or remove one.
//!
//! Manifests are parsed rather than shelled out to, so listing is instant
//! and works offline. The parsers cover the shapes the tools themselves
//! write (that is how entries get there) plus the obvious hand-written
//! ones; anything exotic simply does not show up in the list, it is never
//! misread as something else.

use super::toml;
pub use crate::protocol::Dependency;
use crate::protocol::Language;

/// How one language adds, removes and records dependencies.
pub struct DepsSupport {
    /// Manifest holding the declarations, relative to the workspace root.
    pub manifest: &'static str,
    /// Command and leading args; the dependency is appended.
    pub add: &'static [&'static str],
    /// None where the toolchain has no remove command and Atomis edits the
    /// manifest itself (zig).
    pub remove: Option<&'static [&'static str]>,
    /// Env for the add step, which is the only step MEANT to reach the
    /// network. Cargo and go builds are pinned offline by env/flags; zig
    /// has no offline switch for `zig build`, so there the guarantee is
    /// `zig fetch --save` warming the global cache at add time (and the
    /// sandbox denying TCP where the kernel enforces it) — a cold cache
    /// with the sandbox off can still make a zig build download.
    pub fetch_env: &'static [(&'static str, &'static str)],
    /// Some tools only resolve and record on add, leaving the download to
    /// the next build — which runs offline. This command, when present,
    /// pulls the sources while the network is still open.
    pub fetch_after_add: Option<&'static [&'static str]>,
    /// Whether installing runs code written by the package author.
    pub runs_untrusted_code: bool,
    /// What the user types: a package name, or a URL for registry-less zig.
    pub input_hint: &'static str,
    /// Reads the manifest's declarations.
    pub parse: fn(&str) -> Vec<Dependency>,
    /// Rewrites the manifest without one entry, where Atomis edits it
    /// itself because the toolchain has no remove command.
    pub edit_out: Option<fn(&str, &str) -> Option<String>>,
    /// What to pass the remove command; go asks for the null version.
    pub remove_argument: fn(&str) -> String,
}

/// Pins that keep a removal off the network: it edits the manifest and
/// the lock file, from what the add already downloaded. Dropping the add's
/// overrides instead (as before) left a removal with the sandbox off free
/// to go online. A cache miss then fails ("module lookup disabled by
/// GOPROXY=off") rather than fetching.
///
/// Go needs more than `GOPROXY=off`: a module matching GONOPROXY (which
/// defaults to GOPRIVATE, from the environment or `go env -w`) is fetched
/// straight from its host whatever GOPROXY says, and a set-but-empty
/// variable falls back to the `go env -w` value — so GONOPROXY is pinned
/// to [`GO_NO_MODULE`]. GOSUMDB=off: with no proxy, a
/// missing go.sum line is checked against sum.golang.org directly.
/// GOTOOLCHAIN=local: a go.mod asking for a newer Go would download one.
/// A GONOPROXY pattern no module path matches: `!` is in none (module
/// paths are letters, digits and `-._~`). `atomis.invalid` matched the
/// module `atomis.invalid/x`, which go then fetched straight from its host.
pub const GO_NO_MODULE: &str = "!atomis.invalid";

const REMOVE_OFFLINE: &[(&str, &str)] = &[
    ("CARGO_NET_OFFLINE", "true"),
    ("GOPROXY", "off"),
    ("GONOPROXY", GO_NO_MODULE),
    ("GOSUMDB", "off"),
    ("GOTOOLCHAIN", "local"),
    // `uv remove` syncs the environment afterwards: a missing .venv or an
    // uncached wheel would be downloaded.
    ("UV_OFFLINE", "true"),
];

/// The environment of an add (the one step meant to reach the network) or
/// of a removal (pinned offline).
pub fn command_env(support: &DepsSupport, installing: bool) -> Vec<(String, String)> {
    let owned = |(key, value): &(&str, &str)| ((*key).to_string(), (*value).to_string());
    if installing {
        return support.fetch_env.iter().map(owned).collect();
    }
    support
        .fetch_env
        .iter()
        .filter(|(key, _)| !REMOVE_OFFLINE.iter().any(|(pinned, _)| pinned == key))
        .chain(REMOVE_OFFLINE)
        .map(owned)
        .collect()
}

fn same_name(name: &str) -> String {
    name.to_string()
}

/// Go removes a module by asking for the null version.
fn go_null_version(name: &str) -> String {
    format!("{name}@none")
}

/// One gate per workspace root: a persistent workspace is shared by every
/// session that has it open, and two `npm install`s, or two `cargo add`
/// read-modify-writes of one manifest, must not run at once. Held weakly,
/// so a root nobody is using costs nothing.
fn workspace_gate(root: &std::path::Path) -> std::sync::Arc<tokio::sync::Mutex<()>> {
    use std::sync::{Arc, Weak};
    type Gates = std::collections::HashMap<std::path::PathBuf, Weak<tokio::sync::Mutex<()>>>;
    static GATES: std::sync::LazyLock<std::sync::Mutex<Gates>> = std::sync::LazyLock::new(Default::default);
    let mut gates = GATES.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
    gates.retain(|_, gate| gate.strong_count() > 0);
    if let Some(gate) = gates.get(root).and_then(Weak::upgrade) {
        return gate;
    }
    let gate = Arc::new(tokio::sync::Mutex::new(()));
    gates.insert(root.to_path_buf(), Arc::downgrade(&gate));
    gate
}

/// Whether some session is running a dependency operation in `root` now.
pub fn workspace_busy(root: &std::path::Path) -> bool {
    workspace_gate(root).try_lock().is_err()
}

/// Waits for `root`'s dependency gate. `None` once `cancel` fires first:
/// a socket that closes while its operation waits leaves nothing queued.
pub async fn lock_workspace(
    root: &std::path::Path,
    cancel: &tokio_util::sync::CancellationToken,
) -> Option<tokio::sync::OwnedMutexGuard<()>> {
    let gate = workspace_gate(root);
    // Cancellation first: a waiter whose socket closed while the gate was
    // being released must not take it, and then edit a manifest for a
    // session that is gone. Dropping the lock future hands the gate on.
    let guard = tokio::select! {
        biased;
        () = cancel.cancelled() => None,
        guard = gate.lock_owned() => Some(guard),
    }?;
    (!cancel.is_cancelled()).then_some(guard)
}

pub fn support(language: Language) -> Option<&'static DepsSupport> {
    crate::languages::packs::pack(language).deps
}

pub static RUST: DepsSupport = DepsSupport {
    manifest: "Cargo.toml",
    add: &["cargo", "add"],
    remove: Some(&["cargo", "remove"]),
    // The runners build with CARGO_NET_OFFLINE=true; adding needs the net.
    fetch_env: &[("CARGO_NET_OFFLINE", "false")],
    // `cargo add` writes the manifest and lock file but downloads nothing.
    fetch_after_add: Some(&["cargo", "fetch"]),
    runs_untrusted_code: false,
    input_hint: "crate name, optionally name@version",
    parse: parse_cargo_toml,
    edit_out: None,
    remove_argument: same_name,
};

pub static GO: DepsSupport = DepsSupport {
    manifest: "go.mod",
    add: &["go", "get"],
    remove: Some(&["go", "get"]),
    // GOSUMDB pinned: builds run with it off and trust the module cache,
    // so the add is where a download is checked against the checksum
    // database, whatever `go env -w GOSUMDB=off` or the server's
    // environment says. (GOPRIVATE/GONOSUMDB still exempt private modules.)
    fetch_env: &[
        ("GOPROXY", "https://proxy.golang.org,direct"),
        ("GOFLAGS", "-mod=mod"),
        ("GOSUMDB", "sum.golang.org"),
    ],
    // `go get` populates the module cache itself.
    fetch_after_add: None,
    runs_untrusted_code: false,
    input_hint: "module path, e.g. github.com/user/repo",
    parse: parse_go_mod,
    edit_out: None,
    remove_argument: go_null_version,
};

pub static TS: DepsSupport = DepsSupport {
    manifest: "package.json",
    add: &["npm", "install"],
    // A removal is a local edit: --offline keeps npm (and the audit it
    // runs by default) off the registry when the sandbox is off.
    remove: Some(&["npm", "uninstall", "--offline"]),
    fetch_env: &[],
    // `npm install` writes node_modules as it goes.
    fetch_after_add: None,
    // npm runs the package's own install scripts.
    runs_untrusted_code: true,
    input_hint: "package name, optionally name@version",
    parse: parse_package_json,
    edit_out: None,
    remove_argument: same_name,
};

/// What follows the add command for `name`. Cargo has no inline syntax for
/// features, so `tokio[full,macros]` — the extras syntax uv already
/// understands — becomes `tokio --features full,macros`.
pub fn add_arguments(language: Language, name: &str) -> Vec<String> {
    if language == Language::Rust {
        if let Some((krate, rest)) = name.split_once('[') {
            if let Some(features) = rest.strip_suffix(']') {
                return vec![krate.to_string(), "--features".to_string(), features.to_string()];
            }
        }
    }
    vec![name.to_string()]
}

/// Go removes a module by asking for the null version.
pub fn remove_argument(language: Language, name: &str) -> String {
    support(language).map_or_else(|| name.to_string(), |deps| (deps.remove_argument)(name))
}

pub static ZIG: DepsSupport = DepsSupport {
    manifest: "build.zig.zon",
    // Zig has no registry: a dependency is a URL, and the package's own
    // name in the fetched manifest is what the build then imports.
    add: &["zig", "fetch", "--save"],
    // There is no `zig fetch --remove`; Atomis rewrites the manifest.
    remove: None,
    fetch_env: &[],
    fetch_after_add: None,
    runs_untrusted_code: false,
    input_hint: "package URL, e.g. git+https://github.com/user/repo",
    parse: parse_build_zon,
    edit_out: Some(zon_without),
    remove_argument: same_name,
};

pub static PY: DepsSupport = DepsSupport {
    manifest: "pyproject.toml",
    // uv resolves, locks and installs into the workspace's own .venv.
    add: &["uv", "add"],
    remove: Some(&["uv", "remove"]),
    fetch_env: &[],
    fetch_after_add: None,
    // Building a wheel from source runs the package's build backend.
    runs_untrusted_code: true,
    input_hint: "package name, optionally name==version",
    parse: parse_pyproject,
    edit_out: None,
    remove_argument: same_name,
};

pub fn parse_manifest(language: Language, text: &str) -> Vec<Dependency> {
    support(language).map_or_else(Vec::new, |deps| (deps.parse)(text))
}

/// The `dependencies` array of a pyproject's `[project]` table.
fn parse_pyproject(text: &str) -> Vec<Dependency> {
    let mut found = Vec::new();
    toml::read(text, &mut |path, value| {
        if let ([project, dependencies], toml::Value::List(requirements)) = (path, value) {
            if project == "project" && dependencies == "dependencies" {
                found.extend(requirements.iter().filter_map(|requirement| match requirement {
                    toml::Value::Text(requirement) => parse_requirement(requirement),
                    _ => None,
                }));
            }
        }
    });
    found
}

/// `requests>=2.32.5` becomes name `requests`, version `>=2.32.5`. The rest
/// of a requirement (extras, an address, when it is for) goes with the
/// version: it is what follows the name.
fn parse_requirement(requirement: &str) -> Option<Dependency> {
    let requirement = requirement.trim();
    let split = requirement
        .find(|c: char| "<>=!~[;@( \t".contains(c))
        .unwrap_or(requirement.len());
    let (name, version) = requirement.split_at(split);
    (!name.is_empty()).then(|| Dependency {
        name: name.to_string(),
        version: version.trim().to_string(),
        ..Default::default()
    })
}

/// One `.name = .{ … }` entry of a build.zig.zon's `.dependencies`.
struct ZonEntry {
    name: String,
    /// Where the entry starts: the `.` of its name.
    start: usize,
    /// Between the entry's own braces.
    body: std::ops::Range<usize>,
    /// The comma that separates it from what follows, wherever it is
    /// (the next line, past a comment), if there is one.
    separator: Option<usize>,
}

/// What each byte of a ZON text is part of. Braces, dots and commas only
/// count in code: a URL with `{}` in it, or a commented-out entry, is text.
#[derive(Clone, Copy, PartialEq, Eq)]
enum ZonByte {
    Code,
    Str,
    Comment,
}

fn zon_classify(text: &str) -> Vec<ZonByte> {
    let bytes = text.as_bytes();
    let mut kinds = vec![ZonByte::Code; bytes.len()];
    let mut index = 0;
    while index < bytes.len() {
        match bytes[index] {
            b'"' => {
                let start = index;
                index += 1;
                while index < bytes.len() && bytes[index] != b'"' && bytes[index] != b'\n' {
                    index += if bytes[index] == b'\\' { 2 } else { 1 };
                }
                let end = (index + 1).min(bytes.len());
                kinds[start..end].iter_mut().for_each(|kind| *kind = ZonByte::Str);
                index = end;
            }
            b'/' if bytes.get(index + 1) == Some(&b'/') => {
                while index < bytes.len() && bytes[index] != b'\n' {
                    kinds[index] = ZonByte::Comment;
                    index += 1;
                }
            }
            // A multiline string line, `\\ …` to the end of the line: a
            // brace in it is text.
            b'\\' if bytes.get(index + 1) == Some(&b'\\') => {
                while index < bytes.len() && bytes[index] != b'\n' {
                    kinds[index] = ZonByte::Str;
                    index += 1;
                }
            }
            _ => index += 1,
        }
    }
    kinds
}

/// The string literal whose opening quote is at `open`, decoded (`\n`,
/// `\t`, `\r`, `\\`, `\'`, `\"`, `\xNN`, `\u{N…}`), and the index of
/// its closing quote. `None` for a malformed one, or one that is not UTF-8
/// once decoded.
fn zon_decode_string(bytes: &[u8], open: usize) -> Option<(std::borrow::Cow<'_, str>, usize)> {
    let mut decoded = Vec::new();
    let mut escaped = false;
    let mut at = open + 1;
    while let Some(&byte) = bytes.get(at) {
        match byte {
            b'"' => break,
            b'\n' => return None,
            b'\\' => {
                escaped = true;
                let (value, next) = match *bytes.get(at + 1)? {
                    b'n' => (vec![b'\n'], at + 2),
                    b'r' => (vec![b'\r'], at + 2),
                    b't' => (vec![b'\t'], at + 2),
                    quoted @ (b'\\' | b'\'' | b'"') => (vec![quoted], at + 2),
                    b'x' => {
                        let hex = std::str::from_utf8(bytes.get(at + 2..at + 4)?).ok()?;
                        (vec![u8::from_str_radix(hex, 16).ok()?], at + 4)
                    }
                    b'u' if bytes.get(at + 2) == Some(&b'{') => {
                        // Hex digits up to the `}`, nothing else: a malformed
                        // escape is rejected where it stands rather than after
                        // a search to some far `}`. Leading zeros are allowed;
                        // what is left must fit U+10FFFF's six digits.
                        let length = bytes[at + 3..].iter().take_while(|c| c.is_ascii_hexdigit()).count();
                        if length == 0 || bytes.get(at + 3 + length) != Some(&b'}') {
                            return None;
                        }
                        let digits = &bytes[at + 3..at + 3 + length];
                        let significant = digits.iter().position(|c| *c != b'0').map_or(&digits[digits.len() - 1..], |first| &digits[first..]);
                        if significant.len() > 6 {
                            return None;
                        }
                        let hex = std::str::from_utf8(significant).ok()?;
                        let character = char::from_u32(u32::from_str_radix(hex, 16).ok()?)?;
                        (character.to_string().into_bytes(), at + 4 + length)
                    }
                    _ => return None,
                };
                decoded.extend(value);
                at = next;
                continue;
            }
            other => decoded.push(other),
        }
        at += 1;
    }
    if bytes.get(at) != Some(&b'"') {
        return None;
    }
    let raw = std::str::from_utf8(&bytes[open + 1..at]).ok()?;
    let name = if escaped {
        std::borrow::Cow::Owned(String::from_utf8(decoded).ok()?)
    } else {
        std::borrow::Cow::Borrowed(raw)
    };
    Some((name, at))
}

/// The ZON text with what each byte is.
struct Zon<'a> {
    text: &'a str,
    bytes: &'a [u8],
    kinds: Vec<ZonByte>,
}

impl<'a> Zon<'a> {
    fn new(text: &'a str) -> Self {
        Zon { text, bytes: text.as_bytes(), kinds: zon_classify(text) }
    }

    fn is_code(&self, at: usize, byte: u8) -> bool {
        self.bytes.get(at) == Some(&byte) && self.kinds[at] == ZonByte::Code
    }

    /// Past whitespace and comments (never a string) from `at`.
    fn skip_trivia(&self, mut at: usize) -> usize {
        while at < self.bytes.len()
            && (self.kinds[at] == ZonByte::Comment
                || (self.kinds[at] == ZonByte::Code && self.bytes[at].is_ascii_whitespace()))
        {
            at += 1;
        }
        at
    }

    /// After whitespace and comments, `token` in code at `at`: the index
    /// just past it.
    fn expect(&self, at: usize, token: &[u8]) -> Option<usize> {
        let at = self.skip_trivia(at);
        (self.bytes.get(at..at + token.len()) == Some(token) && self.kinds[at] == ZonByte::Code)
            .then_some(at + token.len())
    }

    /// The `}` matching the `{` at `open`, counting only code braces.
    fn matching_brace(&self, open: usize) -> Option<usize> {
        let mut depth = 0usize;
        for index in open..self.bytes.len() {
            if self.kinds[index] != ZonByte::Code {
                continue;
            }
            match self.bytes[index] {
                b'{' => depth += 1,
                b'}' => {
                    depth -= 1;
                    if depth == 0 {
                        return Some(index);
                    }
                }
                _ => {}
            }
        }
        None
    }

    /// The field name at `at` (a code `.`): `.name` or `.@"name"`, which
    /// Zig reads as the same identifier — escapes decoded, so `.@"f\x6fo"`
    /// is `foo`. The `.` and the name are two tokens, trivia allowed
    /// between them. The decoded name and the index just past it.
    fn field_name(&self, at: usize) -> Option<(std::borrow::Cow<'a, str>, usize)> {
        if !self.is_code(at, b'.') {
            return None;
        }
        let start = self.skip_trivia(at + 1);
        if self.bytes.get(start) == Some(&b'@') && self.bytes.get(start + 1) == Some(&b'"') {
            let (name, close) = zon_decode_string(self.bytes, start + 1)?;
            return Some((name, close + 1));
        }
        let length = self.bytes[start..]
            .iter()
            .take_while(|c| c.is_ascii_alphanumeric() || **c == b'_')
            .count();
        (length > 0).then(|| (std::borrow::Cow::Borrowed(&self.text[start..start + length]), start + length))
    }

    /// After `=` at `at`, an anonymous struct `.{` — `.` and `{` being two
    /// tokens, trivia may sit between them too: the index of its `{`.
    fn struct_value(&self, at: usize) -> Option<usize> {
        let value = self.expect(at, b"=")?;
        let dot = self.expect(value, b".")?;
        self.expect(dot, b"{").map(|brace| brace - 1)
    }

    /// The fields of the struct literal whose braces are `open`/`close`, at
    /// its own level only: each one's decoded name, where its `.` is, and
    /// where its name ends. A field of a nested struct is not one of them.
    fn fields(&self, open: usize, close: usize) -> Vec<(std::borrow::Cow<'a, str>, usize, usize)> {
        let mut found = Vec::new();
        let mut depth = 0usize;
        let mut at = open + 1;
        while at < close {
            if self.kinds[at] != ZonByte::Code {
                at += 1;
                continue;
            }
            match self.bytes[at] {
                b'{' => depth += 1,
                b'}' => depth = depth.saturating_sub(1),
                b'.' if depth == 0 => {
                    if let Some((name, end)) = self.field_name(at) {
                        if self.expect(end, b"=").is_some() {
                            found.push((name, at, end));
                        }
                        at = end;
                        continue;
                    }
                }
                _ => {}
            }
            at += 1;
        }
        found
    }

    /// `.field = "value"` at the struct's own level: the string's contents.
    /// A field in a comment, or inside a nested struct, is not it.
    fn string_field(&self, open: usize, close: usize, field: &str) -> Option<&'a str> {
        let (_, _, end) = self.fields(open, close).into_iter().find(|(name, _, _)| *name == field)?;
        let quote = self.skip_trivia(self.expect(end, b"=")?);
        if self.bytes.get(quote) != Some(&b'"') || self.kinds[quote] != ZonByte::Str {
            return None;
        }
        let length = self.text[quote + 1..].find('"')?;
        Some(&self.text[quote + 1..quote + 1 + length])
    }
}

/// The entries of the root struct's `.dependencies = .{ … }`, found by
/// matching braces rather than by lines: an entry written on one line
/// (`.foo = .{ .url = "u", .hash = "h" },`) is one entry, not the opening
/// of a block that runs into the next one. Only the root's own field
/// counts — a `.dependencies` nested in some other struct is not it.
/// Linear in the text: line boundaries are only looked for by the one
/// removal that needs them.
fn zon_dependencies(zon: &Zon) -> Vec<ZonEntry> {
    // An optional byte order mark first; edits only cut spans, so it stays.
    let first = if zon.text.starts_with('\u{feff}') { '\u{feff}'.len_utf8() } else { 0 };
    let Some(root_open) = zon.expect(first, b".").and_then(|dot| zon.expect(dot, b"{")).map(|brace| brace - 1) else {
        return Vec::new();
    };
    let Some(root_close) = zon.matching_brace(root_open) else {
        return Vec::new();
    };
    let Some((open, close)) = zon
        .fields(root_open, root_close)
        .into_iter()
        .filter(|(name, _, _)| *name == "dependencies")
        .find_map(|(_, _, end)| {
            let open = zon.struct_value(end)?;
            Some((open, zon.matching_brace(open)?))
        })
    else {
        return Vec::new();
    };
    let mut found = Vec::new();
    for (name, start, end) in zon.fields(open, close) {
        let Some(body_open) = zon.struct_value(end) else { continue };
        let Some(body_close) = zon.matching_brace(body_open) else { break };
        let next = zon.skip_trivia(body_close + 1);
        let separator = (next < close && zon.is_code(next, b',')).then_some(next);
        found.push(ZonEntry {
            name: name.to_string(),
            start,
            body: body_open + 1..body_close,
            separator,
        });
    }
    found
}

/// Whether a build.zig.zon's root `.dependencies` has any entry, scanned
/// as [`parse_build_zon`] scans it: a `}` in a comment or a string closes
/// nothing. Braces that do not balance count as entries too, for the
/// classic build to make sense of.
pub fn zon_names_dependencies(text: &str) -> bool {
    let zon = Zon::new(text);
    if !zon_dependencies(&zon).is_empty() {
        return true;
    }
    let mut depth = 0isize;
    for (byte, kind) in zon.bytes.iter().zip(&zon.kinds) {
        if *kind != ZonByte::Code {
            continue;
        }
        match byte {
            b'{' => depth += 1,
            b'}' => depth -= 1,
            _ => {}
        }
        if depth < 0 {
            return true;
        }
    }
    depth != 0
}

/// The `.dependencies` block of a build.zig.zon. The hash zig writes
/// carries `name-version-digest`, which is where the version shown comes
/// from — the manifest records no version field of its own.
fn parse_build_zon(text: &str) -> Vec<Dependency> {
    let zon = Zon::new(text);
    zon_dependencies(&zon)
        .into_iter()
        .map(|entry| {
            // `.hash = "clap-0.12.0-oBaj…"` — the middle field is the version.
            let version = zon
                .string_field(entry.body.start - 1, entry.body.end, "hash")
                .and_then(|hash| hash.split('-').nth(1))
                .unwrap_or_default()
                .to_string();
            Dependency {
                name: entry.name,
                version,
                ..Default::default()
            }
        })
        .collect()
}

/// Removes one dependency from a build.zig.zon, returning the new text.
/// Used where the toolchain offers no remove command.
pub fn manifest_without(language: Language, text: &str, name: &str) -> Option<String> {
    let edit = support(language).and_then(|deps| deps.edit_out)?;
    edit(text, name)
}

/// The whole line around `range` when nothing else is on it (its newline
/// included), else `range` itself.
fn zon_line_or(text: &str, range: std::ops::Range<usize>) -> std::ops::Range<usize> {
    let line_start = text[..range.start].rfind('\n').map_or(0, |newline| newline + 1);
    let line_end = text[range.end..].find('\n').map_or(text.len(), |newline| range.end + newline);
    if text[line_start..range.start].trim().is_empty() && text[range.end..line_end].trim().is_empty() {
        line_start..(line_end + 1).min(text.len())
    } else {
        range
    }
}

/// Drops one `.name = .{ … }` entry from a build.zig.zon: exactly the
/// entry `parse_build_zon` lists under that name, brace-matched the same
/// way, and its separating comma — never a comment between the two.
/// `None` when there is no such entry.
fn zon_without(text: &str, name: &str) -> Option<String> {
    let zon = Zon::new(text);
    let entry = zon_dependencies(&zon).into_iter().find(|entry| entry.name == name)?;
    let entry_end = entry.body.end + 1;
    // A comma right after the entry goes with it; one further on (its own
    // line, past a comment) is cut out alone.
    let (entry_end, lone_comma) = match entry.separator {
        Some(comma) if text[entry_end..comma].bytes().all(|c| c == b' ' || c == b'\t') => (comma + 1, None),
        other => (entry_end, other),
    };
    let mut entry_span = zon_line_or(text, entry.start..entry_end);
    if entry_span.start == entry.start {
        // Mid-line: the spaces before it go too, not the line's indent.
        let line_start = text[..entry.start].rfind('\n').map_or(0, |newline| newline + 1);
        if !text[line_start..entry.start].trim().is_empty() {
            entry_span.start = text[..entry.start].trim_end_matches([' ', '\t']).len();
        }
    }
    let mut cuts = vec![entry_span];
    if let Some(comma) = lone_comma {
        cuts.push(zon_line_or(text, comma..comma + 1));
    }
    let mut out = String::with_capacity(text.len());
    let mut kept = 0;
    for cut in cuts {
        let cut = cut.start.max(kept)..cut.end.max(kept);
        out.push_str(&text[kept..cut.start]);
        kept = cut.end;
    }
    out.push_str(&text[kept..]);
    Some(out)
}

/// What is under `dependencies`, in any of the ways to write it: a version,
/// an inline table, a `[dependencies.name]`, `name.version = "1"`.
fn parse_cargo_toml(text: &str) -> Vec<Dependency> {
    let mut found: Vec<Dependency> = Vec::new();
    // A crate can be in several places, and not next to each other.
    let mut places = std::collections::HashMap::<String, usize>::new();
    toml::read(text, &mut |path, value| {
        let (name, rest) = match path {
            [section, name, rest @ ..] if section == "dependencies" && !name.is_empty() => (name, rest),
            _ => return,
        };
        let place = *places.entry(name.clone()).or_insert_with(|| {
            found.push(Dependency { name: name.clone(), ..Default::default() });
            found.len() - 1
        });
        let is_version = match rest {
            [] => true,
            [field] => field == "version",
            _ => false,
        };
        if let toml::Value::Text(version) = value {
            if is_version && found[place].version.is_empty() {
                found[place].version.clone_from(version);
            }
        }
    });
    found
}

/// `require` lines, single or inside a block; indirect ones are the
/// module graph's business, not the user's.
fn parse_go_mod(text: &str) -> Vec<Dependency> {
    let mut found = Vec::new();
    let mut in_block = false;
    for line in text.lines() {
        let (line, comment) = line.split_once("//").unwrap_or((line, ""));
        let line = line.trim();
        let entry = if in_block {
            if line.starts_with(')') {
                in_block = false;
                continue;
            }
            line
        } else {
            let Some(rest) = line.strip_prefix("require").filter(|rest| rest.starts_with([' ', '\t', '('])) else {
                continue;
            };
            if rest.trim_start().starts_with('(') {
                in_block = true;
                continue;
            }
            rest
        };
        let mut parts = entry.split_whitespace();
        let (Some(name), Some(version)) = (parts.next(), parts.next()) else {
            continue;
        };
        // `go get` before the code imports the module writes it as
        // indirect: listed (and flagged), or a fresh add shows nothing and
        // has no Remove button. As go reads it: the comment is that word, or
        // starts with it and a `;`.
        let comment = comment.trim();
        let indirect = comment == "indirect" || comment.starts_with("indirect;");
        found.push(Dependency {
            // go.mod may have a path in quotes.
            name: name.trim_matches(['"', '`']).to_string(),
            version: version.trim_matches(['"', '`']).to_string(),
            indirect: indirect.then_some(true),
        });
    }
    found
}

fn parse_package_json(text: &str) -> Vec<Dependency> {
    let Ok(parsed) = serde_json::from_str::<serde_json::Value>(text) else {
        return Vec::new();
    };
    let mut found = Vec::new();
    for section in ["dependencies", "devDependencies"] {
        let Some(entries) = parsed.get(section).and_then(|value| value.as_object()) else {
            continue;
        };
        for (name, version) in entries {
            found.push(Dependency {
                name: name.clone(),
                version: version.as_str().unwrap_or_default().to_string(),
                ..Default::default()
            });
        }
    }
    found
}

#[cfg(test)]
mod gate_tests {
    #[tokio::test]
    async fn a_waiter_cancelled_as_the_gate_frees_never_takes_it() {
        // Repeated: pre-fix select! picked a ready branch at random.
        for round in 0..64 {
            let root = std::env::temp_dir().join(format!("atomis-gate-race-{round}-{}", crate::util::random_hex(8)));
            let never = tokio_util::sync::CancellationToken::new();
            let held = super::lock_workspace(&root, &never).await.expect("free");
            let cancel = tokio_util::sync::CancellationToken::new();
            let mut gone = std::pin::pin!(super::lock_workspace(&root, &cancel));
            let mut live = std::pin::pin!(super::lock_workspace(&root, &never));
            assert!(futures_util::poll!(gone.as_mut()).is_pending());
            assert!(futures_util::poll!(live.as_mut()).is_pending());
            // Both happen before the queued waiter is polled again.
            cancel.cancel();
            drop(held);
            assert!(matches!(futures_util::poll!(gone.as_mut()), std::task::Poll::Ready(None)));
            // The live waiter behind it still gets the gate.
            let std::task::Poll::Ready(Some(guard)) = futures_util::poll!(live.as_mut()) else {
                panic!("the live waiter must acquire");
            };
            drop(guard);
        }
    }

    #[tokio::test]
    async fn one_operation_per_workspace_and_a_waiter_can_be_cancelled() {
        let root = std::env::temp_dir().join(format!("atomis-gate-{}", crate::util::random_hex(8)));
        let other = root.with_extension("other");
        let never = tokio_util::sync::CancellationToken::new();
        let first = super::lock_workspace(&root, &never).await.expect("free");
        assert!(super::workspace_busy(&root));
        // Another workspace is not held up.
        assert!(!super::workspace_busy(&other));
        drop(super::lock_workspace(&other, &never).await.expect("other root"));

        // A second session's operation waits for the first…
        let waiter_root = root.clone();
        let waiting = tokio::spawn(async move {
            let never = tokio_util::sync::CancellationToken::new();
            super::lock_workspace(&waiter_root, &never).await.is_some()
        });
        tokio::time::sleep(std::time::Duration::from_millis(20)).await;
        assert!(!waiting.is_finished(), "ran beside the first");
        drop(first);
        assert!(waiting.await.unwrap());

        // …unless its socket goes first.
        let held = super::lock_workspace(&root, &never).await.expect("free again");
        let cancel = tokio_util::sync::CancellationToken::new();
        let gone = tokio::spawn({
            let root = root.clone();
            let cancel = cancel.clone();
            async move { super::lock_workspace(&root, &cancel).await.is_none() }
        });
        cancel.cancel();
        assert!(gone.await.unwrap());
        drop(held);
        assert!(!super::workspace_busy(&root));
    }
}

#[cfg(test)]
mod tests {
    #[test]
    fn cargo_takes_features_in_the_extras_syntax_and_others_keep_the_name() {
        use crate::protocol::Language;
        assert_eq!(
            super::add_arguments(Language::Rust, "tokio[full,macros]"),
            ["tokio", "--features", "full,macros"]
        );
        assert_eq!(super::add_arguments(Language::Rust, "serde_json"), ["serde_json"]);
        // uv reads extras itself.
        assert_eq!(super::add_arguments(Language::Py, "fastapi[standard]"), ["fastapi[standard]"]);
    }

    use super::*;

    #[test]
    fn reads_the_shapes_cargo_add_writes() {
        let manifest = r#"
[package]
name = "atomis_session"

[dependencies]
serde = "1.0.200"
rand = { version = "0.8", features = ["small_rng"] }
# commented = "9"
local = { path = "../thing" }

[dependencies.tokio]
version = "1"
features = ["full"]

[profile.dev]
debug = 0
"#;
        let found = parse_manifest(Language::Rust, manifest);
        assert_eq!(
            found
                .iter()
                .map(|dep| (dep.name.as_str(), dep.version.as_str()))
                .collect::<Vec<_>>(),
            vec![
                ("serde", "1.0.200"),
                ("rand", "0.8"),
                // A path dependency has no version to show.
                ("local", ""),
                ("tokio", "1"),
            ]
        );
        // Nothing from [package] or [profile.dev] leaks in.
        assert!(found.iter().all(|dep| dep.name != "name" && dep.name != "debug"));
    }

    #[test]
    fn reads_go_requires_and_flags_indirect_ones() {
        let manifest = r#"
module atomis

go 1.22

require github.com/google/uuid v1.6.0

require (
	golang.org/x/exp v0.0.0-20240506
	github.com/pkg/errors v0.9.1 // indirect
)
"#;
        assert_eq!(
            parse_manifest(Language::Go, manifest),
            vec![
                Dependency {
                    name: "github.com/google/uuid".into(),
                    version: "v1.6.0".into(),
                    ..Default::default()
                },
                Dependency {
                    name: "golang.org/x/exp".into(),
                    version: "v0.0.0-20240506".into(),
                    ..Default::default()
                },
                Dependency {
                    name: "github.com/pkg/errors".into(),
                    version: "v0.9.1".into(),
                    indirect: Some(true),
                },
            ]
        );
    }

    #[test]
    fn reads_both_dependency_sections_of_package_json() {
        let manifest = r#"{
            "name": "atomis-session",
            "dependencies": { "zod": "^3.23.0" },
            "devDependencies": { "typescript": "5.9.3" }
        }"#;
        let found = parse_manifest(Language::Ts, manifest);
        assert_eq!(found.len(), 2);
        assert!(found.contains(&Dependency {
            name: "zod".into(),
            version: "^3.23.0".into(),
            ..Default::default()
        }));
        assert!(found.contains(&Dependency {
            name: "typescript".into(),
            version: "5.9.3".into(),
            ..Default::default()
        }));
    }

    #[test]
    fn a_broken_manifest_lists_nothing_instead_of_guessing() {
        assert!(parse_manifest(Language::Ts, "{ not json").is_empty());
        assert!(parse_manifest(Language::Rust, "").is_empty());
        // Languages without a package manager have no support entry.
        assert!(support(Language::C).is_none());
        assert!(parse_manifest(Language::Zig, "not a zon").is_empty());
    }

    const ZON: &str = r#".{
    .name = .atomis_session,
    .version = "0.0.0",
    .dependencies = .{
        .clap = .{
            .url = "git+https://github.com/Hejsil/zig-clap#e91d66b",
            .hash = "clap-0.12.0-oBajB2LpAQD1BQpAukHcuwhIUoHWYNy2DzU6lDW2v2N8",
        },
        .zul = .{
            .url = "git+https://github.com/karlseguin/zul",
            .hash = "zul-0.1.0-abcdefghijklmnop",
        },
    },
    .fingerprint = 0x5e5012a62cd7f022,
    .paths = .{ "build.zig", "src" },
}
"#;

    #[test]
    fn reads_zon_dependencies_with_the_version_from_the_hash() {
        assert_eq!(
            parse_manifest(Language::Zig, ZON),
            vec![
                Dependency {
                    name: "clap".into(),
                    version: "0.12.0".into(),
                    ..Default::default()
                },
                Dependency {
                    name: "zul".into(),
                    version: "0.1.0".into(),
                    ..Default::default()
                },
            ]
        );
        // Neither .paths nor .fingerprint are dependencies.
        let empty = parse_manifest(Language::Zig, ".{ .name = .x, .paths = .{ \"build.zig\" } }");
        assert!(empty.is_empty());
    }

    #[test]
    fn removing_from_the_zon_drops_only_that_entry() {
        let without = manifest_without(Language::Zig, ZON, "clap").expect("edited");
        assert!(!without.contains("clap"));
        assert!(without.contains(".zul = .{"));
        // The rest of the manifest survives intact.
        assert!(without.contains(".fingerprint = 0x5e5012a62cd7f022"));
        assert!(without.contains(".paths = .{ \"build.zig\", \"src\" }"));
        assert_eq!(
            parse_manifest(Language::Zig, &without),
            vec![Dependency {
                name: "zul".into(),
                version: "0.1.0".into(),
                ..Default::default()
            }]
        );
        // A name that is not there changes nothing.
        assert!(manifest_without(Language::Zig, ZON, "absent").is_none());
        // Other languages have their own remove command.
        assert!(manifest_without(Language::Rust, ZON, "clap").is_none());
    }

    #[test]
    fn a_missing_final_newline_is_not_a_removal() {
        // The round-trip normalizes the trailing newline; that difference
        // alone must not report "removed" for a name that was never there.
        let unterminated = ZON.trim_end();
        assert!(manifest_without(Language::Zig, unterminated, "absent").is_none());
    }

    #[test]
    fn braces_inside_a_dependency_url_do_not_unbalance_the_scan() {
        let zon = r#".{
    .name = .demo,
    .dependencies = .{
        .weird = .{
            .url = "https://example.com/archive/{v1.2}/weird.tar.gz",
            .hash = "weird-1.0.0-AAAA",
        },
        .keeper = .{
            .url = "git+https://example.com/keeper#abc",
            .hash = "keeper-0.1.0-BBBB",
        },
    },
    .paths = .{ "build.zig", "src" },
}
"#;
        let without = manifest_without(Language::Zig, zon, "weird").expect("edited");
        assert!(!without.contains("weird"));
        // Pre-fix the `{v1.2}` in the URL pushed the depth up and the scan
        // swallowed the next dependency whole.
        assert!(without.contains(".keeper = .{"), "{without}");
        assert!(without.contains(".paths = .{ \"build.zig\", \"src\" }"));
    }

    fn zon_names(text: &str) -> Vec<(String, String)> {
        parse_manifest(Language::Zig, text)
            .into_iter()
            .map(|dep| (dep.name, dep.version))
            .collect()
    }

    const MIXED_ZON: &str = r#".{
    .name = .demo,
    .dependencies = .{
        .foo = .{ .url = "https://example.com/foo.tar.gz", .hash = "foo-1.0.0-AAAA" },
        .bar = .{
            .url = "git+https://example.com/bar#abc",
            .hash = "bar-0.2.0-BBBB",
        },
        // .old = .{ .url = "https://example.com/old", .hash = "old-9.9.9-CCCC" },
        .@"with-dash" = .{ .path = "../with-dash" },
        .last = .{
            .url = "https://example.com/{v1}/last.tar.gz",
            .hash = "last-3.0.0-DDDD",
        },
    },
    .paths = .{ "build.zig", "src" },
}
"#;

    #[test]
    fn the_zon_reader_and_the_zon_editor_agree_on_every_entry_shape() {
        assert_eq!(
            zon_names(MIXED_ZON),
            [("foo", "1.0.0"), ("bar", "0.2.0"), ("with-dash", ""), ("last", "3.0.0")]
                .map(|(name, version)| (name.to_string(), version.to_string()))
        );
        // Removing each entry takes it alone: pre-fix a one-line entry
        // opened a "block" that ran on through the next entry and the
        // closing brace of .dependencies.
        for (name, _) in zon_names(MIXED_ZON) {
            let without = manifest_without(Language::Zig, MIXED_ZON, &name).expect("removed");
            let expected: Vec<_> = zon_names(MIXED_ZON).into_iter().filter(|(other, _)| *other != name).collect();
            assert_eq!(zon_names(&without), expected, "removing {name}:\n{without}");
            assert!(without.contains("    },\n    .paths = .{ \"build.zig\", \"src\" },\n}\n"), "{without}");
            assert!(without.contains("// .old = .{"), "a comment is not an entry");
        }
        let without = manifest_without(Language::Zig, MIXED_ZON, "foo").expect("removed");
        assert!(without.contains("    .dependencies = .{\n        .bar = .{\n"), "{without}");
        // A commented-out entry is not there to remove.
        assert!(manifest_without(Language::Zig, MIXED_ZON, "old").is_none());
    }

    #[test]
    fn removing_the_only_and_the_inline_entries_leaves_valid_blocks() {
        let only = ".{\n    .dependencies = .{\n        .foo = .{ .url = \"u\", .hash = \"foo-1.0.0-h\" },\n    },\n}\n";
        assert_eq!(
            manifest_without(Language::Zig, only, "foo").as_deref(),
            Some(".{\n    .dependencies = .{\n    },\n}\n")
        );
        let inline = ".{ .dependencies = .{ .a = .{ .path = \"a\" }, .b = .{ .path = \"b\" } }, .paths = .{\"src\"} }";
        assert_eq!(zon_names(inline).len(), 2);
        let without = manifest_without(Language::Zig, inline, "a").expect("removed");
        assert_eq!(without, ".{ .dependencies = .{ .b = .{ .path = \"b\" } }, .paths = .{\"src\"} }");
        let without = manifest_without(Language::Zig, inline, "b").expect("removed");
        assert_eq!(zon_names(&without), [("a".to_string(), String::new())]);
        assert!(without.ends_with(" }, .paths = .{\"src\"} }"), "{without}");
    }

    #[test]
    fn comments_between_zon_tokens_are_trivia_and_strings_are_not() {
        let zon = ".{\n    .dependencies // packages\n    = // the list\n    .{\n        .foo // a name\n        = .{ .url = \"u\", .hash = \"foo-1.0.0-h\" },\n    },\n}\n";
        assert_eq!(zon_names(zon), [("foo".to_string(), "1.0.0".to_string())]);
        let without = manifest_without(Language::Zig, zon, "foo").expect("removed");
        assert!(zon_names(&without).is_empty());
        assert!(without.contains(".dependencies // packages\n    = // the list\n    .{\n    },"), "{without}");
        // A string where `=` belongs is not skipped over as if it were trivia.
        assert!(zon_names(".{ .dependencies \"x\" = .{ .foo = .{ .path = \"f\" } } }").is_empty());
    }

    #[test]
    fn a_separator_on_its_own_line_goes_and_the_comments_stay() {
        let zon = ".{\n    .dependencies = .{\n        .foo = .{\n            .url = \"u\",\n            .hash = \"foo-1.0.0-h\",\n        }\n        // why foo\n        ,\n    },\n    .paths = .{\"src\"},\n}\n";
        assert_eq!(zon_names(zon).len(), 1);
        let without = manifest_without(Language::Zig, zon, "foo").expect("removed");
        // Pre-fix a bare `,` was left inside .dependencies.
        assert_eq!(without, ".{\n    .dependencies = .{\n        // why foo\n    },\n    .paths = .{\"src\"},\n}\n");
        assert!(zon_names(&without).is_empty());
        // The remaining manifest still reads, entries and all.
        let two = zon.replace("    },\n    .paths", "        .bar = .{ .path = \"b\" },\n    },\n    .paths");
        let without = manifest_without(Language::Zig, &two, "foo").expect("removed");
        assert_eq!(zon_names(&without), [("bar".to_string(), String::new())]);
        assert!(!without.contains("\n        ,\n"), "{without}");
    }

    #[test]
    fn a_huge_one_line_manifest_is_read_in_linear_time() {
        let entries: String = (0..80_000).map(|index| format!(".d{index} = .{{ .path = \"p{index}\" }}, ")).collect();
        let zon = format!(".{{ .dependencies = .{{ {entries}}}, .paths = .{{\"src\"}} }}");
        let started = crate::util::thread_time();
        assert_eq!(parse_manifest(Language::Zig, &zon).len(), 80_000);
        let without = manifest_without(Language::Zig, &zon, "d79999").expect("removed");
        assert_eq!(parse_manifest(Language::Zig, &without).len(), 79_999);
        // Pre-fix each entry searched its line both ways: quadratic, ~200 GB.
        assert!(crate::util::thread_time() - started < std::time::Duration::from_secs(2), "{:?}", crate::util::thread_time() - started);
    }

    #[test]
    fn the_version_comes_from_the_hash_field_itself() {
        let zon = ".{\n    .dependencies = .{\n        .foo = .{\n            .url = \"https://x/foo.hash-thing\",\n            // .hash = \"foo-9.9.9-old\",\n            .hash = \"foo-1.0.0-new\",\n        },\n        .inline = .{ .url = \"u\", .hash = \"inline-2.0.0-h\" },\n        .local = .{ .path = \"../local\" },\n        .nested = .{ .lazy = .{ .hash = \"nested-7.0.0-x\" }, .hash = \"nested-3.0.0-y\" },\n    },\n}\n";
        assert_eq!(
            zon_names(zon),
            [("foo", "1.0.0"), ("inline", "2.0.0"), ("local", ""), ("nested", "3.0.0")]
                .map(|(name, version)| (name.to_string(), version.to_string()))
        );
    }

    #[test]
    fn a_brace_in_a_multiline_string_is_text() {
        let zon = ".{\n    .dependencies = .{\n        .foo = .{\n            .url = \"u\",\n            .note =\n                \\\\ a } in here\n                \\\\ and a { there\n            ,\n            .hash = \"foo-1.0.0-h\",\n        },\n        .bar = .{ .path = \"b\" },\n    },\n    .paths = .{\"src\"},\n}\n";
        assert_eq!(
            zon_names(zon),
            [("foo", "1.0.0"), ("bar", "")].map(|(name, version)| (name.to_string(), version.to_string()))
        );
        // Pre-fix the `}` in the string closed .foo early: the removal left
        // half of it behind.
        let without = manifest_without(Language::Zig, zon, "foo").expect("removed");
        assert_eq!(without, ".{\n    .dependencies = .{\n        .bar = .{ .path = \"b\" },\n    },\n    .paths = .{\"src\"},\n}\n");
        assert_eq!(zon_names(&without), [("bar".to_string(), String::new())]);
    }

    #[test]
    fn quoted_identifiers_are_the_same_fields() {
        let zon = ".{\n    .@\"dependencies\" = .{\n        .foo = .{ .url = \"u\", .@\"hash\" = \"foo-2.1.0-h\" },\n    },\n}\n";
        assert_eq!(zon_names(zon), [("foo".to_string(), "2.1.0".to_string())]);
        assert!(zon_names(&manifest_without(Language::Zig, zon, "foo").expect("removed")).is_empty());
    }

    #[test]
    fn only_the_root_dependencies_are_dependencies() {
        let zon = ".{\n    .metadata = .{\n        .dependencies = .{\n            .decoy = .{ .path = \"d\" },\n        },\n    },\n    .dependencies = .{\n        .real = .{ .path = \"r\" },\n    },\n}\n";
        // Pre-fix the nested block, coming first, was taken for the real one.
        assert_eq!(zon_names(zon), [("real".to_string(), String::new())]);
        assert!(manifest_without(Language::Zig, zon, "decoy").is_none());
        let without = manifest_without(Language::Zig, zon, "real").expect("removed");
        assert!(without.contains(".decoy = .{ .path = \"d\" },"), "{without}");
        assert!(zon_names(&without).is_empty());
    }

    #[test]
    fn the_dot_and_the_brace_of_an_initializer_are_two_tokens() {
        let zon = ".{\n    .dependencies = . // packages\n    {\n        .foo = . { .path = \"f\" },\n        .bar = .\n        { .path = \"b\" },\n    },\n}\n";
        assert_eq!(
            zon_names(zon),
            [("foo", ""), ("bar", "")].map(|(name, version)| (name.to_string(), version.to_string()))
        );
        let without = manifest_without(Language::Zig, zon, "foo").expect("removed");
        assert_eq!(zon_names(&without), [("bar".to_string(), String::new())]);
    }

    #[test]
    fn a_malformed_unicode_escape_is_rejected_where_it_stands() {
        let mut manifest = String::from(".{\n    .dependencies = .{\n");
        for _ in 0..40_000 {
            manifest.push_str("        .@\"\\u{\" = \"\",\n");
        }
        manifest.push_str("        .real = .{ .path = \"real\" },\n    },\n}\n");
        let started = crate::util::thread_time();
        let names: Vec<String> = parse_build_zon(&manifest).into_iter().map(|d| d.name).collect();
        assert!(crate::util::thread_time() - started < std::time::Duration::from_secs(2), "took {:?}", crate::util::thread_time() - started);
        assert!(names.contains(&"real".to_string()), "{names:?}");
        assert_eq!(zon_decode_string(br#""\u{71}ux""#, 0).map(|(name, _)| name.into_owned()), Some("qux".into()));
        assert!(zon_decode_string(br#""\u{zz}""#, 0).is_none());
        assert!(zon_decode_string(br#""\u{1234567}""#, 0).is_none());
        assert_eq!(zon_decode_string(br#""\u{0000071}ux""#, 0).map(|(name, _)| name.into_owned()), Some("qux".into()));
        assert_eq!(zon_decode_string(br#""\u{0}""#, 0).map(|(name, _)| name.into_owned()), Some("\0".into()));
    }

    #[test]
    fn spaced_and_escaped_field_names_and_a_bom_are_still_zon() {
        // `.` and the name are two tokens; a quoted name decodes its escapes.
        let zon = "\u{feff}.{\n    . dependencies = .{\n        . // spaced\n        foo = .{ .path = \"f\" },\n        .@\"b\\x61r\" = .{ .url = \"u\", .hash = \"bar-1.2.3-h\" },\n        .@\"\\u{71}ux\" = .{ .path = \"q\" },\n    },\n}\n";
        assert_eq!(
            zon_names(zon),
            [("foo", ""), ("bar", "1.2.3"), ("qux", "")].map(|(name, version)| (name.to_string(), version.to_string()))
        );
        // Removal keys on the decoded name, cuts the raw text, keeps the BOM.
        let without = manifest_without(Language::Zig, zon, "bar").expect("removed");
        assert!(without.starts_with('\u{feff}'));
        assert!(!without.contains("b\\x61r"), "{without}");
        assert_eq!(
            zon_names(&without),
            [("foo", ""), ("qux", "")].map(|(name, version)| (name.to_string(), version.to_string()))
        );
        let without = manifest_without(Language::Zig, &without, "foo").expect("removed");
        assert!(!without.contains("foo ="), "{without}");
        assert_eq!(zon_names(&without), [("qux".to_string(), String::new())]);
    }

    #[test]
    fn npm_removes_offline_and_installs_online() {
        let remove = TS.remove.expect("npm uninstall");
        assert_eq!(remove.last(), Some(&"--offline"));
        assert!(!TS.add.contains(&"--offline"));
    }

    #[test]
    fn a_removal_is_pinned_offline_and_an_add_is_not() {
        let env = |support: &DepsSupport, installing: bool| -> std::collections::HashMap<String, String> {
            command_env(support, installing).into_iter().collect()
        };
        // Pre-fix the add's overrides were dropped, and with the sandbox
        // off the removal inherited whatever let it reach the network.
        assert_eq!(env(&RUST, false).get("CARGO_NET_OFFLINE").map(String::as_str), Some("true"));
        assert_eq!(env(&GO, false).get("GOPROXY").map(String::as_str), Some("off"));
        assert_eq!(env(&GO, false).get("GOFLAGS").map(String::as_str), Some("-mod=mod"));
        // A private module (GONOPROXY/GOPRIVATE, perhaps from `go env -w`)
        // would still be fetched from its host, a missing go.sum line
        // checked against sum.golang.org, a newer toolchain downloaded.
        let go = env(&GO, false);
        assert_eq!(go.get("GONOPROXY").map(String::as_str), Some(GO_NO_MODULE));
        assert_eq!(go.get("GOSUMDB").map(String::as_str), Some("off"));
        assert_eq!(go.get("GOTOOLCHAIN").map(String::as_str), Some("local"));
        // `uv remove` syncs the environment, downloading what is missing.
        assert_eq!(env(&PY, false).get("UV_OFFLINE").map(String::as_str), Some("true"));
        assert!(!env(&PY, true).contains_key("UV_OFFLINE"));
        assert_eq!(env(&RUST, true).get("CARGO_NET_OFFLINE").map(String::as_str), Some("false"));
        assert_eq!(env(&GO, true).get("GOPROXY").map(String::as_str), Some("https://proxy.golang.org,direct"));
        // The add checks what it downloads, which builds then trust.
        assert_eq!(env(&GO, true).get("GOSUMDB").map(String::as_str), Some("sum.golang.org"));
    }

    #[test]
    fn duplicate_cargo_entries_collapse_even_far_apart() {
        let toml = r#"[dependencies]
serde = "1"
anyhow = "1.0"

[dependencies.serde]
version = "1.0.200"
features = ["derive"]
"#;
        let deps = parse_manifest(Language::Rust, toml);
        let serde_rows = deps.iter().filter(|d| d.name == "serde").count();
        assert_eq!(serde_rows, 1, "{deps:?}");
        assert!(deps.iter().any(|d| d.name == "anyhow"));
    }

    #[test]
    fn reads_the_requirements_uv_writes() {
        let manifest = r#"
[project]
name = "atomis-session"
requires-python = ">=3.9"
dependencies = [
    "requests>=2.32.5",
    "httpx[http2]==0.27",
    # a comment
]

[tool.uv]
dev-dependencies = ["pytest"]
"#;
        let found = parse_manifest(Language::Py, manifest);
        assert_eq!(
            found
                .iter()
                .map(|dep| (dep.name.as_str(), dep.version.as_str()))
                .collect::<Vec<_>>(),
            vec![("requests", ">=2.32.5"), ("httpx", "[http2]==0.27")]
        );
        // requires-python is not a dependency, and neither is [tool.uv].
        assert!(found.iter().all(|dep| dep.name != "requires-python" && dep.name != "pytest"));
    }

    #[test]
    fn reads_a_single_line_dependency_list() {
        let found = parse_manifest(
            Language::Py,
            "[project]\ndependencies = [\"rich\", \"typer>=0.12\"]\n",
        );
        assert_eq!(found.len(), 2);
        assert_eq!(found[0].name, "rich");
        assert_eq!(found[1].version, ">=0.12");
    }

    /// What each manifest declares, as `name version`.
    fn declared(language: Language, manifest: &str) -> Vec<String> {
        parse_manifest(language, manifest)
            .into_iter()
            .map(|dep| format!("{} {}{}", dep.name, dep.version, if dep.indirect == Some(true) { " indirect" } else { "" }))
            .collect()
    }

    #[test]
    fn what_a_comment_of_a_pyproject_says_is_not_a_dependency() {
        let manifest = r#"
[project] # the project
dependencies = ["a"]  # note
requires-python = ">=3.9"
name = "x"
[tool.uv]
dependencies = ["no"]
"#;
        assert_eq!(declared(Language::Py, manifest), ["a "]);
        let manifest = r#"
[project]
dependencies = [ # ["zero"]
    "a>=1", # "b", and "c"
    # "d",
    'e', "f[x,y]", "g[x, y]>=2,<3" ,
    "h ; python_version < '3.9'",
    "i @ https://example.com/i.whl",
    "j;sys_platform=='linux'",
] # ]
license = "MIT"
optional-dependencies = { k = ["l"] }
"#;
        assert_eq!(
            declared(Language::Py, manifest),
            [
                "a >=1",
                "e ",
                "f [x,y]",
                "g [x, y]>=2,<3",
                "h ; python_version < '3.9'",
                "i @ https://example.com/i.whl",
                "j ;sys_platform=='linux'",
            ]
        );
        assert_eq!(declared(Language::Py, "project.dependencies = ['a==1']"), ["a ==1"]);
        assert!(declared(Language::Py, "[project]\ndependencies-of-mine = ['a']\ndynamic = ['dependencies']").is_empty());
    }

    #[test]
    fn what_a_comment_of_a_cargo_toml_says_is_not_part_of_a_dependency() {
        let manifest = r#"
[dependencies] # deps
serde = "1" # c
"anyhow" = '1.0' # the "1.0"
tokio = { features = ["a, version = 9", "full"], version = "1.40" } # { version = "2" }
rand.version = "0.8"
rand.features = [
  "small_rng", # version = "7"
]
log = { workspace = true }
[ dependencies . "regex" ] # by name
version = "1.11"
default-features = false
[dev-dependencies]
no = "1"
[target.'cfg(unix)'.dependencies]
no = "1"
[package.metadata.dependencies]
no = "1"
"#;
        assert_eq!(
            declared(Language::Rust, manifest),
            ["serde 1", "anyhow 1.0", "tokio 1.40", "rand 0.8", "log ", "regex 1.11"]
        );
    }

    #[test]
    fn what_a_comment_of_a_go_mod_says_is_not_a_module() {
        let manifest = r#"
module atomis // require a.com/no v1.0.0
go 1.22
require ( // some
	a.com/one v1.0.0 // for // indirect use
	"a.com/two" v1.0.0
	// a.com/no v1.0.0
	a.com/three v1.0.0 // indirect; and more
) // the end
replace a.com/one v1.0.0 => ../one
exclude a.com/no v1.0.1
toolchain go1.22.1
require	a.com/four	v1.0.0
require(
	a.com/five v1.0.0 // indirect
)
"#;
        assert_eq!(
            declared(Language::Go, manifest),
            [
                "a.com/one v1.0.0",
                "a.com/two v1.0.0",
                "a.com/three v1.0.0 indirect",
                "a.com/four v1.0.0",
                "a.com/five v1.0.0 indirect",
            ]
        );
    }

    #[test]
    fn go_removes_by_asking_for_the_null_version() {
        assert_eq!(remove_argument(Language::Go, "example.com/x"), "example.com/x@none");
        assert_eq!(remove_argument(Language::Rust, "serde"), "serde");
    }
}
