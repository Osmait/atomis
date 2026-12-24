//! Where the tests with the real server of Atomis write: preferences, workspaces, sessions and a cache of
//! their own, in a folder of the build. Nothing here touches the ones of who uses the computer.
const std = @import("std");
const paths = @import("test_server");
const testing = std.testing;
const gpa = testing.allocator;
const io = testing.io;

pub const server = paths.server;

/// The environment of this process, with the places of the test.
pub fn environment(name: []const u8) !std.process.Environ.Map {
    var names = try testing.environ.createMap(gpa);
    errdefer names.deinit();
    const here = try std.process.currentPathAlloc(io, gpa);
    defer gpa.free(here);
    const root = try std.fs.path.join(gpa, &.{ here, paths.scratch, name });
    defer gpa.free(root);
    std.Io.Dir.cwd().deleteTree(io, root) catch {};
    const places = [_][2][]const u8{
        .{ "TMPDIR", "tmp" },
        .{ "ATOMIS_WORKSPACES", "workspaces" },
        .{ "XDG_DATA_HOME", "data" },
        .{ "ATOMIS_GPUZI_STATE", "state" },
    };
    for (places) |place| {
        const path = try std.fs.path.join(gpa, &.{ root, place[1] });
        defer gpa.free(path);
        try std.Io.Dir.cwd().createDirPath(io, path);
        try names.put(place[0], path);
    }
    const preferences = try std.fs.path.join(gpa, &.{ root, "preferences.json" });
    defer gpa.free(preferences);
    try names.put("ATOMIS_PREFERENCES", preferences);
    // The server reads its scripts from the folder of Atomis, which is not ours to write in.
    try names.put("PYTHONDONTWRITEBYTECODE", "1");
    // What the compilers keep stays between two tests, as it is slow to make.
    const cache = try std.fs.path.join(gpa, &.{ here, paths.scratch, "toolchains" });
    defer gpa.free(cache);
    try names.put("ATOMIS_TOOLCHAIN_CACHE", cache);
    return names;
}

/// Whether this process has the tests of a group. The build starts one for each.
pub fn takes(group: []const u8) !void {
    var names = try testing.environ.createMap(gpa);
    defer names.deinit();
    if (!std.mem.eql(u8, names.get("ATOMIS_TEST_GROUP") orelse "", group)) return error.SkipZigTest;
}
