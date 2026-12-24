//! Reading a file, and writing it whole or not at all.
const std = @import("std");
const c = @import("blinky");
const Io = std.Io;
const Dir = std.Io.Dir;

const bytes_max = 1 << 30;

/// The text of a file, which is empty if it is a new one. It is for `free`.
pub fn read(io: Io, gpa: std.mem.Allocator, path: []const u8) ![]u8 {
    return Dir.cwd().readFileAlloc(io, path, gpa, .limited(bytes_max)) catch |failure| switch (failure) {
        error.FileNotFound => gpa.alloc(u8, 0),
        else => failure,
    };
}

fn target_of(io: Io, path: []const u8, room: *[Dir.max_path_bytes]u8) ![]const u8 {
    _ = Dir.cwd().readLink(io, path, room) catch return path;
    // Once it is there, it has a path.
    const target = try Dir.cwd().createFile(io, path, .{ .truncate = false });
    target.close(io);
    return room[0..try Dir.cwd().realPathFile(io, path, room)];
}

/// Writes a text beside its file, and then puts it in its place: if something fails, the old file
/// is still there. It keeps the permissions, and a link still goes to the same file.
pub fn write(io: Io, path: []const u8, text: ?*const c.blk_text, info: *const c.blk_document_info) !void {
    var room: [Dir.max_path_bytes]u8 = undefined;
    const real = if (Dir.cwd().realPathFile(io, path, &room)) |size| room[0..size] else |failure| switch (failure) {
        // A new file, or a link to one that is not there yet.
        error.FileNotFound => try target_of(io, path, &room),
        else => return failure,
    };
    var permissions: Io.File.Permissions = .default_file;
    if (Dir.cwd().statFile(io, real, .{})) |old| {
        // To take the place of a file that nobody may write would be to write it.
        try Dir.cwd().access(io, real, .{ .write = true });
        permissions = old.permissions;
    } else |failure| switch (failure) {
        error.FileNotFound => {},
        else => return failure,
    }
    var made = try Dir.cwd().createFileAtomic(io, real, .{ .permissions = permissions, .replace = true });
    defer made.deinit(io);
    var save = std.mem.zeroes(c.blk_save);
    save.size = @sizeOf(c.blk_save);
    save.newline = info.newline;
    if (info.has_mark != 0) save.flags = c.BLK_SAVE_MARK;
    var part: [65_536]u8 = undefined;
    while (true) {
        var size: u64 = 0;
        if (c.blk_text_save(text, &save, &part, part.len, &size) != c.BLK_OK) return error.Refused;
        if (size == 0) break;
        try made.file.writeStreamingAll(io, part[0..size]);
    }
    // What the process may not give to a new file is taken out of it when it is made.
    if (permissions != Io.File.Permissions.default_file) try made.file.setPermissions(io, permissions);
    // Before the name: if the power goes, the name is of the old text or of all the new one.
    try made.file.sync(io);
    try made.replace(io);
}
