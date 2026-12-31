//! The client with the real server of Atomis. It has preferences, workspaces, sessions and a cache of its
//! own, in a folder of the build, so nothing here touches the ones of who uses the computer.
const std = @import("std");
const net = @import("net.zig");
const wire = @import("wire.zig");
const client_zig = @import("client.zig");
const places = @import("test_places.zig");
const environment = places.environment;
const takes = places.takes;
const Client = client_zig.Client;
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

const Nobody = struct {
    pub fn hear_socket(_: Nobody, _: *const net.News) void {}
};

const Stage = struct {
    names: std.process.Environ.Map,
    client: *Client,

    fn init(stage: *Stage, name: []const u8) !void {
        stage.names = try environment(name);
        errdefer stage.names.deinit();
        stage.client = try stage.open();
    }

    fn open(stage: *Stage) !*Client {
        const client = try Client.create(gpa, io, &stage.names, .{
            .server = .{ .path = places.server },
            .state = stage.names.get("ATOMIS_GPUZI_STATE").?,
        });
        client.start();
        return client;
    }

    fn deinit(stage: *Stage) void {
        stage.client.destroy();
        stage.names.deinit();
    }

    /// Until something is true, or a failure that shows how things are.
    fn wait(stage: *Stage, what: []const u8, is_true: *const fn (*Client) bool) !void {
        const client = stage.client;
        const end = client.now() + 25_000;
        while (!is_true(client)) {
            if (client.now() > end) {
                std.debug.print("\nwaiting for: {s}\nphase {t}, connection {t}, run {t}\nstatus: {s}\nfailure: {s}\n", .{
                    what, client.phase, client.connection, client.run.state, client.status, client.failure,
                });
                for (client.run.output.entries.items) |entry| std.debug.print("> {s}\n", .{entry.text});
                return error.TooLate;
            }
            _ = std.c.poll(undefined, 0, 5);
            client.hear_all(Nobody{});
            try client.tick();
        }
    }

    /// Another session, with these files.
    fn seed(stage: *Stage, what: *const client_zig.Seed) !void {
        try stage.wait("the first session", is_open);
        stage.client.open_seed(what);
        try stage.wait("the session of the seed", struct {
            fn f(own: *Client) bool {
                return own.sessions == 2 and is_open(own);
            }
        }.f);
    }

    fn says(stage: *Stage, text: []const u8) bool {
        for (stage.client.run.output.entries.items) |entry| if (std.mem.find(u8, entry.text, text) != null) return true;
        return false;
    }
};

fn is_open(client: *Client) bool {
    return client.connection == .open;
}
fn is_finished(client: *Client) bool {
    return client.run.finished != null and !client.run.state.is_active() and client.run.version == client.session.?.version;
}
fn is_confirmed(client: *Client) bool {
    return !client.session.?.has_work();
}

fn write_file(client: *Client, path: []const u8, source: []const u8) !void {
    try client.edit(path, source);
}

test "python: a session, a run, its values, its output and an error" {
    try takes("python");
    var stage: Stage = undefined;
    try stage.init("python");
    defer stage.deinit();
    const client = stage.client;
    try stage.wait("a first session", is_open);
    // What runs here is confined: the tests never turn it off.
    // Only Linux has what the server keeps a program in.
    const is_linux = @import("builtin").os.tag == .linux;
    const support = if (is_linux) "files+network" else "unsupported";
    try testing.expectEqualStrings(support, client.session.?.made.value.sandboxSupport);
    try testing.expectEqual(is_linux, client.preferences.now.settings.sandbox);
    try stage.seed(&.{ .language = .py, .files = &.{.{ .path = "main.py", .source = "total = 0\nfor i in range(3):\n    total += i\n    print('step', i)\nprint('ñ', total)\n" }} });
    try stage.wait("the first run", is_finished);
    try testing.expect(stage.says("step 2") and stage.says("ñ 3"));
    try testing.expectEqual(.succeeded, client.run.state);
    try testing.expect(client.run.values.items.len > 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const logs = try client.run.output.logs(arena.allocator(), "main.py", "main.py");
    try testing.expectEqual(2, logs.len);
    try testing.expectEqual(4, logs[0].line);
    try testing.expectEqual(3, logs[0].count);
    // The next text runs by itself, and its error is in its line.
    try write_file(client, "main.py", "x = 1\nprint(x / 0)\n");
    try testing.expect(client.run.is_stale);
    try stage.wait("the run with the error", is_finished);
    try testing.expectEqual(.runtime_error, client.run.state);
    const problems = try client.run.all_problems(arena.allocator(), "main.py");
    try testing.expect(problems.len > 0);
    try testing.expectEqual(2, problems[0].own.line);
    try stage.wait("the edit to be stored", is_confirmed);
}

test "python: tests, typed input and a run that is stopped" {
    try takes("python");
    var stage: Stage = undefined;
    try stage.init("python-more");
    defer stage.deinit();
    const client = stage.client;
    try stage.seed(&.{ .language = .py, .files = &.{ .{ .path = "main.py", .source = "print('main')\n" }, .{ .path = "test_main.py", .source = "def test_good():\n    assert 1 + 1 == 2\n\ndef test_bad():\n    assert 1 + 1 == 3\n" } } });
    try stage.wait("the tests", is_finished);
    try testing.expectEqual(2, client.run.all_tests().len);
    try testing.expectEqual(1, client.run.failing_count());
    try testing.expect(client.run.opens_tests);
    // It asks, and somebody answers.
    client.preferences.now.input = .terminal;
    client.preferences.now.settings.autoRun = false;
    client.choose(.settings);
    try write_file(client, "main.py", "name = input('who? ')\nprint('hello', name)\nprint(len(input()))\n");
    client.ask_run(true);
    try stage.wait("the program to read", struct {
        fn f(own: *Client) bool {
            return own.is_reading() and own.run.version == own.session.?.version;
        }
    }.f);
    try client.type_input("ñu\n", false);
    try client.type_input("four\n", true);
    try testing.expect(!client.is_reading());
    try stage.wait("its end", is_finished);
    try testing.expect(stage.says("hello ñu") and stage.says("4"));
    try write_file(client, "main.py", "import time\nprint('here', flush=True)\ntime.sleep(60)\n");
    client.preferences.now.settings.timeoutMs = 10_000;
    client.choose(.settings);
    client.ask_run(true);
    try stage.wait("the long run", struct {
        fn f(own: *Client) bool {
            return own.run.state == .running and own.run.output.entries.items.len > 0 and own.run.version == own.session.?.version;
        }
    }.f);
    client.stop_run();
    try stage.wait("the stop", struct {
        fn f(own: *Client) bool {
            return own.run.state == .cancelled;
        }
    }.f);
}

test "rust and c: values, and an error of the compiler" {
    try takes("compiled");
    var stage: Stage = undefined;
    try stage.init("compiled");
    defer stage.deinit();
    const client = stage.client;
    try stage.seed(&.{ .language = .c, .files = &.{.{ .path = "main.c", .source = "#include <stdio.h>\nint main(void) {\n    int total = 40;\n    total += 2;\n    printf(\"%d\\n\", total);\n    return 0;\n}\n" }} });
    try stage.wait("the run of c", is_finished);
    try testing.expect(stage.says("42") and client.run.values.items.len > 0);
    try write_file(client, "main.c", "int main(void) {\n    return nothing;\n}\n");
    try stage.wait("the error of the compiler", is_finished);
    try testing.expectEqual(.compile_error, client.run.state);
    client.open_seed(&.{ .language = .rust, .files = &.{.{ .path = "main.rs", .source = "fn main() {\n    let total: i32 = (1..=4).sum();\n    println!(\"rust {total}\");\n}\n" }} });
    try stage.wait("the session of rust", struct {
        fn f(own: *Client) bool {
            return own.sessions == 3 and is_open(own);
        }
    }.f);
    try stage.wait("the run of rust", is_finished);
    try testing.expect(stage.says("rust 10"));
    try testing.expect(client.run.values.items.len > 0);
}

/// Each language with the compiler of this computer, and not only the ones that are alike: with the one
/// of Apple no program of C++ was built, and no test of C was ever run.
fn runs_with_its_tests(language: @import("language.zig").Language, files: []const wire.File, is_built: bool) !void {
    var stage: Stage = undefined;
    try stage.init(@tagName(language));
    defer stage.deinit();
    const client = stage.client;
    try stage.seed(&.{ .language = language, .files = files });
    try stage.wait("its run", is_finished);
    try testing.expect(stage.says("sum 42"));
    try testing.expect(client.run.values.items.len > 0);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const problems = try client.run.all_problems(arena.allocator(), files[0].path);
    try testing.expectEqual(@as(usize, if (is_built) 0 else 1), problems.len);
    const summary = client.run.summary orelse return error.WithoutSummary;
    try testing.expectEqual(@as(u32, if (is_built) 1 else 0), summary.value.passed);
}

test "c and c++: a program and its tests, and tests that do not build" {
    try takes("tested");
    const test_c = "#include <assert.h>\nint twice(int one);\nvoid test_twice(void) { assert(twice(2) == 4); }\n";
    const main_c = "#include <stdio.h>\nint twice(int one) { return one * 2; }\nint main(void) {\n    int total = twice(21);\n    printf(\"sum %d\\n\", total);\n    return 0;\n}\n";
    try runs_with_its_tests(.c, &.{ .{ .path = "main.c", .source = main_c }, .{ .path = "a_test.c", .source = test_c ++ "#if 0\nvoid test_off(void) {}\n#endif\n" } }, true);
    // Nobody has that function, and only who puts the program together sees it.
    try runs_with_its_tests(.c, &.{ .{ .path = "main.c", .source = main_c }, .{ .path = "a_test.c", .source = "void nobody(void);\nvoid test_one(void) { nobody(); }\n" } }, false);
    const main_cpp = "#include <iostream>\nint twice(int one) { return one * 2; }\nint main() {\n    int total = twice(21);\n    std::cout << \"sum \" << total << \"\\n\";\n}\n";
    try runs_with_its_tests(.cpp, &.{ .{ .path = "main.cpp", .source = main_cpp }, .{ .path = "a_test.cpp", .source = test_c } }, true);
}

test "typescript: a wrong type is said, and the program runs" {
    try takes("tested");
    var stage: Stage = undefined;
    try stage.init("types");
    defer stage.deinit();
    const client = stage.client;
    try stage.seed(&.{ .language = .ts, .types = true, .files = &.{.{ .path = "main.ts", .source = "const total: number = 42;\nconst wrong: string = total;\nconsole.log('sum', wrong);\n" }} });
    try stage.wait("its run", is_finished);
    try testing.expect(stage.says("sum 42"));
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const problems = try client.run.all_problems(arena.allocator(), "main.ts");
    try testing.expectEqual(1, problems.len);
    try testing.expectEqual(2, problems[0].own.line);
}

test "files: create, write, rename, delete, and what the server refuses" {
    try takes("files");
    var stage: Stage = undefined;
    try stage.init("files");
    defer stage.deinit();
    const client = stage.client;
    try stage.seed(&.{ .language = .py, .files = &.{.{ .path = "main.py", .source = "from lib.a import one\nprint(one)\n" }} });
    const session = &client.session.?;
    try session.create("lib/a.py", "one = 'first'\n");
    try write_file(client, "lib/a.py", "one = 'second'\n");
    client.flush();
    try stage.wait("the files to be stored", is_confirmed);
    client.ask_run(true);
    try stage.wait("the run with two files", is_finished);
    try testing.expect(stage.says("second"));
    try session.rename("lib/a.py", "lib/b.py");
    client.flush();
    try stage.wait("the rename", is_confirmed);
    try testing.expect(session.find("lib/b.py") != null and session.find("lib/a.py") == null);
    // The entry stays: the server says no, and the file comes back.
    try session.delete("main.py");
    client.flush();
    try stage.wait("the refusal", is_confirmed);
    try testing.expect(session.find("main.py") != null);
    try session.delete("lib/b.py");
    client.flush();
    try stage.wait("the end of the file", is_confirmed);
    try testing.expectEqual(1, session.files.items.len);
}

test "the connection is lost, and nothing of what was written" {
    try takes("lost");
    var stage: Stage = undefined;
    try stage.init("lost");
    defer stage.deinit();
    const client = stage.client;
    try stage.seed(&.{ .language = .py, .files = &.{.{ .path = "main.py", .source = "print('one')\n" }} });
    try stage.wait("the first run", is_finished);
    // The socket falls, and somebody goes on writing.
    client.socket.?.close();
    client.socket = null;
    client.session.?.disconnected();
    client.wait_for_test();
    try write_file(client, "main.py", "print('two')\n");
    try client.session.?.create("b.py", "x = 1\n");
    try stage.wait("the connection", is_open);
    try stage.wait("the work to be stored", is_confirmed);
    try stage.wait("the run of it", is_finished);
    try testing.expect(stage.says("two"));
    // The server ends, and its sessions with it.
    const sessions = client.sessions;
    client.start();
    client.session.?.disconnected();
    try write_file(client, "main.py", "print('three')\n");
    try stage.wait("the new session", struct {
        fn f(own: *Client) bool {
            return own.connection == .open and !own.session.?.has_work() and std.mem.eql(u8, own.status, "Session restored");
        }
    }.f);
    try testing.expectEqual(sessions, client.sessions);
    try testing.expectEqual(2, client.session.?.files.items.len);
    try stage.wait("the run after it", is_finished);
    try testing.expect(stage.says("three"));
}

test "a workspace and the choices are there the next time" {
    try takes("workspaces");
    var stage: Stage = undefined;
    try stage.init("workspaces");
    defer stage.deinit();
    try stage.wait("the first session", is_open);
    stage.client.create_workspace("Of the test", .py);
    const is_in = struct {
        fn f(own: *Client) bool {
            const session = own.session orelse return false;
            return session.made.value.workspace != null and is_open(own);
        }
    }.f;
    try stage.wait("the workspace", is_in);
    try write_file(stage.client, "main.py", "print('kept')\n");
    stage.client.preferences.now.format = .hex;
    stage.client.choose(.format);
    stage.client.preferences.now.vim = false;
    stage.client.choose(.vim);
    // It ends before the choices have their time to go.
    stage.client.destroy();
    stage.client = try stage.open();
    const client = stage.client;
    try stage.wait("the same workspace", is_in);
    try testing.expectEqualStrings("Of the test", client.session.?.made.value.workspace.?.name);
    try testing.expectEqualStrings("print('kept')\n", client.session.?.find("main.py").?.source);
    try testing.expectEqual(.hex, client.preferences.now.format);
    try testing.expect(!client.preferences.now.vim);
    client.list_workspaces();
    try stage.wait("the list", struct {
        fn f(own: *Client) bool {
            return own.workspaces != null;
        }
    }.f);
    try testing.expectEqual(1, client.workspaces.?.value.workspaces.len);
    // The one that is open goes away, and the window goes on with a new session.
    client.delete_workspace(client.workspaces.?.value.workspaces[0].id);
    try stage.wait("a session without a workspace", struct {
        fn f(own: *Client) bool {
            return own.session.?.made.value.workspace == null and is_open(own) and own.workspaces.?.value.workspaces.len == 0;
        }
    }.f);
}

/// The clients hear what came until something is true of one of them.
fn both_wait(clients: [2]*Client, of: *Client, is_true: *const fn (*Client) bool) !void {
    const end = of.now() + 25_000;
    while (!is_true(of)) {
        if (of.now() > end) {
            std.debug.print("\nphase {t}, connection {t}\nstatus: {s}\n", .{ of.phase, of.connection, of.status });
            return error.TooLate;
        }
        _ = std.c.poll(undefined, 0, 5);
        for (clients) |client| {
            client.hear_all(Nobody{});
            try client.tick();
        }
    }
}

test "two devices write the same file, and one takes the text of the other" {
    try takes("workspaces");
    var stage: Stage = undefined;
    try stage.init("devices");
    defer stage.deinit();
    const one = stage.client;
    try stage.wait("the first session", is_open);
    one.create_workspace("Of two", .py);
    const is_in = struct {
        fn f(own: *Client) bool {
            const session = own.session orelse return false;
            return session.made.value.workspace != null and is_open(own) and !session.has_work();
        }
    }.f;
    try stage.wait("the workspace", is_in);
    try write_file(one, "main.py", "print(1)\n");
    try stage.wait("the text there", is_confirmed);
    // Another window with the server of the first one.
    const other = try Client.create(gpa, io, &stage.names, .{ .server = .{ .path = places.server } });
    defer other.destroy();
    other.sidecar_id = 1 << 20;
    other.inbox.push(.{ .kind = .started, .id = other.sidecar_id, .code = one.port });
    const both = [_]*Client{ one, other };
    try both_wait(both, other, is_open);
    other.open_workspace(one.session.?.made.value.workspace.?.id);
    try both_wait(both, other, is_in);
    try testing.expectEqualStrings("print(1)\n", other.session.?.find("main.py").?.source);
    try both_wait(both, one, struct {
        fn f(own: *Client) bool {
            return own.session.?.peers == 2;
        }
    }.f);
    // Neither of them heard the other one yet.
    try write_file(one, "main.py", "print('one')\n");
    _ = std.c.poll(undefined, 0, 300);
    try write_file(other, "main.py", "print('other')\n");
    try both_wait(both, other, struct {
        fn f(own: *Client) bool {
            return own.session.?.has_theirs();
        }
    }.f);
    try testing.expectEqualStrings("print('other')\n", other.session.?.find("main.py").?.source);
    try other.session.?.take_theirs();
    try testing.expectEqualStrings("print('one')\n", other.session.?.find("main.py").?.source);
    // Its next text comes from there, so the server takes it and the first one hears of it.
    try write_file(other, "main.py", "print('after')\n");
    try both_wait(both, one, struct {
        fn f(own: *Client) bool {
            return std.mem.eql(u8, own.session.?.find("main.py").?.source, "print('after')\n");
        }
    }.f);
    try both_wait(both, other, is_confirmed);
    try testing.expectEqual(null, other.session.?.conflict);
}
