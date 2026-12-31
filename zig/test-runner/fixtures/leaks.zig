const std = @import("std");

test "memory that is never freed is told" {
    _ = try std.testing.allocator.alloc(u8, 16);
}
