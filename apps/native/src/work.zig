//! What somebody asks a language server to do: a list of symbols or of references, another name for
//! something, a fix, or the format of a file. The lists go to the box of `quick.zig`, and the edits
//! to the files, all of them or none.
const std = @import("std");
const c = @import("blinky");
const hints_zig = @import("hints.zig");
const model_zig = @import("model.zig");
const quick = @import("quick.zig");
const server_zig = @import("server.zig");
const files_zig = @import("files.zig");
const Files = files_zig.Files;
const Help = @import("help.zig").Help;
const Model = model_zig.Model;
const Row = quick.Row;
const Server = server_zig.Server;
const piece_of = server_zig.piece_of;
const text_of = server_zig.text_of;
const check = model_zig.check;
const sized = model_zig.sized;
const gpa = std.heap.c_allocator;

const rows_max = 5_000;
const symbols_max = 20_000;
const edits_max = 1 << 14;
const files_max = 1_000;
const actions_max = 200;
const json_max = 1 << 16;
/// How many times a format is asked again, some 300 ms apart, and how many if the answer is null.
const tries_max = 60;
const nulls_max = 4;

pub const Asked = enum(u64) {
    symbols = 100,
    project_symbols,
    references,
    /// The list of the actions, and then the one that somebody chose, which is asked again: the
    /// answer of the first time is gone.
    fixes,
    fix,
    fix_whole,
    command,
    rename,
    format,
};

/// What the page does after an answer. After `later` it waits a moment and calls `ask_again`.
pub const News = enum { nothing, rows, said, edited, later };

pub const Work = struct {
    /// The question that waits, or zero.
    request: u32 = 0,
    server: ?*Server = null,
    model: ?*Model = null,
    wanted: []u8 = &.{},
    news: News = .nothing,
    rows: std.ArrayList(Row) = .empty,
    /// Of the texts of the rows.
    memory: std.heap.ArenaAllocator = .init(gpa),
    said: []const u8 = "",
    said_room: [160]u8 = undefined,
    smaller: ?*c.blk_smaller = null,
    /// A format that a busy server refused, which `ask_again` asks some moments later.
    format: struct { tries: u32 = 0, part: ?c.blk_range = null, model: ?*Model = null } = .{},

    pub fn deinit(work: *Work) void {
        if (work.smaller) |smaller| c.blk_smaller_destroy(smaller);
        gpa.free(work.wanted);
        work.memory.deinit();
        work.* = undefined;
    }

    /// Before the file goes away, or when somebody does not want it any more.
    pub fn cancel(work: *Work) void {
        if (work.server) |server| if (work.request != 0) {
            _ = c.blk_lsp_cancel(server.link.lsp, work.request);
            server.again();
        };
        work.request = 0;
        work.server = null;
        work.model = null;
        work.format.model = null;
    }

    pub fn forget(work: *Work, model: *const Model) void {
        if (work.model == model or work.format.model == model) work.cancel();
    }

    pub fn forget_server(work: *Work, server: *const Server) void {
        if (work.server != server) return;
        work.request = 0;
        work.server = null;
        work.model = null;
        work.format.model = null;
    }

    fn say(work: *Work, comptime format: []const u8, values: anytype) void {
        work.said = std.fmt.bufPrint(&work.said_room, format, values) catch &work.said_room;
        work.news = .said;
    }

    pub fn take_news(work: *Work) News {
        defer work.news = .nothing;
        return work.news;
    }

    // Asking --------------------------------------------------------------------------------------

    /// About the main selection of a file. False if no server does it.
    fn ask(work: *Work, model: *Model, method: u32, tag: Asked, how: struct {
        text: []const u8 = "",
        json: []const u8 = "",
        start: ?u64 = null,
        end: u64 = 0,
    }) bool {
        work.cancel();
        // Who asks for this waits for no import.
        if (model.help.late != null) model.help.end_late(model, null) catch {};
        const server = model.help.server orelse return false;
        const one = model.selected()[0];
        var question = sized(c.blk_lsp_question);
        question.method = method;
        question.document = model.help.document;
        question.tab_size = model.tab_size;
        question.uses_tabs = @intFromBool(model.uses_tabs);
        question.start = how.start orelse @min(one.anchor, one.cursor);
        question.end = if (how.start == null) @max(one.anchor, one.cursor) else how.end;
        question.text = piece_of(how.text);
        question.json = piece_of(how.json);
        question.tag = @backingInt(tag);
        work.request = model.help.ask_question(&question);
        if (work.request == 0) return false;
        work.server = server;
        work.model = model;
        return true;
    }

    pub fn ask_symbols(work: *Work, model: *Model) bool {
        return work.ask(model, c.BLK_LSP_TEXT_DOCUMENT_DOCUMENT_SYMBOL, .symbols, .{});
    }

    pub fn ask_project_symbols(work: *Work, model: *Model, letters: []const u8) bool {
        return work.ask(model, c.BLK_LSP_WORKSPACE_SYMBOL, .project_symbols, .{ .text = letters });
    }

    pub fn ask_references(work: *Work, model: *Model) bool {
        const place = model.selected()[0].cursor;
        return work.ask(model, c.BLK_LSP_TEXT_DOCUMENT_REFERENCES, .references, .{
            .start = place,
            .end = place,
            .json = "\"context\":{\"includeDeclaration\":true}",
        });
    }

    pub fn ask_rename(work: *Work, model: *Model, name: []const u8) bool {
        const place = model.selected()[0].cursor;
        return work.ask(model, c.BLK_LSP_TEXT_DOCUMENT_RENAME, .rename, .{
            .start = place,
            .end = place,
            .text = name,
        });
    }

    pub fn ask_fixes(work: *Work, model: *Model) bool {
        return work.ask_actions(model, .fixes);
    }

    /// The one with a name of the last list.
    pub fn ask_fix(work: *Work, model: *Model, name: []const u8) bool {
        gpa.free(work.wanted);
        work.wanted = gpa.dupe(u8, name) catch &.{};
        return work.ask_actions(model, .fix);
    }

    fn ask_actions(work: *Work, model: *Model, tag: Asked) bool {
        var json: std.ArrayList(u8) = .empty;
        defer json.deinit(gpa);
        const one = model.selected()[0];
        const start = @min(one.anchor, one.cursor);
        const end = @max(one.anchor, one.cursor);
        model.help.write_problems(&json, start, end) catch return false;
        return work.ask(model, c.BLK_LSP_TEXT_DOCUMENT_CODE_ACTION, tag, .{ .json = json.items });
    }

    /// The whole file, or only a part of it.
    pub fn ask_format(work: *Work, model: *Model, part: ?c.blk_range) bool {
        const formatting = model.help.formatting;
        if (c.blk_formatting_ask(formatting, if (part) |*range| range else null) != c.BLK_OK) return false;
        work.format = .{ .part = part };
        if (model.help.late != null) {
            work.wait_format(model);
            return true;
        }
        if (work.send_format(model)) return true;
        c.blk_formatting_cancel(formatting);
        return false;
    }

    fn send_format(work: *Work, model: *Model) bool {
        const part = work.format.part orelse
            return work.ask(model, c.BLK_LSP_TEXT_DOCUMENT_FORMATTING, .format, .{});
        return work.ask(model, c.BLK_LSP_TEXT_DOCUMENT_RANGE_FORMATTING, .format, .{ .start = part.start, .end = part.end });
    }

    /// True if the server was too busy for a format, so it is asked again after some moments.
    fn is_format_later(work: *Work, server: *Server, event: *const c.blk_lsp_event) bool {
        if (event.tag != @backingInt(Asked.format)) return false;
        // rust-analyzer also says null while it is busy. It may mean that all is formatted, so it is
        // asked less times.
        const is_null = event.kind == c.BLK_LSP_ANSWERED and hints_zig.is_null(server.link.lsp, event.value);
        if (!is_null and !Help.is_busy(event)) return false;
        work.format.tries += if (is_null) tries_max / nulls_max else 1;
        if (work.format.tries > tries_max) return false;
        work.wait_format(work.model.?);
        return true;
    }

    fn wait_format(work: *Work, model: *Model) void {
        work.format.model = model;
        work.news = .later;
    }

    /// Some moments after the news were `later`.
    pub fn ask_again(work: *Work) void {
        const model = work.format.model orelse return;
        work.format.model = null;
        var state = sized(c.blk_formatting_state);
        _ = c.blk_formatting_state_get(model.help.formatting, &state);
        if (state.request == 0) return work.say("The text changed. Ask again", .{});
        if (model.help.late != null) return work.wait_format(model);
        if (work.send_format(model)) return;
        c.blk_formatting_cancel(model.help.formatting);
        work.say("The language server cannot do it", .{});
    }

    // Answers -------------------------------------------------------------------------------------

    /// What any server event says about the question that waits. The values of the event are gone
    /// after this, so what they say is done here.
    pub fn hear(work: *Work, files: *Files, server: *Server, event: *const c.blk_lsp_event) void {
        if (event.kind == c.BLK_LSP_ASKED) return work.answer(files, server, event);
        const is_answer = event.kind == c.BLK_LSP_ANSWERED;
        if (!is_answer and event.kind != c.BLK_LSP_FAILED) return;
        if (work.request == 0 or event.request != work.request or server != work.server) return;
        const model = work.model.?;
        work.request = 0;
        if (work.is_format_later(server, event)) return;
        if (!is_answer) {
            const message = text_of(event.message);
            const end = std.mem.findScalar(u8, message, '\n') orelse message.len;
            return work.say("{s}", .{if (end == 0) "The language server cannot do it" else message[0..@min(end, 150)]});
        }
        const tag = std.enums.fromInt(Asked, event.tag) orelse return;
        const changes = tag == .rename or tag == .fix or tag == .fix_whole;
        if (changes and event.is_old == 1) return work.say("The text changed. Ask again", .{});
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = server.link.lsp;
        from.text = c.blk_document_text(model.document);
        from.value = event.value;
        work.read(files, server, model, tag, &from) catch |failure| switch (failure) {
            error.OldVersion => work.say("Some file changed. Ask again", .{}),
            error.MovesFiles => work.say("It also moves files, which is not done here", .{}),
            else => work.say("The answer cannot be used: {t}", .{failure}),
        };
    }

    fn read(
        work: *Work,
        files: *Files,
        server: *Server,
        model: *Model,
        tag: Asked,
        from: *c.blk_lsp_answer,
    ) !void {
        switch (tag) {
            .symbols => try work.read_symbols(files, from),
            .project_symbols, .references => try work.read_places(files, from, tag == .references),
            .fixes => try work.read_fixes(from),
            .fix => try work.do_fix(files, server, model, from),
            .fix_whole => try work.do_action(files, server, from.lsp, from.value),
            .command => {},
            .rename => {
                const done = try work.apply(files, from.lsp, from.value);
                if (done.edits == 0) return work.say("Nothing to rename here", .{});
                work.say("{d} {s} of {d} {s} renamed", .{
                    done.edits,
                    if (done.edits == 1) "place" else "places",
                    done.files,
                    if (done.files == 1) "file" else "files",
                });
                work.news = .edited;
            },
            .format => try work.read_format(model, from),
        }
    }

    fn start_rows(work: *Work) std.mem.Allocator {
        work.rows = .empty;
        _ = work.memory.reset(.retain_capacity);
        work.news = .rows;
        return work.memory.allocator();
    }

    fn read_symbols(work: *Work, files: *const Files, from: *const c.blk_lsp_answer) !void {
        const memory = work.start_rows();
        const symbols = try gpa.alloc(c.blk_symbol, symbols_max);
        defer gpa.free(symbols);
        const values = try gpa.alloc(u32, symbols_max);
        defer gpa.free(values);
        var count: u32 = 0;
        _ = c.blk_lsp_symbols_get(from, symbols.ptr, values.ptr, symbols_max, &count);
        const path = try memory.dupe(u8, files.current().path);
        const encoding = c.blk_lsp_encoding(from.lsp);
        for (symbols[0..@min(count, symbols_max)], values[0..@min(count, symbols_max)]) |symbol, value| {
            const name = string_of(from.lsp, value, "name");
            const label = try memory.alloc(u8, 2 * symbol.depth + name.len);
            @memset(label[0 .. 2 * symbol.depth], ' ');
            @memcpy(label[2 * symbol.depth ..], name);
            // Where its name is, and not where all of it starts.
            var range = c.blk_lsp_value_of(from.lsp, value, "selectionRange");
            if (range == c.BLK_LSP_NONE) {
                const location = c.blk_lsp_value_of(from.lsp, value, "location");
                range = c.blk_lsp_value_of(from.lsp, location, "range");
            }
            const start = c.blk_lsp_value_of(from.lsp, range, "start");
            try work.rows.append(memory, .{
                .label = label,
                .detail = name_of_kind(integer_of(from.lsp, value, "kind")),
                .goes = .{ .spot = .{
                    .path = path,
                    .line = integer_of(from.lsp, start, "line"),
                    .column = integer_of(from.lsp, start, "character"),
                    .encoding = encoding,
                } },
            });
        }
    }

    /// The symbols of a project have names, and of a reference its line is seen.
    fn read_places(work: *Work, files: *const Files, from: *const c.blk_lsp_answer, are_lines: bool) !void {
        const memory = work.start_rows();
        const found = try gpa.alloc(c.blk_reference, rows_max);
        defer gpa.free(found);
        var count: u32 = 0;
        _ = c.blk_lsp_references_get(from, found.ptr, rows_max, &count);
        count = @min(count, rows_max);
        if (are_lines) try check(c.blk_references_sort(found.ptr, count, &count));
        var reader: Reader = .{ .files = files };
        defer reader.deinit();
        const encoding = c.blk_lsp_encoding(from.lsp);
        for (found[0..count]) |one| {
            const path = try memory.dupe(u8, files.path_of(text_of(one.file)) orelse continue);
            const where = try std.fmt.allocPrint(memory, "{s}:{d}", .{ path, one.line + 1 });
            const name = if (are_lines) where else try memory.dupe(u8, string_of(from.lsp, one.id, "name"));
            const line = if (are_lines) try memory.dupe(u8, reader.line_of(path, one.line)) else where;
            try work.rows.append(memory, .{ .label = name, .detail = line, .goes = .{ .spot = .{
                .path = path,
                .line = one.line,
                .column = one.unit,
                .encoding = encoding,
            } } });
        }
    }

    fn actions_of(from: *const c.blk_lsp_answer, room: *[actions_max]c.blk_action) ![]c.blk_action {
        var count: u32 = 0;
        _ = c.blk_lsp_actions_get(from, room, actions_max, &count);
        var filter = sized(c.blk_actions_filter);
        filter.flags = c.BLK_ACTIONS_OF_SOURCE;
        var info = std.mem.zeroes(c.blk_actions_info);
        try check(c.blk_actions_choose(room, @min(count, actions_max), &filter, &info));
        return room[0..info.count];
    }

    fn read_fixes(work: *Work, from: *const c.blk_lsp_answer) !void {
        const memory = work.start_rows();
        var room: [actions_max]c.blk_action = undefined;
        for (try actions_of(from, &room)) |one| {
            if (one.flags & c.BLK_ACTION_DISABLED != 0) continue;
            const title = try memory.dupe(u8, string_of(from.lsp, one.id, "title"));
            const kind = try memory.dupe(u8, text_of(one.kind));
            try work.rows.append(memory, .{ .label = title, .detail = kind, .goes = .{ .fix = title } });
        }
    }

    fn do_fix(work: *Work, files: *Files, server: *Server, model: *Model, from: *const c.blk_lsp_answer) !void {
        const lsp = from.lsp;
        var room: [actions_max]c.blk_action = undefined;
        const value = for (try actions_of(from, &room)) |one| {
            if (std.mem.eql(u8, string_of(lsp, one.id, "title"), work.wanted)) break one.id;
        } else return work.say("It is not there any more", .{});
        const has_edit = c.blk_lsp_value_of(lsp, value, "edit") != c.BLK_LSP_NONE;
        const has_command = c.blk_lsp_value_of(lsp, value, "command") != c.BLK_LSP_NONE;
        const can_be_whole = c.blk_lsp_has(lsp, c.BLK_LSP_CODE_ACTION_RESOLVE) != 0;
        if (has_edit or has_command or !can_be_whole) return work.do_action(files, server, lsp, value);
        const json = try gpa.alloc(u8, json_max);
        defer gpa.free(json);
        try work.tell(server, model, c.BLK_LSP_CODE_ACTION_RESOLVE, .fix_whole, try json_of(lsp, value, json));
    }

    /// Its edits first, and then its command, as the protocol says.
    fn do_action(work: *Work, files: *Files, server: *Server, lsp: ?*const c.blk_lsp, value: u32) !void {
        // The command is read before any other file is opened.
        const json = try gpa.alloc(u8, json_max);
        defer gpa.free(json);
        const params = try command_of(lsp, value, json);
        const edit = c.blk_lsp_value_of(lsp, value, "edit");
        if (edit != c.BLK_LSP_NONE) {
            const done = try work.apply(files, lsp, edit);
            work.say("{d} edits in {d} files", .{ done.edits, done.files });
            work.news = .edited;
        }
        const model = work.model orelse return;
        if (params) |some| {
            try work.tell(server, model, c.BLK_LSP_WORKSPACE_EXECUTE_COMMAND, .command, some);
        } else if (edit == c.BLK_LSP_NONE) work.say("The server gives nothing to do", .{});
    }

    fn tell(work: *Work, server: *Server, model: *Model, method: u32, tag: Asked, json: []const u8) !void {
        const lsp = server.link.lsp;
        try check(c.blk_lsp_ask(lsp, method, piece_of(json), @backingInt(tag), &work.request));
        work.server = server;
        work.model = model;
    }

    /// The parameters of `workspace/executeCommand`. An item of the list may be a command itself.
    fn command_of(lsp: ?*const c.blk_lsp, value: u32, room: []u8) !?[]const u8 {
        var command = c.blk_lsp_value_of(lsp, value, "command");
        if (command == c.BLK_LSP_NONE) return null;
        var what = sized(c.blk_lsp_value);
        try check(c.blk_lsp_value_get(lsp, command, &what));
        const whole = if (what.kind == c.BLK_LSP_KIND_TEXT) value else command;
        command = c.blk_lsp_value_of(lsp, whole, "command");
        const start = "{\"command\":";
        @memcpy(room[0..start.len], start);
        var size = start.len + (try json_of(lsp, command, room[start.len..])).len;
        const arguments = c.blk_lsp_value_of(lsp, whole, "arguments");
        if (arguments != c.BLK_LSP_NONE) {
            const middle = ",\"arguments\":";
            if (size + middle.len > room.len) return error.TooLong;
            @memcpy(room[size..][0..middle.len], middle);
            size += middle.len;
            size += (try json_of(lsp, arguments, room[size..])).len;
        }
        if (size == room.len) return error.TooLong;
        room[size] = '}';
        return room[0 .. size + 1];
    }

    fn read_format(work: *Work, model: *Model, from: *const c.blk_lsp_answer) !void {
        const formatting = model.help.formatting;
        errdefer c.blk_formatting_cancel(formatting);
        const edits = try gpa.alloc(c.blk_edit, edits_max);
        defer gpa.free(edits);
        var count: u32 = 0;
        try check(c.blk_lsp_edits_get(from, edits.ptr, edits_max, &count));
        if (work.smaller == null) {
            var options = sized(c.blk_smaller_options);
            options.allocator = model_zig.allocator;
            try check(c.blk_smaller_create(&options, &work.smaller));
        }
        for (edits[0..count]) |*one| one.flags |= c.BLK_EDIT_MOVES_ANCHORS;
        var question = sized(c.blk_smaller_question);
        question.edits = edits.ptr;
        question.count = count;
        var small = sized(c.blk_smaller_answer);
        try check(c.blk_smaller_run(work.smaller, model.document, &question, &small));
        var state = sized(c.blk_formatting_state);
        _ = c.blk_formatting_state_get(formatting, &state);
        if (state.request == 0) return work.say("The text changed. Ask again", .{});
        for (0..2) |_| {
            var answer_of = sized(c.blk_editor_answer);
            const result = c.blk_formatting_answer(formatting, state.request, small.edits, small.count, &answer_of);
            if (result != c.BLK_OK and answer_of.missing_bytes > 0) {
                if (!model.make_room(answer_of.missing_bytes)) return error.OutOfMemory;
                continue;
            }
            try check(result);
            break;
        }
        work.say("{s}", .{if (small.count == 0) "It was formatted already" else "Formatted"});
        work.news = .edited;
    }

    /// The server wants to edit the files by itself, after a command.
    fn answer(work: *Work, files: *Files, server: *Server, event: *const c.blk_lsp_event) void {
        const edit = c.blk_lsp_value_of(server.link.lsp, event.value, "edit");
        const is_done = if (work.apply(files, server.link.lsp, edit)) |done| blk: {
            work.say("{d} edits in {d} files", .{ done.edits, done.files });
            work.news = .edited;
            break :blk true;
        } else |failure| blk: {
            work.say("The server cannot edit the files: {t}", .{failure});
            break :blk false;
        };
        const said = if (is_done) "{\"applied\":true}" else "{\"applied\":false}";
        _ = c.blk_lsp_reply(server.link.lsp, event.request, 0, piece_of(said));
    }

    const Done = struct { files: u32 = 0, edits: u32 = 0 };

    /// A `WorkspaceEdit`. The files that were not open are opened, so somebody sees what changed and
    /// may undo it. Nothing is edited before every file is open and all the edits are read once.
    fn apply(_: *Work, files: *Files, lsp: ?*const c.blk_lsp, value: u32) !Done {
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = lsp;
        from.value = value;
        const list = try gpa.alloc(c.blk_lsp_file_edit, files_max);
        defer gpa.free(list);
        var count: u32 = 0;
        try check(c.blk_lsp_files_get(&from, list.ptr, files_max, &count));
        for (list[0..count]) |one| {
            if (one.kind != c.BLK_LSP_FILE_EDITED) return error.MovesFiles;
            if (one.is_old == 1) return error.OldVersion;
        }
        const seen = files.current();
        defer files.at = std.mem.findScalar(*files_zig.File, files.list.items, seen).?;
        for (list[0..count]) |one| {
            try files.open(files.path_of(text_of(one.address)) orelse return error.NotAFile);
        }
        const edits = try gpa.alloc(c.blk_edit, edits_max);
        defer gpa.free(edits);
        for (list[0..count], 0..) |one, index| {
            // What comes later for the same file is about a text that is not there yet.
            const is_again = for (list[0..index]) |before| {
                if (std.mem.eql(u8, text_of(before.address), text_of(one.address))) break true;
            } else false;
            if (is_again) continue;
            const place = files.find(files.path_of(text_of(one.address)).?).?;
            from.text = c.blk_document_text(files.list.items[place].model.document);
            from.value = one.edits;
            var edits_count: u32 = 0;
            try check(c.blk_lsp_edits_get(&from, edits.ptr, edits_max, &edits_count));
        }
        var edited: std.ArrayList(*Model) = .empty;
        defer edited.deinit(gpa);
        // All of it or nothing.
        errdefer for (edited.items) |model| {
            _ = model.run(c.BLK_DO_UNDO, .{});
            model.help.follow(model);
        };
        var done: Done = .{};
        for (list[0..count]) |one| {
            try files.open(files.path_of(text_of(one.address)).?);
            const model = &files.current().model;
            from.text = c.blk_document_text(model.document);
            from.value = one.edits;
            var edits_count: u32 = 0;
            try check(c.blk_lsp_edits_get(&from, edits.ptr, edits_max, &edits_count));
            if (edits_count == 0) continue;
            try edited.ensureUnusedCapacity(gpa, 1);
            if (!model.edit(edits[0..edits_count])) return error.Refused;
            edited.appendAssumeCapacity(model);
            model.find.follow(true);
            model.help.follow(model);
            done.files += 1;
            done.edits += edits_count;
        }
        return done;
    }
};

/// Reads lines of files. The ones of a file come in order, and each goes on from the one before.
const Reader = struct {
    files: *const Files,
    path: []const u8 = "",
    text: []u8 = &.{},
    /// The last line, and the byte where it starts.
    line: u32 = 0,
    start: usize = 0,

    fn deinit(reader: *Reader) void {
        gpa.free(reader.text);
    }

    /// Without the blanks of its ends. It is there until the next one.
    fn line_of(reader: *Reader, path: []const u8, line: u32) []const u8 {
        if (!std.mem.eql(u8, reader.path, path)) {
            gpa.free(reader.text);
            reader.text = &.{};
            reader.line = 0;
            reader.start = 0;
            reader.text = reader.text_of_file(path) catch &.{};
        }
        reader.path = path;
        if (line < reader.line) {
            reader.line = 0;
            reader.start = 0;
        }
        while (reader.line < line) : (reader.line += 1) {
            const end = std.mem.findScalarPos(u8, reader.text, reader.start, '\n') orelse return "";
            reader.start = end + 1;
        }
        const end = std.mem.findScalarPos(u8, reader.text, reader.start, '\n') orelse reader.text.len;
        const found = std.mem.trim(u8, reader.text[reader.start..end], " \t\r");
        return if (found.len > 200 or !std.unicode.utf8ValidateSlice(found)) "" else found;
    }

    /// An open one may have changes.
    fn text_of_file(reader: *const Reader, path: []const u8) ![]u8 {
        return reader.files.text_of(gpa, path);
    }
};

fn string_of(lsp: ?*const c.blk_lsp, value: u32, key: [*:0]const u8) []const u8 {
    var found = sized(c.blk_lsp_value);
    if (c.blk_lsp_value_get(lsp, c.blk_lsp_value_of(lsp, value, key), &found) != c.BLK_OK) return "";
    return if (found.kind == c.BLK_LSP_KIND_TEXT) text_of(found.text) else "";
}

/// Zero if it is not there.
fn integer_of(lsp: ?*const c.blk_lsp, value: u32, key: [*:0]const u8) u32 {
    var found: i64 = 0;
    if (c.blk_lsp_value_integer(lsp, c.blk_lsp_value_of(lsp, value, key), &found) != c.BLK_OK) return 0;
    return std.math.cast(u32, found) orelse 0;
}

fn json_of(lsp: ?*const c.blk_lsp, value: u32, room: []u8) ![]const u8 {
    var size: u32 = 0;
    if (c.blk_lsp_value_json(lsp, value, room.ptr, @intCast(room.len), &size) != c.BLK_OK) return error.TooLong;
    return room[0..size];
}

/// `SymbolKind`, from one.
fn name_of_kind(kind: u32) []const u8 {
    const names = [_][]const u8{
        "",         "file",        "module",      "namespace", "package",   "class",          "method",
        "property", "field",       "constructor", "enum",      "interface", "function",       "variable",
        "constant", "string",      "number",      "boolean",   "array",     "object",         "key",
        "null",     "enum member", "struct",      "event",     "operator",  "type parameter",
    };
    return if (kind < names.len) names[kind] else "";
}
