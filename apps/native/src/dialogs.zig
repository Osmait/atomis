//! What opens over the window: the workspaces that stay, and the demos. The settings are in a file of
//! their own.
const std = @import("std");
const gpuzi = @import("gpuzi");
const demos = @import("demos.zig");
const icons = @import("icons.zig");
const look = @import("look.zig");
const ui = @import("ui.zig");
const page_zig = @import("page.zig");
const Action = @import("action.zig").Action;
const Language = @import("language.zig").Language;
const languages = @import("language.zig").all;
const Page = page_zig.Page;
const Press = page_zig.Press;
const Context = gpuzi.Context(Page);

pub const Dialog = enum { none, workspaces, demos, settings };

/// The box of any of them. It has the focus when nothing inside has it, so its keys are heard.
pub const box_key: u64 = 40 << 32;
const demo_key: u64 = 41 << 32;
const workspace_key: u64 = 42 << 32;

pub fn open_box(context: *const Context, builder: *gpuzi.Builder, name: []const u8, width: f32, top: f32) !void {
    const p = &look.now.p;
    var shade = p.base;
    shade.alpha = 184;
    try builder.open(.{
        .key = box_key + 1,
        .floats = true,
        .fill = shade,
        .on_click = context.on_with(.press, Press{ .what = .close_dialog }),
        .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 0 }, .right = .{ .points = 0 }, .top = .{ .points = 0 }, .bottom = .{ .points = 0 } },
            .align_items = .center,
            .padding = .{ .top = top, .left = 12, .right = 12 },
        },
    });
    try builder.open(.{
        .key = box_key,
        .fill = p.surface,
        .clips = true,
        .radius = 6,
        .border_width = 1,
        .border_color = p.surface1,
        .shadow = look.shadow,
        // A press inside is not one on what is behind.
        .on_click = context.on_with(.press, Press{ .what = .close_menu }),
        .style = .{ .width = .{ .points = width }, .max_width = .{ .percent = 100 }, .max_height = .{ .percent = 86 }, .shrink = 1 },
        .keys = &.{
            .takes_focus = true,
            .skips_tab = true,
            .groups_tabs = true,
            .answers = context.answers(Action, &.{.escape}, .act_in_dialog),
            .on_key = context.on(.key_in_dialog),
        },
    });
    try builder.say(.{ .role = .dialog, .name = name });
}

pub fn close_box(builder: *gpuzi.Builder) void {
    builder.close();
    builder.close();
}

fn line(builder: *gpuzi.Builder) !void {
    try builder.leaf(.{ .fill = look.now.p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
}

fn footer(builder: *gpuzi.Builder, words: []const u8) !void {
    try line(builder);
    try builder.leaf(.{ .style = .{ .padding = ui.edges(10, 15), .shrink = 0 }, .text = .{ .bytes = words, .style = look.wrapped(look.words(11, look.now.p.dim)) } });
}

fn open_list(builder: *gpuzi.Builder, key: u64, padding: f32) !void {
    try builder.open(.{
        .key = key,
        .scroll = &.{ .thumb = look.now.p.surface1 },
        .style = .{ .max_height = .{ .points = 420 }, .min_height = .{ .points = 0 }, .padding = .all(padding), .gap = 2 },
    });
}

// Workspaces --------------------------------------------------------------------------------------

/// How long ago, from the milliseconds that the server counts.
pub fn ago(room: []u8, then_ms: f64, now_ms: f64) []const u8 {
    const minutes = @round(@max(0, now_ms - then_ms) / 60_000);
    if (minutes < 1) return "just now";
    if (minutes < 60) return std.fmt.bufPrint(room, "{d:.0}m ago", .{minutes}) catch "";
    const hours = @round(minutes / 60);
    if (hours < 24) return std.fmt.bufPrint(room, "{d:.0}h ago", .{hours}) catch "";
    return std.fmt.bufPrint(room, "{d:.0}d ago", .{@round(hours / 24)}) catch "";
}

fn time_ms(page: *const Page) f64 {
    const time = std.Io.Clock.real.now(page.data.files.client.io);
    return @floatFromInt(@divTrunc(time.nanoseconds, std.time.ns_per_ms));
}

pub fn add_workspaces(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const client = page.data.files.client;
    try open_box(context, builder, "Workspaces", 520, 110);
    var top = ui.row(10, ui.edges(9, 15));
    top.shrink = 0;
    try builder.open(.{ .style = top });
    try icons.add(builder, .folder_plus, 14, p.mauve);
    var fills = ui.fills;
    fills.min_height = .auto;
    try builder.leaf(.{ .style = fills, .view = page.state.fields.workspace.view() });
    const is_named = std.mem.trim(u8, context.read(page.state.fields.workspace).?.text(), " ").len > 0;
    try ui.pill(builder, .{ .key = workspace_key, .label = "create", .is_on = false, .padding = ui.edges(1, 6), .size = 11 }, if (is_named) context.on_with(.press, Press{ .what = .create_workspace }) else null);
    builder.close();
    try line(builder);
    if (client.workspace_failure.len > 0) {
        try builder.leaf(.{ .style = .{ .padding = ui.edges(4, 12), .shrink = 0 }, .text = .{ .bytes = client.workspace_failure, .style = look.wrapped(look.words(11, p.red)) } });
    }
    try open_list(builder, workspace_key + 1, 8);
    const list = if (client.workspaces) |*known| known.value.workspaces else &.{};
    const active = client.local.workspace.slice();
    const now = time_ms(page);
    for (list, 0..) |*one, index| {
        const at: u32 = @intCast(index);
        const key = workspace_key + 16 + index * 4;
        const is_active = std.mem.eql(u8, one.id, active);
        if (page.state.renamed_workspace == at) {
            try builder.leaf(.{ .style = .{ .shrink = 0, .padding = ui.edges(3, 6) }, .view = page.state.fields.workspace_name.view() });
            continue;
        }
        var style = ui.row(8, ui.edges(7, 11));
        style.shrink = 0;
        try builder.open(.{ .radius = 8, .fill = if (is_active) p.surface0 else .transparent, .style = style });
        try add_open(context, builder, key, one.name, .{ .what = .open_workspace, .at = at });
        try ui.text_that_fills(builder, one.name, look.words(13, p.text));
        var rooms: [2][80]u8 = undefined;
        const meta = std.fmt.bufPrint(&rooms[0], "{s} · {s}", .{ one.language, ago(&rooms[1], one.updatedAt, now) }) catch "";
        try builder.leaf(.{ .text = .{ .bytes = meta, .style = look.words(11, p.dim) } });
        builder.close();
        for ([_]struct { icons.Icon, []const u8, page_zig.What }{
            .{ .pencil, "Rename", .rename_workspace },
            .{ .trash_2, "Delete", .delete_workspace },
        }, 1..) |tool, number| {
            var room: [140]u8 = undefined;
            try builder.open(.{
                .key = key + number,
                .radius = 4,
                .hovered_fill = p.surface1,
                .pointer = .pointer,
                .on_click = context.on_with(.press, Press{ .what = tool[2], .at = at }),
                .style = .{ .padding = .all(4), .shrink = 0 },
                .keys = &.{ .takes_focus = true },
            });
            try builder.say(.{ .role = .button, .name = std.fmt.bufPrint(&room, "{s} {s}", .{ tool[1], one.name }) catch tool[1] });
            try icons.add(builder, tool[0], 13, if (builder.has_focus(key + number)) p.mauve else p.overlay);
            builder.close();
        }
        builder.close();
    }
    if (list.len == 0) {
        const text = if (client.is_asking_workspaces) "asking the server…" else "no workspaces yet — name one above to keep its files";
        try builder.leaf(.{ .style = .{ .padding = ui.edges(7, 11), .shrink = 0 }, .text = .{ .bytes = text, .style = look.wrapped(look.words(12.5, p.dim)) } });
    }
    var style = ui.row(8, ui.edges(7, 11));
    style.shrink = 0;
    try builder.open(.{ .radius = 8, .fill = if (active.len == 0) p.surface0 else .transparent, .style = style });
    try add_open(context, builder, workspace_key + 2, "Open a scratch session", .{ .what = .open_scratch });
    try ui.text(builder, "Scratch session", look.words(13, p.text));
    try ui.text(builder, "temporary · discarded when you leave", look.words(11, p.dim));
    builder.close();
    builder.close();
    builder.close();
    try footer(builder, "A workspace keeps its files. New ones use the default template of the settings.");
    close_box(builder);
}

/// The part of a row that opens it.
fn add_open(context: *const Context, builder: *gpuzi.Builder, key: u64, name: []const u8, press: Press) !void {
    var style = ui.fills;
    style.min_height = .auto;
    style.gap = 2;
    const has_focus = builder.has_focus(key);
    try builder.open(.{
        .key = key,
        .radius = 4,
        .border_width = if (has_focus) 1 else 0,
        .border_color = look.now.p.mauve,
        .pointer = .pointer,
        .on_click = context.on_with(.press, press),
        .style = style,
        .keys = &.{ .takes_focus = true },
    });
    var room: [140]u8 = undefined;
    const said = if (press.what == .open_workspace) std.fmt.bufPrint(&room, "Open {s}", .{name}) catch name else name;
    try builder.say(.{ .role = .list_item, .name = said });
}

// Demos -------------------------------------------------------------------------------------------

/// Why a language cannot run here, or null.
fn cannot_run(page: *const Page, language: Language) bool {
    const session = &page.data.files.client.session.?;
    const tool = session.made.value.tool_of(@tagName(language), "run") orelse return true;
    return std.mem.eql(u8, tool, "unavailable");
}

pub const Found = struct { kind: usize, language: Language };

/// The one that Enter opens.
pub fn first_demo(page: *const Page, written: []const u8) ?Found {
    for (&demos.kinds, 0..) |*kind, index| for (languages) |language| {
        if (kind.matches(language, written) and !cannot_run(page, language)) return .{ .kind = index, .language = language };
    };
    return null;
}

pub fn demo_at(at: u32) Found {
    return .{ .kind = at / languages.len, .language = languages[at % languages.len] };
}

pub fn add_demos(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    try open_box(context, builder, "Demos", 600, 90);
    var top = ui.row(10, ui.edges(9, 15));
    top.shrink = 0;
    try builder.open(.{ .style = top });
    try icons.add(builder, .flask_conical, 14, p.mauve);
    var fills = ui.fills;
    fills.min_height = .auto;
    try builder.leaf(.{ .style = fills, .view = page.state.fields.demo.view() });
    builder.close();
    try line(builder);
    const written = context.read(page.state.fields.demo).?.text();
    try open_list(builder, demo_key, 0);
    var is_empty = true;
    for (&demos.kinds, 0..) |*kind, index| {
        const has_some = for (languages) |language| {
            if (kind.matches(language, written)) break true;
        } else false;
        if (!has_some) continue;
        if (!is_empty) try line(builder);
        is_empty = false;
        try builder.open(.{ .style = .{ .padding = ui.edges(12, 15), .gap = 6, .shrink = 0 } });
        try ui.text(builder, kind.title, look.words_in(.bold, 13, p.text));
        try builder.leaf(.{ .text = .{ .bytes = kind.summary, .style = look.wrapped(look.words(12, p.subtext)) } });
        try builder.open(.{ .style = .{ .direction = .row, .wrap = true, .gap = 6, .margin = .{ .top = 4 } } });
        for (languages, 0..) |language, number| {
            if (!kind.matches(language, written)) continue;
            const is_off = cannot_run(page, language);
            const pack = language.pack();
            const variant = kind.versions.get(language).?.variant;
            var room: [120]u8 = undefined;
            const label = if (variant.len > 0) std.fmt.bufPrint(&room, "{s} · {s}", .{ pack.label, variant }) catch pack.label else pack.label;
            const at: u32 = @intCast(index * languages.len + number);
            var said: [160]u8 = undefined;
            try ui.open_choice(builder, .{
                .key = demo_key + 1 + at,
                .label = std.fmt.bufPrint(&said, "{s} in {s}", .{ kind.title, label }) catch label,
                .is_on = false,
                .padding = ui.edges(5, 10),
            }, if (is_off) null else context.on_with(.press, Press{ .what = .open_demo, .at = at }));
            try icons.add_kind(builder, .of(pack.entry), 15, 1);
            try ui.text(builder, label, look.words(12, p.subtext));
            builder.close();
        }
        builder.close();
        builder.close();
    }
    if (is_empty) try builder.leaf(.{ .style = .{ .padding = ui.edges(12, 15) }, .text = .{ .bytes = "No demo matches.", .style = look.words(12.5, p.dim) } });
    builder.close();
    try footer(builder, "Opens in a new scratch session — your workspace stays as it is.");
    close_box(builder);
}

test "how long ago" {
    var room: [32]u8 = undefined;
    try std.testing.expectEqualStrings("just now", ago(&room, 1_000, 2_000));
    try std.testing.expectEqualStrings("5m ago", ago(&room, 0, 5 * 60_000));
    try std.testing.expectEqualStrings("3h ago", ago(&room, 0, 3 * 3_600_000));
    try std.testing.expectEqualStrings("2d ago", ago(&room, 0, 48 * 3_600_000));
}
