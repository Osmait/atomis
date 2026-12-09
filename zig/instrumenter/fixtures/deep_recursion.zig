//! MYP-868: probes must cost a recursive function little stack; the
//! preview and event buffers once lived in every caller's frame.
const std = @import("std");

fn depth(n: u32) u32 {
    if (n == 0) return 0;
    const below = depth(n - 1);
    const here = below + 1;
    return here;
}

fn run(result: *u32) void {
    result.* = depth(200);
}

pub fn main() !void {
    var result: u32 = 0;
    // A fixed stack, so the outcome does not depend on the rlimit the test
    // runner happens to pass down.
    (try std.Thread.spawn(.{ .stack_size = 4 * 1024 * 1024 }, run, .{&result})).join();
    if (result != 200) return error.WrongDepth;
}
