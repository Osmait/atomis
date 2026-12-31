//! Atomis in a window of its own: gpuzi draws it, Blinky is the editor, and `atomis-server` runs the
//! programs.
//!
//! atomis [--server PATH] [--root PATH]
const std = @import("std");
const gpuzi = @import("gpuzi");
const action_zig = @import("action.zig");
const fonts_zig = @import("fonts.zig");
const icons = @import("icons.zig");
const model_zig = @import("model.zig");
const page_zig = @import("page.zig");
const Client = @import("client.zig").Client;
const Files = @import("files.zig").Files;
const Shown = @import("shown.zig").Shown;

/// Out of the function, as a list that is made in it goes away with it.
const entities = [_]std.meta.Elem(@FieldType(gpuzi.Ui.Options, "entities")){
    .of(page_zig.Page, 1),
    .of(@import("code.zig").Code, 1),
    .of(@import("popup.zig").Popup, 1),
    .of(gpuzi.TextField, page_zig.fields_count),
    .of(gpuzi.TextArea, page_zig.areas_count),
};

pub fn options_of(fonts: *const fonts_zig.Fonts) gpuzi.Ui.Options {
    return .{
        .entities = &entities,
        // The threads only say that there is something, and one channel is enough for that.
        // The desktop opens links, and on a Mac it has the menus.
        .sources = .{ .channels = &.{16}, .desktop = .{ .name = "Atomis", .id = "atomis-gpuzi" } },
        .fonts = .{ .families = fonts.families },
        .images = icons.limits,
        // A screen of 3840x2160 full of Chinese, where each letter is a text of its own, or of numbers,
        // where each one has its colour. A frame that does not fit is not drawn at all.
        .limits = .{
            .nodes = 32_768,
            .descriptions = 32_768,
            .texts = 32_768,
            .text_parts = 32_768,
            .primitives = 65_536,
            .blocks = 12_288,
            .glyphs = 1_048_576,
            .hit_areas = 32_768,
            .keys = 1_024,
        },
        .shortcuts = @import("action.zig").shortcuts,
    };
}

const usage =
    \\usage: atomis [--server PATH] [--root PATH]
    \\
    \\  --server PATH  the program atomis-server, or ATOMIS_SERVER
    \\  --root PATH    the folder of Atomis, for the tools that its server needs, or ATOMIS_ROOT
    \\
;

const Arguments = struct { server: ?[]const u8 = null, root: ?[]const u8 = null };

fn read_arguments(list: []const [:0]const u8) error{Wrong}!Arguments {
    var arguments: Arguments = .{};
    var at: usize = 0;
    while (at < list.len) : (at += 2) {
        if (at + 1 == list.len) return error.Wrong;
        if (std.mem.eql(u8, list[at], "--server")) {
            arguments.server = list[at + 1];
        } else if (std.mem.eql(u8, list[at], "--root")) {
            arguments.root = list[at + 1];
        } else return error.Wrong;
    }
    return arguments;
}

/// What only this window knows, as its layout, is kept there.
fn state_folder(init: std.process.Init) !?[]const u8 {
    const names = init.environ_map;
    const gpa = init.arena.allocator();
    if (names.get("XDG_STATE_HOME")) |state| {
        if (std.fs.path.isAbsolute(state)) return try std.fmt.allocPrint(gpa, "{s}/atomis-gpuzi", .{state});
    }
    const home = names.get("HOME") orelse return null;
    return try std.fmt.allocPrint(gpa, "{s}/.local/state/atomis-gpuzi", .{home});
}

/// What the server reads goes with an app of a Mac: its instrumenters and its templates.
fn find_root(init: std.process.Init) !?[]const u8 {
    if (init.environ_map.get("ATOMIS_ROOT")) |path| return path;
    if (!@import("builtin").os.tag.isDarwin()) return null;
    const gpa = init.arena.allocator();
    const folder = std.process.executableDirPathAlloc(init.io, gpa) catch return null;
    const path = try std.fs.path.join(gpa, &.{ folder, "../Resources/atomis" });
    std.Io.Dir.cwd().access(init.io, path, .{}) catch return null;
    return path;
}

/// Beside this program, or in the folder of this repository where it is built.
fn find_server(init: std.process.Init) ![]const u8 {
    const gpa = init.arena.allocator();
    if (init.environ_map.get("ATOMIS_SERVER")) |path| return path;
    const folder = std.process.executableDirPathAlloc(init.io, gpa) catch return "atomis-server";
    const places = [_][]const u8{ "atomis-server", "../../../server-rs/target/release/atomis-server", "../../../server-rs/target/debug/atomis-server" };
    for (places) |place| {
        const path = try std.fs.path.join(gpa, &.{ folder, place });
        std.Io.Dir.cwd().access(init.io, path, .{ .execute = true }) catch continue;
        return path;
    }
    return "atomis-server";
}

pub fn main(init: std.process.Init) !void {
    const list = try init.minimal.args.toSlice(init.arena.allocator());
    const arguments = read_arguments(list[@min(list.len, 1)..]) catch {
        std.debug.print("{s}", .{usage});
        std.process.exit(2);
    };
    model_zig.tell_failures();
    const arena = init.arena.allocator();
    const fonts: fonts_zig.Fonts = try .init(arena, gpuzi.list_font_families(arena) catch &.{});
    var ui: gpuzi.Ui = try .init(init.gpa, options_of(&fonts));
    defer ui.deinit(init.gpa);
    icons.load(&ui);
    const client: *Client = try .create(init.gpa, init.io, init.environ_map, .{
        .server = .{ .path = arguments.server orelse try find_server(init), .root = arguments.root orelse try find_root(init) },
        .state = try state_folder(init),
    });
    defer client.destroy();
    var files: Files = try .init(init.gpa, client);
    defer files.deinit();
    var shown: Shown = .init(init.gpa);
    defer shown.deinit();
    client.inbox.end = ui.channels().open_pair(.of(0), .lines);
    const page = try page_zig.show(init.gpa, &ui, &files, &shown, &fonts);
    ui.listen(.of(0), page.on(.wake_up));
    client.start();
    var app: gpuzi.App = undefined;
    try app.init(init.gpa, .{
        .title = "Atomis",
        .app_id = "atomis-gpuzi",
        .title_bar = if (action_zig.is_mac) .app else .desktop,
        .limits = .{ .clipboard_bytes_max = model_zig.copied_bytes_max },
    }, ui.view());
    defer app.deinit();
    try app.run();
    files.send(true);
}

test {
    _ = @import("window_test.zig");
    _ = @import("editor_test.zig");
    _ = @import("around_test.zig");
    _ = @import("views.zig");
    _ = @import("menus.zig");
    _ = @import("dialogs.zig");
    _ = @import("settings.zig");
    _ = @import("window_server_test.zig");
    _ = @import("quick.zig");
    _ = @import("top_test.zig");
    _ = @import("arguments.zig");
    _ = @import("commands.zig");
    _ = @import("vim.zig");
    _ = @import("look.zig");
    _ = @import("fonts.zig");
    _ = @import("icons.zig");
    _ = @import("files.zig");
    _ = @import("server.zig");
    _ = @import("hints.zig");
}

test "the arguments" {
    const good = try read_arguments(&.{ "--root", "/a", "--server", "/b" });
    try std.testing.expectEqualStrings("/b", good.server.?);
    try std.testing.expectError(error.Wrong, read_arguments(&.{"--server"}));
    try std.testing.expectError(error.Wrong, read_arguments(&.{ "a", "b" }));
}
