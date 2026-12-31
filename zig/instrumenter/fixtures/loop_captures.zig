//! Prints in loops whose variable the marker cannot, or must not, use.
const std = @import("std");

pub fn main() void {
    const items = [_]u8{ 1, 2 };

    // A function of a container declared in the loop: it does not see the
    // variable of the loop, be it a capture or a counter.
    for (0..2) |i| {
        const S = struct {
            fn say() void {
                std.debug.print("nested\n", .{});
                for (0..1) |own| std.debug.print("own {d}\n", .{own});
            }
        };
        S.say();
        _ = i;
    }
    var n: usize = 0;
    while (n < 2) : (n += 1) {
        const S = struct {
            fn lessThan(_: void, left: u8, right: u8) bool {
                std.debug.print("compare\n", .{});
                return left < right;
            }
        };
        var sorted = items;
        std.mem.sort(u8, &sorted, {}, S.lessThan);
    }

    // Captures that the program discards, wherever the discard is.
    for (items) |item| {
        _ = item;
        std.debug.print("tick\n", .{});
    }
    for (items, 0..) |item, at| {
        _ = item;
        _ = at;
        std.debug.print("two\n", .{});
    }
    var words = std.mem.splitScalar(u8, "a b", ' ');
    while (words.next()) |word| {
        std.debug.print("word\n", .{});
        {
            _ = word;
        }
    }
    for (items) |item| {
        _ = item; std.debug.print("one line\n", .{});
    }
    for (&items) |*item| {
        _ = item;
        std.debug.print("pointer\n", .{});
    }

    // The same name for two variables: only the first is observed.
    {
        const v: u8 = 1;
        std.debug.print("{d}\n", .{v});
    }
    for (items) |v| {
        _ = v;
    }
    for (items) |v| std.debug.print("{d}\n", .{v});
    for (items) |v| {
        _ = v; // and with a comment after it
    }
}
