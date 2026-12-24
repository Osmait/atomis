//! The window without a screen: what somebody does, and what is seen. Here there is no server: the
//! session is made by hand. `window_server_test.zig` has the ones with the real server.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const main = @import("main.zig");
const page_zig = @import("page.zig");
const code_zig = @import("code.zig");
const look = @import("look.zig");
const wire = @import("wire.zig");
const icons = @import("icons.zig");
const Client = @import("client.zig").Client;
const Files = @import("files.zig").Files;
const Fonts = @import("fonts.zig").Fonts;
const Model = @import("model.zig").Model;
const Session = @import("session.zig").Session;
const Shown = @import("shown.zig").Shown;
const testing = std.testing;
const gpa = testing.allocator;
const Input = gpuzi.testing.Input;

pub fn expect_text(model: *const Model, expected: []const u8) !void {
    const found = try model.whole_text(gpa);
    defer gpa.free(found);
    try testing.expectEqualStrings(expected, found);
}

/// Somebody in front of the window.
pub const Stage = struct {
    names: std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    fonts: Fonts,
    client: *Client,
    files: Files,
    shown: Shown,
    ui: gpuzi.Ui,
    page: gpuzi.Entity(page_zig.Page),
    app: gpuzi.testing.HeadlessApp,
    app_size: gpuzi.Size,
    time_ns: u64,

    pub const Options = struct { path: []const u8 = "none", state: ?[]const u8 = null, size: gpuzi.Size = .{ .width = 1440, .height = 900 } };

    /// The names are of the stage from here on.
    pub fn init(stage: *Stage, names: std.process.Environ.Map, options: Options) !void {
        stage.names = names;
        stage.time_ns = 1;
        stage.app_size = options.size;
        stage.arena = .init(gpa);
        stage.fonts = try .init(stage.arena.allocator(), &.{"JetBrains Mono"});
        stage.client = try .create(gpa, testing.io, &stage.names, .{ .server = .{ .path = options.path }, .state = options.state });
        stage.files = try .init(gpa, stage.client);
        stage.shown = .init(gpa);
        stage.ui = try .init(gpa, main.options_of(&stage.fonts));
        icons.load(&stage.ui);
        stage.page = try page_zig.show(gpa, &stage.ui, &stage.files, &stage.shown, &stage.fonts);
        stage.app = try .init(gpa, .{ .size = options.size });
    }

    /// A session with some files, which no server knows. The first one is the entry.
    pub fn offline(stage: *Stage, language: []const u8, files: []const [2][]const u8) !void {
        try stage.init(try testing.environ.createMap(gpa), .{});
        const Made = struct { sessionId: []const u8, authToken: []const u8, language: []const u8, files: []const wire.File };
        const list = try stage.arena.allocator().alloc(wire.File, files.len);
        for (files, list) |file, *own| own.* = .{ .path = file[0], .source = file[1], .uri = try std.fmt.allocPrint(stage.arena.allocator(), "file:///session/src/{s}", .{file[0]}) };
        const text = try wire.write(gpa, Made{ .sessionId = "s", .authToken = "t", .language = language, .files = list });
        defer gpa.free(text);
        stage.client.session = try Session.init(gpa, try wire.parse(wire.Session, gpa, text));
        stage.client.phase = .ready;
        stage.client.sessions += 1;
        // The tests that want the keys of Vim ask for them.
        stage.client.preferences.now.vim = false;
        try stage.hears();
        try stage.run(&.{});
    }

    pub fn deinit(stage: *Stage) void {
        stage.app.deinit(gpa);
        stage.ui.deinit(gpa);
        stage.shown.deinit();
        stage.files.deinit();
        stage.client.destroy();
        stage.arena.deinit();
        stage.names.deinit();
    }

    pub fn model(stage: *Stage) *Model {
        return &stage.files.current().model;
    }

    /// What the page does when a thread wakes the window.
    pub fn hears(stage: *Stage) !void {
        {
            var lease = stage.ui.lease(stage.page).?;
            defer lease.release();
            _ = try lease.context.timers().after(lease.context.on(.hear), 1);
        }
        try stage.waits(1);
    }

    /// Each run is a window of its own, which has the focus only after `focus_gained`. In one of the
    /// empty moments after each input it draws what changed.
    pub fn run(stage: *Stage, inputs: []const Input) !void {
        var moments: [128]gpuzi.testing.Moment = undefined;
        var count: u32 = 0;
        for (0..inputs.len + 1) |index| {
            const input = if (index == 0) .focus_gained else inputs[index - 1];
            for (0..6) |later| {
                stage.time_ns += std.time.ns_per_ms;
                moments[count] = .{ .time_ns = stage.time_ns };
                if (later == 1) moments[count].event = .{ .input = input };
                count += 1;
            }
        }
        try stage.app.run(stage.ui.view(), moments[0..count]);
    }

    pub fn waits(stage: *Stage, ms: u64) !void {
        var moments: [4]gpuzi.testing.Moment = undefined;
        for (&moments, 0..) |*moment, index| {
            stage.time_ns += if (index == 1) ms * std.time.ns_per_ms else std.time.ns_per_ms;
            moment.* = .{ .time_ns = stage.time_ns };
        }
        try stage.app.run(stage.ui.view(), &moments);
    }

    /// Keeps what is on the screen as a file of pixels, if the environment has a folder for them. A real
    /// graphics card draws it, so only the step `pictures` asks for it.
    pub fn picture(stage: *Stage, name: []const u8) !void {
        const folder = stage.names.get("ATOMIS_PICTURES") orelse return;
        const app = try gpa.create(gpuzi.ImageApp);
        defer gpa.destroy(app);
        try app.init(gpa, .{ .size = stage.app_size }, stage.ui.view());
        defer app.deinit(gpa);
        // What is measured is known in the next frame.
        for (0..3) |_| _ = try app.draw(stage.ui.view());
        const image = try app.draw(stage.ui.view());
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}x{d}.rgba", .{ folder, name, image.width, image.height });
        defer gpa.free(path);
        try std.Io.Dir.cwd().createDirPath(testing.io, folder);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = image.pixels });
    }

    pub fn press(stage: *Stage, comptime name: []const u8) !void {
        const key: gpuzi.testing.Key = @fromBackingInt(1);
        const stroke = gpuzi.testing.stroke(name);
        try stage.run(&.{
            .{ .modifiers_changed = stroke.modifiers },
            .{ .key_pressed = .{ .key = key, .stroke = stroke } },
            .{ .key_released = key },
            .{ .modifiers_changed = .{} },
        });
    }

    /// Each letter with a key of its own, as somebody writes.
    pub fn write(stage: *Stage, text: []const u8) !void {
        const key: gpuzi.testing.Key = @fromBackingInt(1);
        for (0..text.len) |at| {
            var stroke = gpuzi.testing.stroke("a");
            stroke.symbol = .of(text[at]);
            try stage.run(&.{
                .{ .key_pressed = .{ .key = key, .stroke = stroke, .text = gpuzi.testing.KeyText.of(text[at..][0..1]).? } },
                .{ .key_released = key },
            });
        }
    }

    pub fn clicks(stage: *Stage, name: []const u8) !void {
        try stage.clicks_with(.left, name);
    }

    pub fn clicks_with(stage: *Stage, button: gpuzi.testing.MouseButton, name: []const u8) !void {
        const place = stage.find(name) orelse {
            std.debug.print("nothing says \"{s}\"\n", .{name});
            stage.tell_seen();
            return error.NotSeen;
        };
        try stage.clicks_at(button, place.x + place.width / 2, place.y + place.height / 2);
    }

    pub fn clicks_at(stage: *Stage, button: gpuzi.testing.MouseButton, x: f32, y: f32) !void {
        try stage.run(&.{ .{ .pointer_entered = .{ .x = x, .y = y } }, .{ .button_pressed = button }, .{ .button_released = button } });
    }

    pub fn sees(stage: *Stage, name: []const u8) bool {
        return stage.find(name) != null;
    }

    pub fn expect_seen(stage: *Stage, name: []const u8) !void {
        if (stage.sees(name)) return;
        std.debug.print("nothing says \"{s}\"\n", .{name});
        stage.tell_seen();
        return error.NotSeen;
    }

    const things_max = 4096;

    /// Goes through the window as a screen reader does. With the name of a thing, where it is.
    pub fn find(stage: *Stage, name: []const u8) ?gpuzi.Rect {
        return stage.walk(name);
    }

    pub fn tell_seen(stage: *Stage) void {
        _ = stage.walk(null);
    }

    fn walk(stage: *Stage, name: ?[]const u8) ?gpuzi.Rect {
        const reading = stage.ui.reading(.main) orelse return null;
        const waiting = gpa.alloc(@TypeOf(reading.window()), things_max) catch return null;
        defer gpa.free(waiting);
        waiting[0] = reading.window();
        var count: u32 = 1;
        while (count > 0) {
            count -= 1;
            const thing = waiting[count];
            var room: [4096]u8 = undefined;
            const said = reading.name(thing, &room);
            if (name) |wanted| {
                if (std.mem.eql(u8, said, wanted)) return reading.bounds(thing);
            } else if (said.len > 0) std.debug.print("  [{s}]\n", .{said});
            var inside = reading.children(thing);
            while (inside.next()) |child| {
                if (count == things_max) break;
                waiting[count] = child;
                count += 1;
            }
        }
        return null;
    }
};

test "a session is seen: its files, its text and its state" {
    var stage: Stage = undefined;
    try stage.offline("rust", &.{ .{ "main.rs", "fn main() {}\n" }, .{ "lib/util.rs", "pub fn one() {}\n" } });
    defer stage.deinit();
    for ([_][]const u8{ "main.rs", "lib", "lib/util.rs", "tab main.rs", "src/main.rs", "Scratch session", "EDIT", "1:1", "Run", "Output will show up here." }) |name| try stage.expect_seen(name);
    try stage.write("// ");
    try expect_text(stage.model(), "// fn main() {}\n");
    // What is written is of the session at once.
    try testing.expectEqualStrings("// fn main() {}\n", stage.client.session.?.find("main.rs").?.source);
    try stage.expect_seen("1:4");
}

test "a file of the tree opens in a tab, and the last one that closes is the entry" {
    var stage: Stage = undefined;
    try stage.offline("rust", &.{ .{ "main.rs", "fn main() {}\n" }, .{ "lib/util.rs", "pub fn one() {}\n" } });
    defer stage.deinit();
    try stage.clicks("lib/util.rs");
    try stage.expect_seen("tab lib/util.rs");
    try expect_text(stage.model(), "pub fn one() {}\n");
    try stage.clicks("close lib/util.rs");
    try testing.expect(!stage.sees("tab lib/util.rs"));
    try stage.clicks("close main.rs");
    try stage.expect_seen("tab main.rs");
    // A folder hides its files.
    try stage.clicks("lib");
    try testing.expect(!stage.sees("lib/util.rs"));
}
