//! What a program wrote: without the orders for a terminal, in rows that fold what repeats, and beside
//! the line that wrote it.
const std = @import("std");
const wire = @import("wire.zig");
const Allocator = std.mem.Allocator;

pub const entries_max = 500;
const loop_least = 4;
const trace_least = 3;
const log_letters_max = 120;
const log_history_max = 20;

/// Takes out colours, moves and titles. What comes after a carriage return goes over what was before,
/// as the frames of a progress bar.
pub fn clean(gpa: Allocator, text: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.ensureTotalCapacity(gpa, text.len);
    var line_start: usize = 0;
    var at: usize = 0;
    var has_return = false;
    while (at < text.len) {
        switch (text[at]) {
            0x1B => {
                at = escape_end(text, at);
                continue;
            },
            // It takes away the line only when something else is written.
            '\r' => has_return = true,
            '\n' => {
                has_return = false;
                out.appendAssumeCapacity('\n');
                line_start = out.items.len;
            },
            else => |letter| {
                if (has_return) out.shrinkRetainingCapacity(line_start);
                has_return = false;
                out.appendAssumeCapacity(letter);
            },
        }
        at += 1;
    }
    return out.toOwnedSlice(gpa);
}

fn escape_end(text: []const u8, start: usize) usize {
    var at = start + 1;
    if (at >= text.len) return at;
    switch (text[at]) {
        '[' => {
            at += 1;
            while (at < text.len and (text[at] < 0x40 or text[at] > 0x7E)) at += 1;
            return @min(at + 1, text.len);
        },
        ']' => {
            while (at < text.len) : (at += 1) {
                if (text[at] == 0x07) return at + 1;
                if (text[at] == 0x1B) return if (at + 1 < text.len and text[at + 1] == '\\') at + 2 else at;
            }
            return at;
        },
        else => return at + 1,
    }
}

pub const Mention = struct { path: []const u8, line: u32, column: u32 = 1 };

/// The place that a text says of a file of the session, as a traceback does. Python says last where it
/// went wrong, and the others first.
pub fn mention_of(text: []const u8, path: []const u8) ?Mention {
    var found: ?Mention = null;
    var from: usize = 0;
    while (std.mem.findPos(u8, text, from, path)) |at| {
        from = at + path.len;
        if (at > 0 and std.mem.findScalar(u8, "/\\\" (\t\n", text[at - 1]) == null) continue;
        const rest = text[from..];
        const python = "\", line ";
        if (std.mem.startsWith(u8, rest, python)) {
            const line = number_at(rest[python.len..]) orelse continue;
            found = .{ .path = path, .line = line[0] };
        } else if (rest.len > 0 and rest[0] == ':') {
            const line = number_at(rest[1..]) orelse continue;
            const after = rest[1 + line[1] ..];
            const column = if (after.len > 0 and after[0] == ':') number_at(after[1..]) else null;
            return .{ .path = path, .line = line[0], .column = if (column) |one| one[0] else 1 };
        }
    }
    return found;
}

/// The number that a text starts with, from 1, and how many letters it has.
fn number_at(text: []const u8) ?struct { u32, usize } {
    var end: usize = 0;
    while (end < text.len and std.ascii.isDigit(text[end])) end += 1;
    const number = std.fmt.parseInt(u32, text[0..end], 10) catch return null;
    return if (number == 0) null else .{ number, end };
}

test "the place that a traceback says" {
    const python = "Traceback (most recent call last):\n  File \"/tmp/s/generated/main.py\", line 4, in <module>\n    f()\n  File \"/tmp/s/generated/main.py\", line 2, in f\nValueError: boom";
    try std.testing.expectEqualDeep(Mention{ .path = "main.py", .line = 2 }, mention_of(python, "main.py").?);
    try std.testing.expectEqualDeep(Mention{ .path = "main.rs", .line = 3, .column = 5 }, mention_of("panicked at src/main.rs:3:5:\nboom main.rs:9", "main.rs").?);
    try std.testing.expectEqualDeep(Mention{ .path = "a.go", .line = 7 }, mention_of("\t/x/src/a.go:7 +0x1d", "a.go").?);
    for ([_][]const u8{ "notmain.py:3", "main.py", "main.py:x", "main.py:0", "\"main.py\", line " }) |text| {
        try std.testing.expectEqual(null, mention_of(text, "main.py"));
    }
}

pub const Kind = enum { program, wrong, typed };

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    kind: Kind,
    /// Clean, and without its last line break.
    text: []const u8,
    /// It had one, so what comes next is of another line.
    ends_line: bool,
    /// Since the run started.
    time_ms: u64,
    /// It is not used again, so a fold is the same one while the first entries go away.
    number: u64,
    /// The number of the first entry of the same statement, without any other between them.
    first: u64,
    place: ?wire.Place,
};

pub const Row = union(enum) {
    line: u32,
    fold: Fold,
};
pub const Fold = struct {
    /// To know it in the next list of rows.
    number: u64,
    start: u32,
    end: u32,
    is_panic: bool,
};

pub const Log = struct {
    line: u32,
    /// The entry that has the last text of it.
    entry: u32,
    count: u64,
    is_wrong: bool,
};

pub const Output = struct {
    gpa: Allocator,
    entries: std.ArrayList(Entry) = .empty,
    next: u64 = 1,
    /// The first ones, which went away because there were too many.
    dropped: u64 = 0,

    pub fn deinit(output: *Output) void {
        output.clear();
        output.entries.deinit(output.gpa);
    }

    pub fn clear(output: *Output) void {
        for (output.entries.items) |*one| one.arena.deinit();
        output.entries.clearRetainingCapacity();
        output.dropped = 0;
    }

    pub fn add(output: *Output, kind: Kind, chunk: []const u8, time_ms: u64, place: ?wire.Place) !void {
        var arena: std.heap.ArenaAllocator = .init(output.gpa);
        errdefer arena.deinit();
        const own = arena.allocator();
        const text = try clean(own, chunk);
        var kept = place;
        if (kept) |*one| {
            if (one.path) |path| one.path = try own.dupe(u8, path);
            if (one.loop) |*loop| {
                loop.variable = try own.dupe(u8, loop.variable);
                loop.value = try own.dupe(u8, loop.value);
            }
        }
        const number = output.next;
        const last = output.entries.items.len;
        const goes_on = last > 0 and is_same(&output.entries.items[last - 1].place, &kept);
        const entry: Entry = .{
            .arena = undefined,
            .kind = kind,
            .text = if (std.mem.endsWith(u8, text, "\n")) text[0 .. text.len - 1] else text,
            .ends_line = std.mem.endsWith(u8, chunk, "\n") or std.mem.endsWith(u8, chunk, "\r"),
            .time_ms = time_ms,
            .number = number,
            .first = if (goes_on) output.entries.items[last - 1].first else number,
            .place = kept,
        };
        try output.entries.ensureUnusedCapacity(output.gpa, 1);
        if (last == entries_max) {
            var old = output.entries.orderedRemove(0);
            old.arena.deinit();
            output.dropped += 1;
        }
        output.entries.appendAssumeCapacity(entry);
        output.entries.items[output.entries.items.len - 1].arena = arena;
        output.next += 1;
    }

    /// All of it as a terminal would have it: what was written without a line break goes on in the same
    /// line.
    pub fn whole(output: *const Output, gpa: Allocator) ![]u8 {
        var text: std.ArrayList(u8) = .empty;
        errdefer text.deinit(gpa);
        for (output.entries.items) |*entry| {
            try text.appendSlice(gpa, entry.text);
            if (entry.ends_line) try text.append(gpa, '\n');
        }
        return text.toOwnedSlice(gpa);
    }

    fn is_same(left: *const ?wire.Place, right: *const ?wire.Place) bool {
        const one = left.* orelse return false;
        const other = right.* orelse return false;
        if (one.line != other.line or one.column != other.column) return false;
        return std.mem.eql(u8, one.path orelse "", other.path orelse "");
    }

    fn is_panic(entry: *const Entry) bool {
        if (entry.kind != .wrong) return false;
        var rest = entry.text;
        while (std.ascii.findIgnoreCase(rest, "panic:")) |at| {
            if (at == 0 or std.ascii.isWhitespace(rest[at - 1])) return true;
            rest = rest[at + 1 ..];
        }
        return false;
    }

    /// The lines of one statement are a fold, and so is what comes after a panic. Without `folds_loops`
    /// the first ones are not: the answers of a program that reads are not a trace.
    pub fn rows(output: *const Output, arena: Allocator, folds_loops: bool) ![]Row {
        var list: std.ArrayList(Row) = .empty;
        const entries = output.entries.items;
        var at: u32 = 0;
        while (at < entries.len) {
            const entry = &entries[at];
            var end = at + 1;
            if (folds_loops) while (end < entries.len and is_same(&entry.place, &entries[end].place)) : (end += 1) {};
            if (end - at >= loop_least) {
                try list.append(arena, .{ .fold = .{ .number = entry.first, .start = at, .end = end, .is_panic = false } });
                at = end;
                continue;
            }
            try list.append(arena, .{ .line = at });
            at += 1;
            if (!is_panic(entry)) continue;
            end = at;
            while (end < entries.len and entries[end].kind == .wrong and !is_panic(&entries[end])) end += 1;
            if (end - at < trace_least) continue;
            try list.append(arena, .{ .fold = .{ .number = entries[at].number, .start = at, .end = end, .is_panic = true } });
            at = end;
        }
        return list.items;
    }

    /// The last thing that each line of a file wrote.
    pub fn logs(output: *const Output, arena: Allocator, path: []const u8, entry_path: []const u8) ![]Log {
        var list: std.ArrayList(Log) = .empty;
        for (output.entries.items, 0..) |*entry, index| {
            const place = entry.place orelse continue;
            if (!std.mem.eql(u8, wire.path_of(place.path, entry_path), path)) continue;
            if (first_line(entry.text).len == 0) continue;
            const own = for (list.items) |*one| {
                if (one.line == place.line) break one;
            } else blk: {
                try list.append(arena, .{ .line = place.line, .entry = 0, .count = 0, .is_wrong = false });
                break :blk &list.items[list.items.len - 1];
            };
            own.entry = @intCast(index);
            own.count = @max(own.count, place.executionIndex);
            own.is_wrong = own.is_wrong or entry.kind == .wrong;
        }
        return list.items;
    }

    /// The last things that a line wrote, the newest at the end.
    pub fn log_history(output: *const Output, arena: Allocator, path: []const u8, entry_path: []const u8, line: u32) ![]const []const u8 {
        var list: std.ArrayList([]const u8) = .empty;
        for (output.entries.items) |*entry| {
            const place = entry.place orelse continue;
            if (place.line != line or !std.mem.eql(u8, wire.path_of(place.path, entry_path), path)) continue;
            const text = first_line(entry.text);
            if (text.len > 0) try list.append(arena, text);
        }
        return list.items[list.items.len -| log_history_max..];
    }
};

/// As many letters as fit beside a line, and whether there were more.
pub fn preview(text: []const u8) struct { []const u8, bool } {
    const line = first_line(text);
    var at: usize = 0;
    var letters: usize = 0;
    while (at < line.len) : (letters += 1) {
        if (letters == log_letters_max) return .{ line[0..at], true };
        at += @min(std.unicode.utf8ByteSequenceLength(line[at]) catch 1, line.len - at);
    }
    return .{ line, false };
}

/// A number for somebody who reads it, as 13,300.
pub fn with_commas(room: *[26]u8, number: u64) []const u8 {
    var digits: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&digits, "{d}", .{number}) catch unreachable;
    var count: usize = 0;
    for (text, 0..) |digit, at| {
        if (at > 0 and (text.len - at) % 3 == 0) {
            room[count] = ',';
            count += 1;
        }
        room[count] = digit;
        count += 1;
    }
    return room[0..count];
}

pub fn first_line(text: []const u8) []const u8 {
    return std.mem.trim(u8, std.mem.sliceTo(text, '\n'), " \t");
}

const testing = std.testing;

test "what a terminal would do is not seen" {
    const cases = [_][2][]const u8{
        .{ "\x1b[31mred\x1b[0m \x1b[1;32mgreen\x1b[m", "red green" },
        .{ "\x1b]0;title\x07text\x1b]8;;http://a\x1b\\link", "textlink" },
        .{ "10%\r50%\r100%\n", "100%\n" },
        .{ "one\r\ntwo\r\n", "one\ntwo\n" },
        .{ "long line\rab", "ab" },
        .{ "end \x1b", "end " },
        .{ "\x1b[12", "" },
        .{ "a\x1b[2Kb\r", "ab" },
        .{ "ñ 中\n", "ñ 中\n" },
    };
    for (cases) |case| {
        const text = try clean(testing.allocator, case[0]);
        defer testing.allocator.free(text);
        try testing.expectEqualStrings(case[1], text);
    }
}

test "all that a program wrote, as a terminal has it" {
    var output: Output = .{ .gpa = testing.allocator };
    defer output.deinit();
    for ([_]struct { Kind, []const u8 }{
        .{ .program, "\x1b[32mName:\x1b[0m " }, .{ .typed, "Ada\n" },        .{ .program, "10%\r" }, .{ .program, "100%\n" },
        .{ .program, "two\nlines\n\n" },        .{ .wrong, "File \"a\"\n" }, .{ .program, "." },     .{ .program, "." },
    }) |one| try output.add(one[0], one[1], 0, null);
    const text = try output.whole(testing.allocator);
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("Name: Ada\n10%\n100%\ntwo\nlines\n\nFile \"a\"\n..", text);
}

fn expect_rows(output: *const Output, folds_loops: bool, expected: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var text: std.ArrayList(u8) = .empty;
    for (try output.rows(arena.allocator(), folds_loops)) |row| switch (row) {
        .line => |at| try text.print(arena.allocator(), "{d} ", .{at}),
        .fold => |fold| try text.print(arena.allocator(), "{s}{d}[{d}-{d}] ", .{ if (fold.is_panic) "p" else "l", fold.number, fold.start, fold.end }),
    };
    try testing.expectEqualStrings(expected, text.items);
}

test "the folds of a loop and of a panic" {
    var output: Output = .{ .gpa = testing.allocator };
    defer output.deinit();
    for (0..5) |index| try output.add(.program, "tick", index, .{ .line = 3, .executionIndex = @intCast(index + 1) });
    for (0..3) |_| try output.add(.program, "few", 0, .{ .line = 4 });
    try output.add(.program, "alone", 0, null);
    try output.add(.wrong, "thread 1 panic: no", 0, null);
    for (0..3) |_| try output.add(.wrong, "  at a", 0, null);
    try expect_rows(&output, true, "l1[0-5] 5 6 7 8 9 p11[10-13] ");
    try expect_rows(&output, false, "0 1 2 3 4 5 6 7 8 9 p11[10-13] ");
    // The word inside of another one is no panic.
    output.clear();
    try output.add(.wrong, "nopanic: x", 0, null);
    for (0..3) |_| try output.add(.wrong, "  at a", 0, null);
    try expect_rows(&output, true, "0 1 2 3 ");
}

test "the fold is the same one while its first lines go away" {
    var output: Output = .{ .gpa = testing.allocator };
    defer output.deinit();
    for (0..entries_max + 40) |index| try output.add(.program, "tick\n", index, .{ .line = 3, .path = "src/a.zig" });
    try testing.expectEqual(entries_max, output.entries.items.len);
    try testing.expectEqual(41, output.entries.items[0].number);
    try expect_rows(&output, true, "l1[0-500] ");
    // It knows how many there were, until somebody takes them away.
    try testing.expectEqual(40, output.dropped);
    output.clear();
    try testing.expectEqual(0, output.dropped);
}

test "a number with commas" {
    var room: [26]u8 = undefined;
    for ([_]struct { u64, []const u8 }{
        .{ 0, "0" }, .{ 999, "999" }, .{ 1000, "1,000" }, .{ 13_300, "13,300" }, .{ std.math.maxInt(u64), "18,446,744,073,709,551,615" },
    }) |one| try testing.expectEqualStrings(one[1], with_commas(&room, one[0]));
}

test "the logs of the lines of a file" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    var output: Output = .{ .gpa = testing.allocator };
    defer output.deinit();
    try output.add(.program, "one\n", 0, .{ .line = 2, .executionIndex = 1 });
    try output.add(.program, "two\nmore\n", 0, .{ .line = 2, .executionIndex = 2, .path = "src/main.py" });
    try output.add(.wrong, "\n", 0, .{ .line = 9 });
    try output.add(.wrong, "bad", 0, .{ .line = 1, .path = "src/lib.py" });
    const logs = try output.logs(arena.allocator(), "main.py", "main.py");
    try testing.expectEqual(1, logs.len);
    try testing.expectEqual(2, logs[0].count);
    try testing.expectEqualStrings("two", first_line(output.entries.items[logs[0].entry].text));
    const history = try output.log_history(arena.allocator(), "main.py", "main.py", 2);
    try testing.expectEqual(2, history.len);
    try testing.expect((try output.logs(arena.allocator(), "lib.py", "main.py"))[0].is_wrong);
    const long = @as([200]u8, @splat('a'));
    try testing.expectEqual(120, preview(&long)[0].len);
    try testing.expect(preview(&long)[1] and !preview("short")[1]);
}
