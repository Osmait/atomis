//! The top of the window as it is on a Mac: nothing goes under the three buttons, whatever is in the
//! corner, and what is free there moves the window.
const std = @import("std");
const testing = std.testing;
const gpuzi = @import("gpuzi");
const Stage = @import("window_test.zig").Stage;
const top = @import("top.zig");

/// What a Mac says of a window with the buttons at `top.buttons_at`.
const room: gpuzi.Size = .{ .width = 90, .height = top.line_height };
const on_mac: gpuzi.WindowState = .{ .has_title_bar = false, .system_buttons = room };

fn start(stage: *Stage, width: u32, state: gpuzi.WindowState) !void {
    try stage.offline_in("py", &.{ .{ "main.py", "a = 1\n" }, .{ "b.py", "b = 1\n" } }, .{ .width = width, .height = 700 });
    stage.app.geometry.state = state;
    try stage.run(&.{});
}

/// Nothing that is pressed or read is under the three buttons.
fn expect_free(stage: *Stage) !void {
    const reading = stage.ui.reading(.main).?;
    var things = reading.things();
    var count: u32 = 0;
    while (things.next()) |thing| {
        const role = reading.access(thing).role;
        if (role != .button and role != .label and role != .tab) continue;
        const box = reading.bounds(thing);
        if (box.width == 0 or box.height == 0) continue;
        count += 1;
        if (box.x >= room.width or box.y >= room.height) continue;
        var name: [256]u8 = undefined;
        std.debug.print("under the buttons: \"{s}\" at {d}, {d}\n", .{ reading.name(thing, &name), box.x, box.y });
        return error.Covered;
    }
    try testing.expect(count >= 3);
}

/// Pulls the window from this point, and says whether it moves.
fn moves(stage: *Stage, x: f32, y: f32) !bool {
    try stage.run(&.{ .{ .pointer_entered = .{ .x = x, .y = y } }, .{ .button_pressed = .left }, .{ .pointer_moved = .{ .x = x + 30, .y = y + 30 } } });
    const does = for (stage.app.commands[0..stage.app.command_count]) |asked| {
        if (asked.what == .move) break true;
    } else false;
    try stage.run(&.{.{ .button_released = .left }});
    return does;
}

test "the top on a Mac: the buttons are in the side bar, and in the line of the tabs without it" {
    var stage: Stage = undefined;
    try start(&stage, 1200, on_mac);
    defer stage.deinit();
    try expect_free(&stage);
    // The button that hides the side bar is in the same line, at its other end.
    const hide = stage.find(hide_name).?;
    try testing.expect(hide.x > 150 and hide.x + hide.width < 236);
    try testing.expectEqual(top.line_height / 2, hide.y + hide.height / 2);
    // The line of the tabs is as high, and begins where it did.
    const tab = stage.find("tab main.py").?;
    try testing.expectEqual(top.line_height / 2, tab.y + tab.height / 2);
    try testing.expect(try moves(&stage, 120, 8));
    try testing.expect(try moves(&stage, 700, 8));
    try testing.expect(!try moves(&stage, hide.x + 4, hide.y + 4));
    if (stage.find(hide_name) == null) try stage.press("ctrl+b");
    try stage.press("ctrl+b");
    try testing.expect(!stage.sees(hide_name));
    try expect_free(&stage);
    const show = stage.find(show_name).?;
    try testing.expectEqual(room.width, @as(u32, @intFromFloat(show.x)));
    try testing.expect(try moves(&stage, 700, 8));
    try stage.clicks(show_name);
    try testing.expect(stage.sees(hide_name));
}

test "the top on a Mac: the buttons have a line of their own when nothing else is there" {
    var stage: Stage = undefined;
    try start(&stage, 1200, on_mac);
    defer stage.deinit();
    const layout = &stage.client.local.layout;
    const chrome = &stage.client.preferences.now.chrome;
    for (0..4) |case| {
        layout.zen = case == 0;
        chrome.toolbar = case != 1;
        layout.termOpen = case == 2;
        layout.termMax = case == 2;
        layout.treeOpen = case == 3;
        if (case == 3) chrome.toolbar = false;
        try stage.hears();
        try stage.run(&.{});
        try expect_free(&stage);
        try testing.expect(try moves(&stage, 100, 8));
    }
}

test "the top on a Mac: a narrow window has the tabs beside the buttons, also with the side bar chosen" {
    var stage: Stage = undefined;
    try start(&stage, 420, on_mac);
    defer stage.deinit();
    try testing.expect(!stage.sees(hide_name));
    try expect_free(&stage);
}

test "pictures of the top on a Mac, without its buttons" {
    if (!std.mem.eql(u8, testing.environ.getPosix("ATOMIS_TEST_GROUP") orelse "", "window_pictures")) return error.SkipZigTest;
    var stage: Stage = undefined;
    try start(&stage, 1200, on_mac);
    defer stage.deinit();
    try stage.picture("top");
    try stage.press("ctrl+t");
    try stage.picture("top-panel");
    try stage.press("ctrl+b");
    try stage.picture("top-tabs");
    stage.client.local.layout.zen = true;
    try stage.hears();
    try stage.picture("top-zen");
}

test "the top where the system draws its strip, and in full screen: nothing is left free" {
    for ([_]gpuzi.WindowState{ .{}, .{ .has_title_bar = false }, .{ .has_title_bar = false, .is_full_screen = true } }) |state| {
        var stage: Stage = undefined;
        try start(&stage, 1200, state);
        defer stage.deinit();
        if (stage.sees(hide_name)) try testing.expect(state.is_full_screen);
        try stage.press("ctrl+b");
        try testing.expectEqual(10, stage.find(show_name).?.x);
    }
}

const hide_name = @import("action.zig").shown("Hide tree (Ctrl+B)");
const show_name = @import("action.zig").shown("Show tree (Ctrl+B)");
