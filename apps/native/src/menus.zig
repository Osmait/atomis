//! The menus at the top of the screen of a Mac. Elsewhere nobody shows them.
//!
//! An item takes its keys also while nobody answers it, and then they do nothing. So here is only what
//! the window always answers. An Edit menu would take the keys that copy and paste from the boxes, which
//! answer them by themselves.
const std = @import("std");
const gpuzi = @import("gpuzi");
const action_zig = @import("action.zig");
const Order = action_zig.Order;

pub const menus: gpuzi.AppMenus = .{ .bar = &.{
    .{ .title = "Atomis", .items = &.{
        .{ .system = .{ .title = "About Atomis", .does = .about } },
        .line,
        .of("Settings…", Order.settings),
        .line,
        .{ .system = .{ .title = "Hide Atomis", .does = .hide } },
        .{ .system = .{ .title = "Hide Others", .does = .hide_others } },
        .{ .system = .{ .title = "Show All", .does = .show_all } },
        .line,
        .{ .system = .{ .title = "Quit Atomis", .does = .quit } },
    } },
    .{ .title = "File", .items = &.{
        .of("New File", Order.new_file),
        .of("Workspaces…", Order.workspaces),
        .of("Open a Demo…", Order.demos),
        .line,
        .of("Run", Order.run),
        .of("Format File", Order.format),
        .line,
        .of("Close File", Order.close_file),
    } },
    .{ .title = "View", .items = &.{
        .of("Go to File…", Order.palette),
        .of("Search in Files…", Order.quick_text),
        .of("Commands…", Order.quick_command),
        .line,
        .of("Files", Order.tree),
        .of("Terminal", Order.terminal),
        .of("Tests", Order.tests),
        .of("Zen Mode", Order.zen),
        .line,
        .of("Larger Letters", Order.larger),
        .of("Smaller Letters", Order.smaller),
        .of("Usual Size", Order.usual_size),
    } },
    .{ .title = "Window", .items = &.{
        .{ .system = .{ .title = "Minimize", .does = .minimize } },
        .{ .system = .{ .title = "Zoom", .does = .zoom } },
        .{ .system = .{ .title = "Full Screen", .does = .full_screen } },
    } },
} };

test "the keys beside the menus have command, and no key of the system is taken" {
    if (!action_zig.is_mac) return error.SkipZigTest;
    // The ones of `.hide`, `.hide_others`, `.quit`, `.minimize` and `.full_screen`.
    inline for (.{ "super+h", "super+alt+h", "super+q", "super+m", "ctrl+super+f" }) |keys| {
        for (action_zig.shortcuts) |one| try std.testing.expect(!std.meta.eql(one.stroke, gpuzi.testing.stroke(keys)));
    }
    for (menus.bar) |menu| for (menu.items) |item| if (item == .action) {
        // gpuzi writes the first ones of the list.
        const keys = for (action_zig.shortcuts) |one| {
            if (std.meta.eql(one.action, item.action.action)) break one.stroke;
        } else {
            try std.testing.expectEqual(.demos, item.action.action.as(Order).?);
            continue;
        };
        try std.testing.expect(keys.modifiers.super and !keys.modifiers.ctrl);
        // A menu hears its keys before the window, so nothing else may have the same ones.
        for (action_zig.shortcuts) |one| if (std.meta.eql(one.stroke, keys)) {
            try std.testing.expectEqual(item.action.action, one.action);
        };
    };
}
