//! The seven languages of Atomis: their files, their commands, and the units in which each part of the
//! server counts the columns.
const std = @import("std");

pub const Language = enum {
    zig,
    rust,
    go,
    ts,
    py,
    c,
    cpp,

    pub fn pack(language: Language) *const Pack {
        return &packs[@backingInt(language)];
    }

    pub fn of(name: []const u8) ?Language {
        return std.meta.stringToEnum(Language, name);
    }

    /// The one that runs a file.
    pub fn of_path(path: []const u8) ?Language {
        for (packs, 0..) |one, index| for (one.ends) |end| {
            if (std.mem.endsWith(u8, path, end)) return @fromBackingInt(@intCast(index));
        };
        return null;
    }

    /// The one whose server knows a file. A header does not run, but clangd knows it: a `.hpp` is C++,
    /// and a `.h` is what the session is.
    pub fn of_server(path: []const u8, session: Language) ?Language {
        if (of_path(path)) |language| return language;
        if (std.mem.endsWith(u8, path, ".hpp")) return .cpp;
        if (std.mem.endsWith(u8, path, ".h")) return if (session == .cpp) .cpp else .c;
        return null;
    }
};

pub const all = std.enums.values(Language);

pub const Pack = struct {
    label: []const u8,
    ends: []const []const u8,
    entry: []const u8,
    /// As the protocol of language servers calls it.
    id: []const u8,
    server: []const u8,
    run: []const u8,
    run_tests: []const u8,
    /// Where the tests come from, when there are some and when there are none.
    tests: [2][]const u8,
};

const packs = [_]Pack{
    .{
        .label = "Zig",
        .ends = &.{".zig"},
        .entry = "main.zig",
        .id = "zig",
        .server = "zls",
        .run = "zig build run",
        .run_tests = "zig test",
        .tests = .{ "come from the file's test \"…\" blocks", "write test \"name\" { … } and it shows up here" },
    },
    .{
        .label = "Rust",
        .ends = &.{".rs"},
        .entry = "main.rs",
        .id = "rust",
        .server = "rust-analyzer",
        .run = "cargo run",
        .run_tests = "cargo test",
        .tests = .{ "come from the file's #[test] fns", "write #[test] fn name() { … } and it shows up here" },
    },
    .{
        .label = "Go",
        .ends = &.{".go"},
        .entry = "main.go",
        .id = "go",
        .server = "gopls",
        .run = "go run",
        .run_tests = "go test",
        .tests = .{ "come from func TestXxx in *_test.go", "write func TestName(t *testing.T) { … } in a *_test.go" },
    },
    .{
        .label = "TypeScript",
        .ends = &.{ ".ts", ".js", ".mjs", ".cjs" },
        .entry = "main.ts",
        .id = "typescript",
        .server = "tsserver",
        .run = "node main.ts",
        .run_tests = "node --test",
        .tests = .{ "come from test()/it() in *.test.ts", "write test('name', () => { … }) in a *.test.ts" },
    },
    .{
        .label = "Python",
        .ends = &.{".py"},
        .entry = "main.py",
        .id = "python",
        .server = "pyright",
        .run = "python3 main.py",
        .run_tests = "python3 tests",
        .tests = .{ "come from def test_* in test_*.py", "write def test_name(): … in a test_*.py" },
    },
    .{
        .label = "C",
        .ends = &.{".c"},
        .entry = "main.c",
        .id = "c",
        .server = "clangd",
        .run = "clang main.c && ./a.out",
        .run_tests = "tests",
        .tests = .{ "come from void test_*(void) in *_test.c", "write void test_name(void) { … } in a *_test.c" },
    },
    .{
        .label = "C++",
        .ends = &.{ ".cpp", ".cc" },
        .entry = "main.cpp",
        .id = "cpp",
        .server = "clangd",
        .run = "clang++ main.cpp && ./a.out",
        .run_tests = "tests",
        .tests = .{ "come from void test_*() in *_test.cpp", "write void test_name() { … } in a *_test.cpp" },
    },
};

/// The name of a language for its server, which for some files is not the one of the pack.
pub fn id_of(path: []const u8, language: Language) []const u8 {
    for ([_][]const u8{ ".js", ".mjs", ".cjs" }) |end| if (std.mem.endsWith(u8, path, end)) return "javascript";
    return language.pack().id;
}

// Columns -----------------------------------------------------------------------------------------

/// Columns start at 1, and each part of the server counts them in its own way. The earlier native version
/// has a table of them, and the server has changed since then: now it gives the ones of the compilers, and
/// the ones of the parser of Python, in UTF-16.
pub const Unit = enum { bytes, code_points, utf16 };

pub const Source = union(enum) {
    /// Where a value or a log is.
    probe,
    /// The owner of a diagnostic.
    diagnostic: []const u8,
    a_test,
};

pub fn unit_of(language: Language, source: Source) Unit {
    switch (source) {
        .a_test => return .bytes,
        .probe => return switch (language) {
            .zig, .rust => .code_points,
            .ts => .utf16,
            .go, .py, .c, .cpp => .bytes,
        },
        .diagnostic => |owner| {
            const Owner = enum { compiler, runtime, @"atomis-instrumenter" };
            // Any other one is a language server. The server counts again what each compiler says.
            const known = std.meta.stringToEnum(Owner, owner) orelse return .utf16;
            if (known == .compiler) return .utf16;
            return switch (language) {
                .ts => .utf16,
                .rust, .zig => if (known == .runtime) .bytes else .code_points,
                .py => if (known == .runtime) .bytes else .utf16,
                .go, .c, .cpp => .bytes,
            };
        },
    }
}

/// The byte of a line where a column is. It stays in the line and where a letter starts.
pub fn byte_of(line: []const u8, column: u64, unit: Unit) usize {
    const wanted = column -| 1;
    if (unit == .bytes) {
        var at: usize = @intCast(@min(wanted, line.len));
        while (at > 0 and at < line.len and line[at] & 0xC0 == 0x80) at -= 1;
        return at;
    }
    var at: usize = 0;
    var units: u64 = 0;
    while (at < line.len) {
        const size = @min(std.unicode.utf8ByteSequenceLength(line[at]) catch 1, line.len - at);
        // A letter of 4 bytes is two units of UTF-16.
        const wide: u64 = if (unit == .utf16 and size == 4) 2 else 1;
        if (units + wide > wanted) return at;
        units += wide;
        at += size;
    }
    return line.len;
}

const testing = std.testing;

test "the language of a file, to run it and for its server" {
    try testing.expectEqual(.ts, Language.of_path("web/a.mjs"));
    try testing.expectEqual(.cpp, Language.of_path("main.cc"));
    try testing.expectEqual(null, Language.of_path("a.hpp"));
    try testing.expectEqual(.cpp, Language.of_server("a.hpp", .c));
    try testing.expectEqual(.c, Language.of_server("a.h", .rust));
    try testing.expectEqual(.cpp, Language.of_server("a.h", .cpp));
    try testing.expectEqual(null, Language.of_server("notes.md", .c));
    try testing.expectEqualStrings("javascript", id_of("a.js", .ts));
    for (all) |one| try testing.expectEqual(one, Language.of_path(one.pack().entry));
}

test "one place in every unit" {
    const line = "s = \"é😀\"; x";
    const x = std.mem.findScalar(u8, line, 'x').?;
    try testing.expectEqual(x, byte_of(line, 15, .bytes));
    try testing.expectEqual(x, byte_of(line, 11, .code_points));
    try testing.expectEqual(x, byte_of(line, 12, .utf16));
    // Out of the line, and inside of a letter.
    try testing.expectEqual(0, byte_of(line, 0, .utf16));
    try testing.expectEqual(line.len, byte_of(line, 99, .bytes));
    try testing.expectEqual(line.len, byte_of(line, 99, .code_points));
    try testing.expectEqual(5, byte_of(line, 7, .bytes));
    try testing.expectEqual(7, byte_of(line, 8, .utf16));
}

test "the unit of each part of the server" {
    try testing.expectEqual(.bytes, unit_of(.py, .probe));
    try testing.expectEqual(.code_points, unit_of(.zig, .{ .diagnostic = "atomis-instrumenter" }));
    try testing.expectEqual(.code_points, unit_of(.zig, .probe));
    try testing.expectEqual(.utf16, unit_of(.zig, .{ .diagnostic = "compiler" }));
    try testing.expectEqual(.utf16, unit_of(.py, .{ .diagnostic = "atomis-instrumenter" }));
    try testing.expectEqual(.bytes, unit_of(.rust, .{ .diagnostic = "runtime" }));
    try testing.expectEqual(.utf16, unit_of(.ts, .{ .diagnostic = "compiler" }));
    try testing.expectEqual(.utf16, unit_of(.zig, .{ .diagnostic = "zls" }));
    try testing.expectEqual(.bytes, unit_of(.ts, .a_test));
}
