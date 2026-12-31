<img src="apps/web/public/logo.png" alt="" width="96" align="left" />

# Atomis


A local-first **Zig, Rust, Go, TypeScript/JavaScript, Python, C and C++** playground inspired by RunJS: Monaco + real language servers (ZLS / rust-analyzer), cancellable native compilation/execution, per-test results, and inline local values produced by AST instrumentation without changing visible code.

> **Sandboxed where the kernel allows it.** On Linux with Landlock (6.7+ for the network rules), every process a session spawns is confined to its own workspace with no TCP — toggle it in Settings → Sandbox, check `pnpm run doctor` for the level your kernel enforces. Everywhere else, and with the toggle off, code runs locally with your permissions: pause Auto Run before pasting untrusted code.

## Preview

<table>
  <thead>
    <tr>
      <th width="70%">Desktop</th>
      <th width="30%">Mobile</th>
    </tr>
  </thead>
  <tbody>
    <tr>
      <td><img src="docs/images/atomis-desktop.png" alt="Atomis desktop workspace with the file tree, Monaco editor, inline runtime values, tests, and terminal" /></td>
      <td><img src="docs/images/atomis-mobile.png" alt="Atomis mobile workspace with the Monaco editor, touch controls, terminal, and status bar" /></td>
    </tr>
  </tbody>
</table>

## Native version

[`apps/native`](apps/native/README.md) is the same Atomis without a browser: a window in Zig for Linux (Wayland) and macOS, with the server of this repository. It is new, and it has to be built from source.

## Requirements

- Linux or macOS
- Node.js 22 (23/24 accepted for development)
- Zig 0.17.x on `PATH`
- ZLS 0.17.x on `PATH`
- Rust 1.85+ (`rustc`/`cargo`) to build the server; the same toolchain enables Rust sessions, with `rust-analyzer` on `PATH` for editor features
- Optional, enables Go sessions: Go 1.22+ and `gopls` on `PATH`
- TS/JS sessions use the required Node itself (22.18+ for type stripping); `typescript-language-server` on `PATH` is optional for editor features
- Optional, enables Python sessions: Python 3.9+ on `PATH`; `pyright-langserver` is optional for editor features
- Optional, enables C/C++ sessions: clang/clang++ 15+ on `PATH` (also used by the instrumenter's AST dump); `clangd` is optional for editor features
- Corepack/pnpm 11.24.0

Atomis never downloads toolchains at runtime. Releases: <https://ziglang.org/download/>, <https://zigtools.org/zls/releases/0.17.1/> and <https://rustup.rs>. The Rust instrumenter's crates (`syn`, `proc-macro2`, `quote`, `unicode-ident`) are vendored in `rust/instrumenter/vendor/` so builds stay offline.

Pinned application stack: React 19.2.8, Monaco Editor 0.56.0, Monaco Vim 0.4.4, Vite 8.2.2, Fastify 5.12.1, `ws` 8.21.3, Zod 4.4.3 and TypeScript 7.0.2. Exact resolutions are recorded in `pnpm-lock.yaml`.

## Install and verify

```bash
corepack enable
pnpm install
pnpm run doctor
```

`pnpm` 11 reserves `pnpm doctor` for pnpm's own environment doctor, so use the explicit package-script spelling `pnpm run doctor` for the Atomis doctor.

### Offline Rust editor support

Docker and the E2E workflow prepare the Rust standard library during setup. For a local rustup installation, run these commands once per toolchain version while online.

```bash
rustup component add rust-analyzer rust-src rustfmt
sh scripts/prepare-rust-lsp.sh
```

The script needs write access to the active toolchain. It stores the locked dependencies and a Cargo configuration under `lib/rustlib/src/rust/library`. Only the standard library uses that directory. Each workspace keeps its own Cargo registry for project dependencies.

## Development

```bash
pnpm dev
```

This first builds `runzig-instrument` and the shared protocol, then starts:

- UI: <http://127.0.0.1:5173>
- orchestrator: `127.0.0.1:4317` (Rust/axum, proxied by Vite)

Override the server port with `ATOMIS_PORT`; update the Vite proxy when using a non-default development port.

## Test and production

```bash
pnpm test
pnpm exec playwright install chromium   # once per machine
pnpm test:e2e
pnpm build
pnpm start
```

Production is served at <http://127.0.0.1:4317>. `pnpm start` expects `pnpm build` to have completed.

Useful focused commands:

```bash
zig build test
cargo test --manifest-path apps/server-rs/Cargo.toml
pnpm --filter @atomis/web test
pnpm typecheck
pnpm lint    # oxlint (strict, no any/unknown) + cargo clippy -D warnings
```

## Remote access (Tailscale)

Atomis always listens on `127.0.0.1` — there is no option to bind a public
interface, and the Origin guard is the server's entire access control, so a
port on the LAN would be an open shell. To reach it from another device, put
`tailscale serve` in front: tailscaled terminates the remote connection and
proxies it to the loopback listener, so only your own tailnet devices can get
through and the port stays invisible to the network.

```bash
pnpm build
pnpm start:remote
```

`scripts/serve-tailscale.mjs` reads this machine's MagicDNS name, publishes
`https://<machine>.<tailnet>.ts.net` with `tailscale serve`, and starts the
server with that origin in `ATOMIS_ALLOWED_ORIGINS` — the one env var that
widens the Origin guard, and the only one honoured in production. It tears the
`serve` down again on exit. Prerequisites it checks for you: HTTPS Certificates
enabled for the tailnet (admin console → DNS) and permission to run
`tailscale serve` (`sudo tailscale set --operator=$USER`, once).

HTTPS is not optional here. `navigator.clipboard` needs a secure context, so
over plain HTTP the editor's copy and paste fail — which on a tablet, with no
keyboard shortcuts, is most of the editing.

Everything else applies unchanged: whoever opens that URL runs code on this
machine with your permissions, and the sandbox confines the code you run, not
the server. Keep the tailnet to devices you own.

For a second lock, set `ATOMIS_TOKEN` and every API call and socket has to
carry it (`Authorization: Bearer …`, or `?t=…` for the sockets, which cannot
send headers):

```bash
ATOMIS_TOKEN=$(openssl rand -hex 24) scripts/install-service.sh
```

The installer prints a `…/?t=<token>` link; open it once per device and the
token is stored there and dropped from the address bar. This is worth doing
only if your tailnet holds devices you would not hand a shell to — the Origin
guard is not authentication, since the Origin it expects is this machine's own
name and any client can send it.

### Always on

`pnpm start:remote` lasts as long as the terminal. To have Atomis up whenever
the machine is:

```bash
pnpm build
scripts/install-service.sh     # --uninstall to undo
```

It installs a systemd **user** service (no root) and enables lingering, so the
service starts at boot rather than at login. The unit gets an explicit `PATH`
resolved at install time: a unit starts from an empty environment, and the
login shell's `PATH` would not survive a reboot anyway — fnm points `node` at
`/run/user/<uid>/fnm_multishells/<pid>-<ts>`, a directory owned by one shell,
so the installer records the symlink target instead. Toolchains missing at
install time are reported and simply stay disabled.

The `tailscale serve` half is set up once and lives in tailscaled's own state,
which is restored on boot, so the service never touches it. That step is the
one that needs HTTPS certificates on the tailnet, and root unless you have run
`sudo tailscale set --operator=$USER`; the installer tells you which is
missing and is safe to re-run.

```bash
systemctl --user status atomis
journalctl --user -u atomis -f
```

## Running it somewhere else

### Docker

The image carries the toolchains, which is the tedious half of running this
yourself.

```bash
docker build -t atomis .
docker run --rm -p 4317:4317 \
  -e ATOMIS_TOKEN="$(openssl rand -hex 24)" \
  -e ATOMIS_ALLOWED_ORIGINS="http://localhost:4317" \
  -v atomis-data:/data \
  atomis
```

`ATOMIS_ALLOWED_ORIGINS` is not optional decoration: it must list the address
people actually type — scheme and port included, comma-separated for several.
Anything you leave out gets the page and then a 403 on every write, which
looks like a broken app rather than a missing setting. The server warns about
this at startup.

`/data` holds the workspaces, the shared settings and the compiler cache —
mount it or they go with the container. The image listens on `0.0.0.0` inside
the container, which is why the token is not optional; see below.

The Landlock sandbox needs Linux 6.7+ on the *host* and a seccomp profile that
allows the `landlock_*` syscalls. Without it your sessions still run,
unconfined within the container. `pnpm run doctor` — or the doctor panel —
says which you actually have.

### Directly

```bash
pnpm build
ATOMIS_TOKEN=$(openssl rand -hex 24) ATOMIS_HOST=0.0.0.0 \
  ATOMIS_ALLOWED_ORIGINS=https://atomis.example.com pnpm start
```

### Before you expose it

**Anything that can reach the port can run code as the user running the
server.** That is what Atomis is for, and it is why the defaults are what they
are:

- it listens on `127.0.0.1` unless you say otherwise;
- `ATOMIS_HOST` beyond loopback **requires** `ATOMIS_TOKEN`, and the server
  refuses to start without it rather than warning about it;
- the token is required on every API call and both WebSockets. Open
  `https://your-host/?t=<token>` once per device and it is remembered there.

The sandbox confines the code you run, not the server. A token decides who may
run code, not what that code may do. [SECURITY.md](SECURITY.md) has the rest.

## CI/CD

GitHub Actions (patterns borrowed from GitButler and Clash Verge Rev):

- **CI** (`.github/workflows/ci.yml`, push/PR): three parallel jobs — lint + typecheck (oxlint strict over web/protocol/e2e/scripts with `any`/`unknown` banned, `cargo clippy -D warnings`, `tsc` incl. the e2e suite), unit/instrumenter tests (`pnpm test` with zig/go/rust toolchains), and the full 25-spec Playwright suite against the real stack (zig 0.16.0 + zls 0.16.0 pinned by sha256, traces uploaded on failure).
- **Release** (`.github/workflows/release.yml`, manual): Actions → Release → Run workflow with a semver bump (patch/minor/major). It versions every manifest in lockstep via `scripts/bump-version.mjs` (package.json ×4, tauri.conf.json, both Cargo.toml/Cargo.lock), commits + tags `vX.Y.Z`, builds the Tauri bundles for **Linux x86_64** (AppImage/deb/rpm) and **macOS Apple Silicon** (dmg), and publishes the GitHub Release with generated notes. The macOS build is unsigned: first open via right click → Open.

## Desktop app (Tauri)

`apps/desktop` wraps Atomis in a Tauri v2 window with the Rust server embedded as a **sidecar**: a ~5 MB native binary (`binaries/atomis-server-<triple>`) that picks a free port, announces it on stdout, and serves the API, the WebSockets and the built web UI; the window navigates to it once ready. Instrumenters, session templates and runtimes ship as bundle resources (`ATOMIS_ROOT` points the server at them). Language toolchains (zig, cargo, go, node, python3, clang) are still taken from the host machine — the doctor/degraded flow applies as in the browser.

```sh
pnpm desktop:build                           # toolchains + web build + Rust sidecar + resources
pnpm --filter @atomis/desktop bundle:linux  # AppImage/deb/rpm (use NO_STRIP=true if linuxdeploy fails)
pnpm --filter @atomis/desktop bundle:mac    # .app / .dmg
pnpm --filter @atomis/desktop dev           # dev window against the Vite dev server (pnpm dev first)
```

Bundles land in `apps/desktop/src-tauri/target/release/bundle/`. The backend rewrite in Rust (axum, same WS protocol) will replace the sidecar later.

## Usage

The UI is a Catppuccin workspace of joined panels (native-window style): a file-tree sidebar, the editor (tabs, auto, settings gear and an icon Run button in its chrome row) and a dockable terminal, with a status bar (mode chip, run state, path, timings, cursor). The settings modal (gear or **⌘,**) is split into **Run / Editor / Appearance / Keyboard** tabs and holds the behaviour toggles (including **Inline logs** — Console Ninja-style: each print/log statement shows its latest output as ghost text beside the line, with a ×count for loops and hover for history, in every language), the inline-value format, **14 themes** — Catppuccin (Mocha, Macchiato, Frappé, Crust), Tokyo Night, Gruvbox, Nord, Dracula, Everforest, Rosé Pine, Kanagawa, One Dark and two light ones (Latte, Solarized) — and typography — **23 monospace families** and sizes 10–24. Two faces ship with the app (JetBrains Mono, IBM Plex Mono); the rest are whatever the device already has, and the dialog measures which ones those are and greys out the others, so the list tells you the truth per device. A missing family stays selectable, since preferences are shared and it may exist on your other machine. These are kept **by the server**, not by the browser, so reaching the same Atomis from a laptop and from a tablet gives you one set of settings rather than two; they land in `$XDG_DATA_HOME/atomis/preferences.json`, and each device sends only the keys it changed, so two devices never overwrite each other. Panel layout (dock side, which panels are open, zen mode) deliberately stays per browser — a tablet and a 27" monitor want different things. A change on one device reaches the others **live** over the runtime WebSocket, so flipping the theme on a tablet repaints the desktop without a reload. Settings a browser already had are carried up the first time it connects, and a server that cannot be reached simply falls back to local storage.


A theme is data, not CSS: each one is a full palette in `apps/web/src/state/themes.ts`, and both the window's custom properties and the Monaco editor theme are generated from it — so hovering a theme in the Appearance tab repaints the whole window live (with a code-sample preview above the grid) and clicking commits it. Adding a theme means adding one entry.

**Dependencies** live in the terminal's `Dependencies` tab: type a package, press install, and Atomis runs your language's own tool (`cargo add`, `go get`, `npm install`) and shows its output. Installing is the **only** step allowed to reach the network, and only outbound HTTPS from inside the sandbox — builds and your code stay offline. Packages land in the workspace, never in your global caches, so a persistent workspace keeps them and a scratch session discards them with everything else. All five languages with a package manager are covered — Rust (`cargo add`), Go (`go get`), TypeScript (`npm install`), Python (`uv add`, into the workspace's own `.venv`) and Zig (`zig fetch --save`, where you paste a package URL and `build.zig` wires the import for you). C and C++ have no standard manager and stay manual.

Your code has no network by default. **Settings → Allow network** opens outbound connections for the program itself — `fetch` and HTTP clients work — while the sandbox keeps confining the filesystem and still refuses to let anything listen. Remember to raise the execution timeout too: a real request rarely fits in the default 2 s.

Work lives in **workspaces**. A *scratch session* (the default) is temporary — its directory is created under the OS temp dir and removed when you leave. A **persistent workspace** keeps everything: open the switcher from the status bar (`⌂ scratch`) or the tree's ⋯ menu, name one, and its files (and its toolchain caches) live under `$XDG_DATA_HOME/atomis/workspaces/<id>` until you delete it. Reloading reattaches to the last one you opened; each workspace is a separate project, so you can keep several experiments side by side.

New sessions start **minimal**: just the entry file of your last-used language. The tree's ⋯ menu offers **Load demo workspace** — the entry file of every language whose toolchain is present, with example tests — and **Clear workspace** to go back to a single fresh file. Every workspace is **multilingual by extension** either way: create `main.rs`, `main.py`, … and they run (`main.zig`, `main.rs`, `main.go`, `main.ts`, `main.py`, `main.c`, `main.cpp` and their test files), and the file you are editing decides everything — Run (and Auto Run after an edit) executes that file's language pipeline, ZLS and rust-analyzer run side by side routed by extension, and assets like `input.txt` are shared between both. The status bar and terminal prompt reflect the active file's language, and the last language you touched is remembered for the next session. Rust runs use `cargo build`/`cargo run` with structured `--message-format=json` diagnostics, `#[test]` functions in the tests panel, and the same inline probe values and log-source tracing via `rustlive-instrument`.

Keyboard navigation is vim-flavoured app-wide: a configurable **leader key** — Space by default, and Settings → Keyboard records **any key you press** (`,` `\` presets, or a letter, `;`, `ñ`, a function or arrow key). Modifiers on their own and Esc are refused, since one can never reach the handler and the other is what cancels the recording; a key the browser reserves (F5, F11) only works in the desktop app. It works from vim Normal mode in the editor and anywhere outside it — **leader+e** focuses the file tree and closes it when already focused (j/k move, Enter opens, h/l fold/unfold, Esc back), **leader+t** does the same for the terminal (j/k/d/u scroll, G bottom), **leader+h / leader+l** move focus across panels (tree ← editor → terminal), **leader+o** closes every tab but the active one, and **Shift+H / Shift+L** cycle through the open tabs. The status-bar mode chip shows LEADER/TREE/TERMINAL while navigating. Files and folders are created and renamed inline in the tree (VS Code style — type the name, Enter confirms, Esc cancels), from the ⋯ menu, the right-click context menu, or a folder's hover ＋.

Keyboard: **Ctrl/Cmd+Enter** run · **Ctrl/Cmd+S** format the document (ZLS / rust-analyzer) and return Vim to Normal mode · **Ctrl/Cmd+B** toggle tree · **Ctrl/Cmd+J** toggle terminal · **Ctrl/Cmd+K** command palette (open, or ⌘↵ open-and-run, or create a file by typing a new name) · **Ctrl/Cmd+T** tests drawer · **Ctrl/Cmd+,** settings · **Ctrl/Cmd+1–5** inline-value format (dec/hex/bin/oct/chr) · **Ctrl/Cmd+.** zen mode. Layout (dock side, tree, zen) persists in the browser.

- Create, open, rename and delete files — and organize them in folders — from the project tree or the palette (type `folder/file.ext`; the `＋/` button creates an empty folder that materializes with its first file). Folders collapse, and their badge aggregates failing tests. Tabs preserve Monaco models and can be closed with ✕; Zig modules can import one another with relative `@import` paths.
- `test "…"` blocks (Zig), `#[test]` functions (Rust), `func TestXxx` in `*_test.go` (Go, via `go test -json`) `test()`/`it()` in `*.test.ts|js` (node:test, TAP) `def test_*` in `test_*.py`/`*_test.py` (custom stdlib runner) and `void test_*` in `*_test.c|cpp` (a generated test main compiled with `-Dmain` so functions in `main.c` stay testable) run automatically after the program: the tests drawer shows per-test rows (pass/fail/skip/leak, duration, click to jump), the editor shows an error-lens result at the end of each test line, the tree shows failing counts per file, and the last four runs appear under the drawer's History tab.
- ZLS diagnostics, completion, hover, definition, formatting, semantic tokens, inlay hints and code actions work across opened `.zig` files when advertised.
- Auto Run debounces edits for 400 ms. **Ctrl/Cmd+Enter** runs immediately; clicking the Run button while it spins cancels the active run.
- Vim Mode is enabled by default and can be toggled in the settings modal (⌘,). Use `i` to insert, `Esc` for Normal mode and `:w` to run the current source. Native Ctrl/Cmd+A/C/X/V shortcuts and the editor's right-click Copy/Paste menu remain available. On top of monaco-vim's full keymap (motions, operators, text objects, visual block, marks, registers, macros, `/` search, `:s`), Atomis adds: **f/t assistance (clever-f)** — nothing shows until you type the motion's character; then every match of that character in the document stays lit while `;`/`,` repeat the jump (the motion itself stays line-scoped, as in vim) — plus LSP/editor keys `gd` (definition), `gr` (references), `K` (hover docs), `gcc`/visual `gc` (comment), `za`/`zc`/`zo`/`zR`/`zM` (folding), visual `=` (LSP format), `ZZ` (run), ex commands `:e <file>` (open/create), `:bd` (close tab), `:only` (close the others), and **surround** under the `gs` namespace — `gsw<char>` wraps the word, `gss<char>` the line, visual `gs<char>` the selection, `gsd<char>` deletes the enclosing pair and `gsc<char>` swaps it (the new character is a single keypress into the status bar); typing the opening character pads with inner spaces, vim-surround style.
- Auto Inspect adds probes to supported local declarations in every `.zig` module under `generated/`. Click declaration glyphs for manual probes.
- Inline values become crossed-out/stale immediately after an edit. Only matching document-version events can replace them.
- **Low-level mode**: the `Inline values` switcher in settings (or ⌘1–5) re-formats integer inline values as dec/hex/bin/oct/chr using each value's real bit width. Clicking an inline value opens a peek panel anchored under the line with the value's bit grid (click a bit for a local what-if — the program never changes), little-endian memory bytes, size/align, base conversions and — for Zig structs — the compiler-real field table (`@offsetOf`/`@sizeOf` per field). Zig re-probes assignments (`flags <<= 1;`), so bit operations show their `A · op · B = result` rows; Rust/Go/C/C++ report size/align/bit-width via `size_of_val`, `reflect` and `sizeof`/`_Alignof`.
- The terminal resets at the start of every run; its ⋮ menu docks it right or bottom, maximizes, switches between Output/Problems/Runtime, clears or closes it. The slim **Tests** bar at its bottom (one mini bar per test plus the score) expands into the tests drawer (⌘T): big score, per-test rows with jump-to-line, failure messages, and the run history under its History tab. The drawer opens itself when tests fail. Runs of four or more log lines from the same statement and panic traces collapse into expandable ▸ folds. Program output is neutral; compiler/runtime failures are red. Hover output produced by `std.debug.print` or `std.log` to highlight its source line; click to pin the highlight and move the editor there. Repeated loop logs show their execution number, enclosing loop line, and detected loop variable/value. Diagnostics and Runtime retain owner and timing details.

## Workspace

Each browser session gets `/tmp/atomis/<random-id>/` with a visible multi-file `src/` project, a generated mirror, runtime/source maps, `build.zig`, a local cache and output. Text assets are mirrored so `@embedFile("input.txt")` works; execution uses `src/` as cwd so runtime reads such as `readFileAlloc(..., "input.txt", ...)` work too. Projects are capped at 64 files and 8 MiB. The terminal's **Input** view holds text every run's program reads on stdin (`input()`, `scanf`, `read_line`, `bufio.Scanner`…) followed by end of file — Auto Run reruns when it changes, and a persistent workspace keeps it in `.atomis/stdin.txt`, outside `src/`. Switched to **Typed in the terminal**, Run instead waits for what you type under the output — Enter by Enter, Ctrl+D for end of file — with minutes to answer instead of the run timeout. The tree's ⋯ menu also has **Open a demo…**: a gallery of example programs in every language (starting with a calculator REPL), each opened in a new scratch session — see [`demos/`](demos/README.md). For backend practice, the terminal's **HTTP** view runs the program **as a server**: it gets `PORT` (and `HOST`), may listen there and nowhere else, keeps running until Stop, an edit or 15 minutes without a request, and is called from the view — method, path, headers, body, the answer and a history — through Atomis's own proxy, so it works on a hosted Atomis too. Session IDs and bearer tokens are random; absolute paths and traversal segments are rejected. Workspaces are removed on disconnect/shutdown and abandoned directories older than 24 hours are removed at startup.

## Credits

File, folder and language icons come from [material-icon-theme](https://github.com/material-extensions/vscode-material-icon-theme) (MIT), bundled at build time — no icon CDN is used. The vendored Rust crates under `rust/instrumenter/vendor/` keep their original MIT/Apache-2.0 licenses.

## Documentation

- [Architecture](docs/architecture.md)
- [Protocols](docs/protocols.md)
- [Instrumentation](docs/instrumentation.md)
- [Limitations/security](docs/limitations.md)
- [Roadmap](docs/roadmap.md)
- [Implementation decisions](docs/implementation-plan.md)

## License

MIT — see [LICENSE](LICENSE). Contributions are welcome; [CONTRIBUTING.md](CONTRIBUTING.md) covers the toolchains and what CI checks.
