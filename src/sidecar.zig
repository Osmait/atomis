//! The server of Atomis as a process of this app. It gets a spare port, and it ends when its input
//! closes, so it never outlives the window, whatever ends it.
const std = @import("std");
const net = @import("net.zig");
const Allocator = std.mem.Allocator;
const system = std.c;

const lines_kept = 200;
/// To say its port, and to end by itself.
const start_ms = 30_000;
const end_ms = 5_000;

pub const Options = struct {
    /// The program `atomis-server`.
    path: []const u8,
    /// Where it finds its instrumenters and templates: a checkout of Atomis. Without it, its own.
    root: ?[]const u8 = null,
};

pub const Sidecar = struct {
    inbox: *net.Inbox,
    /// Of its news. The end of an old one may come after the start of the next.
    id: u32,
    io: std.Io,
    child: std.process.Child,
    thread: std.Thread,

    /// The inbox hears `started` with the port, or `ended`.
    pub fn start(inbox: *net.Inbox, id: u32, io: std.Io, names: *const std.process.Environ.Map, options: Options) !*Sidecar {
        const gpa = inbox.gpa;
        var own = try names.clone(gpa);
        defer own.deinit();
        try own.put("ATOMIS_PORT", "0");
        try own.put("ATOMIS_HOST", "127.0.0.1");
        try own.put("ATOMIS_EXIT_ON_STDIN_EOF", "1");
        try own.put("NO_COLOR", "1");
        if (options.root) |root| try own.put("ATOMIS_ROOT", root);
        const path = try places_of_programs(gpa, names);
        defer gpa.free(path);
        try own.put("PATH", path);
        // A secret of another server would close this one to its own window.
        _ = own.swapRemove("ATOMIS_TOKEN");
        const sidecar = try gpa.create(Sidecar);
        errdefer gpa.destroy(sidecar);
        sidecar.* = .{ .inbox = inbox, .id = id, .io = io, .child = undefined, .thread = undefined };
        sidecar.child = try std.process.spawn(io, .{
            .argv = &.{options.path},
            .environ_map = &own,
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        });
        errdefer sidecar.child.kill(io);
        sidecar.thread = try std.Thread.spawn(.{}, listen, .{sidecar});
        return sidecar;
    }

    /// Closes its input and waits for it. One that does not end is stopped by its number.
    pub fn stop(sidecar: *Sidecar) void {
        const gpa = sidecar.inbox.gpa;
        if (sidecar.child.stdin) |file| file.close(sidecar.io);
        sidecar.child.stdin = null;
        const id = sidecar.child.id.?;
        var waited: u32 = 0;
        var status: c_int = 0;
        while (system.waitpid(id, &status, system.W.NOHANG) == 0) : (waited += 10) {
            if (waited == end_ms) _ = system.kill(id, .KILL);
            _ = system.poll(undefined, 0, 10);
        }
        sidecar.child.id = null;
        sidecar.thread.join();
        for ([_]?std.Io.File{ sidecar.child.stdout, sidecar.child.stderr }) |file| file.?.close(sidecar.io);
        gpa.destroy(sidecar);
    }

    /// Reads all that it says until it ends: a pipe that nobody reads would stop it.
    fn listen(sidecar: *Sidecar) void {
        const files = [2]system.fd_t{ sidecar.child.stdout.?.handle, sidecar.child.stderr.?.handle };
        var lines: [2]Lines = .{ .{}, .{} };
        var tail: Tail = .{ .gpa = sidecar.inbox.gpa };
        defer tail.deinit();
        var is_open = [2]bool{ true, true };
        var has_port = false;
        var time_ms: u32 = 0;
        while (is_open[0]) {
            var polled: [2]system.pollfd = undefined;
            for (&polled, files, is_open) |*one, file, is_one_open| {
                one.* = .{ .fd = if (is_one_open) file else -1, .events = system.POLL.IN, .revents = 0 };
            }
            const count = system.poll(&polled, 2, if (has_port) -1 else 100);
            if (count == 0 and !has_port) {
                time_ms += 100;
                if (time_ms >= start_ms) break;
            }
            for (&polled, &lines, &is_open, files, 0..) |one, *line, *is_one_open, file, index| {
                if (one.revents == 0) continue;
                var room: [4096]u8 = undefined;
                const got = system.read(file, &room, room.len);
                if (got <= 0) {
                    is_one_open.* = false;
                    continue;
                }
                var rest: []const u8 = room[0..@intCast(got)];
                while (line.next(&rest)) |text| {
                    if (index == 0 and !has_port) if (port_of(text)) |port| {
                        has_port = true;
                        sidecar.inbox.push(.{ .kind = .started, .id = sidecar.id, .code = port });
                        continue;
                    };
                    tail.add(text);
                }
            }
        }
        sidecar.inbox.push(.{ .kind = .ended, .id = sidecar.id, .bytes = tail.all() });
    }
};

/// Where Go, Rust, Python and Neovim put compilers and language servers. An app that the desktop starts
/// may not have them in its `PATH`, and neither may a shell. What is there already goes before.
fn places_of_programs(gpa: Allocator, names: *const std.process.Environ.Map) ![]u8 {
    const usual = names.get("PATH") orelse "/usr/local/bin:/usr/bin:/bin";
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(gpa);
    const home = names.get("HOME") orelse "";
    const has_home = home.len > 0 and home[0] == '/';
    // Atomis needs that version of Zig, and the one of the system may be newer, so it goes first. A
    // folder that is not there does nothing.
    if (has_home) try all.print(gpa, "{s}/.local/share/zig-0.16:", .{home});
    try all.appendSlice(gpa, usual);
    if (!has_home) return all.toOwnedSlice(gpa);
    // Where Homebrew puts them. What Finder starts has only the folders of the system.
    if (@import("builtin").os.tag.isDarwin()) try all.appendSlice(gpa, ":/opt/homebrew/bin:/usr/local/bin");
    for ([_][]const u8{ "go/bin", ".cargo/bin", ".local/bin", ".local/share/nvim/mason/bin" }) |place| {
        try all.print(gpa, ":{s}/{s}", .{ home, place });
    }
    return all.toOwnedSlice(gpa);
}

fn port_of(line: []const u8) ?u16 {
    const name = "ATOMIS_LISTENING=";
    if (!std.mem.startsWith(u8, line, name)) return null;
    return std.fmt.parseInt(u16, std.mem.trim(u8, line[name.len..], " \r"), 10) catch null;
}

/// Bytes into lines. The end of one that is too long is left out.
const Lines = struct {
    room: [2048]u8 = undefined,
    count: usize = 0,
    is_given: bool = false,

    fn next(lines: *Lines, bytes: *[]const u8) ?[]const u8 {
        if (lines.is_given) lines.count = 0;
        lines.is_given = false;
        const end = std.mem.findScalar(u8, bytes.*, '\n') orelse bytes.len;
        const taken = @min(end, lines.room.len - lines.count);
        @memcpy(lines.room[lines.count..][0..taken], bytes.*[0..taken]);
        lines.count += taken;
        if (end == bytes.len) {
            bytes.* = "";
            return null;
        }
        bytes.* = bytes.*[end + 1 ..];
        lines.is_given = true;
        return lines.room[0..lines.count];
    }
};

/// The last lines, for who asks why it ended.
const Tail = struct {
    gpa: Allocator,
    lines: std.ArrayList([]u8) = .empty,

    fn deinit(tail: *Tail) void {
        for (tail.lines.items) |line| tail.gpa.free(line);
        tail.lines.deinit(tail.gpa);
    }

    fn add(tail: *Tail, line: []const u8) void {
        if (tail.lines.items.len == lines_kept) tail.gpa.free(tail.lines.orderedRemove(0));
        const copy = tail.gpa.dupe(u8, line) catch return;
        tail.lines.append(tail.gpa, copy) catch tail.gpa.free(copy);
    }

    fn all(tail: *const Tail) []u8 {
        return std.mem.join(tail.gpa, "\n", tail.lines.items) catch &.{};
    }
};

const testing = std.testing;

test "lines that come in pieces" {
    var lines: Lines = .{};
    var seen: std.ArrayList(u8) = .empty;
    defer seen.deinit(testing.allocator);
    for ([_][]const u8{ "one\ntw", "o\n", "\nATOMIS_LISTENING=41", "23\nrest" }) |piece| {
        var rest = piece;
        while (lines.next(&rest)) |line| {
            try seen.print(testing.allocator, "[{s}]", .{line});
            if (port_of(line)) |port| try testing.expectEqual(4123, port);
        }
    }
    try testing.expectEqualStrings("[one][two][][ATOMIS_LISTENING=4123]", seen.items);
}

fn hear(inbox: *net.Inbox, kind: net.News.Kind) !net.News {
    for (0..5000) |_| {
        const all = inbox.take();
        defer inbox.gpa.free(all);
        for (all) |one| {
            if (one.kind == kind) return one;
            inbox.gpa.free(one.bytes);
        }
        _ = system.poll(undefined, 0, 1);
    }
    return error.Quiet;
}

/// A server of two lines, in a folder of the test.
fn pretend(own: *std.testing.TmpDir, script: []const u8, room: []u8) ![]const u8 {
    const io = testing.io;
    try own.dir.writeFile(io, .{ .sub_path = "server", .data = script, .flags = .{ .permissions = .executable_file } });
    return room[0..try own.dir.realPathFile(io, "server", room)];
}

test "it says its port, goes on talking, and ends with its input" {
    var inbox: net.Inbox = .{ .gpa = testing.allocator };
    defer inbox.deinit();
    var own = testing.tmpDir(.{});
    defer own.cleanup();
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try pretend(&own, "#!/bin/sh\necho \"port $ATOMIS_PORT\"\necho ATOMIS_LISTENING=4999\necho late >&2\ncat >/dev/null\n", &room);
    var names: std.process.Environ.Map = .init(testing.allocator);
    defer names.deinit();
    try names.put("PATH", "/usr/bin:/bin");
    const sidecar: *Sidecar = try .start(&inbox, 1, testing.io, &names, .{ .path = path });
    const started = try hear(&inbox, .started);
    try testing.expectEqual(4999, started.code);
    sidecar.stop();
    const ended = try hear(&inbox, .ended);
    defer testing.allocator.free(ended.bytes);
    try testing.expect(std.mem.startsWith(u8, ended.bytes, "port 0"));
}

test "one that ends before its port says why" {
    var inbox: net.Inbox = .{ .gpa = testing.allocator };
    defer inbox.deinit();
    var own = testing.tmpDir(.{});
    defer own.cleanup();
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = try pretend(&own, "#!/bin/sh\necho broken\nexit 3\n", &room);
    var names: std.process.Environ.Map = .init(testing.allocator);
    defer names.deinit();
    const sidecar: *Sidecar = try .start(&inbox, 1, testing.io, &names, .{ .path = path });
    const ended = try hear(&inbox, .ended);
    defer testing.allocator.free(ended.bytes);
    try testing.expectEqualStrings("broken", ended.bytes);
    sidecar.stop();
}

test "the programs of the person are found after the ones of the path, and the Zig of Atomis before" {
    const gpa = std.testing.allocator;
    var names: std.process.Environ.Map = .init(gpa);
    defer names.deinit();
    const brew = if (@import("builtin").os.tag.isDarwin()) ":/opt/homebrew/bin:/usr/local/bin" else "";
    for ([_][3][]const u8{
        .{ "/usr/bin", "/home/one", "/home/one/.local/share/zig-0.16:/usr/bin" ++ brew ++ ":/home/one/go/bin:/home/one/.cargo/bin:/home/one/.local/bin:/home/one/.local/share/nvim/mason/bin" },
        .{ "/usr/bin", "", "/usr/bin" },
    }) |case| {
        try names.put("PATH", case[0]);
        try names.put("HOME", case[1]);
        const path = try places_of_programs(gpa, &names);
        defer gpa.free(path);
        try std.testing.expectEqualStrings(case[2], path);
    }
}
