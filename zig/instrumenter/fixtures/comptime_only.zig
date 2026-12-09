//! MYP-868: comptime-only values (types, enum literals) can be declared in
//! a function and named by a loop condition; observing them must not turn
//! a valid program into a compile error.
const std = @import("std");

fn leadingDigits(text: []const u8) usize {
    var i: usize = 0;
    while (std.ascii.isDigit(text[i])) {
        std.debug.print("{c}\n", .{text[i]});
        i += 1;
    }
    return i;
}

pub fn main() !void {
    const x: u16 = 7;
    const T = @TypeOf(x);
    const widened: T = x + 1;
    const List = std.ArrayList(u8);
    const gpa = std.heap.page_allocator;
    var list: List = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, 'z');
    const mode = .fast;
    const Kind = enum { fast, slow };
    const kind: Kind = mode;
    std.debug.print("{d} {s} {s}\n", .{ widened, list.items, @tagName(kind) });
    if (leadingDigits("12a") != 2) return error.WrongCount;
}
