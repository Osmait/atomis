//! The files of a project by their paths: which names are good, the rows of the tree, and the tabs.
const std = @import("std");
const Allocator = std.mem.Allocator;

const bytes_max = 240;
pub const files_max = 64;

/// The rules of the server, and two signs more that would cut an address.
pub fn is_good(path: []const u8) bool {
    if (path.len == 0 or path.len > bytes_max or path[0] == '/') return false;
    for (path) |letter| if (letter < 0x20 or std.mem.findScalar(u8, "\\#?", letter) != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return false;
    }
    return std.unicode.utf8ValidateSlice(path);
}

pub const Conflict = union(enum) {
    /// This one is there already, maybe with other capitals.
    there: []const u8,
    /// The path is a folder of others.
    folder,
    /// This file is where the path needs a folder.
    file: []const u8,
};

fn is_inside(path: []const u8, folder: []const u8) bool {
    return path.len > folder.len and path[folder.len] == '/' and std.ascii.eqlIgnoreCase(path[0..folder.len], folder);
}

/// Why a new file cannot have a name. `renamed` is the one that is changing its own.
pub fn conflict_of(files: []const []const u8, path: []const u8, renamed: ?[]const u8) ?Conflict {
    for (files) |other| {
        const is_own = if (renamed) |name| std.mem.eql(u8, name, other) else false;
        if (std.ascii.eqlIgnoreCase(other, path) and !is_own) return .{ .there = other };
        if (is_inside(other, path)) return .folder;
        if (is_inside(path, other)) return .{ .file = other };
    }
    return null;
}

/// What a path has after a folder: nothing for the folder itself, and null for what is not of it. The
/// capitals count here, because the tree has a row for each of `lib` and `Lib`.
fn rest_in(path: []const u8, folder: []const u8) ?[]const u8 {
    if (!std.mem.startsWith(u8, path, folder)) return null;
    const rest = path[folder.len..];
    return if (rest.len == 0 or rest[0] == '/') rest else null;
}

pub fn is_of(path: []const u8, folder: []const u8) bool {
    return rest_in(path, folder) != null;
}

/// The path of something when its folder has another name. The caller frees it.
pub fn moved(gpa: Allocator, path: []const u8, folder: []const u8, other: []const u8) ![]u8 {
    return std.mem.concat(gpa, u8, &.{ other, rest_in(path, folder).? });
}

/// Why a folder cannot have another name. `made` are the folders without files. Other capitals are the
/// same folder on the disk of a Mac, and two folders do not become one.
pub fn conflict_of_folder(files: []const []const u8, made: []const []const u8, folder: []const u8, other: []const u8) ?Conflict {
    if (std.ascii.eqlIgnoreCase(folder, other)) return .{ .there = folder };
    for ([_][]const []const u8{ files, made }, 0..) |list, kind| for (list) |one| {
        if (is_of(one, folder)) continue;
        if (std.ascii.eqlIgnoreCase(one, other) or is_inside(one, other)) return .{ .there = other };
        if (kind == 0 and is_inside(other, one)) return .{ .file = one };
    };
    return null;
}

fn parent_of(path: []const u8) []const u8 {
    return path[0 .. std.mem.findScalarLast(u8, path, '/') orelse 0];
}

pub const Row = struct {
    path: []const u8,
    depth: u32,
    is_folder: bool = false,
    is_closed: bool = false,
    fails: u32 = 0,

    pub fn name(row: Row) []const u8 {
        return std.fs.path.basename(row.path);
    }
};

/// How many tests of a file fail.
pub const Fails = struct { path: []const u8, count: u32 };

/// The rows of the tree, folders first. A folder is there because a file is in it, or because somebody
/// just made it. The paths are parts of what is given.
pub fn rows_of(
    arena: Allocator,
    files: []const []const u8,
    folders: []const []const u8,
    closed: []const []const u8,
    fails: []const Fails,
) ![]Row {
    var all: std.ArrayList(Row) = .empty;
    var known: std.StringHashMapUnmanaged(void) = .empty;
    for ([_][]const []const u8{ files, folders }, 0..) |list, kind| for (list) |path| {
        for (path, 0..) |letter, at| {
            if (letter == '/' and !(try known.getOrPut(arena, path[0..at])).found_existing) {
                try all.append(arena, .{ .path = path[0..at], .depth = 0, .is_folder = true });
            }
        }
        const is_folder = kind == 1;
        if (is_folder and (try known.getOrPut(arena, path)).found_existing) continue;
        try all.append(arena, .{ .path = path, .depth = 0, .is_folder = is_folder });
    };
    for (all.items) |*row| {
        row.depth = @intCast(std.mem.countScalar(u8, row.path, '/'));
        for (fails) |one| {
            if (std.mem.eql(u8, one.path, row.path) or (row.is_folder and is_inside(one.path, row.path))) row.fails += one.count;
        }
        for (closed) |path| row.is_closed = row.is_closed or (row.is_folder and std.mem.eql(u8, path, row.path));
    }
    std.mem.sort(Row, all.items, {}, is_before);
    var count: usize = 0;
    for (all.items) |row| {
        const is_hidden = for (closed) |path| {
            if (is_inside(row.path, path) and known.contains(path)) break true;
        } else false;
        if (is_hidden) continue;
        all.items[count] = row;
        count += 1;
    }
    return all.items[0..count];
}

/// In each folder, first its folders and then its files.
fn is_before(_: void, left: Row, right: Row) bool {
    var at: usize = 0;
    while (true) {
        const left_end = std.mem.findScalarPos(u8, left.path, at, '/') orelse left.path.len;
        const right_end = std.mem.findScalarPos(u8, right.path, at, '/') orelse right.path.len;
        const left_part = left.path[at..left_end];
        const right_part = right.path[at..right_end];
        if (std.mem.eql(u8, left_part, right_part)) {
            if (left_end == left.path.len) return right_end < right.path.len;
            if (right_end == right.path.len) return false;
            at = left_end + 1;
            continue;
        }
        const left_folder = left_end < left.path.len or left.is_folder;
        const right_folder = right_end < right.path.len or right.is_folder;
        if (left_folder != right_folder) return left_folder;
        return switch (std.ascii.orderIgnoreCase(left_part, right_part)) {
            .lt => true,
            .gt => false,
            // The small letters go first, as in the web.
            .eq => std.mem.order(u8, left_part, right_part) == .gt,
        };
    }
}

/// The paths that a list has, each one its own. For the files, the tabs and the closed folders.
pub const List = struct {
    items: std.ArrayList([]u8) = .empty,

    pub fn deinit(list: *List, gpa: Allocator) void {
        list.clear(gpa);
        list.items.deinit(gpa);
    }

    pub fn clear(list: *List, gpa: Allocator) void {
        for (list.items.items) |one| gpa.free(one);
        list.items.clearRetainingCapacity();
    }

    pub fn find(list: *const List, path: []const u8) ?usize {
        for (list.items.items, 0..) |one, index| if (std.mem.eql(u8, one, path)) return index;
        return null;
    }

    pub fn has(list: *const List, path: []const u8) bool {
        return list.find(path) != null;
    }

    pub fn add(list: *List, gpa: Allocator, path: []const u8) !void {
        if (list.has(path)) return;
        const copy = try gpa.dupe(u8, path);
        errdefer gpa.free(copy);
        try list.items.append(gpa, copy);
    }

    pub fn remove(list: *List, gpa: Allocator, path: []const u8) void {
        if (list.find(path)) |at| gpa.free(list.items.orderedRemove(at));
    }

    pub fn rename(list: *List, gpa: Allocator, path: []const u8, other: []const u8) !void {
        const at = list.find(path) orelse return;
        const copy = try gpa.dupe(u8, other);
        gpa.free(list.items.items[at]);
        list.items.items[at] = copy;
    }

    /// A folder has another name, and all that is in it too.
    pub fn move(list: *List, gpa: Allocator, folder: []const u8, other: []const u8) !void {
        for (list.items.items) |*one| if (is_of(one.*, folder)) {
            const own = try moved(gpa, one.*, folder, other);
            gpa.free(one.*);
            one.* = own;
        };
    }

    pub fn remove_folder(list: *List, gpa: Allocator, folder: []const u8) void {
        var index = list.items.items.len;
        while (index > 0) {
            index -= 1;
            if (is_of(list.items.items[index], folder)) gpa.free(list.items.orderedRemove(index));
        }
    }

    pub fn toggle(list: *List, gpa: Allocator, path: []const u8) !void {
        if (list.has(path)) list.remove(gpa, path) else try list.add(gpa, path);
    }

    pub fn slice(list: *const List) []const []const u8 {
        return list.items.items;
    }
};

/// The tab beside another one, from the last to the first too.
pub fn tab_beside(count: usize, at: usize, is_next: bool) usize {
    if (count == 0) return 0;
    return if (is_next) (at + 1) % count else (at + count - 1) % count;
}

const testing = std.testing;

test "good and wrong names" {
    for ([_][]const u8{ "main.zig", "a/b/c.txt", "ñandú.py", ".env", "a b" }) |path| try testing.expect(is_good(path));
    for ([_][]const u8{ "", "/a", "a//b", "a/", "../a", "a/./b", "a\\b", "a\nb", "a#b", "a?b", "\xff", &@as([241]u8, @splat('x')) }) |path| {
        try testing.expect(!is_good(path));
    }
}

test "names that are taken" {
    const files = [_][]const u8{ "main.py", "lib/a.py" };
    try testing.expectEqualStrings("main.py", conflict_of(&files, "Main.py", null).?.there);
    try testing.expectEqual(null, conflict_of(&files, "Main.py", "main.py"));
    try testing.expect(conflict_of(&files, "lib", null).? == .folder);
    try testing.expectEqualStrings("main.py", conflict_of(&files, "main.py/x.py", null).?.file);
    try testing.expectEqual(null, conflict_of(&files, "library", null));
}

test "a folder with another name" {
    const files = [_][]const u8{ "main.py", "lib/a.py", "library/b.py", "Lib/c.py" };
    try testing.expectEqual(null, conflict_of_folder(&files, &.{}, "lib", "core"));
    try testing.expectEqualStrings("library", conflict_of_folder(&files, &.{}, "lib", "library").?.there);
    try testing.expectEqualStrings("Main.py", conflict_of_folder(&files, &.{}, "lib", "Main.py").?.there);
    try testing.expectEqualStrings("lib", conflict_of_folder(&files, &.{}, "lib", "LIB").?.there);
    try testing.expectEqualStrings("main.py", conflict_of_folder(&files, &.{}, "lib", "main.py/lib").?.file);
    try testing.expectEqualStrings("new", conflict_of_folder(&files, &.{"new/deep"}, "lib", "new").?.there);
    try testing.expectEqual(null, conflict_of_folder(&files, &.{"new"}, "lib", "new/lib"));
    var list: List = .{};
    defer list.deinit(testing.allocator);
    for ([_][]const u8{ "lib", "lib/deep", "library", "Lib" }) |path| try list.add(testing.allocator, path);
    try list.move(testing.allocator, "lib", "a/b");
    try testing.expectEqualDeep(&[_][]const u8{ "a/b", "a/b/deep", "library", "Lib" }, list.slice());
    list.remove_folder(testing.allocator, "a");
    try testing.expectEqualDeep(&[_][]const u8{ "library", "Lib" }, list.slice());
}

fn expect_rows(expected: []const u8, rows: []const Row) !void {
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    for (rows) |row| {
        try out.print(testing.allocator, "{[0]s: >[1]}{[2]s}{[3]s}", .{ "", row.depth, row.name(), if (row.is_folder) if (row.is_closed) "+" else "/" else "" });
        if (row.fails > 0) try out.print(testing.allocator, "!{d}", .{row.fails});
        try out.append(testing.allocator, ' ');
    }
    try testing.expectEqualStrings(expected, out.items);
}

test "the rows of the tree" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const files = [_][]const u8{ "main.zig", "b/x.zig", "a.zig", "b/c/y.zig", "B2/z.zig" };
    const fails = [_]Fails{ .{ .path = "b/c/y.zig", .count = 2 }, .{ .path = "a.zig", .count = 1 } };
    try expect_rows("b/!2  c/!2   y.zig!2  x.zig B2/  z.zig new/  deep/ a.zig!1 main.zig ", try rows_of(arena.allocator(), &files, &.{"new/deep"}, &.{}, &fails));
    try expect_rows("b+!2 B2/  z.zig a.zig!1 main.zig ", try rows_of(arena.allocator(), &files, &.{}, &.{"b"}, &fails));
    // A folder that somebody made goes on as the one of its file.
    try expect_rows("b/  c/   y.zig  x.zig a.zig main.zig ", try rows_of(arena.allocator(), files[0..4], &.{"b"}, &.{}, &.{}));
}

test "the tabs go around" {
    try testing.expectEqual(0, tab_beside(3, 2, true));
    try testing.expectEqual(2, tab_beside(3, 0, false));
    try testing.expectEqual(0, tab_beside(1, 0, true));
}
