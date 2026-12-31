//! Files of this computer that somebody lets go over the tree. A thread reads them, because a disk may
//! be a slow one, and the window takes them when the inbox tells of it.
const std = @import("std");
const net = @import("net.zig");
const session_zig = @import("session.zig");
const paths = @import("paths.zig");
const Allocator = std.mem.Allocator;

pub const File = struct {
    /// Where it is on the disk.
    place: []u8,
    text: []u8 = &.{},
    /// Why it cannot come in.
    failure: ?[]const u8 = null,

    pub fn name(file: *const File) []const u8 {
        return std.fs.path.basename(file.place);
    }
};

pub const Arrivals = struct {
    io: std.Io,
    inbox: *net.Inbox,
    thread: ?std.Thread = null,
    is_done: std.atomic.Value(bool) = .init(false),
    is_ending: std.atomic.Value(bool) = .init(false),
    files: std.ArrayList(File) = .empty,
    /// How many did not even have a place here.
    left_out: u32 = 0,
    /// Where they go, and the number of the session that it is of.
    folder: []u8 = &.{},
    session: u32 = 0,

    /// `places` gives one after the other. They are copied.
    pub fn start(arrivals: *Arrivals, places: anytype, folder: []const u8, session: u32) !void {
        if (arrivals.thread != null) return error.OthersAreComing;
        const gpa = arrivals.inbox.gpa;
        errdefer arrivals.forget();
        arrivals.folder = try gpa.dupe(u8, folder);
        arrivals.session = session;
        var list = places;
        while (list.next()) |place| {
            if (arrivals.files.items.len == paths.files_max) {
                arrivals.left_out += 1;
                continue;
            }
            const own = try gpa.dupe(u8, place);
            errdefer gpa.free(own);
            try arrivals.files.append(gpa, .{ .place = own });
        }
        if (arrivals.files.items.len == 0) return arrivals.forget();
        arrivals.is_done.store(false, .release);
        arrivals.thread = try std.Thread.spawn(.{}, read, .{arrivals});
    }

    fn read(arrivals: *Arrivals) void {
        for (arrivals.files.items) |*file| {
            if (arrivals.is_ending.load(.acquire)) break;
            file.text = read_text(arrivals.io, arrivals.inbox.gpa, file.place) catch |failure| {
                file.failure = switch (failure) {
                    error.IsFolder => "it is a folder",
                    error.IsNoFile => "it is not a file",
                    error.IsNoText => "it is not a text",
                    error.StreamTooLong => "it is larger than 1 MiB",
                    else => "it cannot be read",
                };
                continue;
            };
        }
        arrivals.is_done.store(true, .release);
        arrivals.inbox.push(.{ .kind = .arrived });
    }

    /// True once, when they are all read. Then they are of the window until `forget`.
    pub fn are_here(arrivals: *Arrivals) bool {
        const thread = arrivals.thread orelse return false;
        if (!arrivals.is_done.load(.acquire)) return false;
        thread.join();
        arrivals.thread = null;
        return true;
    }

    pub fn forget(arrivals: *Arrivals) void {
        const gpa = arrivals.inbox.gpa;
        for (arrivals.files.items) |*file| {
            gpa.free(file.place);
            gpa.free(file.text);
        }
        arrivals.files.clearAndFree(gpa);
        gpa.free(arrivals.folder);
        arrivals.folder = &.{};
        arrivals.left_out = 0;
    }

    pub fn stop(arrivals: *Arrivals) void {
        arrivals.is_ending.store(true, .release);
        if (arrivals.thread) |thread| thread.join();
        arrivals.thread = null;
        arrivals.forget();
    }
};

/// Something that is no file is not even opened: a pipe would wait for whoever writes in it.
fn read_text(io: std.Io, gpa: Allocator, place: []const u8) ![]u8 {
    comptime std.debug.assert(session_zig.source_max == 1 << 20);
    const cwd = std.Io.Dir.cwd();
    switch ((try cwd.statFile(io, place, .{})).kind) {
        .file => {},
        .directory => return error.IsFolder,
        else => return error.IsNoFile,
    }
    const text = try cwd.readFileAlloc(io, place, gpa, .limited(session_zig.source_max + 1));
    errdefer gpa.free(text);
    if (!std.unicode.utf8ValidateSlice(text) or std.mem.findScalar(u8, text, 0) != null) return error.IsNoText;
    return text;
}

const testing = std.testing;

test "files are read in a thread, and what is no text says so" {
    const gpa = testing.allocator;
    var own = testing.tmpDir(.{});
    defer own.cleanup();
    const large = try gpa.alloc(u8, session_zig.source_max + 1);
    defer gpa.free(large);
    @memset(large, 'a');
    try own.dir.writeFile(testing.io, .{ .sub_path = "ñ.py", .data = "a = 'ñ'\n" });
    try own.dir.writeFile(testing.io, .{ .sub_path = "photo.png", .data = "\x89PNG\x00" });
    try own.dir.writeFile(testing.io, .{ .sub_path = "exact.txt", .data = large[1..] });
    try own.dir.writeFile(testing.io, .{ .sub_path = "large.txt", .data = large });
    try own.dir.createDirPath(testing.io, "folder");
    var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = room[0..try own.dir.realPathFile(testing.io, ".", &room)];
    var places: std.ArrayList(u8) = .empty;
    defer places.deinit(gpa);
    const names = [_][]const u8{ "ñ.py", "photo.png", "exact.txt", "large.txt", "folder", "nothing" };
    for (names) |name| try places.print(gpa, "{s}/{s}\x00", .{ root, name });
    var inbox: net.Inbox = .{ .gpa = gpa };
    defer inbox.deinit();
    var arrivals: Arrivals = .{ .io = testing.io, .inbox = &inbox };
    defer arrivals.stop();
    try arrivals.start(std.mem.tokenizeScalar(u8, places.items, 0), "lib", 3);
    try testing.expectError(error.OthersAreComing, arrivals.start(std.mem.tokenizeScalar(u8, places.items, 0), "", 3));
    const end_ms = net.now_ms() + 5000;
    while (!arrivals.are_here()) {
        if (net.now_ms() > end_ms) return error.TooLate;
        _ = std.c.poll(undefined, 0, 1);
    }
    try testing.expectEqualStrings("a = 'ñ'\n", arrivals.files.items[0].text);
    try testing.expectEqual(session_zig.source_max, arrivals.files.items[2].text.len);
    const failures = [_]?[]const u8{ null, "it is not a text", null, "it is larger than 1 MiB", "it is a folder", "it cannot be read" };
    for (failures, arrivals.files.items, names) |failure, *file, name| {
        try testing.expectEqualDeep(failure, file.failure);
        try testing.expectEqualStrings(name, file.name());
    }
    try testing.expectEqualStrings("lib", arrivals.folder);
    // Once, and then others may come.
    try testing.expect(!arrivals.are_here());
    arrivals.forget();
    try arrivals.start(std.mem.tokenizeScalar(u8, "", 0), "", 3);
    try testing.expectEqual(null, arrivals.thread);
}
