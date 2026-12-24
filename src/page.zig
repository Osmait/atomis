//! The window: the text, the box of find above it and a line below it that says how things are.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const action_zig = @import("action.zig");
const find_zig = @import("find.zig");
const look = @import("look.zig");
const quick_zig = @import("quick.zig");
const Action = action_zig.Action;
const Order = action_zig.Order;
const Code = @import("code.zig").Code;
const Files = @import("files.zig").Files;
const Model = @import("model.zig").Model;
const Popup = @import("popup.zig").Popup;
const vim_zig = @import("vim.zig");
const Quick = quick_zig.Quick;
const Row = quick_zig.Row;

/// Between two looks at whether somebody else wrote the file.
pub const look_ns = 2 * std.time.ns_per_s;

fn create_field(gpa: std.mem.Allocator, ui: *gpuzi.Ui, name: []const u8, placeholder: []const u8, bytes_max: u32) !gpuzi.Entity(gpuzi.TextField) {
    var field: gpuzi.TextField = try .init(gpa, .{
        .bytes_max = bytes_max,
        .name = name,
        .placeholder = placeholder,
        .text = look.text_style(look.ink),
        .caret_color = look.caret_color,
        .border_focused = look.accent,
        .box = .{
            .style = .{ .padding = .all(4) },
            .fill = look.base,
            .radius = 4,
            .border_width = 1,
            .border_color = look.border,
        },
    });
    errdefer field.deinit();
    return ui.create(gpuzi.TextField, field);
}

/// Makes the window over some open files, and gives the focus to the text of the current one.
pub fn show(gpa: std.mem.Allocator, ui: *gpuzi.Ui, files: *Files) !gpuzi.Entity(Page) {
    const model = &files.current().model;
    const popup = try ui.create(Popup, .{ .data = .{ .model = model } });
    const code = try ui.create(Code, .{
        .state = .{ .popup = popup },
        .data = .{ .model = model },
    });
    const find = try create_field(gpa, ui, "Find", "Find", find_zig.bytes_max);
    const replace = try create_field(gpa, ui, "Replace", "Replace", find_zig.bytes_max);
    // Without any letter gpuzi gives a box no height, and what it asks for is under it.
    const quick = try create_field(gpa, ui, "Go to or run", " ", quick_zig.bytes_max);
    const page = try ui.create(Page, .{
        .state = .{ .code = code, .find = find, .replace = replace, .quick = quick },
        .data = .{ .files = files },
    });
    // They are made before the page, so each one hears of it here.
    var popup_lease = ui.lease(popup).?;
    defer popup_lease.release();
    popup_lease.value.state.on_choose = code.on(.choose);
    var code_lease = ui.lease(code).?;
    defer code_lease.release();
    code_lease.value.state.on_change = page.on(.follow);
    code_lease.value.state.on_escape = page.on(.close_find);
    code_lease.value.state.on_press = page.on(.leave_quick);
    var find_lease = ui.lease(find).?;
    defer find_lease.release();
    find_lease.value.state.on_change = page.on(.written);
    find_lease.value.state.on_submit = page.on(.submit);
    var replace_lease = ui.lease(replace).?;
    defer replace_lease.release();
    replace_lease.value.state.on_change = page.on(.written);
    replace_lease.value.state.on_submit = page.on(.submit_replace);
    var quick_lease = ui.lease(quick).?;
    defer quick_lease.release();
    quick_lease.value.state.on_change = page.on(.write_quick);
    quick_lease.value.state.on_submit = page.on(.submit_quick);
    if (files.vim) |*vim| code_lease.value.data.vim = vim;
    ui.show(page);
    ui.ask_focus(code, Code.key_of(model));
    return page;
}

pub const Page = struct {
    const Context = gpuzi.Context(Page);
    const page_key = 1;

    state: State,
    data: Data,

    pub const State = struct {
        code: gpuzi.Entity(Code),
        find: gpuzi.Entity(gpuzi.TextField),
        replace: gpuzi.Entity(gpuzi.TextField),
        quick: gpuzi.Entity(gpuzi.TextField),
        has_replace: bool = false,
    };

    pub const Data = struct {
        files: *Files,
        quick: Quick = .{},
        /// The file that somebody wants to close with changes: the second time it is closed.
        closing: ?*const anyopaque = null,
        /// The window was asked to close, which nobody can stop. A macro may go on until the next frame.
        is_leaving: bool = false,
        message: []const u8 = "",
        message_room: [128]u8 = undefined,
    };

    pub fn deinit(page: *Page) void {
        page.data.quick.close();
        // The files belong to `main`.
    }

    fn model_of(page: *const Page) *Model {
        return &page.data.files.current().model;
    }

    pub fn act(page: *Page, context: *Context, order: Order) void {
        page.data.message = "";
        if (page.act_in_vim(context, order)) return context.notify();
        switch (order) {
            .save => _ = page.save(),
            .save_all => _ = page.save_all(context),
            .find, .replace => page.open_find(context, order == .replace),
            .find_next => page.go(context, c.BLK_FINDING_NEXT),
            .find_previous => page.go(context, c.BLK_FINDING_PREVIOUS),
            .replace_all => page.go(context, c.BLK_FINDING_REPLACE_ALL),
            .find_case => page.flip(context, c.BLK_FINDING_MATCHING_CASE),
            .find_word => page.flip(context, c.BLK_FINDING_WHOLE_WORD),
            .find_regex => page.flip(context, c.BLK_FINDING_REGEX),
            .find_scope => {
                page.model_of().find.scope();
                page.found(context);
            },
            .quick_open => page.open_quick(context, .files),
            .quick_line => page.open_quick(context, .line),
            .quick_command => page.open_quick(context, .commands),
            .quick_symbol => page.open_quick(context, .symbols),
            .project_symbol => page.open_quick(context, .project_symbols),
            .problems => page.open_quick(context, .problems),
            .references => page.open_quick(context, .references),
            .fixes => page.open_quick(context, .fixes),
            .rename => page.open_quick(context, .name),
            .format => if (!page.data.files.work.ask_format(page.model_of())) {
                page.say("No language server formats this", .{});
            },
            .next_file, .previous_file => {
                page.data.files.step(order == .next_file);
                page.show_file(context);
            },
            .close_file => page.close_file(context),
            .go_back => if (page.data.files.go_back()) page.show_file(context),
            .vim => page.flip_vim(context),
        }
        context.notify();
    }

    /// The keys that are of the list, and not of the text of its box.
    pub fn act_in_box(page: *Page, context: *Context, action: Action) void {
        switch (action) {
            .up => page.data.quick.move(-1),
            .down => page.data.quick.move(1),
            .page_up => page.data.quick.move(-quick_zig.rows_max),
            .page_down => page.data.quick.move(quick_zig.rows_max),
            else => page.close_quick(context),
        }
        context.notify();
    }

    pub fn act_in_find(page: *Page, context: *Context, _: Action) void {
        page.close_find(context);
    }

    // The keys of Vim -----------------------------------------------------------------------------

    fn now_ms(context: *const Context) u64 {
        return context.now_ns() / std.time.ns_per_ms;
    }

    /// Some keys of the window are of Vim while the text has the focus.
    fn act_in_vim(page: *Page, context: *Context, order: Order) bool {
        const vim = if (page.data.files.vim) |*vim| vim else return false;
        const focus = context.focus() orelse return false;
        if (page.data.quick.is_open or focus.key != Code.key_of(page.model_of())) return false;
        const held = context.modifiers();
        const key = vim_zig.key_of_order(order, .{ .shift = held.shift, .ctrl = held.ctrl, .alt = held.alt }) orelse return false;
        var code = context.lease(page.state.code) orelse return false;
        defer code.release();
        // Who presses `ctrl+w` for a window of Vim does not want to close the file.
        return code.value.press_vim(&code.context, vim, key) == .used or order == .close_file;
    }

    fn flip_vim(page: *Page, context: *Context) void {
        const files = page.data.files;
        const wrong = files.flip_vim() catch |failure| return page.say("Cannot use the keys of Vim: {t}", .{failure});
        {
            var code = context.lease(page.state.code) orelse return;
            defer code.release();
            code.value.data.vim = if (files.vim) |*vim| vim else null;
            code.value.changed(&code.context);
        }
        if (wrong) |line| {
            page.say("Line {d} of the settings of Vim is wrong", .{line});
        } else page.say("{s}", .{if (files.vim == null) "The usual keys" else "The keys of Vim"});
    }

    /// What Vim asks of the window.
    fn hear_vim(page: *Page, context: *Context) void {
        for (0..64) |_| {
            // A command may change which keys there are.
            const vim = if (page.data.files.vim) |*vim| vim else return;
            const event = vim.next() orelse {
                if (vim.leaves() and page.data.files.go_back()) page.show_file(context);
                return;
            };
            const waits = event.flags & c.BLK_VIM_EVENT_WAITS != 0;
            const name = vim_zig.slice_of(event.name);
            var is_failed = false;
            switch (event.request) {
                c.BLK_VIM_REQUEST_CLIPBOARD_READ => {
                    vim.paste = event.request_number;
                    context.ask_paste(context.on(.pasted_in_vim));
                    continue;
                },
                // The command waits, and goes on where there is room.
                c.BLK_VIM_REQUEST_ROOM => is_failed = !page.model_of().reserve(@max(event.missing_bytes, Model.room_least)),
                c.BLK_VIM_REQUEST_CLIPBOARD_WRITE => {
                    const text = vim_zig.slice_of(event.text);
                    if (context.try_copy(text)) vim.keep_copied(text, event.text_kind) else page.say("Too long for the clipboard", .{});
                },
                c.BLK_VIM_REQUEST_ACTION => if (vim_zig.plug_of(name)) |run| {
                    page.run_command(context, run);
                } else if (std.mem.eql(u8, name, "format")) {
                    page.indent_in_vim(context, event.start, event.end);
                },
                c.BLK_VIM_REQUEST_COMMAND => is_failed = !page.command_of_vim(context, name, vim_zig.slice_of(event.text), event.flags & c.BLK_VIM_EVENT_BANG != 0),
                else => {},
            }
            if (!waits) continue;
            const still = if (page.data.files.vim) |*same| same else return;
            still.answer(event.request_number, "", is_failed, now_ms(context));
        }
    }

    pub fn pasted_in_vim(page: *Page, context: *Context, answer: gpuzi.PasteAnswer) void {
        const vim = if (page.data.files.vim) |*vim| vim else return;
        vim.give_pasted(if (answer == .pasted) context.told() else null, now_ms(context));
        page.found(context);
        context.notify();
    }

    /// `=`: some lines get the indentation of their language.
    fn indent_in_vim(page: *Page, context: *Context, start: u64, end: u64) void {
        const model = page.model_of();
        // The last line of a range ends where the next one starts.
        const last = if (end > start) end - 1 else end;
        _ = model.run(c.BLK_DO_MOVE_TO, .{ .place = start });
        _ = model.run(c.BLK_DO_LAST_MOVE_TO, .{ .place = last, .flags = c.BLK_HOW_SELECTING });
        _ = model.run(c.BLK_DO_REINDENT_SELECTED, .{});
        _ = model.run(c.BLK_DO_MOVE_TO, .{ .place = start });
        page.found(context);
    }

    /// False if it was not done, and then the line below says why.
    fn command_of_vim(page: *Page, context: *Context, name: []const u8, text: []const u8, is_forced: bool) bool {
        const Known = enum { write, wall, update, quit, wq, xit, exit, qall, quitall, wqall, xall, edit, buffer, bnext, bprevious, bNext, bdelete };
        const files = page.data.files;
        const known = std.meta.stringToEnum(Known, name) orelse {
            page.say("There is no :{s} here", .{name});
            return false;
        };
        const rest = std.mem.trim(u8, text, " ");
        const takes_name = known == .edit or known == .buffer;
        if (rest.len > 0 and !takes_name) {
            page.say(":{s} takes no name here", .{name});
            return false;
        }
        const is_changed = files.current().is_changed();
        switch (known) {
            .write => return page.save(),
            .update => return !is_changed or page.save(),
            .wall => return page.save_all(context),
            .wq => return page.save() and page.quit(context, false),
            .xit, .exit => return (!is_changed or page.save()) and page.quit(context, false),
            .quit, .bdelete => return page.quit(context, is_forced),
            .qall, .quitall => return page.quit_all(context, is_forced),
            .wqall, .xall => return page.save_all(context) and page.quit_all(context, false),
            .bnext, .bprevious, .bNext => {
                files.step(known == .bnext);
                page.show_file(context);
            },
            .edit, .buffer => {
                if (rest.len == 0) return true;
                files.leave_mark();
                files.open(rest) catch |failure| {
                    page.say("Cannot open it: {t}", .{failure});
                    return false;
                };
                page.show_file(context);
            },
        }
        return true;
    }

    /// The file, or the window with the last one.
    fn quit(page: *Page, context: *Context, is_forced: bool) bool {
        const files = page.data.files;
        const one = files.current();
        if (one.is_changed() and !is_forced) {
            page.say("{s} has changes. With ! it closes without them", .{one.name});
            return false;
        }
        if (files.list.items.len == 1) return page.quit_all(context, is_forced);
        page.data.closing = one;
        page.close_file(context);
        return true;
    }

    fn quit_all(page: *Page, context: *Context, is_forced: bool) bool {
        for (page.data.files.list.items) |one| {
            if (is_forced) one.is_thrown = true;
            if (is_forced or !one.is_changed()) continue;
            page.say("{s} has changes. With ! it closes without them", .{one.name});
            return false;
        }
        if (page.data.is_leaving) return false;
        page.data.is_leaving = true;
        context.ask_window(.close);
        return true;
    }

    fn say(page: *Page, comptime format: []const u8, values: anytype) void {
        const text = std.fmt.bufPrint(&page.data.message_room, format, values);
        page.data.message = text catch &page.data.message_room;
    }

    /// False if it was not, and why is said.
    fn save(page: *Page) bool {
        page.data.files.save() catch |failure| {
            switch (failure) {
                error.Changed => page.say("Somebody else wrote the file. Save again to write over it", .{}),
                error.NotUtf8 => page.say("Not UTF-8, and some bytes would be lost. Save again to do it", .{}),
                else => page.say("Cannot save: {t}", .{failure}),
            }
            return false;
        };
        page.say("Saved", .{});
        return true;
    }

    fn save_all(page: *Page, context: *Context) bool {
        const seen = page.data.files.at;
        const count = page.data.files.save_all() catch |failure| {
            page.show_file(context);
            page.say("Cannot save this one: {t}", .{failure});
            return false;
        };
        std.debug.assert(page.data.files.at == seen);
        page.say("{d} files saved", .{count});
        return true;
    }

    // Files ---------------------------------------------------------------------------------------

    /// The current one may be another.
    fn show_file(page: *Page, context: *Context) void {
        page.data.closing = null;
        const model = page.model_of();
        {
            var code = context.lease(page.state.code) orelse return;
            defer code.release();
            code.value.show(model, &code.context);
        }
        page.go_to_text(context);
        context.notify();
    }

    fn close_file(page: *Page, context: *Context) void {
        const files = page.data.files;
        const one = files.current();
        if (files.list.items.len == 1) return page.say("It is the only file", .{});
        if (one.is_changed() and page.data.closing != @as(?*const anyopaque, one)) {
            page.data.closing = one;
            return page.say("{s} has changes. Again to close it without them", .{one.name});
        }
        // The text looks at another one before this one goes.
        const at = files.at;
        files.step(at > 0);
        files.at = if (at > 0) at - 1 else 1;
        page.show_file(context);
        files.forget(one);
        files.remove(at);
    }

    pub fn press_file(page: *Page, context: *Context, at: u32) void {
        if (at >= page.data.files.list.items.len) return;
        page.data.files.at = at;
        page.show_file(context);
    }

    // The box with a list -------------------------------------------------------------------------

    fn go_to_box(page: *Page, context: *Context, box: gpuzi.Entity(gpuzi.TextField)) void {
        page.set_box(context, box);
        context.ask_focus_of(box, gpuzi.TextField.key);
    }

    fn go_to_text(page: *Page, context: *Context) void {
        page.set_box(context, null);
        context.ask_focus_of(page.state.code, Code.key_of(page.model_of()));
    }

    fn set_box(page: *Page, context: *Context, box: ?gpuzi.Entity(gpuzi.TextField)) void {
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        code.value.state.box = box;
        const is_covered = if (box) |one| std.meta.eql(one, page.state.quick) else false;
        code.value.cover(&code.context, is_covered);
    }

    fn open_quick(page: *Page, context: *Context, kind: quick_zig.Kind) void {
        const quick = &page.data.quick;
        quick.open(page.data.files.gpa, kind);
        var room: [quick_zig.bytes_max]u8 = undefined;
        const text = if (kind == .name) page.name_at_cursor(&room) else kind.sign();
        {
            var field = context.lease(page.state.quick) orelse return;
            defer field.release();
            field.value.set_text(&field.context, text) catch {};
            field.context.notify();
        }
        page.go_to_box(context, page.state.quick);
        page.fill_quick(text);
    }

    fn name_at_cursor(page: *Page, room: []u8) []const u8 {
        const model = page.model_of();
        var word: c.blk_range = undefined;
        const place = model.selected()[0].cursor;
        if (c.blk_editor_word(model.editor, place, &word) != c.BLK_OK) return "";
        const text = c.blk_document_text(model.document);
        const size = word.end - word.start;
        var count: u64 = 0;
        if (size > room.len or c.blk_text_read(text, word.start, room.ptr, size, &count) != c.BLK_OK) return "";
        return room[0..count];
    }

    /// The rows of a new list. Some come later from a server.
    fn fill_quick(page: *Page, letters: []const u8) void {
        const quick = &page.data.quick;
        const work = &page.data.files.work;
        const model = page.model_of();
        quick.fill(page.data.files) catch |failure| page.say("Cannot list the files: {t}", .{failure});
        if (quick.kind == .problems) page.give_problems() catch {};
        quick.is_waiting = switch (quick.kind) {
            .symbols => work.ask_symbols(model),
            .project_symbols => work.ask_project_symbols(model, letters[@min(1, letters.len)..]),
            .references => work.ask_references(model),
            .fixes => work.ask_fixes(model),
            else => false,
        };
        const is_of_server = switch (quick.kind) {
            .symbols, .project_symbols, .references, .fixes => true,
            else => false,
        };
        if (is_of_server and !quick.is_waiting) page.say("No language server does this here", .{});
        quick.ask(letters);
    }

    /// Of every open file, the worst first.
    fn give_problems(page: *Page) !void {
        const gpa = page.data.files.gpa;
        var memory: std.heap.ArenaAllocator = .init(gpa);
        defer memory.deinit();
        var rows: std.ArrayList(Row) = .empty;
        var severity: u32 = 4;
        while (severity > 0) : (severity -= 1) for (page.data.files.list.items) |one| {
            const text = c.blk_document_text(one.model.document);
            for (one.model.help.problems.items) |*problem| {
                if (problem.severity != severity) continue;
                const range = one.model.help.range_of(problem) orelse continue;
                var at: c.blk_position = undefined;
                if (c.blk_text_position_of(text, range.start, c.BLK_ENCODING_UTF8, &at) != c.BLK_OK) continue;
                const end = std.mem.findScalar(u8, problem.message, '\n') orelse problem.message.len;
                const base = std.fs.path.basename(one.name);
                try rows.append(memory.allocator(), .{
                    .label = problem.message[0..end],
                    .detail = try std.fmt.allocPrint(memory.allocator(), "{s}:{d}", .{ base, at.line + 1 }),
                    .goes = .{ .spot = .{
                        .path = one.path,
                        .line = at.line,
                        .column = at.column,
                        .encoding = c.BLK_ENCODING_UTF8,
                    } },
                });
            }
        };
        try page.data.quick.give(rows.items);
    }

    fn close_quick(page: *Page, context: *Context) void {
        const quick = &page.data.quick;
        if (quick.is_waiting) page.data.files.work.cancel();
        quick.close();
        page.go_to_text(context);
    }

    /// Somebody went on in the text.
    pub fn leave_quick(page: *Page, context: *Context) void {
        if (page.data.quick.is_open) page.close_quick(context);
        context.notify();
    }

    pub fn write_quick(page: *Page, context: *Context) void {
        context.notify();
        const quick = &page.data.quick;
        // The last letter may come after it was closed.
        if (!quick.is_open) return;
        const text = context.read(page.state.quick).?.text();
        const is_other = quick.turn(text);
        // The server finds the ones of the project, for each letter.
        if (is_other or quick.kind == .project_symbols) page.fill_quick(text) else quick.ask(text);
    }

    pub fn submit_quick(page: *Page, context: *Context) void {
        context.notify();
        const quick = &page.data.quick;
        if (!quick.is_open) return;
        const text = context.read(page.state.quick).?.text();
        switch (quick.kind) {
            .line => {
                const place = quick_zig.place_of(text);
                page.close_quick(context);
                page.data.files.leave_mark();
                page.data.files.go_to_position(place[0], place[1], c.BLK_ENCODING_UTF8);
                page.show_file(context);
            },
            .name => {
                const is_asked = text.len > 0 and page.data.files.work.ask_rename(page.model_of(), text);
                page.close_quick(context);
                page.say("{s}", .{if (is_asked) "Renaming" else "No language server renames this"});
            },
            else => page.choose_row(context, quick.selected),
        }
    }

    pub fn choose_row(page: *Page, context: *Context, at: u32) void {
        context.notify();
        const goes = page.data.quick.chosen(at) orelse return;
        // Its texts go away with the box, so it is closed at the end.
        switch (goes) {
            .file => |name| {
                var room: [std.Io.Dir.max_path_bytes]u8 = undefined;
                const path = std.fmt.bufPrint(&room, "{s}/{s}", .{ page.data.files.folder, name }) catch return;
                page.go_to_spot(context, .{ .path = path, .line = 0, .column = 0, .encoding = 0 }, false);
            },
            .spot => |spot| page.go_to_spot(context, spot, true),
            .fix => |name| {
                const is_asked = page.data.files.work.ask_fix(page.model_of(), name);
                if (!is_asked) page.say("The language server is gone", .{});
                page.close_quick(context);
            },
            .run => |run| {
                page.close_quick(context);
                page.run_command(context, run);
            },
        }
    }

    /// Without a place, the cursor of the file stays where it is.
    fn go_to_spot(page: *Page, context: *Context, spot: quick_zig.Spot, has_place: bool) void {
        const files = page.data.files;
        files.leave_mark();
        const result = files.open(spot.path);
        if (result) |_| {
            if (has_place) files.go_to_position(spot.line, spot.column, spot.encoding);
        } else |failure| page.say("Cannot open it: {t}", .{failure});
        page.close_quick(context);
        page.show_file(context);
    }

    fn run_command(page: *Page, context: *Context, run: @import("commands.zig").Run) void {
        if (run == .order) return page.act(context, run.order);
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        switch (run) {
            .order => unreachable,
            .action => |action| code.value.act(&code.context, action),
            .edit => |edit| code.value.do(&code.context, edit[0], edit[1]),
            .fold => |kind| code.value.fold(&code.context, kind),
        }
    }

    /// From time to time, whether somebody else wrote the file.
    pub fn look_at_disk(page: *Page, context: *Context) void {
        _ = context.timers().after(context.on(.look_at_disk), look_ns) catch {};
        switch (page.data.files.look()) {
            .nothing => return,
            .read => page.say("Read again: somebody else wrote it", .{}),
            .conflict => page.say("Somebody else wrote the file, and it has changes here", .{}),
        }
        page.found(context);
        context.notify();
    }

    // Find ----------------------------------------------------------------------------------------

    /// Going on to replace keeps what the box has.
    fn open_find(page: *Page, context: *Context, has_replace: bool) void {
        const model = page.model_of();
        const was_open = model.find.is_open;
        if (!model.find.open(model)) return page.say("Cannot find", .{});
        page.state.has_replace = has_replace;
        if (!has_replace or !was_open) {
            var room: [find_zig.bytes_max]u8 = undefined;
            if (model.find.seed(model, &room)) |text| {
                var field = context.lease(page.state.find) orelse return;
                defer field.release();
                field.value.set_text(&field.context, text) catch {};
                field.context.notify();
            }
        }
        page.ask(context, false);
        const field = if (has_replace and was_open) page.state.replace else page.state.find;
        page.go_to_box(context, field);
    }

    pub fn close_find(page: *Page, context: *Context) void {
        page.model_of().find.close();
        page.state.has_replace = false;
        page.go_to_text(context);
        page.found(context);
        context.notify();
    }

    pub fn written(page: *Page, context: *Context) void {
        page.ask(context, true);
        context.notify();
    }

    pub fn submit(page: *Page, context: *Context) void {
        const is_back = context.modifiers().shift;
        page.go(context, if (is_back) c.BLK_FINDING_PREVIOUS else c.BLK_FINDING_NEXT);
        context.notify();
    }

    pub fn submit_replace(page: *Page, context: *Context) void {
        page.go(context, c.BLK_FINDING_REPLACE);
        context.notify();
    }

    fn ask(page: *Page, context: *Context, is_moving: bool) void {
        const text = context.read(page.state.find).?.text();
        const replacement = context.read(page.state.replace).?.text();
        page.model_of().find.ask(text, replacement, is_moving);
        page.found(context);
    }

    fn flip(page: *Page, context: *Context, flag: u32) void {
        page.model_of().find.flags ^= flag;
        page.ask(context, true);
    }

    fn go(page: *Page, context: *Context, command: u32) void {
        if (!page.model_of().find.is_open) page.open_find(context, false);
        _ = page.model_of().find.do(page.model_of(), command);
        page.found(context);
    }

    /// The text shows what find did.
    fn found(page: *Page, context: *Context) void {
        var code = context.lease(page.state.code) orelse return;
        defer code.release();
        code.value.changed(&code.context);
    }

    /// The thread says that the server has something.
    pub fn wake_up(page: *Page, context: *Context, news: gpuzi.ChannelNews) void {
        if (news == .closed) return;
        {
            var code = context.lease(page.state.code) orelse return;
            defer code.release();
            code.value.hear(page.data.files, &code.context);
        }
        const went = page.data.files.follow_elsewhere() catch |failure| blk: {
            page.say("Cannot open where it is defined: {t}", .{failure});
            break :blk false;
        };
        if (went) page.show_file(context);
        page.hear_work(context);
        context.notify();
    }

    /// What a server did of what somebody asked.
    pub fn hear_work(page: *Page, context: *Context) void {
        const work = &page.data.files.work;
        const quick = &page.data.quick;
        switch (work.take_news()) {
            .nothing => return,
            .rows => if (quick.is_open and quick.is_waiting) {
                quick.give(work.rows.items) catch {};
                quick.ask(context.read(page.state.quick).?.text());
            },
            .said, .edited => {
                page.say("{s}", .{work.said});
                if (quick.is_open and quick.is_waiting) page.close_quick(context);
            },
        }
        // The text may be another one.
        page.found(context);
        context.notify();
    }

    /// The code says that something changed.
    pub fn follow(page: *Page, context: *Context) void {
        page.hear_vim(context);
        context.notify();
    }

    // Drawing -------------------------------------------------------------------------------------

    pub fn describe(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        // gpuzi runs out of steps while compiling if all of them are in its list.
        var answers = context.answers(Order, &.{.save}, .act);
        answers.actions = (1 << @typeInfo(Order).@"enum".field_names.len) - 1;
        try builder.open(.{
            .key = page_key,
            .fill = look.base,
            .style = .{ .grow = 1 },
            .keys = &.{ .answers = answers },
        });
        if (page.data.files.list.items.len > 1) try page.add_names(context, builder);
        if (page.model_of().find.is_open) try page.add_find(context, builder);
        try builder.leaf(.{
            .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_height = .{ .points = 0 } },
            .view = page.state.code.view(),
        });
        try page.add_state(builder);
        if (page.data.quick.is_open) {
            try page.data.quick.describe(context, builder, page.state.quick.view());
        }
        builder.close();
    }

    /// The open files, if there are several.
    fn add_names(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        try builder.open(.{ .fill = look.panel, .clips = true, .style = .{
            .direction = .row,
            .padding = .{ .left = 8, .top = 4, .right = 8 },
            .gap = 4,
        } });
        for (page.data.files.list.items, 0..) |one, index| {
            const is_current = index == page.data.files.at;
            var room: [256]u8 = undefined;
            const mark = if (one.is_changed()) " ●" else "";
            const name = std.fs.path.basename(one.name);
            const text = std.fmt.bufPrint(&room, "{s}{s}", .{ name, mark }) catch name;
            try builder.leaf(.{
                .key = 128 + index,
                .radius = 4,
                .pointer = .pointer,
                .fill = if (is_current) look.base else .transparent,
                .on_click = context.on_with(.press_file, @as(u32, @intCast(index))),
                .style = .{ .padding = .{ .left = 10, .top = 4, .right = 10, .bottom = 4 }, .shrink = 0 },
                .text = .{
                    .bytes = text,
                    .style = look.text_style(if (is_current) look.ink else look.quiet),
                },
            });
        }
        builder.close();
    }

    fn add_find(page: *const Page, context: *const Context, builder: *gpuzi.Builder) !void {
        const find = &page.model_of().find;
        // It goes on in the frames of the text, and what it says is here.
        if (find.is_busy or find.is_stale) context.next_frame();
        const keys = context.answers(Action, &.{.escape}, .act_in_find);
        try builder.open(.{ .fill = look.panel, .keys = &.{ .answers = keys }, .style = .{
            .direction = .row,
            .padding = .all(8),
            .gap = 12,
            .align_items = .center,
        } });
        try builder.leaf(.{
            .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_width = .{ .points = 0 } },
            .view = page.state.find.view(),
        });
        if (page.state.has_replace) try builder.leaf(.{
            .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_width = .{ .points = 0 } },
            .view = page.state.replace.view(),
        });
        const flags = [_]struct { []const u8, u32, Order }{
            .{ "Aa", c.BLK_FINDING_MATCHING_CASE, .find_case },
            .{ "ab", c.BLK_FINDING_WHOLE_WORD, .find_word },
            .{ ".*", c.BLK_FINDING_REGEX, .find_regex },
        };
        for (flags, 0..) |one, index| try builder.leaf(.{
            .key = 16 + index,
            .pointer = .pointer,
            .on_click = context.on_with(.act, one[2]),
            .text = .{
                .bytes = one[0],
                .style = look.text_style(if (find.has(one[1])) look.accent else look.quiet),
            },
        });
        var room: [64]u8 = undefined;
        try builder.leaf(.{ .text = .{
            .bytes = matches_text(find.state(), &room),
            .style = look.text_style(look.ink),
        } });
        builder.close();
    }

    fn matches_text(state: c.blk_finding_state, room: []u8) []const u8 {
        if (state.pattern != c.BLK_PATTERN_GOOD) return "Wrong pattern";
        if (state.count == 0) return "No results";
        const more = if (state.flags & c.BLK_FINDING_IS_CUT != 0) "+" else "";
        return std.fmt.bufPrint(room, "{d} of {d}{s}", .{ state.at, state.count, more }) catch "";
    }

    /// What the page says, or the problem at the cursor.
    fn words_below(page: *const Page) []const u8 {
        const model = page.model_of();
        if (page.data.files.vim) |*vim| if (vim.state(model)) |now| {
            if (now.message.text_bytes > 0) return vim_zig.slice_of(now.message);
        };
        if (page.data.message.len > 0) return page.data.message;
        if (model.help.problem_at(model.selected()[0].cursor)) |problem| {
            const end = std.mem.findScalar(u8, problem.message, '\n');
            return problem.message[0 .. end orelse problem.message.len];
        }
        if (model.help.message.len > 0) return model.help.message;
        const one = page.data.files.current();
        return switch (one.restored) {
            .no => "",
            .yes => if (one.is_changed()) "With the changes that were not saved the last time" else "",
            .refused => "The changes of the last time could not be read",
        };
    }

    /// The mode, and the line that is typed after `:` or `/`. True if that line takes it all.
    fn add_line_of_vim(builder: *gpuzi.Builder, now: *const c.blk_vim_state) !bool {
        if (now.mode != c.BLK_VIM_COMMAND_LINE) {
            var room: [32]u8 = undefined;
            const mode = vim_zig.mode_name(now.mode);
            const letter: u8 = @truncate(now.recording);
            const text = if (letter == 0) mode else std.fmt.bufPrint(&room, "{s} @{c}", .{ mode, letter }) catch mode;
            try builder.leaf(.{ .text = .{ .bytes = text, .style = look.text_style(look.accent) } });
            return false;
        }
        const question = vim_zig.slice_of(now.question);
        const line = vim_zig.slice_of(now.line);
        const at = @min(now.line_cursor, line.len);
        const sign: [1]u8 = .{@truncate(now.line_kind)};
        try builder.open(.{ .clips = true, .style = .{ .direction = .row, .grow = 1, .min_width = .{ .points = 0 } } });
        const start = if (question.len > 0) question else if (now.line_kind != 0) &sign else "";
        for ([_][]const u8{ start, line[0..at] }) |part| {
            if (part.len > 0) try builder.leaf(.{ .text = .{ .bytes = part, .style = look.text_style(look.ink) } });
        }
        try builder.leaf(.{ .fill = look.caret_color, .style = .{ .width = .{ .points = 2 } } });
        if (at < line.len) try builder.leaf(.{ .text = .{ .bytes = line[at..], .style = look.text_style(look.ink) } });
        builder.close();
        builder.close();
        return true;
    }

    fn add_state(page: *const Page, builder: *gpuzi.Builder) !void {
        const one = page.data.files.current();
        const model = &one.model;
        try builder.open(.{ .fill = look.panel, .style = .{
            .direction = .row,
            .padding = .{ .left = 12, .top = 4, .right = 12, .bottom = 4 },
            .gap = 16,
        } });
        if (page.data.files.vim) |*vim| if (vim.state(model)) |now| {
            if (try add_line_of_vim(builder, &now)) return;
        };
        var name_room: [512]u8 = undefined;
        const mark = if (one.is_changed()) " ●" else "";
        const name = std.fmt.bufPrint(&name_room, "{s}{s}", .{ one.name, mark });
        try builder.leaf(.{ .text = .{
            .bytes = name catch one.name,
            .style = look.text_style(look.ink),
        } });
        try builder.leaf(.{
            .style = .{ .grow = 1, .basis = .{ .points = 0 }, .min_width = .{ .points = 0 } },
            .clips = true,
            .text = .{ .bytes = page.words_below(), .style = look.text_style(look.accent) },
        });
        if (page.data.files.vim) |*vim| if (vim.state(model)) |now| {
            const keys = vim_zig.slice_of(now.keys);
            if (keys.len > 0) try builder.leaf(.{ .text = .{ .bytes = keys, .style = look.text_style(look.quiet) } });
        };
        var room: [96]u8 = undefined;
        var at = model.cursor_position();
        // With whole lines selected, the one of Vim is not where the selection ends.
        if (page.data.files.vim) |*vim| if (vim.state(model)) |now| {
            at = model.position_of(now.cursor);
        };
        const count = model.selected().len;
        const where = if (count > 1)
            std.fmt.bufPrint(&room, "{d} cursors", .{count})
        else
            std.fmt.bufPrint(&room, "Ln {d}, Col {d}", .{ at.line + 1, at.column + 1 });
        try builder.leaf(.{ .text = .{
            .bytes = where catch "",
            .style = look.text_style(look.quiet),
        } });
        builder.close();
    }
};
