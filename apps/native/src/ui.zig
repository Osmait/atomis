//! The small parts that the panels share: buttons with a picture, the menus, and the words that come
//! when the pointer rests over something.
const std = @import("std");
const gpuzi = @import("gpuzi");
const icons = @import("icons.zig");
const look = @import("look.zig");

pub const fills: gpuzi.Style = .{
    .grow = 1,
    .basis = .{ .points = 0 },
    .min_width = .{ .points = 0 },
    .min_height = .{ .points = 0 },
};

/// A row whose children are in its middle.
pub fn row(gap: f32, padding: gpuzi.Edges) gpuzi.Style {
    return .{ .direction = .row, .align_items = .center, .gap = gap, .padding = padding };
}

pub fn edges(vertical: f32, horizontal: f32) gpuzi.Edges {
    return .{ .left = horizontal, .right = horizontal, .top = vertical, .bottom = vertical };
}

pub fn text(builder: *gpuzi.Builder, bytes: []const u8, style: gpuzi.Text.Style) !void {
    try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{ .bytes = bytes, .style = style } });
}

/// One line that takes what is left of a row, and ends in "…" if it does not fit.
pub fn text_that_fills(builder: *gpuzi.Builder, bytes: []const u8, style: gpuzi.Text.Style) !void {
    var own = fills;
    own.min_height = .auto;
    try builder.leaf(.{ .style = own, .text = .{ .bytes = bytes, .style = look.cut(style) } });
}

pub fn space(builder: *gpuzi.Builder) !void {
    try builder.leaf(.{ .style = fills });
}

pub fn dot(builder: *gpuzi.Builder, size: f32, color: gpuzi.Color) !void {
    try builder.leaf(.{ .fill = color, .radius = size / 2, .style = .{
        .width = .{ .points = size },
        .height = .{ .points = size },
        .shrink = 0,
    } });
}

pub fn line_across(builder: *gpuzi.Builder) !void {
    try builder.leaf(.{ .fill = look.now.p.surface0, .style = .{
        .height = .{ .points = 1 },
        .margin = edges(4, 0),
        .shrink = 0,
    } });
}

/// Words under what the pointer rests over. The page knows which one, by the key of the element, and
/// this goes inside of it.
pub fn tip(page: anytype, builder: *gpuzi.Builder, key: u64, words: []const u8) !void {
    if (!page.state.is_tip_shown or page.state.tip != tag_of(key) or words.len == 0) return;
    try builder.leaf(.{
        .floats = true,
        .fill = look.now.p.surface0,
        .border_width = 1,
        .border_color = look.now.p.surface1,
        .radius = 4,
        .shadow = look.shadow,
        .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 0 }, .top = .{ .percent = 100 } },
            .margin = .{ .top = 6 },
            .padding = edges(5, 8),
            .max_width = .{ .points = 360 },
        },
        .text = .{ .bytes = words, .style = look.wrapped(look.words(11.5, look.now.p.text)) },
    });
}

pub const Button = struct {
    key: u64,
    icon: icons.Icon,
    size: f32 = 14,
    color: ?gpuzi.Color = null,
    tip: []const u8 = "",
    padding: gpuzi.Edges = edges(4, 5),
    is_open: bool = false,
};

pub fn icon_button(page: anytype, context: anytype, builder: *gpuzi.Builder, what: Button, on_click: ?gpuzi.Handler) !void {
    const p = &look.now.p;
    try builder.open(.{
        .key = what.key,
        .radius = 4,
        .fill = if (what.is_open) p.surface0 else .transparent,
        .hovered_fill = p.surface0,
        .pointer = if (on_click == null) .default else .pointer,
        .on_click = on_click,
        .style = .{ .padding = what.padding, .shrink = 0 },
        .keys = &.{ .on_hover = context.on_hover(.over, tag_of(what.key)) },
    });
    try builder.say(.{ .role = .button, .name = what.tip });
    try icons.add(builder, what.icon, what.size, what.color orelse if (what.is_open) p.text else p.overlay);
    try tip(page, builder, what.key, what.tip);
    builder.close();
}

pub const Item = struct {
    icon: ?icons.Icon = null,
    label: []const u8,
    note: []const u8 = "",
    is_on: bool = false,
    is_wrong: bool = false,
    on_click: ?gpuzi.Handler,
};

/// The box of a menu, which floats at a place of the element where it is. A press out of it closes it.
pub fn open_menu(builder: *gpuzi.Builder, inset: gpuzi.Insets, on_outside: gpuzi.Handler) !void {
    const p = &look.now.p;
    try builder.open(.{
        .floats = true,
        .on_click = on_outside,
        .fill = p.surface,
        .radius = 8,
        .border_width = 1,
        .border_color = p.surface1,
        .shadow = look.shadow,
        .style = .{ .position = .absolute, .inset = inset, .width = .{ .points = look.scaled(210) }, .padding = .all(5) },
    });
}

pub fn menu_item(builder: *gpuzi.Builder, key: u64, item: Item) !void {
    const p = &look.now.p;
    const is_off = item.on_click == null;
    const color = if (is_off) p.dim else if (item.is_wrong) p.red else if (item.is_on) p.text else p.subtext;
    try builder.open(.{
        .key = key,
        .radius = 4,
        .hovered_fill = if (is_off) .transparent else p.surface0,
        .pointer = if (is_off) .default else .pointer,
        .on_click = item.on_click,
        .style = row(9, edges(6, 8)),
    });
    try builder.say(.{ .role = .menu_item, .name = item.label });
    if (item.icon) |icon| try icons.add(builder, icon, 13, if (is_off) p.dim else if (item.is_on) p.mauve else p.overlay);
    try text_that_fills(builder, item.label, look.words(12, color));
    if (item.note.len > 0) try text(builder, item.note, look.words(11, p.dim));
    builder.close();
}

/// A button with words, as the ones of a dialog.
pub fn word_button(builder: *gpuzi.Builder, key: u64, label: []const u8, kind: enum { plain, main, wrong }, on_click: ?gpuzi.Handler) !void {
    const p = &look.now.p;
    const is_off = on_click == null;
    try builder.leaf(.{
        .key = key,
        .radius = 6,
        .fill = switch (kind) {
            .plain => p.surface0,
            .main => p.mauve,
            .wrong => p.red,
        },
        .hovered_fill = switch (kind) {
            .plain => p.surface1,
            .main => look.now.mauve_bright,
            .wrong => look.mix(p.red, p.text, 0.2),
        },
        .opacity = if (is_off) 0.5 else 1,
        .pointer = if (is_off) .default else .pointer,
        .on_click = on_click,
        .style = .{ .padding = edges(5, 12), .shrink = 0 },
        .text = .{ .bytes = label, .style = look.words_in(.bold, 12, if (kind == .plain) p.text else p.base) },
    });
}

/// What is behind a dialog. A press on it closes the dialog.
pub fn open_shade(builder: *gpuzi.Builder, key: u64, on_click: gpuzi.Handler) !void {
    try builder.open(.{
        .key = key,
        .fill = .{ .red = 0, .green = 0, .blue = 0, .alpha = 120 },
        .on_click = on_click,
        .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 0 }, .right = .{ .points = 0 }, .top = .{ .points = 0 }, .bottom = .{ .points = 0 } },
            .align_items = .center,
        },
    });
}

/// Which of the things that may have a tip is this one.
pub fn tag_of(key: u64) u32 {
    return @truncate(key ^ (key >> 32) *% 0x9E37_79B1);
}

/// One of some choices that are seen all at once.
pub const Pill = struct {
    key: u64,
    label: []const u8,
    is_on: bool,
    padding: gpuzi.Edges = edges(5, 11),
    size: f32 = 12,
    width: gpuzi.Length = .auto,
    role: @FieldType(gpuzi.Access, "role") = .button,
};

pub fn pill(builder: *gpuzi.Builder, what: Pill, on_click: ?gpuzi.Handler) !void {
    try open_choice(builder, what, on_click);
    try text(builder, what.label, look.words(what.size, if (what.is_on) look.now.p.text else look.now.p.overlay));
    builder.close();
}

/// The box of a choice, for one that has more than its name.
pub fn open_choice(builder: *gpuzi.Builder, what: Pill, on_click: ?gpuzi.Handler) !void {
    const p = &look.now.p;
    const has_focus = builder.has_focus(what.key);
    var style = row(8, what.padding);
    style.width = what.width;
    style.shrink = 0;
    try builder.open(.{
        .key = what.key,
        .radius = 5,
        .clips = true,
        .fill = if (what.is_on) look.now.mauve_dim else .transparent,
        .border_width = 1,
        .border_color = if (has_focus) p.mauve else if (what.is_on) look.now.mauve_border else p.surface0,
        .paint = &.{ .hovered_border = look.now.mauve_border },
        .pointer = if (on_click == null) .default else .pointer,
        .opacity = if (on_click == null) 0.5 else 1,
        .on_click = on_click,
        .style = style,
        .keys = &.{ .takes_focus = on_click != null },
    });
    try builder.say(.{ .role = what.role, .name = what.label, .states = .{ .is_chosen = what.is_on, .is_disabled = on_click == null } });
}

/// Words that do something, without a box.
pub fn link(builder: *gpuzi.Builder, key: u64, label: []const u8, style: gpuzi.Text.Style, on_click: gpuzi.Handler) !void {
    try builder.leaf(.{
        .key = key,
        .pointer = .pointer,
        .paint = &.{ .hovered_color = look.now.p.text },
        .on_click = on_click,
        .style = .{ .shrink = 0 },
        .text = .{ .bytes = label, .style = style },
    });
}

/// A paragraph that explains something.
pub fn hint(builder: *gpuzi.Builder, words: []const u8) !void {
    try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{ .bytes = words, .style = look.wrapped(look.words(11.5, look.now.p.dim)) } });
}

/// The name of a part of a panel.
pub fn title(builder: *gpuzi.Builder, words: []const u8) !void {
    try text(builder, words, look.words_in(.bold, 11, look.now.p.dim));
}
