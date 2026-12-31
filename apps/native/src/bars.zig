//! What is around the text: the tabs with the buttons of the run above it, the line of the state below
//! everything, and the pill of the zen mode.
const std = @import("std");
const action_zig = @import("action.zig");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const icons = @import("icons.zig");
const look = @import("look.zig");
const top = @import("top.zig");
const ui = @import("ui.zig");
const vim_zig = @import("vim.zig");
const page_zig = @import("page.zig");
const Page = page_zig.Page;
const Context = gpuzi.Context(Page);

const tab_key: u64 = 4 << 32;
const close_key: u64 = 5 << 32;
const bar_key: u64 = 6 << 32;

pub fn add_tabs(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const files = page.data.files;
    const client = files.client;
    const choices = &client.preferences.now;
    const is_off = page.cannot_run() != null;
    try builder.open(.{ .key = top.tabs_key, .style = top.row(context, 10, ui.edges(7, 10), page.corner(context) == .tabs), .keys = top.keys(context) });
    if (!page.is_tree_seen(context) and !page.is_tight(context)) {
        try ui.icon_button(page, context, builder, .{ .key = bar_key, .icon = .panel_left, .tip = action_zig.shown("Show tree (Ctrl+B)") }, context.on_with(.press, page_zig.Press{ .what = .toggle_tree }));
    }
    var pill = ui.fills;
    pill.min_height = .auto;
    pill.direction = .row;
    pill.align_items = .center;
    pill.gap = 4;
    try builder.open(.{ .key = bar_key + 1, .clips = true, .scroll = &.{ .thumb = .transparent, .axes = .horizontal }, .style = pill });
    const is_hidden = choices.chrome.hideSingleTab and files.list.items.len <= 1;
    if (!is_hidden) {
        for (files.list.items, 0..) |one, index| {
            const is_active = index == files.at;
            const at: u32 = @intCast(index);
            var style = ui.row(7, ui.edges(3, 10));
            style.shrink = 0;
            try builder.open(.{
                .key = tab_key + one.model.number,
                .radius = 7,
                .fill = if (is_active) p.surface0 else .transparent,
                .hovered_fill = if (is_active) p.surface0 else look.now.surface0_dim,
                .pointer = .pointer,
                .on_click = context.on_with(.press, page_zig.Press{ .what = .tab, .at = at }),
                .style = style,
            });
            var room: [300]u8 = undefined;
            try builder.say(.{ .role = .tab, .name = std.fmt.bufPrint(&room, "tab {s}", .{one.path}) catch one.path, .states = .{ .is_chosen = is_active } });
            try icons.add_kind(builder, .of(one.path), 15, if (is_active) 1 else 0.55);
            try ui.text(builder, one.path, look.words(13, if (is_active) p.text else p.overlay));
            if (is_active and client.run.is_stale) try ui.dot(builder, 6, p.yellow);
            try builder.open(.{
                .key = close_key + one.model.number,
                .pointer = .pointer,
                .on_click = context.on_with(.press, page_zig.Press{ .what = .close_tab, .at = at }),
                .style = .{ .padding = ui.edges(0, 1), .shrink = 0 },
            });
            try builder.say(.{ .role = .button, .name = std.fmt.bufPrint(&room, "close {s}", .{one.path}) catch "close" });
            try builder.leaf(.{ .paint = &.{ .hovered_color = p.red }, .text = .{ .bytes = "✕", .style = look.words(12, p.dim) } });
            builder.close();
            builder.close();
        }
        try builder.open(.{
            .key = bar_key + 2,
            .pointer = .pointer,
            .on_click = context.on_with(.press, page_zig.Press{ .what = .palette }),
            .style = .{ .padding = ui.edges(3, 9), .shrink = 0 },
            .keys = &.{ .on_hover = context.on_hover(.over, ui.tag_of(bar_key + 2)) },
        });
        try builder.say(.{ .role = .button, .name = "Find file" });
        try builder.leaf(.{ .paint = &.{ .hovered_color = p.text }, .text = .{ .bytes = "+", .style = look.words(13, p.dim) } });
        builder.close();
    }
    builder.close();

    const is_auto = choices.settings.autoRun;
    try builder.open(.{
        .key = bar_key + 3,
        .pointer = if (is_off) .default else .pointer,
        .opacity = if (is_off) 0.5 else 1,
        .on_click = if (is_off) null else context.on_with(.press, page_zig.Press{ .what = .auto }),
        .style = .{ .shrink = 0 },
        .keys = &.{ .on_hover = context.on_hover(.over, ui.tag_of(bar_key + 3)) },
    });
    try builder.say(.{ .role = .switch_, .name = "Auto Run", .states = .{ .is_checked = is_auto } });
    const struck: []const gpuzi.Text.Part = &.{.{ .start = 0, .end = 4, .is_struck = true }};
    try builder.leaf(.{ .text = .{
        .bytes = "auto",
        .style = look.words(11.5, if (is_auto) p.mauve else p.dim),
        .parts = if (is_auto) &.{} else struck,
    } });
    try ui.tip(page, builder, bar_key + 3, if (is_auto) "Auto Run on" else "Auto Run paused");
    builder.close();
    try ui.icon_button(page, context, builder, .{ .key = bar_key + 4, .icon = .settings, .tip = action_zig.shown("Settings (Ctrl+,)") }, context.on_with(.press, page_zig.Press{ .what = .settings }));
    try add_run(page, context, builder, bar_key + 5);
    builder.close();
    try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
}

fn add_run(page: *const Page, context: *const Context, builder: *gpuzi.Builder, key: u64) !void {
    const p = &look.now.p;
    const is_active = page.data.files.client.run.state.is_active();
    const why = page.cannot_run();
    const is_off = why != null and !is_active;
    try builder.open(.{
        .key = key,
        .radius = 4,
        .fill = if (is_active) look.now.mauve_dim else p.mauve,
        .hovered_fill = if (is_active) look.now.mauve_dim else look.now.mauve_bright,
        .border_width = if (is_active) 1 else 0,
        .border_color = look.now.mauve_border,
        .opacity = if (is_off) 0.45 else 1,
        .pointer = if (is_off) .default else .pointer,
        .on_click = if (is_off) null else context.on_with(.press, page_zig.Press{ .what = if (is_active) .stop else .run }),
        .style = .{
            .width = .{ .points = 28 },
            .height = .{ .points = 24 },
            .align_items = .center,
            .justify_content = .center,
            .shrink = 0,
        },
        .keys = &.{ .on_hover = context.on_hover(.over, ui.tag_of(key)) },
    });
    try builder.say(.{ .role = .button, .name = if (is_active) "Stop" else "Run", .states = .{ .is_disabled = is_off } });
    try icons.add(builder, if (is_active) .square else .play, 13, if (is_active) p.mauve else p.base);
    builder.close();
}

// Below everything --------------------------------------------------------------------------------

const Mode = struct { []const u8, gpuzi.Color };

fn mode_of(page: *const Page, builder: *gpuzi.Builder, now: ?c.blk_vim_state) Mode {
    const p = &look.now.p;
    if (page.state.has_leader) return .{ "LEADER", p.mauve };
    if (builder.has_focus(page_zig.tree_key)) return .{ "TREE", p.mauve };
    if (builder.has_focus(page_zig.panel_key)) return .{ "TERMINAL", p.mauve };
    const state = now orelse return .{ "EDIT", p.mauve };
    const name = vim_zig.mode_name(state.mode);
    const color = if (std.mem.startsWith(u8, name, "INSERT")) p.green else if (std.mem.startsWith(u8, name, "VISUAL")) p.yellow else p.mauve;
    return .{ name, color };
}

pub fn add_state(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const files = page.data.files;
    const client = files.client;
    const session = &client.session.?;
    const run = &client.run;
    const one = files.current();
    const now: ?c.blk_vim_state = if (files.vim) |*vim| vim.state(&one.model) else null;
    try builder.leaf(.{ .fill = p.base, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    try builder.open(.{ .fill = p.mantle, .clips = true, .style = .{ .direction = .row, .align_items = .center, .shrink = 0 } });
    const mode = mode_of(page, builder, now);
    try builder.leaf(.{ .fill = mode[1], .style = .{ .padding = ui.edges(5, 13), .shrink = 0 }, .text = .{ .bytes = mode[0], .style = look.words_in(.bold, 12, p.base) } });
    if (now) |*state| try add_line_of_vim(builder, state);
    try builder.open(.{
        .key = bar_key + 16,
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .workspaces }),
        .style = ui.row(6, ui.edges(5, 12)),
    });
    try builder.say(.{ .role = .button, .name = "Workspace" });
    var room: [160]u8 = undefined;
    const name = if (session.made.value.workspace) |own| own.name else "scratch";
    try ui.text(builder, std.fmt.bufPrint(&room, "⌂ {s}", .{name}) catch name, look.words(12, p.subtext));
    try ui.text(builder, std.fmt.bufPrint(&room, "+{d}", .{run.values.items.len}) catch "", look.words_in(.bold, 12, p.green));
    builder.close();
    if (session.peers > 1) try add_part(builder, std.fmt.bufPrint(&room, "{d} devices", .{session.peers}) catch "", p.mauve);
    if (session.conflict) |path| {
        try add_part(builder, std.fmt.bufPrint(&room, "not saved — {s} changed elsewhere", .{path}) catch "not saved", p.red);
        try builder.leaf(.{
            .key = bar_key + 17,
            .pointer = .pointer,
            .on_click = context.on_with(.press, page_zig.Press{ .what = .keep_mine }),
            .style = .{ .padding = ui.edges(5, 6), .shrink = 0 },
            .paint = &.{ .hovered_color = p.text },
            .text = .{ .bytes = "keep mine", .style = look.words(12, p.mauve) },
        });
        if (session.has_theirs()) try builder.leaf(.{
            .key = bar_key + 19,
            .pointer = .pointer,
            .on_click = context.on_with(.press, page_zig.Press{ .what = .take_theirs }),
            .style = .{ .padding = ui.edges(5, 6), .shrink = 0 },
            .paint = &.{ .hovered_color = p.text },
            .text = .{ .bytes = "take theirs", .style = look.words(12, p.mauve) },
        });
    }
    const color = switch (run.state) {
        .compile_error, .runtime_error, .timed_out => p.red,
        .debouncing, .instrumenting, .compiling, .running, .testing => p.yellow,
        else => p.green,
    };
    const state_label = switch (client.connection) {
        .open => run.state.label(),
        .ended => "disconnected",
        else => "connecting",
    };
    if (client.is_resting()) {
        try add_part(builder, "disconnected", p.red);
        try builder.leaf(.{
            .key = bar_key + 18,
            .pointer = .pointer,
            .on_click = context.on_with(.press, page_zig.Press{ .what = .retry }),
            .style = .{ .padding = ui.edges(5, 6), .shrink = 0 },
            .paint = &.{ .hovered_color = p.text },
            .text = .{ .bytes = "retry", .style = look.words(12, p.mauve) },
        });
    } else try add_part(builder, state_label, if (client.connection == .open) color else p.yellow);
    // A thin window has room for little more than the state.
    const is_tight = page.is_tight(context);
    if (!files.is_empty() and !is_tight) try add_part(builder, std.fmt.bufPrint(&room, "src/{s}", .{one.path}) catch one.path, p.overlay);
    const said = page.words_below(context);
    var fills = ui.fills;
    fills.min_height = .auto;
    fills.padding = ui.edges(5, 12);
    try builder.leaf(.{ .style = fills, .text = .{ .bytes = said[0], .style = look.cut(look.words(12, if (said[1]) p.red else p.subtext)) } });
    if (now) |*state| {
        const keys = vim_zig.slice_of(state.keys);
        if (keys.len > 0) try add_part(builder, keys, p.dim);
    }
    if (is_tight) {} else if (run.result()) |result| {
        try add_part(builder, std.fmt.bufPrint(&room, "run {d:.0}ms · compile {d:.0}ms", .{ result.executionMs, result.compilationMs }) catch "", p.overlay);
    } else try add_part(builder, std.fmt.bufPrint(&room, "{t} · utf-8", .{client.active_language orelse client.language()}) catch "", p.overlay);
    var at = one.model.cursor_position();
    // With whole lines selected, the one of Vim is not where the selection ends.
    if (now) |*state| at = one.model.position_of(state.cursor);
    const count = one.model.selected().len;
    const where = if (count > 1 and now == null)
        std.fmt.bufPrint(&room, "{d} cursors", .{count})
    else
        std.fmt.bufPrint(&room, "{d}:{d}", .{ at.line + 1, at.column + 1 });
    try builder.leaf(.{ .fill = p.surface0, .style = .{ .padding = ui.edges(5, 12), .shrink = 0 }, .text = .{ .bytes = where catch "", .style = look.words(12, p.text) } });
    builder.close();
}

fn add_part(builder: *gpuzi.Builder, bytes: []const u8, color: gpuzi.Color) !void {
    try builder.leaf(.{ .style = .{ .padding = ui.edges(5, 12), .shrink = 0 }, .text = .{ .bytes = bytes, .style = look.words(12, color) } });
}

/// The line that is typed after `:` or `/`, the name of a macro that is recorded, or what Vim says.
fn add_line_of_vim(builder: *gpuzi.Builder, now: *const c.blk_vim_state) !void {
    const p = &look.now.p;
    const style = look.words(12, p.text);
    if (now.mode != c.BLK_VIM_COMMAND_LINE) {
        const letter: u8 = @truncate(now.recording);
        var room: [16]u8 = undefined;
        if (letter != 0) try add_part(builder, std.fmt.bufPrint(&room, "@{c}", .{letter}) catch "", p.red);
        return;
    }
    const question = vim_zig.slice_of(now.question);
    const line = vim_zig.slice_of(now.line);
    const at = @min(now.line_cursor, line.len);
    const sign: [1]u8 = .{@truncate(now.line_kind)};
    try builder.open(.{ .style = .{ .direction = .row, .shrink = 0, .padding = ui.edges(5, 10), .min_width = .{ .points = 160 } } });
    const start = if (question.len > 0) question else if (now.line_kind != 0) &sign else "";
    for ([_][]const u8{ start, line[0..at] }) |part| {
        if (part.len > 0) try builder.leaf(.{ .text = .{ .bytes = part, .style = style } });
    }
    try builder.leaf(.{ .fill = p.mauve, .style = .{ .width = .{ .points = 2 } } });
    if (at < line.len) try builder.leaf(.{ .text = .{ .bytes = line[at..], .style = style } });
    builder.close();
}

/// What Vim has to show when nothing is below everything: the line that is typed, the macro that is
/// recorded and what it says, until the next key. It is over the text, so nothing moves when it comes.
pub fn add_vim_alone(page: *const Page, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const files = page.data.files;
    const vim = if (files.vim) |*own| own else return;
    const now = vim.state(&files.current().model) orelse return;
    const message = if (vim.has_said) vim_zig.slice_of(now.message) else "";
    const is_typing = now.mode == c.BLK_VIM_COMMAND_LINE;
    if (!is_typing and now.recording == 0 and message.len == 0) return;
    try builder.open(.{ .style = .{
        .position = .absolute,
        .inset = .{ .left = .{ .points = 0 }, .right = .{ .points = 0 }, .bottom = .{ .points = 0 } },
        .direction = .row,
        .align_items = .center,
    }, .fill = p.mantle, .clips = true });
    try builder.leaf(.{ .style = .{ .width = .{ .points = 4 }, .shrink = 0 } });
    try add_line_of_vim(builder, &now);
    if (!is_typing and message.len > 0) {
        const color = if (now.message_level == c.BLK_VIM_FAILS) p.red else p.text;
        var fills = ui.fills;
        fills.min_height = .auto;
        fills.padding = ui.edges(5, 10);
        try builder.leaf(.{ .style = fills, .text = .{ .bytes = message, .style = look.cut(look.words(12, color)) } });
    }
    builder.close();
}

// Zen ---------------------------------------------------------------------------------------------

/// The colour of how the last run went.
pub fn tone(page: *const Page) gpuzi.Color {
    const p = &look.now.p;
    const run = &page.data.files.client.run;
    if (run.state.is_active()) return p.yellow;
    const result = run.result() orelse return p.dim;
    return if (result.exitCode == 0 and page.data.shown.failing == 0) p.green else p.red;
}

pub fn words_of_zen(page: *const Page, room: []u8) []const u8 {
    const run = &page.data.files.client.run;
    if (run.state.is_active()) return "running…";
    const result = run.result() orelse return run.state.label();
    const failing = page.data.shown.failing;
    if (run.summary) |*summary| {
        if (failing > 0) return std.fmt.bufPrint(room, "{d} test{s} failing", .{ failing, if (failing == 1) "" else "s" }) catch "";
        return std.fmt.bufPrint(room, "{d}/{d} tests ok · {d:.1}ms", .{ summary.value.passed, run.all_tests().len, result.executionMs }) catch "";
    }
    if (result.exitCode != 0) return "✗ error";
    return std.fmt.bufPrint(room, "✓ ok · {d:.1}ms", .{result.executionMs}) catch "";
}

pub fn add_pill(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const is_active = page.data.files.client.run.state.is_active();
    try builder.open(.{ .style = .{
        .position = .absolute,
        .inset = .{ .left = .{ .points = 0 }, .right = .{ .points = 0 }, .bottom = .{ .points = 18 } },
        .align_items = .center,
    } });
    try builder.open(.{
        .fill = p.surface,
        .radius = 4,
        .border_width = 1,
        .border_color = p.surface1,
        .shadow = look.shadow,
        .style = ui.row(12, ui.edges(9, 12)),
    });
    try ui.dot(builder, 8, tone(page));
    var room: [80]u8 = undefined;
    try ui.text(builder, words_of_zen(page, &room), look.words(12, p.subtext));
    const is_off = page.cannot_run() != null and !is_active;
    try builder.open(.{
        .key = bar_key + 32,
        .radius = 4,
        .fill = p.mauve,
        .hovered_fill = look.now.mauve_bright,
        .opacity = if (is_off) 0.45 else 1,
        .pointer = .pointer,
        .on_click = if (is_off) null else context.on_with(.press, page_zig.Press{ .what = if (is_active) .stop else .run }),
        .style = ui.row(6, ui.edges(5, 11)),
    });
    try icons.add(builder, if (is_active) .square else .play, 12, p.base);
    try ui.text(builder, if (is_active) "Stop" else "Run", look.words_in(.bold, 12, p.base));
    builder.close();
    try builder.leaf(.{
        .key = bar_key + 33,
        .radius = 4,
        .border_width = 1,
        .border_color = p.surface1,
        .hovered_fill = p.surface0,
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .zen }),
        .style = .{ .padding = ui.edges(4, 10) },
        .text = .{ .bytes = action_zig.shown("exit Ctrl+."), .style = look.words(12, p.subtext) },
    });
    builder.close();
    builder.close();
}
