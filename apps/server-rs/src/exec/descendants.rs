//! What a run leaves outside of its process group.
//!
//! `kill(-pid)` reaches the group of the run, and `setsid()` takes a process
//! out of it: Python's `start_new_session=True`, Node's `detached: true`, a
//! server that makes itself a daemon. Such a process went on after a Stop,
//! a timeout, the end of the session and the end of the server, with the
//! port of the session still in its hands.
//!
//! Two signs tell whose it is, and nothing is killed without one of them:
//!
//! - The mark: a variable with a random value in the environment of the run,
//!   which everything it starts inherits. A Mac does not show the environment
//!   of the programs of the system (`/bin/sleep`), and a program may start
//!   another with an empty one.
//! - The parent, on a Mac: the system numbers every process once, never uses
//!   a number again, and keeps the number of the parent after the parent is
//!   gone. So a child of the run, or of a child that is known, is known.
//!
//! What stays out of reach: a process with no mark to read whose parent was
//! gone before it was looked at. On a Mac, a program of the system that a
//! daemon started in two steps; on Linux, a daemon with an empty environment.

use std::collections::HashSet;
use std::sync::Mutex;

/// The variable of the mark.
const VARIABLE: &str = "ATOMIS_RUN";

/// Each pass finds what was started while the one before was killing. A
/// program that does nothing but start others can still be faster.
const PASSES: usize = 8;

/// Tools that build or fetch. What one of them leaves behind on purpose is
/// for the whole machine and not for this run (sccache, the agent of gpg,
/// the shared connection of ssh), so only their group is killed.
const TOOLS: &[&str] = &[
    "c++", "cargo", "cc", "clang", "clang++", "g++", "gcc", "git", "go", "npm", "npx", "pip", "rustc", "uv", "zig",
];

/// Whether a command runs the program or the tests of the user, whose
/// processes all belong to the run.
fn is_of_the_user(command: &str, args: &[String]) -> bool {
    let name = std::path::Path::new(command).file_name().and_then(|name| name.to_str()).unwrap_or(command);
    let runs_tests = match args {
        [first, second, ..] if first == "build" => second == "test",
        [first, ..] => first == "test",
        [] => false,
    };
    runs_tests || !TOOLS.contains(&name)
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct Process {
    pid: i32,
    /// What names it for ever on a Mac; the pid on Linux.
    id: u64,
    parent: u64,
    marked: bool,
}

/// The signs of one run.
pub struct Trace {
    mark: String,
    /// The numbers that the first process of the run has had: it gets a new
    /// one with each `exec`, and `python3` starts with one or two.
    leader: Mutex<Vec<u64>>,
}

impl Trace {
    /// None when what the command leaves behind is not the run's.
    pub fn of(command: &str, args: &[String]) -> Option<Self> {
        is_of_the_user(command, args)
            .then(|| Trace { mark: crate::util::random_hex(16), leader: Mutex::new(Vec::new()) })
    }

    /// The mark, for the environment of the run.
    pub fn variable(&self) -> (&'static str, &str) {
        (VARIABLE, &self.mark)
    }

    /// Notes the number that the first process has now. It must not have
    /// been waited for yet: after that, its pid may be of somebody else.
    pub fn note_leader(&self, pid: i32) {
        if let Some(id) = system::number(pid) {
            let mut leader = self.leader.lock().unwrap_or_else(std::sync::PoisonError::into_inner);
            if !leader.contains(&id) {
                leader.push(id);
            }
        }
    }

    /// Kills everything that has one of the signs, in its group or not.
    pub fn kill(&self) {
        let leader = self.leader.lock().unwrap_or_else(std::sync::PoisonError::into_inner).clone();
        let own = std::process::id() as i32;
        // All of them are younger than the run, or at least than the server.
        let after = leader.first().copied().or_else(|| system::number(own));
        let mut known: HashSet<u64> = leader.into_iter().collect();
        for _ in 0..PASSES {
            let mut table = system::processes(after, &format!("{VARIABLE}={}", self.mark));
            table.retain(|process| process.pid > 1 && process.pid != own);
            let found = descendants(&table, &mut known);
            if found.is_empty() {
                return;
            }
            for pid in found {
                // SAFETY: kill(2) takes plain integers. The pid is above 1,
                // so it names one process, and it was just seen with a sign
                // of this run.
                unsafe {
                    libc::kill(pid, libc::SIGKILL);
                }
            }
        }
    }
}

/// The processes of `table` that have the mark or come from one that is
/// known, and were not known before; `known` then has them too.
fn descendants(table: &[Process], known: &mut HashSet<u64>) -> Vec<i32> {
    let mut found = Vec::new();
    loop {
        let before = found.len();
        for process in table {
            if (process.marked || known.contains(&process.parent)) && known.insert(process.id) {
                found.push(process.pid);
            }
        }
        if found.len() == before {
            return found;
        }
    }
}

fn contains(bytes: &[u8], text: &str) -> bool {
    bytes.windows(text.len()).any(|window| window == text.as_bytes())
}

#[cfg(target_os = "macos")]
mod system {
    use super::Process;

    /// `struct proc_uniqidentifierinfo` of XNU.
    #[repr(C)]
    #[derive(Default)]
    struct Numbers {
        uuid: [u8; 16],
        id: u64,
        parent: u64,
        version: i32,
        parent_version: i32,
        reserved: [u64; 2],
    }
    const PROC_PIDUNIQIDENTIFIERINFO: libc::c_int = 17;
    const PROC_UID_ONLY: u32 = 4;

    fn numbers(pid: i32) -> Option<Numbers> {
        let mut numbers = Numbers::default();
        let size = std::mem::size_of::<Numbers>() as libc::c_int;
        // SAFETY: `numbers` is a live struct of plain integers, of the size
        // that is given, and the call writes no more than that.
        let written =
            unsafe { libc::proc_pidinfo(pid, PROC_PIDUNIQIDENTIFIERINFO, 0, (&raw mut numbers).cast(), size) };
        // Another size is another struct: a system that changed it.
        (written == size).then_some(numbers)
    }

    pub fn number(pid: i32) -> Option<u64> {
        numbers(pid).map(|numbers| numbers.id)
    }

    fn pids() -> Vec<i32> {
        // SAFETY: getuid cannot fail and touches no memory.
        let uid = unsafe { libc::getuid() };
        // SAFETY: with no buffer it only answers how many bytes it needs.
        let needed = unsafe { libc::proc_listpids(PROC_UID_ONLY, uid, std::ptr::null_mut(), 0) };
        // Room for those that start in between.
        let mut pids = vec![0i32; usize::try_from(needed).unwrap_or(0) / size_of::<i32>() + 64];
        let bytes = libc::c_int::try_from(pids.len() * size_of::<i32>()).unwrap_or(0);
        // SAFETY: `pids` is live and has `bytes` bytes.
        let written = unsafe { libc::proc_listpids(PROC_UID_ONLY, uid, pids.as_mut_ptr().cast(), bytes) };
        pids.truncate(usize::try_from(written).unwrap_or(0) / size_of::<i32>());
        pids
    }

    /// The arguments and the environment that a process was started with, in
    /// `buffer`. The system leaves the environment out for its own programs.
    fn started_with(pid: i32, buffer: &mut [u8]) -> &[u8] {
        let mut name = [libc::CTL_KERN, libc::KERN_PROCARGS2, pid];
        let mut size = buffer.len();
        // SAFETY: the three names, `buffer` and `size` are live, `size` is
        // the length of `buffer`, and nothing is set.
        let failed = unsafe {
            libc::sysctl(name.as_mut_ptr(), 3, buffer.as_mut_ptr().cast(), &raw mut size, std::ptr::null_mut(), 0)
        } != 0;
        if failed { &[] } else { &buffer[..size.min(buffer.len())] }
    }

    /// The processes of this user that are younger than `after`.
    pub fn processes(after: Option<u64>, mark: &str) -> Vec<Process> {
        // The arguments and the environment have a mebibyte at most.
        let mut buffer = Vec::new();
        let mut table = Vec::new();
        for pid in pids() {
            let Some(numbers) = numbers(pid) else {
                continue;
            };
            if after.is_some_and(|after| numbers.id <= after) {
                continue;
            }
            buffer.resize(1024 * 1024, 0);
            let marked = super::contains(started_with(pid, &mut buffer), mark);
            table.push(Process { pid, id: numbers.id, parent: numbers.parent, marked });
        }
        table
    }
}

#[cfg(not(target_os = "macos"))]
mod system {
    /// A pid is used again, and an orphan has the parent that adopted it: of
    /// the first process, only its mark says something.
    pub fn number(_: i32) -> Option<u64> {
        None
    }

    pub fn processes(_: Option<u64>, mark: &str) -> Vec<super::Process> {
        // SAFETY: getuid cannot fail and touches no memory.
        let uid = unsafe { libc::getuid() };
        super::proc_files::processes(std::path::Path::new("/proc"), uid, mark)
    }
}

/// The files of `/proc`. On its own, so that a Mac can test how it reads.
#[cfg(any(not(target_os = "macos"), test))]
mod proc_files {
    use super::Process;
    use std::os::unix::fs::MetadataExt;
    use std::path::Path;

    pub fn processes(proc: &Path, uid: u32, mark: &str) -> Vec<Process> {
        let Ok(entries) = std::fs::read_dir(proc) else {
            return Vec::new();
        };
        entries
            .flatten()
            .filter_map(|entry| {
                let pid: i32 = entry.file_name().to_str()?.parse().ok()?;
                if entry.metadata().ok()?.uid() != uid {
                    return None;
                }
                // Any of them can be gone by now.
                let stat = std::fs::read_to_string(entry.path().join("stat")).ok()?;
                let environment = std::fs::read(entry.path().join("environ")).unwrap_or_default();
                Some(Process {
                    pid,
                    id: pid as u64,
                    parent: parent(&stat)?,
                    marked: super::contains(&environment, mark),
                })
            })
            .collect()
    }

    /// `12 (a name) S 7 …`: the name can have spaces and parentheses.
    fn parent(stat: &str) -> Option<u64> {
        stat.rsplit_once(')')?.1.split_whitespace().nth(1)?.parse().ok()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn process(pid: i32, parent: u64, marked: bool) -> Process {
        Process { pid, id: pid as u64, parent, marked }
    }

    #[test]
    fn a_descendant_is_found_by_its_mark_or_by_its_parent_and_nothing_else_is() {
        // 10 is the run. The order of the table says nothing of who came first.
        let table =
            [process(13, 12, false), process(12, 10, false), process(20, 1, true), process(21, 20, false), process(30, 1, false), process(31, 30, false)];
        let mut known = HashSet::from([10]);
        let mut found = descendants(&table, &mut known);
        found.sort_unstable();
        assert_eq!(found, [12, 13, 20, 21]);
        assert!(descendants(&table, &mut known).is_empty(), "each is killed once");
    }

    #[test]
    fn what_a_tool_leaves_behind_is_not_of_the_run() {
        let of = |line: &str| {
            let mut words = line.split(' ').map(str::to_string);
            let command = words.next().expect("command");
            is_of_the_user(&command, &words.collect::<Vec<_>>())
        };
        for tool in ["cargo build", "/opt/homebrew/bin/go build ./...", "zig build", "npm install left-pad", "clang++ main.cpp"] {
            assert!(!of(tool), "{tool}");
        }
        for program in ["/w/target/program", "python3 main.py", "node main.js", "go test ./...", "zig build test", "cargo test"] {
            assert!(of(program), "{program}");
        }
    }

    #[test]
    fn the_files_of_proc_are_read() {
        let proc = std::env::temp_dir().join(format!("atomis-proc-{}", crate::util::random_hex(8)));
        let add = |name: &str, stat: &str, environment: &[u8]| {
            let dir = proc.join(name);
            std::fs::create_dir_all(&dir).expect("dir");
            std::fs::write(dir.join("stat"), stat).expect("stat");
            std::fs::write(dir.join("environ"), environment).expect("environ");
        };
        add("41", "41 (a) b) c) S 7 41 41 0", b"HOME=/x\0ATOMIS_RUN=abc\0\xff\0");
        add("42", "42 (sleep) S 41 42 42 0", b"HOME=/x\0");
        add("self", "42 (sleep) S 41 42 42 0", b"ATOMIS_RUN=abc\0");
        std::fs::create_dir_all(proc.join("43")).expect("one that is gone");
        // SAFETY: getuid cannot fail and touches no memory.
        let uid = unsafe { libc::getuid() };
        let mut table = proc_files::processes(&proc, uid, "ATOMIS_RUN=abc");
        table.sort_by_key(|process| process.pid);
        assert_eq!(table, [process(41, 7, true), process(42, 41, false)]);
        assert_eq!(proc_files::processes(&proc, uid + 1, "ATOMIS_RUN=abc"), [], "of somebody else");
        std::fs::remove_dir_all(&proc).expect("clean");
    }

    /// What it costs at the end of a run that left nothing.
    #[test]
    fn looking_for_them_is_quick() {
        // A mark that nobody has, and no number: the most there is to look at.
        let trace = Trace::of("program", &[]).expect("a program");
        let mut times: Vec<f64> = (0..20)
            .map(|_| {
                let started = crate::util::thread_time();
                trace.kill();
                (crate::util::thread_time() - started).as_secs_f64() * 1000.0
            })
            .collect();
        times.sort_by(f64::total_cmp);
        println!("a look at the processes: {:.2} ms in the middle, {:.2} ms at most", times[10], times[19]);
        assert!(times[10] < 100.0, "{times:?}");
    }
}
