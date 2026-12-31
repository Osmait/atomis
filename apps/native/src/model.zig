//! A file with its editor, its colours and its view. All that the window asks of Blinky is here.
const std = @import("std");
const builtin = @import("builtin");
const c = @import("blinky");
const grammars = @import("blinky_grammars");
const Find = @import("find.zig").Find;
const Help = @import("help.zig").Help;
const look = @import("look.zig");

/// Units of the view in a pixel.
pub const units_per_pixel = 1_024;
pub const cursors_max = 1_000;
const tab_size_usual = 4;
/// Each one looks at some KiB of the text.
const steps_in_frame = 32;
/// More than the rows of a screen, so that few of them fall in the same place.
const letters_kept = 256;
const sticky_kept = 16;
const byte_order_mark = "\u{FEFF}";

const Letters = struct {
    stamp: u64 = 0, // Of no row.
    room: std.ArrayList(c.blk_row_letter) = .empty,
};
/// Lines that a key waits for when a command needs colours that are not there yet: some milliseconds.
/// Right after a jump far down they are not enough, and then it goes on without colours, as Monaco.
pub const colour_lines_waited = 1_000;
/// Lines whose brackets are read between two frames.
const bracket_lines_in_frame = 4_000;
/// Lines that each frame of the view colours before it says that it is late. A screen takes two: the
/// rows, and the lines that stay at the top.
const colour_lines_in_frame = 100;
/// And in each step of `step_colours`, between two looks at the clock.
const colour_lines_in_step = 200;
/// While the screen has no colours yet, it goes on for so long after each frame.
const colour_ns_after_frame = 4 * std.time.ns_per_ms;
const guides_max = 4_096;
/// The longest selection whose other places are shown.
pub const chosen_max = 200;
/// The first look of the brackets that have a pair, one for each colour. They go after the ones of
/// `find.zig` and `help.zig`.
pub const look_pair = 16;
pub const look_match = 15;
/// What a file may have over its text, and with it what undo keeps, before the first reserve.
const room_bytes = 1 << 20;
/// Past so many, the oldest undo is forgotten instead of reserving more.
const undo_bytes_max = 256 << 20;
/// Of one command, also in a small file: it may change every line.
const edits_min = 1 << 14;
/// The longest text that is copied. The window reserves as much for the clipboard.
pub const copied_bytes_max = 1 << 20;

/// What the library says before it stops the program. A report needs it.
pub fn tell_failures() void {
    c.blk_failure_handler_set(tell_failure, null);
}

fn tell_failure(_: ?*anyopaque, condition: [*c]const u8, path: [*c]const u8, line: u32) callconv(.c) void {
    std.debug.print("Blinky stopped at {s}:{d}: {s}\n", .{ path, line, condition });
}

pub fn now_ns() u64 {
    var time: std.c.timespec = undefined;
    if (std.c.clock_gettime(.MONOTONIC, &time) != 0) unreachable;
    return @as(u64, @intCast(time.sec)) * std.time.ns_per_s + @as(u64, @intCast(time.nsec));
}

/// From so many bytes on, a block has its own pages of the system.
const block_paged_min = 64 << 10;
/// And from here on they may be of 2 MB, which are faster if most of them are used.
const block_huge_min = 64 << 20;

fn heap_of(size: u64) std.mem.Allocator {
    return if (size < block_paged_min) std.heap.c_allocator else std.heap.page_allocator;
}

/// Not `alloc`, which fills what it gives in a safe build: Blinky reserves for the worst case and uses
/// a small part, so the rest would become memory of the computer for nothing. For the same reason the
/// pages are small: with the ones of 2 MB, that Linux gives by itself, an empty file took 12 MB.
fn allocate(_: ?*anyopaque, size: u64, _: u64) callconv(.c) ?*anyopaque {
    const bytes = heap_of(size).rawAlloc(size, .@"64", @returnAddress()) orelse return null;
    if (builtin.os.tag == .linux and size >= block_paged_min and size < block_huge_min) {
        // It is only advice. A system without huge pages refuses it, and there is nothing to do.
        _ = std.os.linux.madvise(bytes, size, std.os.linux.MADV.NOHUGEPAGE);
    }
    return bytes;
}

fn release(_: ?*anyopaque, memory: ?*anyopaque, size: u64, _: u64) callconv(.c) void {
    const bytes: [*]u8 = @ptrCast(memory orelse return);
    heap_of(size).rawFree(bytes[0..size], .@"64", @returnAddress());
}

pub const allocator: c.blk_allocator = .{ .context = null, .allocate = allocate, .release = release };

pub fn check(result: c.blk_result) !void {
    if (result != c.BLK_OK) return error.Refused;
}

pub fn sized(comptime T: type) T {
    var value = std.mem.zeroes(T);
    value.size = @sizeOf(T);
    return value;
}

const languages_max = 256;

/// The grammars of a file: its own one, and then the ones that go inside of it.
const Needed = struct {
    list: [languages_max]?*const c.blk_grammar = undefined,
    count: u32 = 0,

    fn of_file(path: []const u8, text: []const u8) Needed {
        const first_end = std.mem.findScalar(u8, text, '\n') orelse text.len;
        var needed: Needed = .{};
        needed.count = grammars.blk_grammars_of_file(
            path.ptr,
            path.len,
            text.ptr,
            first_end,
            @ptrCast(&needed.list),
            needed.list.len,
        );
        std.debug.assert(needed.count <= needed.list.len);
        return needed;
    }

    /// Null if nobody knows the file. If not, its language is the number zero.
    fn create(needed: *const Needed) !?*c.blk_languages {
        if (needed.count == 0) return null;
        var languages: ?*c.blk_languages = null;
        try check(c.blk_languages_create(&allocator, &needed.list, needed.count, &languages));
        return languages;
    }
};

/// The languages of all the files that were open, so two files of one language have the same. The
/// models that use them end before.
pub const Languages = struct {
    list: [languages_max]Some = undefined,
    count: usize = 0,

    const Some = struct { grammar: *const c.blk_grammar, languages: *c.blk_languages };

    pub fn deinit(all: *Languages) void {
        for (all.list[0..all.count]) |some| c.blk_languages_destroy(some.languages);
        all.* = undefined;
    }

    /// Null if nobody knows the file.
    pub fn of_file(all: *Languages, path: []const u8, text: []const u8) !?*c.blk_languages {
        const needed: Needed = .of_file(path, text);
        if (needed.count == 0) return null;
        const grammar = needed.list[0].?;
        for (all.list[0..all.count]) |some| if (some.grammar == grammar) return some.languages;
        const languages = (try needed.create()).?;
        all.list[all.count] = .{ .grammar = grammar, .languages = languages };
        all.count += 1;
        return languages;
    }
};

/// What was copied last, and the part of each cursor. The clipboard of the system has only the text,
/// so a paste of the same one takes the parts from here.
pub const Copied = struct {
    text: std.ArrayList(u8) = .empty,
    pieces: [cursors_max]c.blk_piece = undefined,
    pieces_count: u32 = 0,
    is_line: bool = false,

    pub fn deinit(copied: *Copied) void {
        copied.text.deinit(std.heap.c_allocator);
        copied.* = undefined;
    }
};

pub const Model = struct {
    /// Other than the one of any other file that was open.
    number: u32 = 0,
    document: ?*c.blk_document = null,
    editor: ?*c.blk_editor = null,
    /// Of the file, and of what goes inside of it. It makes its own ones if nobody gave them before
    /// it was opened. Null if nobody knows the file.
    languages: ?*c.blk_languages = null,
    owns_languages: bool = false,
    colours: ?*c.blk_document_colours = null,
    brackets: ?*c.blk_document_brackets = null,
    language: u32 = c.BLK_LANGUAGE_UNKNOWN,
    tab_size: u32 = tab_size_usual,
    /// Of `vim.zig`, or zero while its keys are the usual ones.
    vim_window: u32 = 0,
    /// The window has the options that this file wants. They have to wait if a command waits.
    vim_has_options: bool = false,
    /// Its path in the workspace, of who opened it: the marks `A` to `Z` of Vim go from file to file with it.
    name: []const u8 = "",
    uses_tabs: bool = false,
    is_read_only: bool = false,
    extension_room: [12]u8 = undefined,
    extension_count: u8 = 0,
    /// The next reserve, if undo needs it.
    room: u64 = room_bytes,
    view: ?*c.blk_view = null,
    /// How each line starts, for the folds.
    indents: ?*c.blk_document_indents = null,
    sticky: ?*c.blk_sticky = null,
    /// The list was asked to scroll, and gpuzi does it after the next layout without telling anybody.
    is_revealed: bool = false,
    /// How many lines stayed at the top the last time.
    sticky_count: u32 = 0,
    folds: ?*c.blk_folds = null,
    /// How the selection grows from a word to all around it.
    growing: ?*c.blk_growing = null,
    find: Find = .{},
    help: Help = .{},
    settings: c.blk_view_settings = undefined,
    /// How wide a letter of the font is, in pixels. Zero until it is measured.
    letter: f32 = 0,
    selections: [cursors_max]c.blk_selection = undefined,
    /// One for all the files, so that what is copied in one is pasted in another as it was. It is of
    /// who has the files. Without it, a paste has only the text.
    copied: ?*Copied = null,
    /// The letters of the rows that were painted last, by their stamps.
    letters: [letters_kept + sticky_kept]Letters = @splat(.{}),
    /// The room of `guides_of`.
    guides: [guides_max]c.blk_guide = undefined,

    /// Without its dot. Empty if it is too long to be one that is known.
    pub fn extension(model: *const Model) []const u8 {
        return model.extension_room[0..model.extension_count];
    }

    pub fn extension_set(model: *Model, path: []const u8) void {
        const dotted = std.fs.path.extension(path);
        model.extension_count = 0;
        if (dotted.len > 1 and dotted.len - 1 <= model.extension_room.len) {
            model.extension_count = @intCast(dotted.len - 1);
            @memcpy(model.extension_room[0..model.extension_count], dotted[1..]);
        }
    }

    /// It has to be closed also if this fails.
    pub fn open(model: *Model, path: []const u8, text: []const u8) !void {
        model.extension_set(path);
        var document = sized(c.blk_document_options);
        document.flags = c.BLK_DOCUMENT_REPLACES_INVALID;
        document.allocator = allocator;
        document.text = text.ptr;
        document.text_bytes = text.len;
        document.text_bytes_max = text.len + room_bytes;
        // Later there may be more lines.
        const lines = std.mem.countScalar(u8, text, '\n') + 1;
        const edits: u32 = @intCast(@max(lines + lines / 4, edits_min));
        document.undo_steps_max = 4 * edits;
        document.edits_max = 2 * cursors_max + 64;
        document.anchors_max = 4 * cursors_max + 64;
        try check(c.blk_document_create(&document, &model.document));
        var editor = sized(c.blk_editor_options);
        editor.cursors_max = cursors_max;
        editor.edits_max = edits;
        editor.allocator = allocator;
        editor.document = model.document;
        var settings = sized(c.blk_editor_settings);
        editor.settings = &settings;
        var inserts_spaces: u32 = 1;
        const saved = c.blk_document_text(model.document);
        c.blk_text_guess_indentation(saved, &model.tab_size, &inserts_spaces);
        settings.tab_size = model.tab_size;
        model.uses_tabs = inserts_spaces == 0;
        if (model.uses_tabs) settings.flags = c.BLK_SETTING_TABS;
        try check(c.blk_editor_create(&editor, &model.editor));
        c.blk_editor_focus_set(model.editor, 1);
        try model.open_language(path, text);
        var view = sized(c.blk_view_options);
        view.allocator = allocator;
        view.editor = model.editor;
        var shown = sized(c.blk_view_settings);
        view.settings = &shown;
        try check(c.blk_view_settings_usual(&shown));
        shown.flags |= c.BLK_VIEW_MEASURES_LETTERS;
        shown.width = 1;
        shown.height = look.now.row;
        shown.row_height = look.now.row;
        shown.units = units_per_pixel;
        shown.narrow = 9 * units_per_pixel;
        shown.wide = 2 * shown.narrow;
        shown.control = shown.narrow;
        shown.wrap = c.BLK_WRAP_OFF;
        shown.whitespace = c.BLK_WHITESPACE_SELECTED;
        shown.colour_lines = colour_lines_in_frame;
        model.settings = shown;
        try check(c.blk_view_create(&view, &model.view));
        try model.show_brackets();
        try model.open_folds();
        try check(c.blk_growing_create(&allocator, cursors_max, &model.growing));
        try check(c.blk_editor_growing_set(model.editor, model.growing, c.BLK_GROW_LINES | c.BLK_GROW_SUBWORDS));
        try model.find.create(model);
        try model.help.create(model);
    }

    fn open_folds(model: *Model) !void {
        var indents = sized(c.blk_document_indents_options);
        indents.language = model.language;
        indents.allocator = allocator;
        indents.document = model.document;
        indents.languages = model.languages;
        try check(c.blk_document_indents_create(&indents, &model.indents));
        try check(c.blk_editor_indents_set(model.editor, model.indents));
        var folds = sized(c.blk_folds_options);
        folds.allocator = allocator;
        folds.editor = model.editor;
        try check(c.blk_folds_create(&folds, &model.folds));
        var sticky = sized(c.blk_sticky_options);
        sticky.allocator = allocator;
        sticky.view = model.view;
        try check(c.blk_sticky_create(&sticky, &model.sticky));
    }

    fn close_folds(model: *Model) void {
        if (model.sticky) |sticky| c.blk_sticky_destroy(sticky);
        model.sticky = null;
        if (model.folds) |folds| c.blk_folds_destroy(folds);
        if (model.editor) |editor| _ = c.blk_editor_indents_set(editor, null);
        if (model.indents) |indents| c.blk_document_indents_destroy(indents);
        model.folds = null;
        model.indents = null;
    }

    fn open_language(model: *Model, path: []const u8, text: []const u8) !void {
        if (model.languages == null) {
            const needed: Needed = .of_file(path, text);
            model.languages = try needed.create();
            model.owns_languages = model.languages != null;
        }
        if (model.languages == null) return;
        try check(c.blk_editor_language_set(model.editor, model.languages, 0));
        try model.open_colours(0);
    }

    fn open_colours(model: *Model, language: u32) !void {
        var colours = sized(c.blk_document_colours_options);
        colours.language = language;
        colours.allocator = allocator;
        colours.languages = model.languages;
        colours.document = model.document;
        try check(c.blk_document_colours_create(&colours, &model.colours));
        model.language = language;
        try check(c.blk_editor_colours_set(model.editor, model.colours));
        var brackets = sized(c.blk_document_brackets_options);
        brackets.allocator = allocator;
        brackets.colours = model.colours;
        brackets.document = model.document;
        try check(c.blk_document_brackets_create(&brackets, &model.brackets));
        try check(c.blk_editor_brackets_set(model.editor, model.brackets));
    }

    fn close_colours(model: *Model) void {
        if (model.brackets) |brackets| {
            _ = c.blk_editor_brackets_set(model.editor, null);
            c.blk_document_brackets_destroy(brackets);
        }
        model.brackets = null;
        const colours = model.colours orelse return;
        _ = c.blk_editor_colours_set(model.editor, null);
        c.blk_document_colours_destroy(colours);
        model.colours = null;
    }

    fn show_brackets(model: *Model) !void {
        var looks = sized(c.blk_bracket_looks);
        looks.shows = c.BLK_BRACKETS_SHOW_ALWAYS;
        looks.match = .{ .look = look_match, .paint = c.BLK_PAINT_BACK };
        looks.look_first = look_pair;
        looks.looks_count = look.pairs_count;
        looks.look_unexpected = @import("help.zig").look_error;
        try check(c.blk_view_brackets_set(model.view, &looks));
    }

    /// The part of a frame of reading the brackets. True if there is more to do.
    pub fn step_brackets(model: *Model) bool {
        const brackets = model.brackets orelse return false;
        return c.blk_document_brackets_run(brackets, bracket_lines_in_frame) == 0;
    }

    /// Another text for the file, where only what is between the equal ends changes. It is one step of
    /// undo. False if it was refused.
    pub fn replace_text(model: *Model, bytes: []const u8) bool {
        const gpa = std.heap.c_allocator;
        // In a document each line ends with one byte.
        const own = if (std.mem.startsWith(u8, bytes, byte_order_mark)) bytes[byte_order_mark.len..] else bytes;
        const text = std.mem.replaceOwned(u8, gpa, own, "\r\n", "\n") catch return false;
        defer gpa.free(text);
        const old = model.whole_text(gpa) catch return false;
        defer gpa.free(old);
        const least = @min(old.len, text.len);
        var start: usize = 0;
        while (start < least and old[start] == text[start]) start += 1;
        while (start > 0 and (is_inside(old, start) or is_inside(text, start))) start -= 1;
        var end: usize = 0;
        while (end < least - start and old[old.len - end - 1] == text[text.len - end - 1]) end += 1;
        while (end > 0 and (is_inside(old, old.len - end) or is_inside(text, text.len - end))) end -= 1;
        if (start + end == old.len and old.len == text.len) return true;
        return model.edit(&.{.{
            .start = start,
            .end = old.len - end,
            .text = text.ptr + start,
            .text_bytes = text.len - end - start,
        }});
    }

    /// Some edits of somebody else, in order, as one step of undo. The cursors stay with their text,
    /// and undo gives them back. False if they were refused.
    pub fn edit(model: *Model, edits: []const c.blk_edit) bool {
        // The editor refuses them while nobody may write, and the document does not.
        if (model.is_read_only) return model.edit_document(edits);
        for (0..2) |_| {
            var answer = sized(c.blk_editor_answer);
            const result = c.blk_editor_edit(model.editor, edits.ptr, @intCast(edits.len), &answer);
            if (result == c.BLK_NOTHING_TO_DO) return true;
            if (result == c.BLK_OK or answer.missing_bytes == 0) return result == c.BLK_OK;
            if (!model.reserve(answer.missing_bytes)) return false;
        }
        return false;
    }

    fn edit_document(model: *Model, edits: []const c.blk_edit) bool {
        var command = sized(c.blk_command);
        command.flags = c.BLK_COMMAND_FORGETS;
        command.edits = edits.ptr;
        command.count = @intCast(edits.len);
        for (0..2) |_| {
            var answer = sized(c.blk_answer);
            const result = c.blk_document_edit(model.document, &command, &answer);
            if (result == c.BLK_OK or answer.missing_bytes == 0) return result == c.BLK_OK;
            if (!model.reserve(answer.missing_bytes)) return false;
        }
        return false;
    }

    /// It is for `free`.
    pub fn whole_text(model: *const Model, gpa: std.mem.Allocator) ![]u8 {
        const text = c.blk_document_text(model.document);
        const bytes = try gpa.alloc(u8, c.blk_text_end(text).byte);
        errdefer gpa.free(bytes);
        var size: u64 = 0;
        try check(c.blk_text_read(text, 0, bytes.ptr, bytes.len, &size));
        return bytes;
    }

    /// The same with the line ends and the byte order mark that the file had, for who keeps the file.
    /// It is for `free`.
    pub fn text_to_keep(model: *const Model, gpa: std.mem.Allocator) ![]u8 {
        const info = model.document_info();
        const text = try model.whole_text(gpa);
        const is_plain = info.newline != c.BLK_NEWLINE_CRLF;
        if (is_plain and info.has_mark == 0) return text;
        defer gpa.free(text);
        const mark = if (info.has_mark == 1) byte_order_mark else "";
        if (is_plain) return std.mem.concat(gpa, u8, &.{ mark, text });
        const lines = try std.mem.replaceOwned(u8, gpa, text, "\n", "\r\n");
        if (mark.len == 0) return lines;
        defer gpa.free(lines);
        return std.mem.concat(gpa, u8, &.{ mark, lines });
    }

    /// Whether a place is in the middle of a letter of UTF-8.
    fn is_inside(text: []const u8, at: usize) bool {
        return at < text.len and text[at] & 0xC0 == 0x80;
    }

    /// To reserve a few times and not once for each command.
    pub const room_least = room_bytes;

    /// Room for more text and more undo. False if there is no memory.
    pub fn reserve(model: *Model, bytes: u64) bool {
        return c.blk_document_reserve(model.document, bytes) == c.BLK_OK;
    }

    /// Twice what a command lacked, or only that if a document cannot have so much: then the command
    /// fits too. False if there is no such room.
    pub fn make_room(model: *Model, missing: u64) bool {
        if (missing == 0) return false;
        return model.reserve(2 * missing) or model.reserve(missing);
    }

    /// For who heard that the document is almost full, before a key has to forget the oldest undo.
    pub fn grow_ahead(model: *Model) void {
        if (model.room >= undo_bytes_max) return;
        if (model.reserve(model.room)) model.room *= 2;
    }

    pub fn set_read_only(model: *Model, is_so: bool) void {
        if (model.is_read_only == is_so) return;
        var settings = std.mem.zeroes(c.blk_editor_settings);
        settings.size = @sizeOf(c.blk_editor_settings);
        settings.tab_size = model.tab_size;
        if (model.uses_tabs) settings.flags |= c.BLK_SETTING_TABS;
        if (is_so) settings.flags |= c.BLK_SETTING_READ_ONLY;
        if (c.blk_editor_settings_set(model.editor, &settings) == c.BLK_OK) model.is_read_only = is_so;
    }

    pub fn close(model: *Model) void {
        if (model.view) |view| c.blk_view_finding_set(view, null);
        model.find.destroy();
        if (model.help.marks != null) model.help.destroy(model);
        model.close_folds();
        if (model.view) |view| c.blk_view_destroy(view);
        model.close_colours();
        if (model.growing) |growing| {
            _ = c.blk_editor_growing_set(model.editor, null, 0);
            c.blk_growing_destroy(growing);
        }
        if (model.editor) |editor| c.blk_editor_destroy(editor);
        if (model.document) |document| std.debug.assert(c.blk_document_destroy(document) == c.BLK_OK);
        if (model.owns_languages) c.blk_languages_destroy(model.languages);
        for (&model.letters) |*one| one.room.deinit(std.heap.c_allocator);
        model.* = .{};
    }

    // Commands ------------------------------------------------------------------------------------

    pub const How = struct {
        flags: u32 = 0,
        way: u32 = 0,
        text: []const u8 = "",
        /// The part of the text for each cursor, or none.
        texts: []const c.blk_piece = &.{},
        place: u64 = 0,
        aside: u32 = 0,
    };

    /// Runs a command, with the widths, the colours and the memory that it needs. False if it was
    /// refused. Each letter of the keyboard is a command of its own, so a text may go in up to one
    /// that is refused, and only the ones after `text_done` are tried again.
    pub fn run(model: *Model, kind: u32, how: How) bool {
        var command = sized(c.blk_editor_command);
        command.kind = kind;
        command.flags = how.flags;
        command.way = how.way;
        command.text = how.text.ptr;
        command.text_bytes = how.text.len;
        command.texts = how.texts.ptr;
        command.texts_count = @intCast(how.texts.len);
        command.place = how.place;
        command.aside = how.aside;
        // For this letter, or for the whole command.
        var has_waited = false;
        var has_grown = false;
        while (true) {
            var answer = sized(c.blk_editor_answer);
            const result = c.blk_editor_do(model.editor, &command, &answer);
            if (answer.text_done > 0) {
                has_waited = false;
                has_grown = false;
            }
            const next = c.blk_editor_command_next(&command, result, &answer);
            if (next == c.BLK_NEXT_WIDTHS) {
                model.give_widths();
            } else if (next == c.BLK_NEXT_COLOURS) {
                const is_ready = !has_waited and
                    c.blk_document_colours_run(model.colours, colour_lines_waited) != 0;
                if (!is_ready) command.flags |= c.BLK_HOW_WITHOUT_TOKENS;
                has_waited = true;
            } else if (next == c.BLK_NEXT_ROOM and !has_grown) {
                // It is full, or a snapshot holds what could be used again.
                const more = @max(answer.missing_bytes, model.room);
                if (!model.reserve(more) and !model.reserve(answer.missing_bytes)) return false;
                has_grown = true;
            } else {
                if (answer.is_almost_full == 1) model.grow_ahead();
                return result == c.BLK_OK;
            }
        }
    }

    pub fn document_info(model: *const Model) c.blk_document_info {
        var found = sized(c.blk_document_info);
        std.debug.assert(c.blk_document_info_get(model.document, &found) == c.BLK_OK);
        return found;
    }

    /// Of the main cursor, as a person counts them but from zero.
    pub fn cursor_position(model: *Model) c.blk_position {
        return model.position_of(model.selected()[0].cursor);
    }

    pub fn position_of(model: *const Model, place: u64) c.blk_position {
        var found: c.blk_position = undefined;
        const text = c.blk_document_text(model.document);
        const result = c.blk_text_position_of(text, place, c.BLK_ENCODING_UTF16, &found);
        std.debug.assert(result == c.BLK_OK);
        return found;
    }

    pub fn selected(model: *Model) []const c.blk_selection {
        const count = c.blk_editor_selections(model.editor, &model.selections, cursors_max);
        return model.selections[0..@min(count, cursors_max)];
    }

    /// What the selections copy, in the order of the text, with a line break between each two parts.
    /// It is there until the next one. Null if it is too long, and then nothing was copied: whoever
    /// cuts leaves the text where it is.
    pub fn copy(model: *Model) ?[]const u8 {
        const copied = model.copied orelse return null;
        var parts: [cursors_max]c.blk_copied = undefined;
        const count = @min(c.blk_editor_copied(model.editor, &parts, cursors_max), cursors_max);
        var size: u64 = 0;
        for (parts[0..count], 0..) |part, index| {
            // The break of a line is not in its range, as the last one of a text has none.
            size += part.end - part.start + part.is_line + @intFromBool(index > 0);
        }
        if (size > copied_bytes_max) return null;
        copied.text.ensureTotalCapacity(std.heap.c_allocator, size) catch return null;
        copied.text.clearRetainingCapacity();
        for (parts[0..count], 0..) |part, index| {
            if (index > 0) copied.text.appendAssumeCapacity('\n');
            const start = copied.text.items.len;
            model.copy_range(&copied.text, part.start, part.end);
            if (part.is_line == 1) copied.text.appendAssumeCapacity('\n');
            const piece = copied.text.items[start..];
            copied.pieces[index] = .{ .text = piece.ptr, .text_bytes = piece.len };
        }
        std.debug.assert(copied.text.items.len == size);
        copied.pieces_count = @intCast(count);
        copied.is_line = count == 1 and parts[0].is_line == 1;
        return copied.text.items;
    }

    fn copy_range(model: *const Model, out: *std.ArrayList(u8), start: u64, end: u64) void {
        const text = c.blk_document_text(model.document);
        var at = start;
        while (at < end) {
            var bytes: [*c]const u8 = null;
            var size: u64 = 0;
            std.debug.assert(c.blk_text_chunk(text, at, &bytes, &size) == c.BLK_OK);
            const taken = @min(size, end - at);
            out.appendSliceAssumeCapacity(bytes[0..taken]);
            at += taken;
        }
    }

    /// Pastes a text of the clipboard. If it is the one that was copied here, each cursor gets its
    /// part, and a line that was copied without a selection goes above.
    pub fn paste(model: *Model, text: []const u8) bool {
        var how: How = .{ .text = text };
        if (model.copied) |copied| if (std.mem.eql(u8, text, copied.text.items)) {
            if (copied.is_line) how.flags = c.BLK_HOW_WHOLE_LINE_TEXT;
            if (copied.pieces_count > 1) how.texts = copied.pieces[0..copied.pieces_count];
        };
        return model.run(c.BLK_DO_PASTE, how);
    }

    // Folds ---------------------------------------------------------------------------------------

    /// The part of a frame of the work after an edit. True if there is more to do.
    pub fn step_folds(model: *Model) bool {
        var state: u32 = c.BLK_FOLDS_DONE;
        const result = c.blk_folds_step(model.folds orelse return false, &state);
        return result == c.BLK_OK and state == c.BLK_FOLDS_MORE;
    }

    pub fn fold(model: *Model, kind: u32) bool {
        while (model.step_folds()) {}
        var command = sized(c.blk_folds_command);
        command.kind = kind;
        return c.blk_folds_do(model.folds orelse return false, &command) == c.BLK_OK;
    }

    /// Opens the fold that hides a cursor. It has to be before the next key: Vim takes a closed fold as
    /// one line, and an operator would take all of it.
    pub fn open_hidden(model: *Model) void {
        if (model.folds) |folds| _ = c.blk_folds_reveal(folds);
    }

    /// A click on the arrow of a line.
    pub fn press_fold(model: *Model, line: u32) bool {
        while (model.step_folds()) {}
        var press = sized(c.blk_folds_press);
        press.line = line;
        press.where = c.BLK_FOLDS_PRESS_ICON;
        return c.blk_folds_press_do(model.folds orelse return false, &press) == c.BLK_OK;
    }

    /// The fold that starts in a line, if there is one.
    pub fn fold_at(model: *const Model, line: u32) ?c.blk_fold {
        const folds = model.folds orelse return null;
        var found: c.blk_fold = undefined;
        return if (c.blk_folds_at_line(folds, line, &found) == c.BLK_OK) found else null;
    }

    // The view ------------------------------------------------------------------------------------

    /// The size of the text on the screen, and the width of a letter of the font, in pixels.
    pub fn resize(model: *Model, width: u32, rows: u32, letter: f32) void {
        var wanted = model.settings;
        wanted.width = @max(width, 1);
        wanted.row_height = look.now.row;
        wanted.height = @max(rows, 1) * wanted.row_height;
        wanted.narrow = @intFromFloat(@round(letter * units_per_pixel));
        wanted.wide = 2 * wanted.narrow;
        wanted.control = wanted.narrow;
        if (std.meta.eql(wanted, model.settings)) return;
        if (wanted.narrow != model.settings.narrow or wanted.row_height != model.settings.row_height) {
            c.blk_view_widths_clear(model.view);
            for (&model.letters) |*one| one.stamp = 0;
        }
        model.settings = wanted;
        std.debug.assert(c.blk_view_settings_set(model.view, &wanted) == c.BLK_OK);
    }

    /// In the same window as another file, if that one was drawn.
    pub fn resize_as(model: *Model, other: *const Model) void {
        if (other.letter == 0 or model == other) return;
        model.letter = other.letter;
        model.resize(other.settings.width, other.settings.height / other.settings.row_height, other.letter);
    }

    /// Of the window with its gutter, before gpuzi measures it for this file.
    pub fn size_known(model: *const Model) [2]f32 {
        if (model.letter == 0 or model.settings.width <= 1) return .{ 0, 0 };
        const width: f32 = @floatFromInt(model.settings.width);
        return .{ width + model.gutter(), @floatFromInt(model.settings.height) };
    }

    /// What is before the text: a sign, the number of the line, and the arrow of a fold.
    pub fn gutter(model: *const Model) f32 {
        const letter = if (model.letter > 0) model.letter else 0.6 * look.now.size;
        var digits: f32 = 5;
        var most: u64 = 99_999;
        const lines = c.blk_text_end(c.blk_document_text(model.document)).line + 1;
        while (lines > most) : (most = most * 10 + 9) digits += 1;
        return @ceil(24 + digits * letter + 26);
    }

    pub fn lines_count(model: *const Model) u64 {
        return c.blk_text_end(c.blk_document_text(model.document)).line + 1;
    }

    pub fn end_of_line(model: *const Model, line: u64) u64 {
        var place: u64 = 0;
        const position: c.blk_position = .{ .line = line, .column = std.math.maxInt(u32) };
        _ = c.blk_text_position_find(c.blk_document_text(model.document), position, c.BLK_ENCODING_UTF8, &place);
        return place;
    }

    /// Its start, if it is longer than the room.
    pub fn line_text(model: *const Model, line: u64, room: []u8) []const u8 {
        const text = c.blk_document_text(model.document);
        var start: u64 = 0;
        const position: c.blk_position = .{ .line = line, .column = 0 };
        if (c.blk_text_position_find(text, position, c.BLK_ENCODING_UTF8, &start) != c.BLK_OK) return "";
        const bytes = @min(model.end_of_line(line) -| start, room.len);
        var size: u64 = 0;
        if (c.blk_text_read(text, start, room.ptr, bytes, &size) != c.BLK_OK) return "";
        return room[0..size];
    }

    /// How wide the longest line that was seen is, in pixels.
    pub fn text_width(model: *Model) f32 {
        var info = sized(c.blk_view_info);
        while (c.blk_view_info_get(model.view, &info) == c.BLK_NEEDS_WIDTHS) model.give_widths();
        return @floatFromInt(info.width);
    }

    pub fn rows_count(model: *Model) u32 {
        var info = sized(c.blk_view_info);
        while (c.blk_view_info_get(model.view, &info) == c.BLK_NEEDS_WIDTHS) model.give_widths();
        return info.rows_count;
    }

    /// The view of Blinky has the same screen as gpuzi, from a row on, for a key that counts its rows.
    pub fn show_from(model: *Model, row: u32) void {
        const top = @as(u64, row) * look.now.row;
        while (c.blk_view_scroll_set(model.view, top, 0) == c.BLK_NEEDS_WIDTHS) model.give_widths();
    }

    pub fn row_shown(model: *Model) u32 {
        var info = sized(c.blk_view_info);
        while (c.blk_view_info_get(model.view, &info) == c.BLK_NEEDS_WIDTHS) model.give_widths();
        return @intCast(info.scroll_top / look.now.row);
    }

    /// Counts some of the rows that are still a guess. True if none is left.
    pub fn count_rows(model: *Model) bool {
        for (0..steps_in_frame) |_| {
            if (c.blk_view_step(model.view) == 1) return true;
            var letter: c.blk_letter_width = undefined;
            if (c.blk_view_widths_missing(model.view, &letter, 1) > 0) model.give_widths();
        }
        return false;
    }

    /// What is painted from a row on, up to another one that may be below the screen. It is there until
    /// the next one. It is only one frame, because the view keeps the rows of the last one that did not
    /// change. The screen of the view goes back to its size, which is what the keys count.
    pub fn frame(model: *Model, first: u32, end: u32) ?c.blk_frame {
        std.debug.assert(first < end);
        var tall = model.settings;
        tall.height = @max((end - first) * look.now.row, tall.height);
        std.debug.assert(c.blk_view_settings_set(model.view, &tall) == c.BLK_OK);
        const made = model.frame_at(@as(u64, first) * look.now.row);
        std.debug.assert(c.blk_view_settings_set(model.view, &model.settings) == c.BLK_OK);
        return made;
    }

    /// More colours for a screen that is late, for some milliseconds. How long a line takes depends on
    /// its language, so the clock says when to stop. True if there is nothing more to do.
    pub fn step_colours(model: *Model) bool {
        const colours = model.colours orelse return true;
        const end = now_ns() + colour_ns_after_frame;
        while (c.blk_document_colours_run(colours, colour_lines_in_step) == 0) {
            if (now_ns() >= end) return false;
        }
        return true;
    }

    /// The same after each frame, until every line of the file is right: a bracket on the screen may
    /// have its pair far below. True if something changed, or there is more to do.
    pub fn go_on_colours(model: *Model) bool {
        const colours = model.colours orelse return false;
        var known = sized(c.blk_document_colours_info);
        check(c.blk_document_colours_info_get(colours, &known)) catch return false;
        const before = known.lines_known;
        if (!model.step_colours()) return true;
        check(c.blk_document_colours_info_get(colours, &known)) catch return false;
        return known.lines_known != before;
    }

    /// The lines that stay at the top while what they start is on the screen, which starts at some
    /// pixels of the text. It is there until the next frame.
    pub fn sticky_frame(model: *Model, top: u64) ?c.blk_frame {
        model.sticky_count = 0;
        const sticky = model.sticky orelse return null;
        if (c.blk_view_scroll_set(model.view, top, 0) != c.BLK_OK) return null;
        var made = sized(c.blk_frame);
        var has_cleared = false;
        while (true) {
            const result = c.blk_sticky_frame(sticky, &made, null);
            if (model.needs_widths(result, &made, &has_cleared)) continue;
            // If the rows above were measured now, the next frame has them.
            if (result != c.BLK_OK or made.scroll_top != top) return null;
            model.sticky_count = made.rows_count;
            return made;
        }
    }

    fn frame_at(model: *Model, top: u64) ?c.blk_frame {
        while (c.blk_view_scroll_set(model.view, top, 0) == c.BLK_NEEDS_WIDTHS) model.give_widths();
        var made = sized(c.blk_frame);
        var has_cleared = false;
        while (true) {
            const result = c.blk_view_frame(model.view, &made);
            if (model.needs_widths(result, &made, &has_cleared)) continue;
            return if (result == c.BLK_OK) made else null;
        }
    }

    /// Whether to ask for a frame again, with the widths that it lacked. If there was no room for
    /// some, once, the letters that are not on the screen any more leave theirs.
    fn needs_widths(model: *Model, result: c.blk_result, made: *const c.blk_frame, has_cleared: *bool) bool {
        if (result == c.BLK_NEEDS_WIDTHS) {
            model.give_widths();
            return true;
        }
        if (result != c.BLK_OK or made.widths_left_out == 0 or has_cleared.*) return false;
        c.blk_view_widths_clear(model.view);
        has_cleared.* = true;
        return true;
    }

    /// The marks beside the scroll bar, for as many pixels.
    pub fn ruler_marks(model: *Model, height: u32, room: []c.blk_ruler_mark) []const c.blk_ruler_mark {
        const count = c.blk_view_ruler(model.view, @max(height, 1), 4, room.ptr, @intCast(room.len));
        return room[0..@min(count, room.len)];
    }

    /// The text of the main selection, if other ones like it may be shown: some letters of one line.
    pub fn chosen_text(model: *Model, room: *[chosen_max]u8) []const u8 {
        const main = model.selected()[0];
        const start = @min(main.anchor, main.cursor);
        const size = @max(main.anchor, main.cursor) - start;
        if (size == 0 or size > room.len) return "";
        var count: u64 = 0;
        if (c.blk_text_read(c.blk_document_text(model.document), start, room, size, &count) != c.BLK_OK) return "";
        const text = room[0..@intCast(count)];
        const is_blank = std.mem.trim(u8, text, " \t").len == 0;
        return if (is_blank or std.mem.findScalar(u8, text, '\n') != null) "" else text;
    }

    /// The lines that show how deep the text of a frame is, by row, until the next ones.
    pub fn guides_of(model: *Model, made: *const c.blk_frame) []const c.blk_guide {
        if (made.rows_count == 0) return &.{};
        var guides = sized(c.blk_guides);
        guides.flags = c.BLK_GUIDES_INDENTS | c.BLK_GUIDES_PAIR_ACTIVE | c.BLK_GUIDES_LIGHT_PAIR |
            c.BLK_GUIDES_LIGHT_INDENT;
        guides.row_first = made.rows[0].row;
        guides.rows_count = made.rows_count;
        guides.guides = &model.guides;
        guides.guides_max = model.guides.len;
        const result = c.blk_view_guides(model.view, &guides);
        return if (result == c.BLK_OK) model.guides[0..guides.guides_count] else &.{};
    }

    /// Where each letter of a row of the last frame is, until this is asked for another row. The view
    /// knows how the letters are split and how wide each one is. Null if there is no memory.
    pub fn letters_of(model: *Model, row: c.blk_frame_row) ?[]const c.blk_row_letter {
        return model.letters_in(&model.letters[row.stamp % letters_kept], row);
    }

    /// The same for a line that stays at the top: those frames have stamps of their own.
    pub fn sticky_letters_of(model: *Model, row: c.blk_frame_row) ?[]const c.blk_row_letter {
        return model.letters_in(&model.letters[letters_kept + row.stamp % sticky_kept], row);
    }

    fn letters_in(model: *Model, kept: *Letters, row: c.blk_frame_row) ?[]const c.blk_row_letter {
        std.debug.assert(row.stamp > 0);
        if (kept.stamp == row.stamp) return kept.room.items;
        kept.stamp = 0;
        var count: u32 = 0;
        while (true) {
            const room = kept.room.allocatedSlice();
            const result = c.blk_view_letters(model.view, row.row, 0, room.ptr, @intCast(room.len), &count);
            if (result == c.BLK_NEEDS_WIDTHS) {
                model.give_widths();
                continue;
            }
            std.debug.assert(result == c.BLK_OK);
            if (count <= room.len) {
                kept.room.items.len = count;
                kept.stamp = row.stamp;
                return kept.room.items;
            }
            kept.room.ensureTotalCapacity(std.heap.c_allocator, count) catch return null;
        }
    }

    pub fn pixels(units: u64) f32 {
        return @as(f32, @floatFromInt(units)) / units_per_pixel;
    }

    /// The row where the main cursor is.
    pub fn cursor_row(model: *Model) u32 {
        return model.box_of(model.selected()[0].cursor).row;
    }

    /// Where a place is, from the start of the whole text.
    pub fn box_of(model: *Model, place: u64) c.blk_view_box {
        var box = sized(c.blk_view_box);
        while (c.blk_view_box_get(model.view, place, 0, &box) == c.BLK_NEEDS_WIDTHS) {
            model.give_widths();
        }
        return box;
    }

    /// Where the word that is written there starts, or that place if there is none before it, or if
    /// it started in the row above. What helps to write a word stays there while it gets longer.
    pub fn start_of_written(model: *Model, place: u64) u64 {
        var word: c.blk_range = undefined;
        if (c.blk_editor_word(model.editor, place, &word) != c.BLK_OK) return place;
        if (word.start >= place or word.end < place) return place;
        return if (model.box_of(word.start).top == model.box_of(place).top) word.start else place;
    }

    /// The place under a pixel, counted from the start of the whole text.
    pub fn hit(model: *Model, x: f32, y: f64) c.blk_view_hit {
        var info = sized(c.blk_view_info);
        while (c.blk_view_info_get(model.view, &info) == c.BLK_NEEDS_WIDTHS) model.give_widths();
        const top = @as(f64, @floatFromInt(info.scroll_top));
        const left: i32 = @intFromFloat(@max(x, 0));
        var found = sized(c.blk_view_hit);
        while (c.blk_view_hit_get(model.view, left, @intFromFloat(y - top), &found) ==
            c.BLK_NEEDS_WIDTHS) model.give_widths();
        return found;
    }

    pub fn type_name(model: *const Model, token: u32) []const u8 {
        if (token == c.BLK_PIECE_NO_TYPE or model.colours == null) return "";
        var name: [*c]const u8 = null;
        var bytes: u64 = 0;
        const result = c.blk_document_colours_type(model.colours, token, &name, &bytes);
        return if (result == c.BLK_OK) name[0..bytes] else "";
    }

    fn give_widths(model: *Model) void {
        var letters: [64]c.blk_letter_width = undefined;
        const count = @min(c.blk_view_widths_missing(model.view, &letters, letters.len), letters.len);
        for (letters[0..count]) |*letter| {
            letter.width = cells_of(letter.text[0..letter.text_bytes]) * model.settings.narrow;
        }
        std.debug.assert(c.blk_view_widths_set(model.view, &letters, count) == c.BLK_OK);
    }
};

/// The columns that a letter takes, for the view. What is joined to it has none of its own.
fn cells_of(letter: []const u8) u32 {
    if (letter.len == 0) return 0;
    const size = std.unicode.utf8ByteSequenceLength(letter[0]) catch return 1;
    if (size > letter.len) return 1;
    const point = std.unicode.utf8Decode(letter[0..size]) catch return 1;
    if (is_mark(point)) return 0;
    return if (is_wide(point)) 2 else 1;
}

/// It goes over the letter before it. Only for one that is alone, as at the start of a line.
fn is_mark(point: u21) bool {
    return switch (point) {
        0x300...0x36F, 0x200B...0x200F, 0x20D0...0x20FF, 0xFE00...0xFE0F, 0x1F3FB...0x1F3FF => true,
        else => false,
    };
}

fn is_wide(point: u21) bool {
    return switch (point) {
        0x1100...0x115F, 0x2E80...0xA4CF, 0xAC00...0xD7A3, 0xF900...0xFAFF => true,
        0xFE30...0xFE6F, 0xFF00...0xFF60, 0xFFE0...0xFFE6 => true,
        0x1F1E6...0x1F1FF, 0x1F300...0x1FAFF, 0x20000...0x3FFFD => true,
        else => false,
    };
}
