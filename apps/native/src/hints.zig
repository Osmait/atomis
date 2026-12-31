//! What a language server says of the names of a file without being asked by anybody, such as their
//! types. It is seen in the lines, and it is not in the text.
const std = @import("std");
const c = @import("blinky");
const model_zig = @import("model.zig");
const server_zig = @import("server.zig");
const Help = @import("help.zig").Help;
const Model = model_zig.Model;
const piece_of = server_zig.piece_of;
const text_of = server_zig.text_of;
const sized = model_zig.sized;
const gpa = std.heap.c_allocator;

/// How a hint is painted. The other looks are in `model.zig` and `help.zig`.
pub const look_hint = 8;
/// A file with more lines is asked about what is near the screen.
const lines_whole = 3_000;
const lines_more = 200;
const hints_max = 4_000;
/// Of one hint. A type with many parts would take the line away.
const text_max = 43;
const refused_max = 60;
/// Some time after the last key, as the server has more to do meanwhile.
pub const wait_ns = 300 * std.time.ns_per_ms;

pub const Hints = struct {
    request: u32 = 0,
    marks: std.ArrayList(c.blk_mark) = .empty,
    /// The text that the ones on the screen are of.
    version: ?u64 = null,
    edited_ns: u64 = 0,
    /// How many times in a row the server did not answer. One that is starting refuses a few.
    refused: u8 = 0,

    pub fn deinit(hints: *Hints) void {
        hints.marks.deinit(gpa);
        hints.* = .{};
    }

    /// The server is another one, or it said that they are others.
    pub fn forget(hints: *Hints) void {
        hints.request = 0;
        hints.version = null;
        hints.refused = 0;
    }

    pub fn clear(hints: *Hints, model: *Model) void {
        if (model.view) |view| for (hints.marks.items) |mark| {
            _ = c.blk_view_hint_remove(view, mark);
        };
        hints.marks.clearRetainingCapacity();
    }

    /// Whether there is something to ask as soon as nobody writes.
    pub fn is_late(hints: *const Hints, model: *const Model) bool {
        const help = &model.help;
        const server = help.server orelse return false;
        if (hints.request != 0 or !server.link.is_ready or help.document == 0) return false;
        if (c.blk_lsp_has(server.link.lsp, c.BLK_LSP_TEXT_DOCUMENT_INLAY_HINT) == 0) return false;
        const version = hints.version orelse return true;
        return version != model.document_info().version;
    }

    pub fn ask(hints: *Hints, model: *Model) void {
        if (!hints.is_late(model) or model_zig.now_ns() -| hints.edited_ns < wait_ns) return;
        var question = sized(c.blk_lsp_question);
        question.method = c.BLK_LSP_TEXT_DOCUMENT_INLAY_HINT;
        question.end = c.blk_text_end(c.blk_document_text(model.document)).byte;
        if (model.lines_count() > lines_whole) {
            var ranges: [8]c.blk_range = undefined;
            var count: u32 = 0;
            if (c.blk_view_near(model.view, lines_more, &ranges, ranges.len, &count) == c.BLK_OK and count > 0) {
                question.start = ranges[0].start;
                question.end = ranges[@min(count, ranges.len) - 1].end;
            }
        }
        hints.version = model.document_info().version;
        hints.request = model.help.ask_question(&question);
        if (hints.request == 0) hints.version = null;
    }

    /// True if the event was the answer.
    pub fn hear(hints: *Hints, model: *Model, event: *const c.blk_lsp_event) !bool {
        if (event.request == 0 or event.request != hints.request) return false;
        hints.request = 0;
        // The text is another one, or the server was busy: it is asked again.
        // rust-analyzer says null while it is, and the ones on the screen are better than none.
        const is_answer = event.kind == c.BLK_LSP_ANSWERED and !is_null(model.help.server.?.link.lsp, event.value);
        if (!is_answer or event.is_old == 1) {
            if (!is_answer) hints.refused +|= 1;
            if (hints.refused < refused_max) hints.version = null;
            return true;
        }
        hints.refused = 0;
        const room = try gpa.alloc(c.blk_lsp_item, hints_max);
        defer gpa.free(room);
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = model.help.server.?.link.lsp;
        from.text = c.blk_document_text(model.document);
        from.value = event.value;
        var count: u32 = 0;
        _ = c.blk_lsp_items_get(&from, room.ptr, hints_max, &count);
        hints.clear(model);
        try hints.marks.ensureTotalCapacity(gpa, @min(count, hints_max));
        for (room[0..@min(count, hints_max)]) |*item| {
            var text: [4 * text_max + 16]u8 = undefined;
            const label = write_label(from.lsp, item.value, &text);
            if (label.len == 0) continue;
            var place = sized(c.blk_hint_place);
            if (c.blk_editor_hint_place(model.editor, item.start, &place) != c.BLK_OK) continue;
            var hint = sized(c.blk_hint);
            hint.marks = c.BLK_MARK_END_AFTER;
            if (place.end > place.start) hint.marks |= c.BLK_MARK_COLLAPSES;
            hint.start = place.start;
            hint.end = place.end;
            hint.is_after = place.is_after;
            hint.look = look_hint;
            hint.text = piece_of(label);
            var mark: c.blk_mark = undefined;
            if (c.blk_view_hint_add(model.view, &hint, &mark) != c.BLK_OK) break;
            hints.marks.appendAssumeCapacity(mark);
        }
        return true;
    }
};

/// A label is a text, or some parts that go together.
fn write_label(lsp: ?*const c.blk_lsp, value: u32, room: []u8) []const u8 {
    var out: std.Io.Writer = .fixed(room);
    if (is_true(lsp, c.blk_lsp_value_of(lsp, value, "paddingLeft"))) out.writeByte(' ') catch {};
    var left: usize = text_max;
    var label = sized(c.blk_lsp_value);
    if (c.blk_lsp_value_get(lsp, c.blk_lsp_value_of(lsp, value, "label"), &label) != c.BLK_OK) return "";
    if (label.kind == c.BLK_LSP_KIND_TEXT) write_some(&out, text_of(label.text), &left);
    if (label.kind == c.BLK_LSP_KIND_LIST) {
        var next = label.first;
        for (0..label.count) |_| {
            var part = sized(c.blk_lsp_value);
            if (c.blk_lsp_value_get(lsp, next, &part) != c.BLK_OK) break;
            var text = sized(c.blk_lsp_value);
            if (c.blk_lsp_value_get(lsp, c.blk_lsp_value_of(lsp, next, "value"), &text) == c.BLK_OK) {
                write_some(&out, text_of(text.text), &left);
            }
            next = part.next;
        }
    }
    if (left == text_max) return "";
    if (is_true(lsp, c.blk_lsp_value_of(lsp, value, "paddingRight"))) out.writeByte(' ') catch {};
    return out.buffered();
}

/// Up to `left` letters, and then `…`. Nothing that would break the line goes in.
fn write_some(out: *std.Io.Writer, text: []const u8, left: *usize) void {
    var letters = (std.unicode.Utf8View.init(text) catch return).iterator();
    while (letters.nextCodepointSlice()) |letter| {
        if (left.* == 0) return;
        left.* -= 1;
        const shown = if (left.* == 0) "…" else if (letter[0] < ' ') " " else letter;
        out.writeAll(shown) catch return;
    }
}

pub fn is_null(lsp: ?*const c.blk_lsp, value: u32) bool {
    var found = sized(c.blk_lsp_value);
    if (c.blk_lsp_value_get(lsp, value, &found) != c.BLK_OK) return true;
    return found.kind == c.BLK_LSP_KIND_NULL;
}

fn is_true(lsp: ?*const c.blk_lsp, value: u32) bool {
    var found = sized(c.blk_lsp_value);
    if (c.blk_lsp_value_get(lsp, value, &found) != c.BLK_OK) return false;
    return found.kind == c.BLK_LSP_KIND_TRUE;
}

test "a long hint is cut" {
    var room: [200]u8 = undefined;
    var out: std.Io.Writer = .fixed(&room);
    var left: usize = 5;
    write_some(&out, ": Vec<i32>", &left);
    write_some(&out, "more", &left);
    try std.testing.expectEqualStrings(": Ve…", out.buffered());
}
