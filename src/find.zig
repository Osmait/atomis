//! The box of find: what it searches, and what it does to the editor. `page.zig` draws it.
const std = @import("std");
const c = @import("blinky");
const model_zig = @import("model.zig");
const Model = model_zig.Model;
const sized = model_zig.sized;

/// Of what is searched, and of what is written instead.
pub const bytes_max = 4_096;
/// Less than half a millisecond of a frame.
const work_in_frame = 10_000;
const work_whole = 1 << 30;

pub const look_match = 1;
pub const look_current = 2;
pub const look_scope = 3;

pub const Find = struct {
    finding: ?*c.blk_finding = null,
    is_open: bool = false,
    is_busy: bool = false,
    /// Somebody edited since it searched.
    is_stale: bool = false,
    flags: u32 = 0,

    pub fn create(find: *Find, model: *Model) !void {
        var options = sized(c.blk_finding_options);
        options.text_bytes_max = bytes_max;
        options.allocator = model_zig.allocator;
        options.selections_max = model_zig.cursors_max;
        const paint: u16 = c.BLK_PAINT_BACK | c.BLK_PAINT_RULER;
        options.looks.match = .{ .look = look_match, .paint = paint };
        options.looks.current = .{ .look = look_current, .order = 1, .paint = paint };
        options.looks.scope = .{
            .look = look_scope,
            .order = -1,
            .paint = c.BLK_PAINT_BACK,
            .flags = c.BLK_DECORATION_WHOLE_LINE,
        };
        try model_zig.check(c.blk_finding_create(&options, &find.finding));
        c.blk_view_finding_set(model.view, find.finding);
    }

    /// After the view, or before it with `blk_view_finding_set`.
    pub fn destroy(find: *Find) void {
        if (find.finding) |finding| c.blk_finding_destroy(finding);
        find.* = .{};
    }

    /// What the box takes from the editor when it opens: the selection, or the word at the cursor.
    pub fn seed(find: *const Find, model: *Model, room: []u8) ?[]const u8 {
        const flags: u32 = if (find.has(c.BLK_FINDING_REGEX)) c.BLK_SEED_REGEX else 0;
        var size: u32 = 0;
        const result = c.blk_editor_seed(model.editor, flags, room.ptr, @intCast(room.len), &size);
        return if (result == c.BLK_OK) room[0..size] else null;
    }

    pub fn open(find: *Find, model: *Model) bool {
        if (find.is_open) return true;
        if (c.blk_finding_open(find.finding, model.editor) != c.BLK_OK) return false;
        find.is_open = true;
        find.is_stale = false;
        return true;
    }

    pub fn close(find: *Find) void {
        if (!find.is_open) return;
        find.finish();
        c.blk_finding_close(find.finding);
        find.is_open = false;
    }

    pub fn has(find: *const Find, flag: u32) bool {
        return find.flags & flag != 0;
    }

    /// What is written in the box now. While somebody writes, the cursor goes to the first match.
    pub fn ask(find: *Find, text: []const u8, replacement: []const u8, is_moving: bool) void {
        if (!find.is_open) return;
        find.finish();
        var asked = sized(c.blk_finding_asked);
        asked.flags = find.flags | c.BLK_FINDING_LOOPING;
        if (is_moving) asked.flags |= c.BLK_FINDING_MOVING;
        asked.text = .{ .text = text.ptr, .text_bytes = text.len };
        asked.replacement = .{ .text = replacement.ptr, .text_bytes = replacement.len };
        find.is_busy = c.blk_finding_change(find.finding, &asked) == c.BLK_OK;
    }

    /// Nobody else edits until all is replaced, so that one ends here.
    pub fn do(find: *Find, model: *Model, command: u32) bool {
        if (!find.is_open) return false;
        find.finish();
        if (!find.start(command)) return false;
        const replaces_all = command == c.BLK_FINDING_REPLACE_ALL;
        if (!replaces_all and command != c.BLK_FINDING_REPLACE) return true;
        find.finish();
        const missing = find.state().missing_bytes;
        // It is all or nothing, so it starts again once there is room.
        if (missing == 0 or !model.reserve(missing * 2)) return true;
        if (find.start(command)) find.finish();
        return true;
    }

    fn start(find: *Find, command: u32) bool {
        find.is_busy = c.blk_finding_do(find.finding, command, 0) == c.BLK_OK;
        return find.is_busy;
    }

    /// Only in the selection, or in all the text again.
    pub fn scope(find: *Find) void {
        if (!find.is_open) return;
        find.finish();
        const flags: u32 = c.BLK_FINDING_MOVING;
        const result = if (find.state().flags & c.BLK_FINDING_HAS_SCOPES != 0)
            c.blk_finding_scopes_set(find.finding, null, 0, flags)
        else
            c.blk_finding_scopes_take(find.finding, flags | c.BLK_FINDING_TRIMMED);
        find.is_busy = result == c.BLK_OK;
    }

    /// After a command of the editor that is not of the box.
    pub fn follow(find: *Find, is_edited: bool) void {
        if (!find.is_open) return;
        _ = c.blk_finding_moved(find.finding);
        if (is_edited) find.is_stale = true;
    }

    /// The part of a frame. True if there is more to do in the next one.
    pub fn step(find: *Find) bool {
        if (!find.is_open) return false;
        if (find.is_busy) {
            find.is_busy = c.blk_finding_step(find.finding, work_in_frame) == 0;
        } else if (find.is_stale) {
            find.is_stale = false;
            _ = find.start(c.BLK_FINDING_SEARCH);
        }
        return find.is_busy or find.is_stale;
    }

    pub fn finish(find: *Find) void {
        while (find.is_busy) {
            find.is_busy = c.blk_finding_step(find.finding, work_whole) == 0;
        }
    }

    pub fn state(find: *const Find) c.blk_finding_state {
        var found = sized(c.blk_finding_state);
        _ = c.blk_finding_get(find.finding, &found);
        return found;
    }
};
