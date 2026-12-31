//! What goes beside each line of the file that is open: the values, the logs, the problems and the
//! tests of the last run. It is made again when one of them changes, and it knows nothing of a window.
const std = @import("std");
const wire = @import("wire.zig");
const run_zig = @import("run.zig");
const output_zig = @import("output.zig");
const values = @import("values.zig");
const Language = @import("language.zig").Language;
const Allocator = std.mem.Allocator;
const Run = run_zig.Run;

pub const Tone = enum { value, log, wrong_log, wrong, warning, information, good_test, bad_test };
pub const Number = enum { usual, good, bad };
pub const Glyph = enum { none, possible, chosen };

pub const Note = struct {
    tone: Tone,
    text: []const u8,
    /// The text changed since, so it has a line through it.
    is_old: bool = false,
    /// What the pointer shows over it.
    more: []const u8 = "",
    /// The value that the panel of its bits opens for.
    probe: []const u8 = "",
};

pub const Line = struct {
    /// From 1.
    line: u32,
    notes: std.ArrayList(Note) = .empty,
    /// The worst of its problems tints the line.
    severity: ?wire.Severity = null,
    number: Number = .usual,
    glyph: Glyph = .none,
    /// What a click in the gutter chooses.
    probe: []const u8 = "",
};

pub const From = struct {
    run: *const Run,
    moves: *const run_zig.Moves,
    path: []const u8,
    entry: []const u8,
    lines_count: u64,
    /// Of every owner, the language servers too.
    problems: []const run_zig.Problem,
    chosen: []const []const u8 = &.{},
    format: values.Format = .dec,
    language: ?Language = null,
    has_logs: bool = true,
};

pub const Overlay = struct {
    /// In the order of the text.
    lines: []const Line = &.{},

    pub fn at(overlay: *const Overlay, line: u64) ?*const Line {
        const index = std.sort.binarySearch(Line, overlay.lines, line, compare) orelse return null;
        return &overlay.lines[index];
    }

    fn compare(line: u64, one: Line) std.math.Order {
        return std.math.order(line, one.line);
    }
};

const Maker = struct {
    arena: Allocator,
    from: *const From,
    lines: std.AutoArrayHashMapUnmanaged(u32, Line) = .empty,

    /// Where a line of an older text is now. Null if it is not there.
    fn place(maker: *Maker, version: u64, line: u32) !?*Line {
        if (line == 0) return null;
        const now = maker.from.moves.now_of(version, line) orelse return null;
        if (now > maker.from.lines_count) return null;
        const entry = try maker.lines.getOrPut(maker.arena, now);
        if (!entry.found_existing) entry.value_ptr.* = .{ .line = now };
        return entry.value_ptr;
    }

    fn is_here(maker: *const Maker, path: ?[]const u8) bool {
        return std.mem.eql(u8, wire.path_of(path, maker.from.entry), maker.from.path);
    }

    fn add_values(maker: *Maker) !void {
        const from = maker.from;
        const probes = from.run.probes orelse return;
        for (probes.value.probes) |*probe| {
            if (!probe.supported or !maker.is_here(probe.path)) continue;
            const line = try maker.place(from.run.probes_version, probe.originalRange.startLine) orelse continue;
            // A click takes the first one of the line.
            if (line.probe.len == 0) line.probe = probe.probeId;
            const is_chosen = for (from.chosen) |id| {
                if (std.mem.eql(u8, id, probe.probeId)) break true;
            } else false;
            if (is_chosen) line.glyph = .chosen else if (line.glyph == .none) line.glyph = .possible;
            if (probe.insertionByte == null) continue;
            const value = from.run.value_of(probe.probeId) orelse continue;
            const now = &value.now.value;
            var room: [values.text_most]u8 = undefined;
            const text = values.show(&room, .{
                .text = now.preview,
                .type_name = now.typeName,
                .bits = now.bits,
                .size = now.sizeBytes,
                .alignment = now.alignBytes,
                .has_fields = if (now.fields) |fields| fields.len > 0 else false,
            }, from.format, from.language);
            const times = if (now.count > 1) try std.fmt.allocPrint(maker.arena, " ×{d}", .{now.count}) else "";
            var more: std.Io.Writer.Allocating = .init(maker.arena);
            more.writer.print("{s}: {s}", .{ now.name, now.typeName }) catch return error.OutOfMemory;
            for (value.history.items) |one| more.writer.print("\n{s}", .{one}) catch return error.OutOfMemory;
            try line.notes.append(maker.arena, .{
                .tone = .value,
                .text = try std.fmt.allocPrint(maker.arena, "{s} : {s}{s}", .{ output_zig.first_line(text), now.typeName, times }),
                .is_old = from.run.is_stale or from.run.is_older(value),
                .more = more.written(),
                .probe = probe.probeId,
            });
        }
    }

    fn add_logs(maker: *Maker) !void {
        const from = maker.from;
        if (!from.has_logs) return;
        for (try from.run.output.logs(maker.arena, from.path, from.entry)) |*log| {
            const line = try maker.place(from.run.version, log.line) orelse continue;
            const text, const is_cut = output_zig.preview(from.run.output.entries.items[log.entry].text);
            const times = if (log.count > 1) try std.fmt.allocPrint(maker.arena, " ×{d}", .{log.count}) else "";
            const history = try from.run.output.log_history(maker.arena, from.path, from.entry, log.line);
            try line.notes.append(maker.arena, .{
                .tone = if (log.is_wrong) .wrong_log else .log,
                .text = try std.fmt.allocPrint(maker.arena, "⇢ {s}{s}{s}", .{ text, if (is_cut) "…" else "", times }),
                .is_old = from.run.is_stale,
                .more = try std.mem.join(maker.arena, "\n", history),
            });
        }
    }

    fn add_problems(maker: *Maker) !void {
        const arena = maker.arena;
        // The words of each line, and which owner the worst one has.
        const Said = struct { words: std.ArrayList(u8) = .empty, owner: []const u8 = "", own: std.ArrayList(*const wire.Problem) = .empty };
        var all: std.AutoArrayHashMapUnmanaged(u32, Said) = .empty;
        for (maker.from.problems) |*problem| {
            if (!maker.is_here(problem.own.path)) continue;
            const line = try maker.place(problem.version, problem.own.line) orelse continue;
            const said = (try all.getOrPutValue(arena, line.line, .{})).value_ptr;
            for (said.own.items) |known| {
                if (known.severity == problem.own.severity and std.mem.eql(u8, known.message, problem.own.message)) break;
            } else {
                // The first ones of `Severity` are the worst.
                if (line.severity == null or @backingInt(problem.own.severity) < @backingInt(line.severity.?)) {
                    line.severity = problem.own.severity;
                    said.owner = problem.owner;
                }
                try said.own.append(arena, problem.own);
                if (said.words.items.len > 0) try said.words.appendSlice(arena, "  •  ");
                if (problem.own.code) |code| switch (code) {
                    .string => |text| if (text.len > 0) try said.words.print(arena, "{s}: ", .{text}),
                    .integer => |number| try said.words.print(arena, "{d}: ", .{number}),
                    else => {},
                };
                try said.words.appendSlice(arena, problem.own.message);
            }
        }
        for (all.keys(), all.values()) |number, *said| {
            const line = maker.lines.getPtr(number).?;
            const severity = line.severity.?;
            const sign = if (severity == .@"error") "×" else "△";
            // One line of the text has room for one line of a message.
            const flat = try arena.dupe(u8, std.mem.trimEnd(u8, said.words.items, "\n "));
            std.mem.replaceScalar(u8, flat, '\n', ' ');
            try line.notes.append(arena, .{
                .tone = switch (severity) {
                    .@"error" => .wrong,
                    .warning => .warning,
                    .information, .hint => .information,
                },
                .text = try std.fmt.allocPrint(arena, "{s} {s}", .{ sign, flat }),
                .more = try std.fmt.allocPrint(arena, "{s} — {s}", .{ said.owner, said.words.items }),
            });
        }
    }

    fn add_tests(maker: *Maker) !void {
        const from = maker.from;
        for (from.run.all_tests()) |*one| {
            if (!maker.is_here(one.path)) continue;
            const line = try maker.place(from.run.tests_version, one.line) orelse continue;
            const outcome = from.run.outcome_of(one.testId);
            const is_failing = if (outcome) |known| known.is_failing() else false;
            line.number = if (is_failing) .bad else if (line.number == .bad) .bad else .good;
            const known = outcome orelse continue;
            // The words of a problem are about the same, and longer.
            if (line.severity != null) continue;
            const text = if (is_failing)
                try std.fmt.allocPrint(maker.arena, "✗ {s}", .{output_zig.first_line(known.message orelse "test failing")})
            else if (known.status == .skipped)
                "− skipped"
            else if (known.durationMs < 0.05)
                "✓ ok"
            else
                try std.fmt.allocPrint(maker.arena, "✓ {d:.1}ms", .{known.durationMs});
            try line.notes.append(maker.arena, .{
                .tone = if (is_failing) .bad_test else .good_test,
                .text = text,
                .more = known.message orelse one.name,
            });
        }
    }
};

/// Everything of the arena lives as long as the answer, which also points into the run.
pub fn make(arena: Allocator, from: *const From) !Overlay {
    var maker: Maker = .{ .arena = arena, .from = from };
    try maker.add_values();
    try maker.add_logs();
    try maker.add_problems();
    try maker.add_tests();
    const lines = maker.lines.values();
    std.mem.sort(Line, lines, {}, struct {
        fn is_before(_: void, left: Line, right: Line) bool {
            return left.line < right.line;
        }
    }.is_before);
    return .{ .lines = lines };
}

const testing = std.testing;

fn hear(run: *Run, text: []const u8) !void {
    const head = try wire.parse(wire.Head, testing.allocator, text);
    defer head.deinit();
    try testing.expect(try run.hear(&head.value, text, 1, 1000));
}

fn expect_notes(overlay: *const Overlay, line: u32, expected: []const []const u8) !void {
    const own = overlay.at(line) orelse return testing.expectEqual(0, expected.len);
    try testing.expectEqual(expected.len, own.notes.items.len);
    for (expected, own.notes.items) |text, *note| try testing.expectEqualStrings(text, note.text);
}

const events = [_][]const u8{
    \\{"type":"run.state","documentVersion":1,"runId":"r","state":"instrumenting"}
    ,
    \\{"type":"probe.catalog","documentVersion":1,"probes":[{"probeId":"p","path":"src/main.c","name":"x","insertionByte":4,"originalRange":{"startLine":2}},{"probeId":"q","originalRange":{"startLine":3}},{"probeId":"n","supported":false,"originalRange":{"startLine":4}},{"probeId":"o","path":"src/other.c","insertionByte":1,"originalRange":{"startLine":2}}]}
    ,
    \\{"type":"probe_value","documentVersion":1,"runId":"r","probeId":"p","line":2,"name":"x","typeName":"int","preview":"41","count":1}
    ,
    \\{"type":"probe_value","documentVersion":1,"runId":"r","probeId":"p","line":2,"name":"x","typeName":"int","preview":"42","count":2}
    ,
    \\{"type":"probe_value","documentVersion":1,"runId":"r","probeId":"q","line":3,"name":"y","typeName":"int","preview":"1"}
    ,
    \\{"type":"output","documentVersion":1,"runId":"r","chunk":"hi\n","sourceLocation":{"path":"src/main.c","line":5}}
    ,
    \\{"type":"test.catalog","documentVersion":1,"tests":[{"testId":"a","path":"src/main.c","name":"a","line":7},{"testId":"b","path":"src/main.c","name":"b","line":8},{"testId":"c","path":"src/main.c","name":"c","line":9}]}
    ,
    \\{"type":"test.result","documentVersion":1,"runId":"r","testId":"a","name":"a","status":"passed","durationMs":0.01}
    ,
    \\{"type":"test.result","documentVersion":1,"runId":"r","testId":"b","name":"b","status":"failed","message":"1 is not 2\nat b"}
    ,
    \\{"type":"diagnostics","documentVersion":1,"owner":"compiler","diagnostics":[{"message":"unused","severity":"warning","line":9,"code":"W1"},{"message":"no\nsuch name","severity":"error","line":9,"code":7},{"message":"far","line":90}]}
    ,
};

test "each part of a run goes beside its line" {
    var run: Run = .init(testing.allocator);
    defer run.deinit();
    for (events) |event| try hear(&run, event);
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var moves: run_zig.Moves = .{};
    defer moves.deinit(testing.allocator);
    var from: From = .{
        .run = &run,
        .moves = &moves,
        .path = "main.c",
        .entry = "main.c",
        .lines_count = 20,
        .problems = try run.all_problems(arena.allocator(), "main.c"),
        .chosen = &.{"q"},
        .format = .hex,
        .language = .c,
    };
    const overlay = try make(arena.allocator(), &from);
    try expect_notes(&overlay, 2, &.{"0x0000002A : int ×2"});
    try testing.expectEqualStrings("x: int\n41\n42", overlay.at(2).?.notes.items[0].more);
    // Without a place for its value, a probe is only something to choose.
    try expect_notes(&overlay, 3, &.{});
    try testing.expectEqual(.chosen, overlay.at(3).?.glyph);
    try testing.expectEqual(.possible, overlay.at(2).?.glyph);
    try testing.expectEqual(null, overlay.at(4));
    try expect_notes(&overlay, 5, &.{"⇢ hi"});
    try expect_notes(&overlay, 7, &.{"✓ ok"});
    try expect_notes(&overlay, 8, &.{"✗ 1 is not 2"});
    try testing.expectEqual(.bad, overlay.at(8).?.number);
    try expect_notes(&overlay, 9, &.{"× W1: unused  •  7: no such name"});
    try testing.expectEqual(.@"error", overlay.at(9).?.severity);
    try testing.expectEqual(.good, overlay.at(9).?.number);
    // One for each line that has something, and the one out of the file is not there.
    try testing.expectEqual(6, overlay.lines.len);

    // Two lines more before the third one: all goes down but the value, which is old.
    try moves.add(testing.allocator, 2, "1\n2\n3\n4", "1\n2\na\nb\n3\n4");
    run.edited();
    from.has_logs = false;
    const later = try make(arena.allocator(), &from);
    try testing.expect(later.at(2).?.notes.items[0].is_old);
    try testing.expectEqual(null, later.at(7));
    try expect_notes(&later, 9, &.{"✓ ok"});
    try testing.expectEqual(.chosen, later.at(5).?.glyph);
    from.path = "other.c";
    const other = try make(arena.allocator(), &from);
    try testing.expectEqual(1, other.lines.len);
}
