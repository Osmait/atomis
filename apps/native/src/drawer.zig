//! The drawer of the tests, over the output: how many passed, each one with what it said, and the runs
//! of before.
const std = @import("std");
const gpuzi = @import("gpuzi");
const icons = @import("icons.zig");
const look = @import("look.zig");
const panel = @import("panel.zig");
const ui = @import("ui.zig");
const wire = @import("wire.zig");
const page_zig = @import("page.zig");
const Page = page_zig.Page;
const Press = page_zig.Press;
const Context = gpuzi.Context(Page);

const drawer_key: u64 = 30 << 32;
const case_key: u64 = 31 << 32;
const message_key: u64 = 32 << 32;
const tests_max = 500;

pub fn describe(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const run = &page.data.files.client.run;
    const tests = run.all_tests();
    try builder.open(.{
        .key = drawer_key,
        .floats = true,
        .fill = p.surface,
        .clips = true,
        .shadow = .{ .y = -8, .blur = 24, .color = look.shadow.color },
        // A press here is not one on the output behind.
        .on_click = context.on_with(.press, Press{ .what = .close_menu }),
        .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 0 }, .right = .{ .points = 0 }, .top = .{ .points = 64 }, .bottom = .{ .points = 0 } },
        },
    });
    try builder.leaf(.{ .fill = p.surface1, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    const close = context.on_with(.press, Press{ .what = .tests });
    try builder.open(.{ .key = drawer_key + 1, .pointer = .pointer, .on_click = close, .style = .{ .align_items = .center, .padding = .{ .top = 7, .bottom = 2 }, .shrink = 0 } });
    try builder.leaf(.{ .fill = p.surface1, .radius = 2, .style = .{ .width = .{ .points = 42 }, .height = .{ .points = 4 } } });
    builder.close();

    var head = ui.row(10, .{ .left = 14, .right = 14, .top = 6, .bottom = 11 });
    head.shrink = 0;
    try builder.open(.{ .style = head });
    var room: [96]u8 = undefined;
    const color = if (tests.len == 0) p.overlay else panel.tone_of_tests(page);
    try ui.text(builder, panel.score(page, &room), look.words_in(.bold, 22, color));
    var middle = ui.fills;
    middle.min_height = .auto;
    middle.gap = 5;
    try builder.open(.{ .style = middle });
    try builder.leaf(.{ .text = .{ .bytes = words_of(page, &room), .style = look.cut(look.words(11, p.overlay)) } });
    try panel.add_bars(page, builder);
    builder.close();
    try builder.open(.{ .fill = p.base, .radius = 4, .border_width = 1, .border_color = look.now.surface0_dim, .style = ui.row(3, .all(3)) });
    for ([_][]const u8{ "Tests", "History" }, 0..) |label, index| {
        const is_on = page.state.has_history == (index == 1);
        try builder.open(.{
            .key = drawer_key + 2 + index,
            .radius = 4,
            .fill = if (is_on) look.now.mauve_dim else .transparent,
            .pointer = .pointer,
            .on_click = context.on_with(.press, Press{ .what = .history, .at = @intCast(index) }),
            .style = .{ .padding = ui.edges(3, 9) },
        });
        try builder.say(.{ .role = .tab, .name = label, .states = .{ .is_chosen = is_on } });
        try ui.text(builder, label, look.words(11, if (is_on) p.text else p.overlay));
        builder.close();
    }
    builder.close();
    try ui.icon_button(page, context, builder, .{ .key = drawer_key + 4, .icon = .chevron_down, .tip = "Hide tests" }, close);
    builder.close();

    var list = ui.fills;
    list.padding = .{ .left = 8, .right = 8, .bottom = 8 };
    list.gap = 3;
    try builder.open(.{ .key = drawer_key + 5, .scroll = &.{ .thumb = p.surface1 }, .style = list });
    if (page.state.has_history) try add_history(page, builder) else try add_cases(page, context, builder);
    builder.close();
    builder.close();
}

/// What the big number says, in words.
pub fn words_of(page: *const Page, room: []u8) []const u8 {
    const run = &page.data.files.client.run;
    if (run.all_tests().len == 0) return "this run has no tests";
    if (run.state.is_active()) return "running…";
    const summary = &(run.summary orelse return "not run yet").value;
    const failing = page.data.shown.failing;
    const missing = run.all_tests().len - page.data.shown.good - failing;
    if (failing == 0 and missing > 0) return std.fmt.bufPrint(room, "{d} did not run", .{missing}) catch "";
    if (failing == 0) return std.fmt.bufPrint(room, "all passing · {d:.0}ms", .{summary.durationMs}) catch "";
    return std.fmt.bufPrint(room, "{d} failing · {d:.0}ms", .{ failing, summary.durationMs }) catch "";
}

fn add_history(page: *const Page, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const run = &page.data.files.client.run;
    if (run.past_count == 0) return ui.text(builder, "no runs yet", look.words(12, p.dim));
    for (run.past[0..run.past_count]) |*one| {
        var style = ui.row(9, ui.edges(6, 6));
        style.shrink = 0;
        try builder.open(.{ .style = style });
        const color = if (one.is_good) p.green else p.red;
        try icons.add(builder, if (one.is_good) .circle_check else .circle_x, 13, color);
        var room: [80]u8 = undefined;
        try ui.text(builder, std.fmt.bufPrint(&room, "#{d}", .{one.number}) catch "", look.words(12, color));
        try ui.space(builder);
        const text = if (one.summary) |summary|
            std.fmt.bufPrint(&room, "{d}/{d} tests · {d:.1}ms", .{ summary[0], summary[0] + summary[1] + summary[2] + summary[3], one.ms })
        else
            std.fmt.bufPrint(&room, "{d:.1}ms", .{one.ms});
        try ui.text(builder, text catch "", look.words(12, look.now.p.overlay_dim));
        builder.close();
        try builder.leaf(.{ .fill = look.now.surface0_dim, .style = .{ .height = .{ .points = 1 }, .shrink = 0 } });
    }
}

fn add_cases(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
    const p = &look.now.p;
    const client = page.data.files.client;
    const run = &client.run;
    const tests = run.all_tests();
    var room: [400]u8 = undefined;
    for (tests[0..@min(tests.len, tests_max)], 0..) |*one, index| {
        const outcome = run.outcome_of(one.testId);
        const is_failing = outcome != null and outcome.?.is_failing();
        const jump = context.on_with(.press, Press{ .what = .test_case, .at = @intCast(index) });
        try builder.open(.{
            .radius = 4,
            .fill = if (is_failing) look.now.red_dim else .transparent,
            .border_width = if (is_failing) 1 else 0,
            .border_color = look.now.red_border,
            .style = .{ .shrink = 0 },
        });
        try builder.open(.{
            .key = case_key + index,
            .radius = 4,
            .hovered_fill = if (is_failing) .transparent else look.now.surface0_dim,
            .pointer = .pointer,
            .on_click = jump,
            .style = ui.row(9, ui.edges(7, 12)),
        });
        try builder.say(.{ .role = .button, .name = std.fmt.bufPrint(&room, "test {s}", .{one.name}) catch one.name });
        const sign: struct { icons.Icon, gpuzi.Color } = if (outcome) |own| switch (own.status) {
            .passed => .{ .circle_check, p.green },
            .skipped => .{ .circle_check, p.overlay },
            else => .{ .circle_x, p.red },
        } else .{ .circle_dashed, p.overlay };
        try icons.add(builder, sign[0], 14, sign[1]);
        var words = ui.fills;
        words.min_height = .auto;
        words.gap = 2;
        try builder.open(.{ .style = words });
        try builder.leaf(.{ .text = .{ .bytes = one.name, .style = look.cut(look.words(12.5, p.text)) } });
        const path = wire.path_of(one.path, page.data.files.entry());
        try builder.leaf(.{ .text = .{ .bytes = std.fmt.bufPrint(&room, "{s} · L{d}", .{ path, one.line }) catch "", .style = look.cut(look.words(10.5, p.overlay_dim)) } });
        builder.close();
        const meta = if (outcome == null or is_failing)
            std.fmt.bufPrint(&room, "L{d}", .{one.line}) catch ""
        else if (outcome.?.status != .passed)
            @tagName(outcome.?.status)
        else if (outcome.?.durationMs < 0.05) "ok" else std.fmt.bufPrint(&room, "{d:.1}ms", .{outcome.?.durationMs}) catch "";
        try ui.text(builder, meta, look.words(11, p.dim));
        builder.close();
        if (is_failing) try add_failure(context, builder, index, outcome.?, one.line);
        builder.close();
    }
    // Some of them have no place in the text, as the ones that a loop makes.
    for (run.outcomes.items) |*one| {
        if (one.value.testId != null and one.value.testId.?.len > 0) continue;
        const is_failing = one.value.is_failing();
        var style = ui.row(10, ui.edges(7, 12));
        style.shrink = 0;
        try builder.open(.{ .style = style });
        try icons.add(builder, if (is_failing) .circle_x else .circle_check, 14, if (is_failing) p.red else p.green);
        try ui.text_that_fills(builder, one.value.name, look.words(12.5, p.subtext));
        builder.close();
    }
    const own = client.run_language orelse client.active_language orelse client.language();
    const hints = own.pack().tests;
    try builder.leaf(.{ .style = .{ .shrink = 0, .padding = ui.edges(8, 10) }, .text = .{
        .bytes = if (tests.len > 0) std.fmt.bufPrint(&room, "{s} · click to jump to its line", .{hints[0]}) catch "" else hints[1],
        .style = look.wrapped(look.words(11.5, p.overlay_dim)),
    } });
}

fn add_failure(context: *const Context, builder: *gpuzi.Builder, index: usize, outcome: *const wire.Outcome, line: u32) !void {
    const p = &look.now.p;
    try builder.open(.{ .style = .{ .padding = .{ .left = 35, .right = 10, .bottom = 10 }, .gap = 5 } });
    if (outcome.message) |message| if (message.len > 0) {
        try builder.open(.{ .style = .{ .direction = .row } });
        try builder.leaf(.{ .fill = p.red, .style = .{ .width = .{ .points = 2 }, .shrink = 0 } });
        var style = ui.fills;
        style.min_height = .auto;
        style.max_height = .{ .points = 120 };
        style.padding = ui.edges(6, 9);
        try builder.open(.{ .key = message_key + index, .fill = look.now.red_dim, .scroll = &.{ .thumb = p.surface1 }, .style = style });
        const most = @min(message.len, 4_000);
        const text = if (std.unicode.utf8ValidateSlice(message[0..most])) message[0..most] else message[0 .. std.mem.findScalar(u8, message, '\n') orelse 0];
        try builder.leaf(.{ .style = .{ .shrink = 0 }, .text = .{ .bytes = text, .style = look.wrapped(look.words(11.5, p.text)) } });
        builder.close();
        builder.close();
    };
    var room: [32]u8 = undefined;
    try builder.open(.{ .style = .{ .direction = .row, .gap = 8 } });
    const key = message_key + (1 << 16) + index * 2;
    try ui.pill(builder, .{ .key = key, .label = std.fmt.bufPrint(&room, "go to L{d}", .{line}) catch "", .is_on = false, .padding = ui.edges(2, 8), .size = 11 }, context.on_with(.press, Press{ .what = .test_case, .at = @intCast(index) }));
    try ui.pill(builder, .{ .key = key + 1, .label = "run tests", .is_on = false, .padding = ui.edges(2, 8), .size = 11 }, context.on_with(.press, Press{ .what = .run }));
    builder.close();
    builder.close();
}
