// A program that also runs its main at comptime: the flush the
// instrumenter defers at the top of main must not read run-time state
// there.
const std = @import("std");

pub fn main() void {
    var total: u32 = 0;
    for (0..3) |i| {
        const step: u32 = @intCast(i);
        total += step;
    }
    _ = &total;
}

comptime {
    main();
}
