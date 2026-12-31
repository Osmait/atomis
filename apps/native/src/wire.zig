//! What the server says, as its protocol names it. The names of the fields are the ones of the JSON.
const std = @import("std");
const json = std.json;
const Language = @import("language.zig").Language;
const Allocator = std.mem.Allocator;

pub const Parsed = json.Parsed;

pub const State = enum {
    idle,
    debouncing,
    instrumenting,
    compiling,
    running,
    testing,
    succeeded,
    compile_error,
    runtime_error,
    timed_out,
    cancelled,

    pub fn label(state: State) []const u8 {
        return switch (state) {
            .idle, .succeeded => "ready",
            .debouncing => "waiting",
            .instrumenting => "inspecting",
            .testing => "tests",
            .compile_error, .runtime_error => "error",
            .timed_out => "timeout",
            .compiling, .running, .cancelled => @tagName(state),
        };
    }

    /// Something is running now. Waiting for the end of an edit is not.
    pub fn is_active(state: State) bool {
        return switch (state) {
            .instrumenting, .compiling, .running, .testing => true,
            else => false,
        };
    }
};

pub const Loop = struct { line: u32, column: u32 = 1, variable: []const u8 = "", value: []const u8 = "" };
pub const Place = struct { path: ?[]const u8 = null, line: u32, column: u32 = 1, executionIndex: u32 = 1, loop: ?Loop = null };
pub const Stream = enum { stdout, stderr };
pub const Category = enum { program, @"error" };

pub const Output = struct {
    runId: []const u8,
    stream: Stream = .stdout,
    category: Category = .program,
    chunk: []const u8,
    sourceLocation: ?Place = null,
};

pub const Range = struct { startLine: u32 = 1, startColumn: u32 = 1, endLine: u32 = 1, endColumn: u32 = 1 };
pub const Probe = struct {
    probeId: []const u8,
    path: ?[]const u8 = null,
    name: []const u8 = "",
    supported: bool = true,
    reason: ?[]const u8 = null,
    originalRange: Range = .{},
    /// Only one with a place for its value shows it beside the line.
    insertionByte: ?u64 = null,
    mode: []const u8 = "automatic",
};

pub const Field = struct { name: []const u8, typeName: []const u8 = "", offset: u64 = 0, size: u64 = 0, preview: []const u8 = "" };
pub const Value = struct {
    runId: []const u8,
    probeId: []const u8,
    path: ?[]const u8 = null,
    name: []const u8 = "",
    line: u32,
    column: u32 = 1,
    typeName: []const u8 = "",
    preview: []const u8 = "",
    truncated: bool = false,
    sequence: u64 = 0,
    count: u64 = 1,
    bits: ?u16 = null,
    sizeBytes: ?u64 = null,
    alignBytes: ?u64 = null,
    fields: ?[]Field = null,
};

pub const Severity = enum { @"error", warning, information, hint };
pub const Problem = struct {
    message: []const u8,
    path: ?[]const u8 = null,
    severity: Severity = .@"error",
    line: u32 = 1,
    column: u32 = 1,
    endLine: ?u32 = null,
    endColumn: ?u32 = null,
    source: ?[]const u8 = null,
    /// A number or a text.
    code: ?json.Value = null,
};
pub const Problems = struct { owner: []const u8, diagnostics: []Problem };

pub const Test = struct { testId: []const u8, path: []const u8, name: []const u8, line: u32 = 1, column: u32 = 1 };
pub const Status = enum { passed, failed, skipped, leaked, timed_out };
pub const Outcome = struct {
    runId: []const u8,
    testId: ?[]const u8 = null,
    name: []const u8 = "",
    status: Status,
    durationMs: f64 = 0,
    message: ?[]const u8 = null,

    pub fn is_failing(outcome: *const Outcome) bool {
        return outcome.status == .failed or outcome.status == .leaked or outcome.status == .timed_out;
    }
};
pub const Summary = struct { runId: []const u8, passed: u32 = 0, failed: u32 = 0, skipped: u32 = 0, leaked: u32 = 0, durationMs: f64 = 0 };

pub const Result = struct {
    instrumentationMs: f64 = 0,
    compilationMs: f64 = 0,
    executionMs: f64 = 0,
    exitCode: ?i64 = null,
    signal: ?[]const u8 = null,
    timedOut: bool = false,
    cancelled: bool = false,
    reason: ?[]const u8 = null,

    pub fn is_good(result: *const Result) bool {
        return result.exitCode == 0 and !result.timedOut;
    }

    /// What to say when Atomis ended the program by a limit that the state does not name, as it does
    /// with a timeout.
    pub fn stopped_because(result: *const Result) ?[]const u8 {
        const reason = result.reason orelse return null;
        if (result.cancelled) return null;
        if (!std.mem.endsWith(u8, reason, " limit exceeded")) return null;
        if (std.mem.startsWith(u8, reason, "probes")) return "Atomis stopped the program: it had too many values to show.\n";
        return "Atomis stopped the program: it wrote more than a run may write.\n";
    }

    /// Whether there was a program: the compiler did not refuse it.
    pub fn did_run(result: *const Result) bool {
        return result.executionMs > 0;
    }
};
pub const Finished = struct { runId: []const u8, result: Result };

pub const Dependency = struct { name: []const u8, version: []const u8 = "", indirect: ?bool = null };
pub const Dependencies = struct {
    language: []const u8 = "",
    supported: bool = false,
    manifest: ?[]const u8 = null,
    inputHint: ?[]const u8 = null,
    runsUntrustedCode: bool = false,
    dependencies: []Dependency = &.{},
};
pub const Work = enum { idle, installing, removing, failed };
pub const DependencyState = struct { state: Work, name: ?[]const u8 = null, @"error": ?[]const u8 = null };

pub const File = struct { path: []const u8, uri: []const u8 = "", source: []const u8 = "" };
pub const Files = struct { files: ?[]File = null, revision: ?u64 = null };
pub const Changed = struct { path: []const u8 = "", source: []const u8 = "", revision: u64 = 0 };
pub const Workspace = struct { id: []const u8, name: []const u8, language: []const u8 = "", createdAt: f64 = 0, updatedAt: f64 = 0 };

pub const Session = struct {
    sessionId: []const u8,
    authToken: []const u8,
    language: []const u8,
    documentUri: []const u8 = "",
    toolchains: json.Value = .null,
    files: []File = &.{},
    degraded: json.Value = .null,
    sandboxSupport: []const u8 = "",
    sandbox: ?bool = null,
    workspace: ?Workspace = null,
    input: []const u8 = "",
    httpPort: u16 = 0,

    /// Why a part of the server cannot do its work, or null if it can.
    pub fn degraded_by(session: *const Session, name: []const u8) ?[]const u8 {
        if (session.degraded != .object) return null;
        const found = session.degraded.object.get(name) orelse return null;
        return if (found == .string) found.string else "it is not here";
    }

    /// Why nobody helps with the files of a language, or null if its server is there.
    pub fn has_no_server(session: *const Session, language: Language) ?[]const u8 {
        var room: [16]u8 = undefined;
        return session.degraded_by(std.fmt.bufPrint(&room, "{t}-lsp", .{language}) catch unreachable);
    }

    /// The version of the tool that runs a language, or null if there is none.
    pub fn tool_of(session: *const Session, language: []const u8, name: []const u8) ?[]const u8 {
        if (session.toolchains != .object) return null;
        const pair = session.toolchains.object.get(language) orelse return null;
        if (pair != .object) return null;
        const found = pair.object.get(name) orelse return null;
        return if (found == .string) found.string else null;
    }
};

/// What every event has.
pub const Head = struct { type: []const u8, documentVersion: ?u64 = null, runId: ?[]const u8 = null, state: ?[]const u8 = null, count: ?u32 = null, message: ?[]const u8 = null, chunk: ?[]const u8 = null };

/// With texts of its own, for `deinit`.
pub fn parse(comptime T: type, gpa: Allocator, bytes: []const u8) !Parsed(T) {
    return json.parseFromSlice(T, gpa, bytes, .{ .ignore_unknown_fields = true, .allocate = .alloc_always });
}

/// A message for the server. What is null is not in it.
pub fn write(gpa: Allocator, message: anytype) ![]u8 {
    return json.Stringify.valueAlloc(gpa, message, .{ .emit_null_optional_fields = false });
}

/// The path in the project of one of an event: `src/lib/a.zig` is `lib/a.zig`, and none is the entry.
pub fn path_of(path: ?[]const u8, entry: []const u8) []const u8 {
    const whole = path orelse return entry;
    return if (std.mem.startsWith(u8, whole, "src/")) whole["src/".len..] else whole;
}

test "an event with fields that nobody knows, and a message without what is null" {
    const gpa = std.testing.allocator;
    const value = try parse(Value, gpa,
        \\{"type":"probe_value","runId":"r","probeId":"p","line":3,"typeName":"u8","new":{"a":[1]},"bits":8,
        \\"fields":[{"name":"x","typeName":"i32","offset":4,"size":4,"preview":"1"}]}
    );
    defer value.deinit();
    try std.testing.expectEqual(8, value.value.bits);
    try std.testing.expectEqual(4, value.value.fields.?[0].offset);
    const text = try write(gpa, .{ .type = "run.request", .language = @as(?[]const u8, null), .version = 2 });
    defer gpa.free(text);
    try std.testing.expectEqualStrings("{\"type\":\"run.request\",\"version\":2}", text);
    try std.testing.expectEqualStrings("a.zig", path_of("src/a.zig", "main.zig"));
    try std.testing.expectEqualStrings("main.zig", path_of(null, "main.zig"));
}
