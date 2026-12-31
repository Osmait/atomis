const std = @import("std");

test "the allocator, the environment and the io of the tests are there" {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(std.testing.allocator);
    try list.appendSlice(std.testing.allocator, "atomis");
    try std.testing.expectEqualStrings("atomis", list.items);
    const now = std.Io.Timestamp.now(std.testing.io, .awake);
    try std.testing.expect(now.durationTo(now).toNanoseconds() == 0);
    _ = std.testing.environ;
}

test "a test that is skipped does not fail the others" {
    return error.SkipZigTest;
}
