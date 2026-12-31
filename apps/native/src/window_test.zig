//! The window without a screen: what somebody does, and what is seen. Here there is no server: the
//! session is made by hand. `window_server_test.zig` has the ones with the real server.
const std = @import("std");
const gpuzi = @import("gpuzi");
const action_zig = @import("action.zig");
const c = @import("blinky");
const main = @import("main.zig");
const page_zig = @import("page.zig");
const code_zig = @import("code.zig");
const look = @import("look.zig");
const net = @import("net.zig");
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
        refused = 0;
        var chosen = main.options_of(&stage.fonts);
        chosen.on_refusal = &count_refusal;
        // Nothing here asks the real desktop.
        chosen.sources.is_scripted = true;
        stage.ui = try .init(gpa, chosen);
        icons.load(&stage.ui);
        stage.page = try page_zig.show(gpa, &stage.ui, &stage.files, &stage.shown, &stage.fonts);
        stage.app = try .init(gpa, .{ .size = options.size, .primitives_max = chosen.limits.primitives });
    }

    /// A session with some files, which no server knows. The first one is the entry.
    pub fn offline(stage: *Stage, language: []const u8, files: []const [2][]const u8) !void {
        return stage.offline_in(language, files, .{ .width = 1440, .height = 900 });
    }

    pub fn offline_in(stage: *Stage, language: []const u8, files: []const [2][]const u8, size: gpuzi.Size) !void {
        try stage.init(try testing.environ.createMap(gpa), .{ .size = size });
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
        // In the order of `main`.
        stage.app.deinit(gpa);
        stage.shown.deinit();
        stage.files.deinit();
        stage.client.destroy();
        stage.ui.deinit(gpa);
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

    /// Something that the server would say of a run.
    pub fn tells(stage: *Stage, event: []const u8) !void {
        const head = try wire.parse(wire.Head, gpa, event);
        defer head.deinit();
        const session = &stage.client.session.?;
        try testing.expect(try stage.client.run.hear(&head.value, event, session.version, stage.client.now()));
        stage.client.news += 1;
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

    /// Somebody chooses something in the menus of a Mac.
    pub fn chooses(stage: *Stage, order: action_zig.Order) !void {
        var moments: [4]gpuzi.testing.Moment = undefined;
        for (&moments, 0..) |*moment, index| {
            stage.time_ns += std.time.ns_per_ms;
            moment.* = .{ .time_ns = stage.time_ns };
            if (index == 1) moment.event = .{ .desktop = .{ .menu = .of(order) } };
        }
        try stage.app.run(stage.ui.view(), &moments);
    }

    /// Files that another program gives, each one with a zero at its end. `is_let_go` is false for the
    /// ones that are only over the window.
    pub fn drops(stage: *Stage, x: f32, y: f32, places: []const u8, is_let_go: bool) !void {
        var moments: [4]gpuzi.testing.Moment = undefined;
        for (&moments, 0..) |*moment, index| {
            stage.time_ns += std.time.ns_per_ms;
            moment.* = .{ .time_ns = stage.time_ns };
            if (index == 1) moment.event = .{ .drop = .{ .over = .{ .at = .{ .x = x, .y = y }, .kinds = .{ .files = true } } } };
            if (index == 2 and is_let_go) moment.event = .{ .drop = .{ .dropped = .{ .at = .{ .x = x, .y = y }, .kind = .files, .bytes = places } } };
        }
        try stage.app.run(stage.ui.view(), &moments);
        const end_ms = net.now_ms() + 5000;
        while (stage.client.arrivals.thread != null) {
            if (net.now_ms() > end_ms) return error.TooLate;
            _ = std.c.poll(undefined, 0, 1);
            try stage.hears();
        }
    }

    pub fn waits(stage: *Stage, ms: u64) !void {
        var moments: [4]gpuzi.testing.Moment = undefined;
        for (&moments, 0..) |*moment, index| {
            stage.time_ns += if (index == 1) ms * std.time.ns_per_ms else std.time.ns_per_ms;
            moment.* = .{ .time_ns = stage.time_ns };
        }
        try stage.app.run(stage.ui.view(), &moments);
    }

    /// The pointer goes to a place and stays there for a while.
    pub fn rests(stage: *Stage, x: f32, y: f32, ms: u64) !void {
        var moments: [10]gpuzi.testing.Moment = undefined;
        for (&moments, 0..) |*moment, index| {
            stage.time_ns += if (index == 5) ms * std.time.ns_per_ms else std.time.ns_per_ms;
            moment.* = .{ .time_ns = stage.time_ns };
            if (index == 1) moment.event = .{ .input = .{ .pointer_entered = .{ .x = x, .y = y } } };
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
        app.geometry.state = stage.app.geometry.state;
        // What is measured is known in the next frame.
        for (0..3) |_| _ = try app.draw(stage.ui.view());
        const image = try app.draw(stage.ui.view());
        const path = try std.fmt.allocPrint(gpa, "{s}/{s}-{d}x{d}.rgba", .{ folder, name, image.width, image.height });
        defer gpa.free(path);
        try std.Io.Dir.cwd().createDirPath(testing.io, folder);
        try std.Io.Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = image.pixels });
    }

    pub fn press(stage: *Stage, comptime usual: []const u8) !void {
        // In a box of a Mac, control goes to the start of the line with that letter.
        const is_all = action_zig.is_mac and comptime std.mem.eql(u8, usual, "ctrl+a");
        const name = if (is_all) "super+a" else usual;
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

    /// Several letters in one event, as an input method gives them.
    pub fn gives(stage: *Stage, text: []const u8) !void {
        const key: gpuzi.testing.Key = @fromBackingInt(1);
        var stroke = gpuzi.testing.stroke("a");
        stroke.symbol = .of(text[0]);
        try stage.run(&.{
            .{ .key_pressed = .{ .key = key, .stroke = stroke, .text = gpuzi.testing.KeyText.of(text).? } },
            .{ .key_released = key },
        });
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

/// Frames that did not fit, and were not drawn.
var refused: u32 = 0;

fn count_refusal(_: gpuzi.FrameRefusal) void {
    refused += 1;
}

test "a large screen full of numbers or of Chinese is drawn" {
    const samples = [_]struct { []const u8, []const u8, []const u8 }{
        .{ "js", "a.js", "[1, 22, 3, 44, 5, 66, 7, 88, 9, 10, 1, 22, 3, 44, 5, 66, 7, 88, 9, 10, 1, 22, 3, 44, 5, 66, 7, 88, 9]," },
        .{ "py", "a.py", "中文的一行有很多字中文的一行有很多字中文的一行有很多字中文的一行有很多字中文的一行有很多字" },
    };
    for (samples) |sample| {
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        for (0..200) |_| try text.print(gpa, "{0s}{0s}{0s}\n", .{sample[2]});
        var stage: Stage = undefined;
        try stage.offline_in(sample[0], &.{.{ sample[1], text.items }}, .{ .width = 2560, .height = 1440 });
        defer stage.deinit();
        try testing.expect(stage.app.shown().len > 5_000);
        try testing.expectEqual(0, refused);
    }
}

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

/// With the keys of Vim, which are the ones of Atomis.
fn with_vim(stage: *Stage, files: []const [2][]const u8) !void {
    try stage.offline("py", files);
    stage.client.preferences.now.vim = true;
    try stage.hears();
    try stage.expect_seen("NORMAL");
}

test "what is typed after : and / is seen without the bar of the state too" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{.{ "main.py", "one two\n" }});
    defer stage.deinit();
    for ([_]bool{ true, false }) |has_bar| {
        stage.client.preferences.now.chrome.statusBar = has_bar;
        try stage.hears();
        try testing.expectEqual(has_bar, stage.sees("NORMAL"));
        try stage.write("/two");
        try stage.expect_seen("two");
        try stage.press("escape");
        try testing.expect(!stage.sees("two"));
        try stage.write(":nothing");
        try stage.expect_seen("nothing");
        try stage.press("enter");
        try stage.expect_seen("E492: Not an editor command: nothing");
        // Over the text it goes with the next key, and in the bar it stays, as in Vim.
        try stage.write("l");
        try testing.expectEqual(has_bar, stage.sees("E492: Not an editor command: nothing"));
        try stage.write("qa");
        try stage.expect_seen("@a");
        try stage.write("q");
        try testing.expect(!stage.sees("@a"));
    }
}

test "nothing is written while another workspace is on its way" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one\n" }});
    defer stage.deinit();
    stage.client.opening = .{ .body = try gpa.dupe(u8, "{}"), .workspace = try gpa.dupe(u8, "w"), .is_recovery = false, .serves = false };
    stage.client.news += 1;
    try stage.hears();
    try stage.write("x");
    try expect_text(stage.model(), "one\n");
    // It did not open: the session of before goes on.
    gpa.free(stage.client.opening.?.body);
    gpa.free(stage.client.opening.?.workspace);
    stage.client.opening = null;
    stage.client.news += 1;
    try stage.hears();
    try stage.write("x");
    try expect_text(stage.model(), "xone\n");
}

test "a link of the text is for the desktop, and nothing else is" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{.{ "main.py", "one\n" }});
    defer stage.deinit();
    try stage.write(":Open https://example.org");
    try stage.press("enter");
    try testing.expectEqualStrings("", stage.client.status);
    try stage.write(":Open file:///etc/passwd");
    try stage.press("enter");
    try stage.expect_seen("Only http:// and https:// open here");
}

test "the menus of a Mac do what the keys do, also from a box" {
    if (!action_zig.is_mac) return error.SkipZigTest;
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one\n" }});
    defer stage.deinit();
    const asked = stage.app.menus.?;
    try stage.press("ctrl+k");
    for (asked.menus.bar) |menu| for (menu.items) |item| if (item == .action) {
        try testing.expect(asked.can_do(asked.context, item.action.action));
    };
    try stage.press("escape");
    try stage.chooses(.tree);
    try testing.expect(!stage.client.local.layout.treeOpen);
    try stage.chooses(.new_file);
    try testing.expect(stage.client.local.layout.treeOpen);
    try testing.expectEqual(.file, stage.ui.read(stage.page).?.data.draft.kind);
}

test "with the keys of Vim, control with n and o are still of it" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{.{ "main.py", "one\ntwo\nthree\n" }});
    defer stage.deinit();
    try stage.press("ctrl+n");
    try testing.expectEqual(1, stage.model().cursor_position().line);
    try stage.write("G");
    try stage.press("ctrl+o");
    try testing.expectEqual(1, stage.model().cursor_position().line);
    const page = stage.ui.read(stage.page).?;
    try testing.expect(page.data.draft.kind == .none and page.state.dialog == .none);
}

test "the leader goes to the tree and to the terminal, and hides them" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{ .{ "main.py", "one = 1\n" }, .{ "b.py", "b = 2\n" } });
    defer stage.deinit();
    try stage.write(" ");
    try stage.expect_seen("LEADER");
    try stage.write("e");
    try stage.expect_seen("TREE");
    try stage.write(" e");
    try testing.expect(!stage.sees("b.py"));
    try stage.expect_seen("NORMAL");
    try stage.write(" h");
    try stage.expect_seen("b.py");
    try stage.expect_seen("TREE");
    // Down is by the name, and Enter goes to its text.
    try stage.write("kj");
    try stage.write(" l");
    try stage.expect_seen("NORMAL");
    try stage.write(" l");
    try stage.expect_seen("TERMINAL");
    try stage.write(" t");
    try testing.expect(!stage.client.local.layout.termOpen);
    try stage.write(" ");
    try stage.waits(1_600);
    try testing.expect(!stage.sees("LEADER"));
    // Another key after it does nothing, and in Insert mode it is a letter.
    try stage.write(" x");
    try expect_text(stage.model(), "one = 1\n");
    try stage.write("i ");
    try expect_text(stage.model(), " one = 1\n");
}

test "a leader may be another key, and one that writes nothing" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{.{ "main.py", "one = 1\n" }});
    defer stage.deinit();
    stage.client.preferences.now.appearance.leader = .of(",");
    try stage.hears();
    try stage.write(",e");
    try stage.expect_seen("TREE");
    try stage.press("escape");
    stage.client.preferences.now.appearance.leader = .of("F5");
    try stage.hears();
    try stage.press("f5");
    try stage.expect_seen("LEADER");
    try stage.write("e");
    try stage.expect_seen("TREE");
}

test "H and L go to the tab beside, and leader o leaves only one" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{ .{ "main.py", "one = 1\n" }, .{ "b.py", "b = 2\n" }, .{ "c.py", "c = 3\n" } });
    defer stage.deinit();
    try stage.clicks("b.py");
    try stage.clicks("c.py");
    try testing.expectEqual(3, stage.files.list.items.len);
    try stage.write("H");
    try testing.expectEqualStrings("b.py", stage.files.current().path);
    try stage.write("LL");
    try testing.expectEqualStrings("main.py", stage.files.current().path);
    try stage.write(" o");
    try testing.expectEqual(1, stage.files.list.items.len);
    try testing.expectEqualStrings("main.py", stage.files.current().path);
    try expect_text(stage.model(), "one = 1\n");
}

test "pairs go around a word, a line and a selection, and change and go away" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{.{ "main.py", "  one two\n" }});
    defer stage.deinit();
    try stage.write("wgsw\"");
    try expect_text(stage.model(), "  \"one\" two\n");
    try stage.write("gsc\"(");
    try expect_text(stage.model(), "  ( one ) two\n");
    try stage.write("u");
    try expect_text(stage.model(), "  \"one\" two\n");
    try stage.write("gsd\"");
    try expect_text(stage.model(), "  one two\n");
    try stage.write("gssb");
    try expect_text(stage.model(), "  (one two)\n");
    try stage.write("ugg0wvegs]");
    try expect_text(stage.model(), "  [one] two\n");
}

test "the other keys of Atomis for Vim" {
    var stage: Stage = undefined;
    try with_vim(&stage, &.{.{ "main.py", "a = 'xaxa'\nb = 2\n" }});
    defer stage.deinit();
    try stage.write("gcc");
    try expect_text(stage.model(), "# a = 'xaxa'\nb = 2\n");
    try stage.write("gcc");
    try stage.write("Vjgc");
    try expect_text(stage.model(), "# a = 'xaxa'\n# b = 2\n");
    try stage.write("u");
    try stage.write("gg0fx");
    const vim = &stage.files.vim.?;
    try testing.expectEqual('x', vim.letter_sought(stage.model()));
    try stage.write(";");
    try testing.expectEqual('x', vim.letter_sought(stage.model()));
    try stage.write("l");
    try testing.expectEqual(0, vim.letter_sought(stage.model()));
    // Select all is of the editor in every mode.
    try stage.press("ctrl+a");
    try testing.expectEqual("a = 'xaxa'\nb = 2\n".len, stage.model().selected()[0].cursor);
    try stage.expect_seen("VISUAL");
    try stage.press("escape");
    // Without a server that formats, it still leaves Insert mode.
    try stage.write("i");
    try stage.expect_seen("INSERT");
    try stage.press("ctrl+s");
    try stage.expect_seen("NORMAL");
}

test "a value opens to its bits, and they can be flipped without the program" {
    var stage: Stage = undefined;
    try stage.offline("c", &.{.{ "main.c", "int main(void) {\n    unsigned x = 5;\n    x <<= 1;\n    return 0;\n}\n" }});
    defer stage.deinit();
    const run = &stage.client.run;
    for ([_][]const u8{
        \\{"type":"run.state","runId":"r1","state":"instrumenting"}
        ,
        \\{"type":"probe.catalog","probes":[{"probeId":"p1","insertionByte":1},{"probeId":"p2","insertionByte":2}]}
        ,
        \\{"type":"probe_value","runId":"r1","probeId":"p1","path":"main.c","name":"x","line":2,"typeName":"unsigned","preview":"5","sequence":1,"count":1,"bits":8,"sizeBytes":1,"alignBytes":1}
        ,
        \\{"type":"probe_value","runId":"r1","probeId":"p2","path":"main.c","name":"x","line":3,"typeName":"unsigned","preview":"10","sequence":2,"count":1,"bits":8,"sizeBytes":1,"alignBytes":1}
        ,
    }) |event| try stage.tells(event);
    try stage.hears();
    try testing.expectEqual(2, run.values.items.len);
    try stage.clicks("10 : unsigned");
    try stage.expect_seen("inside x");
    try stage.expect_seen("unsigned · 8 bits");
    try stage.expect_seen("0x0A");
    try stage.expect_seen("<<");
    try stage.expect_seen("+0");
    try stage.clicks("bit 0");
    try stage.expect_seen("0x0B");
    try stage.expect_seen("Restore the real value");
    try testing.expect(!stage.sees("<<"));
    try stage.clicks("Restore the real value");
    try stage.expect_seen("0x0A");
    try stage.press("escape");
    try testing.expect(!stage.sees("inside x"));
    // It closes when the text changes, as its line may be another one.
    try stage.clicks("10 : unsigned");
    try stage.expect_seen("inside x");
    try stage.write("a");
    try testing.expect(!stage.sees("inside x"));
}

test "the right button copies a value, an error or the text" {
    var stage: Stage = undefined;
    try stage.offline("c", &.{.{ "main.c", "int x = 5;\nint y;\n" }});
    defer stage.deinit();
    for ([_][]const u8{
        \\{"type":"run.state","runId":"r1","state":"instrumenting"}
        ,
        \\{"type":"probe.catalog","probes":[{"probeId":"p1","insertionByte":1}]}
        ,
        \\{"type":"probe_value","runId":"r1","probeId":"p1","path":"main.c","name":"x","line":1,"typeName":"int","preview":"5","sequence":1,"count":1}
        ,
    }) |event| try stage.tells(event);
    try stage.hears();
    try stage.clicks_with(.right, "5 : int");
    try testing.expect(!stage.sees("Paste"));
    try stage.clicks("Copy value");
    try testing.expect(!stage.sees("Copy value"));
    try stage.press("ctrl+end");
    try stage.press("ctrl+v");
    try expect_text(stage.model(), "int x = 5;\nint y;\n5 : int");
    // Over the text it is its line, and it can be pasted from there too.
    const value = stage.find("5 : int").?;
    try stage.clicks_at(.right, value.x - 40, value.y + 30);
    try stage.clicks("Copy");
    try stage.press("ctrl+home");
    try stage.press("ctrl+v");
    try expect_text(stage.model(), "int y;\nint x = 5;\nint y;\n5 : int");
    try stage.clicks_at(.right, value.x - 40, value.y + 30);
    try stage.expect_seen("Paste");
    try stage.press("escape");
    try testing.expect(!stage.sees("Paste"));
}

test "what comes after a command that shows another file is done in it, and the file has its options" {
    const Row = struct { []const u8, []const u8 };
    const rows = [_]Row{
        .{ ":e b.py | 2 | d", "b = 1\n" },
        .{ ":e b.py | s/1/5/", "b = 5\nb = 2\n" },
    };
    for (rows) |row| {
        var stage: Stage = undefined;
        try with_vim(&stage, &.{ .{ "main.py", "one = 1\n" }, .{ "b.py", "b = 1\nb = 2\n" } });
        defer stage.deinit();
        try stage.write(row[0]);
        try stage.press("enter");
        try expect_text(stage.model(), row[1]);
        try testing.expect(stage.model().vim_has_options);
        // It has the spaces of the file.
        try stage.write("gg>>");
        const found = try stage.model().whole_text(gpa);
        defer gpa.free(found);
        try testing.expect(std.mem.startsWith(u8, found, "    b"));
    }
    var stage: Stage = undefined;
    try with_vim(&stage, &.{ .{ "main.py", ":e c.py\nx\n" }, .{ "c.py", "c = 1\n" } });
    defer stage.deinit();
    // The macro goes to another file, which nobody has seen.
    try stage.write("\"a2yy@a");
    try expect_text(stage.model(), " = 1\n");
    try testing.expect(stage.model().vim_has_options);
}

test "shift with Enter is a new line, and the keys that delete a word or up to the start" {
    var stage: Stage = undefined;
    try stage.offline("py", &.{.{ "main.py", "one two three\n" }});
    defer stage.deinit();
    try stage.press("ctrl+delete");
    try expect_text(stage.model(), " two three\n");
    try stage.press("shift+enter");
    try expect_text(stage.model(), "\n two three\n");
}
