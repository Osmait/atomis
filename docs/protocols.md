# Protocols

The shapes the server sends are **generated** from the Rust types that send them: `pnpm protocol:generate` writes `packages/protocol/src/generated/`, and `packages/protocol/src/conformance.ts` asserts at compile time that the hand-written types in `index.ts` still say the same thing. Both sides were written by hand until then, and adding a field to one and forgetting the other failed at runtime or not at all. Generation runs as part of `pnpm typecheck` and `pnpm build`, so a stale binding is a build error rather than a surprise.

Writing the check found four places where the two had already drifted: `manifest`/`inputHint` were sent as `null` while the client expected them absent; `rustcVersion`, `sandbox` and four other fields were declared optional but always sent; and `kind`, `protocolVersion` and `sandboxSupport` were plain strings on the wire while the client narrowed them to literals. Each is now stated once, on the Rust side.

All runtime messages are JSON and versioned at protocol version 1. Shared TypeScript definitions and Zod validation live in `packages/protocol`.

## Session HTTP

`POST /api/sessions` accepts an optional `{ "language": "zig" | "rust" }` body (default `zig`, selecting the initial entry file of the bilingual workspace) and returns a random session ID, a 256-bit bearer token, the session language, tool versions (including `rustc`/`cargo`/`rust-analyzer` when present) and the initial project file catalog with real `file://` URIs. Origin must exactly match the loopback UI origin, or one of the origins listed in `ATOMIS_ALLOWED_ORIGINS` (comma-separated, blank entries ignored) — the reverse-proxy escape hatch used by `pnpm start:remote`, and the only origin override honoured under `NODE_ENV=production`. `ATOMIS_DEV_ORIGIN` and the Vite dev origin are refused there.

## Access token

`ATOMIS_TOKEN`, when set, is required by every `/api/*` route and both WebSocket upgrades, on top of the Origin guard: `Authorization: Bearer <token>` for HTTP, `?t=<token>` for the sockets, which cannot carry custom headers. Unset — the default, and how a loopback install runs — nothing changes.

A GET of the same page has no `Origin`, and neither has an `<img>` of another page: the API refuses a read without one when the browser says `Sec-Fetch-Site: cross-site` or `same-site`. `/api/doctor` never runs two times at once, and its answer is good for 10 s.

The Origin guard alone is not authentication. It proves a request came from a browser on the expected page; it cannot tell a browser from a `curl` that sets the same header, and the expected Origin is the machine's own name rather than a secret. That is only a distinction worth drawing once something other than your own browser can reach the port.

## Preferences HTTP

`GET /api/preferences` returns `{ "preferences": { key: string } }` — the UI settings shared by every device that opens this server, stored as one JSON object at `$XDG_DATA_HOME/atomis/preferences.json` (overridable with `ATOMIS_PREFERENCES`). A missing or corrupt file reads as empty rather than failing.

`PUT /api/preferences` takes `{ "preferences": { key: string | null } }` and **merges** it key by key, `null` deleting, returning the stored result. Merging rather than replacing is what lets two devices change different settings concurrently without either clobbering the other. Keys are bounded (64 keys, 128 bytes per key, 16 KiB per value) and writes are serialized and committed by rename. Both verbs are Origin-guarded like the rest; the GET accepts a missing `Origin` the way the other read endpoints do.

A successful `PUT` is fanned out to every open runtime socket as a `preferences.changed` event carrying the same patch, so a setting changed on one device lands on the others without a reload. The client applies an incoming change without echoing it back — and drops keys whose value it already holds, which absorbs the echo of its own write.

The client keeps only device-shaped state in `localStorage` (panel layout, active workspace, last entry source); everything the settings dialog holds is synced.

## Runtime WebSocket

`/ws/runtime?sessionId=…&token=…` accepts:

- `document.update` for a versioned project-relative file;
- `file.create`, `file.rename` and `file.delete` for validated paths below `src/`;
- `run.request` (optionally carrying the `language` to execute; auto-run derives it from the edited file's extension) and `run.cancel`;
- `settings.update` for Auto Run, Auto Inspect, debounce, timeout and manual IDs.

Server events include authoritative `project.files` catalogs, `run.state`, `probe.catalog`, `probe_value`, `test.catalog`, `test.result`, `test.summary`, capped output chunks, owner-separated diagnostics, `run.finished` metrics and typed recoverable errors. `probe_value` events optionally carry low-level layout metadata — `bits`, `sizeBytes`, `alignBytes` and (Zig structs) `fields` with per-field name/type/offset/size/preview — emitted by the Zig (`@bitSizeOf`/`@sizeOf`/`@alignOf`/`@offsetOf`), Rust (`size_of_val`/`align_of_val`), Go (`reflect.Type.Size/Align`) and C/C++ (`sizeof`/`_Alignof` captured at the probe site before `_Generic` widening) runtimes; the editor's peek panel and the dec/hex/bin/oct/chr value formatter are built on them. Output chunks retain the OS stream and carry a `program` or `error` category so normal Zig stderr output is not presented as a failure. Instrumented `std.debug.print` and `std.log` chunks also carry an optional `sourceLocation` with the original line/column and `executionIndex`. When detected, `sourceLocation.loop` contains the enclosing loop line/column plus its variable name and runtime value. Hovering a sourced terminal row temporarily highlights the print and loop lines; clicking pins the highlight and reveals the print line. The browser ignores every event whose `documentVersion` is not active.

## LSP WebSocket

`/ws/lsp` carries one complete JSON-RPC object per WebSocket text message. `LspProxy` reconstructs `Content-Length` frames using UTF-8 byte length. In the reverse direction it accepts fragmented headers/bodies and concatenated frames and emits complete objects.

After `atomis/lspRestarted`, the client repeats `initialize` and `initialized`
on the existing socket. It reopens each live model with its latest text.

## Test events

`test.catalog` lists every `test "…"` and `test decl {` block discovered by regex over the visible sources, with a stable `testId` (`path:line`) and 1-based positions. During the `testing` run state each executed test produces `test.result` with `status` (`passed`, `failed`, `skipped`, `leaked`, `timed_out`), its duration in milliseconds and, for failures, a bounded `message` taken from the runner error name and correlated stderr. `test.summary` closes the phase with aggregate counts and the total duration. Results reference catalog entries by `testId` when the runner-qualified name (`src.file.test.title`) can be mapped back; unmatched results keep only the raw name.

In Zig, Go, Rust, Python and TypeScript every entry of the catalog gets a result. One that did not run says so in its `message` (`not run: …`): it is `failed` when the process of the tests ended before it, and `skipped` when it was not built or its group is skipped. In Go the parts of a test (`TestA/part`) are sent with the `testId` of their test and are not counted in the summary.

Rust maps libtest results by crate and module path. Tests declared on the
same line use a column suffix to disambiguate their IDs. When `lib.rs` is
present, Cargo builds separate test binaries for the library and the
application. Both contribute to a single summary.

## Native probe channel

The child inherits fd 1 for stdout, fd 2 for stderr/panics, and fd 3 for NDJSON probe records. Node adds session, run, version, timestamp and execution count. The test binary uses the same fd 3 channel for its `test_start`/`test_result`/`test_summary` NDJSON records.

Every runtime throttles its probes so a hot loop does not send a record per iteration. Each probe sends its first 100 hits as they happen. Past those, it keeps only its latest value and sends that now and then: within 100 ms in Go, Node, C and C++, which have a timer or a thread for it, so a program that stops hitting its probes (it sleeps, or waits for input) still shows its last ones; at the first hit after 100 ms in Python and Rust; and at each power-of-two hit count in Zig, which has no clock to read. It sends it once more when the program ends: through `atexit` in Python, on `process.on("exit")` in Node, via a `defer` the instrumenter puts at the top of `main` in Go and Zig (in Go also before `os.Exit` and `log.Fatal`), through a drop guard at the top of `main` in Rust, and from a destructor function in C/C++. So the editor ends on the last value. A run sends at most 10,000 records while it runs, plus one final value per probe. Each record carries an optional `hits` field: how many times the probe had run when the value was taken. The server uses it as the inline `×N` count; when it is missing (older runtimes), the server counts the records instead.

Records are capped at 64 KiB. The run channel is capped at 16 MiB and 20,000 records, which leaves room for what the runtimes send. If a run goes past either cap, the server keeps draining fd 3 and drops the rest. It sends one `probes` information diagnostic saying the inline values were truncated, and the program runs on.
## Workspace reliability

Every accepted source mutation emits `document.saved { documentVersion }`.
The client retains unacknowledged work for recovery. Shared file operations
also advance the workspace revision and broadcast `project.changed { files,
revision }`. Consecutive writes from one session may share the last
acknowledged base revision. If the focused editor skips a peer edit, its
writes retain the earlier base so the server can reject stale text. The
server reuses the file catalog while its revision is current and refreshes
it for structural changes, explicit runs and changes from another session.

During a runtime disconnect the client retains the latest `input.update`,
including an empty buffer, and sends it when the session reconnects.

`workspace.reset { sessionId, version, scaffold, baseRevision? }` replaces
the current source tree with the session language's minimal or demo scaffold.
It keeps the workspace identity and retains the previous tree in a hidden
`.src-backup-*` directory. A directory whose files are all untouched
templates, or are all in another such directory with the same names and bytes,
is deleted after a reset; one with a text of its own never is. The operation participates in collaboration just
like file changes. It does not change the language preference for new workspaces.

`GET /api/sessions/:id?token=...` reports whether credentials still name a
live session (200 or 404), behind the usual server access checks. A client
uses it after a disconnect to distinguish expiry from network failure.
`POST /api/sessions` may include validated `files: [{ path, source }]` to
restore a NEW scratch session; `files` and `workspace` cannot be combined.
`POST /api/workspaces` also accepts `files` when creating a recovery copy.
Existing persistent workspaces are never overwritten by the recovery API.

Clean persistent sessions reopen their original workspace after expiry.
If edits are unacknowledged, the app first saves the full local mirror in a
separate workspace named `… (recovered)`. Scratch recovery restores every
visible file and asset. Failed recovery leaves the local mirror available
for retry; the editor is read-only while a replacement request is in progress.
