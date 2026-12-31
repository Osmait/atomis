//! Whole numbers in other bases, their bits and their bytes: for the values beside the lines and for
//! the panel that looks inside of one.
const std = @import("std");
const Language = @import("language.zig").Language;

pub const Format = enum { dec, hex, bin, oct, chr };
/// Wide enough for a `u128` and an `i128`.
pub const Number = i256;
const bits_most = 128;

/// The number that a text is, or null if it is another thing. Go writes bytes as `0x2b`.
pub fn number_of(text: []const u8) ?Number {
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    const digits = if (std.mem.startsWith(u8, trimmed, "-")) trimmed[1..] else trimmed;
    if (digits.len == 0 or !std.ascii.isDigit(digits[0]) or std.mem.findScalar(u8, digits, '_') != null) return null;
    const base: u8 = if (digits.len > 2 and digits[0] == '0') switch (digits[1]) {
        'x', 'X' => 16,
        'b', 'B' => 2,
        'o', 'O' => 8,
        else => 10,
    } else 10;
    const number = std.fmt.parseInt(Number, if (base == 10) digits else digits[2..], base) catch return null;
    return if (digits.len < trimmed.len) -number else number;
}

const c_widths = std.StaticStringMap(u16).initComptime(.{
    .{ "char", 8 },       .{ "signed char", 8 },         .{ "unsigned char", 8 }, .{ "short", 16 },
    .{ "short int", 16 }, .{ "unsigned short", 16 },     .{ "int", 32 },          .{ "unsigned int", 32 },
    .{ "unsigned", 32 },  .{ "long", 64 },               .{ "long int", 64 },     .{ "unsigned long", 64 },
    .{ "long long", 64 }, .{ "unsigned long long", 64 }, .{ "size_t", 64 },       .{ "ssize_t", 64 },
    .{ "ptrdiff_t", 64 }, .{ "bool", 8 },                .{ "_Bool", 8 },         .{ "isize", 64 },
    .{ "usize", 64 },     .{ "comptime_int", 64 },       .{ "byte", 8 },          .{ "rune", 32 },
});

/// The bits of a type of whole numbers, or null for any other type. `int` is of 64 bits in Go and of
/// 32 in C, and in Python it has no width.
pub fn bits_of(type_name: []const u8, language: ?Language) ?u16 {
    if (language == .py) return null;
    const name = std.mem.trim(u8, type_name, " ");
    if (name.len > 1 and (name[0] == 'i' or name[0] == 'u') and std.ascii.isDigit(name[1])) {
        const bits = std.fmt.parseInt(u16, name[1..], 10) catch return null;
        return if (bits >= 1 and bits <= bits_most) bits else null;
    }
    const plain = if (std.mem.startsWith(u8, name, "u")) name[1..] else name;
    if (std.mem.startsWith(u8, plain, "int")) {
        const end = if (std.mem.endsWith(u8, plain, "_t")) plain.len - 2 else plain.len;
        const width = std.meta.stringToEnum(enum { @"8", @"16", @"32", @"64" }, plain[3..@max(end, 3)]);
        if (width) |some| return switch (some) {
            .@"8" => 8,
            .@"16" => 16,
            .@"32" => 32,
            .@"64" => 64,
        };
        if (plain.len == 3 and language == .go) return 64;
    }
    return c_widths.get(name);
}

/// Whether a type of whole numbers has negative ones. False for any type that is not known.
pub fn has_sign(type_name: []const u8, language: ?Language) bool {
    if (bits_of(type_name, language) == null) return false;
    const name = std.mem.trim(u8, type_name, " ");
    for ([_][]const u8{ "size_t", "bool", "_Bool", "byte" }) |one| if (std.mem.eql(u8, name, one)) return false;
    return name[0] != 'u';
}

/// A whole number with no width, as the one of Python.
pub fn is_unbounded(type_name: []const u8, language: ?Language) bool {
    return language == .py and std.mem.eql(u8, std.mem.trim(u8, type_name, " "), "int");
}

/// The bits as a number without a sign.
fn unsigned_of(value: Number, bits: u16) Number {
    return if (value < 0) value + (@as(Number, 1) << @intCast(bits)) else value;
}

fn fits(value: Number, bits: u16) bool {
    return value >= -(@as(Number, 1) << @intCast(bits - 1)) and value < @as(Number, 1) << @intCast(bits);
}

pub const text_most = 200;

/// With its width, a negative number is its bits. Without one, or if it does not fit, it has its sign.
pub fn write(room: *[text_most]u8, value: Number, width: ?u16, format: Format) []const u8 {
    var out: std.Io.Writer = .fixed(room);
    const is_plain = width == null or !fits(value, width.?);
    const shown = if (is_plain) value else unsigned_of(value, width.?);
    const size = @abs(shown);
    if (shown < 0 and format != .dec and format != .chr) out.writeByte('-') catch {};
    switch (format) {
        .dec => out.print("{d}", .{value}) catch {},
        .hex => if (is_plain) out.print("0x{X}", .{size}) catch {} else {
            out.print("0x{[0]X:0>[1]}", .{ size, @max(1, (width.? + 3) / 4) }) catch {};
        },
        .bin => {
            var digits: [260]u8 = undefined;
            const text = std.fmt.bufPrint(&digits, "{[0]b:0>[1]}", .{ size, if (is_plain) 1 else width.? }) catch unreachable;
            out.writeAll("0b") catch {};
            for (text, 0..) |digit, index| {
                if (index > 0 and (text.len - index) % 4 == 0) out.writeByte('_') catch {};
                out.writeByte(digit) catch {};
            }
        },
        .oct => out.print("0o{o}", .{size}) catch {},
        .chr => if (shown >= 32 and shown < 127) {
            out.print("'{c}'", .{@as(u8, @intCast(shown))}) catch {};
        } else {
            if (shown < 0) out.writeByte('-') catch {};
            out.print("\\x{x}", .{size}) catch {};
        },
    }
    return out.buffered();
}

/// The first one is the highest.
pub fn bit_at(value: Number, bits: u16, index: u16) bool {
    return unsigned_of(value, bits) >> @intCast(bits - 1 - index) & 1 == 1;
}

/// With a sign, the highest bit makes it a negative number.
pub fn flip(value: Number, bits: u16, index: u16, is_signed: bool) Number {
    const flipped = unsigned_of(value, bits) ^ (@as(Number, 1) << @intCast(bits - 1 - index));
    const is_negative = is_signed and flipped >> @intCast(bits - 1) == 1;
    return if (is_negative) flipped - (@as(Number, 1) << @intCast(bits)) else flipped;
}

/// The bytes as they are in memory, the lowest one first.
pub fn byte_at(value: Number, bits: u16, index: u16) u8 {
    return @truncate(@as(u256, @bitCast(unsigned_of(value, bits))) >> @intCast(index * 8));
}

pub const Operation = struct { sign: []const u8, operand: Number };

fn operand_of(text: []const u8) ?Number {
    var room: [80]u8 = undefined;
    const trimmed = std.mem.trimEnd(u8, std.mem.trim(u8, text, " \t"), ";, ");
    if (trimmed.len == 0 or trimmed.len > room.len or trimmed[0] == '-') return null;
    const size = std.mem.replacementSize(u8, trimmed, "_", "");
    _ = std.mem.replace(u8, trimmed, "_", "", &room);
    const digits = room[0..size];
    // In C a zero at the start is of octal.
    if (digits.len > 1 and digits[0] == '0' and std.ascii.isDigit(digits[1])) {
        return std.fmt.parseInt(Number, digits, 8) catch null;
    }
    return number_of(digits);
}

/// The operation with bits of a line as `x <<= 1` or `x = x & 0b1111`, only with a number written.
pub fn operation_of(line: []const u8) ?Operation {
    const signs = [_][]const u8{ "<<", ">>", "&", "|", "^" };
    for (signs) |sign| {
        var room: [3]u8 = undefined;
        const whole = std.fmt.bufPrint(&room, "{s}=", .{sign}) catch unreachable;
        const at = std.mem.find(u8, line, whole) orelse continue;
        if (at > 0 and std.mem.findScalar(u8, "&|^<>=!", line[at - 1]) != null) continue;
        if (operand_of(line[at + whole.len ..])) |operand| return .{ .sign = sign, .operand = operand };
    }
    const equal = std.mem.findScalar(u8, line, '=') orelse return null;
    const right = std.mem.trim(u8, line[equal + 1 ..], " \t");
    var end: usize = 0;
    while (end < right.len and (std.ascii.isAlphanumeric(right[end]) or right[end] == '_' or right[end] == '.')) end += 1;
    if (end == 0) return null;
    const rest = std.mem.trimStart(u8, right[end..], " \t");
    for (signs) |sign| {
        if (!std.mem.startsWith(u8, rest, sign)) continue;
        const operand = operand_of(rest[sign.len..]) orelse return null;
        return .{ .sign = sign, .operand = operand };
    }
    return null;
}

pub fn operate(value: Number, operation: Operation, bits: u16) Number {
    const mask = (@as(Number, 1) << @intCast(bits)) - 1;
    const left = unsigned_of(value, bits);
    if (operation.sign.len == 2) {
        const by: u8 = @intCast(@min(operation.operand, bits));
        // Bits that go out of the width are lost before they are out of the number.
        return if (operation.sign[0] == '<') if (by == bits) 0 else (left << by) & mask else left >> by;
    }
    return mask & switch (operation.sign[0]) {
        '&' => left & operation.operand,
        '|' => left | operation.operand,
        else => left ^ operation.operand,
    };
}

pub const Shown = struct {
    text: []const u8,
    type_name: []const u8,
    bits: ?u16 = null,
    size: ?u64 = null,
    alignment: ?u64 = null,
    has_fields: bool = false,
};

/// What goes beside the line: a struct is its size, a whole number goes in the base that was chosen,
/// and anything else is as the program said it. An address is never a number.
pub fn show(room: *[text_most]u8, value: Shown, format: Format, language: ?Language) []const u8 {
    if (value.has_fields) if (value.size) |size| {
        const dot = std.mem.findScalarLast(u8, value.type_name, '.');
        const name = value.type_name[if (dot) |at| at + 1 else 0..];
        return std.fmt.bufPrint(room, "{s} · {d} B · align {d}", .{ name, size, value.alignment orelse 1 }) catch name;
    };
    const number = number_of(value.text) orelse return value.text;
    const width = value.bits orelse bits_of(value.type_name, language);
    if (width == null and !is_unbounded(value.type_name, language)) return value.text;
    if (width) |bits| if (bits == 0 or bits > bits_most) return value.text;
    return write(room, number, width, format);
}

const testing = std.testing;

fn expect_text(expected: []const u8, value: Number, width: ?u16, format: Format) !void {
    var room: [text_most]u8 = undefined;
    try testing.expectEqualStrings(expected, write(&room, value, width, format));
}

test "numbers in each base" {
    try expect_text("0x2A", 42, 8, .hex);
    try expect_text("0x0000002A", 42, 32, .hex);
    try expect_text("0xFF", -1, 8, .hex);
    try expect_text("0b0010_1010", 42, 8, .bin);
    try expect_text("0b101", 5, 3, .bin);
    try expect_text("0o52", 42, 8, .oct);
    try expect_text("'A'", 65, 8, .chr);
    try expect_text("\\x7", 7, 8, .chr);
    try expect_text("-1", -1, 8, .dec);
    // Without a width, or in one where it does not fit, it keeps its sign.
    try expect_text("-0x2A", -42, null, .hex);
    try expect_text("-0b10_1010", -42, null, .bin);
    try expect_text("0x12C", 300, 8, .hex);
    try expect_text("340282366920938463463374607431768211455", std.math.maxInt(u128), 128, .dec);
    try expect_text("0x" ++ @as([32]u8, @splat('F')), -1, 128, .hex);
}

test "what is a number" {
    try testing.expectEqual(-42, number_of(" -42 "));
    try testing.expectEqual(43, number_of("0x2b"));
    try testing.expectEqual(5, number_of("0b101"));
    for ([_][]const u8{ "", "-", "4.2", "1_000", "abc", "0x", "4 2", "+3" }) |text| try testing.expectEqual(null, number_of(text));
}

test "the width of a type depends on the language" {
    const Case = struct { []const u8, ?Language, ?u16 };
    for ([_]Case{
        .{ "u8", .zig, 8 },       .{ "i7", .zig, 7 },         .{ "u129", .zig, null },           .{ "usize", .rust, 64 },
        .{ "int", .go, 64 },      .{ "int", .c, 32 },         .{ "uint16_t", .c, 16 },           .{ "uint8", .go, 8 },
        .{ "int", .py, null },    .{ "rune", .go, 32 },       .{ "unsigned long long", .c, 64 }, .{ "f32", .zig, null },
        .{ "integer", .c, null }, .{ "*const u8", .c, null }, .{ "int32", .go, 32 },
    }) |case| try testing.expectEqual(case[2], bits_of(case[0], case[1]));
    try testing.expect(is_unbounded("int", .py) and !is_unbounded("int", .c));
}

test "bits and bytes" {
    try testing.expect(bit_at(-1, 8, 0) and !bit_at(1, 8, 0) and bit_at(1, 8, 7));
    try testing.expectEqual(43, flip(42, 32, 31, true));
    try testing.expectEqual(255, flip(127, 8, 0, false));
    try testing.expectEqual(-1, flip(127, 8, 0, true));
    try testing.expectEqual(-123, flip(5, 8, 0, true));
    try testing.expectEqual(-2, flip(-1, 32, 31, true));
    try testing.expectEqual(127, flip(-1, 8, 0, true));
    try testing.expectEqual(std.math.minInt(i128), flip(0, 128, 0, true));
    for ([_][]const u8{ "i8", "int", "long", "int32_t", "ssize_t", "isize", "char" }) |name| try testing.expect(has_sign(name, .c));
    for ([_][]const u8{ "u8", "unsigned", "uint32_t", "size_t", "usize", "bool", "byte", "Point" }) |name| try testing.expect(!has_sign(name, .c));
    try testing.expectEqual(0x34, byte_at(0x1234, 16, 0));
    try testing.expectEqual(0xFF, byte_at(-2, 32, 3));
}

test "operations with bits" {
    const Case = struct { []const u8, []const u8, Number };
    for ([_]Case{
        .{ "x <<= 1;", "<<", 1 },
        .{ "    flags |= 0b1000", "|", 8 },
        .{ "const y = x & 0xF0;", "&", 0xF0 },
        .{ "let z = a.b >> 2", ">>", 2 },
        .{ "m ^= 017;", "^", 15 },
        .{ "x &= 1_000", "&", 1000 },
    }) |case| {
        const found = operation_of(case[0]) orelse return error.NotFound;
        try testing.expectEqualStrings(case[1], found.sign);
        try testing.expectEqual(case[2], found.operand);
    }
    for ([_][]const u8{ "x = y", "if (a == b)", "x <= 3", "x &&= y", "x <<= n", "x = a + 1" }) |line| {
        try testing.expectEqual(null, operation_of(line));
    }
    try testing.expectEqual(0x54, operate(42, .{ .sign = "<<", .operand = 1 }, 8));
    try testing.expectEqual(0, operate(255, .{ .sign = "<<", .operand = 9_999_999_999 }, 8));
    try testing.expectEqual(0x7F, operate(-1, .{ .sign = ">>", .operand = 1 }, 8));
    try testing.expectEqual(0xF5, operate(-1, .{ .sign = "^", .operand = 10 }, 8));
}

test "what goes beside a line" {
    var room: [text_most]u8 = undefined;
    try testing.expectEqualStrings("Point · 8 B · align 4", show(&room, .{ .text = "{…}", .type_name = "main.Point", .size = 8, .alignment = 4, .has_fields = true }, .hex, .zig));
    try testing.expectEqualStrings("0x2A", show(&room, .{ .text = "42", .type_name = "u8" }, .hex, .zig));
    try testing.expectEqualStrings("0x7ffe10", show(&room, .{ .text = "0x7ffe10", .type_name = "*u8" }, .dec, .zig));
    try testing.expectEqualStrings("-0x2A", show(&room, .{ .text = "-42", .type_name = "int" }, .hex, .py));
    try testing.expectEqualStrings("\"42\"", show(&room, .{ .text = "\"42\"", .type_name = "str" }, .hex, .py));
}
