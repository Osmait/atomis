//! What is over the text: the proposals, or what a name is.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const look = @import("look.zig");
const Model = @import("model.zig").Model;

pub const rows_max = 12;
const label_bytes_max = 80;
const padding = 4;
const row_key = 16;

pub const Popup = struct {
    const Context = gpuzi.Context(Popup);

    state: struct {
        /// Tells which proposal was pressed.
        on_choose: ?gpuzi.HandlerOf(u32) = null,
    } = .{},
    data: struct { model: *Model },

    pub fn deinit(_: *Popup) void {
        // The model belongs to `Files`.
    }

    pub fn press(popup: *Popup, context: *Context, at: u32) void {
        if (popup.state.on_choose) |handler| context.tell(handler.with(at));
    }

    /// How high it is, to put it above the line if it does not fit below. Zero if nothing is open.
    pub fn height(model: *const Model) f32 {
        const rows: u32 = if (model.help.is_open())
            @min(model.help.completion_state().count, rows_max)
        else
            @min(lines_of(model.help.problem_told()) + lines_of(model.help.words.items), rows_max);
        return if (rows == 0) 0 else @floatFromInt(rows * look.now.row + 2 * padding);
    }

    fn lines_of(words: []const u8) u32 {
        var count: u32 = 0;
        var lines: Lines = .{ .words = words };
        while (count < rows_max and lines.next() != null) count += 1;
        return count;
    }

    /// The lines of some words. One that is too long goes on in the next one, after a blank if it can.
    const Lines = struct {
        words: []const u8,

        fn next(lines: *Lines) ?[]const u8 {
            lines.words = std.mem.trimStart(u8, lines.words, "\n");
            if (lines.words.len == 0) return null;
            const line = std.mem.sliceTo(lines.words, '\n');
            var end = shortened(line).len;
            if (end < line.len) {
                // At the start there would be nothing to show but the blanks.
                const blank = std.mem.findScalarLast(u8, line[0..end], ' ') orelse 0;
                if (blank > label_bytes_max / 2) end = blank + 1;
            }
            defer lines.words = lines.words[end..];
            return line[0..end];
        }
    };

    test Lines {
        const long: [60]u8 = @splat('a');
        const wide: [41][2]u8 = @splat("\xC3\xB1".*);
        var room: [400]u8 = undefined;
        const words = try std.fmt.bufPrint(&room, "\none\n\n{s} {s}\n{s}", .{ long, long, @as([]const u8, @ptrCast(&wide)) });
        var lines: Lines = .{ .words = words };
        try std.testing.expectEqualStrings("one", lines.next().?);
        try std.testing.expectEqual(61, lines.next().?.len);
        try std.testing.expectEqualStrings(&long, lines.next().?);
        try std.testing.expectEqual(80, lines.next().?.len);
        try std.testing.expectEqualStrings(&wide[0], lines.next().?);
        try std.testing.expectEqual(null, lines.next());
    }

    pub fn describe(popup: *const Popup, context: *const Context, builder: *gpuzi.Builder) !void {
        const model = popup.data.model;
        try builder.open(.{
            .fill = look.now.p.mantle,
            .border_width = 1,
            .border_color = look.now.p.surface1,
            .shadow = look.shadow,
            .style = .{ .padding = .all(padding), .min_width = .{ .points = 240 } },
        });
        if (model.help.is_open()) {
            try add_proposals(model, context, builder);
        } else {
            var left: u32 = rows_max;
            for ([_][]const u8{ model.help.problem_told(), model.help.words.items }) |words| {
                var lines: Lines = .{ .words = words };
                while (left > 0) : (left -= 1) try add_row(builder, .{ .label = lines.next() orelse break });
            }
        }
        builder.close();
    }

    fn add_proposals(model: *Model, context: *const Context, builder: *gpuzi.Builder) !void {
        const state = model.help.completion_state();
        const selected = if (state.selected == c.BLK_COMPLETION_NONE) 0 else state.selected;
        const first = selected -| (rows_max - 1);
        for (first..@min(state.count, first + rows_max)) |index| {
            const at: u32 = @intCast(index);
            var item: c.blk_completion_item = undefined;
            if (c.blk_completion_get(model.help.completion, at, &item) != c.BLK_OK) break;
            var places: [128]u32 = undefined;
            const count = c.blk_completion_letters(model.help.completion, at, &places, places.len);
            try add_row(builder, .{
                .key = row_key + at,
                .label = item.label.text[0..item.label.text_bytes],
                .matches = places[0..@min(count, places.len)],
                .is_selected = at == state.selected,
                .kind = item.kind,
                .on_click = context.on_with(.press, at),
            });
        }
    }

    const Line = struct {
        key: u64 = 0,
        label: []const u8,
        /// The bytes of the label that match what is written.
        matches: []const u32 = &.{},
        is_selected: bool = false,
        kind: ?u32 = null,
        on_click: ?gpuzi.Handler = null,
    };

    fn add_row(builder: *gpuzi.Builder, line: Line) !void {
        try builder.open(.{
            .key = line.key,
            .fill = if (line.is_selected) look.now.p.surface0 else .transparent,
            .hovered_fill = if (line.on_click != null and !line.is_selected) look.now.surface0_dim else .transparent,
            .on_click = line.on_click,
            .style = .{
                .direction = .row,
                .gap = 8,
                .height = .{ .points = @floatFromInt(look.now.row) },
                .padding = .{ .left = 6, .right = 6 },
            },
        });
        if (line.kind) |kind| try builder.leaf(.{ .text = .{
            .bytes = sign_of(kind),
            .style = look.text_style(color_of(kind)),
        } });
        const label = shortened(line.label);
        var parts: [128]gpuzi.Text.Part = undefined;
        var count: usize = 0;
        for (line.matches) |at| {
            if (at >= label.len) break;
            const size = std.unicode.utf8ByteSequenceLength(label[at]) catch 1;
            const end: u32 = @intCast(@min(at + size, label.len));
            parts[count] = .{ .start = at, .end = end, .color = look.now.p.mauve };
            count += 1;
        }
        try builder.leaf(.{ .text = .{
            .bytes = label,
            .style = look.text_style(look.now.p.text),
            .parts = parts[0..count],
        } });
        builder.close();
    }

    /// No letter is cut.
    fn shortened(label: []const u8) []const u8 {
        if (label.len <= label_bytes_max) return label;
        var end: usize = label_bytes_max;
        while (end > 0 and label[end] & 0xC0 == 0x80) end -= 1;
        return label[0..end];
    }

    fn color_of(kind: u32) gpuzi.Color {
        const p = &look.now.p;
        return switch (kind) {
            c.BLK_PROPOSAL_METHOD, c.BLK_PROPOSAL_FUNCTION, c.BLK_PROPOSAL_CONSTRUCTOR => p.blue,
            c.BLK_PROPOSAL_FIELD, c.BLK_PROPOSAL_PROPERTY => p.teal,
            c.BLK_PROPOSAL_CONSTANT, c.BLK_PROPOSAL_ENUM_MEMBER => p.peach,
            c.BLK_PROPOSAL_KEYWORD => p.mauve,
            c.BLK_PROPOSAL_SNIPPET => p.green,
            c.BLK_PROPOSAL_CLASS, c.BLK_PROPOSAL_STRUCT, c.BLK_PROPOSAL_INTERFACE => p.yellow,
            c.BLK_PROPOSAL_ENUM, c.BLK_PROPOSAL_TYPE_PARAMETER, c.BLK_PROPOSAL_MODULE => p.yellow,
            else => p.text,
        };
    }

    fn sign_of(kind: u32) []const u8 {
        return switch (kind) {
            c.BLK_PROPOSAL_METHOD, c.BLK_PROPOSAL_FUNCTION, c.BLK_PROPOSAL_CONSTRUCTOR => "f",
            c.BLK_PROPOSAL_FIELD, c.BLK_PROPOSAL_PROPERTY => ".",
            c.BLK_PROPOSAL_VARIABLE, c.BLK_PROPOSAL_CONSTANT, c.BLK_PROPOSAL_ENUM_MEMBER => "v",
            c.BLK_PROPOSAL_KEYWORD => "k",
            c.BLK_PROPOSAL_SNIPPET => "s",
            c.BLK_PROPOSAL_CLASS, c.BLK_PROPOSAL_STRUCT, c.BLK_PROPOSAL_INTERFACE => "t",
            c.BLK_PROPOSAL_ENUM, c.BLK_PROPOSAL_TYPE_PARAMETER => "t",
            c.BLK_PROPOSAL_MODULE, c.BLK_PROPOSAL_FILE, c.BLK_PROPOSAL_FOLDER => "m",
            else => " ",
        };
    }
};
