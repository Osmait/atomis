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
    try own.press("ctrl+t");
    try own.picture("window");
    try own.clicks("Tree actions");
    try own.picture("tree-menu");
    try own.press("ctrl+k");
    try own.write("ma");
    try own.picture("palette");
}
