//! Optional OS sandbox for the processes a session spawns (compilers,
//! instrumenters and the user's program alike).
//!
//! Linux implementation: a Landlock ruleset built in the PARENT (allocation
//! is safe there) whose file descriptor is handed to the child, which only
//! issues two syscalls between fork and exec — `prctl(PR_SET_NO_NEW_PRIVS)`
//! and `landlock_restrict_self`. Building the ruleset after fork would
//! allocate, which can deadlock in a multi-threaded process.
//!
//! The policy is an allowlist: read+execute on toolchains and system paths,
//! read+write on the session workspace only, and — where the kernel
//! supports it (ABI 4+, Linux 6.7) — no TCP. Everything else (the user's
//! home, other sessions, /etc secrets) is invisible.
//!
//! Known gap: Landlock's network rules only cover TCP bind and connect, so
//! UDP (DNS included) is NOT restricted; closing that needs a seccomp
//! filter. It raises the bar a lot; it is not a virtual machine. Kernel
//! bugs and side channels are out of scope.

use std::path::{Path, PathBuf};

/// What the running kernel can actually enforce.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SandboxSupport {
    /// Filesystem allowlist plus TCP denial (Landlock ABI 4+).
    FilesAndNetwork,
    /// Filesystem allowlist only (Landlock ABI 1-3).
    FilesOnly,
    /// No enforcement available.
    Unsupported,
}

impl SandboxSupport {
    pub fn as_str(self) -> &'static str {
        match self {
            SandboxSupport::FilesAndNetwork => "files+network",
            SandboxSupport::FilesOnly => "files",
            SandboxSupport::Unsupported => "unsupported",
        }
    }

    pub fn available(self) -> bool {
        self != SandboxSupport::Unsupported
    }
}

/// Landlock ABI level of the running kernel (0 when unavailable).
#[cfg(target_os = "linux")]
fn landlock_abi() -> i64 {
    // create_ruleset(NULL, 0, LANDLOCK_CREATE_RULESET_VERSION) reports the
    // supported ABI without creating anything.
    // SAFETY: with a null attribute pointer and size 0 the kernel reads no
    // memory of ours; the result is a plain integer.
    let abi = unsafe {
        libc::syscall(
            libc::SYS_landlock_create_ruleset,
            std::ptr::null::<libc::c_void>(),
            0usize,
            1u32,
        )
    };
    abi.max(0)
}

#[cfg(not(target_os = "linux"))]
fn landlock_abi() -> i64 {
    0
}

pub fn detect_support() -> SandboxSupport {
    static CACHED: std::sync::OnceLock<SandboxSupport> = std::sync::OnceLock::new();
    *CACHED.get_or_init(|| match landlock_abi() {
        0 => SandboxSupport::Unsupported,
        1..=3 => SandboxSupport::FilesOnly,
        _ => SandboxSupport::FilesAndNetwork,
    })
}

/// Paths a sandboxed process may touch. Built per session; the same policy
/// is reused for every process that session spawns.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SandboxPolicy {
    /// The session workspace: the only writable tree.
    pub workspace: PathBuf,
    /// Full access (the workspace and anything else the session may write).
    pub read_write: Vec<PathBuf>,
    /// Read and execute (toolchains, shared libraries, our runtime templates).
    pub read_only: Vec<PathBuf>,
    /// Character devices every toolchain writes to (`/dev/null` above all).
    /// Granted read+write on the FILE only, so the rest of /dev — raw disks
    /// included — stays invisible.
    pub devices: Vec<PathBuf>,
    /// The real user home, kept so toolchain roots can still be pointed at.
    pub home: Option<PathBuf>,
    /// What the process may do with the network. Binding is denied in
    /// every mode, except on `listen`.
    pub network: NetworkAccess,
    /// The one TCP port a program run as a server may listen on — the
    /// session's own. Any other bind, port 0 included, stays denied.
    pub listen: Option<u16>,
}

/// Outbound network a sandboxed process is granted.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum NetworkAccess {
    /// No TCP at all — the default for everything Atomis runs.
    None,
    /// Outbound TCP to these ports only, for dependency installs.
    Ports(Vec<u16>),
    /// Any outbound TCP, for user code that asks for it. Listening stays
    /// denied, so a program can call an API but never accept a connection.
    Outbound,
}

/// System locations every toolchain needs to exec and load libraries from.
const SYSTEM_READ_ONLY: &[&str] = &[
    "/usr", "/bin", "/sbin", "/lib", "/lib64", "/opt", "/etc", "/nix", "/var/lib", "/proc", "/sys",
];

/// The character devices a build pipeline legitimately writes to. `/dev`
/// itself is never granted: raw block devices must stay out of reach.
const DEVICES: &[&str] = &[
    "/dev/null",
    "/dev/zero",
    "/dev/full",
    "/dev/random",
    "/dev/urandom",
    "/dev/tty",
];

/// Per-user toolchain homes (rustup, cargo, go, zig managers, pyenv…).
const HOME_READ_ONLY: &[&str] = &[
    ".cargo", ".rustup", ".zvm", ".zig", "go", ".local", ".pyenv", ".nvm", ".volta", ".asdf",
    ".cache",
];

/// Where the compiler cache shared by every session lives:
/// `$XDG_CACHE_HOME/atomis/toolchains`, falling back to `~/.cache`.
/// Overridable with ATOMIS_TOOLCHAIN_CACHE for tests and packaged builds.
pub fn toolchain_cache_root() -> PathBuf {
    if let Some(explicit) = std::env::var_os("ATOMIS_TOOLCHAIN_CACHE") {
        return PathBuf::from(explicit);
    }
    std::env::var_os("XDG_CACHE_HOME")
        .map(PathBuf::from)
        .or_else(|| {
            std::env::var_os("HOME")
                .map(PathBuf::from)
                .map(|home| home.join(".cache"))
        })
        .unwrap_or_else(std::env::temp_dir)
        .join("atomis/toolchains")
}

/// Assembles the allowlist for one session. The only path touched here is
/// the shared compiler cache, which has to exist to be granted; `prepare`
/// filters out the rest if they do not.
pub fn policy_for(workspace: &Path, project_root: &Path, home: Option<&Path>) -> SandboxPolicy {
    let mut read_only: Vec<PathBuf> = SYSTEM_READ_ONLY.iter().map(PathBuf::from).collect();
    read_only.push(project_root.to_path_buf());
    if let Some(home) = home {
        for entry in HOME_READ_ONLY {
            read_only.push(home.join(entry));
        }
    }
    let mut read_write = vec![workspace.to_path_buf()];
    let cache = toolchain_cache_root();
    if std::fs::create_dir_all(&cache).is_ok() {
        read_write.push(cache);
    }
    SandboxPolicy {
        workspace: workspace.to_path_buf(),
        read_write,
        read_only,
        devices: DEVICES.iter().map(PathBuf::from).collect(),
        home: home.map(Path::to_path_buf),
        network: NetworkAccess::None,
        listen: None,
    }
}

/// Resolves `program` the way exec will: an absolute or relative path as
/// given, a bare name through PATH. Symlinks are followed, because what the
/// ruleset must name is the file the kernel ends up opening.
fn resolve_program(program: &str) -> Option<PathBuf> {
    let direct = Path::new(program);
    if direct.components().count() > 1 {
        return direct.canonicalize().ok();
    }
    std::env::var_os("PATH").and_then(|paths| {
        std::env::split_paths(&paths)
            .map(|dir| dir.join(program))
            .find_map(|candidate| candidate.canonicalize().ok())
    })
}

/// Whether a command is there, without running it.
pub fn is_installed(program: &str) -> bool {
    resolve_program(program).is_some()
}

/// The same policy, plus read+execute on the directory the program lives
/// in.
///
/// The allowlist above covers toolchains installed by a package manager or
/// by the usual per-user managers, and misses every other arrangement — a
/// tarball unpacked into a scratch directory, which is exactly how CI
/// runners install Zig. The failure is silent and unhelpful: exec is denied,
/// so the build dies in milliseconds with nothing on stderr. Granting the
/// directory of whatever we are about to run costs nothing and covers every
/// layout, including the `lib/` sitting next to the binary that Zig, Go and
/// clang all read their standard library from.
///
/// Never for a program that lives where the sandboxed code can write: a
/// binary the session built needs no grant (its directory is already
/// writable), and resolving the link a leftover process can swap at that
/// path would let it choose what gets granted — `~/.ssh` at the
/// `canonicalize`, its own script at the `execve`.
pub fn with_program(policy: &SandboxPolicy, program: &str) -> SandboxPolicy {
    let given = Path::new(program);
    let writable = |path: &Path| policy.read_write.iter().any(|allowed| path.starts_with(allowed));
    if given.components().count() > 1 && (writable(given) || given.canonicalize().is_ok_and(|real| writable(&real))) {
        return policy.clone();
    }
    let Some(directory) = resolve_program(program).and_then(|path| path.parent().map(Path::to_path_buf))
    else {
        return policy.clone();
    };
    // A toolchain laid out as `<prefix>/bin/thing` keeps its standard
    // library in `<prefix>/lib` (Zig, Go and clang all do), so the prefix is
    // what has to be reachable — but never when the prefix is the home
    // itself, which would hand over everything a `~/bin` user owns.
    let grant = match directory.file_name() {
        Some(name) if name == "bin" => match directory.parent() {
            Some(prefix)
                if prefix.parent().is_some()
                    && policy.home.as_deref() != Some(prefix) =>
            {
                prefix.to_path_buf()
            }
            _ => directory,
        },
        _ => directory,
    };
    if policy
        .read_only
        .iter()
        .any(|allowed| grant.starts_with(allowed))
    {
        return policy.clone();
    }
    // A grant is a whole tree: never one that contains the home, the temp
    // directory (every session's workspace lives there) or the filesystem
    // root, whatever layout led to it.
    let too_wide = grant.parent().is_none()
        || policy.home.as_deref().is_some_and(|home| home.starts_with(&grant))
        || std::env::temp_dir().canonicalize().is_ok_and(|temp| temp.starts_with(&grant));
    if too_wide {
        return policy.clone();
    }
    let mut next = policy.clone();
    next.read_only.push(grant);
    next
}

/// The same policy with the shared toolchain cache readable but no longer
/// writable: what every spawn that runs the user's own code gets — the
/// program, its tests, a dependency install.
///
/// The cache is shared between sessions and keyed by input hashes, and
/// neither Go nor Zig re-hashes an entry on read. Writable, one pasted
/// project could replace the cached `fmt` archive (or Zig's compiled
/// standard library) and every later program in every workspace would run
/// its code. Only the toolchains themselves, compiling, still write it.
pub fn without_shared_cache_writes(policy: &SandboxPolicy) -> SandboxPolicy {
    let cache = toolchain_cache_root();
    let (shared, own): (Vec<PathBuf>, Vec<PathBuf>) =
        policy.read_write.iter().cloned().partition(|path| path.starts_with(&cache));
    let mut next = policy.clone();
    next.read_write = own;
    next.read_only.extend(shared);
    next
}

/// What resolving a hostname needs, beyond the network itself.
///
/// On a systemd system `/etc/resolv.conf` is a symlink into `/run`, and the
/// `resolve` nsswitch module talks to resolved over a socket in the same
/// directory — so a process allowed to use the network still cannot look up
/// a name without these, and the error it reports is "Could not resolve
/// host", which reads like the network being down. Granted only when the
/// policy opens the network at all.
const RESOLVER_PATHS: &[&str] = &[
    "/run/systemd/resolve",
    "/run/resolvconf",
    "/run/nscd",
    "/run/dbus/system_bus_socket",
];

/// Adds the resolver paths to a policy that has just been given network
/// access. Connecting to a pathname Unix socket needs `ResolveUnix` (ABI 9),
/// which only the writable rules carry, so these go in with the writable
/// paths; `prepare` drops whichever do not exist. Every other socket on the
/// machine — the user's D-Bus session bus, which can start any process
/// outside the sandbox, included — stays out of reach on kernels that
/// mediate it.
fn with_resolver(mut policy: SandboxPolicy) -> SandboxPolicy {
    for path in RESOLVER_PATHS {
        policy.read_write.push(PathBuf::from(path));
    }
    policy
}

/// Ports a dependency fetch needs: HTTPS, plus plain HTTP for the
/// redirects some registries still serve.
pub const FETCH_PORTS: &[u16] = &[443, 80];

/// The same policy with outbound HTTPS opened, for the one step that needs
/// it: installing dependencies. Everything else — the filesystem, binding a
/// port, every other port — stays exactly as restricted.
pub fn with_fetch_network(policy: &SandboxPolicy) -> SandboxPolicy {
    with_resolver(SandboxPolicy {
        network: NetworkAccess::Ports(FETCH_PORTS.to_vec()),
        ..policy.clone()
    })
}

/// The same policy with outbound TCP opened for the program itself, which
/// is what "Allow network" grants: HTTP clients work, the filesystem stays
/// confined to the workspace, and nothing can listen.
pub fn with_outbound_network(policy: &SandboxPolicy) -> SandboxPolicy {
    with_resolver(SandboxPolicy {
        network: NetworkAccess::Outbound,
        ..policy.clone()
    })
}

/// The same policy, letting the program listen on `port` and on no other:
/// what running it as a server grants. Connections reach it through the
/// Atomis proxy; what it may call out to is still `network`'s business.
pub fn with_listen_port(policy: &SandboxPolicy, port: u16) -> SandboxPolicy {
    SandboxPolicy {
        listen: Some(port),
        ..policy.clone()
    }
}

/// Environment that keeps toolchains from needing anything outside the
/// workspace. Without it zig, cargo and friends try to write their global
/// caches under the (read-only) user home and fail. Applied before the
/// runner's own variables, so a runner can still override any of them.
pub fn child_env(policy: &SandboxPolicy) -> Vec<(String, String)> {
    let at = |name: &str| {
        policy
            .workspace
            .join(name)
            .to_string_lossy()
            .into_owned()
    };
    // Only granted when the policy actually allows writing there.
    let shared = {
        let cache = toolchain_cache_root();
        policy
            .read_write
            .iter()
            .any(|allowed| cache.starts_with(allowed))
            .then_some(cache)
    };
    let mut env = vec![
        // A private HOME catches every stray ~/.something write.
        ("HOME".to_string(), at("")),
        ("XDG_CACHE_HOME".to_string(), at(".cache")),
        ("TMPDIR".to_string(), at(".tmp")),
        // Zig's global cache is the one that has to outlive a session: it
        // holds the compiled standard library, and rebuilding it costs
        // every new session about three seconds — on a slow machine, much
        // more. It is content-addressed and derived from the user's own
        // code, so it is shared between sessions of the same user; nothing
        // that reads it can reach past the sandbox either way.
        (
            "ZIG_GLOBAL_CACHE_DIR".to_string(),
            shared
                .as_ref()
                .map(|root| root.join("zig").to_string_lossy().into_owned())
                .unwrap_or_else(|| at(".zig-global-cache")),
        ),
        ("ZIG_LOCAL_CACHE_DIR".to_string(), at(".zig-cache")),
        ("CARGO_HOME".to_string(), at(".cargo-home")),
        ("GOPATH".to_string(), at(".gopath")),
        ("GOMODCACHE".to_string(), at(".gomodcache")),
        ("PYTHONPYCACHEPREFIX".to_string(), at(".pycache")),
        // Caches a tool reads from its own variable before XDG_CACHE_HOME.
        // Set here so one inherited from the server's environment (CI's
        // setup-uv sets UV_CACHE_DIR) cannot point outside the sandbox and
        // fail every install. The values are where they land by default.
        ("UV_CACHE_DIR".to_string(), at(".cache/uv")),
        ("GOCACHE".to_string(), at(".cache/go-build")),
        ("npm_config_cache".to_string(), at(".npm")),
    ];
    if let Some(rustup) = rustup_home(policy.home.as_deref(), std::env::var_os("RUSTUP_HOME").as_deref()) {
        env.push(("RUSTUP_HOME".to_string(), rustup));
    }
    env
}

/// HOME moved, so rustup can no longer find its toolchains by default: point
/// it at the real home's — unless RUSTUP_HOME already says where they are,
/// which the child inherits as it is. The Docker image keeps them in
/// /usr/local/rustup; overriding that sent every Rust build in the container
/// looking for a /home/atomis/.rustup it could not create.
fn rustup_home(home: Option<&Path>, configured: Option<&std::ffi::OsStr>) -> Option<String> {
    if configured.is_some_and(|value| !value.is_empty()) {
        return None;
    }
    home.map(|home| home.join(".rustup").to_string_lossy().into_owned())
}

#[cfg(target_os = "linux")]
mod imp {
    use super::{NetworkAccess, SandboxPolicy, SandboxSupport};
    use landlock::{
        path_beneath_rules, Access, AccessFs, AccessNet, CompatLevel, Compatible, NetPort, Ruleset,
        RulesetAttr, RulesetCreatedAttr, RulesetError, Scope, ABI,
    };
    use std::os::fd::{AsRawFd, OwnedFd};

    /// The newest ABI this code was written and tested against. Requested
    /// best-effort, so an older kernel enforces what it knows and drops the
    /// rest: pinning an older level would leave open what newer kernels can
    /// close — Unix sockets (ABI 9), abstract sockets and signals (ABI 6).
    const ABI_TARGET: ABI = ABI::V10;

    /// Builds the ruleset in the parent and returns its file descriptor.
    /// `None` means "nothing to enforce" (unsupported kernel).
    pub fn prepare(
        policy: &SandboxPolicy,
        support: SandboxSupport,
    ) -> Result<Option<OwnedFd>, String> {
        if !support.available() {
            return Ok(None);
        }
        let abi = ABI_TARGET;
        let existing = |paths: &[std::path::PathBuf]| -> Vec<std::path::PathBuf> {
            paths.iter().filter(|path| path.exists()).cloned().collect()
        };
        // Best effort: on kernels below the requested ABI the unsupported
        // access rights are dropped instead of failing the whole ruleset.
        let mut ruleset = Ruleset::default()
            .set_compatibility(CompatLevel::BestEffort)
            .handle_access(AccessFs::from_all(abi))
            .map_err(|error| error.to_string())?
            // No signals to processes outside the sandbox (the server, the
            // user's shell) and no abstract Unix sockets created outside it
            // (an X server, a session bus).
            .scope(Scope::from_all(abi))
            .map_err(|error| error.to_string())?;
        // Handling an access with no rule denies it. Outbound access is
        // therefore granted by NOT handling ConnectTcp at all, while
        // BindTcp stays handled and ruleless in every mode.
        let mut connect_ports: Vec<u16> = Vec::new();
        if support == SandboxSupport::FilesAndNetwork {
            let handled = match &policy.network {
                NetworkAccess::Outbound => AccessNet::BindTcp.into(),
                // TCP only: a dependency fetch has to look names up, and
                // outside systemd-resolved (a container) that is UDP to
                // whatever resolv.conf names.
                NetworkAccess::Ports(ports) => {
                    connect_ports = ports.clone();
                    AccessNet::BindTcp | AccessNet::ConnectTcp
                }
                // Everything the kernel mediates: TCP, and UDP from ABI 10.
                NetworkAccess::None => AccessNet::from_all(abi),
            };
            ruleset = ruleset
                .handle_access(handled)
                .map_err(|error| error.to_string())?;
        }
        let created = ruleset
            .create()
            .map_err(|error| error.to_string())?
            .add_rules(path_beneath_rules(
                existing(&policy.read_write),
                AccessFs::from_all(abi),
            ))
            .map_err(|error| error.to_string())?
            .add_rules(path_beneath_rules(
                existing(&policy.read_only),
                AccessFs::from_read(abi),
            ))
            .map_err(|error| error.to_string())?
            .add_rules(path_beneath_rules(
                existing(&policy.devices),
                AccessFs::ReadFile | AccessFs::WriteFile | AccessFs::Truncate | AccessFs::IoctlDev,
            ))
            .map_err(|error| error.to_string())?
            // Only the listed ports, and only outbound: AccessNet::BindTcp
            // stays handled with no rule, so nothing can listen…
            .add_rules(
                connect_ports
                    .iter()
                    .map(|port| Ok(NetPort::new(*port, AccessNet::ConnectTcp))),
            )
            .map_err(|error: RulesetError| error.to_string())?
            // …except a server, on its one port. BindTcp is handled in every
            // network mode above, so this rule is the only bind there is.
            .add_rules(
                policy
                    .listen
                    .iter()
                    .filter(|_| support == SandboxSupport::FilesAndNetwork)
                    .map(|port| Ok(NetPort::new(*port, AccessNet::BindTcp))),
            )
            .map_err(|error: RulesetError| error.to_string())?;
        // No network rules are added, so with AccessNet handled every TCP
        // bind and connect is denied (UDP is outside Landlock's scope).
        let fd: Option<OwnedFd> = created.into();
        Ok(fd)
    }

    /// Child side: the only two syscalls issued between fork and exec.
    /// Must stay allocation free — malloc after fork can deadlock.
    pub fn restrict(fd: &OwnedFd) -> std::io::Result<()> {
        // SAFETY: plain syscalls with no shared state; both are
        // async-signal-safe and the fd outlives the call.
        unsafe {
            if libc::prctl(libc::PR_SET_NO_NEW_PRIVS, 1, 0, 0, 0) != 0 {
                return Err(std::io::Error::last_os_error());
            }
            if libc::syscall(libc::SYS_landlock_restrict_self, fd.as_raw_fd(), 0) != 0 {
                return Err(std::io::Error::last_os_error());
            }
        }
        Ok(())
    }
}

#[cfg(not(target_os = "linux"))]
mod imp {
    use super::{SandboxPolicy, SandboxSupport};
    use std::os::fd::OwnedFd;

    pub fn prepare(
        _policy: &SandboxPolicy,
        _support: SandboxSupport,
    ) -> Result<Option<OwnedFd>, String> {
        Ok(None)
    }

    pub fn restrict(_fd: &OwnedFd) -> std::io::Result<()> {
        Ok(())
    }
}

pub use imp::{prepare, restrict};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn policy_grants_the_workspace_and_toolchains_only() {
        let policy = policy_for(
            Path::new("/tmp/atomis/abc"),
            Path::new("/srv/atomis"),
            Some(Path::new("/home/dev")),
        );
        // The workspace, plus the compiler cache every session shares.
        assert_eq!(policy.read_write[0], PathBuf::from("/tmp/atomis/abc"));
        assert_eq!(policy.workspace, PathBuf::from("/tmp/atomis/abc"));
        let cache = &policy.read_write[1];
        assert!(cache.ends_with("atomis/toolchains"));
        assert!(!cache.starts_with("/tmp/atomis/abc"));
        assert_eq!(policy.read_write.len(), 2);
        // The project root ships instrumenters, runtimes and templates.
        assert!(policy.read_only.contains(&PathBuf::from("/srv/atomis")));
        assert!(policy.read_only.contains(&PathBuf::from("/home/dev/.cargo")));
        assert!(policy.read_only.contains(&PathBuf::from("/usr")));
        // Toolchains write to /dev/null, but /dev itself stays closed so
        // raw block devices are unreachable.
        assert!(policy.devices.contains(&PathBuf::from("/dev/null")));
        assert!(!policy.read_only.contains(&PathBuf::from("/dev")));
        // The home itself is never readable: only the toolchain subtrees.
        assert!(!policy.read_only.contains(&PathBuf::from("/home/dev")));
        // Nor is another session's workspace.
        assert!(!policy.read_only.contains(&PathBuf::from("/tmp/atomis")));
    }

    #[test]
    fn policy_without_a_home_still_covers_system_paths() {
        let policy = policy_for(Path::new("/w"), Path::new("/root"), None);
        assert!(policy.read_only.contains(&PathBuf::from("/usr")));
        assert!(policy
            .read_only
            .iter()
            .all(|path| !path.starts_with("/home")));
    }

    /// Runs `argv` under the policy and reports whether it exited zero.
    #[cfg(target_os = "linux")]
    fn run_sandboxed(policy: &SandboxPolicy, argv: &[&str]) -> bool {
        use std::os::unix::process::CommandExt;
        let support = detect_support();
        let Ok(Some(fd)) = prepare(policy, support) else {
            return true;
        };
        let mut command = std::process::Command::new(argv[0]);
        command.args(&argv[1..]);
        command.stdout(std::process::Stdio::null());
        command.stderr(std::process::Stdio::null());
        // SAFETY: `restrict` is the allocation-free child half, safe to run
        // between fork and exec; the ruleset fd is moved into the hook.
        unsafe {
            command.pre_exec(move || restrict(&fd));
        }
        command
            .status()
            .map(|status| status.success())
            .unwrap_or(false)
    }

    /// A toolchain unpacked outside every allowlisted prefix — how CI
    /// runners install Zig, and how anyone using a tarball installs
    /// anything — must still be runnable, or the build dies in
    /// milliseconds with nothing on stderr to say why.
    #[test]
    #[cfg(target_os = "linux")]
    fn a_toolchain_outside_the_allowlist_can_still_be_executed() {
        if !detect_support().available() {
            eprintln!("landlock unavailable: skipping enforcement test");
            return;
        }
        let root = std::env::temp_dir().join(format!(
            "atomis-toolchain-test-{}",
            std::process::id()
        ));
        let toolchain = root.join("some-lang-1.2.3");
        std::fs::create_dir_all(&toolchain).expect("toolchain dir");
        let program = toolchain.join("lang");
        std::fs::copy("/bin/true", &program).expect("copy");
        let mut permissions =
            std::fs::metadata(&program).expect("metadata").permissions();
        std::os::unix::fs::PermissionsExt::set_mode(&mut permissions, 0o755);
        std::fs::set_permissions(&program, permissions).expect("chmod");
        let workspace = root.join("workspace");
        std::fs::create_dir_all(&workspace).expect("workspace");

        let policy = policy_for(&workspace, Path::new("/nonexistent"), None);
        let path = program.to_string_lossy().into_owned();
        assert!(
            !run_sandboxed(&policy, &[&path]),
            "the bare policy should not reach a toolchain it never heard of"
        );
        let granted = with_program(&policy, &path);
        assert!(
            run_sandboxed(&granted, &[&path]),
            "granting the program's own directory should make it runnable"
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    /// Opening the network is useless if a name cannot be looked up, and
    /// the failure reads like the network being down rather than like a
    /// sandbox denial — so the resolver's runtime paths come with it, and
    /// only with it.
    #[test]
    fn the_resolver_is_reachable_only_once_the_network_opens() {
        let base = policy_for(
            Path::new("/tmp/atomis/abc"),
            Path::new("/srv"),
            Some(Path::new("/home/dev")),
        );
        let resolved = Path::new("/run/systemd/resolve");
        assert!(!base.read_write.iter().any(|path| path == resolved));

        for opened in [with_fetch_network(&base), with_outbound_network(&base)] {
            assert!(
                opened.read_write.iter().any(|path| path == resolved),
                "a policy with network must be able to resolve names"
            );
            // The workspace is still the first writable path, and nothing
            // outside the resolver's runtime dirs came along.
            assert_eq!(opened.read_write[0], PathBuf::from("/tmp/atomis/abc"));
            assert!(!opened.read_write.iter().any(|path| path == Path::new("/run")));
        }
    }

    /// A binary the session built lives in its workspace, where a leftover
    /// process can swap it for a link between the grant and the exec; it
    /// must never decide what gets granted.
    #[test]
    fn a_program_in_the_workspace_grants_nothing() {
        let root = std::env::temp_dir().join(format!("atomis-with-program-{}", std::process::id()));
        let workspace = root.join("ws");
        let secret = root.join("home/.ssh");
        std::fs::create_dir_all(workspace.join("target/debug")).expect("ws");
        std::fs::create_dir_all(&secret).expect("secret");
        std::fs::write(secret.join("id"), "x").expect("id");
        let binary = workspace.join("target/debug/atomis-session");
        std::os::unix::fs::symlink(secret.join("id"), &binary).expect("link");
        let policy = policy_for(&workspace, Path::new("/nonexistent"), None);
        let granted = with_program(&policy, &binary.to_string_lossy());
        assert_eq!(granted, policy, "nothing outside the workspace may be granted");
        // Nor a grant wide enough to hold the temp directory.
        let wide = with_program(&policy, "/bin/sh");
        assert!(!wide.read_only.iter().any(|path| path.parent().is_none()));
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    fn a_bin_directory_grants_the_prefix_but_never_a_home() {
        let root = std::env::temp_dir()
            .join(format!("atomis-prefix-test-{}", std::process::id()))
            .canonicalize()
            .unwrap_or_else(|_| {
                let path = std::env::temp_dir()
                    .join(format!("atomis-prefix-test-{}", std::process::id()));
                std::fs::create_dir_all(&path).expect("root");
                path.canonicalize().expect("canonical root")
            });
        let install = |dir: &Path| {
            std::fs::create_dir_all(dir).expect("bin dir");
            let program = dir.join("lang");
            // Any program: it is not run. A Mac has no `/bin/true`.
            std::fs::copy("/bin/sh", &program).expect("copy");
            program
        };

        // <prefix>/bin/thing needs <prefix>, where lib/ lives.
        let prefix = root.join("lang-1.0");
        let program = install(&prefix.join("bin"));
        let policy = policy_for(&root.join("ws"), Path::new("/nonexistent"), None);
        let granted = with_program(&policy, &program.to_string_lossy());
        assert!(granted.read_only.iter().any(|path| path == &prefix));

        // ~/bin/thing must not drag the whole home along.
        let home = root.join("fakehome");
        let home_program = install(&home.join("bin"));
        let home_policy =
            policy_for(&root.join("ws"), Path::new("/nonexistent"), Some(&home));
        let home_granted =
            with_program(&home_policy, &home_program.to_string_lossy());
        assert!(!home_granted.read_only.iter().any(|path| path == &home));
        assert!(home_granted
            .read_only
            .iter()
            .any(|path| path == &home.join("bin")));

        // Nothing to resolve, nothing to add.
        assert_eq!(
            with_program(&policy, "definitely-not-a-real-binary"),
            policy
        );

        let _ = std::fs::remove_dir_all(&root);
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn the_sandbox_confines_reads_to_the_allowlist() {
        if !detect_support().available() {
            eprintln!("landlock unavailable: skipping enforcement test");
            return;
        }
        let workspace = std::env::temp_dir().join(format!(
            "atomis-sandbox-test-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&workspace).expect("workspace");
        let inside = workspace.join("inside.txt");
        std::fs::write(&inside, "ok").expect("write inside");
        let outside = std::env::temp_dir().join(format!(
            "atomis-sandbox-outside-{}.txt",
            std::process::id()
        ));
        std::fs::write(&outside, "secret").expect("write outside");

        let policy = policy_for(&workspace, Path::new("/usr"), None);
        assert!(
            run_sandboxed(&policy, &["/bin/cat", inside.to_str().expect("path")]),
            "the workspace must stay readable"
        );
        assert!(
            !run_sandboxed(&policy, &["/bin/cat", outside.to_str().expect("path")]),
            "files outside the workspace must be denied"
        );
        // Writing outside is denied too, even in a directory we own.
        assert!(
            !run_sandboxed(
                &policy,
                &[
                    "/bin/sh",
                    "-c",
                    &format!("echo x > {}", outside.to_str().expect("path")),
                ],
            ),
            "writes outside the workspace must be denied"
        );

        // Toolchains need /dev/null; the rest of /dev stays unreachable.
        assert!(
            run_sandboxed(&policy, &["/bin/sh", "-c", "echo probe > /dev/null"]),
            "/dev/null must be writable or every compiler breaks"
        );
        assert!(
            !run_sandboxed(&policy, &["/bin/sh", "-c", "head -c 1 /dev/mem"]),
            "raw devices must stay unreachable"
        );

        std::fs::remove_dir_all(&workspace).ok();
        std::fs::remove_file(&outside).ok();
    }

    /// A sandboxed program must not reach what lives outside it through a
    /// socket or a signal: the user's session bus starts any process
    /// unsandboxed, and `kill(getppid(), 9)` takes the server down with
    /// every session in it.
    #[test]
    #[cfg(target_os = "linux")]
    fn sockets_and_signals_outside_the_sandbox_are_out_of_reach() {
        let abi = landlock_abi();
        if abi < 6 {
            eprintln!("landlock ABI {abi} < 6: skipping scope test");
            return;
        }
        let root = std::env::temp_dir().join(format!("atomis-sandbox-scope-{}", std::process::id()));
        let workspace = root.join("workspace");
        std::fs::create_dir_all(&workspace).expect("workspace");
        let policy = policy_for(&workspace, Path::new("/usr"), None);
        for opened in [policy.clone(), with_outbound_network(&policy)] {
            assert!(
                !run_sandboxed(&opened, &["sh", "-c", "kill -0 $PPID"]),
                "signalling the parent must be denied"
            );
            assert!(run_sandboxed(&opened, &["sh", "-c", "kill -0 $$"]), "a process may signal itself");

            let abstract_name = format!("atomis-scope-test-{}", std::process::id());
            let listener = std::os::unix::net::UnixListener::bind_addr(
                &<std::os::unix::net::SocketAddr as std::os::linux::net::SocketAddrExt>::from_abstract_name(abstract_name.as_bytes())
                    .expect("abstract address"),
            )
            .expect("abstract listener");
            let connect = format!(
                "import socket;s=socket.socket(socket.AF_UNIX);s.connect('\\0{abstract_name}')"
            );
            assert!(
                !run_sandboxed(&opened, &["python3", "-c", &connect]),
                "an abstract socket created outside must be out of reach"
            );
            drop(listener);
        }
        if abi >= 9 {
            let outside = root.join("outside.sock");
            let _listener = std::os::unix::net::UnixListener::bind(&outside).expect("listener");
            let connect = format!(
                "import socket;s=socket.socket(socket.AF_UNIX);s.connect('{}')",
                outside.display()
            );
            assert!(
                !run_sandboxed(&with_outbound_network(&policy), &["python3", "-c", &connect]),
                "a Unix socket outside the workspace must be out of reach"
            );
            let inside = workspace.join("inside.sock");
            let _own = std::os::unix::net::UnixListener::bind(&inside).expect("listener");
            let connect = format!(
                "import socket;s=socket.socket(socket.AF_UNIX);s.connect('{}')",
                inside.display()
            );
            assert!(
                run_sandboxed(&policy, &["python3", "-c", &connect]),
                "a socket in the workspace is the program's own"
            );
        }
        std::fs::remove_dir_all(&root).ok();
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn the_sandbox_denies_the_network_when_the_kernel_can() {
        if detect_support() != SandboxSupport::FilesAndNetwork {
            eprintln!("landlock ABI < 4: skipping network test");
            return;
        }
        let workspace = std::env::temp_dir().join(format!(
            "atomis-sandbox-net-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&workspace).expect("workspace");
        let policy = policy_for(&workspace, Path::new("/usr"), None);
        // A TCP listener is the shape the e2e suite exercises from user code.
        let listen = "import socket;s=socket.socket();s.bind(('127.0.0.1',0))";
        assert!(
            !run_sandboxed(&policy, &["python3", "-c", listen]),
            "binding a socket must be denied"
        );
        std::fs::remove_dir_all(&workspace).ok();
    }

    #[test]
    #[cfg(target_os = "linux")]
    fn a_server_listens_on_its_own_port_and_no_other() {
        if detect_support() != SandboxSupport::FilesAndNetwork {
            eprintln!("landlock ABI < 4: skipping network test");
            return;
        }
        let workspace = std::env::temp_dir().join(format!(
            "atomis-sandbox-listen-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&workspace).expect("workspace");
        let base = policy_for(&workspace, Path::new("/usr"), None);
        let port = {
            let probe = std::net::TcpListener::bind("127.0.0.1:0").expect("free port");
            probe.local_addr().expect("addr").port()
        };
        let bind = |port: u16| {
            format!("import socket;s=socket.socket();s.bind(('127.0.0.1',{port}));s.listen()")
        };
        let server = with_listen_port(&base, port);
        assert!(
            run_sandboxed(&server, &["python3", "-c", &bind(port)]),
            "a server must be able to listen on its own port"
        );
        assert!(
            !run_sandboxed(&server, &["python3", "-c", &bind(0)]),
            "nor on any other, an ephemeral one included"
        );
        assert!(
            !run_sandboxed(&server, &["python3", "-c", "import socket;socket.create_connection(('1.1.1.1',443),2)"]),
            "listening grants nothing outbound"
        );
        assert!(
            !run_sandboxed(&base, &["python3", "-c", &bind(port)]),
            "a plain run still listens nowhere"
        );
        std::fs::remove_dir_all(&workspace).ok();
    }

    #[test]
    fn child_env_redirects_every_toolchain_cache_into_the_workspace() {
        let policy = policy_for(
            Path::new("/tmp/atomis/abc"),
            Path::new("/srv"),
            Some(Path::new("/home/dev")),
        );
        let env: std::collections::HashMap<_, _> = child_env(&policy).into_iter().collect();
        // Zig's global cache is the one exception: rebuilding the standard
        // library per session costs seconds, so it is shared and lives
        // outside every workspace.
        assert!(env["ZIG_GLOBAL_CACHE_DIR"].ends_with("atomis/toolchains/zig"));
        assert!(!env["ZIG_GLOBAL_CACHE_DIR"].starts_with("/tmp/atomis/abc"));
        // Everything else lands inside the only writable tree…
        for key in [
            "HOME",
            "XDG_CACHE_HOME",
            "TMPDIR",
            "ZIG_LOCAL_CACHE_DIR",
            "CARGO_HOME",
            "GOPATH",
            "PYTHONPYCACHEPREFIX",
            "UV_CACHE_DIR",
            "GOCACHE",
            "npm_config_cache",
        ] {
            assert!(
                env[key].starts_with("/tmp/atomis/abc"),
                "{key} escapes the workspace: {}",
                env[key]
            );
        }
        // …except the rustup root, which must keep pointing at the real
        // home now that HOME moved (it is read-only anyway) — when the
        // server was not told where it is.
        if std::env::var_os("RUSTUP_HOME").is_none() {
            assert_eq!(env["RUSTUP_HOME"], "/home/dev/.rustup");
        }
    }

    #[test]
    fn a_configured_rustup_home_is_left_to_the_child() {
        let home = Path::new("/home/dev");
        assert_eq!(rustup_home(Some(home), None).as_deref(), Some("/home/dev/.rustup"));
        // The Docker image's /usr/local/rustup reaches the child unchanged.
        assert_eq!(rustup_home(Some(home), Some(std::ffi::OsStr::new("/usr/local/rustup"))), None);
        assert_eq!(rustup_home(Some(home), Some(std::ffi::OsStr::new(""))).as_deref(), Some("/home/dev/.rustup"));
        assert_eq!(rustup_home(None, None), None);
    }

    /// Pins the exact network boundary Landlock gives us: TCP bind/connect
    /// are denied from ABI 4, UDP only from ABI 10 — and a dependency fetch
    /// keeps UDP either way, or it could not look a registry up. If a kernel
    /// or crate changes that, this fails loudly and the documented
    /// guarantee gets updated with it.
    #[test]
    #[cfg(target_os = "linux")]
    fn the_network_rules_cover_tcp_and_udp_where_the_kernel_can() {
        if detect_support() != SandboxSupport::FilesAndNetwork {
            eprintln!("landlock ABI < 4: skipping network boundary test");
            return;
        }
        let workspace = std::env::temp_dir().join(format!(
            "atomis-sandbox-udp-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&workspace).expect("workspace");
        let policy = policy_for(&workspace, Path::new("/usr"), None);
        assert!(
            !run_sandboxed(
                &policy,
                &[
                    "python3",
                    "-c",
                    "import socket;s=socket.socket();s.connect(('1.1.1.1',80))",
                ],
            ),
            "TCP connect must be denied"
        );
        let udp = ["python3", "-c", "import socket;s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.sendto(b'x',('1.1.1.1',53))"];
        assert_eq!(
            run_sandboxed(&policy, &udp),
            landlock_abi() < 10,
            "UDP is denied without network exactly when the kernel mediates it (ABI 10)"
        );
        assert!(
            run_sandboxed(&with_fetch_network(&policy), &udp),
            "a dependency fetch must still be able to send DNS over UDP"
        );
        std::fs::remove_dir_all(&workspace).ok();
    }

    /// Persistent workspaces live under ~/.local/share, and ~/.local is in
    /// the read-only allowlist. Landlock resolves by the closest matching
    /// rule, so the workspace rule must win over the enclosing one — if it
    /// ever stops winning, persistent workspaces silently become read-only.
    #[test]
    #[cfg(target_os = "linux")]
    fn a_workspace_inside_a_read_only_tree_stays_writable() {
        if !detect_support().available() {
            return;
        }
        let home = std::env::temp_dir().join(format!("atomis-home-{}", std::process::id()));
        let workspace = home.join(".local/share/atomis/workspaces/w1");
        std::fs::create_dir_all(&workspace).expect("workspace");
        let mut policy = policy_for(&workspace, Path::new("/usr"), Some(&home));
        // policy_for only lists toolchain subtrees; add the enclosing
        // read-only rule this test is about.
        policy.read_only.push(home.join(".local"));
        assert!(
            run_sandboxed(
                &policy,
                &[
                    "/bin/sh",
                    "-c",
                    &format!("echo ok > {}/file.txt", workspace.to_str().expect("path")),
                ],
            ),
            "the workspace rule must override the read-only ancestor"
        );
        assert!(
            !run_sandboxed(
                &policy,
                &[
                    "/bin/sh",
                    "-c",
                    &format!("echo x > {}/.local/share/atomis/other", home.to_str().expect("path")),
                ],
            ),
            "the rest of the read-only tree must stay read-only"
        );
        std::fs::remove_dir_all(&home).ok();
    }

    /// The fetch grant must be exactly that: outbound HTTPS and nothing
    /// else. If it ever widened, a dependency install would become a hole.
    #[test]
    #[cfg(target_os = "linux")]
    fn the_fetch_grant_opens_https_and_nothing_else() {
        if detect_support() != SandboxSupport::FilesAndNetwork {
            eprintln!("landlock ABI < 4: skipping fetch-grant test");
            return;
        }
        let workspace = std::env::temp_dir().join(format!(
            "atomis-sandbox-fetch-{}",
            std::process::id()
        ));
        std::fs::create_dir_all(&workspace).expect("workspace");
        let base = policy_for(&workspace, Path::new("/usr"), None);
        let fetching = with_fetch_network(&base);
        let connect = |port: u16| {
            format!("import socket;s=socket.socket();s.settimeout(3);s.connect(('1.1.1.1',{port}))")
        };
        assert!(
            run_sandboxed(&fetching, &["python3", "-c", &connect(443)]),
            "HTTPS must be reachable while installing"
        );
        assert!(
            !run_sandboxed(&fetching, &["python3", "-c", &connect(22)]),
            "every other port stays closed"
        );
        assert!(
            !run_sandboxed(
                &fetching,
                &[
                    "python3",
                    "-c",
                    "import socket;s=socket.socket();s.bind(('127.0.0.1',0))",
                ],
            ),
            "a fetching process still may not listen"
        );
        // And the base policy is untouched: no network at all.
        assert!(
            !run_sandboxed(&base, &["python3", "-c", &connect(443)]),
            "the grant must not leak into the normal policy"
        );
        assert_eq!(
            base.network,
            NetworkAccess::None,
            "with_fetch_network must not mutate the policy it copies"
        );

        // "Allow network" is broader on purpose — any outbound port, since
        // an API can live anywhere — but still cannot listen.
        let outbound = with_outbound_network(&base);
        assert!(
            run_sandboxed(&outbound, &["python3", "-c", &connect(443)]),
            "outbound HTTPS must work for user code"
        );
        assert!(
            !run_sandboxed(
                &outbound,
                &[
                    "python3",
                    "-c",
                    "import socket;s=socket.socket();s.bind(('127.0.0.1',0))",
                ],
            ),
            "granting outbound access must not let a program listen"
        );
        assert!(
            !run_sandboxed(
                &outbound,
                &[
                    "/bin/cat",
                    workspace.parent().expect("parent").to_str().expect("path"),
                ],
            ),
            "the filesystem stays confined even with the network open"
        );
        std::fs::remove_dir_all(&workspace).ok();
    }

    #[test]
    fn support_levels_map_to_stable_names() {
        assert_eq!(SandboxSupport::FilesAndNetwork.as_str(), "files+network");
        assert_eq!(SandboxSupport::FilesOnly.as_str(), "files");
        assert_eq!(SandboxSupport::Unsupported.as_str(), "unsupported");
        assert!(SandboxSupport::FilesOnly.available());
        assert!(!SandboxSupport::Unsupported.available());
    }
}
