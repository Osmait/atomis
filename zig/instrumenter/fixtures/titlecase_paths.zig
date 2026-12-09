//! A TitleCase path may name a type or a value; the probe on it is kept
//! and must compile either way.
const std = @import("std");

const Limits = struct {
    const Bytes: usize = 4096;
    const Max = 1 << 140;
    const List = std.ArrayList(u8);
};

pub fn main() !void {
    const Bytes = Limits.Bytes;
    const Max = Limits.Max;
    const List = Limits.List;
    const Alloc = std.mem.Allocator;
    const MakeList = std.ArrayList;
    const gpa: Alloc = std.heap.page_allocator;
    var list: List = .empty;
    defer list.deinit(gpa);
    var other: MakeList(u16) = .empty;
    defer other.deinit(gpa);
    try list.append(gpa, 'z');
    try other.append(gpa, 1);
    if (Bytes != 4096 or Max <= Bytes or list.items.len != 1) return error.Wrong;
}
