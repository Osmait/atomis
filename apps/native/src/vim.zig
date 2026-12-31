//! The keys of Vim over the files of the window. `blinky_vim` does it all: here are its keys, what it
//! asks of the window, and how its state is seen.
const std = @import("std");
const c = @import("blinky");
const action_zig = @import("action.zig");
const commands = @import("commands.zig");
const model_zig = @import("model.zig");
const Action = action_zig.Action;
const Order = action_zig.Order;
const Model = model_zig.Model;
const sized = model_zig.sized;

/// Of all the files that are open, the one that shows nothing, and one that gets another name.
const windows_max = @import("paths.zig").files_max + 2;
/// Matches of the search that are painted, which are only the ones on the screen.
pub const matches_max = 256;

pub const Modifiers = struct { shift: bool = false, ctrl: bool = false, alt: bool = false };

fn piece_of(text: []const u8) c.blk_piece {
    return .{ .text = text.ptr, .text_bytes = text.len };
}

pub fn slice_of(piece: c.blk_piece) []const u8 {
    return if (piece.text_bytes == 0) "" else piece.text[0..piece.text_bytes];
}

/// What a name after `<Plug>` runs, and the keys that have it: the ones of Atomis, and some of Neovim.
const Plug = struct { name: [:0]const u8, keys: []const []const u8, run: commands.Run };

fn fold(name: [:0]const u8, keys: []const []const u8, kind: u32) Plug {
    return .{ .name = name, .keys = keys, .run = .{ .fold = kind } };
}

const plugs = [_]Plug{
    .{ .name = "definition", .keys = &.{ "gd", "<C-]>" }, .run = .{ .action = .definition } },
    .{ .name = "words", .keys = &.{ "K", "gh" }, .run = .{ .action = .show_words } },
    // The ones of Neovim after `gr` would make it wait, and here it is of Atomis.
    .{ .name = "references", .keys = &.{"gr"}, .run = .{ .order = .references } },
    .{ .name = "run", .keys = &.{"ZZ"}, .run = .{ .order = .run } },
    .{ .name = "format-selection", .keys = &.{}, .run = .{ .order = .format_selection } },
    .{ .name = "symbols", .keys = &.{"gO"}, .run = .{ .order = .quick_symbol } },
    .{ .name = "problem-next", .keys = &.{"]d"}, .run = .{ .action = .problem_next } },
    .{ .name = "problem-previous", .keys = &.{"[d"}, .run = .{ .action = .problem_previous } },
    .{ .name = "file-next", .keys = &.{"gt"}, .run = .{ .order = .next_file } },
    .{ .name = "file-previous", .keys = &.{"gT"}, .run = .{ .order = .previous_file } },
    fold("fold-open", &.{ "zo", "zO" }, c.BLK_FOLDS_DO_UNFOLD),
    fold("fold-close", &.{ "zc", "zC" }, c.BLK_FOLDS_DO_FOLD),
    fold("fold-toggle", &.{ "za", "zA" }, c.BLK_FOLDS_DO_TOGGLE),
    fold("fold-open-all", &.{"zR"}, c.BLK_FOLDS_DO_UNFOLD_ALL),
    fold("fold-close-all", &.{"zM"}, c.BLK_FOLDS_DO_FOLD_ALL),
    fold("fold-next", &.{"zj"}, c.BLK_FOLDS_DO_GO_NEXT),
    fold("fold-previous", &.{"zk"}, c.BLK_FOLDS_DO_GO_PREVIOUS),
};

/// What Blinky has for the pairs and for the comments, with the keys of Atomis. `gc` is also an
/// operator, as in Neovim.
const owned = [_]struct { u32, []const u8, []const u8 }{
    .{ c.BLK_VIM_MAP_NORMAL, "gsw", "<Plug>(surround-add)iw" },
    .{ c.BLK_VIM_MAP_NORMAL, "gss", "<Plug>(surround-line)" },
    .{ c.BLK_VIM_MAP_NORMAL, "gsd", "<Plug>(surround-delete)" },
    .{ c.BLK_VIM_MAP_NORMAL, "gsc", "<Plug>(surround-change)" },
    .{ c.BLK_VIM_MAP_VISUAL, "gs", "<Plug>(surround-visual)" },
    .{ c.BLK_VIM_MAP_VISUAL, "=", "<Plug>(format-selection)" },
    .{ c.BLK_VIM_MAP_NORMAL, "gcc", "<Plug>(comment-line)" },
    .{ c.BLK_VIM_MAP_NORMAL | c.BLK_VIM_MAP_VISUAL, "gc", "<Plug>(comment)" },
};
/// Keys that are of the editor in any mode: select all, copy, paste and cut.
const keys_of_editor = [_][]const u8{ "<C-a>", "<C-c>", "<C-v>", "<C-x>" };

/// The key before others, that Atomis calls the leader. The page writes it, and the text reads it
/// before each letter.
pub const Leader = struct {
    name: []const u8 = " ",
    /// It was pressed, and the next key is for the page.
    is_waiting: bool = false,
    /// With one file only, `H` and `L` are the ones of Vim.
    has_tabs: bool = false,

    pub fn takes(leader: *const Leader, letter: u21) bool {
        if (leader.is_waiting) return true;
        if (leader.has_tabs and (letter == 'H' or letter == 'L')) return true;
        var room: [4]u8 = undefined;
        const count = std.unicode.utf8Encode(letter, &room) catch return false;
        return std.mem.eql(u8, leader.name, room[0..count]);
    }
};

pub fn plug_of(name: []const u8) ?commands.Run {
    for (plugs) |one| if (std.mem.eql(u8, one.name, name)) return one.run;
    return null;
}

/// The key that an action came from, or null if Vim has none. Somebody may have several keys for one
/// action, and only one of them is of Vim.
pub fn key_of(action: Action, held: Modifiers) ?u32 {
    const letter: ?u8 = switch (action) {
        .select_all => 'a',
        .copy => 'c',
        .cut => 'x',
        .paste => 'v',
        .next_match => 'd',
        .cursor_undo => 'u',
        .redo => 'y',
        .undo => 'z',
        .vim_b => 'b',
        .vim_e => 'e',
        .vim_i => 'i',
        .vim_n => 'n',
        .vim_o => 'o',
        .vim_q => 'q',
        .vim_r => 'r',
        .vim_bracket => '[',
        .vim_bracket_end => ']',
        else => null,
    };
    if (letter) |one| {
        if (!held.ctrl or held.shift or held.alt) return null;
        return c.BLK_VIM_CONTROL | @as(u32, one);
    }
    const key: u32 = switch (action) {
        .left, .word_left => c.BLK_VIM_KEY_LEFT,
        .right, .word_right => c.BLK_VIM_KEY_RIGHT,
        .up => c.BLK_VIM_KEY_UP,
        .down => c.BLK_VIM_KEY_DOWN,
        .home, .top => c.BLK_VIM_KEY_HOME,
        .end, .bottom => c.BLK_VIM_KEY_END,
        .page_up => c.BLK_VIM_KEY_PAGE_UP,
        .page_down => c.BLK_VIM_KEY_PAGE_DOWN,
        .delete_left, .delete_word_left => c.BLK_VIM_KEY_BACKSPACE,
        .delete_right => c.BLK_VIM_KEY_DELETE,
        .enter => c.BLK_VIM_KEY_ENTER,
        .tab, .outdent => c.BLK_VIM_KEY_TAB,
        .escape => c.BLK_VIM_KEY_ESCAPE,
        else => return null,
    };
    var modifiers: u32 = 0;
    // A new line is one also with shift, which many still hold after a bracket.
    if (held.shift and action != .enter) modifiers |= c.BLK_VIM_SHIFT;
    // Vim has them with control, whatever keys they have in this system.
    switch (action) {
        .word_left, .word_right, .top, .bottom, .delete_word_left => return key | modifiers | c.BLK_VIM_CONTROL,
        else => {},
    }
    if (held.ctrl) modifiers |= c.BLK_VIM_CONTROL;
    if (held.alt) modifiers |= c.BLK_VIM_ALT;
    return key | modifiers;
}

/// The same for what the window does. `ctrl+p` and `ctrl+s` stay with the window.
pub fn key_of_order(order: Order, held: Modifiers) ?u32 {
    const letter: u8 = switch (order) {
        .find => 'f',
        .replace => 'h',
        .quick_line => 'g',
        .project_symbol => 't',
        .close_file => 'w',
        else => return null,
    };
    if (!held.ctrl or held.shift or held.alt) return null;
    return c.BLK_VIM_CONTROL | @as(u32, letter);
}

/// Some letters of the text between two places of the screen.
pub const Mark = struct { row_first: u32, row_last: u32, left: f32, right: f32, is_current: bool };

pub const Vim = struct {
    engine: *c.blk_vim,
    has_options: bool = false,
    /// What was copied last and how, as the clipboard has only the text.
    copied: std.ArrayList(u8) = .empty,
    copied_kind: u32 = c.BLK_VIM_CHARS,
    /// The request that waits for the clipboard.
    paste: u32 = 0,
    /// The last key was CTRL-O in Normal mode, and whether the file had no place before.
    is_back: bool = false,
    is_out: bool = false,
    /// The letter that `f`, `t` and the others went to, while only `;` and `,` came after it.
    sought: u21 = 0,
    /// It said something with the last key. The state keeps the message until there is another one.
    has_said: bool = false,

    pub fn start() !Vim {
        var options = sized(c.blk_vim_options);
        options.windows_max = windows_max;
        options.flags = c.BLK_VIM_CLOSES_PAIRS | c.BLK_VIM_FINDS_LINES;
        options.allocator = model_zig.allocator;
        var engine: ?*c.blk_vim = null;
        try model_zig.check(c.blk_vim_create(&options, &engine));
        errdefer c.blk_vim_destroy(engine);
        const modes = c.BLK_VIM_MAP_NORMAL | c.BLK_VIM_MAP_VISUAL;
        for (plugs) |plug| {
            try model_zig.check(c.blk_vim_action_define(engine, piece_of(plug.name), 0, piece_of("")));
            var room: [64]u8 = undefined;
            const name = try std.fmt.bufPrint(&room, "<Plug>({s})", .{plug.name});
            for (plug.keys) |keys| {
                try model_zig.check(c.blk_vim_map(engine, modes, piece_of(keys), piece_of(name)));
            }
        }
        for (owned) |one| try model_zig.check(c.blk_vim_map(engine, one[0], piece_of(one[1]), piece_of(one[2])));
        for (keys_of_editor) |keys| {
            try model_zig.check(c.blk_vim_unmap(engine, modes | c.BLK_VIM_MAP_OWN, piece_of(keys)));
        }
        try model_zig.check(c.blk_vim_unmap(engine, c.BLK_VIM_MAP_INSERT | c.BLK_VIM_MAP_OWN, piece_of("<C-c>")));
        return .{ .engine = engine.? };
    }

    /// After `forget` of each file.
    pub fn stop(vim: *Vim) void {
        c.blk_vim_destroy(vim.engine);
        vim.copied.deinit(std.heap.c_allocator);
        vim.* = undefined;
    }

    /// The lines of a file of the person, as after `:`. The first one that is wrong, from one.
    pub fn read_settings(vim: *Vim, model: *Model, text: []const u8) ?u32 {
        const window = vim.window_of(model) orelse return null;
        var wrong: ?u32 = null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        var number: u32 = 0;
        while (lines.next()) |whole| {
            number += 1;
            const line = std.mem.trim(u8, whole, " \t\r:");
            if (line.len == 0 or line[0] == '"') continue;
            const result = c.blk_vim_command(vim.engine, window, piece_of(line), 0);
            if (result != c.BLK_OK and wrong == null) wrong = number;
        }
        return wrong;
    }

    /// For the marks that go from one file to another. One without a good name has them too, only in it.
    pub fn name_again(vim: *Vim, model: *const Model) void {
        if (model.vim_window == 0) return;
        _ = c.blk_vim_window_name(vim.engine, model.vim_window, piece_of(model.name));
    }

    /// Null if there are too many.
    fn window_of(vim: *Vim, model: *Model) ?u32 {
        if (model.vim_window != 0) {
            if (!model.vim_has_options) vim.give_options(model);
            return model.vim_window;
        }
        const result = c.blk_vim_window_open(vim.engine, model.document, model.editor, model.view, &model.vim_window);
        if (result != c.BLK_OK) {
            model.vim_window = 0;
            return null;
        }
        vim.name_again(model);
        vim.give_options(model);
        return model.vim_window;
    }

    /// The engine takes no line while a command waits for its answer, as the rest of `:bn | 2` when it
    /// is this file that `:bn` shows. Then they are given after the answer, or before the next key.
    fn give_options(vim: *Vim, model: *Model) void {
        std.debug.assert(model.vim_window != 0);
        if (!vim.has_options) {
            // As the Vim of Atomis, which shows what a search finds, also while it is typed.
            for ([_][]const u8{ "set hlsearch", "set incsearch" }) |line| {
                if (!vim.gives(model, line)) return;
            }
            vim.has_options = true;
        }
        var room: [80]u8 = undefined;
        const comment = std.fmt.bufPrint(&room, "setlocal commentstring={s}", .{comment_of(model.extension())}) catch unreachable;
        if (!vim.gives(model, comment)) return;
        // Tab, `>` and a new line write what the file already has.
        const spaces = if (model.uses_tabs) "noet" else "et";
        const indents = std.fmt.bufPrint(&room, "setlocal ts={d} sw=0 sts=-1 {s}", .{ model.tab_size, spaces }) catch unreachable;
        if (!vim.gives(model, indents)) return;
        model.vim_has_options = true;
    }

    fn gives(vim: *Vim, model: *const Model, line: []const u8) bool {
        const result = c.blk_vim_command(vim.engine, model.vim_window, piece_of(line), 0);
        std.debug.assert(result != c.BLK_INVALID);
        return result != c.BLK_BUSY;
    }

    /// Before the file closes, or the keys are the usual ones again.
    pub fn forget(vim: *Vim, model: *Model) void {
        if (model.vim_window == 0) return;
        std.debug.assert(c.blk_vim_window_close(vim.engine, model.vim_window) == c.BLK_OK);
        model.vim_window = 0;
        model.vim_has_options = false;
    }

    pub const Done = enum { used, unused };

    pub fn key(vim: *Vim, model: *Model, which: u32, now_ms: u64) Done {
        const window = vim.window_of(model) orelse return .unused;
        vim.is_back = which == c.BLK_VIM_CONTROL | 'o' and
            if (vim.state(model)) |now| now.mode == c.BLK_VIM_NORMAL else false;
        var is_unused: u32 = 0;
        if (which != ';' and which != ',') vim.sought = 0;
        vim.has_said = false;
        _ = c.blk_vim_key(vim.engine, window, which, now_ms, &is_unused);
        model.open_hidden();
        return if (is_unused == 1) .unused else .used;
    }

    /// Letters that come together, when each one is a command or a part of it.
    pub fn write(vim: *Vim, model: *Model, text: []const u8, now_ms: u64) void {
        const window = vim.window_of(model) orelse return;
        vim.is_back = false;
        vim.has_said = false;
        if (!std.mem.eql(u8, text, ";") and !std.mem.eql(u8, text, ",")) vim.sought = 0;
        _ = c.blk_vim_text(vim.engine, window, piece_of(text), now_ms);
        model.open_hidden();
    }

    /// Whether letters go in the text, or in the line of a command.
    pub fn is_writing(vim: *Vim, model: *const Model) bool {
        const now = vim.state(model) orelse return false;
        return now.mode == c.BLK_VIM_INSERT or now.mode == c.BLK_VIM_REPLACE or now.mode == c.BLK_VIM_COMMAND_LINE;
    }

    /// The window changed the text or the cursors by itself.
    pub fn follow(vim: *Vim, model: *Model, is_jump: bool) void {
        const window = vim.window_of(model) orelse return;
        _ = c.blk_vim_window_follow(vim.engine, window, @intFromBool(is_jump));
    }

    /// Its texts are there until the next key. Null for a file with the usual keys.
    pub fn state(vim: *Vim, model: *const Model) ?c.blk_vim_state {
        if (model.vim_window == 0) return null;
        var found = sized(c.blk_vim_state);
        const result = c.blk_vim_state_get(vim.engine, model.vim_window, &found);
        return if (result == c.BLK_OK) found else null;
    }

    /// The letter that is marked in the text, or zero.
    pub fn letter_sought(vim: *Vim, model: *const Model) u21 {
        if (vim.sought == 0) return 0;
        const now = vim.state(model) orelse return 0;
        return switch (now.mode) {
            c.BLK_VIM_NORMAL, c.BLK_VIM_VISUAL, c.BLK_VIM_VISUAL_LINE, c.BLK_VIM_VISUAL_BLOCK => vim.sought,
            else => 0,
        };
    }

    /// Whether a key is on its own: Normal mode, with no other one before it that waits.
    pub fn is_at_rest(vim: *Vim, model: *const Model) bool {
        const now = vim.state(model) orelse return false;
        return now.mode == c.BLK_VIM_NORMAL and now.keys.text_bytes == 0;
    }

    pub fn is_inserting(vim: *Vim, model: *const Model) bool {
        const now = vim.state(model) orelse return true;
        return now.mode == c.BLK_VIM_INSERT or now.mode == c.BLK_VIM_REPLACE;
    }

    /// In how long a key that may be the start of another one is on its own. Null if none waits.
    pub fn wait_ms(vim: *const Vim, now_ms: u64) ?u64 {
        const until = c.blk_vim_wait_until(vim.engine);
        return if (until == std.math.maxInt(u64)) null else until -| now_ms;
    }

    pub fn wait_end(vim: *Vim, now_ms: u64) bool {
        return c.blk_vim_wait_end(vim.engine, now_ms) != c.BLK_NOTHING_TO_DO;
    }

    /// Something that it asks for. What only tells how it is, is in `state`.
    pub fn next(vim: *Vim) ?c.blk_vim_event {
        var event = sized(c.blk_vim_event);
        while (c.blk_vim_event_next(vim.engine, &event) == c.BLK_OK) {
            if (event.kind == c.BLK_VIM_EVENT_REQUEST) return event;
            if (event.kind == c.BLK_VIM_EVENT_FIND) vim.sought = @truncate(event.letter);
            if (event.kind == c.BLK_VIM_EVENT_MESSAGE) vim.has_said = true;
            if (event.kind == c.BLK_VIM_EVENT_BELL and vim.is_back) vim.is_out = true;
        }
        return null;
    }

    /// True once if CTRL-O has to go on in the file before: the engine knows the places of each one,
    /// and only the window knows the order of the files.
    pub fn leaves(vim: *Vim) bool {
        defer vim.is_out = false;
        return vim.is_out;
    }

    pub fn answer(vim: *Vim, request: u32, message: []const u8, is_failed: bool, now_ms: u64) void {
        vim.answer_in(0, request, message, is_failed, now_ms);
    }

    /// The same after a command or an action, which may show another file: the keys that wait go on in
    /// the one that is shown by then.
    pub fn answer_shown(vim: *Vim, model: *Model, request: u32, is_failed: bool, now_ms: u64) void {
        vim.answer_in(vim.window_of(model) orelse 0, request, "", is_failed, now_ms);
        _ = vim.window_of(model); // Its options may have waited for this.
    }

    fn answer_in(vim: *Vim, window: u32, request: u32, message: []const u8, is_failed: bool, now_ms: u64) void {
        var reply = sized(c.blk_vim_reply);
        reply.window_number = window;
        reply.is_failed = @intFromBool(is_failed);
        reply.message = piece_of(message);
        _ = c.blk_vim_answer(vim.engine, request, &reply, now_ms);
    }

    pub fn keep_copied(vim: *Vim, text: []const u8, kind: u32) void {
        vim.copied.clearRetainingCapacity();
        // Without memory it is pasted as the text of any other program.
        vim.copied.appendSlice(std.heap.c_allocator, text) catch return;
        vim.copied_kind = kind;
    }

    /// The clipboard, for the request that waits. Null if there was no text.
    pub fn give_pasted(vim: *Vim, text: ?[]const u8, now_ms: u64) void {
        const request = vim.paste;
        vim.paste = 0;
        if (request == 0) return;
        const given = text orelse return vim.answer(request, "Nothing to paste", true, now_ms);
        const gpa = std.heap.c_allocator;
        // In a document each line ends with one byte.
        const own = std.mem.replaceOwned(u8, gpa, given, "\r\n", "\n") catch
            return vim.answer(request, "No memory", true, now_ms);
        defer gpa.free(own);
        var reply = sized(c.blk_vim_reply);
        reply.text = piece_of(own);
        const is_ours = std.mem.eql(u8, own, vim.copied.items);
        const is_lines = std.mem.endsWith(u8, own, "\n");
        reply.text_kind = if (is_ours) vim.copied_kind else if (is_lines) c.BLK_VIM_LINES else c.BLK_VIM_CHARS;
        if (c.blk_vim_answer(vim.engine, request, &reply, now_ms) == c.BLK_INVALID) {
            vim.answer(request, "The clipboard is too long", true, now_ms);
        }
    }

    /// The matches of the search between two places, if they are shown.
    pub fn matches(vim: *Vim, model: *const Model, start_at: u64, end: u64, room: *[matches_max]c.blk_vim_match) []const c.blk_vim_match {
        const now = vim.state(model) orelse return &.{};
        const is_typing = now.mode == c.BLK_VIM_COMMAND_LINE;
        if (now.flags & c.BLK_VIM_STATE_MATCHES == 0 and !is_typing) return &.{};
        const count = c.blk_vim_matches(vim.engine, model.vim_window, start_at, end, room, matches_max);
        return room[0..@min(count, matches_max)];
    }
};

/// How a comment is written in the files with an extension, as Vim wants it in its option.
fn comment_of(extension: []const u8) []const u8 {
    const Family = struct { []const u8, []const []const u8 };
    const families = [_]Family{
        .{ "#\\ %s", &.{ "py", "toml", "yaml", "yml", "sh", "rb", "txt", "cfg", "ini", "env", "mk", "cmake" } },
        .{ "<!--\\ %s\\ -->", &.{ "html", "md", "xml", "svg" } },
        .{ "/*\\ %s\\ */", &.{"css"} },
        .{ "--\\ %s", &.{ "sql", "lua" } },
    };
    for (families) |family| for (family[1]) |one| {
        if (std.ascii.eqlIgnoreCase(one, extension)) return family[0];
    };
    return "//\\ %s";
}

pub fn mode_name(mode: u32) []const u8 {
    return switch (mode) {
        c.BLK_VIM_INSERT => "INSERT",
        c.BLK_VIM_REPLACE => "REPLACE",
        c.BLK_VIM_VISUAL => "VISUAL",
        c.BLK_VIM_VISUAL_LINE => "V-LINE",
        c.BLK_VIM_VISUAL_BLOCK => "V-BLOCK",
        c.BLK_VIM_COMMAND_LINE => "COMMAND",
        else => "NORMAL",
    };
}

test "each key of the window has the one of Vim" {
    try std.testing.expectEqual(c.BLK_VIM_CONTROL | 'd', key_of(.next_match, .{ .ctrl = true }).?);
    try std.testing.expectEqual(c.BLK_VIM_SHIFT | c.BLK_VIM_KEY_TAB, key_of(.outdent, .{ .shift = true }).?);
    // `ctrl+shift+z` is redo too, and Vim has no such key.
    try std.testing.expectEqual(null, key_of(.redo, .{ .ctrl = true, .shift = true }));
    try std.testing.expectEqual(null, key_of(.comment, .{ .ctrl = true }));
    try std.testing.expectEqual(c.BLK_VIM_CONTROL | 'f', key_of_order(.find, .{ .ctrl = true }).?);
    try std.testing.expectEqual(null, key_of_order(.format, .{ .ctrl = true }));
}
