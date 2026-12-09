//! MYP-868: an assignment of `undefined` or of fresh allocations must not
//! be re-probed; rendering either reads garbage pointers.
const std = @import("std");

pub fn main() !void {
    var name: []const u8 = "ana";
    std.debug.print("{s}\n", .{name});
    name = undefined;
    name = (undefined);
    const gpa = std.heap.page_allocator;
    var keys: [][]const u8 = undefined;
    keys = try gpa.alloc([]const u8, 4);
    defer gpa.free(keys);
    for (keys) |*key| key.* = "kept";
    name = keys[0];
    std.debug.print("{s}\n", .{name});
}
