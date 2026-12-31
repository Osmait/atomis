//! The panel of the terminal: what the program wrote, what is wrong, and how the run went.
const std = @import("std");
const action_zig = @import("action.zig");
const gpuzi = @import("gpuzi");
const bars = @import("bars.zig");
const drawer = @import("drawer.zig");
const icons = @import("icons.zig");
const look = @import("look.zig");
const output_zig = @import("output.zig");
const run_zig = @import("run.zig");
const top = @import("top.zig");
const ui = @import("ui.zig");
const views = @import("views.zig");
const wire = @import("wire.zig");
const page_zig = @import("page.zig");
const Language = @import("language.zig").Language;
const Page = page_zig.Page;
const Context = gpuzi.Context(Page);

pub const View = enum(u8) {
    output,
    problems,
    runtime,
    dependencies,
    input,
    http,

    fn label(view: View) []const u8 {
        return switch (view) {
            .output => "Output",
            .problems => "Problems",
            .runtime => "Runtime",
            .dependencies => "Dependencies",
            .input => "Input",
            .http => "HTTP",
        };
    }

    fn icon(view: View) icons.Icon {
        return switch (view) {
            .output => .terminal,
            .problems => .triangle_alert,
            .runtime => .activity,
            .dependencies => .package,
            .input => .keyboard,
            .http => .code,
        };
    }
};

const row_key: u64 = 8 << 32;
const problem_key: u64 = 9 << 32;
const bar_key: u64 = 10 << 32;
const text_key: u64 = 12 << 32;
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
    // Its boxes copy what is theirs.
    const answers: ?gpuzi.Answers = if (has_focus) context.answers(action_zig.Action, &.{.copy}, .copy_selected) else null;
    try builder.open(.{
        .key = page_zig.panel_key,
        .fill = p.mantle,
        .clips = true,
        .border_width = if (has_focus) 1 else 0,
        .border_color = look.now.mauve_border,
        .style = style,
        .keys = &.{ .takes_focus = page.state.dialog == .none, .on_key = context.on(.key_in_panel), .answers = answers },
    });
    try add_header(page, context, builder, is_below);
    switch (page.state.view) {
        .output => try add_output(page, context, builder),
        .problems => try add_problems(page, context, builder),
        .runtime => try add_runtime(page, builder),
        .dependencies => try views.add_dependencies(page, context, builder),
        .input => try views.add_input(page, context, builder),
        .http => try views.add_http(page, context, builder),
    }
    if (page.state.view == .output) {
        if (page.data.files.client.is_reading()) try views.add_typed(page, context, builder);
        try add_tests_bar(page, context, builder);
    }
    if (page.state.has_tests) try drawer.describe(page, context, builder);
    builder.close();
}

fn add_header(page: *const Page, context: *const Context, builder: *gpuzi.Builder, is_below: bool) !void {
    const p = &look.now.p;
    const edges: gpuzi.Edges = .{ .left = 14, .top = 7, .right = 10, .bottom = 5 };
    // Beside the text it is at the top of the window, in the line of the tabs.
    const is_at_top = !is_below and page.corner(context) != .alone;
    try builder.open(.{
        .key = top.panel_key,
        .style = if (is_at_top) top.row(context, 10, edges, false) else ui.row(10, edges),
        .keys = if (is_at_top) top.keys(context) else null,
    });
    try ui.dot(builder, 7, bars.tone(page));
    var room: [64]u8 = undefined;
    const client = page.data.files.client;
    if (page.state.view != .output) {
        try ui.text(builder, label_of(page, page.state.view, &room), look.words(12, p.subtext));
    } else {
        if (client.is_serving()) {
            const text = std.fmt.bufPrint(&room, "● serving · PORT {d}", .{client.session.?.made.value.httpPort}) catch "serving";
            try add_chip(page, context, builder, bar_key + 2, text, "The program is serving — open HTTP to call it", .http);
        }
        if (client.input.items.len > 0) {
            var own: [32]u8 = undefined;
            const text = std.fmt.bufPrint(&room, "stdin · {s}", .{views.lines_label(&own, client.input.items)}) catch "stdin";
            try add_chip(page, context, builder, bar_key + 3, text, "The program reads this on stdin — open Input", .input);
        }
    }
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

/// The name of a view, with how many things it has.
fn label_of(page: *const Page, view: View, room: []u8) []const u8 {
    const count = switch (view) {
        .problems => page.data.shown.problems.len,
        .dependencies => if (page.data.files.client.run.dependencies) |*one| one.value.dependencies.len else 0,
        else => 0,
    };
    if (count == 0) return view.label();
    return std.fmt.bufPrint(room, "{s} {d}", .{ view.label(), count }) catch view.label();
}

/// Something of the run that is worth to see beside its output, and the way to it.
fn add_chip(page: *const Page, context: *const Context, builder: *gpuzi.Builder, key: u64, label: []const u8, tip: []const u8, view: View) !void {
    const p = &look.now.p;
    try builder.open(.{
        .key = key,
        .radius = 9,
        .border_width = 1,
        .border_color = p.surface1,
        .paint = &.{ .hovered_border = p.mauve },
        .pointer = .pointer,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .view, .at = @backingInt(view) }),
        .style = .{ .padding = ui.edges(1, 8), .shrink = 0 },
        .keys = &.{ .on_hover = context.on_hover(.over, ui.tag_of(key)) },
    });
    try ui.text(builder, label, look.words(11, if (view == .http) p.green else p.subtext));
    try ui.tip(page, builder, key, tip);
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
        .note = action_zig.shown("Ctrl+T"),
        .is_on = page.state.has_tests,
        .on_click = context.on_with(.press, page_zig.Press{ .what = .tests }),
    });
    key += 2;
    try ui.line_across(builder);
    for (std.enums.values(View)) |view| {
        var room: [64]u8 = undefined;
        const label = label_of(page, view, &room);
        var own: [32]u8 = undefined;
        const client = page.data.files.client;
        const note = switch (view) {
            .input => if (client.input.items.len > 0) views.lines_label(&own, client.input.items) else "",
            .http => if (client.is_serving()) "serving" else "",
            .dependencies => if (client.run.dependency_state) |*one| switch (one.value.state) {
                .installing, .removing => "⟳",
                else => "",
            } else "",
            else => "",
        };
        try ui.menu_item(builder, key, .{
            .icon = view.icon(),
            .label = label,
            .note = note,
            .is_on = page.state.view == view,
            .on_click = context.on_with(.press, page_zig.Press{ .what = .view, .at = @backingInt(view) }),
        });
        key += 1;
    }
    try ui.line_across(builder);
    const has_problems = page.state.view == .problems;
    const is_empty = if (has_problems) page.data.shown.problems.len == 0 else page.data.files.client.run.output.entries.items.len == 0;
    try ui.menu_item(builder, key, .{
        .icon = .copy,
        .label = if (has_problems) "Copy problems" else "Copy output",
        .on_click = if (is_empty) null else context.on_with(.act, @as(action_zig.Order, if (has_problems) .copy_problems else .copy_output)),
    });
    try ui.menu_item(builder, key + 1, .{ .icon = .eraser, .label = "Clear output", .on_click = context.on_with(.press, page_zig.Press{ .what = .clear_output }) });
    try ui.menu_item(builder, key + 2, .{ .icon = .x, .label = "Close terminal", .note = action_zig.shown("Ctrl+J"), .on_click = context.on_with(.press, page_zig.Press{ .what = .toggle_panel }) });
    builder.close();
}

// What is selected --------------------------------------------------------------------------------

/// Which text of the panel it is. An entry has the same number while the first ones go away, and a
/// problem is known by what it says.
pub fn tag_of_entry(entry: *const output_zig.Entry) u28 {
    return @as(u27, @truncate(entry.number));
}

pub fn tag_of_problem(problem: *const run_zig.Problem) u28 {
    var hash: std.hash.Wyhash = .init(0);
    for ([_][]const u8{ problem.owner, problem.own.path orelse "", problem.own.message }) |part| {
        hash.update(part);
        hash.update("\x00");
    }
    hash.update(std.mem.asBytes(&[_]u32{ problem.own.line, problem.own.column }));
    return @as(u28, 1 << 27) | @as(u27, @truncate(hash.final()));
}

/// A text that the mouse selects. A press that does not move is still one of its row.
fn add_text(page: *const Page, context: *const Context, builder: *gpuzi.Builder, key: u64, tag: u28, style: gpuzi.Style, is_pressed: bool, text: gpuzi.Text) !void {
    const marks = page.state.selection.marks(tag, text.bytes, look.now.p.surface1);
    var own = text;
    own.marks = &marks;
    try builder.leaf(.{
        .key = text_key + key,
        .pointer = if (is_pressed) .pointer else .text,
        .style = style,
        .text = own,
        .keys = &.{ .on_point = context.on_point(.point, tag) },
    });
}

/// A line for each one, as compilers write them.
pub fn text_of_problems(page: *const Page, gpa: std.mem.Allocator) ![]u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(gpa);
    const entry = page.data.files.entry();
    for (page.data.shown.problems) |*problem| {
        const own = problem.own;
        try text.print(gpa, "src/{s}:{d}:{d}: {t}: {s}\n", .{ wire.path_of(own.path, entry), own.line, own.column, own.severity, own.message });
    }
    return text.toOwnedSlice(gpa);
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
            .cut => {
                var room: [64]u8 = undefined;
                var own: [26]u8 = undefined;
                const all = output_zig.with_commas(&own, client.run.output.dropped + entries.len);
                try builder.leaf(.{
                    .key = key,
                    .style = .{ .padding = ui.edges(2.5, 14) },
                    .text = .{ .bytes = std.fmt.bufPrint(&room, "the last {d} of {s}", .{ entries.len, all }) catch "", .style = look.words(12.5, p.dim) },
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
    const has_place = entry.place != null or page.mention_in(entry.text) != null;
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
    const tag = tag_of_entry(entry);
    try add_text(page, context, builder, tag, tag, fills, has_place, .{ .bytes = entry.text, .style = look.wrapped(look.words(12.5, switch (entry.kind) {
        .program => p.text,
        .wrong => p.red,
        .typed => p.mauve,
    })) });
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
        const key = (1 << 30) + @as(u64, at);
        try add_text(page, context, builder, key, tag_of_problem(problem), .{}, true, .{ .bytes = own.message, .style = look.wrapped(look.words(13, p.text)) });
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
        .{ "Tests", if (count == 0) "—" else std.fmt.bufPrint(&rooms[2], "{d}/{d}", .{ run.good_count(), count }) catch "" },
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
    if (page.data.shown.failing > 0) return p.red;
    return if (page.data.shown.good == run.all_tests().len) p.green else p.dim;
}

pub fn score(page: *const Page, room: []u8) []const u8 {
    const run = &page.data.files.client.run;
    const count = run.all_tests().len;
    if (count == 0) return "0";
    const is_done = run.summary != null and !run.state.is_active() and run.state != .debouncing;
    const good = page.data.shown.good;
    if (!is_done or good + page.data.shown.failing == 0) return std.fmt.bufPrint(room, "—/{d}", .{count}) catch "";
    return std.fmt.bufPrint(room, "{d}/{d}", .{ good, count }) catch "";
}

pub fn color_of_test(page: *const Page, id: []const u8) gpuzi.Color {
    const p = &look.now.p;
    const outcome = page.data.files.client.run.outcome_of(id) orelse return p.surface1;
    return if (outcome.is_failing()) p.red else if (outcome.status == .skipped) p.yellow else p.green;
}

/// A small line for each test, with its colour.
pub fn add_bars(page: *const Page, builder: *gpuzi.Builder) !void {
    var style = ui.fills;
    style.min_height = .auto;
    style.direction = .row;
    style.gap = 3;
    try builder.open(.{ .clips = true, .style = style });
    const tests = page.data.files.client.run.all_tests();
    for (tests[0..@min(tests.len, 24)]) |*one| try builder.leaf(.{
        .radius = 2,
        .fill = color_of_test(page, one.testId),
        .style = .{ .height = .{ .points = 4 }, .grow = 1, .basis = .{ .points = 0 }, .max_width = .{ .points = 34 } },
    });
    builder.close();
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
    try add_bars(page, builder);
    const tests = page.data.files.client.run.all_tests();
    var room: [32]u8 = undefined;
    try ui.text(builder, score(page, &room), look.words_in(.bold, 11.5, if (tests.len == 0) p.dim else color));
    try ui.text(builder, action_zig.shown("Ctrl+T"), look.words(11, p.dim));
    builder.close();
}
