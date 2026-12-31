//! The arguments of the function that somebody is calling, while they are written.
const std = @import("std");
const c = @import("blinky");
const model_zig = @import("model.zig");
const server_zig = @import("server.zig");
const Model = model_zig.Model;
const Server = server_zig.Server;
const piece_of = server_zig.piece_of;
const text_of = server_zig.text_of;
const sized = model_zig.sized;
const gpa = std.heap.c_allocator;

const signatures_max = 64;

pub const Arguments = struct {
    signatures: ?*c.blk_signatures = null,
    /// The last question of the core that was asked to the server, and its number there.
    asked: u32 = 0,
    request: u32 = 0,
    /// The ways to call the function, one after another, and where each one ends.
    text: std.ArrayList(u8) = .empty,
    ends: std.ArrayList(u32) = .empty,
    /// The argument that goes now, in the way that the server says that is the best.
    best: u32 = 0,
    now: [2]u32 = .{ 0, 0 },

    pub fn create(arguments: *Arguments, model: *Model) !void {
        var options = sized(c.blk_signatures_options);
        options.flags = c.BLK_SIGNATURES_AUTOMATIC | c.BLK_SIGNATURES_CYCLE;
        options.allocator = model_zig.allocator;
        options.editor = model.editor;
        try model_zig.check(c.blk_signatures_create(&options, &arguments.signatures));
    }

    pub fn destroy(arguments: *Arguments) void {
        if (arguments.signatures) |signatures| c.blk_signatures_destroy(signatures);
        arguments.text.deinit(gpa);
        arguments.ends.deinit(gpa);
        arguments.* = .{};
    }

    pub fn letters_set(arguments: *Arguments, server: *const Server) void {
        const letters = piece_of(server.signature_letters.items);
        const again = piece_of(server.signature_again.items);
        _ = c.blk_signatures_letters_set(arguments.signatures, letters, again);
    }

    pub fn state(arguments: *const Arguments) c.blk_signatures_state {
        var found = sized(c.blk_signatures_state);
        _ = c.blk_signatures_state_get(arguments.signatures, &found);
        return found;
    }

    /// Asks for what the core wants, after anything that the editor did.
    pub fn ask(arguments: *Arguments, model: *Model) void {
        const wanted = arguments.state();
        if (wanted.request == 0 or wanted.request == arguments.asked) return;
        // The server is not told of the text yet. `end_late` asks.
        if (model.help.late != null) return;
        arguments.asked = wanted.request;
        var place: u64 = 0;
        const text = c.blk_document_text(model.document);
        const position: c.blk_position = .{ .line = wanted.line, .column = wanted.unit };
        _ = c.blk_text_position_find(text, position, c.BLK_ENCODING_UTF16, &place);
        var room: [160]u8 = undefined;
        var question = sized(c.blk_lsp_question);
        question.method = c.BLK_LSP_TEXT_DOCUMENT_SIGNATURE_HELP;
        question.start = place;
        question.end = place;
        question.json = piece_of(context_of(&wanted, &room));
        arguments.request = model.help.ask_question(&question);
        if (arguments.request == 0) arguments.close();
    }

    fn context_of(wanted: *const c.blk_signatures_state, room: []u8) []const u8 {
        var letter: [40]u8 = undefined;
        const is_letter = wanted.cause == c.BLK_SIGNATURES_LETTER and wanted.letter >= ' ' and
            wanted.letter < 0x7F and wanted.letter != '"' and wanted.letter != '\\';
        const cause = if (is_letter) std.fmt.bufPrint(&letter, ",\"triggerCharacter\":\"{c}\"", .{
            @as(u8, @intCast(wanted.letter)),
        }) catch unreachable else "";
        const kind: u32 = if (is_letter) wanted.cause else if (wanted.cause == c.BLK_SIGNATURES_INVOKED) 1 else 3;
        return std.fmt.bufPrint(room, "\"context\":{{\"triggerKind\":{d},\"isRetrigger\":{}{s}}}", .{
            kind, wanted.is_again == 1, cause,
        }) catch unreachable;
    }

    /// Without any answer they are closed.
    pub fn close(arguments: *Arguments) void {
        arguments.request = 0;
        _ = c.blk_signatures_answer(arguments.signatures, arguments.asked, 0, 0);
    }

    pub fn read(arguments: *Arguments, lsp: ?*const c.blk_lsp, value: u32) !void {
        arguments.request = 0;
        errdefer arguments.close();
        arguments.text.clearRetainingCapacity();
        arguments.ends.clearRetainingCapacity();
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = lsp;
        from.value = value;
        var found = sized(c.blk_lsp_signatures);
        if (c.blk_lsp_signatures_get(&from, &found) != c.BLK_OK or found.count == 0) {
            return arguments.close();
        }
        var list = sized(c.blk_lsp_value);
        try model_zig.check(c.blk_lsp_value_get(lsp, c.blk_lsp_value_of(lsp, value, "signatures"), &list));
        var next = list.first;
        for (0..@min(found.count, signatures_max)) |_| {
            var one = sized(c.blk_lsp_value);
            try model_zig.check(c.blk_lsp_value_get(lsp, next, &one));
            try arguments.text.appendSlice(gpa, label_of(lsp, next));
            try arguments.ends.append(gpa, @intCast(arguments.text.items.len));
            next = one.next;
        }
        arguments.best = @min(found.active, arguments.ends.items.len - 1);
        arguments.now = part_of(lsp, found.parameter, arguments.way(arguments.best));
        const count: u32 = @intCast(arguments.ends.items.len);
        _ = c.blk_signatures_answer(arguments.signatures, arguments.asked, count, arguments.best);
    }

    /// One of the ways to call it.
    pub fn way(arguments: *const Arguments, index: u32) []const u8 {
        const start = if (index == 0) 0 else arguments.ends.items[index - 1];
        return arguments.text.items[start..arguments.ends.items[index]];
    }
};

fn label_of(lsp: ?*const c.blk_lsp, value: u32) []const u8 {
    var label = sized(c.blk_lsp_value);
    const result = c.blk_lsp_value_get(lsp, c.blk_lsp_value_of(lsp, value, "label"), &label);
    return if (result == c.BLK_OK and label.kind == c.BLK_LSP_KIND_TEXT) text_of(label.text) else "";
}

/// The bytes of an argument: a server says its name, or the units of UTF-16 where it is.
fn part_of(lsp: ?*const c.blk_lsp, parameter: u32, whole: []const u8) [2]u32 {
    if (parameter == c.BLK_LSP_NONE) return .{ 0, 0 };
    const name = label_of(lsp, parameter);
    if (name.len > 0) {
        const start = std.mem.find(u8, whole, name) orelse return .{ 0, 0 };
        return .{ @intCast(start), @intCast(start + name.len) };
    }
    var places = sized(c.blk_lsp_value);
    const label = c.blk_lsp_value_of(lsp, parameter, "label");
    if (c.blk_lsp_value_get(lsp, label, &places) != c.BLK_OK) return .{ 0, 0 };
    if (places.kind != c.BLK_LSP_KIND_LIST or places.count != 2) return .{ 0, 0 };
    var first = sized(c.blk_lsp_value);
    if (c.blk_lsp_value_get(lsp, places.first, &first) != c.BLK_OK) return .{ 0, 0 };
    var units: [2]i64 = .{ 0, 0 };
    _ = c.blk_lsp_value_integer(lsp, places.first, &units[0]);
    _ = c.blk_lsp_value_integer(lsp, first.next, &units[1]);
    const start = byte_of(whole, units[0]);
    return .{ start, @max(start, byte_of(whole, units[1])) };
}

/// The byte where a unit of UTF-16 is, or the end.
fn byte_of(text: []const u8, unit: i64) u32 {
    var at: usize = 0;
    var units: i64 = 0;
    while (at < text.len and units < unit) {
        const size = std.unicode.utf8ByteSequenceLength(text[at]) catch 1;
        units += if (size == 4) 2 else 1;
        at += size;
    }
    return @intCast(@min(at, text.len));
}

test "the byte of a unit of UTF-16" {
    try std.testing.expectEqual(0, byte_of("añ👍b", 0));
    try std.testing.expectEqual(3, byte_of("añ👍b", 2));
    try std.testing.expectEqual(7, byte_of("añ👍b", 4));
    try std.testing.expectEqual(8, byte_of("añ👍b", 90));
}
