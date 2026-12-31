//! The view of the text: its rows, its cursors, its folds, the keyboard and the mouse.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const action_zig = @import("action.zig");
const Action = action_zig.Action;
const find_zig = @import("find.zig");
const look = @import("look.zig");
const help_zig = @import("help.zig");
const Files = @import("files.zig").Files;
const model_zig = @import("model.zig");
const Model = model_zig.Model;
const Popup = @import("popup.zig").Popup;
const hints_zig = @import("hints.zig");
const peek_zig = @import("peek.zig");
const settings = @import("settings.zig");
const ui_zig = @import("ui.zig");
const vim_zig = @import("vim.zig");
const Vim = vim_zig.Vim;
const overlay_zig = @import("overlay.zig");
const Overlay = overlay_zig.Overlay;
const text_style = look.text_style;

/// Where a click chooses a value to follow, before the numbers.
const glyph_width = 24;
/// Where the arrow of a fold is, after the numbers.
const arrow_width = 26;
/// Above the first line, as in Atomis.
pub const top_space = 14;
/// What stays at each side of the cursor when the text goes sideways, in pixels.
const reveal_margin = 30;
const ruler_letters = 100;
const ruler: [ruler_letters]u8 = @splat('0');
const parts_max = 256;
/// Of a row, that say what they are under the mouse.
const names_max = 64;
const name_key: u64 = 1 << 60;
const note_key: u64 = 1 << 61;
const menu_key: u64 = 1 << 62;
/// Between the presses of a double click.
const click_ns = 500 * std.time.ns_per_ms;
/// After a letter, before asking for proposals, and for the arguments: as Monaco.
const quick_ns = 10 * std.time.ns_per_ms;
const arguments_ns = 120 * std.time.ns_per_ms;
/// The mouse over a name, before saying what it is.
const hover_ns = 300 * std.time.ns_per_ms;
/// For a frame to be on the screen.
const settle_ns = 40 * std.time.ns_per_ms;

pub const Code = struct {
    const Context = gpuzi.Context(Code);
    /// Of the first file. Each one has its own, so gpuzi knows that it is another list.
    const list_key_first: u64 = 1 << 40;
    const ruler_key = 2;
    const rows_key = 16;
    const sticky_key: u64 = 1 << 41;
    const sticky_row_key: u64 = 1 << 42;

    state: State,
    data: struct {
        model: *Model,
        /// Of `Files`. Null with the usual keys.
        vim: ?*Vim = null,
        /// The value that is looked at inside, and whether it is of this file. Of the page.
        peek: ?*const peek_zig.Peek = null,
        /// Of the page.
        leader: ?*const vim_zig.Leader = null,
        /// What the last run and the servers say of each line. It is of the page.
        overlay: *const Overlay,
    },

    const State = struct {
        popup: gpuzi.Entity(Popup),
        edits: u32 = 0,
        /// The last press of the button: a second one soon after it, in the same place, is of a
        /// word, and a third one of a line.
        press_ns: u64 = 0,
        press_place: u64 = 0,
        presses: u32 = 0,
        /// The text or the cursors changed.
        on_change: ?gpuzi.Handler = null,
        /// Escape, when the box of find is open.
        on_escape: ?gpuzi.Handler = null,
        /// A button of the mouse went down over the text.
        on_press: ?gpuzi.Handler = null,
        /// The box that somebody opened to write in it. It has the focus only when it is on the
        /// screen, and what is typed before that comes here.
        box: ?gpuzi.Entity(gpuzi.TextField) = null,
        /// The last one that a timer was asked for.
        arguments_turn: u32 = 0,
        /// The row under the mouse, and the last name that it came over or left.
        hover_row: ?u32 = null,
        hover_x: u32 = 0,
        hover_turn: u32 = 0,
        /// The box with a list is over the text, and what comes from the mouse would be over it.
        is_covered: bool = false,
        /// How far the text is moved to the left, in pixels.
        left: f32 = 0,
        /// The note under the mouse: its line, and which one it is of that line.
        hover_note: ?[2]u32 = null,
        /// The last one that the mouse was over: gpuzi says that it left before it says of a press.
        last_note: [2]u32 = .{ 0, 0 },
        /// The line that wrote what is under the mouse in the output, and the one of its loop, from 1.
        marked: [2]u32 = .{ 0, 0 },
        /// A click before the number of a line, which goes from 1.
        on_glyph: ?gpuzi.HandlerOf(u32) = null,
        /// A click on a note: the line and which one.
        on_note: ?gpuzi.HandlerOf(Pressed) = null,
        /// `peek_zig.press_close` and the others.
        on_peek: ?gpuzi.HandlerOf(u32) = null,
        waits_hints: bool = false,
        /// The menu of the right button, where it is, and the note that it is about: its line and
        /// which one. Without a note it is about the text.
        has_menu: bool = false,
        menu_x: f32 = 0,
        menu_y: f32 = 0,
        menu_note: ?[2]u32 = null,
        /// The line of the value that is looked at inside, from 1. Zero is none in this file.
        peek_line: u32 = 0,
        /// The leader, or a key after it. Zero is a leader that is not a letter.
        on_leader: ?gpuzi.HandlerOf(u32) = null,
    };

    pub const Pressed = packed struct(u64) { line: u32, note: u32 };

    pub fn list_key(code: *const Code) u64 {
        return key_of(code.data.model);
    }

    pub fn key_of(model: *const Model) u64 {
        return list_key_first + model.number;
    }

    pub fn deinit(_: *Code) void {
        // The model belongs to `Files`.
    }

    pub fn do(code: *Code, context: *Context, kind: u32, how: Model.How) void {
        const content = code.data.model.document_info().content;
        _ = code.data.model.run(kind, how);
        code.data.model.find.follow(code.data.model.document_info().content != content);
        code.changed(context);
    }

    /// Something changed the text, the cursors or the folds.
    pub fn changed(code: *Code, context: *Context) void {
        code.data.model.open_hidden();
        if (code.data.vim) |vim| vim.follow(code.data.model, false);
        code.follow(context);
        code.reveal(context);
        code.redraw(context);
    }

    fn follow(code: *Code, context: *Context) void {
        code.data.model.help.follow(code.data.model);
        if (code.data.model.help.completion_state().is_quick == 1) {
            // Without a timer free, somebody asks with the keys.
            _ = context.timers().after(context.on(.tick), quick_ns) catch {};
        }
        code.tend_hints(context);
        const arguments = code.data.model.help.arguments.state();
        if (arguments.is_waiting == 1 and arguments.turn != code.state.arguments_turn) {
            code.state.arguments_turn = arguments.turn;
            const handler = context.on_with(.tick_arguments, arguments.turn);
            _ = context.timers().after(handler, arguments_ns) catch {};
        }
    }

    /// The hints of the server are asked when nobody writes for a moment, and again what it refused.
    fn tend_hints(code: *Code, context: *Context) void {
        const model = code.data.model;
        if (code.state.waits_hints or !(model.help.hints.is_late(model) or model.help.has_refused())) return;
        _ = context.timers().after(context.on(.tick_hints), hints_zig.wait_ns) catch return;
        code.state.waits_hints = true;
    }

    pub fn tick_hints(code: *Code, context: *Context) void {
        const model = code.data.model;
        code.state.waits_hints = false;
        model.help.hints.ask(model);
        model.help.ask_again(model);
        if (model.help.server) |server| server.again();
        code.tend_hints(context);
    }

    // The keys of Vim -----------------------------------------------------------------------------

    fn now_ms(context: *const Context) u64 {
        return context.now_ns() / std.time.ns_per_ms;
    }

    /// The first row that is seen whole.
    fn row_first(code: *const Code, context: *const Context) u32 {
        const scroll = context.scroll_of(code.list_key()) orelse return 0;
        return @intFromFloat(@ceil(@max(scroll[1], 0) / row_high()));
    }

    /// One key for Vim. Unused if it has nothing for it, and the window may do something else.
    pub fn press_vim(code: *Code, context: *Context, vim: *Vim, key: u32) Vim.Done {
        const model = code.data.model;
        const content = model.document_info().content;
        const first = code.row_first(context);
        model.show_from(first);
        const done = vim.key(model, key, now_ms(context));
        code.after_vim(context, vim, first, content);
        return done;
    }

    /// Letters that come together, out of Insert mode.
    fn give_vim(code: *Code, context: *Context, vim: *Vim, text: []const u8) void {
        const model = code.data.model;
        const content = model.document_info().content;
        const first = code.row_first(context);
        model.show_from(first);
        vim.write(model, text, now_ms(context));
        code.after_vim(context, vim, first, content);
    }

    fn snippet(code: *const Code) c.blk_snippet_state {
        var found = std.mem.zeroes(c.blk_snippet_state);
        found.size = @sizeOf(c.blk_snippet_state);
        _ = c.blk_editor_snippet_state(code.data.model.editor, &found);
        return found;
    }

    fn after_vim(code: *Code, context: *Context, vim: *Vim, first: u32, content: u32) void {
        const model = code.data.model;
        const is_edited = model.document_info().content != content;
        if (is_edited) if (vim.state(model)) |now| {
            if (now.flags & c.BLK_VIM_STATE_ALMOST_FULL != 0) model.grow_ahead();
        };
        model.find.follow(is_edited);
        const shown = model.row_shown();
        code.follow(context);
        if (vim.wait_ms(now_ms(context))) |wait| {
            _ = context.timers().after(context.on(.tick_vim), wait * std.time.ns_per_ms) catch {};
        }
        if (shown == first) {
            code.reveal(context);
        } else {
            // gpuzi scrolls as little as it can, so the last row says where the first one is.
            const rows = model.settings.height / look.now.row;
            const wanted = if (shown < first) shown else shown + rows - 1;
            model.is_revealed = true;
            context.reveal_row(code.list_key(), @min(wanted, model.rows_count() -| 1));
        }
        code.redraw(context);
    }

    /// A key that could be the start of another one is on its own now.
    pub fn tick_vim(code: *Code, context: *Context) void {
        const vim = code.data.vim orelse return;
        const model = code.data.model;
        const content = model.document_info().content;
        const first = code.row_first(context);
        model.show_from(first);
        if (vim.wait_end(now_ms(context))) code.after_vim(context, vim, first, content);
    }

    /// False if the action is for the window.
    fn act_in_vim(code: *Code, context: *Context, vim: *Vim, action: Action) bool {
        const held = context.modifiers();
        const key = vim_zig.key_of(action, .{ .shift = held.shift, .ctrl = held.ctrl, .alt = held.alt }) orelse return false;
        const help = &code.data.model.help;
        const was_inserting = vim.is_inserting(code.data.model);
        if (action == .escape) {
            if (help.is_open()) c.blk_completion_cancel(help.completion);
            if (help.arguments.state().count > 0) c.blk_signatures_cancel(help.arguments.signatures);
            const is_normal = if (vim.state(code.data.model)) |now| now.mode == c.BLK_VIM_NORMAL and now.keys.text_bytes == 0 else true;
            if (is_normal and (code.state.has_menu or help.is_telling or code.data.model.find.is_open or code.state.peek_line > 0)) return false;
        }
        if (code.press_vim(context, vim, key) == .used) return true;
        // Out of Insert mode nothing else writes.
        return !was_inserting and switch (action) {
            .enter, .tab, .outdent, .delete_left, .delete_right, .delete_word_left, .delete_word_right, .delete_line_left, .cut, .paste => true,
            else => false,
        };
    }

    fn write_in_vim(code: *Code, context: *Context, vim: *Vim, text: []const u8) void {
        const view = std.unicode.Utf8View.init(text) catch return;
        var letters = view.iterator();
        const first = letters.nextCodepoint() orelse return;
        letters = view.iterator();
        const leads = if (code.data.leader) |leader| leader.takes(first) and vim.is_at_rest(code.data.model) else false;
        // A command, as `r`, takes one of several code points whole, as an emoji with its tone of skin.
        if (!leads and !vim.is_writing(code.data.model)) {
            for (text) |byte| if (byte >= 0x80) return code.give_vim(context, vim, text);
            // Several commands: a fold may have to open between two of them.
            for (0..text.len) |at| code.give_vim(context, vim, text[at..][0..1]);
            return;
        }
        while (letters.nextCodepoint()) |letter| {
            if (code.data.leader) |leader| if (leader.takes(letter) and vim.is_at_rest(code.data.model)) {
                if (code.state.on_leader) |handler| context.tell(handler.with(@as(u32, letter)));
                continue;
            };
            _ = code.press_vim(context, vim, letter);
        }
    }

    /// The leader may be a key that writes nothing, as F5.
    pub fn hear_key(code: *Code, context: *Context, struck: gpuzi.Struck) void {
        const leader = code.data.leader orelse return;
        const vim = code.data.vim orelse return;
        if (struck.what != .press or code.state.box != null or leader.name.len < 2) return;
        if (action_zig.is_command(struck.modifiers) or !vim.is_at_rest(code.data.model)) return;
        var room: [12]u8 = undefined;
        const name = settings.name_of_key(struck, &room) orelse return;
        if (!std.mem.eql(u8, name, leader.name)) return;
        if (code.state.on_leader) |handler| context.tell(handler.with(@as(u32, 0)));
    }

    /// The cursor is seen. After a long jump it is in the middle, with what is around it.
    fn reveal(code: *Code, context: *Context) void {
        const model = code.data.model;
        const row = model.cursor_row();
        const size = context.size_of(code.list_key()) orelse model.size_known();
        const scroll = context.scroll_of(code.list_key()) orelse .{ 0, 0 };
        const first: u32 = @intFromFloat(@max(scroll[1], 0) / row_high());
        const rows: u32 = @intFromFloat(size[1] / row_high());
        const half = rows / 2;
        const last = model.rows_count() -| 1;
        // The lines that stay at the top would hide it.
        const covered = model.sticky_count;
        const wanted = if (row + half < first)
            row -| half
        else if (row > first + rows + half) row + half else if (row < first + covered) row -| covered else row;
        model.is_revealed = true;
        context.reveal_row(code.list_key(), @min(wanted, last));
        code.reveal_sideways(size[0]);
    }

    /// The cursor is not out of a side. In a line that fits, the text goes back to its start.
    fn reveal_sideways(code: *Code, width: f32) void {
        const model = code.data.model;
        const place = if (code.data.vim) |vim| if (vim.state(model)) |now| now.cursor else model.selected()[0].cursor else model.selected()[0].cursor;
        const x: f32 = @floatFromInt(model.box_of(place).left);
        const room = width - model.gutter();
        if (room <= 2 * reveal_margin) return;
        if (x + reveal_margin > code.state.left + room) code.state.left = x + reveal_margin - room;
        if (x < code.state.left + reveal_margin) code.state.left = @max(x - reveal_margin, 0);
        if (x + reveal_margin <= room) code.state.left = 0;
    }

    /// The wheel to a side, or with shift.
    pub fn wheel(code: *Code, context: *Context, wheeled: gpuzi.Wheeled) void {
        const by = if (context.modifiers().shift and wheeled.x == 0) wheeled.y else wheeled.x;
        if (by == 0) return;
        const size = context.size_of(code.list_key()) orelse return;
        const model = code.data.model;
        const room = size[0] - model.gutter();
        const most = @max(model.text_width() + 4 * model.letter - room, 0);
        const left = std.math.clamp(code.state.left + by, 0, most);
        if (left == code.state.left) return;
        code.state.left = left;
        context.notify();
    }

    pub fn tick(code: *Code, context: *Context) void {
        if (code.data.model.help.tick(code.data.model)) {
            _ = context.timers().after(context.on(.tick), quick_ns) catch {};
        }
        code.redraw(context);
    }

    /// Only the last one that was asked for, as each letter starts it again.
    pub fn tick_arguments(code: *Code, context: *Context, turn: u32) void {
        const arguments = &code.data.model.help.arguments;
        if (arguments.state().turn != turn) return;
        c.blk_signatures_tick(arguments.signatures);
        arguments.ask(code.data.model);
        if (code.data.model.help.server) |server| server.again();
        code.redraw(context);
    }

    /// Another file, or the same one after `rest_on`.
    pub fn show(code: *Code, model: *Model, context: *Context, is_same: bool) void {
        // Without the size of the window nobody knows in which row its cursor is.
        if (model != code.data.model) model.resize_as(code.data.model);
        code.data.model = model;
        if (is_same) return code.look_at(model, context);
        code.state.presses = 0;
        code.state.left = 0;
        code.state.hover_note = null;
        code.look_at(model, context);
        code.changed(context);
    }

    /// The file may go away, so the text of another one is here until `show`.
    pub fn rest_on(code: *Code, model: *Model, context: *Context) void {
        if (model != code.data.model) model.resize_as(code.data.model);
        code.data.model = model;
        code.look_at(model, context);
    }

    fn look_at(code: *Code, model: *Model, context: *Context) void {
        const lease = context.lease(code.state.popup) orelse return;
        defer lease.release();
        lease.value.data.model = model;
    }

    /// The line that wrote something, and the one of its loop. Zero is none.
    pub fn mark_lines(code: *Code, lines: [2]u32, context: *Context) void {
        if (std.meta.eql(code.state.marked, lines)) return;
        code.state.marked = lines;
        context.notify();
    }

    /// The servers said something. `before` is the main selection of then: it may have gone to a
    /// definition.
    pub fn heard(code: *Code, before: c.blk_selection, context: *Context) void {
        code.tend_hints(context);
        if (std.meta.eql(before, code.data.model.selected()[0])) return code.redraw(context);
        if (code.data.vim) |vim| vim.follow(code.data.model, true);
        code.changed(context);
    }

    pub fn choose(code: *Code, context: *Context, at: u32) void {
        const content = code.data.model.document_info().content;
        if (!code.data.model.help.accept(code.data.model, at)) return;
        code.data.model.find.follow(code.data.model.document_info().content != content);
        code.changed(context);
    }

    /// Whether a key was for the proposals or for a snippet that is open.
    fn is_for_proposals(code: *Code, context: *Context, action: Action) bool {
        const model = code.data.model;
        const state = model.help.completion_state();
        if (model.help.is_open()) {
            const go: ?u32 = switch (action) {
                .down, .vim_n => c.BLK_COMPLETION_NEXT,
                .up => c.BLK_COMPLETION_PREVIOUS,
                .page_down => c.BLK_COMPLETION_LAST,
                .page_up => c.BLK_COMPLETION_FIRST,
                else => null,
            };
            if (go) |where| {
                _ = c.blk_completion_select(model.help.completion, where);
                model.help.ask_whole();
                code.redraw(context);
                return true;
            }
            const accepts = action == .tab or (action == .enter and state.is_enter == 1);
            if (accepts and state.selected != c.BLK_COMPLETION_NONE) {
                code.choose(context, state.selected);
                return true;
            }
        }
        const arguments = &model.help.arguments;
        if ((action == .up or action == .down) and arguments.state().count > 1) {
            c.blk_signatures_select(arguments.signatures, @intFromBool(action == .down));
            code.redraw(context);
            return true;
        }
        if (action != .tab and action != .outdent) return false;
        const stops = code.snippet();
        if (action == .tab and stops.has_next == 1) {
            code.do(context, c.BLK_DO_SNIPPET_NEXT, .{});
        } else if (action == .outdent and stops.has_previous == 1) {
            code.do(context, c.BLK_DO_SNIPPET_PREVIOUS, .{});
        } else return false;
        return true;
    }

    /// Far from here, as a definition.
    fn go_to(code: *Code, context: *Context, place: u64) void {
        _ = code.data.model.run(c.BLK_DO_MOVE_TO, .{ .place = place });
        code.data.model.find.follow(false);
        if (code.data.vim) |vim| vim.follow(code.data.model, true);
        code.changed(context);
    }

    /// The box over the text is a view of its own, so it is told too.
    pub fn draw_help(code: *Code, context: *Context) void {
        context.notify();
        var popup = context.lease(code.state.popup) orelse return;
        defer popup.release();
        popup.context.notify();
    }

    /// The box with a list comes over the text, or goes away.
    pub fn cover(code: *Code, context: *Context, is_covered: bool) void {
        code.state.is_covered = is_covered;
        if (!is_covered or !code.data.model.help.is_telling) return;
        code.data.model.help.stop_telling();
        code.draw_help(context);
    }

    fn redraw(code: *Code, context: *Context) void {
        code.state.edits +%= 1;
        code.draw_help(context);
        if (code.state.on_change) |handler| context.tell(handler);
    }

    /// What is open goes first, as in Monaco: the box of find, the other cursors, the selection.
    fn escape(code: *Code, context: *Context) void {
        const model = code.data.model;
        if (code.state.has_menu) {
            code.close_menu(context);
        } else if (model.help.is_open()) {
            c.blk_completion_cancel(model.help.completion);
            code.redraw(context);
        } else if (model.help.is_telling) {
            model.help.stop_telling();
            code.redraw(context);
        } else if (model.help.arguments.state().count > 0) {
            c.blk_signatures_cancel(model.help.arguments.signatures);
            code.redraw(context);
        } else if (code.state.peek_line > 0) {
            code.press_peek(context, peek_zig.press_close);
        } else if (model.find.is_open) {
            if (code.state.on_escape) |handler| context.tell(handler);
        } else if (model.selected().len > 1) {
            code.do(context, c.BLK_DO_ONE_CURSOR, .{});
        } else code.do(context, c.BLK_DO_CANCEL, .{});
    }

    pub fn act(code: *Code, context: *Context, action: Action) void {
        if (code.state.box) |box| return give_action(context, box, action);
        if (code.data.vim) |vim| {
            if (vim.is_inserting(code.data.model) and code.is_for_proposals(context, action)) return;
            if (code.act_in_vim(context, vim, action)) return;
        } else if (code.is_for_proposals(context, action)) return;
        if (action_zig.command_of(action)) |command| {
            var how = command[1];
            const moves = @backingInt(action) <= @backingInt(Action.word_right);
            if (moves and context.modifiers().shift) how.flags |= c.BLK_HOW_SELECTING;
            return code.do(context, command[0], how);
        }
        switch (action) {
            .copy, .cut => {
                const text = code.data.model.copy() orelse {
                    code.data.model.help.message = "Too long for the clipboard";
                    return code.redraw(context);
                };
                context.copy(text);
                if (action == .cut) code.do(context, c.BLK_DO_CUT, .{});
            },
            .paste => context.ask_paste(context.on(.pasted)),
            .escape => code.escape(context),
            .propose => {
                code.data.model.help.invoke(code.data.model);
                code.redraw(context);
            },
            .show_signature => {
                c.blk_signatures_ask(code.data.model.help.arguments.signatures);
                code.changed(context);
            },
            .show_words, .definition => {
                const help = &code.data.model.help;
                const place = code.data.model.selected()[0].cursor;
                const is_asked = if (action == .definition) help.ask_definition(code.data.model, place) else help.ask_words(place);
                if (!is_asked) help.message = "No language server for this";
                code.redraw(context);
            },
            .problem_next, .problem_previous => {
                const place = code.data.model.selected()[0].cursor;
                if (code.data.model.help.problem_from(place, action == .problem_next)) |found| {
                    code.go_to(context, found);
                }
            },
            .fold, .unfold => {
                const kind: u32 = if (action == .fold) c.BLK_FOLDS_DO_FOLD else c.BLK_FOLDS_DO_UNFOLD;
                code.fold(context, kind);
            },
            .vim_b, .vim_e, .vim_i, .vim_n, .vim_o, .vim_q, .vim_r, .vim_bracket, .vim_bracket_end => {},
            // The editor did all the others.
            else => unreachable,
        }
    }

    pub fn fold(code: *Code, context: *Context, kind: u32) void {
        if (code.data.model.fold(kind)) code.changed(context);
    }

    pub fn pasted(code: *Code, context: *Context, answer: gpuzi.PasteAnswer) void {
        if (answer != .pasted) return;
        _ = code.data.model.paste(context.told());
        code.data.model.find.follow(true);
        code.changed(context);
    }

    fn give_action(context: *Context, box: gpuzi.Entity(gpuzi.TextField), action: Action) void {
        const same: gpuzi.TextAction = switch (action) {
            .enter => .submit,
            .delete_left => .delete_left,
            .left => .left,
            .right => .right,
            .paste => .paste,
            .select_all => .select_all,
            else => return,
        };
        var field = context.lease(box) orelse return;
        defer field.release();
        field.value.act(&field.context, same);
    }

    pub fn write(code: *Code, context: *Context, typed: gpuzi.Typed) void {
        if (code.state.box) |box| {
            var field = context.lease(box) orelse return;
            defer field.release();
            return field.value.write(&field.context, typed);
        }
        var room: [gpuzi.Typed.size_max]u8 = undefined;
        if (code.data.vim) |vim| return code.write_in_vim(context, vim, typed.slice(&room));
        code.do(context, c.BLK_DO_TYPE, .{ .flags = c.BLK_HOW_KEYBOARD, .text = typed.slice(&room) });
    }

    pub fn point(code: *Code, context: *Context, dragged: gpuzi.Dragged) void {
        if (dragged.what == .release) return;
        const size = context.size_of(code.list_key()) orelse return;
        const scroll = context.scroll_of(code.list_key()) orelse return;
        const x = dragged.fraction_x() * size[0];
        const y = scroll[1] + dragged.fraction_y() * size[1];
        const gutter = code.data.model.gutter();
        const hit = code.data.model.hit(x - gutter + code.state.left, y);
        const is_drag = dragged.what == .drag;
        code.state.box = null;
        if (!is_drag) if (code.state.on_press) |handler| context.tell(handler);
        if (!is_drag) {
            if (x < glyph_width) if (code.state.on_glyph) |handler| {
                return context.tell(handler.with(hit.line + 1));
            };
            const arrow_left = gutter - arrow_width;
            if (x >= arrow_left and x < gutter and code.data.model.press_fold(hit.line)) {
                return code.redraw(context);
            }
            // The numbers of the lines select them whole.
            if (x < arrow_left) code.state.presses = 3 else code.count_press(context, hit.place);
        }
        const modifiers = context.modifiers();
        if (!is_drag and action_zig.is_primary(modifiers)) {
            code.go_to(context, hit.place);
            _ = code.data.model.help.ask_definition(code.data.model, hit.place);
            return;
        }
        const kind = kind_of_press(code.state.presses, is_drag, modifiers.alt);
        const selecting: u32 = if (is_drag or modifiers.shift) c.BLK_HOW_SELECTING else 0;
        code.do(context, kind, .{ .flags = selecting, .place = hit.place, .aside = hit.aside });
    }

    /// gpuzi says nothing when a list is scrolled. But then another row is under the mouse, and with
    /// this the lines that stay at the top and the boxes over the text go where they have to.
    pub fn over_row(code: *Code, context: *Context, hovered: gpuzi.Hovered) void {
        if (!hovered.is_over) return;
        code.state.hover_row = hovered.tag;
        context.notify();
        _ = context.timers().after(context.on(.look_again), settle_ns) catch {};
    }

    /// The names of the row are on the screen now. gpuzi only looks at what is under the mouse when
    /// something happens, and this is something.
    pub fn look_again(_: *Code, _: *Context) void {}

    /// The tag is where the name starts, in pixels.
    pub fn over_word(code: *Code, context: *Context, hovered: gpuzi.Hovered) void {
        code.state.hover_turn +%= 1;
        const help = &code.data.model.help;
        if (help.is_by_mouse) {
            help.stop_telling();
            code.draw_help(context);
        }
        if (!hovered.is_over) return;
        code.state.hover_x = hovered.tag;
        const handler = context.on_with(.tick_hover, code.state.hover_turn);
        _ = context.timers().after(handler, hover_ns) catch {};
    }

    /// The tag is the line of the note, from 1, and which one it is of it.
    pub fn over_note(code: *Code, context: *Context, hovered: gpuzi.Hovered) void {
        code.over_word(context, hovered);
        code.state.hover_note = if (hovered.is_over) .{ hovered.tag >> 4, hovered.tag & 15 } else null;
        if (code.state.hover_note) |found| code.state.last_note = found;
    }

    pub fn press_note(code: *Code, context: *Context, pressed: Pressed) void {
        if (code.state.on_note) |handler| context.tell(handler.with(pressed));
    }

    /// The right button: a menu to copy what is under it, as a value or an error, or the text.
    pub fn press_other(code: *Code, context: *Context, pressed: gpuzi.Pressed) void {
        if (pressed.button != .right) return;
        const model = code.data.model;
        code.state.has_menu = true;
        code.state.menu_x = pressed.x_points();
        code.state.menu_y = pressed.y_points();
        code.state.menu_note = null;
        model.help.stop_telling();
        const scroll = context.scroll_of(code.list_key()) orelse return;
        const hit = model.hit(code.state.menu_x - model.gutter() + code.state.left, scroll[1] + code.state.menu_y);
        const now = model.selected()[0];
        const is_in = hit.place >= @min(now.anchor, now.cursor) and hit.place < @max(now.anchor, now.cursor);
        if (!is_in) return code.do(context, c.BLK_DO_MOVE_TO, .{ .place = hit.place, .aside = hit.aside });
        code.redraw(context);
    }

    pub fn press_other_on_note(code: *Code, context: *Context, pressed: gpuzi.Pressed) void {
        if (pressed.button != .right) return;
        const model = code.data.model;
        const line = code.state.last_note[0];
        const scroll = context.scroll_of(code.list_key()) orelse return;
        if (line == 0 or line > model.lines_count()) return;
        const box = model.box_of(model.end_of_line(line - 1));
        code.state.has_menu = true;
        code.state.menu_note = code.state.last_note;
        code.state.menu_x = model.gutter() - code.state.left + @as(f32, @floatFromInt(box.left)) + 2 * model.letter + pressed.x_points();
        code.state.menu_y = top_space + @as(f32, @floatCast(@as(f64, @floatFromInt(box.top)) - scroll[1])) + pressed.y_points();
        model.help.stop_telling();
        code.redraw(context);
    }

    pub fn close_menu(code: *Code, context: *Context) void {
        code.state.has_menu = false;
        code.redraw(context);
    }

    pub fn copy_from_menu(code: *Code, context: *Context) void {
        code.close_menu(context);
        if (code.note_of_menu()) |note| return context.copy(note.text);
        // Without a selection it is the line.
        if (code.data.model.copy()) |text| return context.copy(text);
        code.data.model.help.message = "Too long for the clipboard";
        code.redraw(context);
    }

    pub fn paste_from_menu(code: *Code, context: *Context) void {
        code.close_menu(context);
        context.ask_paste(context.on(.pasted));
    }

    fn note_of_menu(code: *const Code) ?*const overlay_zig.Note {
        const found = code.state.menu_note orelse return null;
        const line = code.data.overlay.at(found[0]) orelse return null;
        return if (found[1] < line.notes.items.len) &line.notes.items[found[1]] else null;
    }

    fn add_menu(code: *const Code, context: *const Context, builder: *gpuzi.Builder, size: [2]f32) !void {
        const label = if (code.note_of_menu()) |note| switch (note.tone) {
            .value => "Copy value",
            .log, .wrong_log => "Copy log",
            .good_test, .bad_test => "Copy test result",
            .wrong, .warning, .information => "Copy diagnostic",
        } else "Copy";
        try ui_zig.open_menu(builder, .{
            .left = .{ .points = @min(code.state.menu_x, @max(size[0] - look.scaled(220), 0)) },
            .top = .{ .points = @min(code.state.menu_y, @max(size[1] - 70, 0)) },
        }, context.on(.close_menu));
        try ui_zig.menu_item(builder, menu_key, .{ .label = label, .on_click = context.on(.copy_from_menu) });
        if (code.state.menu_note == null) try ui_zig.menu_item(builder, menu_key + 1, .{ .label = "Paste", .on_click = context.on(.paste_from_menu) });
        builder.close();
    }

    pub fn press_peek(code: *Code, context: *Context, what: u32) void {
        if (what == std.math.maxInt(u32)) return;
        if (code.state.on_peek) |handler| context.tell(handler.with(what));
    }

    pub fn tick_hover(code: *Code, context: *Context, turn: u32) void {
        const model = code.data.model;
        if (turn != code.state.hover_turn or model.help.is_open() or code.state.is_covered) return;
        if (code.state.hover_note) |found| {
            const line = code.data.overlay.at(found[0]) orelse return;
            if (found[1] >= line.notes.items.len or line.notes.items[found[1]].more.len == 0) return;
            model.help.tell(line.notes.items[found[1]].more, model.end_of_line(found[0] - 1));
            return code.draw_help(context);
        }
        const row = code.state.hover_row orelse return;
        if (row >= model.rows_count()) return;
        const x = @as(f32, @floatFromInt(code.state.hover_x)) + model.letter / 4;
        const hit = model.hit(x, (@as(f64, @floatFromInt(row)) + 0.5) * row_high());
        _ = model.help.ask_words(hit.place);
        model.help.is_by_mouse = true;
        code.draw_help(context);
    }

    fn count_press(code: *Code, context: *Context, place: u64) void {
        const now = context.now_ns();
        const is_again = now -| code.state.press_ns < click_ns and code.state.press_place == place;
        code.state.presses = if (is_again) code.state.presses % 3 + 1 else 1;
        code.state.press_ns = now;
        code.state.press_place = place;
    }

    /// With alt, only the last cursor changes. A drag is of that one too, also if alt is up by then.
    fn kind_of_press(presses: u32, is_drag: bool, is_alt: bool) u32 {
        const is_last = is_drag or is_alt;
        return switch (presses) {
            2 => if (is_last) c.BLK_DO_LAST_WORD_SELECT else c.BLK_DO_WORD_SELECT,
            3 => if (is_last) c.BLK_DO_LAST_LINE_SELECT else c.BLK_DO_LINE_SELECT,
            else => if (is_drag)
                c.BLK_DO_LAST_MOVE_TO
            else if (is_alt) c.BLK_DO_CREATE_CURSOR else c.BLK_DO_MOVE_TO,
        };
    }

    pub fn describe(code: *const Code, context: *const Context, builder: *gpuzi.Builder) !void {
        const model = code.data.model;
        const size = context.size_of(code.list_key()) orelse model.size_known();
        try builder.open(.{ .fill = look.now.editor, .clips = true, .style = .{
            .grow = 1,
            .basis = .{ .points = 0 },
            .min_height = .{ .points = 0 },
            .padding = .{ .top = top_space },
        } });
        // The font may be another one at any time, so it is always measured.
        if (context.size_of(ruler_key)) |measured| model.letter = measured[0] / ruler_letters;
        try add_ruler(builder);
        // Rows that are counted for another size would be the guess for this one.
        const is_ready = size[0] > 0 and model.letter > 0;
        if (!is_ready) context.next_frame();
        const letter = if (model.letter > 0) model.letter else 0.6 * look.now.size;
        const width: u32 = @intFromFloat(@max(size[0] - model.gutter(), 1));
        if (is_ready) model.resize(width, @intFromFloat(@floor(size[1] / row_high())), letter);
        const count = if (is_ready) model.rows_count() else 0;
        // The rows that nobody saw are counted between frames.
        if (is_ready and !model.count_rows()) context.next_frame();
        // So are the folds after an edit, and the rest of a search.
        if (model.step_folds()) context.next_frame();
        if (model.step_brackets()) context.next_frame();
        if (model.find.step()) context.next_frame();
        if (model.is_revealed) context.next_frame();
        model.is_revealed = false;
        // gpuzi runs out of steps while compiling if all of them are in its list.
        var answers = context.answers(Action, &.{.left}, .act);
        answers.actions = (1 << @typeInfo(Action).@"enum".field_names.len) - 1;
        // On Linux the window has these keys too, for when nobody uses Vim.
        if (code.data.vim == null) answers.actions &= ~context.answers(Action, &.{ .vim_n, .vim_o }, .act).actions;
        const range = try builder.open_rows(.{
            .key = code.list_key(),
            .style = .{
                .grow = 1,
                .basis = .{ .points = 0 },
                .min_height = .{ .points = 0 },
            },
            .pointer = .text,
            .keys = &.{
                .takes_focus = true,
                .measures_size = true,
                .on_text = context.on(.write),
                .on_key = context.on(.hear_key),
                .on_drag = context.on(.point),
                .on_other_press = context.on(.press_other),
                .on_wheel = context.on(.wheel),
                .wheel_modifiers = null,
                .answers = answers,
            },
            .scroll = &.{ .thumb = look.now.p.surface1 },
        }, .{ .count = count, .row_height = row_high() });
        var marks_room: [vim_zig.matches_max]vim_zig.Mark = undefined;
        const caret = code.caret_of_vim();
        const sought = if (code.data.vim) |vim| vim.letter_sought(model) else 0;
        var chosen_room: [model_zig.chosen_max]u8 = undefined;
        // In Visual mode the letter of the cursor is selected too, and the editor does not know it.
        const chosen = model.chosen_text(&chosen_room);
        const marks = code.marks_of_vim(@intCast(range.first), @intCast(range.end), &marks_room);
        // The list describes some rows more than the ones that are seen. All of them are in one frame
        // unless they are too many for it.
        var next: u32 = @intCast(range.first);
        var is_late = false;
        while (next < range.end) {
            const frame = model.frame(next, @intCast(range.end)) orelse break;
            const guides = model.guides_of(&frame);
            var row: Row = .{ .model = model, .frame = &frame, .letter = letter, .guides = guides };
            row.left = code.state.left;
            row.room = @max(size[0] - model.gutter(), 1);
            row.overlay = code.data.overlay;
            row.marked = code.state.marked;
            row.composed = builder.composed(code.list_key());
            row.context = context;
            row.hover_row = code.state.hover_row;
            row.caret = caret;
            row.marks = marks;
            row.sought = sought;
            row.chosen = chosen;
            const start = next;
            for (frame.rows[0..frame.rows_count], 0..) |*one, index| {
                if (one.row < start or one.row != next or one.row >= range.end) continue;
                row.index = @intCast(index);
                row.letters = model.letters_of(one.*) orelse break;
                try row.add(builder, rows_key + one.row);
                next += 1;
            }
            is_late = is_late or frame.is_late != 0;
            if (next == start) break;
        }
        if (model.go_on_colours() or is_late) context.next_frame();
        // The rows that are gone since the list was asked.
        while (next < range.end) : (next += 1) {
            try builder.leaf(.{ .key = rows_key + next, .style = .{ .height = .{ .points = row_high() } } });
            context.next_frame();
        }
        builder.close();
        if (is_ready) try add_ruler_marks(model, builder, size[1]);
        if (is_ready) try code.add_sticky(context, builder);
        if (is_ready) try code.add_peek(context, builder, size);
        if (is_ready) try code.add_popup(context, builder, size);
        if (code.state.has_menu) try code.add_menu(context, builder, size);
        if (is_ready) try code.add_arguments(context, builder);
        builder.close();
    }

    /// Beside the scroll bar: where the errors are in the whole text, and what a search found.
    fn add_ruler_marks(model: *Model, builder: *gpuzi.Builder, height: f32) !void {
        var room: [256]c.blk_ruler_mark = undefined;
        for (model.ruler_marks(@intFromFloat(@max(height, 1)), &room)) |*one| {
            const color = switch (one.look) {
                help_zig.look_error => look.now.p.red,
                help_zig.look_warning => look.now.p.yellow,
                find_zig.look_match => look.now.match,
                find_zig.look_current => look.now.match_current,
                else => continue,
            };
            try builder.leaf(.{ .fill = color, .style = .{
                .position = .absolute,
                .inset = .{ .right = .{ .points = 0 }, .top = .{ .points = top_space + @as(f32, @floatFromInt(one.part.from)) } },
                .width = .{ .points = 6 },
                .height = .{ .points = @floatFromInt(one.part.to - one.part.from) },
            } });
        }
    }

    fn caret_of_vim(code: *const Code) ?Caret {
        const vim = code.data.vim orelse return null;
        const now = vim.state(code.data.model) orelse return null;
        return .{ .box = code.data.model.box_of(now.cursor), .shape = now.cursor_shape, .mode = now.mode };
    }

    /// What the search of Vim found in some rows.
    fn marks_of_vim(code: *const Code, first: u32, end: u32, room: *[vim_zig.matches_max]vim_zig.Mark) []const vim_zig.Mark {
        const vim = code.data.vim orelse return &.{};
        const model = code.data.model;
        if (first >= end) return &.{};
        const place_first = model.hit(0, @floatFromInt(first * look.now.row)).place;
        const place_last = model.hit(1 << 30, @floatFromInt((end - 1) * look.now.row)).place;
        var found_room: [vim_zig.matches_max]c.blk_vim_match = undefined;
        var count: usize = 0;
        for (vim.matches(model, place_first, place_last + 1, &found_room)) |one| {
            if (one.end <= one.start) continue;
            const from = model.box_of(one.start);
            const to = model.box_of(one.end);
            room[count] = .{
                .row_first = from.row,
                .row_last = to.row,
                .left = @floatFromInt(from.left),
                .right = @floatFromInt(to.left),
                .is_current = one.is_current == 1,
            };
            count += 1;
        }
        return room[0..count];
    }

    /// The lines that stay at the top. Each one goes over the ones after it.
    fn add_sticky(code: *const Code, context: *const Context, builder: *gpuzi.Builder) !void {
        const model = code.data.model;
        const scroll = context.scroll_of(code.list_key()) orelse return;
        const top: u64 = @intFromFloat(@max(scroll[1], 0));
        const frame = model.sticky_frame(top) orelse return;
        var row: Row = .{ .model = model, .frame = &frame, .letter = model.letter };
        row.left = code.state.left;
        row.room = @floatFromInt(model.settings.width);
        var index = frame.rows_count;
        while (index > 0) {
            index -= 1;
            const one = frame.rows[index];
            row.index = index;
            row.letters = model.sticky_letters_of(one) orelse return;
            const y: f32 = @floatFromInt(@as(i64, @intCast(one.top)) - @as(i64, @intCast(frame.scroll_top)));
            try builder.open(.{
                .key = sticky_key + one.line,
                .fill = look.now.editor,
                .clips = true,
                .pointer = .pointer,
                .on_click = context.on_with(.go_to_line, one.line),
                .style = .{ .position = .absolute, .inset = .{
                    .left = .{ .points = 0 },
                    .right = .{ .points = 0 },
                    .top = .{ .points = top_space + y },
                } },
            });
            try row.add(builder, sticky_row_key + one.line);
            builder.close();
        }
    }

    pub fn go_to_line(code: *Code, context: *Context, line: u32) void {
        var start: u64 = 0;
        const text = c.blk_document_text(code.data.model.document);
        const position: c.blk_position = .{ .line = line, .column = 0 };
        _ = c.blk_text_position_find(text, position, c.BLK_ENCODING_UTF8, &start);
        code.go_to(context, start);
    }

    /// Under the line of its value, or over it if there is no room below.
    fn add_peek(code: *const Code, context: *const Context, builder: *gpuzi.Builder, size: [2]f32) !void {
        const peek = code.data.peek orelse return;
        const model = code.data.model;
        if (code.state.peek_line == 0 or code.state.peek_line > model.lines_count()) return;
        const scroll = context.scroll_of(code.list_key()) orelse return;
        const end = model.end_of_line(code.state.peek_line - 1);
        const top: f32 = @floatCast(@as(f64, @floatFromInt(model.box_of(end).top)) - scroll[1]);
        if (top < -row_high() or top >= size[1]) return;
        const high = if (context.size_of(peek_zig.box_key)) |own| own[1] else 200;
        const below = top + row_high() + 2;
        const is_above = below + high > size[1] and top - high - 2 >= 0;
        var room: [1024]u8 = undefined;
        try peek_zig.describe(peek, model.line_text(code.state.peek_line - 1, &room), context, builder, .{
            .position = .absolute,
            .inset = .{
                .left = .{ .points = model.gutter() },
                .top = .{ .points = top_space + if (is_above) top - high - 2 else @min(below, @max(size[1] - high, 0)) },
            },
            .width = .{ .points = @max(280, size[0] - model.gutter() - 30) },
        });
    }

    /// Below what is written, or above it if it does not fit there. It stays in its column while a
    /// word is written.
    fn add_popup(code: *const Code, context: *const Context, builder: *gpuzi.Builder, size: [2]f32) !void {
        const model = code.data.model;
        const high = Popup.height(model);
        if (high == 0) return;
        const scroll = context.scroll_of(code.list_key()) orelse return;
        const is_words = !model.help.is_open();
        const box = model.box_of(if (is_words) model.help.words_place else model.start_of_written(model.selected()[0].cursor));
        const top: f32 = @floatCast(@as(f64, @floatFromInt(box.top)) - scroll[1]);
        if (top < 0 or top >= size[1]) return;
        const below = top + row_high();
        const fits = below + high <= size[1] or top < high;
        const x = @as(f32, @floatFromInt(box.left)) - code.state.left;
        try builder.leaf(.{
            .style = .{ .position = .absolute, .inset = .{
                .left = .{ .points = model.gutter() + std.math.clamp(x, 0, @max(size[0] - model.gutter() - 200, 0)) },
                .top = .{ .points = top_space + if (fits) below else top - high },
            } },
            .view = code.state.popup.view(),
            .floats = true,
        });
    }

    /// Above the line of the cursor, where the proposals do not go.
    fn add_arguments(code: *const Code, context: *const Context, builder: *gpuzi.Builder) !void {
        const model = code.data.model;
        const arguments = &model.help.arguments;
        const state = arguments.state();
        if (state.count == 0 or state.active >= arguments.ends.items.len) return;
        const scroll = context.scroll_of(code.list_key()) orelse return;
        const box = model.box_of(model.selected()[0].cursor);
        const top: f32 = @floatCast(@as(f64, @floatFromInt(box.top)) - scroll[1]);
        const high = row_high() + 8;
        const is_above = top >= high;
        // Without room above there is only one place, and it is for the proposals.
        if (!is_above and model.help.is_open()) return;
        try builder.open(.{
            .fill = look.now.p.mantle,
            .border_width = 1,
            .border_color = look.now.p.surface0,
            .floats = true,
            .style = .{
                .position = .absolute,
                .direction = .row,
                .gap = 12,
                .padding = .all(4),
                .inset = .{
                    .left = .{ .points = model.gutter() + @max(@as(f32, @floatFromInt(box.left)) - code.state.left, 0) },
                    .top = .{ .points = top_space + if (is_above) top - high else top + row_high() },
                },
            },
        });
        if (state.count > 1) {
            var room: [32]u8 = undefined;
            const which = std.fmt.bufPrint(&room, "{d}/{d}", .{ state.active + 1, state.count }) catch "";
            try builder.leaf(.{ .text = .{ .bytes = which, .style = text_style(look.now.p.dim) } });
        }
        const now = arguments.now;
        const has_part = state.active == arguments.best and now[1] > now[0];
        const part: gpuzi.Text.Part = .{ .start = now[0], .end = now[1], .color = look.now.p.mauve };
        try builder.leaf(.{ .text = .{
            .bytes = arguments.way(state.active),
            .style = text_style(look.now.p.text),
            .parts = if (has_part) &.{part} else &.{},
        } });
        builder.close();
    }

    /// A text that nobody sees, to know how wide a letter is.
    fn add_ruler(builder: *gpuzi.Builder) !void {
        try builder.leaf(.{
            .key = ruler_key,
            .opacity = 0,
            .style = .{ .position = .absolute },
            .keys = &.{ .measures_size = true },
            .text = .{ .bytes = &ruler, .style = text_style(look.now.p.text) },
        });
    }
};

/// The cursor of Vim, which may be over a letter.
const Caret = struct { box: c.blk_view_box, shape: u32, mode: u32 };

/// A row of a frame. Letters of ASCII go together in one text, and each other one has its own place.
const Row = struct {
    model: *Model,
    frame: *const c.blk_frame,
    letter: f32,
    index: u32 = 0,
    letters: []const c.blk_row_letter = &.{},
    guides: []const c.blk_guide = &.{},
    /// Null for a line that stays at the top.
    context: ?*const gpuzi.Context(Code) = null,
    hover_row: ?u32 = null,
    caret: ?Caret = null,
    marks: []const vim_zig.Mark = &.{},
    /// The letter of `f` and the others, which is seen wherever it is.
    sought: u21 = 0,
    /// What is selected, to show the others that are the same.
    chosen: []const u8 = "",
    /// How far the text is moved to the left, and how much of it is seen.
    left: f32 = 0,
    room: f32 = 0,
    overlay: ?*const Overlay = null,
    marked: [2]u32 = .{ 0, 0 },
    /// What an input method is writing at the cursor.
    composed: ?@typeInfo(@typeInfo(@TypeOf(gpuzi.Builder.composed)).@"fn".return_type.?).optional.child = null,

    fn own(row: *const Row) c.blk_frame_row {
        return row.frame.rows[row.index];
    }

    fn text(row: *const Row) []const u8 {
        return row.frame.text[row.own().text..][0..row.own().bytes];
    }

    fn add(row: *const Row, builder: *gpuzi.Builder, key: u64) !void {
        const number_of = row.own().row;
        const line = if (row.overlay) |overlay| overlay.at(row.own().line + 1) else null;
        const is_bad = if (line) |one| one.number == .bad and one.severity == null else false;
        const wrong: ?gpuzi.Color = if (line) |one| if (one.severity) |severity| color_of_severity(severity) else null else null;
        const is_marked = row.marked[0] == row.own().line + 1;
        const is_loop = row.marked[1] == row.own().line + 1;
        const tint = wrong orelse if (is_bad) look.now.p.red else null;
        try builder.open(.{
            .key = key,
            .fill = if (is_marked) look.mix(look.now.editor, look.now.p.mauve, 0.1) else if (tint) |color| look.mix(look.now.editor, color, 0.08) else if (is_loop) look.mix(look.now.editor, look.now.p.yellow, 0.07) else .transparent,
            .style = .{ .height = .{ .points = row_high() } },
            .keys = if (row.context) |context| &.{ .on_hover = context.on_hover(.over_row, number_of) } else &.{},
        });
        const gutter = row.model.gutter();
        if (if (is_marked) look.now.p.mauve else tint) |color| try builder.leaf(.{ .fill = color, .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 0 }, .top = .{ .points = 0 } },
            .width = .{ .points = 2 },
            .height = .{ .points = row_high() },
        } });
        if (row.own().row_in_line == 0) try row.add_number(builder, gutter, line);
        // What is of the text, which moves to the sides under the numbers.
        try builder.open(.{ .clips = true, .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = gutter }, .right = .{ .points = 0 }, .top = .{ .points = 0 } },
            .height = .{ .points = row_high() },
        } });
        try row.add_guides(builder);
        try row.add_marks(builder);
        try row.add_marks_of_vim(builder);
        if (row.chosen.len > 0) try row.add_same(builder);
        try row.add_selections(builder);
        try row.add_blanks(builder);
        try row.add_letters(builder);
        if (row.sought != 0) try row.add_sought(builder);
        try row.add_problems(builder);
        try row.add_caret(builder);
        for (row.frame.cursors[0..row.frame.cursors_count]) |cursor| {
            if (cursor.row != row.index) continue;
            if (row.caret) |caret| {
                const is_own = cursor.selection == 0 or caret.mode == c.BLK_VIM_VISUAL_BLOCK;
                const is_typing = caret.shape == c.BLK_VIM_CURSOR_BAR;
                if (is_own and !(is_typing and row.composed != null)) continue;
            }
            const x = row.x_of(cursor.at);
            const is_composing = cursor.selection == 0 and row.composed != null;
            if (is_composing) try row.add_composed(builder, x) else try row.add_box(builder, x, 2, look.now.p.mauve);
        }
        if (row.hover_row == number_of) try row.add_names(builder);
        if (line) |one| try row.add_notes(builder, one);
        builder.close();
        builder.close();
    }

    fn color_of_severity(severity: @import("wire.zig").Severity) gpuzi.Color {
        return switch (severity) {
            .@"error" => look.now.p.red,
            .warning => look.now.p.yellow,
            .information, .hint => look.now.p.blue,
        };
    }

    fn add_number(row: *const Row, builder: *gpuzi.Builder, gutter: f32, line: ?*const overlay_zig.Line) !void {
        const p = &look.now.p;
        const line_of = row.own().line;
        if (line) |one| if (one.glyph == .chosen) try builder.leaf(.{ .fill = p.mauve, .radius = 4, .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = 6 }, .top = .{ .points = row_high() / 2 - 4 } },
            .width = .{ .points = 8 },
            .height = .{ .points = 8 },
        } });
        var room: [16]u8 = undefined;
        const number = std.fmt.bufPrint(&room, "{d}", .{line_of + 1}) catch unreachable;
        const color = if (line) |one| switch (one.number) {
            .usual => p.surface1,
            .good => p.green,
            .bad => p.red,
        } else p.surface1;
        const x = gutter - arrow_width - @as(f32, @floatFromInt(number.len)) * row.letter;
        try add_text(builder, x, number, &.{}, text_style(color));
        if (row.model.fold_at(line_of)) |fold| {
            // The arrow of one that is open is seen with the mouse in its row, as in Monaco.
            const is_closed = fold.is_collapsed == 1;
            if (!is_closed and row.hover_row != row.own().row) return;
            try add_text(builder, gutter - arrow_width + 4, if (is_closed) "›" else "⌄", &.{}, text_style(if (is_closed) p.text else p.dim));
        }
    }

    /// The values, the logs, the problems and the tests of the line, after its text.
    fn add_notes(row: *const Row, builder: *gpuzi.Builder, line: *const overlay_zig.Line) !void {
        if (line.notes.items.len == 0) return;
        const context = row.context orelse return;
        const p = &look.now.p;
        try builder.open(.{ .style = .{
            .position = .absolute,
            .direction = .row,
            .gap = 2 * row.letter,
            .align_items = .center,
            .height = .{ .points = row_high() },
            .inset = .{ .left = .{ .points = Model.pixels(row.own().width) + 2 * row.letter - row.left }, .top = .{ .points = 0 } },
        } });
        for (line.notes.items, 0..) |*note, index| {
            if (index == 16) break;
            const color = switch (note.tone) {
                .value => if (note.is_old) p.dim else p.overlay,
                .log => p.dim,
                .wrong_log, .wrong, .bad_test => p.red,
                .warning => p.yellow,
                .information => p.blue,
                .good_test => look.now.green_dim,
            };
            const is_lens = switch (note.tone) {
                .value, .log, .wrong_log => false,
                else => true,
            };
            var style = text_style(color);
            if (is_lens) {
                style.family = look.family(.italic);
                style.size = look.scaled(12);
                style.line_height = row_high() / style.size;
            }
            const tag = line.line << 4 | @as(u32, @intCast(index));
            try builder.open(.{
                .key = note_key | tag,
                .keys = &.{ .on_hover = context.on_hover(.over_note, tag), .on_other_press = context.on(.press_other_on_note) },
                .pointer = if (note.probe.len > 0) .pointer else .text,
                .on_click = if (note.probe.len > 0) context.on_with(.press_note, Code.Pressed{ .line = line.line, .note = @intCast(index) }) else null,
                .style = .{ .shrink = 0 },
            });
            // The text changed since the program said it.
            const struck: []const gpuzi.Text.Part = &.{.{ .start = 0, .end = @intCast(note.text.len), .is_struck = true }};
            try builder.leaf(.{
                .paint = if (note.probe.len > 0) &.{ .hovered_color = p.mauve } else null,
                .text = .{ .bytes = note.text, .style = style, .parts = if (note.is_old) struck else &.{} },
            });
            // In a text that is written, a label would be a part of it, and nobody would hear it.
            const role: gpuzi.Role = switch (note.tone) {
                .wrong, .bad_test, .wrong_log => .alert,
                else => .status,
            };
            if (note.probe.len == 0) try builder.say(.{ .role = role, .name = note.text });
            builder.close();
        }
        builder.close();
    }

    fn add_marks_of_vim(row: *const Row, builder: *gpuzi.Builder) !void {
        for (row.marks) |mark| {
            const number = row.own().row;
            if (number < mark.row_first or number > mark.row_last) continue;
            const start = if (number == mark.row_first) row.past_hints(mark.left) else Model.pixels(row.own().start_width);
            const end = if (number == mark.row_last) mark.right else Model.pixels(row.own().width);
            const color = if (mark.is_current) look.now.match_current else look.now.match;
            if (end > start) try row.add_box(builder, start, end - start, color);
        }
    }

    fn add_caret(row: *const Row, builder: *gpuzi.Builder) !void {
        const caret = row.caret orelse return;
        if (caret.box.row != row.own().row or row.context == null) return;
        const left = row.caret_left(caret);
        const width = row.width_at(left);
        const color = look.now.caret_block;
        switch (caret.shape) {
            c.BLK_VIM_CURSOR_BAR => if (row.composed == null) try row.add_box(builder, left, 2, color),
            c.BLK_VIM_CURSOR_BLOCK => {
                try row.add_box(builder, left, width, color);
                // The letter under it, in the colour of what is behind the text.
                for (row.letters) |one| {
                    if (@abs(Model.pixels(one.left) - left) >= 1) continue;
                    const letter = row.text()[one.range.start..one.range.end];
                    if (letter.len > 0 and letter[0] != '\t') try add_text(builder, left - row.left, letter, &.{}, text_style(look.now.editor));
                    break;
                }
            },
            c.BLK_VIM_CURSOR_HIDDEN => {},
            else => try row.add_low_box(builder, left, width, if (caret.shape == c.BLK_VIM_CURSOR_HALF) row_high() / 2 else 3),
        }
    }

    /// A bar is between two letters, and anything else is over one.
    fn caret_left(row: *const Row, caret: Caret) f32 {
        const left: f32 = @floatFromInt(caret.box.left);
        return if (caret.shape == c.BLK_VIM_CURSOR_BAR) left else row.past_hints(left);
    }

    /// Where the letter of a place starts: a hint of the server before it is not of it. The same place
    /// if there are only hints until the end.
    fn past_hints(row: *const Row, left: f32) f32 {
        const pieces = row.frame.pieces[row.own().pieces..][0..row.own().pieces_count];
        var piece: usize = 0;
        for (row.letters) |one| {
            if (Model.pixels(one.left) - left <= -1) continue;
            while (piece < pieces.len and pieces[piece].range.end <= one.range.start) piece += 1;
            const is_hint = piece < pieces.len and pieces[piece].range.start <= one.range.start and row.ink_of(pieces[piece]).is_hint;
            if (!is_hint) return if (Model.pixels(one.left) - left < 1) left else Model.pixels(one.left);
        }
        return left;
    }

    /// Of the letter that starts there. After the last one it is the usual one.
    fn width_at(row: *const Row, left: f32) f32 {
        for (row.letters) |one| {
            if (@abs(Model.pixels(one.left) - left) >= 1) continue;
            return @max(Model.pixels(one.right) - left, row.letter / 2);
        }
        return row.letter;
    }

    /// Boxes that nobody sees, which say when the mouse comes over a name.
    fn add_names(row: *const Row, builder: *gpuzi.Builder) !void {
        const letters = row.text();
        const context = row.context orelse return;
        var at: u32 = 0;
        for (0..names_max) |_| {
            while (at < letters.len and !is_of_name(letters[at])) at += 1;
            const start = at;
            while (at < letters.len and is_of_name(letters[at])) at += 1;
            if (start == at) return;
            const left = row.x_of(start);
            const x: u32 = @intFromFloat(left);
            try builder.leaf(.{
                .key = name_key | @as(u64, row.own().row) << 24 | (x & 0xFF_FFFF),
                .keys = &.{ .on_hover = context.on_hover(.over_word, x) },
                .style = .{
                    .position = .absolute,
                    .inset = .{ .left = .{ .points = left - row.left }, .top = .{ .points = 0 } },
                    .width = .{ .points = row.x_of(at) - left },
                    .height = .{ .points = row_high() },
                },
            });
        }
    }

    fn is_of_name(letter: u8) bool {
        return std.ascii.isAlphanumeric(letter) or letter == '_' or letter == '$' or letter >= 0x80;
    }

    /// Over the letters that are after it, which are still there.
    fn add_composed(row: *const Row, builder: *gpuzi.Builder, x: f32) !void {
        const composed = row.composed.?;
        try builder.open(.{ .fill = look.now.p.surface0, .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = x - row.left }, .top = .{ .points = 0 } },
            .height = .{ .points = row_high() },
        } });
        try builder.leaf(.{ .text = .{ .bytes = composed.text, .style = text_style(look.now.p.mauve) } });
        builder.close();
    }

    fn add_guides(row: *const Row, builder: *gpuzi.Builder) !void {
        for (row.guides) |guide| {
            const is_down = guide.kind == c.BLK_GUIDE_INDENT or guide.kind == c.BLK_GUIDE_PAIR;
            if (guide.row != row.own().row or !is_down) continue;
            const color = if (guide.is_active == 1) look.now.p.surface1 else look.now.p.surface0;
            try row.add_box(builder, Model.pixels(guide.x), 1, color);
        }
    }

    fn add_selections(row: *const Row, builder: *gpuzi.Builder) !void {
        for (row.frame.selections[0..row.frame.selections_count]) |one| {
            if (one.row != row.index) continue;
            const start = row.x_of(one.range.start);
            var end = row.x_of(one.range.end);
            // The line break is selected too.
            if (one.row_flags & c.BLK_ROW_ENDS == 0) end += row.letter;
            if (end > start) try row.add_box(builder, start, end - start, look.now.p.surface1);
        }
    }

    /// The others that are the same as what is selected, in big letters or small ones.
    fn add_same(row: *const Row, builder: *gpuzi.Builder) !void {
        const text_of = row.text();
        var at, const last = row.bytes_seen();
        while (std.ascii.findIgnoreCasePos(text_of[0..last], at, row.chosen)) |found| {
            at = @intCast(found + row.chosen.len);
            const x = row.x_of(@intCast(found));
            try row.add_box(builder, x, row.x_of(at) - x, look.now.p.surface0);
        }
    }

    /// The blanks that are selected.
    fn add_blanks(row: *const Row, builder: *gpuzi.Builder) !void {
        for (row.frame.pieces[row.own().pieces..][0..row.own().pieces_count]) |piece| {
            if (piece.flags & c.BLK_PIECE_BLANKS == 0) continue;
            for (piece.range.start..piece.range.end) |index| {
                const place: u32 = @intCast(index);
                const x = row.x_of(place);
                if (x < row.left or x > row.left + row.room) continue;
                const is_tab = row.text()[index] == '\t';
                try add_text(builder, x - row.left + if (is_tab) 0 else (row.x_of(place + 1) - x - row.letter) / 2, if (is_tab) "→" else "·", &.{}, text_style(look.now.p.dim));
            }
        }
    }

    /// What find found, behind the letters.
    fn add_marks(row: *const Row, builder: *gpuzi.Builder) !void {
        const own_row = row.own();
        const marks = row.frame.decorations[own_row.decorations..][0..own_row.decorations_count];
        for (marks) |one| {
            const color = switch (one.decoration.look) {
                find_zig.look_match => look.now.match,
                find_zig.look_current => look.now.match_current,
                find_zig.look_scope => look.now.match_scope,
                model_zig.look_match => look.now.p.surface1,
                else => continue,
            };
            const start = row.x_of(one.range.start);
            const end = row.x_of(one.range.end);
            if (end > start) try row.add_box(builder, start, end - start, color);
        }
    }

    /// A line under what is wrong.
    fn add_problems(row: *const Row, builder: *gpuzi.Builder) !void {
        const own_row = row.own();
        const marks = row.frame.decorations[own_row.decorations..][0..own_row.decorations_count];
        for (marks) |one| {
            const color = switch (one.decoration.look) {
                help_zig.look_error => look.now.p.red,
                help_zig.look_warning => look.now.p.yellow,
                else => continue,
            };
            const start = row.x_of(one.range.start);
            const width = @max(row.x_of(one.range.end) - start, row.letter / 2);
            try builder.leaf(.{ .fill = color, .style = .{
                .position = .absolute,
                .inset = .{ .left = .{ .points = start - row.left }, .top = .{ .points = row_high() - 3 } },
                .width = .{ .points = width },
                .height = .{ .points = 2 },
            } });
        }
    }

    fn add_letters(row: *const Row, builder: *gpuzi.Builder) !void {
        const letters = row.text();
        var piece: u32 = 0;
        // Only what is seen: a line may be much longer than the window.
        var run_start, const last = row.bytes_seen();
        var parts: [parts_max]gpuzi.Text.Part = undefined;
        while (run_start < last) {
            var end = run_start;
            while (end < last and is_plain(letters, end)) end += 1;
            // A tab, or a letter with all that is joined to it.
            if (end == run_start) end = row.letter_end(end);
            if (letters[run_start] != '\t') {
                try row.add_run(builder, row.x_of(run_start), run_start, end, &piece, &parts);
            }
            run_start = end;
        }
    }

    /// The letter that was sought, over itself and in a box: `;` and `,` go to any one that is seen. The
    /// one of the cursor is seen already.
    fn add_sought(row: *const Row, builder: *gpuzi.Builder) !void {
        var room: [4]u8 = undefined;
        const letter = room[0 .. std.unicode.utf8Encode(row.sought, &room) catch return];
        if (letter[0] <= ' ') return;
        const text_of = row.text();
        const pieces = row.frame.pieces[row.own().pieces..][0..row.own().pieces_count];
        var piece: usize = 0;
        var at, const last = row.bytes_seen();
        while (std.mem.findPos(u8, text_of[0..last], at, letter)) |found| {
            at = @intCast(found + letter.len);
            while (piece < pieces.len and pieces[piece].range.end <= found) piece += 1;
            // A hint of the server is not in the text, and no key goes there.
            if (piece < pieces.len and pieces[piece].range.start <= found and row.ink_of(pieces[piece]).is_hint) continue;
            const x = row.x_of(@intCast(found));
            if (row.caret) |caret| if (caret.box.row == row.own().row and @abs(row.caret_left(caret) - x) < 1) continue;
            const part: gpuzi.Text.Part = .{ .start = 0, .end = @intCast(letter.len), .family = look.family(.bold) };
            try row.add_box(builder, x, row.x_of(at) - x, look.now.p.yellow);
            try add_text(builder, x - row.left, letter, &.{part}, text_style(look.now.editor));
        }
    }

    /// From the first letter that is not out of the left side to the last one before the right one.
    fn bytes_seen(row: *const Row) [2]u32 {
        if (row.letters.len == 0) return .{ 0, 0 };
        const first = row.letter_from(row.left);
        const last = row.letter_from(row.left + row.room);
        return .{ row.letters[first].range.start, row.letters[last].range.end };
    }

    /// The last letter that starts at a pixel of the line or before it.
    fn letter_from(row: *const Row, x: f32) usize {
        var low: usize = 0;
        var high = row.letters.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (Model.pixels(row.letters[middle].left) <= x) low = middle else high = middle;
        }
        return low;
    }

    /// Whether it is a letter of ASCII with nothing joined to it, which goes with the ones beside it.
    fn is_plain(letters: []const u8, at: u32) bool {
        if (letters[at] == '\t' or letters[at] >= 0x80) return false;
        return at + 1 == letters.len or letters[at + 1] < 0x80;
    }

    fn letter_end(row: *const Row, at: u32) u32 {
        return row.letters[row.letter_at(at)].range.end;
    }

    fn add_run(
        row: *const Row,
        builder: *gpuzi.Builder,
        x: f32,
        start: u32,
        end: u32,
        piece: *u32,
        room: *[parts_max]gpuzi.Text.Part,
    ) !void {
        if (start == end) return;
        const pieces = row.frame.pieces[row.own().pieces..][0..row.own().pieces_count];
        var count: usize = 0;
        while (piece.* < pieces.len and count < room.len) {
            const one = pieces[piece.*];
            if (one.range.start >= end) break;
            const from = @max(one.range.start, start);
            const to = @min(one.range.end, end);
            if (from < to) {
                const own_ink = row.ink_of(one);
                var part: gpuzi.Text.Part = .{ .start = from - start, .end = to - start, .color = own_ink.color };
                // What is not in the text has something behind it.
                if (own_ink.is_hint) try row.add_box(builder, row.x_of(from), row.x_of(to) - row.x_of(from), look.now.surface0_dim);
                if (own_ink.face != .plain) part.family = look.family(own_ink.face);
                if (count > 0 and is_same_part(room[count - 1], part)) {
                    room[count - 1].end = part.end;
                } else if (own_ink.face != .plain or !std.meta.eql(own_ink.color, look.now.p.text)) {
                    // The colour of the whole text needs no part.
                    room[count] = part;
                    count += 1;
                }
            }
            // The rest of it is in the next run.
            if (one.range.end > end) break;
            piece.* += 1;
        }
        try add_text(builder, x - row.left, row.text()[start..end], room[0..count], text_style(look.now.p.text));
    }

    /// Whether it goes on from the one before, and looks as it does.
    fn is_same_part(before: gpuzi.Text.Part, part: gpuzi.Text.Part) bool {
        var moved = part;
        moved.start = before.start;
        moved.end = before.end;
        return before.end == part.start and std.meta.eql(before, moved);
    }

    fn ink_of(row: *const Row, piece: c.blk_row_piece) look.Ink {
        for (row.frame.looks[piece.looks..][0..piece.looks_count]) |one| {
            if (one == hints_zig.look_hint) return .{ .color = look.now.p.overlay, .face = .plain, .is_hint = true };
            if (one >= model_zig.look_pair and one - model_zig.look_pair < look.pairs_count) {
                return .{ .color = look.now.pairs[one - model_zig.look_pair], .face = .plain };
            }
        }
        return look.ink_of(row.model.type_name(piece.token));
    }

    fn x_of(row: *const Row, at: u32) f32 {
        if (at >= row.own().bytes) return Model.pixels(row.own().width);
        return Model.pixels(row.letters[row.letter_at(at)].left);
    }

    /// The letter that has a byte of the row.
    fn letter_at(row: *const Row, at: u32) usize {
        std.debug.assert(at < row.own().bytes);
        var low: usize = 0;
        var high = row.letters.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (row.letters[middle].range.start <= at) low = middle else high = middle;
        }
        return low;
    }

    fn add_low_box(row: *const Row, builder: *gpuzi.Builder, x: f32, width: f32, height: f32) !void {
        try builder.leaf(.{ .fill = look.now.caret_block, .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = x - row.left }, .top = .{ .points = row_high() - height } },
            .width = .{ .points = width },
            .height = .{ .points = height },
        } });
    }

    fn add_box(row: *const Row, builder: *gpuzi.Builder, x: f32, width: f32, color: gpuzi.Color) !void {
        try builder.leaf(.{ .fill = color, .style = .{
            .position = .absolute,
            .inset = .{ .left = .{ .points = x - row.left }, .top = .{ .points = 0 } },
            .width = .{ .points = width },
            .height = .{ .points = row_high() },
        } });
    }
};

fn row_high() f32 {
    return @floatFromInt(look.now.row);
}

fn add_text(builder: *gpuzi.Builder, x: f32, bytes: []const u8, parts: []const gpuzi.Text.Part, style: gpuzi.Text.Style) !void {
    try builder.leaf(.{
        .style = .{ .position = .absolute, .inset = .{ .left = .{ .points = x } } },
        .text = .{ .bytes = bytes, .style = style, .parts = parts },
    });
}
