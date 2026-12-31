//! The box with a list where somebody writes some letters of what is wanted: a file, a command, a
//! symbol, or what a language server found.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const action_zig = @import("action.zig");
const commands = @import("commands.zig");
const look = @import("look.zig");
const paths = @import("paths.zig");
const icons = @import("icons.zig");
const ui = @import("ui.zig");
const output = @import("output.zig");
const wire = @import("wire.zig");
const Files = @import("files.zig").Files;
const Shown = @import("shown.zig").Shown;

pub const rows_max = 12;
pub const bytes_max = 256;
/// Of the lines that a search in all the files gives. The box says how many there are.
pub const lines_max = 200;
const row_key = 1 << 20;

pub const Kind = enum {
    files,
    line,
    commands,
    symbols,
    project_symbols,
    text,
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
            .text => "%",
            else => "",
        };
    }

    fn is_signed(kind: Kind) bool {
        return kind == .files or kind.sign().len > 0;
    }

    fn of(written: []const u8) Kind {
        const signed = [_]Kind{ .line, .commands, .symbols, .project_symbols, .text };
        for (signed) |kind| if (std.mem.startsWith(u8, written, kind.sign())) return kind;
        return .files;
    }

    /// What the box says while nothing is written.
    pub fn title(kind: Kind) []const u8 {
        return switch (kind) {
            .files => "search or create a file… (> for commands)",
            .line => "line, and column after another :",
            .commands => "command",
            .symbols => "symbol of this file",
            .project_symbols => "symbol of the workspace",
            .text => "text in all the files",
            .problems => "problems",
            .references => "references",
            .fixes => "fix or refactor",
            .name => "new name",
        };
    }

    fn footer(kind: Kind) []const u8 {
        return switch (kind) {
            .files => action_zig.shown("↵ open · Ctrl+↵ open and run · : line · @ symbol · % text · esc close"),
            .line, .symbols, .project_symbols, .text, .problems, .references => "↵ go · esc close",
            .commands => "↵ run · esc close",
            .fixes => "↵ apply · esc close",
            .name => "↵ rename · esc close",
        };
    }
};

/// A place of a file that may not be open. The path is the one in the session.
pub const Spot = struct { path: []const u8, line: u64, column: u64, encoding: u32 };

pub const Goes = union(enum) {
    /// From the folder of the sources.
    file: []const u8,
    /// A file that is not there yet.
    create: []const u8,
    spot: Spot,
    run: commands.Run,
    /// The name of an action of the server.
    fix: []const u8,
};

/// `mark` is the part of the label that somebody looked for.
pub const Row = struct { label: []const u8, detail: []const u8 = "", mark: [2]u32 = .{ 0, 0 }, goes: Goes };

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
    /// How many lines have the text, also without a row.
    lines: u32 = 0,
    is_blank: bool = true,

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
        quick.lines = 0;
        quick.is_waiting = false;
        _ = quick.memory.?.reset(.retain_capacity);
    }

    /// The lists that need nobody else.
    pub fn fill(quick: *Quick, files: *const Files, shown: *const Shown) !void {
        const memory = quick.memory.?.allocator();
        switch (quick.kind) {
            .files => {
                const session = &(files.client.session orelse return);
                for (session.files.items) |*file| {
                    const own = try memory.dupe(u8, file.path);
                    try quick.rows.append(memory, .{ .label = own, .goes = .{ .file = own } });
                }
            },
            .problems => for (shown.problems) |*problem| {
                const own = problem.own;
                const place = files.place_of(problem);
                const path = try memory.dupe(u8, place.path);
                try quick.rows.append(memory, .{
                    .label = try memory.dupe(u8, std.mem.sliceTo(own.message, '\n')),
                    .detail = try std.fmt.allocPrint(memory, "{s}:{d}", .{ path, place.line }),
                    .goes = .{ .spot = .{ .path = path, .line = place.line -| 1, .column = place.column -| 1, .encoding = place.encoding } },
                });
            },
            .commands => for (commands.list) |one| {
                const row: Row = .{ .label = one.name, .detail = one.shown, .goes = .{ .run = one.run } };
                try quick.rows.append(memory, row);
            },
            else => {},
        }
    }

    /// The lines of `files` that have what is written, as it is. Only the capitals of a to z are the
    /// same as their small letters.
    pub fn search(quick: *Quick, files: anytype, written: []const u8) !void {
        quick.clear();
        const letters = written[@min(quick.kind.sign().len, written.len)..];
        if (letters.len == 0) return;
        const memory = quick.memory.?.allocator();
        for (files) |*file| {
            const text: []const u8 = file.source;
            var own_path: ?[]const u8 = null;
            var line: u64 = 0;
            var counted: usize = 0;
            var at: usize = 0;
            while (std.ascii.findIgnoreCasePos(text, at, letters)) |found| {
                line += std.mem.countScalar(u8, text[counted..found], '\n');
                counted = found;
                const start = if (std.mem.findScalarLast(u8, text[0..found], '\n')) |before| before + 1 else 0;
                const end = std.mem.findScalarPos(u8, text, found, '\n') orelse text.len;
                at = end;
                quick.lines += 1;
                if (quick.rows.items.len == lines_max) continue;
                const path = own_path orelse try memory.dupe(u8, file.path);
                own_path = path;
                var row = try row_of(memory, text[start..end], found - start, letters.len);
                row.detail = try std.fmt.allocPrint(memory, "{s}:{d}", .{ path, line + 1 });
                row.goes = .{ .spot = .{ .path = path, .line = line, .column = found - start, .encoding = c.BLK_ENCODING_UTF8 } };
                try quick.rows.append(memory, row);
            }
        }
    }

    /// Without the spaces at the start, and near what was found when the line is long.
    fn row_of(memory: std.mem.Allocator, line: []const u8, found: usize, size: usize) !Row {
        const near = 24;
        const seen_max = 160;
        var start = @min(line.len - std.mem.trimStart(u8, line, " \t").len, found);
        const is_cut = found - start > 2 * near;
        if (is_cut) start = found - near;
        while (start < found and line[start] & 0xc0 == 0x80) start += 1;
        var end = @min(line.len, @max(start + seen_max, found + size));
        while (end < line.len and line[end] & 0xc0 == 0x80) end += 1;
        const sign: []const u8 = if (is_cut) "…" else "";
        const label = try std.mem.concat(memory, u8, &.{ sign, line[start..end] });
        for (label) |*letter| if (letter.* < ' ') {
            letter.* = ' ';
        };
        const first: u32 = @intCast(sign.len + found - start);
        return .{ .label = label, .mark = .{ first, first + @as(u32, @intCast(size)) }, .goes = undefined };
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
                .file, .create, .fix => |*text| text.* = try memory.dupe(u8, text.*),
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
        quick.is_blank = letters.len == 0;
        const is_whole = letters.len == 0 or quick.kind == .project_symbols or quick.kind == .text;
        const memory = quick.memory.?.allocator();
        quick.offer_new(memory, letters) catch {};
        quick.found.ensureTotalCapacity(memory, quick.rows.items.len) catch return;
        for (quick.rows.items, 0..) |row, index| {
            const score = if (is_whole) 0 else if (row.goes == .create) -10_000 else score_of(row.label, letters) orelse continue;
            quick.found.appendAssumeCapacity(.{ .row = @intCast(index), .score = score });
        }
        std.mem.sortUnstable(Found, quick.found.items, {}, is_before);
    }

    /// The last row makes the file that is written, if there is none with that name.
    fn offer_new(quick: *Quick, memory: std.mem.Allocator, letters: []const u8) !void {
        if (quick.kind != .files) return;
        if (quick.rows.items.len > 0 and quick.rows.items[quick.rows.items.len - 1].goes == .create) _ = quick.rows.pop();
        if (!paths.is_good(letters)) return;
        for (quick.rows.items) |row| if (std.ascii.eqlIgnoreCase(row.label, letters)) return;
        const own = try memory.dupe(u8, letters);
        try quick.rows.append(memory, .{ .label = try std.fmt.allocPrint(memory, "create {s}", .{own}), .goes = .{ .create = own } });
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

    pub fn describe(quick: *const Quick, context: anytype, builder: *gpuzi.Builder, field: anytype) !void {
        const p = &look.now.p;
        const keys = &.{ .escape, .up, .down, .page_up, .page_down };
        try builder.open(.{ .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 0 }, .right = .{ .points = 0 }, .top = .{ .points = 90 } },
            .align_items = .center,
        } });
        try builder.open(.{
            .floats = true,
            .clips = true,
            .fill = p.surface,
            .radius = 10,
            .border_width = 1,
            .border_color = p.surface1,
            .shadow = look.shadow,
            .style = .{ .width = .{ .points = 560 }, .max_width = .{ .percent = 92 } },
            .keys = &.{ .answers = context.answers(action_zig.Action, keys, .act_in_box) },
        });
        try builder.open(.{ .style = ui.row(9, ui.edges(8, 14)) });
        try icons.add(builder, .search, 14, p.overlay);
        var style = ui.fills;
        style.min_height = .auto;
        try builder.leaf(.{ .style = style, .view = field });
        if (quick.is_waiting) try ui.text(builder, "asking…", look.words(11, p.dim));
        builder.close();
        try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 } } });
        const first = quick.selected -| (rows_max - 1);
        const last = @min(first + rows_max, quick.found.items.len);
        if (last > first) {
            try builder.open(.{ .style = .{ .padding = .all(6), .gap = 1 } });
            for (quick.found.items[first..last], first..) |found, index| {
                try add_row(context, builder, quick.rows.items[found.row], @intCast(index), index == quick.selected);
            }
            builder.close();
        } else if (quick.kind != .name and quick.kind != .line and !quick.is_waiting and !(quick.kind == .text and quick.is_blank)) {
            try builder.leaf(.{ .style = .{ .padding = ui.edges(10, 14) }, .text = .{ .bytes = "nothing matches", .style = look.words(12, p.dim) } });
        }
        try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 } } });
        var room: [120]u8 = undefined;
        try builder.leaf(.{ .style = .{ .padding = ui.edges(7, 14) }, .text = .{ .bytes = quick.footer(&room), .style = look.words(11, p.dim) } });
        builder.close();
        builder.close();
    }

    fn footer(quick: *const Quick, room: *[120]u8) []const u8 {
        const own = quick.kind.footer();
        if (quick.lines == 0) return own;
        var digits: [26]u8 = undefined;
        const count = output.with_commas(&digits, quick.lines);
        const first = if (quick.lines > lines_max) std.fmt.comptimePrint("the first {d} of ", .{lines_max}) else "";
        return std.fmt.bufPrint(room, "{s}{s} {s} · {s}", .{ first, count, if (quick.lines == 1) "line" else "lines", own }) catch own;
    }

    fn add_row(context: anytype, builder: *gpuzi.Builder, row: Row, at: u32, is_selected: bool) !void {
        const p = &look.now.p;
        try builder.open(.{
            .key = row_key + at,
            .radius = 6,
            .pointer = .pointer,
            .fill = if (is_selected) p.surface0 else .transparent,
            .hovered_fill = if (is_selected) p.surface0 else look.now.surface0_dim,
            .on_click = context.on_with(.choose_row, at),
            .clips = true,
            .style = ui.row(10, ui.edges(6, 10)),
        });
        switch (row.goes) {
            .file => |path| try icons.add_kind(builder, .of(path), 15, 1),
            .create => try icons.add(builder, .file_plus, 14, p.mauve),
            else => {},
        }
        var style = ui.fills;
        style.min_height = .auto;
        const marks: []const gpuzi.Text.Part = &.{.{ .start = row.mark[0], .end = row.mark[1], .color = p.mauve }};
        try builder.leaf(.{ .style = style, .text = .{
            .bytes = row.label,
            .style = look.cut(look.words(13, if (is_selected) p.text else p.subtext)),
            .parts = if (row.mark[1] > 0) marks else &.{},
        } });
        if (row.detail.len > 0) try ui.text(builder, row.detail, look.words(11, p.dim));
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

test "a text is found in all the files, once in each line, and only the first lines are seen" {
    const gpa = std.testing.allocator;
    const Source = struct { path: []const u8, source: []const u8 };
    var quick: Quick = .{};
    quick.open(gpa, .text);
    defer quick.close();
    const long = @as([]const u8, &@as([99]u8, @splat('x'))) ++ "ñtotal" ++ @as([]const u8, &@as([300]u8, @splat('y')));
    const files = [_]Source{
        .{ .path = "main.py", .source = "total = 1\n\n\tprint(TOTAL, total)\r\nlast" },
        .{ .path = "lib/a.py", .source = long },
    };
    try quick.search(&files, "%total");
    quick.ask("%total");
    try std.testing.expectEqual(3, quick.lines);
    try std.testing.expectEqual(3, quick.found.items.len);
    const rows = quick.rows.items;
    try std.testing.expectEqualStrings("print(TOTAL, total) ", rows[1].label);
    try std.testing.expectEqualStrings("main.py:3", rows[1].detail);
    try std.testing.expectEqualDeep(Spot{ .path = "main.py", .line = 2, .column = 7, .encoding = c.BLK_ENCODING_UTF8 }, rows[1].goes.spot);
    for (rows) |row| try std.testing.expect(std.ascii.eqlIgnoreCase(row.label[row.mark[0]..row.mark[1]], "total"));
    try std.testing.expect(std.unicode.utf8ValidateSlice(rows[2].label) and std.mem.startsWith(u8, rows[2].label, "…x"));
    try std.testing.expect(rows[2].label.len < 200);
    // Spaces count, and nothing written finds nothing.
    try quick.search(&files, "%total =");
    try std.testing.expectEqual(1, quick.lines);
    try quick.search(&files, "%");
    try std.testing.expectEqual(0, quick.lines);
    const many = try gpa.alloc(u8, 2 * 1234);
    defer gpa.free(many);
    for (many, 0..) |*letter, index| letter.* = if (index % 2 == 0) 'a' else '\n';
    try quick.search(&[_]Source{.{ .path = "a", .source = many }}, "%A");
    try std.testing.expectEqual(lines_max, quick.rows.items.len);
    var room: [120]u8 = undefined;
    try std.testing.expectEqualStrings("the first 200 of 1,234 lines · ↵ go · esc close", quick.footer(&room));
}

test "a name that is not there can be a new file, after the ones that look like it" {
    var quick: Quick = .{};
    quick.open(std.testing.allocator, .files);
    defer quick.close();
    try quick.give(&.{ .{ .label = "main.rs", .goes = .{ .file = "main.rs" } }, .{ .label = "lib/util.rs", .goes = .{ .file = "lib/util.rs" } } });
    quick.ask("ma.rs");
    try std.testing.expectEqual(2, quick.found.items.len);
    try std.testing.expectEqualStrings("ma.rs", quick.chosen(1).?.create);
    quick.ask("main.rs");
    try std.testing.expectEqual(1, quick.found.items.len);
    quick.ask("../x");
    try std.testing.expectEqual(0, quick.found.items.len);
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
