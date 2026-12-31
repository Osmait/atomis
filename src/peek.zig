//! What is inside of one value: its bits, which can be flipped to see what would happen, its bytes, its
//! fields and its other bases. It floats under the line of the value.
const std = @import("std");
const gpuzi = @import("gpuzi");
const look = @import("look.zig");
const ui = @import("ui.zig");
const values = @import("values.zig");
const wire = @import("wire.zig");
const Language = @import("language.zig").Language;
const Run = @import("run.zig").Run;
const Number = values.Number;

/// The value that somebody opened. It is of the page, and the text only reads it.
pub const Peek = struct {
    run: *const Run,
    /// The name of its probe, or nothing if none is open.
    probe: []u8 = &.{},
    /// With other bits than the ones of the program.
    changed: ?Number = null,
    format: values.Format = .dec,
    language: ?Language = null,

    /// Null when none is open, or when its value is gone.
    pub fn value(peek: *const Peek) ?*const wire.Value {
        if (peek.probe.len == 0) return null;
        for (peek.run.values.items) |*one| {
            if (std.mem.eql(u8, one.now.value.probeId, peek.probe)) return &one.now.value;
        }
        return null;
    }

    pub fn width(peek: *const Peek) ?u16 {
        const now = peek.value() orelse return null;
        const bits = now.bits orelse values.bits_of(now.typeName, peek.language) orelse return null;
        return if (bits > 0 and bits <= 128) bits else null;
    }

    pub fn number(peek: *const Peek) ?Number {
        if (peek.changed) |changed| return changed;
        return values.number_of((peek.value() orelse return null).preview);
    }

    /// The first bit is the highest one.
    pub fn flip(peek: *Peek, index: u16) void {
        const bits = peek.width() orelse return;
        const now = peek.number() orelse return;
        if (index < bits) peek.changed = values.flip(now, bits, index, values.has_sign(peek.value().?.typeName, peek.language));
    }

    /// What the same name had before: in a loop the time before, and if not, the value of the line that
    /// ran last before this one.
    fn previous(peek: *const Peek) ?Number {
        const now = peek.value() orelse return null;
        var best: ?*const wire.Value = null;
        for (peek.run.values.items) |*one| {
            const other = &one.now.value;
            if (!std.mem.eql(u8, other.runId, now.runId)) continue;
            if (std.mem.eql(u8, other.probeId, peek.probe)) {
                const count = one.history.items.len;
                if (count >= 2) return values.number_of(one.history.items[count - 2]);
            } else if (std.mem.eql(u8, other.name, now.name) and other.sequence < now.sequence) {
                if (best == null or other.sequence > best.?.sequence) best = other;
            }
        }
        return values.number_of((best orelse return null).preview);
    }
};

/// What a press says: the number of a bit comes after these.
pub const press_close = 0;
pub const press_reset = 1;
pub const press_bit = 2;

pub const box_key: u64 = 1 << 43;
const bit_key: u64 = box_key + 16;

const label_style = struct {
    fn get() gpuzi.Text.Style {
        return look.words(10, look.now.p.overlay_dim);
    }
}.get;

fn section(builder: *gpuzi.Builder, gap: f32) !void {
    try builder.leaf(.{ .fill = look.now.p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    try builder.open(.{ .style = .{ .gap = gap, .shrink = 0 } });
}

fn add_button(builder: *gpuzi.Builder, key: u64, label: []const u8, name: []const u8, handler: gpuzi.Handler) !void {
    try builder.open(.{
        .key = key,
        .radius = 6,
        .border_width = 1,
        .border_color = look.now.p.surface1,
        .paint = &.{ .hovered_border = look.now.p.overlay_dim, .hovered_color = look.now.p.text },
        .pointer = .pointer,
        .on_click = handler,
        .style = .{ .padding = ui.edges(1, 7), .shrink = 0 },
    });
    try builder.say(.{ .role = .button, .name = name });
    try ui.text(builder, label, look.words(11, look.now.p.overlay));
    builder.close();
}

/// `line` is the text of its line, and `context` the one of who hears `press_peek`.
pub fn describe(peek: *const Peek, line: []const u8, context: anytype, builder: *gpuzi.Builder, style: gpuzi.Style) !void {
    const p = &look.now.p;
    const value = peek.value() orelse return;
    const width = peek.width();
    const number = peek.number();
    var room: [values.text_most]u8 = undefined;
    var own = style;
    own.padding = ui.edges(10, 13);
    own.gap = 8;
    own.max_height = .{ .points = 340 };
    try builder.open(.{
        .key = box_key,
        .floats = true,
        .fill = p.mantle,
        .radius = 10,
        .border_width = 1,
        .border_color = p.surface1,
        .shadow = look.shadow,
        .scroll = &.{ .thumb = p.surface1 },
        // The letters behind do not hear it.
        .on_click = context.on_with(.press_peek, @as(u32, std.math.maxInt(u32))),
        .pointer = .default,
        .keys = &.{ .measures_size = true },
        .style = own,
    });
    try builder.say(.{ .role = .group, .name = std.fmt.bufPrint(&room, "inside {s}", .{value.name}) catch "inside" });

    try builder.open(.{ .style = ui.row(9, .all(0)) });
    try ui.text(builder, value.name, look.words_in(.bold, 12, p.text));
    const type_name = if (value.fields == null) value.typeName else value.typeName[if (std.mem.findScalarLast(u8, value.typeName, '.')) |at| at + 1 else 0..];
    const about = if (width) |bits|
        std.fmt.bufPrint(&room, "{s} · {d} bits", .{ type_name, bits })
    else if (value.sizeBytes) |size| std.fmt.bufPrint(&room, "{s} · {d} B", .{ type_name, size }) else std.fmt.bufPrint(&room, "{s}", .{type_name});
    try ui.text_that_fills(builder, about catch type_name, label_style());
    if (peek.changed != null) try add_button(builder, box_key + 1, "reset", "Restore the real value", context.on_with(.press_peek, @as(u32, press_reset)));
    try add_button(builder, box_key + 2, "esc", "Close the value", context.on_with(.press_peek, @as(u32, press_close)));
    builder.close();

    if (number) |shown| if (width) |bits| {
        if (bits <= 64) try add_bits(context, builder, shown, bits);
        if (bits <= 64) try add_operation(peek, line, builder, bits);
        if (bits >= 8) try add_bytes(builder, shown, bits);
    };
    if (value.fields) |fields| if (fields.len > 0) try add_fields(builder, fields, peek);

    const has_bases = number != null and (width != null or values.is_unbounded(value.typeName, peek.language));
    if (value.sizeBytes != null or value.alignBytes != null or has_bases) {
        try section(builder, 6);
        if (value.sizeBytes) |size| try add_pair(builder, "size", std.fmt.bufPrint(&room, "{d} B", .{size}) catch "");
        if (value.alignBytes) |alignment| try add_pair(builder, "align", std.fmt.bufPrint(&room, "{d}", .{alignment}) catch "");
        if (has_bases) for ([_]values.Format{ .dec, .hex, .oct, .bin }) |format| {
            try add_pair(builder, @tagName(format), values.write(&room, number.?, width, format));
        };
        builder.close();
    }
    const note = if (peek.changed != null) "bits edited locally · the program never changes — reset to go back" else if (value.fields != null) "compiler-real offsets and sizes" else if (width != null and number != null and width.? <= 64) "click a bit to try local what-ifs" else "";
    if (note.len > 0) try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{ .bytes = note, .style = look.wrapped(look.words(11, p.dim)) } });
    builder.close();
}

fn add_pair(builder: *gpuzi.Builder, label: []const u8, text: []const u8) !void {
    try builder.open(.{ .style = .{ .direction = .row, .gap = 18, .justify_content = .space_between, .shrink = 0 } });
    try ui.text(builder, label, look.words(12, look.now.p.overlay_dim));
    try builder.leaf(.{ .style = .{ .shrink = 1 }, .text = .{ .bytes = text, .style = look.wrapped(look.words(12, look.now.p.text)) } });
    builder.close();
}

fn add_bits(context: anytype, builder: *gpuzi.Builder, shown: Number, bits: u16) !void {
    const p = &look.now.p;
    try builder.open(.{ .style = .{ .direction = .row, .wrap = true, .gap = 3, .shrink = 0 } });
    for (0..bits) |at| {
        const index: u16 = @intCast(at);
        const is_on = values.bit_at(shown, bits, index);
        var room: [24]u8 = undefined;
        const place = bits - 1 - index;
        try builder.open(.{
            .key = bit_key + at,
            .fill = if (is_on) look.now.green_bg else p.surface,
            .radius = 6,
            .border_width = 1,
            .border_color = if (is_on) look.now.green_border else p.surface1,
            .paint = &.{ .hovered_border = look.now.mauve_border },
            .pointer = .pointer,
            .on_click = context.on_with(.press_peek, @as(u32, press_bit + index)),
            .style = .{ .width = .{ .points = 26 }, .align_items = .center, .padding = .{ .top = 1, .bottom = 1 }, .shrink = 0 },
        });
        try builder.say(.{ .role = .check_box, .name = std.fmt.bufPrint(&room, "bit {d}", .{place}) catch "bit", .states = .{ .is_checked = is_on } });
        try ui.text(builder, if (is_on) "1" else "0", look.words(12, if (is_on) p.green else p.overlay));
        try ui.text(builder, std.fmt.bufPrint(&room, "{d}", .{place}) catch "", look.words(8, p.dim));
        builder.close();
    }
    builder.close();
}

/// The three rows of `x <<= 1`, only if they say what the program did.
fn add_operation(peek: *const Peek, line: []const u8, builder: *gpuzi.Builder, bits: u16) !void {
    const p = &look.now.p;
    if (peek.changed != null) return;
    const operation = values.operation_of(line) orelse return;
    const before = peek.previous() orelse return;
    const now = peek.number() orelse return;
    if (values.operate(before, operation, bits) != values.operate(now, .{ .sign = "|", .operand = 0 }, bits)) return;
    try section(builder, 2);
    const rows = [_]struct { []const u8, Number }{ .{ "", before }, .{ operation.sign, operation.operand }, .{ "=", now } };
    for (rows, 0..) |row, which| {
        try builder.open(.{ .style = .{ .direction = .row, .align_items = .center, .gap = 2, .shrink = 0 } });
        try builder.open(.{ .style = .{ .width = .{ .points = 22 }, .align_items = .end, .padding = .{ .right = 4 }, .shrink = 0 } });
        try ui.text(builder, row[0], look.words(11, p.overlay_dim));
        builder.close();
        for (0..bits) |at| {
            const is_on = values.bit_at(row[1], bits, @intCast(at));
            const is_result = which == 2;
            try builder.open(.{
                .radius = 4,
                .fill = if (is_result) look.now.mauve_dim else if (is_on) look.now.green_bg else p.surface,
                .style = .{ .width = .{ .points = 17 }, .align_items = .center, .shrink = 0 },
            });
            try ui.text(builder, if (is_on) "1" else "0", look.words(11, if (is_result) p.mauve else if (is_on) p.green else p.overlay_dim));
            builder.close();
        }
        builder.close();
    }
    builder.close();
}

fn add_bytes(builder: *gpuzi.Builder, shown: Number, bits: u16) !void {
    const p = &look.now.p;
    try section(builder, 4);
    try ui.text(builder, "BYTES IN MEMORY (LITTLE ENDIAN)", label_style());
    try builder.open(.{ .style = .{ .direction = .row, .wrap = true, .gap = 4 } });
    for (0..(bits + 7) / 8) |at| {
        var room: [8]u8 = undefined;
        try builder.open(.{ .fill = p.surface, .radius = 6, .border_width = 1, .border_color = p.surface1, .style = .{ .align_items = .center, .padding = ui.edges(2, 7), .shrink = 0 } });
        try ui.text(builder, std.fmt.bufPrint(&room, "{X:0>2}", .{values.byte_at(shown, bits, @intCast(at))}) catch "", look.words(12, p.sky));
        try ui.text(builder, std.fmt.bufPrint(&room, "+{d}", .{at}) catch "", look.words(9, p.dim));
        builder.close();
    }
    builder.close();
    builder.close();
}

fn add_fields(builder: *gpuzi.Builder, fields: []const wire.Field, peek: *const Peek) !void {
    const p = &look.now.p;
    const shares = [_]f32{ 1.2, 1.4, 0.8, 0.9, 1.2 };
    try section(builder, 3);
    try add_columns(builder, &shares, .{ "FIELD", "TYPE", "OFFSET", "SIZE", "VALUE" }, @splat(p.overlay_dim), 10);
    // A struct with more of them is not looked at one by one.
    for (fields[0..@min(fields.len, 64)]) |*field| {
        var rooms: [3][values.text_most]u8 = undefined;
        const bits = values.bits_of(field.typeName, peek.language) orelse @as(u16, @intCast(@min(field.size * 8, 128)));
        const text = if (values.number_of(field.preview)) |number| values.write(&rooms[2], number, if (bits > 0) bits else null, peek.format) else field.preview;
        try add_columns(builder, &shares, .{
            field.name,
            field.typeName,
            std.fmt.bufPrint(&rooms[0], "+{d}", .{field.offset}) catch "",
            std.fmt.bufPrint(&rooms[1], "{d} B", .{field.size}) catch "",
            text,
        }, .{ p.text, p.overlay, p.subtext, p.subtext, p.green }, 12);
    }
    builder.close();
}

fn add_columns(builder: *gpuzi.Builder, shares: *const [5]f32, texts: [5][]const u8, colors: [5]gpuzi.Color, size: f32) !void {
    try builder.open(.{ .style = .{ .direction = .row, .gap = 10, .shrink = 0 } });
    for (shares, texts, colors) |share, text, color| {
        try builder.leaf(.{
            .style = .{ .grow = share, .basis = .{ .points = 0 }, .min_width = .{ .points = 0 } },
            .text = .{ .bytes = text, .style = look.cut(look.words(size, color)) },
        });
    }
    builder.close();
}
