//! An editor in a window: Blinky says what is in each row, and gpuzi draws it with a real font.
//!
//! blinky_window FILE...
const std = @import("std");
const gpuzi = @import("gpuzi");
const files_zig = @import("files.zig");
const model_zig = @import("model.zig");
const page_zig = @import("page.zig");
const Files = files_zig.Files;

pub const ui_options: gpuzi.Ui.Options = .{
    .entities = &.{
        .of(page_zig.Page, 1),
        .of(@import("code.zig").Code, 1),
        .of(@import("popup.zig").Popup, 1),
        .of(gpuzi.TextField, 3),
    },
    // The thread that waits for each language server only says that there is something.
    .sources = .{ .channels = &@as([files_zig.servers_max]u32, @splat(16)) },
    .fonts = .{ .families = &.{.{ .name = "JetBrains Mono" }} },
    .shortcuts = @import("action.zig").shortcuts,
};

fn kept_folder(init: std.process.Init) !?[]const u8 {
    const names = init.environ_map;
    const gpa = init.arena.allocator();
    if (names.get("XDG_STATE_HOME")) |state| {
        if (std.fs.path.isAbsolute(state)) return try std.fmt.allocPrint(gpa, "{s}/blinky", .{state});
    }
    const home = names.get("HOME") orelse return null;
    return try std.fmt.allocPrint(gpa, "{s}/.local/state/blinky", .{home});
}

/// The file `blinky/vimrc` of the settings of the person, or nothing.
fn vim_settings(init: std.process.Init) ![]const u8 {
    const gpa = init.arena.allocator();
    const home = init.environ_map.get("HOME") orelse return "";
    const folder = init.environ_map.get("XDG_CONFIG_HOME") orelse try std.fmt.allocPrint(gpa, "{s}/.config", .{home});
    const path = try std.fmt.allocPrint(gpa, "{s}/blinky/vimrc", .{folder});
    return std.Io.Dir.cwd().readFileAlloc(init.io, path, gpa, .limited(1 << 20)) catch "";
}

pub fn main(init: std.process.Init) !void {
    const arguments = try init.minimal.args.toSlice(init.arena.allocator());
    const has_vim = arguments.len > 1 and std.mem.eql(u8, arguments[1], "--vim");
    const paths = arguments[@min(arguments.len, @as(usize, if (has_vim) 2 else 1))..];
    if (paths.len == 0) {
        std.debug.print("usage: blinky_window [--vim] FILE...\n", .{});
        std.process.exit(2);
    }
    @import("model.zig").tell_failures();
    var ui: gpuzi.Ui = try .init(init.gpa, ui_options);
    defer ui.deinit(init.gpa);
    var files: Files = try .init(init.gpa, init.io, paths[0]);
    defer files.deinit();
    files.kept = try kept_folder(init);
    // The window closes without asking.
    defer _ = files.keep_unsaved();
    for (&files.ends, 0..) |*end, index| end.* = ui.channels().open_pair(.of(index), .lines);
    for (paths) |path| try files.open(path);
    files.at = 0;
    files.vim_settings = try vim_settings(init);
    if (has_vim) if (try files.flip_vim()) |line| {
        std.debug.print("line {d} of the settings of Vim is wrong\n", .{line});
    };
    const page = try page_zig.show(init.gpa, &ui, &files);
    for (0..files_zig.servers_max) |index| ui.listen(.of(index), page.on(.wake_up));
    {
        var lease = ui.lease(page).?;
        defer lease.release();
        _ = try lease.context.timers().after(lease.context.on(.look_at_disk), page_zig.look_ns);
    }
    var app: gpuzi.App = undefined;
    try app.init(init.gpa, .{
        .title = "Blinky",
        .app_id = "org.example.blinky",
        .limits = .{ .clipboard_bytes_max = model_zig.copied_bytes_max },
    }, ui.view());
    defer app.deinit();
    try app.run();
}

test {
    _ = @import("window_test.zig");
    _ = @import("monkey_test.zig");
    _ = @import("project.zig");
    _ = @import("quick.zig");
    _ = @import("arguments.zig");
    _ = @import("commands.zig");
    _ = @import("vim.zig");
}
