//! The panel of the terminal: what the program wrote, what is wrong, and how the run went.
const std = @import("std");
const gpuzi = @import("gpuzi");
const bars = @import("bars.zig");
const icons = @import("icons.zig");
const look = @import("look.zig");
const output_zig = @import("output.zig");
const ui = @import("ui.zig");
const wire = @import("wire.zig");
const page_zig = @import("page.zig");
const Language = @import("language.zig").Language;
const Page = page_zig.Page;
const Context = gpuzi.Context(Page);

pub const View = enum(u8) {
    output,
    problems,
    runtime,

    fn label(view: View) []const u8 {
        return switch (view) {
            .output => "Output",
            .problems => "Problems",
            .runtime => "Runtime",
        };
    }

    fn icon(view: View) icons.Icon {
        return switch (view) {
            .output => .terminal,
            .problems => .triangle_alert,
            .runtime => .activity,
        };
    }
};

const row_key: u64 = 8 << 32;
const problem_key: u64 = 9 << 32;
const bar_key: u64 = 10 << 32;
pub const list_key: u64 = 11 << 32;

pub fn describe(page: *const Page, context: *const Context, builder: *gpuzi.Builder, is_below: bool) !void {
    const p = &look.now.p;
    const has_focus = builder.has_focus(page_zig.panel_key);
    const layout = &page.data.files.client.local.layout;
    var style: gpuzi.Style = .{ .min_width = .{ .points = 0 }, .min_height = .{ .points = 0 } };
    if (layout.termMax) {
        style.grow = 1;
        style.basis = .{ .points = 0 };
    } else if (is_below) {
        const size = context.size_of(page_zig.page_key) orelse .{ 0, 600 };
        style.height = .{ .points = @max(@min(260, size[1] * 0.38), 148) };
        style.shrink = 0;
    } else {
        style.width = .{ .points = 340 };
        style.max_width = .{ .percent = 40 };
        style.shrink = 0;
    }
    try builder.open(.{
        .key = page_zig.panel_key,
        .fill = p.mantle,
        .clips = true,
        .border_width = if (has_focus) 1 else 0,
        .border_color = look.now.mauve_border,
        .style = style,
        .keys = &.{ .takes_focus = true, .on_key = context.on(.key_in_panel) },
    });
    try add_header(page, context, builder);
    switch (page.state.view) {
        .output => try add_output(page, context, builder),
        .problems => try add_problems(page, context, builder),
        .runtime => try add_runtime(page, builder),
    }
    if (page.state.view == .output) try add_tests_bar(page, context, builder);
    builder.close();
}

fn add_header(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    try builder.open(.{ .style = ui.row(10, .{ .left = 14, .top = 7, .right = 10, .bottom = 5 }) });
    try ui.dot(builder, 7, bars.tone(page));
    var room: [64]u8 = undefined;
    const view = page.state.view;
    const count = page.data.shown.problems.len;
    const label = switch (view) {
        .output => "",
        .problems => if (count > 0) std.fmt.bufPrint(&room, "Problems {d}", .{count}) catch "" else "Problems",
        else => view.label(),
    };
    try ui.text(builder, label, look.words(12, p.subtext));
    try ui.space(builder);
    try ui.icon_button(page, context, builder, .{
        .key = bar_key,
        .icon = .ellipsis_vertical,
        .size = 15,
        .tip = "",
        .is_open = page.state.menu == .panel,
    }, context.on_with(.press, page_zig.Press{ .what = .menu, .at = @backingInt(page_zig.Menu.panel) }));
    try builder.say(.{ .role = .menu_button, .name = "Terminal options" });
    builder.close();
}

pub fn add_menu(page: *const Page, context: *const Context, builder: *gpuzi.Builder, is_narrow: bool, inset: gpuzi.Insets) !void {
    const layout = &page.data.files.client.local.layout;
    try ui.open_menu(builder, inset, context.on_with(.press, page_zig.Press{ .what = .close_menu }));
    var key: u64 = page_zig.menu_key;
    if (!is_narrow) {
        try ui.menu_item(builder, key, .{ .icon = .panel_right, .label = "Dock right", .is_on = layout.dock == .right and !layout.termMax, .on_click = context.on_with(.press, page_zig.Press{ .what = .dock_right }) });
        try ui.menu_item(builder, key + 1, .{ .icon = .panel_bottom, .label = "Dock bottom", .is_on = layout.dock == .bottom and !layout.termMax, .on_click = context.on_with(.press, page_zig.Press{ .what = .dock_bottom }) });
    }
    key += 2;
    try ui.menu_item(builder, key, .{
        .icon = if (layout.termMax) .minimize_2 else .maximize_2,
        .label = if (layout.termMax) "Restore size" else "Maximize",
        .is_on = layout.termMax,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .maximize }),
    });
    try ui.menu_item(builder, key + 1, .{
        .icon = .flask_conical,
        .label = if (page.state.has_tests) "Hide tests" else "Show tests",
        .note = "Ctrl+T",
        .is_on = page.state.has_tests,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .tests }),
    });
    key += 2;
    try ui.line_across(builder);
    for (std.enums.values(View)) |view| {
        var room: [64]u8 = undefined;
        const count = page.data.shown.problems.len;
        const label = if (view == .problems and count > 0) std.fmt.bufPrint(&room, "Problems {d}", .{count}) catch "Problems" else view.label();
        try ui.menu_item(builder, key, .{
            .icon = view.icon(),
            .label = label,
            .is_on = page.state.view == view,
            .on_click = context.on_with(.press, page_zig.Press{ .what = .view, .at = @backingInt(view) }),
        });
        key += 1;
    }
    try ui.line_across(builder);
    try ui.menu_item(builder, key, .{ .icon = .eraser, .label = "Clear output", .on_click = context.on_with(.press, page_zig.Press{ .what = .clear_output }) });
    try ui.menu_item(builder, key + 1, .{ .icon = .x, .label = "Close terminal", .note = "Ctrl+J", .on_click = context.on_with(.press, page_zig.Press{ .what = .toggle_panel }) });
    builder.close();
}

// Output ------------------------------------------------------------------------------------------

fn add_output(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const rows = page.data.shown.rows;
    const client = page.data.files.client;
    const entries = client.run.output.entries.items;
    const range = try builder.open_measured_rows(.{
        .key = list_key,
        .opacity = if (page.state.has_tests) 0.45 else 1,
        .scroll = &.{ .thumb = p.surface1 },
        .style = .{
            .grow = 1,
            .basis = .{ .points = 0 },
            .min_height = .{ .points = 0 },
            .padding = .{ .top = 7 },
        },
        .keys = &.{ .measures_size = true },
    }, .{ .count = @intCast(rows.len), .least_height = 20, .stays = .at_its_end });
    for (range.first..range.end) |at| {
        const key = row_key + at;
        const outer: gpuzi.Style = .{ .padding = ui.edges(2.5, 10) };
        switch (rows[at]) {
            .command => {
                var room: [200]u8 = undefined;
                const own: Language = client.run_language orelse client.active_language orelse client.language();
                const pack = own.pack();
                const tests = client.run.all_tests().len;
                const text = if (tests > 0)
                    std.fmt.bufPrint(&room, "$ {s} · {s} ({d})", .{ pack.run, pack.run_tests, tests })
                else
                    std.fmt.bufPrint(&room, "$ {s}", .{pack.run});
                const bold: gpuzi.Text.Part = .{ .start = 0, .end = 1, .family = look.family(.bold) };
                try builder.leaf(.{
                    .key = key,
                    .style = .{ .padding = ui.edges(2.5, 14) },
                    .text = .{ .bytes = text catch pack.run, .style = look.wrapped(look.words(12.5, p.green)), .parts = &.{bold} },
                });
            },
            .entry => |entry| if (entry.at < entries.len) {
                try builder.open(.{ .key = key, .style = outer });
                try add_entry(page, context, builder, &entries[entry.at], entry.at, entry.is_child);
                builder.close();
            } else try builder.leaf(.{ .key = key }),
            .fold => |fold| {
                try builder.open(.{ .key = key, .style = .{ .padding = ui.edges(2.5, 14) } });
                try add_fold(context, builder, @intCast(at), &fold, entries);
                builder.close();
            },
            .empty => try builder.leaf(.{
                .key = key,
                .style = .{ .padding = ui.edges(4, 14) },
                .text = .{ .bytes = "Output will show up here.", .style = look.words(12.5, p.dim) },
            }),
            .stage => {
                var room: [300]u8 = undefined;
                const path = page.data.files.current().path;
                const text = switch (client.run.state) {
                    .instrumenting => "⟳ instrumenting…",
                    .compiling => std.fmt.bufPrint(&room, "⟳ compiling {s}…", .{path}) catch "⟳ compiling…",
                    .testing => "⟳ running tests…",
                    else => "⟳ running…",
                };
                try builder.leaf(.{
                    .key = key,
                    .style = .{ .padding = ui.edges(2.5, 14) },
                    .text = .{ .bytes = text, .style = look.words(12.5, p.yellow) },
                });
            },
        }
    }
    builder.close();
}

fn add_entry(page: *const Page, context: *const Context, builder: *gpuzi.Builder, entry: *const output_zig.Entry, at: u32, is_child: bool) !void {
    const p = &look.now.p;
    const has_place = entry.place != null;
    if (is_child) try builder.open(.{ .style = .{ .direction = .row, .padding = .{ .left = 8 } } });
    if (is_child) try builder.leaf(.{ .fill = p.surface0, .style = .{ .width = .{ .points = 1 }, .shrink = 0 } });
    var style = ui.row(8, if (is_child) .{ .left = 12, .right = 4 } else ui.edges(0, 4));
    style.align_items = .start;
    if (is_child) {
        style.grow = 1;
        style.basis = .{ .points = 0 };
        style.min_width = .{ .points = 0 };
    }
    try builder.open(.{
        .key = row_key + (1 << 31) + at,
        .radius = 6,
        .hovered_fill = if (has_place) look.now.surface0_dim else .transparent,
        .pointer = if (has_place) .pointer else .default,
        .on_click = if (has_place) context.on_with(.press, page_zig.Press{ .what = .entry, .at = at }) else null,
        .style = style,
        .keys = &.{ .on_hover = context.on_hover(.over_entry, at) },
    });
    try builder.say(.{ .role = if (has_place) .button else .label, .name = entry.text });
    try ui.text(builder, if (entry.kind == .typed) "‹" else "›", look.words(12.5, p.dim));
    var fills = ui.fills;
    fills.min_height = .auto;
    try builder.leaf(.{ .style = fills, .text = .{ .bytes = entry.text, .style = look.wrapped(look.words(12.5, switch (entry.kind) {
        .program => p.text,
        .wrong => p.red,
        .typed => p.mauve,
    })) } });
    var room: [32]u8 = undefined;
    const first = page.data.files.client.run.output.entries.items[0].time_ms;
    const seconds = @as(f64, @floatFromInt(entry.time_ms -| first)) / 1000;
    try ui.text(builder, std.fmt.bufPrint(&room, "{d:.3}s", .{seconds}) catch "", look.words(11, p.dim));
    if (page.state.over_entry == at) if (entry.place) |*place| try add_origin(page, builder, place);
    builder.close();
    if (is_child) builder.close();
}

/// Where an entry was written from, over the row that the pointer is on.
fn add_origin(page: *const Page, builder: *gpuzi.Builder, place: *const wire.Place) !void {
    const p = &look.now.p;
    var room: [400]u8 = undefined;
    var text: std.Io.Writer = .fixed(&room);
    text.print("↳ src/{s}:{d}:{d} · execution #{d}", .{
        wire.path_of(place.path, page.data.files.entry()), place.line, place.column, place.executionIndex,
    }) catch {};
    var part: gpuzi.Text.Part = .{ .start = 0, .end = 0, .color = p.yellow };
    if (place.loop) |*loop| {
        text.print(" · loop {d}:{d} · ", .{ loop.line, loop.column }) catch {};
        part.start = @intCast(text.end);
        text.print("{s}={s}", .{ loop.variable, loop.value }) catch {};
        part.end = @intCast(text.end);
    }
    try builder.leaf(.{
        .floats = true,
        .fill = p.surface,
        .radius = 7,
        .border_width = 1,
        .border_color = p.surface1,
        .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 12 }, .bottom = .{ .percent = 100 } },
            .padding = ui.edges(3, 9),
        },
        .text = .{ .bytes = text.buffered(), .style = look.words(11, p.subtext), .parts = if (part.end > 0) &.{part} else &.{} },
    });
}

fn add_fold(context: *const Context, builder: *gpuzi.Builder, at: u32, fold: anytype, entries: []const output_zig.Entry) !void {
    const p = &look.now.p;
    var room: [300]u8 = undefined;
    var text: std.Io.Writer = .fixed(&room);
    text.writeAll(if (fold.is_open) "▾ " else "▸ ") catch {};
    if (fold.is_panic) text.writeAll("panic trace") catch {} else if (fold.start < entries.len) if (entries[fold.start].place) |*place| {
        text.print("trace · {s}:{d}", .{ if (place.path) |path| std.fs.path.basename(path) else "line", place.line }) catch {};
        if (place.loop) |*loop| text.print(" · loop {s}", .{loop.variable}) catch {};
    };
    text.print(" ({d} lines)", .{fold.end - fold.start}) catch {};
    try builder.open(.{
        .key = row_key + (3 << 30) + at,
        .fill = p.surface,
        .radius = 8,
        .border_width = 1,
        .border_color = p.surface0,
        .paint = &.{ .hovered_border = p.surface1 },
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .fold, .at = at }),
        .style = ui.row(16, ui.edges(5, 9)),
    });
    try ui.text_that_fills(builder, text.buffered(), look.words(12.5, p.overlay_dim));
    try ui.text(builder, if (fold.is_open) "hide" else "show", look.words(11, p.dim));
    builder.close();
}

// Problems ----------------------------------------------------------------------------------------

fn add_problems(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const problems = page.data.shown.problems;
    try builder.open(.{
        .key = problem_key,
        .scroll = &.{ .thumb = p.surface1 },
        .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_height = .{ .points = 0 }, .padding = .all(10), .gap = 4 },
    });
    if (problems.len == 0) try ui.text(builder, "No diagnostics.", look.words(12.5, p.dim));
    const entry = page.data.files.entry();
    // More of them than this are of one mistake.
    for (problems[0..@min(problems.len, 200)], 0..) |*problem, at| {
        const own = problem.own;
        var style = ui.row(8, ui.edges(7, 9));
        style.align_items = .start;
        style.shrink = 0;
        try builder.open(.{
            .key = problem_key + 1 + at,
            .radius = 8,
            .hovered_fill = look.now.surface0_dim,
            .pointer = .pointer,
            .on_click = context.on_with(.press, page_zig.Press{ .what = .problem, .at = @intCast(at) }),
            .style = style,
        });
        const sign: struct { []const u8, gpuzi.Color } = switch (own.severity) {
            .@"error" => .{ "×", p.red },
            .warning => .{ "△", p.yellow },
            else => .{ "△", p.blue },
        };
        try builder.leaf(.{ .style = .{ .width = .{ .points = 16 }, .shrink = 0 }, .text = .{ .bytes = sign[0], .style = look.words(13, sign[1]) } });
        var column = ui.fills;
        column.min_height = .auto;
        column.gap = 2;
        try builder.open(.{ .style = column });
        try builder.leaf(.{ .text = .{ .bytes = own.message, .style = look.wrapped(look.words(13, p.text)) } });
        var room: [400]u8 = undefined;
        const where = std.fmt.bufPrint(&room, "src/{s} · {s} · Ln {d}, Col {d}", .{ wire.path_of(own.path, entry), problem.owner, own.line, own.column });
        try builder.leaf(.{ .text = .{ .bytes = where catch "", .style = look.wrapped(look.words(11, p.dim)) } });
        builder.close();
        builder.close();
    }
    builder.close();
}

// Runtime -----------------------------------------------------------------------------------------

fn add_runtime(page: *const Page, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const client = page.data.files.client;
    const run = &client.run;
    const session = &client.session.?;
    const own = client.active_language orelse client.language();
    const result = run.result();
    try builder.open(.{
        .key = problem_key - 1,
        .scroll = &.{ .thumb = p.surface1 },
        .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_height = .{ .points = 0 }, .padding = .all(14), .gap = 8 },
    });
    var rooms: [8][120]u8 = undefined;
    const count = run.all_tests().len;
    const supported = if (run.probes) |probes| probes.value.probes.len else 0;
    const help = &page.data.files.current().model.help;
    const lsp_name = own.pack().server;
    const rows = [_][2][]const u8{
        .{ "State", run.state.label() },
        .{ "Exit code", if (result) |one| if (one.exitCode) |code| std.fmt.bufPrint(&rooms[0], "{d}", .{code}) catch "" else "—" else "—" },
        .{ "Signal", if (result) |one| one.signal orelse "—" else "—" },
        .{ "Timeout", if (result != null and result.?.timedOut) "yes" else "no" },
        .{ "Probes / values", std.fmt.bufPrint(&rooms[1], "{d} / {d}", .{ supported, run.values.items.len }) catch "" },
        .{ "Tests", if (count == 0) "—" else std.fmt.bufPrint(&rooms[2], "{d}/{d}", .{ count - run.failing_count(), count }) catch "" },
        .{ "Toolchain", session.made.value.tool_of(@tagName(own), "run") orelse "—" },
        .{ "LSP", if (help.server) |server| if (server.link.is_ready) std.fmt.bufPrint(&rooms[3], "{s} connected", .{lsp_name}) catch lsp_name else std.fmt.bufPrint(&rooms[3], "{s} starting", .{lsp_name}) catch lsp_name else "none for this file" },
    };
    for (rows) |row| {
        try builder.open(.{ .style = .{ .direction = .row, .gap = 16 } });
        try builder.leaf(.{ .style = .{ .width = .{ .points = look.scaled(112) }, .shrink = 0 }, .text = .{ .bytes = row[0], .style = look.words(12, p.overlay) } });
        var style = ui.fills;
        style.min_height = .auto;
        try builder.leaf(.{ .style = style, .text = .{ .bytes = row[1], .style = look.wrapped(look.words(12, p.text)) } });
        builder.close();
    }
    builder.close();
}

// Tests -------------------------------------------------------------------------------------------

/// The colour of all the tests of the run.
pub fn tone_of_tests(page: *const Page) gpuzi.Color {
    const p = &look.now.p;
    const run = &page.data.files.client.run;
    if (run.summary == null or run.state.is_active() or run.all_tests().len == 0) return p.dim;
    return if (page.data.shown.failing == 0) p.green else p.red;
}

pub fn score(page: *const Page, room: []u8) []const u8 {
    const run = &page.data.files.client.run;
    const count = run.all_tests().len;
    if (count == 0) return "0";
    const is_done = run.summary != null and !run.state.is_active() and run.state != .debouncing;
    if (!is_done) return std.fmt.bufPrint(room, "—/{d}", .{count}) catch "";
    return std.fmt.bufPrint(room, "{d}/{d}", .{ count - page.data.shown.failing, count }) catch "";
}

pub fn color_of_test(page: *const Page, id: []const u8) gpuzi.Color {
    const p = &look.now.p;
    const outcome = page.data.files.client.run.outcome_of(id) orelse return p.surface1;
    return if (outcome.is_failing()) p.red else if (outcome.status == .skipped) p.yellow else p.green;
}

fn add_tests_bar(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    try builder.leaf(.{ .fill = p.surface0, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    var style = ui.row(8, ui.edges(9, 14));
    style.shrink = 0;
    try builder.open(.{
        .key = bar_key + 1,
        .fill = p.surface,
        .hovered_fill = look.now.surface0_dim,
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .tests }),
        .style = style,
    });
    try builder.say(.{ .role = .button, .name = "Show tests" });
    try icons.add(builder, .chevron_up, 13, p.overlay);
    const color = tone_of_tests(page);
    try ui.dot(builder, 7, color);
    try ui.text(builder, "Tests", look.words(12, p.text));
    var bars_style = ui.fills;
    bars_style.min_height = .auto;
    bars_style.direction = .row;
    bars_style.gap = 3;
    try builder.open(.{ .clips = true, .style = bars_style });
    const tests = page.data.files.client.run.all_tests();
    for (tests[0..@min(tests.len, 24)]) |*one| try builder.leaf(.{
        .radius = 2,
        .fill = color_of_test(page, one.testId),
        .style = .{ .height = .{ .points = 4 }, .grow = 1, .basis = .{ .points = 0 }, .max_width = .{ .points = 34 } },
    });
    builder.close();
    var room: [32]u8 = undefined;
    try ui.text(builder, score(page, &room), look.words_in(.bold, 11.5, if (tests.len == 0) p.dim else color));
    try ui.text(builder, "Ctrl+T", look.words(11, p.dim));
    builder.close();
}
