//! The box with a list where somebody writes some letters of what is wanted: a file, a command, a
//! symbol, or what a language server found.
const std = @import("std");
const gpuzi = @import("gpuzi");
const action_zig = @import("action.zig");
const commands = @import("commands.zig");
const look = @import("look.zig");
const project = @import("project.zig");
const Files = @import("files.zig").Files;

pub const rows_max = 12;
pub const bytes_max = 256;
const row_key = 1 << 20;

pub const Kind = enum {
    files,
    line,
    commands,
    symbols,
    project_symbols,
    problems,
    references,
    fixes,
    name,

    /// What is written before the rest to have this list.
    pub fn sign(kind: Kind) []const u8 {
        return switch (kind) {
            .line => ":",
            .commands => ">",
            .symbols => "@",
            .project_symbols => "#",
            else => "",
        };
    }

    fn is_signed(kind: Kind) bool {
        return kind == .files or kind.sign().len > 0;
    }

    fn of(written: []const u8) Kind {
        const signed = [_]Kind{ .line, .commands, .symbols, .project_symbols };
        for (signed) |kind| if (std.mem.startsWith(u8, written, kind.sign())) return kind;
        return .files;
    }

    fn title(kind: Kind) []const u8 {
        return switch (kind) {
            .files => "File, or  > command  : line  @ symbol  # symbol of the project",
            .line => "Line, and column after another :",
            .commands => "Command",
            .symbols => "Symbol of this file",
            .project_symbols => "Symbol of the project",
            .problems => "Problems",
            .references => "References",
            .fixes => "Fix or refactor",
            .name => "New name",
        };
    }
};

/// A place of a file that may not be open. The path is a whole one.
pub const Spot = struct { path: []const u8, line: u64, column: u64, encoding: u32 };

pub const Goes = union(enum) {
    /// From the folder of the project.
    file: []const u8,
    spot: Spot,
    run: commands.Run,
    /// The name of an action of the server.
    fix: []const u8,
};

pub const Row = struct { label: []const u8, detail: []const u8 = "", goes: Goes };

const Found = struct { row: u32, score: i32 };

pub const Quick = struct {
    is_open: bool = false,
    kind: Kind = .files,
    /// Something is asked, and its rows will come.
    is_waiting: bool = false,
    /// Of the rows and their texts. Null while it is closed.
    memory: ?std.heap.ArenaAllocator = null,
    rows: std.ArrayList(Row) = .empty,
    /// The ones that go with what is written, and the best first.
    found: std.ArrayList(Found) = .empty,
    selected: u32 = 0,

    pub fn open(quick: *Quick, gpa: std.mem.Allocator, kind: Kind) void {
        quick.close();
        quick.is_open = true;
        quick.kind = kind;
        quick.memory = .init(gpa);
    }

    pub fn close(quick: *Quick) void {
        if (quick.memory) |memory| memory.deinit();
        quick.* = .{};
    }

    /// Whether what is written wants another list than the one that there is. Then it is empty, and
    /// somebody fills it.
    pub fn turn(quick: *Quick, written: []const u8) bool {
        if (!quick.kind.is_signed()) return false;
        const kind = Kind.of(written);
        if (kind == quick.kind) return false;
        quick.kind = kind;
        quick.clear();
        return true;
    }

    pub fn clear(quick: *Quick) void {
        quick.rows = .empty;
        quick.found = .empty;
        quick.selected = 0;
        quick.is_waiting = false;
        _ = quick.memory.?.reset(.retain_capacity);
    }

    /// The lists that need nobody else.
    pub fn fill(quick: *Quick, files: *const Files) !void {
        const memory = quick.memory.?.allocator();
        switch (quick.kind) {
            .files => {
                const text = try project.list(files.io, memory, files.folder);
                var names = std.mem.tokenizeScalar(u8, text, 0);
                while (names.next()) |name| {
                    try quick.rows.append(memory, .{ .label = name, .goes = .{ .file = name } });
                }
            },
            .commands => for (commands.list) |one| {
                const row: Row = .{ .label = one.name, .detail = one.keys, .goes = .{ .run = one.run } };
                try quick.rows.append(memory, row);
            },
            else => {},
        }
    }

    /// Copies the texts.
    pub fn give(quick: *Quick, rows: []const Row) !void {
        quick.clear();
        const memory = quick.memory.?.allocator();
        for (rows) |row| {
            var own = row;
            own.label = try memory.dupe(u8, row.label);
            own.detail = try memory.dupe(u8, row.detail);
            switch (own.goes) {
                .file, .fix => |*text| text.* = try memory.dupe(u8, text.*),
                .spot => |*spot| spot.path = try memory.dupe(u8, spot.path),
                .run => {},
            }
            try quick.rows.append(memory, own);
        }
    }

    /// Finds the rows of what is written. Without memory they are the ones of before.
    pub fn ask(quick: *Quick, written: []const u8) void {
        quick.selected = 0;
        quick.found.clearRetainingCapacity();
        const letters = std.mem.trim(u8, written[@min(quick.kind.sign().len, written.len)..], " ");
        // The server looks for the ones of the project with its own rules.
        const is_whole = letters.len == 0 or quick.kind == .project_symbols;
        quick.found.ensureTotalCapacity(quick.memory.?.allocator(), quick.rows.items.len) catch return;
        for (quick.rows.items, 0..) |row, index| {
            const score = if (is_whole) 0 else score_of(row.label, letters) orelse continue;
            quick.found.appendAssumeCapacity(.{ .row = @intCast(index), .score = score });
        }
        std.mem.sortUnstable(Found, quick.found.items, {}, is_before);
    }

    fn is_before(_: void, a: Found, b: Found) bool {
        return if (a.score == b.score) a.row < b.row else a.score > b.score;
    }

    pub fn move(quick: *Quick, by: i32) void {
        const count: i32 = @intCast(quick.found.items.len);
        if (count == 0) return;
        const next = @as(i32, @intCast(quick.selected)) + by;
        // A page stops at the ends, and one row goes around.
        const is_page = @abs(by) > 1;
        quick.selected = @intCast(if (is_page) std.math.clamp(next, 0, count - 1) else @mod(next, count));
    }

    pub fn chosen(quick: *const Quick, at: u32) ?Goes {
        if (at >= quick.found.items.len) return null;
        return quick.rows.items[quick.found.items[at].row].goes;
    }

    /// `leave` takes the keys that are for the list, and `choose` the row that is pressed.
    pub fn describe(quick: *const Quick, context: anytype, builder: *gpuzi.Builder, field: anytype) !void {
        const keys = &.{ .escape, .up, .down, .page_up, .page_down };
        try builder.open(.{
            .fill = look.panel,
            .radius = 8,
            .border_width = 1,
            .border_color = look.border,
            .shadow = .{ .y = 8, .blur = 24, .color = look.shadow },
            .style = .{
                .position = .absolute,
                .inset = .{ .left = .{ .points = 160 }, .right = .{ .points = 160 }, .top = .{ .points = 40 } },
                .padding = .all(8),
                .gap = 4,
            },
            .keys = &.{ .answers = context.answers(action_zig.Action, keys, .act_in_box) },
        });
        try builder.leaf(.{ .view = field });
        var room: [160]u8 = undefined;
        try builder.leaf(.{
            .style = .{ .padding = .{ .left = 6, .right = 6 } },
            .text = .{ .bytes = quick.words_above(&room), .style = look.text_style(look.quiet) },
        });
        const first = quick.selected -| (rows_max - 1);
        const last = @min(first + rows_max, quick.found.items.len);
        for (quick.found.items[first..last], first..) |found, index| {
            try add_row(context, builder, quick.rows.items[found.row], @intCast(index), index == quick.selected);
        }
        builder.close();
    }

    fn words_above(quick: *const Quick, room: []u8) []const u8 {
        const title = quick.kind.title();
        if (quick.is_waiting) return std.fmt.bufPrint(room, "{s}: asking", .{title}) catch title;
        const has_count = quick.kind != .name and quick.kind != .line;
        if (!has_count) return title;
        return std.fmt.bufPrint(room, "{s}  ({d})", .{ title, quick.found.items.len }) catch title;
    }

    fn add_row(context: anytype, builder: *gpuzi.Builder, row: Row, at: u32, is_selected: bool) !void {
        try builder.open(.{
            .key = row_key + at,
            .radius = 4,
            .pointer = .pointer,
            .fill = if (is_selected) look.selection_color else .transparent,
            .on_click = context.on_with(.choose_row, at),
            .clips = true,
            .style = .{
                .direction = .row,
                .gap = 16,
                .padding = .{ .left = 6, .top = 2, .right = 6, .bottom = 2 },
            },
        });
        try builder.leaf(.{
            .style = .{ .shrink = 0 },
            .text = .{ .bytes = row.label, .style = look.text_style(look.ink) },
        });
        if (row.detail.len > 0) try builder.leaf(.{
            .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_width = .{ .points = 0 } },
            .clips = true,
            .text = .{ .bytes = row.detail, .style = look.text_style(look.quiet) },
        });
        builder.close();
    }
};

/// The line and the column of `:12:4`, from zero. A part that is no number is the first one.
pub fn place_of(written: []const u8) [2]u64 {
    var parts = std.mem.splitScalar(u8, written[@min(1, written.len)..], ':');
    var place: [2]u64 = .{ 0, 0 };
    for (&place) |*one| {
        const text = std.mem.trim(u8, parts.next() orelse break, " ");
        one.* = (std.fmt.parseInt(u32, text, 10) catch 1) -| 1;
    }
    return place;
}

/// Null if the name does not have all the letters, in their order. The ones that go together, or
/// that start a word, are worth more, and so are the ones of the name of the file.
pub fn score_of(name: []const u8, written: []const u8) ?i32 {
    const slash = if (std.mem.findScalarLast(u8, name, '/')) |at| at + 1 else 0;
    // Often the letters are of the name of the file, although its folders have them too.
    const own = score_from(name, written, slash);
    const all = if (own == null) score_from(name, written, 0) else null;
    const score = own orelse all orelse return null;
    return score - @as(i32, @intCast(@min(name.len, 1000) / 8));
}

fn score_from(name: []const u8, written: []const u8, start: usize) ?i32 {
    var score: i32 = if (start > 0) 6 else 0;
    var at = start;
    var last: ?usize = null;
    for (written) |letter| {
        if (letter == ' ') continue;
        while (at < name.len and std.ascii.toLower(name[at]) != std.ascii.toLower(letter)) at += 1;
        if (at == name.len) return null;
        score += 1;
        if (last != null and last.? + 1 == at) score += 6;
        if (at == start or is_edge(name[at - 1], name[at])) score += 5;
        last = at;
        at += 1;
    }
    return score;
}

fn is_edge(before: u8, letter: u8) bool {
    if (!std.ascii.isAlphanumeric(before)) return true;
    return std.ascii.isLower(before) and std.ascii.isUpper(letter);
}

test "the file that somebody means goes first" {
    const names = [_][]const u8{ "docs/editing.md", "src/edit/editor.c", "tests/edit/editor_test.c", "src/edit/editor.h" };
    var best: usize = 0;
    for (names, 0..) |name, index| {
        if (score_of(name, "editor.c") orelse -1000 > score_of(names[best], "editor.c") orelse -1000) best = index;
    }
    try std.testing.expectEqual(1, best);
    try std.testing.expectEqual(null, score_of("src/a.c", "z"));
    try std.testing.expect(score_of("src/text/room.c", "tr").? > score_of("src/other.c", "tr").?);
}

test "a line and its column" {
    try std.testing.expectEqual([2]u64{ 11, 0 }, place_of(":12"));
    try std.testing.expectEqual([2]u64{ 11, 3 }, place_of(":12:4"));
    try std.testing.expectEqual([2]u64{ 0, 0 }, place_of(":"));
    try std.testing.expectEqual([2]u64{ 0, 0 }, place_of(":x"));
}

test "a list keeps its order until something is written" {
    var quick: Quick = .{};
    quick.open(std.testing.allocator, .commands);
    defer quick.close();
    const goes: Goes = .{ .fix = "" };
    try quick.give(&.{ .{ .label = "zebra", .goes = goes }, .{ .label = "ant", .goes = goes }, .{ .label = "bee", .goes = goes } });
    quick.ask(">");
    try std.testing.expectEqual(3, quick.found.items.len);
    try std.testing.expectEqual(0, quick.found.items[0].row);
    quick.move(-1);
    try std.testing.expectEqual(2, quick.selected);
    quick.move(rows_max);
    try std.testing.expectEqual(2, quick.selected);
    quick.ask("> e");
    try std.testing.expectEqual(2, quick.found.items.len);
    try std.testing.expect(!quick.turn(">x"));
    try std.testing.expect(quick.turn("@"));
    try std.testing.expectEqual(0, quick.rows.items.len);
}
