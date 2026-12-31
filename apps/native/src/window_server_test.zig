//! The whole window with the real server of Atomis, without a screen.
const std = @import("std");
const gpuzi = @import("gpuzi");
const action_zig = @import("action.zig");
const c = @import("blinky");
const places = @import("test_places.zig");
const client_zig = @import("client.zig");
const window = @import("window_test.zig");
const Client = client_zig.Client;
const testing = std.testing;
const gpa = testing.allocator;

const Stage = struct {
    own: window.Stage,

    fn init(stage: *Stage, name: []const u8) !void {
        return stage.init_sized(name, .{ .width = 1440, .height = 900 });
    }

    fn init_sized(stage: *Stage, name: []const u8, size: gpuzi.Size) !void {
        const names = try places.environment(name);
        try stage.own.init(names, .{ .path = places.server, .state = names.get("ATOMIS_GPUZI_STATE").?, .size = size });
        stage.own.client.start();
    }

    fn deinit(stage: *Stage) void {
        stage.own.deinit();
    }

    /// Until something is seen, or a failure that shows what is seen.
    fn wait_for(stage: *Stage, name: []const u8) !void {
        const client = stage.own.client;
        const end = client.now() + 20_000;
        while (!stage.own.sees(name)) {
            if (client.now() > end) return stage.own.expect_seen(name);
            _ = std.c.poll(undefined, 0, 10);
            try stage.own.hears();
        }
    }

    fn seed(stage: *Stage, what: *const client_zig.Seed) !void {
        try stage.wait(is_open);
        const sessions = stage.own.client.sessions;
        stage.own.client.open_seed(what);
        const end = stage.own.client.now() + 20_000;
        while (stage.own.client.sessions == sessions) {
            if (stage.own.client.now() > end) return error.TooLate;
            try stage.step();
        }
        try stage.wait(is_open);
    }

    fn step(stage: *Stage) !void {
        _ = std.c.poll(undefined, 0, 10);
        try stage.own.hears();
    }

    fn wait(stage: *Stage, is_true: *const fn (*Client) bool) !void {
        const client = stage.own.client;
        const end = client.now() + 20_000;
        while (!is_true(client)) {
            if (client.now() > end) {
                std.debug.print("phase {t}, connection {t}, run {t}, status: {s}\n", .{ client.phase, client.connection, client.run.state, client.status });
                stage.own.tell_seen();
                return error.TooLate;
            }
            try stage.step();
        }
    }
};

fn is_open(client: *Client) bool {
    return client.connection == .open;
}
fn is_finished(client: *Client) bool {
    return client.run.finished != null and !client.run.state.is_active() and client.run.version == client.session.?.version;
}

test "a file runs, and its output, its values and its error are seen" {
    try places.takes("window_run");
    var stage: Stage = undefined;
    try stage.init("window-run");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .py, .files = &.{.{ .path = "main.py", .source = "total = 40\ntotal += 2\nprint('sum', total)\n" }} });
    try stage.wait_for("sum 42");
    try stage.wait(is_finished);
    try own.expect_seen("$ python3 main.py");
    try own.expect_seen("ready");
    try own.expect_seen("sum 42");
    // Beside its line is the value.
    try own.expect_seen("40 : int");
    // What is typed runs by itself. The window starts in the keys of Vim.
    try own.expect_seen("NORMAL");
    try own.write("Goprint(1/0)");
    try own.press("escape");
    try stage.wait_for("error");
    // `:w` and `ZZ` run it again.
    for ([_][]const u8{ ":w", "ZZ" }) |keys| {
        const before = own.client.run.version;
        const id = try gpa.dupe(u8, own.client.run.id.items);
        defer gpa.free(id);
        try own.write(keys);
        if (keys[0] == ':') try own.press("enter");
        const last = own.client.now() + 20_000;
        while (std.mem.eql(u8, id, own.client.run.id.items) or !is_finished(own.client)) {
            if (own.client.now() > last) return error.TooLate;
            try stage.step();
        }
        try testing.expect(own.client.run.version >= before);
    }
    try own.press("ctrl+j");
    try testing.expect(!own.sees("Show tests"));
    try own.press("ctrl+j");
    try own.expect_seen("Show tests");
}

test "somebody types for the program, and the drawer has its tests" {
    try places.takes("window_reads");
    var stage: Stage = undefined;
    try stage.init("window-reads");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .py, .input = "from the text\n", .files = &.{
        .{ .path = "main.py", .source = "name = input()\nprint('hello', name)\nprint(len(input()))\n" },
        .{ .path = "test_main.py", .source = "def test_good():\n    assert True\n\ndef test_bad():\n    assert 1 == 2\n" },
    } });
    // Auto Run reads the text, and the tests that fail open the drawer.
    try stage.wait_for("hello from the text");
    try own.expect_seen("stdin · 1 line");
    try stage.wait(is_finished);
    try stage.wait_for("test test_bad");
    try own.expect_seen("1/2");
    try own.clicks("History");
    try stage.wait_for("#1");
    try own.clicks("Tests");
    try own.clicks("test test_bad");
    try own.expect_seen("tab test_main.py");
    try own.press("ctrl+t");
    try testing.expect(!own.sees("test test_bad"));
    try own.clicks("stdin · 1 line");
    try own.clicks("Typed in the terminal");
    try own.clicks("Run");
    // It takes the focus by itself.
    try stage.wait_for("Input for the running program");
    try own.write("me");
    try own.press("enter");
    try stage.wait_for("hello me");
    try own.write("four");
    try own.press("ctrl+d");
    try stage.wait_for("4");
    try stage.wait(is_finished);
    try testing.expect(!own.sees("Input for the running program"));
}

test "a program that serves is called from its routes" {
    try places.takes("window_serves");
    var stage: Stage = undefined;
    try stage.init("window-serves");
    defer stage.deinit();
    const own = &stage.own;
    try stage.wait(is_open);
    try own.press("ctrl+shift+p");
    try own.write("demo");
    try own.press("enter");
    try own.expect_seen("Demos");
    try own.write("rest python");
    try own.press("enter");
    try stage.wait_for("Run as a server");
    try stage.wait(Client.is_serving);
    try stage.wait_for("GET /todos");
    try own.clicks("GET /todos");
    const end = own.client.now() + 20_000;
    // It is running before it listens.
    while (true) {
        try own.clicks("Send");
        while (own.client.http.going != null) try stage.step();
        if (own.client.http.past.items[0].status != null) break;
        if (own.client.now() > end) return error.TooLate;
    }
    try stage.step();
    try own.expect_seen("200 OK");
    try own.expect_seen("application/json");
    try own.clicks("Run as a server");
    try stage.wait_for("off");
}

/// The server confirmed all, and refused nothing.
fn is_kept(client: *Client) bool {
    return client.session.?.pending.items.len == 0;
}

test "a workspace is made, gets another name, and goes away" {
    try places.takes("window_workspaces");
    var stage: Stage = undefined;
    try stage.init("window-workspaces");
    defer stage.deinit();
    const own = &stage.own;
    try stage.wait(is_open);
    try own.clicks("Scratch session");
    try own.expect_seen("Workspaces");
    try own.write("first");
    try own.press("enter");
    try stage.wait(is_in_workspace);
    // It opens the one that it makes.
    try stage.wait_for("first");
    try testing.expect(!own.sees("Workspaces"));
    // The server takes a folder file by file.
    const session = &own.client.session.?;
    for ([_][]const u8{ "lib/a.py", "lib/deep/b.py", "lib/deep/c.py" }) |path| try session.create(path, "one = 1\n");
    own.client.flush();
    try stage.wait_for("lib/deep/c.py");
    try stage.wait(is_kept);
    try own.clicks_with(.right, "lib");
    try own.clicks("Rename");
    try own.press("primary+a");
    try own.write("core/one");
    try own.press("enter");
    try stage.wait(is_kept);
    try testing.expectEqual(4, session.files.items.len);
    try testing.expectEqualStrings("one = 1\n", session.find("core/one/deep/c.py").?.source);
    try own.clicks_with(.right, "core/one/deep");
    try own.clicks("Delete");
    try own.clicks("Delete folder");
    try stage.wait(is_kept);
    try testing.expectEqual(2, session.files.items.len);
    try testing.expect(session.find("core/one/a.py") != null);
    // What "Show in Finder" gives is really there.
    for ([_][]const u8{ "core/one/a.py", "core", "" }) |path| {
        const place = (try own.files.disk_path(gpa, path)).?;
        defer gpa.free(place);
        const kind = (try std.Io.Dir.cwd().statFile(testing.io, place, .{})).kind;
        try testing.expectEqual(if (std.mem.endsWith(u8, path, ".py")) std.Io.File.Kind.file else .directory, kind);
        if (path.len == 0) try testing.expect(std.mem.endsWith(u8, place, "/src"));
    }
    try own.clicks("first");
    try stage.wait_for("Rename first");
    try own.clicks("Rename first");
    try own.press("ctrl+a");
    try own.write("second");
    try own.press("enter");
    try stage.wait_for("Open second");
    try own.clicks("Delete second");
    try own.expect_seen("Delete “second”?");
    try own.clicks("Delete workspace");
    try stage.wait(is_in_scratch);
    try stage.wait_for("Scratch session");
}

/// Waits longer than for anything else: a language server reads its whole library first.
fn wait_server(stage: *Stage, is_good: *const fn (*Stage) bool) !void {
    const end = stage.own.client.now() + 25_000;
    while (!is_good(stage)) {
        if (stage.own.client.now() > end) {
            const text = try stage.own.model().whole_text(gpa);
            defer gpa.free(text);
            std.debug.print("{s}\n", .{text});
            for (help_of(stage).problems.items) |*one| std.debug.print("problem: {s}\n", .{one.message});
            stage.own.tell_seen();
            return error.TooLate;
        }
        try stage.step();
    }
}

fn help_of(stage: *Stage) *const @import("help.zig").Help {
    return &stage.own.model().help;
}
fn has_server(stage: *Stage) bool {
    const server = help_of(stage).server orelse return false;
    return server.link.is_ready;
}
fn has_hints(stage: *Stage) bool {
    return help_of(stage).hints.marks.items.len > 0;
}
fn has_problems(stage: *Stage) bool {
    return help_of(stage).problems.items.len > 0;
}
fn has_no_problems(stage: *Stage) bool {
    return !has_problems(stage);
}
fn is_told(stage: *Stage) bool {
    return help_of(stage).words.items.len > 0 and help_of(stage).is_telling;
}
fn has_proposals(stage: *Stage) bool {
    return help_of(stage).is_open();
}
fn has_rows(stage: *Stage) bool {
    var page = stage.own.ui.lease(stage.own.page).?;
    defer page.release();
    const quick = &page.value.data.quick;
    return quick.is_open and !quick.is_waiting and quick.rows.items.len > 0;
}

fn has_text(stage: *Stage, words: []const u8) !bool {
    const text = try stage.own.model().whole_text(gpa);
    defer gpa.free(text);
    return std.mem.find(u8, text, words) != null;
}

/// The text changes when the server answers.
fn wait_text(stage: *Stage, words: []const u8) !void {
    const end = stage.own.client.now() + 20_000;
    while (!try has_text(stage, words)) {
        if (stage.own.client.now() > end) {
            const text = try stage.own.model().whole_text(gpa);
            defer gpa.free(text);
            std.debug.print("no \"{s}\" in:\n{s}\n", .{ words, text });
            stage.own.tell_seen();
            return error.TooLate;
        }
        try stage.step();
    }
}

fn line_now(stage: *Stage) u64 {
    return stage.own.model().cursor_position().line + 1;
}

test "clangd: what a name is, where it is, its other names, proposals, hints, fixes and format" {
    try places.takes("window_clangd");
    var stage: Stage = undefined;
    try stage.init("window-clangd");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .c, .files = &.{.{ .path = "main.c", .source =
        \\#include <stdio.h>
        \\static int add(int first, int second) { return first + second; }
        \\int main(void) {
        \\    int total = add(1, 2);
        \\    printf("%d\n", total);
        \\    return 0;
        \\}
        \\
    }} });
    try wait_server(&stage, has_server);
    try wait_server(&stage, has_hints);
    try own.write("4Gf=wK");
    try wait_server(&stage, is_told);
    try testing.expect(std.mem.find(u8, help_of(&stage).words.items, "add") != null);
    try own.press("escape");
    try own.write("gd");
    while (line_now(&stage) != 2) try stage.step();
    try own.write("gr");
    try wait_server(&stage, has_rows);
    try own.press("escape");
    try own.press("f2");
    try own.press("ctrl+a");
    try own.write("plus");
    try own.press("enter");
    try wait_text(&stage, "= plus(1, 2)");
    try testing.expect(try has_text(&stage, "int plus(int first"));
    // One step takes all of it back.
    try own.write("u");
    try testing.expect(try has_text(&stage, "= add(1, 2)"));
    try own.write("5Goputch");
    try own.press("ctrl+space");
    try wait_server(&stage, has_proposals);
    try own.press("enter");
    try wait_text(&stage, "putchar");
    try own.press("escape");
    // The proposal is one step, and what was written before it another.
    try own.write("uu");
    try testing.expect(!try has_text(&stage, "putch"));
    // An error is seen, and it has a way out.
    try own.write("5G$F,wx");
    try wait_text(&stage, ", otal);");
    try wait_server(&stage, has_problems);
    try own.press("alt+enter");
    try wait_server(&stage, has_rows);
    try own.press("enter");
    try wait_text(&stage, ", total);");
    try wait_server(&stage, has_no_problems);
    try own.write("4Gcc  int   total=add( 1,2 );");
    try own.press("ctrl+s");
    try own.expect_seen("NORMAL");
    try wait_text(&stage, "int total = add(1, 2);");
    // It is one step, and `=` does the same with what is selected.
    try own.write("u");
    try testing.expect(try has_text(&stage, "  int   total=add( 1,2 );"));
    try own.write("4GV=");
    try own.expect_seen("NORMAL");
    try wait_text(&stage, "int total = add(1, 2);");
}

test "clangd: a file with another name keeps its undo, and the server follows it" {
    try places.takes("window_clangd");
    var stage: Stage = undefined;
    try stage.init("window-clangd-name");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .c, .files = &.{
        .{ .path = "main.c", .source = "int main(void) { return 0; }\n" },
        .{ .path = "part.c", .source = "int part(void) { return 0; }\n" },
    } });
    try own.clicks("part.c");
    try wait_server(&stage, has_server);
    try own.write("x");
    try wait_server(&stage, has_problems);
    try own.clicks("Tree actions");
    try own.clicks("Rename file");
    try own.press("ctrl+a");
    try own.write("piece.c");
    try own.press("enter");
    try own.expect_seen("tab piece.c");
    try testing.expect(!has_problems(&stage));
    try wait_server(&stage, has_server);
    // The server says them again, of the new name.
    try wait_server(&stage, has_problems);
    try own.write("u");
    try testing.expect(try has_text(&stage, "int part(void)"));
    try wait_server(&stage, has_no_problems);
}

fn has_arguments(stage: *Stage) bool {
    return help_of(stage).arguments.state().count > 0;
}

test "clangd: F12 and ctrl with a press, the arguments of a call, and a proposal with stops" {
    try places.takes("window_clangd");
    var stage: Stage = undefined;
    try stage.init("window-clangd-more");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .c, .files = &.{.{ .path = "main.c", .source =
        \\static int add(int first, int second) { return first + second; }
        \\
        \\int main(void) {
        \\    return add(1, 2);
        \\}
        \\
    }} });
    try wait_server(&stage, has_server);
    try own.write("4Gfa");
    try own.press("f12");
    while (line_now(&stage) != 1) try stage.step();
    // The first letter of `add` in the fourth line.
    const model = own.model();
    const x = 238 + model.gutter() + 11.5 * model.letter;
    const y = 39 + @import("code.zig").top_space + 3.5 * @as(f32, @floatFromInt(@import("look.zig").now.row));
    try own.run(&.{ .{ .modifiers_changed = if (action_zig.is_mac) .{ .super = true } else .{ .ctrl = true } }, .{ .pointer_entered = .{ .x = x, .y = y } }, .{ .button_pressed = .left }, .{ .button_released = .left }, .{ .modifiers_changed = .{} } });
    try testing.expectEqual(1, model.selected().len);
    const end = own.client.now() + 20_000;
    while (line_now(&stage) != 1) {
        if (own.client.now() > end) return error.TooLate;
        try stage.step();
    }
    try own.write("4GOadd(");
    try wait_server(&stage, has_arguments);
    try own.press("escape");
    try own.press("escape");
    try testing.expect(!has_arguments(&stage));
    try own.write("ccad");
    try own.press("ctrl+space");
    try wait_server(&stage, has_proposals);
    try own.press("enter");
    try wait_text(&stage, "add(int first, int second)\n    return");
    // The first stop is selected: what is written takes its place, and Tab goes to the next one.
    try own.write("7");
    try own.press("tab");
    try own.write("8");
    try wait_text(&stage, "add(7, 8)\n    return");
    try own.press("tab");
    try own.write(";");
    try wait_text(&stage, "add(7, 8);\n    return");
    // The server goes away in the middle. Its files go on, and close at the end of the test.
    const server = own.model().help.server.?;
    server.hear(&own.files, &.{ .id = 0, .kind = .closed, .code = 1006, .bytes = "" });
    try testing.expect(server.is_lost);
    try own.write("9");
    try wait_text(&stage, "add(7, 8);9\n    return");
}

// The confined rust-analyzer of a session does not know the macros of the library, such as `vec!`.
test "rust-analyzer: hints, what a name is, proposals and format" {
    try places.takes("window_rust");
    var stage: Stage = undefined;
    try stage.init("window-rust");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .rust, .files = &.{.{ .path = "main.rs", .source = "fn main() {\n    let total = 40 + 2;\n    println!(\"{}\", total);\n}\n" }} });
    try wait_server(&stage, has_server);
    try wait_server(&stage, has_hints);
    // It refuses while it still reads the library, and then somebody tries again.
    try own.write("2Gww");
    const end = own.client.now() + 25_000;
    while (!is_told(&stage)) {
        if (own.client.now() > end) return error.TooLate;
        try own.write("K");
        for (0..50) |_| if (!is_told(&stage)) try stage.step();
    }
    try testing.expect(std.mem.find(u8, help_of(&stage).words.items, "let total: i32") != null);
    try own.press("escape");
    try own.write("3Golet more = tota");
    try own.press("ctrl+space");
    try wait_server(&stage, has_proposals);
    try own.press("enter");
    try wait_text(&stage, "let more = total");
    try own.press("escape");
    try own.write("uu2Gcclet  total=40+2;");
    try own.press("ctrl+s");
    try wait_text(&stage, "    let total = 40 + 2;");
    // While it has something else to do it refuses a format, or answers null. Somebody asks again.
    try own.write("cclet  total=41+1;");
    try own.press("ctrl+s");
    const files = &own.files;
    var busy = std.mem.zeroes(c.blk_lsp_event);
    busy.kind = c.BLK_LSP_FAILED;
    busy.code = c.BLK_LSP_CODE_CONTENT_CHANGED;
    busy.request = files.work.request;
    busy.tag = @backingInt(@import("work.zig").Asked.format);
    try testing.expect(busy.request != 0);
    files.work.hear(files, files.current().model.help.server.?, &busy);
    try testing.expect(files.work.request == 0);
    try wait_text(&stage, "    let total = 41 + 1;");
}

fn is_whole(stage: *Stage) bool {
    const help = help_of(stage);
    return help.is_open() and help.whole_of != null and help.whole_request == 0;
}

// rust-analyzer says what a name needs only when it is asked for that one.
test "rust-analyzer: a name comes with its use, before it is accepted or after" {
    try places.takes("window_rust");
    var stage: Stage = undefined;
    try stage.init("window-rust-use");
    defer stage.deinit();
    const own = &stage.own;
    const source = "fn main() {\n    let total = 40 + 2;\n    println!(\"{}\", total);\n}\n";
    try stage.seed(&.{ .language = .rust, .files = &.{.{ .path = "main.rs", .source = source }} });
    try wait_server(&stage, has_server);
    try wait_server(&stage, has_hints);
    for ([_]bool{ false, true }) |is_late| {
        try own.write("2Golet m = HashMa");
        // While it reads the library it knows no name of there, and then somebody asks again.
        const end = own.client.now() + 25_000;
        while (!is_whole(&stage)) {
            if (own.client.now() > end) return error.TooLate;
            try own.press("ctrl+space");
            for (0..100) |_| if (!is_whole(&stage)) try stage.step();
        }
        try own.expect_seen("t HashMap");
        if (is_late) {
            // As if the server had refused it: it is asked when it is accepted, and comes after that.
            const help = &own.model().help;
            help.whole_of = null;
            help.extras.clearRetainingCapacity();
        }
        try own.press("enter");
        try testing.expect(try has_text(&stage, "let m = HashMap"));
        try testing.expectEqual(is_late, help_of(&stage).late != null);
        if (is_late) try testing.expect(!try has_text(&stage, "use std"));
        // What is typed meanwhile is after it, and does not get in its way.
        try own.write("::new();");
        try wait_text(&stage, "use std::collections::HashMap;");
        try testing.expect(try has_text(&stage, "    let m = HashMap::new();\n    println!"));
        try testing.expectEqual(null, help_of(&stage).late);
        try own.press("escape");
        for (0..6) |_| if (try has_text(&stage, "HashMa")) try own.write("u");
        const text = try own.model().whole_text(gpa);
        defer gpa.free(text);
        try testing.expectEqualStrings(source, text);
    }
}

test "pictures of a thin window" {
    try places.takes("window_pictures");
    var stage: Stage = undefined;
    try stage.init_sized("window-thin", .{ .width = 430, .height = 932 });
    defer stage.deinit();
    try stage.seed(&.{ .language = .rust, .files = &.{.{ .path = "main.rs", .source = demo_rust }} });
    try stage.wait(is_finished);
    try stage.own.press("ctrl+t");
    try stage.own.picture("thin");
}

fn is_in_workspace(client: *Client) bool {
    return client.connection == .open and client.session.?.made.value.workspace != null;
}
fn is_in_scratch(client: *Client) bool {
    return client.connection == .open and client.session.?.made.value.workspace == null;
}

const demo_rust =
    \\fn apply_tax(price: i32, tax: i32) -> i32 {
    \\    price + tax
    \\}
    \\
    \\fn main() {
    \\    let price: i32 = 40;
    \\    let tax: i32 = 3;
    \\    let total = apply_tax(price, tax);
    \\    for i in 0..6 {
    \\        println!("step {i} of {total}");
    \\    }
    \\    eprintln!("a warning of the program");
    \\}
    \\
    \\// Tests run after main(): check the tests panel
    \\#[test]
    \\fn adds_the_tax() {
    \\    assert_eq!(apply_tax(40, 3), 43);
    \\}
    \\
    \\#[test]
    \\fn is_wrong() {
    \\    assert_eq!(apply_tax(40, 0), 41);
    \\}
    \\
;

test "pictures of the window, to look at" {
    try places.takes("window_pictures");
    var stage: Stage = undefined;
    try stage.init("window-pictures");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .rust, .files = &.{
        .{ .path = "main.rs", .source = demo_rust },
        .{ .path = "lib/util.rs", .source = "pub fn one() -> i32 {\n    1\n}\n" },
        .{ .path = "main.py", .source = "print(1)\n" },
        .{ .path = "notes.md", .source = "# Notes\n" },
    } });
    try stage.wait(is_finished);
    try wait_server(&stage, has_hints);
    try own.picture("window");
    try own.clicks("43 : i32");
    try own.picture("peek");
    try own.press("escape");
    try own.press("ctrl+t");
    try own.clicks("Tree actions");
    try own.picture("tree-menu");
    try own.press("ctrl+k");
    try own.write("ma");
    try own.picture("palette");
    try own.press("escape");
    try own.press("ctrl+,");
    try own.picture("settings-run");
    for ([_][]const u8{ "Editor", "Appearance", "Keyboard" }) |name| {
        try own.clicks(name);
        try own.picture(name);
    }
    try own.press("escape");
    try own.clicks("Terminal options");
    try own.picture("panel-menu");
    for ([_][]const u8{ "Input", "Dependencies", "HTTP" }) |name| {
        if (!own.sees("Dock right")) try own.clicks("Terminal options");
        try own.clicks(name);
        try own.picture(name);
    }
    try own.clicks("Scratch session");
    try stage.wait_for("no workspaces yet — name one above to keep its files");
    try own.picture("workspaces");
    try own.press("escape");
    try own.press("ctrl+shift+p");
    try own.write("demo");
    try own.press("enter");
    try own.picture("demos");
}

test "an error of Python is where its letter is, after an accent and a face" {
    try places.takes("window_run");
    var stage: Stage = undefined;
    try stage.init("window-columns");
    defer stage.deinit();
    const own = &stage.own;
    const source = "x = 1\ns = 'é😀' $\n";
    try stage.seed(&.{ .language = .py, .files = &.{.{ .path = "main.py", .source = source }} });
    const end = own.client.now() + 20_000;
    while (help_of(&stage).faults.items.len == 0) {
        if (own.client.now() > end) return error.TooLate;
        try stage.step();
    }
    const place = std.mem.find(u8, source, "$").?;
    try testing.expectEqual(place, help_of(&stage).problem_from(0, true).?);
    try own.press("ctrl+shift+m");
    try own.press("enter");
    try testing.expectEqual(place, own.model().selected()[0].cursor);
    // The bar counts in UTF-16, as the one of Atomis: the face is two.
    try own.expect_seen("2:11");
    // The compilers too, which count in bytes and in characters.
    const cases = [_]struct { @import("language.zig").Language, []const u8, []const u8 }{
        .{ .c, "main.c", "int main(void) {\n    const char *s = \"é😀\"; int x = nothere;\n    return x + !s;\n}\n" },
        .{ .rust, "main.rs", "fn main() {\n    let s = \"é😀\"; let x = nothere;\n    println!(\"{s}{x}\");\n}\n" },
    };
    for (cases) |case| {
        try stage.seed(&.{ .language = case[0], .files = &.{.{ .path = case[1], .source = case[2] }} });
        const last = own.client.now() + 20_000;
        while (help_of(&stage).faults.items.len == 0) {
            if (own.client.now() > last) return error.TooLate;
            try stage.step();
        }
        const mark = help_of(&stage).faults.items[0];
        var where = std.mem.zeroes(c.blk_decoration_options);
        where.size = @sizeOf(c.blk_decoration_options);
        try testing.expectEqual(c.BLK_OK, c.blk_decorations_get(help_of(&stage).marks, mark, &where));
        try testing.expectEqual(std.mem.find(u8, case[2], "nothere").?, where.start);
    }
}

test "a session with two languages runs the one of the file that is seen" {
    try places.takes("window_run");
    var stage: Stage = undefined;
    try stage.init("window-two");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .py, .files = &.{
        .{ .path = "main.py", .source = "print('from python')\n" },
        .{ .path = "main.c", .source = "#include <stdio.h>\nint main(void) {\n    puts(\"from c\");\n    return 0;\n}\n" },
    } });
    try stage.wait_for("from python");
    try stage.wait(is_finished);
    try own.clicks("main.c");
    try own.press("ctrl+enter");
    try stage.wait_for("from c");
    try own.expect_seen("$ clang main.c && ./a.out");
}

test "a value that is chosen by hand is followed, and the program runs again" {
    try places.takes("window_run");
    var stage: Stage = undefined;
    try stage.init("window-by-hand");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .py, .files = &.{.{ .path = "main.py", .source = "total = 40\nprint(total)\n" }} });
    try stage.wait_for("40 : int");
    try stage.wait(is_finished);
    // In Settings: no value is followed by itself.
    try own.press("ctrl+,");
    try own.clicks("Auto Inspect");
    try own.press("escape");
    try stage.wait_for("⇢ 40");
    const last = own.client.now() + 20_000;
    while (own.sees("40 : int")) {
        if (own.client.now() > last) return error.TooLate;
        try stage.step();
    }
    try stage.wait(is_finished);
    // Beside the number of the first line.
    const y = 39 + @import("code.zig").top_space + 0.5 * @as(f32, @floatFromInt(@import("look.zig").now.row));
    try own.clicks_at(.left, 238 + 8, y);
    try stage.wait_for("40 : int");
    try stage.wait(is_finished);
    try own.clicks_at(.left, 238 + 8, y);
    const end = own.client.now() + 20_000;
    while (own.sees("40 : int")) {
        if (own.client.now() > end) return error.TooLate;
        try stage.step();
    }
}

test "a language server that cannot start is not started for ever" {
    try places.takes("window_run");
    var stage: Stage = undefined;
    try stage.init("window_gone");
    defer stage.deinit();
    try stage.wait(is_open);
    const files = &stage.own.files;
    // zls ends at once without the Zig that Atomis wants. With it there is nothing to see here.
    if (stage.own.client.session.?.made.value.degraded_by("zig") == null) return error.SkipZigTest;
    const end = stage.own.client.now() + 20_000;
    while (!files.gone.contains(.zig)) {
        if (stage.own.client.now() > end) return error.TooLate;
        try stage.step();
    }
    const news = files.news;
    for (0..60) |_| {
        try stage.step();
        try testing.expectEqual(null, files.servers.get(.zig));
    }
    try testing.expectEqual(news, files.news);
}

/// Whether the server of a language is on this computer. If not, its part of a test is left out, and
/// the window says why.
fn can_help(stage: *Stage, language: @import("language.zig").Language) !bool {
    const why = stage.own.client.session.?.made.value.has_no_server(language) orelse return true;
    try stage.wait_for(why);
    return false;
}

test "zig: a run, its values, its tests, an error, and zls" {
    try places.takes("window_zig");
    var stage: Stage = undefined;
    try stage.init("window-zig");
    defer stage.deinit();
    const own = &stage.own;
    try stage.wait(is_open);
    if (own.client.session.?.made.value.degraded_by("zig") != null) return error.SkipZigTest;
    try stage.seed(&.{ .language = .zig, .files = &.{
        .{ .path = "main.zig", .source = "const std = @import(\"std\");\n\nfn twice(one: i32) i32 {\n    return one * 2;\n}\n\npub fn main() void {\n    const total = twice(21);\n    std.debug.print(\"sum {d}\\n\", .{total});\n}\n\ntest \"twice\" {\n    try std.testing.expectEqual(@as(i32, 4), twice(2));\n}\n" },
    } });
    try stage.wait_for("sum 42");
    try stage.wait(is_finished);
    try own.expect_seen("42 : i32");
    try own.write("Gofn wrong() i32 { return nothere; }");
    try own.press("escape");
    try stage.wait_for("error");
    if (!try can_help(&stage, .zig)) return;
    try wait_server(&stage, has_server);
    try wait_server(&stage, has_problems);
    try own.write("u");
    try wait_server(&stage, has_no_problems);
    try own.write("8G02w");
    try own.write("K");
    try wait_server(&stage, is_told);
}

test "go: a run, its values, its tests, an error, and gopls" {
    try places.takes("window_go");
    var stage: Stage = undefined;
    try stage.init("window-go");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .go, .files = &.{
        .{ .path = "main.go", .source = "package main\n\nimport \"fmt\"\n\nfunc twice(one int) int {\n\treturn one * 2\n}\n\nfunc main() {\n\ttotal := twice(21)\n\tfmt.Println(\"sum\", total)\n}\n" },
        .{ .path = "main_test.go", .source = "package main\n\nimport \"testing\"\n\nfunc TestTwice(t *testing.T) {\n\tif twice(2) != 4 {\n\t\tt.Fatal(\"wrong\")\n\t}\n}\n" },
    } });
    try stage.wait_for("sum 42");
    try stage.wait(is_finished);
    try own.expect_seen("42 : int");
    // What is typed has the tabs of its language, also in the line after a brace.
    try own.write("9Goif total > 1 {");
    try own.press("enter");
    try own.write("total++");
    try own.press("escape");
    try testing.expect(try has_text(&stage, "\n\tif total > 1 {\n\t\ttotal++\n") or try has_text(&stage, "\nif total > 1 {\n\ttotal++\n"));
    try own.write("uGofunc wrong() int { return nothere }");
    try own.press("escape");
    try stage.wait_for("error");
    if (!try can_help(&stage, .go)) return;
    try wait_server(&stage, has_server);
    try wait_server(&stage, has_problems);
    try own.write("u");
    try wait_server(&stage, has_no_problems);
    try own.write("10G0w");
    try own.write("K");
    try wait_server(&stage, is_told);
}

test "typescript: a run, its values, its tests, an error, and its server" {
    try places.takes("window_ts");
    var stage: Stage = undefined;
    try stage.init("window-ts");
    defer stage.deinit();
    const own = &stage.own;
    try stage.seed(&.{ .language = .ts, .files = &.{
        .{ .path = "main.ts", .source = "export function twice(one: number): number {\n  return one * 2;\n}\nconst total: number = twice(21);\nconsole.log('sum', total);\n" },
        .{ .path = "main.test.ts", .source = "import test from 'node:test';\nimport assert from 'node:assert';\nimport { twice } from './main.ts';\ntest('twice', () => assert.equal(twice(2), 4));\n" },
    } });
    try stage.wait_for("sum 42");
    try stage.wait(is_finished);
    try own.expect_seen("42 : number");
    try own.write("Goif (total > 1) {");
    try own.press("enter");
    try own.write("throw new Error('of the test');");
    try own.press("enter");
    try own.write("}");
    try own.press("escape");
    try testing.expect(try has_text(&stage, "if (total > 1) {\n  throw new Error('of the test');\n}"));
    try stage.wait_for("error");
    if (!try can_help(&stage, .ts)) return;
    try wait_server(&stage, has_server);
    try own.write("4G0w");
    try own.write("K");
    try wait_server(&stage, is_told);
}
