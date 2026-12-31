//! The programs of examples that Atomis has: each idea once, in every language that has a take on it.
//! Their sources are the ones of the `demos` folder of Atomis, as they are.
const std = @import("std");
const wire = @import("wire.zig");
const client_zig = @import("client.zig");
const Language = @import("language.zig").Language;
const languages = @import("language.zig").all;

pub const Version = struct {
    source: []const u8,
    dependencies: []const []const u8 = &.{},
    /// The framework, when it is what sets it apart.
    variant: []const u8 = "",
};

pub const Kind = struct {
    title: []const u8,
    summary: []const u8,
    input: []const u8 = "",
    is_typed: bool = false,
    serves: bool = false,
    versions: std.EnumArray(Language, ?Version),

    /// Each word that somebody wrote is in what the demo says of itself. Nothing written is all.
    pub fn matches(kind: *const Kind, language: Language, written: []const u8) bool {
        const version = kind.versions.get(language) orelse return false;
        var words = std.mem.tokenizeAny(u8, written, " \t");
        next: while (words.next()) |word| {
            for ([_][]const u8{ kind.title, kind.summary, language.pack().label, @tagName(language), version.variant }) |text| {
                if (std.ascii.findIgnoreCase(text, word) != null) continue :next;
            }
            return false;
        }
        return true;
    }

    /// A session with this demo, whose list of files is in `file`.
    pub fn seed(kind: *const Kind, language: Language, file: *[1]wire.File) ?client_zig.Seed {
        const version = kind.versions.get(language) orelse return null;
        file[0] = .{ .path = language.pack().entry, .source = version.source };
        return .{
            .language = language,
            .files = file,
            .input = kind.input,
            .dependencies = version.dependencies,
            .serves = kind.serves,
            .types = kind.is_typed,
        };
    }
};

fn in_all(comptime folder: []const u8) std.EnumArray(Language, ?Version) {
    var versions: std.EnumArray(Language, ?Version) = .initFill(null);
    for (languages) |language| versions.set(language, .{ .source = @embedFile("demos/" ++ folder ++ "/" ++ language.pack().entry) });
    return versions;
}

const on_frameworks = blk: {
    var versions: std.EnumArray(Language, ?Version) = .initFill(null);
    versions.set(.ts, .{
        .source = @embedFile("demos/rest-express/main.ts"),
        .dependencies = &.{ "express@5.2.1", "@types/express@5.0.6" },
        .variant = "Express",
    });
    versions.set(.py, .{
        .source = @embedFile("demos/rest-fastapi/main.py"),
        .dependencies = &.{ "fastapi==0.128.8", "uvicorn==0.39.0" },
        .variant = "FastAPI",
    });
    versions.set(.go, .{
        .source = @embedFile("demos/rest-gin/main.go"),
        .dependencies = &.{"github.com/gin-gonic/gin@v1.10.1"},
        .variant = "gin",
    });
    versions.set(.rust, .{
        .source = @embedFile("demos/rest-axum/main.rs"),
        .dependencies = &.{ "axum", "tokio[full]", "serde[derive]", "serde_json" },
        .variant = "axum",
    });
    break :blk versions;
};

pub const kinds = [_]Kind{
    .{
        .title = "Calculator REPL",
        .summary = "Reads your input line by line: run it and answer under the output — 2 + 3, sum, help, quit. Auto Run plays a sample session from the Input text.",
        .input = "2 + 3\n10 / 4\n7 / 0\nsum\nquit\n",
        .is_typed = true,
        .versions = in_all("repl"),
    },
    .{
        .title = "Mini Redis",
        .summary = "A key-value store with a redis-cli REPL — SET, GET, DEL, EXISTS, INCR, KEYS, DBSIZE, FLUSHALL. Every write goes to a log file that the next run replays into memory: run it twice and the data is still there.",
        // Each run adds one to `visits`, so what stays can be seen.
        .input = "SET greeting hello\nINCR visits\nGET greeting\nKEYS\nQUIT\n",
        .is_typed = true,
        .versions = in_all("redis"),
    },
    .{
        .title = "REST API",
        .summary = "A todo-list API on the standard library alone — routes, JSON and status codes written out by hand, the way a framework would. Opens running as a server, with its endpoints in the HTTP view to call.",
        .serves = true,
        .versions = in_all("rest"),
    },
    .{
        .title = "REST API on a framework",
        .summary = "The same todo-list API on the framework people use for it. Its packages install when it opens (the first run of axum compiles them, so give it a minute), then it serves.",
        .serves = true,
        .versions = on_frameworks,
    },
};

test "the demos that somebody looks for" {
    try std.testing.expect(kinds[0].matches(.py, "repl python"));
    try std.testing.expect(!kinds[0].matches(.py, "repl rust"));
    try std.testing.expect(kinds[3].matches(.go, "GIN"));
    try std.testing.expect(!kinds[3].matches(.c, ""));
    var file: [1]wire.File = undefined;
    const seed = kinds[2].seed(.c, &file).?;
    try std.testing.expect(seed.serves and seed.files[0].source.len > 1000);
    try std.testing.expectEqualStrings("main.c", seed.files[0].path);
    try std.testing.expectEqual(null, kinds[3].seed(.zig, &file));
    try std.testing.expect(!seed.types and kinds[0].seed(.py, &file).?.types);
}

test "the routes of the demos that serve" {
    const http = @import("http.zig");
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (languages) |language| {
        const source = kinds[2].versions.get(language).?.source;
        const routes = try http.routes_of(arena.allocator(), &.{.{ .path = language.pack().entry, .source = source }});
        try std.testing.expect(routes.len >= 3);
    }
}
