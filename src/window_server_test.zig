//! The whole window with the real server of Atomis, without a screen.
const std = @import("std");
const places = @import("test_places.zig");
const client_zig = @import("client.zig");
const window = @import("window_test.zig");
const Client = client_zig.Client;
const testing = std.testing;

const Stage = struct {
    own: window.Stage,

    fn init(stage: *Stage, name: []const u8) !void {
        const names = try places.environment(name);
        try stage.own.init(names, .{ .path = places.server, .state = names.get("ATOMIS_GPUZI_STATE").? });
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
    try own.picture("window");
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
