//! A loop condition naming a comptime integer no 128-bit integer holds:
//! the loop marker (and an auto probe on it) must still compile.
const std = @import("std");

pub fn main() !void {
    const limit = 1;
    while (limit > 0) : (@trap()) {
        std.debug.print("ok\n", .{});
        break;
    }
    const big = 1 << 200;
    while (big > 0) : (@trap()) {
        std.debug.print("big\n", .{});
        break;
    }
    const huge = -(1 << 130);
    var countdown: u8 = 2;
    while (huge < 0 and countdown > 0) {
        std.debug.print("huge\n", .{});
        countdown -= 1;
    }
}
