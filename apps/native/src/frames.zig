//! The frames of a WebSocket, as a client writes and reads them (RFC 6455). It moves no bytes: it takes
//! what came from a socket and says which messages are whole.
const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Kind = enum(u4) { more = 0, text = 1, binary = 2, close = 8, ping = 9, pong = 10, _ };

const magic = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11";
pub const key_bytes = 24;

/// A key for the handshake, from 16 bytes at random.
pub fn key_of(random: [16]u8) [key_bytes]u8 {
    var key: [key_bytes]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&key, &random);
    return key;
}

/// What the server has to answer to a key.
pub fn accept_of(key: []const u8) [28]u8 {
    var hash: std.crypto.hash.Sha1 = .init(.{});
    hash.update(key);
    hash.update(magic);
    var digest: [20]u8 = undefined;
    hash.final(&digest);
    var accept: [28]u8 = undefined;
    _ = std.base64.standard.Encoder.encode(&accept, &digest);
    return accept;
}

/// Writes a whole message. What a client says always goes with a mask.
pub fn write(gpa: Allocator, out: *std.ArrayList(u8), kind: Kind, bytes: []const u8, mask: [4]u8) !void {
    try out.ensureUnusedCapacity(gpa, bytes.len + 14);
    out.appendAssumeCapacity(0x80 | @as(u8, @backingInt(kind)));
    if (bytes.len < 126) {
        out.appendAssumeCapacity(0x80 | @as(u8, @intCast(bytes.len)));
    } else if (bytes.len <= std.math.maxInt(u16)) {
        out.appendAssumeCapacity(0x80 | 126);
        var size: [2]u8 = undefined;
        std.mem.writeInt(u16, &size, @intCast(bytes.len), .big);
        out.appendSliceAssumeCapacity(&size);
    } else {
        out.appendAssumeCapacity(0x80 | 127);
        var size: [8]u8 = undefined;
        std.mem.writeInt(u64, &size, bytes.len, .big);
        out.appendSliceAssumeCapacity(&size);
    }
    out.appendSliceAssumeCapacity(&mask);
    for (bytes, 0..) |byte, index| out.appendAssumeCapacity(byte ^ mask[index % 4]);
}

pub const Message = struct { kind: Kind, bytes: []const u8 };

/// Puts together what a server says. The bytes of a message are there until the next call.
pub const Reader = struct {
    gpa: Allocator,
    bytes_max: usize = 64 << 20,
    room: std.ArrayList(u8) = .empty,
    /// What was already given of `room`.
    used: usize = 0,
    /// A message that came in several frames.
    whole: std.ArrayList(u8) = .empty,
    kind: ?Kind = null,
    is_given: bool = false,

    pub fn deinit(reader: *Reader) void {
        reader.room.deinit(reader.gpa);
        reader.whole.deinit(reader.gpa);
    }

    pub fn add(reader: *Reader, bytes: []const u8) !void {
        if (reader.used > 0) {
            const rest = reader.room.items.len - reader.used;
            std.mem.copyForwards(u8, reader.room.items[0..rest], reader.room.items[reader.used..]);
            reader.room.shrinkRetainingCapacity(rest);
            reader.used = 0;
        }
        try reader.room.appendSlice(reader.gpa, bytes);
    }

    /// The next message that is whole, or null until more comes.
    pub fn next(reader: *Reader) !?Message {
        if (reader.is_given) {
            reader.whole.clearRetainingCapacity();
            reader.is_given = false;
        }
        while (true) {
            const bytes = reader.room.items[reader.used..];
            if (bytes.len < 2) return null;
            const is_last = bytes[0] & 0x80 != 0;
            // No extension was asked for, and a server never masks.
            if (bytes[0] & 0x70 != 0 or bytes[1] & 0x80 != 0) return error.WrongFrame;
            const kind: Kind = @fromBackingInt(@as(u4, @truncate(bytes[0])));
            var head: usize = 2;
            var size: u64 = bytes[1];
            if (size == 126) {
                if (bytes.len < 4) return null;
                size = std.mem.readInt(u16, bytes[2..4], .big);
                head = 4;
            } else if (size == 127) {
                if (bytes.len < 10) return null;
                size = std.mem.readInt(u64, bytes[2..10], .big);
                head = 10;
            }
            if (size > reader.bytes_max) return error.TooLong;
            if (bytes.len - head < size) return null;
            const part = bytes[head..][0..@intCast(size)];
            reader.used += head + part.len;
            switch (kind) {
                .close, .ping, .pong => {
                    if (!is_last or part.len > 125) return error.WrongFrame;
                    return .{ .kind = kind, .bytes = part };
                },
                .text, .binary => {
                    if (reader.kind != null) return error.WrongFrame;
                    if (is_last) return .{ .kind = kind, .bytes = part };
                    reader.kind = kind;
                    try reader.whole.appendSlice(reader.gpa, part);
                },
                .more => {
                    const first = reader.kind orelse return error.WrongFrame;
                    if (reader.whole.items.len + part.len > reader.bytes_max) return error.TooLong;
                    try reader.whole.appendSlice(reader.gpa, part);
                    if (!is_last) continue;
                    reader.kind = null;
                    reader.is_given = true;
                    return .{ .kind = first, .bytes = reader.whole.items };
                },
                _ => return error.WrongFrame,
            }
        }
    }
};

/// The number that a server closes with, or 1005 if it gave none.
pub fn code_of(bytes: []const u8) u16 {
    return if (bytes.len < 2) 1005 else std.mem.readInt(u16, bytes[0..2], .big);
}

const testing = std.testing;

test "the answer to a key is the one of the RFC" {
    try testing.expectEqualStrings("s3pPLMBiTxaQ9kYGzzhZRbK+xOo=", &accept_of("dGhlIHNhbXBsZSBub25jZQ=="));
}

/// As a server would write it.
fn give(reader: *Reader, first: u8, bytes: []const u8) !void {
    try reader.add(&.{first});
    if (bytes.len < 126) try reader.add(&.{@intCast(bytes.len)}) else {
        var size: [3]u8 = .{ 126, 0, 0 };
        std.mem.writeInt(u16, size[1..3], @intCast(bytes.len), .big);
        try reader.add(&size);
    }
    try reader.add(bytes);
}

test "a message in parts, with a ping in the middle, one byte at a time" {
    var all: Reader = .{ .gpa = testing.allocator };
    defer all.deinit();
    try give(&all, 0x01, "one ");
    try give(&all, 0x89, "are you there");
    try give(&all, 0x80, "two");
    const wire = try testing.allocator.dupe(u8, all.room.items);
    defer testing.allocator.free(wire);
    var reader: Reader = .{ .gpa = testing.allocator };
    defer reader.deinit();
    var seen: [2]Kind = undefined;
    var count: usize = 0;
    for (wire) |byte| {
        try reader.add(&.{byte});
        while (try reader.next()) |message| : (count += 1) {
            seen[count] = message.kind;
            try testing.expectEqualStrings(if (count == 0) "are you there" else "one two", message.bytes);
        }
    }
    try testing.expectEqual(2, count);
    try testing.expectEqualSlices(Kind, &.{ .ping, .text }, &seen);
}

test "what a client writes has its size and its mask" {
    const gpa = testing.allocator;
    for ([_]usize{ 0, 5, 125, 126, 65_535, 65_536 }) |size| {
        const text = try gpa.alloc(u8, size);
        defer gpa.free(text);
        for (text, 0..) |*one, index| one.* = @truncate(index *% 7);
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        const mask: [4]u8 = .{ 1, 2, 3, 250 };
        try write(gpa, &out, .text, text, mask);
        const head: usize = if (size < 126) 2 else if (size < 65_536) 4 else 10;
        try testing.expectEqual(head + 4 + size, out.items.len);
        try testing.expectEqual(0x81, out.items[0]);
        try testing.expect(out.items[1] & 0x80 != 0);
        for (out.items[head + 4 ..], text, 0..) |sent, one, index| try testing.expectEqual(one, sent ^ mask[index % 4]);
    }
}

test "what breaks the rules is refused" {
    const gpa = testing.allocator;
    const wrong = [_][]const u8{
        &.{ 0x81, 0x80, 0, 0, 0, 0 }, // With a mask.
        &.{ 0xC1, 0 }, // With an extension.
        &.{ 0x80, 0 }, // Goes on with nothing.
        &.{ 0x09, 0 }, // A ping in parts.
        &.{ 0x83, 0 }, // A kind that is not there.
        &.{ 0x82, 127, 1, 0, 0, 0, 0, 0, 0, 0 }, // Longer than any memory.
    };
    for (wrong) |bytes| {
        var reader: Reader = .{ .gpa = gpa };
        defer reader.deinit();
        try reader.add(bytes);
        try testing.expect(if (reader.next()) |_| false else |_| true);
    }
}
