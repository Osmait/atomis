# Current limitations

- This is **not a strong security sandbox**. Native Zig code executes locally with the user's permissions and can access files, processes and the network. Use Auto Run and review untrusted code.
- Linux and macOS are supported; Windows process groups and fd 3 are outside this MVP.
- Multi-file text projects are supported, but there is no external package/dependency manager and binary file editing is not supported.
- Interactive input is line-based (Enter sends a line, Ctrl+D ends it): there is no TTY, so no raw keys, no curses, and `isatty(0)` is false. Only a manual Run is interactive, with a 5-minute budget; Auto Run always reads the Input text, so with typed input chosen an edit reruns the program against that text (usually end of file). Test runs read no input.
- Value previews are bounded text, not expandable object trees. Arbitrary pointers are never dereferenced.
- ZLS is restarted once after failure, but the browser asks for reload to reinitialize the restarted protocol session.
- Process time/output caps are resource controls, not isolation. CPU/memory beyond the execution timeout are not controlled by cgroups or containers.
- A program may write 512 KiB of text to stdout and as much to stderr. The
  marks that Atomis adds to each line do not count, but no more than 2 MiB
  come through the pipe with them. Past that the run ends, and the `reason` of
  `run.finished` is `stdout limit exceeded` or `stderr limit exceeded`.
- Manual probe IDs are session/URI-specific and are not restored across a new temporary session.
- Tests run sequentially in one process after the program run. A test that ends the process (a panic, `exit`) is reported as failed, and in Zig, Go, Rust, Python and TypeScript the tests after it run in a new process. All of them share one time limit; what does not fit in it says that it did not run. In C and C++ the remaining tests are reported from the interruption.
- Test discovery is regex-based over `test "…"`/`test decl {` lines; exotic formatting (a `test` keyword mid-line) is executed by the runner but may miss catalog mapping.
- Rust: per-test durations are wall-clock arrival deltas (libtest exposes no stable timing) and failure messages come from the captured `---- name stdout ----` blocks; probes cover simple `let` bindings only (no destructuring), and rust-analyzer needs a few seconds of indexing after a session starts before completions appear.
- Go: all `.go` files live in one `package main` under `src/` (subfolder packages are not wired into the module yet); tests follow the `*_test.go` convention; `gopls` needs Go on PATH and indexes on first start.
- Folders are implicit (they exist through their files); renaming or deleting a whole folder means moving its files one by one.
- TS/JS: Node's type stripping runs erasable TypeScript only (no `enum`/`namespace` values); relative imports need explicit `.ts` extensions; `tsc` type errors are diagnostics and never stop the run.
- Python: probes cover simple `name = …` / `name: T = …` assignments (reassignments re-emit with an execution count); test files import the visible modules, so the program's top level runs again during the test phase.
- C/C++: previews cover arithmetic types and `char*` in C (`_Generic`) and, in C++, what the program has an `operator<<` for, and strings, containers, pairs and optionals of numbers and text of the standard library. The library's types are shown by Atomis and never by an `operator<<` of the program (one for `std::vector<T>` may not compile for this `T`): a container of other things shows how many it has, and so does one behind a reference, which another thread may be changing; a `std::mutex` or an iterator shows nothing. A pointer shows its address and is never followed, not even by an `operator<<` of the program for that pointer; only a `char *` shows its text, up to 500 bytes that the kernel copies, so one that cannot be read (one past the end, freed) or that holds no text shows its address too; the instrumenter reads the program with its real headers, precompiled. When they cannot be (a header with an error), it uses empty stubs, and then declarations with types of the library can be missed (they run fine, just without a probe); the tests share a process, and one that takes it down (a failing `assert()`, a bad pointer, an `exit`) is reported as failed while a new process goes on with the next one, so what the earlier tests left in global variables is not there any more.
- Zig, Go, Rust, C and C++: when a program does not build because of what Atomis put into it, the server builds it as it was written and runs it without values. A plain line of the output says so. What does not build either way shows its errors as always.
- Inline values of a hot loop: past its first 100 hits, a probe only sends its latest value now and then, and once more when the program ends normally (see [protocols](protocols.md#native-probe-channel)). The editor ends on the last value with the true `×N` count, but the history in between is sparse. Some exits skip that final send: `os._exit` in Python, `std::process::exit` or an abort in Rust, `_exit` in C/C++ (which loses at most the last 100 ms), `std.process.exit` in Zig, and in every language a crash or a fatal signal. In Go, `os.Exit` and `log.Fatal` send first when they are a statement of the program; a `defer os.Exit(1)` or a call inside a package does not. After such an exit the editor shows the last value that was sent on the way, not the program's very last one. Test runs in Go, Rust and Zig go through no `main` either, so a probe hit more than 100 times during a test shows its last periodic value, not its final one.
- What the latest value shows: Python formats a value at the hit, except numbers, `None`, short texts, and the small lists, tuples, dicts and sets of them, which it copies: nothing can change the copy. Holding any other object would change when it is freed. Node keeps the value itself and formats it when it is sent, so an object changed after its last hit shows as it is then. A custom `[util.inspect.custom]` also runs at that point, and the object stays reachable until then. Go formats at the hit, except values without pointers inside, and slices of them, which it copies: formatting a map later from another goroutine could crash the program. Rust and Zig format at every hit, within the preview bound; C and C++ do too, except numbers, which are kept as they are and formatted when they are sent. A C++ `operator<<` still walks the whole value on each hit, even though the text it writes stops at the bound. In C and C++, a forked child that exits normally sends its parent's waiting values again.
- Node 22 is the deployment baseline; Node 23/24 are accepted for development to support current host environments.

## Low-level peek panel

- Bit flips in the peek grid are local what-ifs: they re-render the panel's
  derived values but never patch or re-run the program (reset restores).
- Struct field tables (offset/size per field) come from the Zig runtime only;
  Rust/Go/C/C++ report overall size/align (plus bit width for integers).
- The `A · op · B` rows appear only when the line is a bit operation with a
  literal operand and a previous value of the same variable is known.
- Heap timelines, leak/peak accounting per allocation and freed-pointer
  tracking from the design mock require allocator hooks and are not built.
- Addresses are not reported: probes observe copies, so the
  copy's address would be misleading rather than informative.

## Network and user-code processes

- **Optional sandbox (Linux)**: with **Settings → Sandbox** on (the default
  wherever the kernel supports it), every process a session spawns —
  instrumenters, compilers AND the user's program — is confined by a
  Landlock ruleset: read+execute on toolchains and system paths, read+write
  on that session's workspace only, and no TCP at all on Landlock ABI 4+
  (Linux 6.7+). `build.zig`, cargo build scripts and proc-macros are user
  code too, which is why compilation is confined as well. The session
  response reports what the kernel can enforce (`files+network`, `files`,
  `unsupported`) and `pnpm run doctor` shows it. macOS and older kernels get
  no enforcement; the toggle is disabled there.
- **Cost**: the enforcement itself is free — a warm run measures the same
  sandboxed or not (93 ms vs 94 ms for the Zig sample). Toolchain caches are
  redirected into the workspace, so a session never writes to the user's
  own caches. Zig's *global* cache is the one exception: rebuilding the
  standard library costs every new session about 3.4 s (1.1 s when it is
  shared), and paying that on every scratch session was worse than the
  alternative — so it lives in `$XDG_CACHE_HOME/atomis/toolchains/zig` and
  every session of the same user shares it. The price is that one sandboxed
  run can influence another's build artifacts; it cannot reach anything
  else, since the poisoned code would run under the same restrictions.
  Everything else — dependencies included — stays per workspace.
- **Allow network** (Settings, off by default) lets the program itself open
  outbound TCP while everything else stays confined: it can call an API,
  it still cannot read your home or listen on a port. Turning the sandbox
  off instead removes both restrictions at once, which is why the toggle
  exists separately.
- **Name resolution comes with the network**: opening the network also
  grants the resolver's runtime paths (`/run/systemd/resolve` and friends),
  because on a systemd system `/etc/resolv.conf` is a symlink into `/run`
  and the nsswitch module talks to resolved over a socket there. Without
  them a sandboxed process with the network open still reports "Could not
  resolve host", which reads like the network being down.
- **Installing dependencies opens the network for that step**: outbound
  HTTPS only, for the install process only, with the filesystem still
  confined to the workspace. npm (and any manager that runs install
  scripts) executes third-party code during it — confined, but executed;
  the UI says so before you press install.
- **What the network rules do NOT cover**: before Landlock ABI 10 only TCP
  bind and connect are restricted, so UDP — DNS lookups
  included — still works from sandboxed code. From ABI 10 a program without
  network access is refused UDP too; a dependency install keeps it, to look
  registries up. Signals and abstract sockets are scoped from ABI 6, pathname
  Unix sockets from ABI 9; below those they stay open. Unit tests pin each
  boundary so the claim stays honest.
- The sandbox raises the bar substantially but **is not a virtual machine**:
  kernel bugs and side channels are out of scope, and with the toggle off
  code runs with the user's full permissions (the UI says so).
- **Servers do not survive**: any blocking process (a TCP/HTTP server,
  `serve_forever`, a `listen`) dies when the execution timeout expires
  (2 s by default, 10 s max): SIGTERM to the whole process group and
  SIGKILL 250 ms later. The e2e suite verifies the port is free after the
  kill in both Node and Python.
- **Nor does what leaves the process group** (`start_new_session=True`,
  `detached: true`, a daemon): it gets a SIGKILL when the run ends, in any
  way. It is found by a random `ATOMIS_RUN` in its environment, and on a Mac
  also by its parent. What cannot be found this way goes on: on Linux, a
  daemon that was started with an empty environment; on a Mac, a program of
  the system (`/bin/sleep`), whose environment nobody may read, started by a
  process that was gone before the end of the run. This is for programs and
  tests: what a build tool leaves on purpose (sccache, gpg-agent) stays.
- What IS blocked are dependency downloads during builds:
  `CARGO_NET_OFFLINE=true` and `GOPROXY=off` for cargo/go.
- A program run as a server listens on one port, its session's, reached only through the Atomis proxy (HTTP/1.1; no WebSockets or streaming responses through it yet). Python and TypeScript tests do not run in server mode, because they import `main` and would start the server twice.
