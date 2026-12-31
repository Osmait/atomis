//! Small shared helpers: origin guard, file URLs, ids, constant-time compare.

use std::path::Path;

use rand::Rng;

/// What the Origin and Host guards allow beyond this machine's own names.
/// Read from the environment once, at startup, rather than on every
/// request the guards judge.
#[derive(Debug, Clone, Default)]
pub struct OriginConfig {
    /// NODE_ENV=production: the Vite dev origins are refused.
    pub production: bool,
    /// ATOMIS_ALLOWED_ORIGINS: the remote origins of a reverse proxy that
    /// fronts the loopback listener.
    pub remote: String,
    /// ATOMIS_DEV_ORIGIN: an extra dev origin for parallel harnesses.
    pub dev: String,
}

impl OriginConfig {
    pub fn from_env() -> Self {
        OriginConfig {
            production: std::env::var("NODE_ENV").is_ok_and(|v| v == "production"),
            remote: std::env::var("ATOMIS_ALLOWED_ORIGINS").unwrap_or_default(),
            dev: std::env::var("ATOMIS_DEV_ORIGIN").unwrap_or_default(),
        }
    }

    /// Origin guard: the server's own loopback origin, plus the Vite dev
    /// origin outside production, plus the configured extra origins.
    pub fn allows_origin(&self, origin: Option<&str>, server_port: u16) -> bool {
        valid_origin_with(origin, server_port, self.production, &self.remote, &self.dev)
    }

    /// Host guard: see [`valid_host`].
    pub fn allows_host(&self, host: Option<&str>) -> bool {
        valid_host(host, &self.remote, &self.dev)
    }
}

/// The rule itself, with the environment passed in so it stays testable
/// without mutating process-global state from parallel test threads.
fn valid_origin_with(
    origin: Option<&str>,
    server_port: u16,
    production: bool,
    remote_allowlist: &str,
    dev_allowlist: &str,
) -> bool {
    let Some(origin) = origin else { return false };
    // The three spellings of this machine: what the address bar shows depends
    // on what the user typed, and refusing `localhost` for `127.0.0.1` turns
    // into a 403 with no hint of why.
    if LOOPBACK_HOSTS
        .iter()
        .any(|host| origin == format!("http://{host}:{server_port}"))
    {
        return true;
    }
    // Remote access (`tailscale serve`, or any local reverse proxy): the page
    // origin is the proxy's name, while the proxy itself reaches this process
    // over loopback, so the listener stays unreachable from the LAN. Honoured
    // in production because that is the only mode that serves the built UI.
    if listed(remote_allowlist, origin) {
        return true;
    }
    if !production
        && LOOPBACK_HOSTS
            .iter()
            .any(|host| origin == format!("http://{host}:5173"))
    {
        return true;
    }
    if !production && listed(dev_allowlist, origin) {
        return true;
    }
    false
}

const LOOPBACK_HOSTS: [&str; 3] = ["127.0.0.1", "localhost", "[::1]"];

/// Host-header guard against DNS rebinding.
///
/// A rebound name (`evil.com` → 127.0.0.1) makes the attacker's page
/// same-origin with this server, and a same-origin GET carries no `Origin`
/// for the Origin guard to refuse. What the browser cannot forge is `Host`:
/// it always names what the address bar says. Accepting only this machine's
/// own names (any port — a proxy may sit on another one) plus the hosts of
/// the configured origins closes that road.
pub fn valid_host(host: Option<&str>, remote_allowlist: &str, dev_allowlist: &str) -> bool {
    let Some(host) = host else { return false };
    let host = host.trim();
    let name = host_without_port(host);
    if LOOPBACK_HOSTS
        .iter()
        .any(|loopback| name.eq_ignore_ascii_case(loopback))
    {
        return true;
    }
    for allowlist in [remote_allowlist, dev_allowlist] {
        for entry in allowlist.split(',') {
            let entry = entry.trim();
            if entry.is_empty() {
                continue;
            }
            let allowed = entry
                .strip_prefix("https://")
                .or_else(|| entry.strip_prefix("http://"))
                .unwrap_or(entry);
            if !allowed.is_empty()
                && (host.eq_ignore_ascii_case(allowed)
                    || name.eq_ignore_ascii_case(host_without_port(allowed)))
            {
                return true;
            }
        }
    }
    false
}

/// `[::1]:4317` → `[::1]`; `localhost:4317` → `localhost`; ports are the
/// caller's business — a reverse proxy answers on its own.
fn host_without_port(host: &str) -> &str {
    if let Some(end) = host.strip_prefix('[').and_then(|_| host.find(']')) {
        return &host[..=end];
    }
    host.rsplit_once(':').map_or(host, |(name, _)| name)
}

/// Decodes a byte stream chunk by chunk without tearing UTF-8 sequences at
/// chunk boundaries: an incomplete trailing sequence is carried into the
/// next chunk instead of becoming U+FFFD twice.
#[derive(Default)]
pub struct Utf8Carry {
    pending: Vec<u8>,
}

impl Utf8Carry {
    pub fn new() -> Self {
        Utf8Carry::default()
    }

    pub fn decode(&mut self, chunk: &[u8]) -> String {
        let joined;
        let bytes: &[u8] = if self.pending.is_empty() {
            chunk
        } else {
            self.pending.extend_from_slice(chunk);
            joined = std::mem::take(&mut self.pending);
            &joined
        };
        let mut text = String::with_capacity(bytes.len());
        let mut rest = bytes;
        loop {
            match std::str::from_utf8(rest) {
                Ok(valid) => {
                    text.push_str(valid);
                    return text;
                }
                Err(error) => {
                    let (valid, after) = rest.split_at(error.valid_up_to());
                    // Checked already: `valid_up_to` is where it stops being so.
                    text.push_str(std::str::from_utf8(valid).unwrap_or_default());
                    match error.error_len() {
                        // A truly invalid sequence: nothing more will fix it,
                        // and decoding goes on after it — a sequence split at
                        // the end of this same chunk is still carried.
                        Some(len) => {
                            text.push(char::REPLACEMENT_CHARACTER);
                            rest = &after[len..];
                        }
                        // Incomplete tail: keep it for the next chunk.
                        None => {
                            self.pending = after.to_vec();
                            return text;
                        }
                    }
                }
            }
        }
    }

    /// The stream ended: whatever is still pending can never complete.
    pub fn finish(&mut self) -> String {
        let bytes = std::mem::take(&mut self.pending);
        if bytes.is_empty() {
            String::new()
        } else {
            String::from_utf8_lossy(&bytes).into_owned()
        }
    }
}

/// How a mark starts that a runtime writes after what a line printed, and
/// with what it ends (see `languages/markers.rs`).
pub const MARK_PREFIX: &str = "\u{1e}ATOMIS_LOG:";
const MARK_END: u8 = 0x1f;
/// More than this after the prefix is no mark: the largest has a value of
/// 4 KiB.
pub const MAX_MARK: usize = 8192;

/// Counts what a program wrote, without the marks that Atomis adds to it.
/// They are three quarters of a short line, and the program does not know
/// of them.
#[derive(Default)]
pub struct TextCount {
    text: usize,
    /// Bytes of what may be a mark, from its start.
    mark: usize,
}

impl TextCount {
    /// The bytes of text up to the end of `chunk`. A mark that is not whole
    /// yet does not count; one that turns out to be no mark does.
    pub fn add(&mut self, chunk: &[u8]) -> usize {
        let prefix = MARK_PREFIX.as_bytes();
        let mut rest = chunk;
        while let Some(&byte) = rest.first() {
            if self.mark == 0 {
                let plain = rest.iter().position(|byte| *byte == prefix[0]).unwrap_or(rest.len());
                self.text += plain;
                rest = &rest[plain..];
                if !rest.is_empty() {
                    self.mark = 1;
                    rest = &rest[1..];
                }
            } else if self.mark < prefix.len() && byte != prefix[self.mark] {
                // Not taken from the rest: it can be the start of the next.
                self.text += std::mem::take(&mut self.mark);
            } else {
                rest = &rest[1..];
                self.mark += 1;
                if self.mark > prefix.len() && byte == MARK_END {
                    self.mark = 0;
                } else if self.mark > MAX_MARK {
                    self.text += std::mem::take(&mut self.mark);
                }
            }
        }
        self.text
    }
}

/// The time that this thread had the processor, for a test that looks how its
/// work grows: the clock also counts the programs that other tests compile.
#[cfg(test)]
pub fn thread_time() -> std::time::Duration {
    let mut time = libc::timespec { tv_sec: 0, tv_nsec: 0 };
    // SAFETY: `time` is a whole timespec, and the call only writes in it.
    assert_eq!(unsafe { libc::clock_gettime(libc::CLOCK_THREAD_CPUTIME_ID, &mut time) }, 0);
    std::time::Duration::new(time.tv_sec as u64, time.tv_nsec as u32)
}

#[cfg(test)]
mod text_count_tests {
    use super::*;

    fn count(chunks: &[&[u8]]) -> usize {
        let mut count = TextCount::default();
        chunks.iter().map(|chunk| count.add(chunk)).last().unwrap_or(0)
    }

    #[test]
    fn the_marks_do_not_count_wherever_a_read_ends() {
        let text = "one\n\u{1e}ATOMIS_LOG:1:4:9\u{1f}dos \u{1e}\u{1e}ATOMIS_LOG:1:4:9:3:5:k:año\u{1f}\u{1e}ATOMIS_LOX\u{1f}!".as_bytes();
        // `one\n`, `dos `, a start alone, and what is no mark.
        let expected = 4 + 4 + 1 + 13;
        assert_eq!(count(&[text]), expected);
        for at in 0..=text.len() {
            assert_eq!(count(&[&text[..at], &text[at..]]), expected, "cut at {at}");
        }
        let bytes: Vec<&[u8]> = text.chunks(1).collect();
        assert_eq!(count(&bytes), expected);
    }

    #[test]
    fn a_mark_that_never_ends_is_text() {
        let text = format!("{MARK_PREFIX}{}", "x".repeat(3 * MAX_MARK));
        assert_eq!(count(&[text.as_bytes()]), text.len());
        assert_eq!(count(&[MARK_PREFIX.as_bytes()]), 0, "not known yet");
    }
}

/// The shared secret every API call must carry, when one is configured.
///
/// Unset — the default, and how a loopback install runs — leaves the Origin
/// guard as the only check, which is what it has always been. Set it and the
/// guard stops being the whole story: the Origin of a request is not a
/// secret (it is the machine's own name), so on a network where something
/// other than your browser can reach the port, only a secret distinguishes
/// them.
pub fn take_access_token() -> Option<String> {
    take_env_secret("ATOMIS_TOKEN")
}

/// Reads a variable and removes it from this process's environment, so no
/// child process inherits it.
///
/// Must run before any other thread exists: `remove_var` races with every
/// concurrent read of the environment (it is `unsafe` from edition 2024).
fn take_env_secret(name: &str) -> Option<String> {
    let value = std::env::var(name).ok();
    std::env::remove_var(name);
    clean_secret(value)
}

/// Surrounding whitespace is a copy-paste accident; an empty value is unset.
fn clean_secret(value: Option<String>) -> Option<String> {
    value
        .map(|token| token.trim().to_string())
        .filter(|token| !token.is_empty())
}

/// `Authorization: Bearer <token>`, or the token a WebSocket carried in its
/// query string — a browser cannot set headers on a socket handshake.
pub fn token_ok(
    expected: Option<&str>,
    authorization: Option<&str>,
    query_token: Option<&str>,
) -> bool {
    let Some(expected) = expected else { return true };
    let bearer = authorization.and_then(|value| value.strip_prefix("Bearer "));
    bearer
        .or(query_token)
        .is_some_and(|presented| timing_safe_eq(presented, expected))
}

/// The interface to listen on, loopback unless ATOMIS_HOST says otherwise.
///
/// An unparseable value is refused rather than quietly falling back: the
/// fallback would be a different exposure than the operator asked for.
pub fn configured_host() -> Result<std::net::IpAddr, String> {
    let Some(raw) = std::env::var_os("ATOMIS_HOST") else {
        return Ok(std::net::IpAddr::from([127, 0, 0, 1]));
    };
    let raw = raw.to_string_lossy().trim().to_string();
    raw.parse()
        .map_err(|_| format!("ATOMIS_HOST is not an IP address: {raw}"))
}

/// Whether this server may start on `host`.
///
/// On loopback only this machine can reach it, which is the single-user
/// desktop case Atomis is built for. Anything wider is reachable by other
/// machines, and reaching this server means running code on it — so beyond
/// loopback a token stops being optional. Refusing to start is the point:
/// a warning in a log is read after the fact, if at all.
pub fn check_exposure(host: std::net::IpAddr, token: Option<&str>) -> Result<(), String> {
    if host.is_loopback() || token.is_some() {
        return Ok(());
    }
    Err(format!(
        "Refusing to listen on {host} without ATOMIS_TOKEN.\n\
         Anything that reaches this port can run code on this machine, so a\n\
         non-loopback address needs a secret. Either set one:\n\
         \n    ATOMIS_TOKEN=$(openssl rand -hex 24) ATOMIS_HOST={host} …\n\
         \nor leave the default 127.0.0.1 and put a proxy that authenticates\n\
         in front of it (Tailscale, a reverse proxy with auth)."
    ))
}

/// The gap between "it is listening" and "it works in a browser".
///
/// In production the Origin guard accepts only this process's own loopback
/// URL plus whatever `ATOMIS_ALLOWED_ORIGINS` lists, so a server reached at
/// any other name serves the page and then refuses every write on it. That
/// is a confusing way to discover an env var, so say it at startup.
pub fn origin_advice(host: std::net::IpAddr, allowlist: &str, production: bool) -> Option<String> {
    if host.is_loopback() || !production {
        return None;
    }
    if allowlist.split(',').any(|entry| !entry.trim().is_empty()) {
        return None;
    }
    Some(format!(
        "Warning: listening on {host} with no ATOMIS_ALLOWED_ORIGINS.\n\
         The page will load and every write on it will be refused, because the\n\
         only origin trusted so far is this process's own. List the address\n\
         people actually type, scheme and port included:\n\
         \n    ATOMIS_ALLOWED_ORIGINS=https://atomis.example.com\n"
    ))
}

/// Comma-separated allowlist membership. Blank entries never match, so an
/// empty variable or a stray comma cannot admit an empty `Origin` header.
fn listed(allowlist: &str, origin: &str) -> bool {
    allowlist
        .split(',')
        .map(str::trim)
        .any(|allowed| !allowed.is_empty() && allowed == origin)
}

/// Node's pathToFileURL for absolute POSIX paths: percent-encodes the WHATWG
/// path set so URIs match the Node server byte for byte on real inputs.
pub fn path_to_file_url(path: &Path) -> String {
    let mut out = String::from("file://");
    for byte in path.to_string_lossy().bytes() {
        match byte {
            b'A'..=b'Z'
            | b'a'..=b'z'
            | b'0'..=b'9'
            | b'/'
            | b'-'
            | b'.'
            | b'_'
            | b'~'
            | b'!'
            | b'$'
            | b'&'
            | b'\''
            | b'('
            | b')'
            | b'*'
            | b'+'
            | b','
            | b';'
            | b'='
            | b':'
            | b'@' => out.push(byte as char),
            _ => out.push_str(&format!("%{byte:02X}")),
        }
    }
    out
}

pub fn random_hex(bytes: usize) -> String {
    let mut buffer = vec![0u8; bytes];
    rand::rng().fill_bytes(&mut buffer);
    buffer.iter().map(|b| format!("{b:02x}")).collect()
}

pub fn random_base64url(bytes: usize) -> String {
    const ALPHABET: &[u8] = b"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_";
    let mut buffer = vec![0u8; bytes];
    rand::rng().fill_bytes(&mut buffer);
    let mut out = String::new();
    for chunk in buffer.chunks(3) {
        let b = [
            chunk[0],
            chunk.get(1).copied().unwrap_or(0),
            chunk.get(2).copied().unwrap_or(0),
        ];
        let n = ((b[0] as u32) << 16) | ((b[1] as u32) << 8) | b[2] as u32;
        out.push(ALPHABET[(n >> 18) as usize & 63] as char);
        out.push(ALPHABET[(n >> 12) as usize & 63] as char);
        if chunk.len() > 1 {
            out.push(ALPHABET[(n >> 6) as usize & 63] as char);
        }
        if chunk.len() > 2 {
            out.push(ALPHABET[n as usize & 63] as char);
        }
    }
    out
}

/// RFC 4122 v4 UUID string from random bytes (run ids).
pub fn random_uuid() -> String {
    let mut b = [0u8; 16];
    rand::rng().fill_bytes(&mut b);
    b[6] = (b[6] & 0x0f) | 0x40;
    b[8] = (b[8] & 0x3f) | 0x80;
    format!(
        "{:02x}{:02x}{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}-{:02x}{:02x}{:02x}{:02x}{:02x}{:02x}",
        b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15]
    )
}

pub fn timing_safe_eq(left: &str, right: &str) -> bool {
    if left.len() != right.len() {
        return false;
    }
    left.bytes()
        .zip(right.bytes())
        .fold(0u8, |acc, (l, r)| acc | (l ^ r))
        == 0
}

pub fn now_ms() -> u64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

/// Approximates Node's `localeCompare` (ICU root collation) for project file
/// names: punctuation (` _ - . /`) before digits before letters, lowercase
/// before uppercase at the tertiary level, shorter prefixes first.
pub fn locale_compare(left: &str, right: &str) -> std::cmp::Ordering {
    fn primary(c: char) -> (u8, u32) {
        match c {
            ' ' => (0, 0),
            '_' => (0, 1),
            '-' => (0, 2),
            '.' => (0, 3),
            '/' => (0, 4),
            '0'..='9' => (1, c as u32),
            'a'..='z' => (2, c as u32 - 'a' as u32),
            'A'..='Z' => (2, c as u32 - 'A' as u32),
            _ => (3, c as u32),
        }
    }
    fn tertiary(c: char) -> u8 {
        u8::from(c.is_ascii_uppercase())
    }
    let by_primary = left
        .chars()
        .map(primary)
        .cmp(right.chars().map(primary));
    if by_primary != std::cmp::Ordering::Equal {
        return by_primary;
    }
    left.chars()
        .map(tertiary)
        .cmp(right.chars().map(tertiary))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn locale_compare_matches_node_icu_order() {
        let mut files = vec![
            "main.zig", "main_test.py", "utils/helper.zig", "main.c", "a_b.txt",
            "input.txt", "main_test.c", "aoc/day1.zig", "main.test.ts", "A.txt",
            "a.txt", "main.ts",
        ];
        files.sort_by(|l, r| locale_compare(l, r));
        assert_eq!(
            files,
            vec![
                "a_b.txt", "a.txt", "A.txt", "aoc/day1.zig", "input.txt",
                "main_test.c", "main_test.py", "main.c", "main.test.ts",
                "main.ts", "main.zig", "utils/helper.zig",
            ]
        );
    }

    #[test]
    fn file_urls_encode_the_whatwg_path_set() {
        let url = path_to_file_url(std::path::Path::new("/tmp/atomis/a b/main.zig"));
        assert_eq!(url, "file:///tmp/atomis/a%20b/main.zig");
    }

    #[test]
    fn only_the_server_origin_passes_in_production() {
        assert!(valid_origin_with(Some("http://127.0.0.1:4317"), 4317, true, "", ""));
        assert!(!valid_origin_with(Some("http://127.0.0.1:4318"), 4317, true, "", ""));
        assert!(!valid_origin_with(Some("http://127.0.0.1:5173"), 4317, true, "", ""));
        assert!(!valid_origin_with(Some("http://evil.example"), 4317, true, "", ""));
        assert!(!valid_origin_with(None, 4317, true, "", ""));
    }

    #[test]
    fn every_loopback_spelling_is_the_server_origin() {
        // What the guard trusts is this machine, not one spelling of it: the
        // page loads the same from localhost, 127.0.0.1 and [::1].
        for origin in [
            "http://localhost:4317",
            "http://[::1]:4317",
            "http://127.0.0.1:4317",
        ] {
            assert!(valid_origin_with(Some(origin), 4317, true, "", ""), "{origin}");
        }
        assert!(valid_origin_with(Some("http://localhost:5173"), 4317, false, "", ""));
        assert!(!valid_origin_with(Some("http://localhost:5173"), 4317, true, "", ""));
        assert!(!valid_origin_with(Some("http://localhost:4318"), 4317, true, "", ""));
        // Only plain http reaches the loopback listener; a spoofed scheme is
        // not this machine.
        assert!(!valid_origin_with(Some("https://localhost:4317"), 4317, true, "", ""));
    }

    #[test]
    fn a_rebound_host_never_passes_the_host_guard() {
        // DNS rebinding presents Host: evil.com while resolving here; the
        // browser never lies about Host, so refusing foreign names closes it.
        assert!(!valid_host(Some("evil.com:4317"), "", ""));
        assert!(!valid_host(Some("evil.com"), "", ""));
        assert!(!valid_host(None, "", ""));
        assert!(!valid_host(Some(""), "", ""));
        for host in [
            "127.0.0.1:4317",
            "localhost:4317",
            "LOCALHOST:4317",
            "localhost",
            "[::1]:4317",
            "[::1]",
            // The dev proxy forwards the browser's Host untouched.
            "127.0.0.1:5173",
            "localhost:5173",
        ] {
            assert!(valid_host(Some(host), "", ""), "{host}");
        }
    }

    #[test]
    fn allowed_origins_admit_their_hosts() {
        let remote = "https://cachyos.tailnet.ts.net";
        assert!(valid_host(Some("cachyos.tailnet.ts.net"), remote, ""));
        assert!(valid_host(Some("cachyos.tailnet.ts.net:443"), remote, ""));
        assert!(!valid_host(Some("other.tailnet.ts.net"), remote, ""));
        // A dev harness origin carries its port in the entry.
        assert!(valid_host(Some("dev.local:5199"), "", "http://dev.local:5199"));
        assert!(valid_host(Some("dev.local"), "", "http://dev.local:5199"));
    }

    #[test]
    fn utf8_carry_joins_sequences_split_between_chunks() {
        let mut carry = Utf8Carry::new();
        let text = "año señor 🎉".as_bytes();
        // Split inside the ñ (2 bytes) and inside the emoji (4 bytes).
        let mut decoded = String::new();
        for chunk in [&text[..2], &text[2..12], &text[12..14], &text[14..]] {
            decoded.push_str(&carry.decode(chunk));
        }
        decoded.push_str(&carry.finish());
        assert_eq!(decoded, "año señor 🎉");
        assert!(!decoded.contains('\u{FFFD}'));
    }

    #[test]
    fn utf8_carry_still_reports_truly_invalid_bytes() {
        let mut carry = Utf8Carry::new();
        assert_eq!(carry.decode(&[b'a', 0xFF, b'b']), "a\u{FFFD}b");
        // A tail that never completes surfaces at finish, not silently.
        assert_eq!(carry.decode(&[0xC3]), "");
        assert_eq!(carry.finish(), "\u{FFFD}");
        assert_eq!(carry.finish(), "");
    }

    #[test]
    fn utf8_carry_keeps_a_split_sequence_after_an_invalid_byte() {
        // The invalid byte used to send the whole chunk through the lossy
        // path, the incomplete € with it: two U+FFFD for one character.
        let mut carry = Utf8Carry::new();
        let euro = "€".as_bytes();
        let mut decoded = carry.decode(&[b'a', 0xFF, b'b', euro[0], euro[1]]);
        decoded.push_str(&carry.decode(&[euro[2], b'c']));
        decoded.push_str(&carry.finish());
        assert_eq!(decoded, "a\u{FFFD}b€c");
        // Invalid runs are replaced as the lossy decoder does, one U+FFFD
        // per maximal invalid sequence.
        let bytes = [0xF0, 0x9F, b'x', 0xFF, 0xFE, b'y'];
        assert_eq!(Utf8Carry::new().decode(&bytes), String::from_utf8_lossy(&bytes));
    }

    #[test]
    fn dev_origins_are_refused_once_production_is_set() {
        let dev = "http://127.0.0.1:5199";
        assert!(valid_origin_with(Some(dev), 4317, false, "", dev));
        assert!(valid_origin_with(Some("http://127.0.0.1:5173"), 4317, false, "", ""));
        assert!(!valid_origin_with(Some(dev), 4317, true, "", dev));
    }

    #[test]
    fn remote_origins_hold_in_production_and_accept_a_list() {
        let list = "https://cachyos.tailnet.ts.net, http://cachyos.tailnet.ts.net";
        assert!(valid_origin_with(
            Some("https://cachyos.tailnet.ts.net"),
            4317,
            true,
            list,
            "",
        ));
        assert!(valid_origin_with(
            Some("http://cachyos.tailnet.ts.net"),
            4317,
            true,
            list,
            "",
        ));
        // Neighbouring names on the same tailnet are not the allowed one.
        assert!(!valid_origin_with(
            Some("https://other.tailnet.ts.net"),
            4317,
            true,
            list,
            "",
        ));
    }

    #[test]
    fn a_blank_allowlist_entry_never_admits_a_blank_origin() {
        assert!(!valid_origin_with(Some(""), 4317, true, "", ""));
        assert!(!valid_origin_with(Some(""), 4317, true, "https://a.ts.net,", ""));
        assert!(!valid_origin_with(Some("   "), 4317, true, " , ", ""));
        assert!(!valid_origin_with(Some("null"), 4317, true, "", ""));
    }

    #[test]
    fn without_a_configured_token_everything_passes() {
        assert!(token_ok(None, None, None));
        assert!(token_ok(None, Some("Bearer whatever"), None));
    }

    #[test]
    fn a_configured_token_is_required_and_compared_whole() {
        let expected = Some("s3cret");
        assert!(token_ok(expected, Some("Bearer s3cret"), None));
        // A socket handshake cannot set headers, so the query carries it.
        assert!(token_ok(expected, None, Some("s3cret")));
        assert!(!token_ok(expected, None, None));
        assert!(!token_ok(expected, Some("Bearer s3cre"), None));
        assert!(!token_ok(expected, Some("Bearer s3crett"), None));
        // The scheme is part of the contract; a bare value is not accepted.
        assert!(!token_ok(expected, Some("s3cret"), None));
        assert!(!token_ok(expected, None, Some("wrong")));
    }

    // `take_env_secret` itself mutates the process environment, which is
    // only sound before other threads exist — never inside the parallel
    // test harness. Its removal is one `remove_var`; the cleaning is here.
    #[test]
    fn a_secret_is_trimmed_and_an_empty_one_is_unset() {
        assert_eq!(clean_secret(Some("  s3cret \n".into())).as_deref(), Some("s3cret"));
        assert_eq!(clean_secret(Some(" \t".into())), None);
        assert_eq!(clean_secret(None), None);
    }

    #[test]
    fn loopback_needs_no_token_and_anything_wider_does() {
        let loopback = std::net::IpAddr::from([127, 0, 0, 1]);
        let all = std::net::IpAddr::from([0, 0, 0, 0]);
        let lan = std::net::IpAddr::from([192, 168, 1, 10]);
        assert!(check_exposure(loopback, None).is_ok());
        assert!(check_exposure(loopback, Some("s")).is_ok());
        // Reaching this server means running code on it.
        assert!(check_exposure(all, None).is_err());
        assert!(check_exposure(lan, None).is_err());
        assert!(check_exposure(all, Some("s")).is_ok());
        assert!(check_exposure(lan, Some("s")).is_ok());
    }

    #[test]
    fn the_refusal_says_what_to_do_about_it() {
        let message = check_exposure(std::net::IpAddr::from([0, 0, 0, 0]), None)
            .expect_err("must refuse");
        assert!(message.contains("ATOMIS_TOKEN"), "names the variable");
        assert!(message.contains("127.0.0.1"), "offers the safe default");
    }

    #[test]
    fn ipv6_loopback_counts_as_loopback() {
        let localhost6: std::net::IpAddr = "::1".parse().expect("valid");
        assert!(check_exposure(localhost6, None).is_ok());
    }

    #[test]
    fn timing_safe_eq_compares_full_strings() {
        assert!(timing_safe_eq("abc", "abc"));
        assert!(!timing_safe_eq("abc", "abd"));
        assert!(!timing_safe_eq("abc", "abcd"));
    }

    #[test]
    fn origin_advice_warns_only_when_it_would_bite() {
        let public = std::net::IpAddr::from([0, 0, 0, 0]);
        let local = std::net::IpAddr::from([127, 0, 0, 1]);
        assert!(origin_advice(public, "", true).is_some());
        // Loopback is reached at the origin the guard already trusts.
        assert!(origin_advice(local, "", true).is_none());
        // Development trusts the Vite origin, so the page works regardless.
        assert!(origin_advice(public, "", false).is_none());
        assert!(origin_advice(public, "https://atomis.example.com", true).is_none());
        // A variable holding nothing but separators is still empty.
        assert!(origin_advice(public, " , ", true).is_some());
    }
}
