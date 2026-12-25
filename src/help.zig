//! What a language server knows of a file: the proposals, the problems, where a name is defined and
//! what it is. `server.zig` has the server, and `blinky_lsp` what is said to it.
const std = @import("std");
const c = @import("blinky");
const model_zig = @import("model.zig");
const server_zig = @import("server.zig");
const hints_zig = @import("hints.zig");
const Hints = hints_zig.Hints;
const Arguments = @import("arguments.zig").Arguments;
const Model = model_zig.Model;
const Server = server_zig.Server;
const piece_of = server_zig.piece_of;
const text_of = server_zig.text_of;
const check = model_zig.check;
const sized = model_zig.sized;
const gpa = std.heap.c_allocator;

pub const look_error = 4;
pub const look_warning = 5;

const problems_max = 1_000;
const proposals_max = 4_000;
/// Of what the server said of a problem, to give it back.
const problem_json_max = 1 << 14;
/// Of the protocol.
const content_modified = c.BLK_LSP_CODE_CONTENT_CHANGED;
const server_cancelled = -32802;
const tries_max = 60;
const colour_lines_waited = @import("model.zig").colour_lines_waited;

const Asked = enum(u64) { proposals = 1, definition, words };

/// `json` is all of it, as the server said it. It is empty if it was too long.
pub const Problem = struct { mark: c.blk_mark, severity: u32, message: []const u8, json: []const u8 };

/// Another edit of a proposal, such as the line that imports a name.
/// Another edit of a proposal. Without a range, the server gave edits that cannot be made.
const Extra = struct { proposal: u32, range: ?c.blk_unit_range, start: usize, size: usize };

/// Where a name is defined, in another file.
pub const Place = struct { address: []const u8, line: u32, unit: u32, encoding: u32 };

pub const Help = struct {
    /// Null without one, and then it has no document either.
    server: ?*Server = null,
    /// Its number for the server, or zero without one.
    document: u32 = 0,
    /// The last version that the server was told of.
    version: u64 = 0,
    picks: ?*c.blk_picks = null,
    completion: ?*c.blk_completion = null,
    marks: ?*c.blk_decorations = null,
    /// The last question of the core that was asked to the server, and its number there.
    asked: u32 = 0,
    request: u32 = 0,
    /// The text that the proposals are about.
    snapshot: ?*c.blk_snapshot = null,
    question: u32 = 0,
    /// What `question` is about, to ask it again.
    name_method: u32 = 0,
    name_place: u64 = 0,
    tries: u8 = 0,
    /// What the server refused, which `ask_again` asks some moments later: the proposals, and what a
    /// name is.
    is_refused: bool = false,
    refused: ?Asked = null,
    problems: std.ArrayList(Problem) = .empty,
    /// Where the compiler and the program say that something is wrong.
    faults: std.ArrayList(c.blk_mark) = .empty,
    extras: std.ArrayList(Extra) = .empty,
    extras_text: std.ArrayList(u8) = .empty,
    /// What the name under the mouse is, as Markdown, and where that name is.
    words: std.ArrayList(u8) = .empty,
    words_place: u64 = 0,
    /// What is known of `words_place` is on the screen, and whether the mouse asked for it.
    is_telling: bool = false,
    is_by_mouse: bool = false,
    /// The definition is in another file. The page takes it.
    elsewhere: ?Place = null,
    /// For the line of the state. The page takes it and says it.
    message: []const u8 = "",
    proposals: std.ArrayList(c.blk_proposal) = .empty,
    arguments: Arguments = .{},
    formatting: ?*c.blk_formatting = null,
    hints: Hints = .{},

    pub fn create(help: *Help, model: *Model) !void {
        var picks = sized(c.blk_picks_options);
        picks.allocator = model_zig.allocator;
        try check(c.blk_picks_create(&picks, &help.picks));
        var options = sized(c.blk_completion_options);
        options.allocator = model_zig.allocator;
        options.editor = model.editor;
        options.picks = help.picks;
        options.settings.size = @sizeOf(c.blk_completion_settings);
        try check(c.blk_completion_settings_usual(&options.settings));
        try check(c.blk_completion_create(&options, &help.completion));
        try help.arguments.create(model);
        var formatting = sized(c.blk_formatting_options);
        formatting.allocator = model_zig.allocator;
        formatting.editor = model.editor;
        try check(c.blk_formatting_create(&formatting, &help.formatting));
        try check(c.blk_decorations_create(&model_zig.allocator, model.document, problems_max, &help.marks));
        try check(c.blk_view_decorations_set(model.view, help.marks));
    }

    /// Before the view and the editor.
    pub fn destroy(help: *Help, model: *Model) void {
        help.forget_proposals();
        if (help.server) |server| server.detach(model);
        if (help.completion) |completion| c.blk_completion_destroy(completion);
        if (help.formatting) |formatting| c.blk_formatting_destroy(formatting);
        help.arguments.destroy();
        help.hints.deinit();
        if (help.picks) |picks| c.blk_picks_destroy(picks);
        if (model.view) |view| _ = c.blk_view_decorations_set(view, null);
        if (help.marks) |marks| c.blk_decorations_destroy(marks);
        help.forget_problems();
        help.problems.deinit(gpa);
        help.faults.deinit(gpa);
        help.extras.deinit(gpa);
        help.extras_text.deinit(gpa);
        help.words.deinit(gpa);
        help.proposals.deinit(gpa);
        if (help.elsewhere) |place| help.free_place(place);
        help.* = .{};
    }

    /// Some words of the window over the text, as if the mouse had asked for them.
    pub fn tell(help: *Help, text: []const u8, place: u64) void {
        help.words.clearRetainingCapacity();
        help.words.appendSlice(gpa, text) catch return;
        help.words_place = place;
        help.is_telling = true;
        help.is_by_mouse = true;
    }

    /// The server is another one: nobody answers what was asked.
    pub fn forget_answers(help: *Help) void {
        if (help.request != 0) {
            help.forget_proposals();
            help.give(&.{}, false);
        }
        help.question = 0;
        help.refused = null;
        help.is_refused = false;
        help.arguments.request = 0;
        help.hints.forget();
        help.stop_telling();
        help.forget_problems();
    }

    pub fn free_place(_: *const Help, place: Place) void {
        gpa.free(place.address);
    }

    /// The ones that open the proposals of the server.
    pub fn letters_set(help: *Help, server: *const Server) void {
        const piece = piece_of(server.letters.items);
        _ = c.blk_completion_sources_set(help.completion, &piece, 1);
        help.arguments.letters_set(server);
    }

    /// After each command, with none left out: the server gets what changed.
    pub fn follow(help: *Help, model: *Model) void {
        if (help.completion) |completion| c.blk_completion_follow(completion);
        help.stop_telling();
        const version = model.document_info().version;
        if (help.document != 0 and version != help.version) {
            _ = c.blk_lsp_document_changed(help.server.?.link.lsp, help.document);
            help.hints.edited_ns = model_zig.now_ns();
        }
        help.version = version;
        help.ask_all(model);
        if (help.server) |server| server.again();
    }

    pub fn saved(help: *Help) void {
        if (help.document == 0) return;
        _ = c.blk_lsp_document_saved(help.server.?.link.lsp, help.document);
        help.server.?.again();
    }

    // Asking --------------------------------------------------------------------------------------

    fn ask(help: *Help, method: u32, place: u64, tag: Asked, json: []const u8) u32 {
        var question = sized(c.blk_lsp_question);
        question.method = method;
        question.start = place;
        question.end = place;
        question.json = piece_of(json);
        question.tag = @backingInt(tag);
        return help.ask_question(&question);
    }

    /// About this file. Zero if there is no server that answers it.
    pub fn ask_question(help: *Help, question: *c.blk_lsp_question) u32 {
        const server = help.server orelse return 0;
        if (!server.link.is_ready or help.document == 0) return 0;
        if (c.blk_lsp_has(server.link.lsp, question.method) == 0) return 0;
        question.document = help.document;
        var request: u32 = 0;
        const result = c.blk_lsp_question_ask(server.link.lsp, question, &request);
        server.again();
        return if (result == c.BLK_OK) request else 0;
    }

    fn ask_name(help: *Help, method: u32, place: u64, tag: Asked) bool {
        help.cancel(help.question);
        help.name_method = method;
        help.name_place = place;
        help.tries = 0;
        help.refused = null;
        help.question = help.ask(method, place, tag, "");
        return help.question != 0;
    }

    fn cancel(help: *Help, request: u32) void {
        const server = help.server orelse return;
        if (request != 0) _ = c.blk_lsp_cancel(server.link.lsp, request);
    }

    pub fn ask_definition(help: *Help, place: u64) bool {
        return help.ask_name(c.BLK_LSP_TEXT_DOCUMENT_DEFINITION, place, .definition);
    }

    pub fn ask_words(help: *Help, place: u64) bool {
        help.stop_telling();
        help.words_place = place;
        help.is_telling = true;
        return help.ask_name(c.BLK_LSP_TEXT_DOCUMENT_HOVER, place, .words);
    }

    pub fn stop_telling(help: *Help) void {
        help.words.clearRetainingCapacity();
        help.is_telling = false;
        help.is_by_mouse = false;
    }

    /// The problem of the place that is told.
    pub fn problem_told(help: *const Help) []const u8 {
        if (!help.is_telling) return "";
        return if (help.problem_at(help.words_place)) |problem| problem.message else "";
    }

    pub fn ask_all(help: *Help, model: *Model) void {
        help.ask_proposals(model);
        help.arguments.ask(model);
        help.hints.ask(model);
    }

    /// Asks for what the core wants after anything that the editor did.
    pub fn ask_proposals(help: *Help, model: *Model) void {
        const state = help.completion_state();
        if (state.request == 0 or state.request == help.asked) return;
        help.cancel(help.request);
        help.forget_proposals();
        if (!help.is_refused) help.tries = 0;
        help.is_refused = false;
        help.asked = state.request;
        var room: [96]u8 = undefined;
        const json = context_of(&state, &room);
        var place: u64 = 0;
        const text = c.blk_document_text(model.document);
        const position: c.blk_position = .{ .line = state.line, .column = state.unit };
        _ = c.blk_text_position_find(text, position, c.BLK_ENCODING_UTF16, &place);
        help.request = help.ask(c.BLK_LSP_TEXT_DOCUMENT_COMPLETION, place, .proposals, json);
        if (help.request != 0) {
            if (c.blk_snapshot_take(model.document, &help.snapshot) == c.BLK_OK) return;
            help.cancel(help.request);
            help.request = 0;
        }
        help.give(&.{}, false);
    }

    /// Why the server is asked, as `CompletionContext`.
    fn context_of(state: *const c.blk_completion_state, room: []u8) []const u8 {
        if (state.cause == c.BLK_COMPLETION_LETTER and state.letter < 0x7F) {
            const letter: u8 = @intCast(state.letter);
            const escape = if (letter == '"' or letter == '\\') "\\" else "";
            return std.fmt.bufPrint(
                room,
                "\"context\":{{\"triggerKind\":2,\"triggerCharacter\":\"{s}{c}\"}}",
                .{ escape, letter },
            ) catch unreachable;
        }
        const kind: u32 = if (state.cause == c.BLK_COMPLETION_INCOMPLETE) 3 else 1;
        return std.fmt.bufPrint(room, "\"context\":{{\"triggerKind\":{d}}}", .{kind}) catch unreachable;
    }

    fn give(help: *Help, proposals: []const c.blk_proposal, is_cut: bool) void {
        const list: c.blk_completion_list = .{
            .is_incomplete = @intFromBool(is_cut),
            .proposals = proposals.ptr,
            .count = @intCast(proposals.len),
        };
        var answer = sized(c.blk_completion_answer);
        answer.request = help.asked;
        answer.lists = &list;
        answer.lists_count = 1;
        _ = c.blk_completion_answer_give(help.completion, &answer);
    }

    fn forget_proposals(help: *Help) void {
        if (help.snapshot) |snapshot| c.blk_snapshot_release(snapshot);
        help.snapshot = null;
        help.request = 0;
    }

    // Proposals -----------------------------------------------------------------------------------

    pub fn completion_state(help: *const Help) c.blk_completion_state {
        var found = sized(c.blk_completion_state);
        _ = c.blk_completion_state_get(help.completion, &found);
        return found;
    }

    pub fn is_open(help: *const Help) bool {
        const seen = help.completion_state().seen;
        return seen == c.BLK_COMPLETION_OPEN or seen == c.BLK_COMPLETION_FROZEN;
    }

    /// Some milliseconds after a letter. True if the colours that it needs are late.
    pub fn tick(help: *Help, model: *Model) bool {
        if (help.completion_state().is_quick == 0) return false;
        var line: u32 = 0;
        if (c.blk_completion_tick(help.completion, &line) == c.BLK_NEEDS_TOKENS) {
            const colours = model.colours orelse return false;
            return c.blk_document_colours_run(colours, colour_lines_waited) != 0 or help.tick_last(model);
        }
        help.ask_proposals(model);
        return false;
    }

    fn tick_last(help: *Help, model: *Model) bool {
        var line: u32 = 0;
        _ = c.blk_completion_tick(help.completion, &line);
        help.ask_proposals(model);
        return false;
    }

    pub fn invoke(help: *Help, model: *Model) void {
        _ = c.blk_completion_ask(help.completion, 0);
        help.ask_proposals(model);
    }

    /// Puts a proposal in the text. False if it was refused.
    pub fn accept(help: *Help, model: *Model, at: u32) bool {
        var item: c.blk_completion_item = undefined;
        if (c.blk_completion_get(help.completion, at, &item) != c.BLK_OK) return false;
        var edits: std.ArrayList(c.blk_unit_edit) = .empty;
        defer edits.deinit(gpa);
        for (help.extras.items) |extra| {
            if (item.source != 0 or extra.proposal != item.id) continue;
            // Without them the text would lack something, as an import.
            const range = extra.range orelse return false;
            const text = help.extras_text.items[extra.start..][0..extra.size];
            edits.append(gpa, .{ .range = range, .text = piece_of(text) }) catch return false;
        }
        var values = sized(c.blk_snippet);
        values.flags = c.BLK_SNIPPET_WITHOUT_TOKENS;
        var wanted = sized(c.blk_completion_accept);
        wanted.at = at;
        wanted.edits = edits.items.ptr;
        wanted.edits_count = @intCast(edits.items.len);
        for (0..4) |_| {
            var answer = sized(c.blk_completion_accepted);
            const result = c.blk_completion_accept_one(help.completion, &wanted, &answer);
            if (result == c.BLK_NEEDS_TOKENS) {
                const colours = model.colours;
                const is_ready = colours != null and
                    c.blk_document_colours_run(colours, colour_lines_waited) != 0;
                if (!is_ready) wanted.values = &values;
            } else if (result != c.BLK_OK and answer.missing_bytes > 0) {
                if (!model.reserve(answer.missing_bytes * 2)) return false;
            } else return result == c.BLK_OK;
        }
        return false;
    }

    /// Keeps the other edits of a proposal, because the answer is gone when it is accepted.
    fn keep_extras(help: *Help, from: *const c.blk_lsp_answer, proposal: u32) !void {
        var count: u32 = 0;
        // Without room it only says how many there are.
        _ = c.blk_lsp_edits_get(from, null, 0, &count);
        if (count == 0) return;
        const edits = try gpa.alloc(c.blk_edit, count);
        defer gpa.free(edits);
        if (c.blk_lsp_edits_get(from, edits.ptr, count, &count) != c.BLK_OK) {
            return help.extras.append(gpa, .{ .proposal = proposal, .range = null, .start = 0, .size = 0 });
        }
        for (edits[0..count]) |edit| {
            var first: c.blk_position = undefined;
            var last: c.blk_position = undefined;
            try check(c.blk_text_position_of(from.text, edit.start, c.BLK_ENCODING_UTF16, &first));
            try check(c.blk_text_position_of(from.text, edit.end, c.BLK_ENCODING_UTF16, &last));
            const begin = help.extras_text.items.len;
            if (edit.text_bytes > 0) {
                try help.extras_text.appendSlice(gpa, edit.text[0..edit.text_bytes]);
            }
            try help.extras.append(gpa, .{
                .proposal = proposal,
                .range = .{
                    .line = @intCast(first.line),
                    .start = @intCast(first.column),
                    .line_end = @intCast(last.line),
                    .end = @intCast(last.column),
                },
                .start = begin,
                .size = edit.text_bytes,
            });
        }
    }

    fn read_proposals(help: *Help, value: u32) !void {
        defer help.forget_proposals();
        errdefer help.give(&.{}, false);
        try help.proposals.ensureTotalCapacity(gpa, proposals_max);
        const room = help.proposals.allocatedSlice()[0..proposals_max];
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = help.server.?.link.lsp;
        from.text = c.blk_snapshot_text(help.snapshot);
        from.value = value;
        var count: u32 = 0;
        var is_cut: u32 = 0;
        _ = c.blk_lsp_proposals_get(&from, room.ptr, proposals_max, &count, &is_cut);
        const all = room[0..@min(count, proposals_max)];
        help.extras.clearRetainingCapacity();
        help.extras_text.clearRetainingCapacity();
        for (all, 0..) |*one, index| {
            if (one.flags & c.BLK_PROPOSAL_EDITS != 0) {
                from.value = c.blk_lsp_value_of(from.lsp, one.id, "additionalTextEdits");
                try help.keep_extras(&from, @intCast(index));
            }
            one.id = @intCast(index);
        }
        help.give(all, is_cut == 1);
    }

    // Problems ------------------------------------------------------------------------------------

    fn forget_problems(help: *Help) void {
        for (help.problems.items) |one| {
            _ = c.blk_decorations_remove(help.marks, one.mark);
            gpa.free(one.message);
            gpa.free(one.json);
        }
        help.problems.clearRetainingCapacity();
    }

    fn read_problems(help: *Help, model: *Model, event: *const c.blk_lsp_event) !void {
        // Others will come.
        if (event.document != help.document or event.is_old == 1) return;
        var room: [problems_max]c.blk_problem = undefined;
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = help.server.?.link.lsp;
        from.text = c.blk_document_text(model.document);
        from.value = c.blk_lsp_value_of(from.lsp, event.value, "diagnostics");
        var count: u32 = 0;
        _ = c.blk_lsp_problems_get(&from, 0, &room, room.len, &count);
        help.forget_problems();
        for (room[0..@min(count, room.len)]) |found| {
            var one = found;
            // One without letters is the next letter, to see it.
            if (one.start == one.end) _ = c.blk_text_grapheme_after(from.text, one.start, &one.end);
            const mark = try help.mark_wrong(one.start, one.end, one.severity);
            var message = sized(c.blk_lsp_value);
            _ = c.blk_lsp_value_get(from.lsp, c.blk_lsp_value_of(from.lsp, one.id, "message"), &message);
            const text = try gpa.dupe(u8, text_of(message.text));
            errdefer gpa.free(text);
            const json = try json_of(from.lsp, one.id);
            errdefer gpa.free(json);
            try help.problems.append(gpa, .{
                .mark = mark,
                .severity = one.severity,
                .message = text,
                .json = json,
            });
        }
    }

    fn mark_wrong(help: *Help, start: u64, end: u64, severity: u32) !c.blk_mark {
        var options = sized(c.blk_decoration_options);
        options.marks = c.BLK_MARK_START_AFTER;
        options.start = start;
        options.end = end;
        options.decoration = .{
            .look = if (severity == 4) look_error else look_warning,
            .order = @intCast(severity),
            .paint = c.BLK_PAINT_TEXT | c.BLK_PAINT_RULER,
            .flags = c.BLK_DECORATION_IS_PROBLEM,
        };
        var mark: c.blk_mark = undefined;
        try check(c.blk_decorations_add(help.marks, &options, &mark));
        return mark;
    }

    pub fn forget_faults(help: *Help) void {
        for (help.faults.items) |mark| _ = c.blk_decorations_remove(help.marks, mark);
        help.faults.clearRetainingCapacity();
    }

    /// What is wrong for the compiler or the program, from 1, the least, to 4. Without an end it is one
    /// letter.
    pub fn add_fault(help: *Help, model: *const Model, start: u64, end: ?u64, severity: u32) !void {
        const text = c.blk_document_text(model.document);
        var last = end orelse start;
        if (last <= start and c.blk_text_grapheme_after(text, start, &last) != c.BLK_OK) last = start;
        // At the end of a line there is no letter to put it under.
        try help.faults.ensureUnusedCapacity(gpa, 1);
        help.faults.appendAssumeCapacity(try help.mark_wrong(start, last, severity));
    }

    fn json_of(lsp: ?*const c.blk_lsp, value: u32) ![]u8 {
        var room: [problem_json_max]u8 = undefined;
        var size: u32 = 0;
        const result = c.blk_lsp_value_json(lsp, value, &room, room.len, &size);
        return gpa.dupe(u8, if (result == c.BLK_OK) room[0..size] else "");
    }

    /// The `context` of a question about actions: the problems that touch a range.
    pub fn write_problems(help: *const Help, json: *std.ArrayList(u8), start: u64, end: u64) !void {
        try json.appendSlice(gpa, "\"context\":{\"diagnostics\":[");
        var count: u32 = 0;
        for (help.problems.items) |*one| {
            const where = help.range_of(one) orelse continue;
            if (where.start > end or where.end < start or one.json.len == 0) continue;
            if (count > 0) try json.append(gpa, ',');
            try json.appendSlice(gpa, one.json);
            count += 1;
        }
        try json.appendSlice(gpa, "],\"triggerKind\":1}");
    }

    /// Where a problem is now. Null if its text is gone.
    pub fn range_of(help: *const Help, problem: *const Problem) ?c.blk_range {
        return help.range_of_mark(problem.mark);
    }

    fn range_of_mark(help: *const Help, mark: c.blk_mark) ?c.blk_range {
        var where = sized(c.blk_decoration_options);
        if (c.blk_decorations_get(help.marks, mark, &where) != c.BLK_OK) return null;
        return .{ .start = where.start, .end = where.end };
    }

    /// The worst problem at a place.
    pub fn problem_at(help: *const Help, place: u64) ?*const Problem {
        var worst: ?*const Problem = null;
        for (help.problems.items) |*one| {
            const where = help.range_of(one) orelse continue;
            if (where.start > place or where.end < place) continue;
            if (worst == null or one.severity > worst.?.severity) worst = one;
        }
        return worst;
    }

    /// Where the next problem starts, or the one before. After the last one comes the first.
    pub fn problem_from(help: *const Help, place: u64, is_next: bool) ?u64 {
        var closest: ?u64 = null;
        var farthest: ?u64 = null;
        for (0..help.problems.items.len + help.faults.items.len) |index| {
            const mark = if (index < help.problems.items.len) help.problems.items[index].mark else help.faults.items[index - help.problems.items.len];
            const at = (help.range_of_mark(mark) orelse continue).start;
            const is_ahead = if (is_next) at > place else at < place;
            const is_first = if (is_next) at < farthest orelse at + 1 else at > farthest orelse 0;
            if (is_first or farthest == null) farthest = at;
            if (!is_ahead) continue;
            const is_closer = if (closest) |old| (at < old) == is_next and at != old else true;
            if (is_closer) closest = at;
        }
        return closest orelse farthest;
    }

    // What the server says ------------------------------------------------------------------------

    /// What any server event says about this file.
    pub fn hear(help: *Help, model: *Model, event: *const c.blk_lsp_event) !void {
        const is_answer = event.kind == c.BLK_LSP_ANSWERED;
        if (try help.hints.hear(model, event)) return;
        switch (event.kind) {
            c.BLK_LSP_LOST => {
                help.document = 0;
            },
            c.BLK_LSP_TOLD => if (event.method == c.BLK_LSP_TEXT_DOCUMENT_PUBLISH_DIAGNOSTICS) {
                try help.read_problems(model, event);
            },
            else => {},
        }
        if ((!is_answer and event.kind != c.BLK_LSP_FAILED) or event.request == 0) return;
        if (event.request == help.request) {
            const is_null = is_answer and hints_zig.is_null(help.server.?.link.lsp, event.value);
            if (is_answer and !is_null) {
                help.tries = 0;
                return help.read_proposals(event.value);
            }
            help.forget_proposals();
            // The core still waits for them.
            if (if (is_null) help.is_null_worth_again() else help.is_worth_again(event)) {
                help.asked = 0;
                help.is_refused = true;
                return;
            }
            help.give(&.{}, false);
        } else if (event.request == help.arguments.request) {
            if (!is_answer) return help.arguments.close();
            try help.arguments.read(help.server.?.link.lsp, event.value);
        } else if (event.request == help.question) {
            help.question = 0;
            if (!is_answer and help.is_worth_again(event)) {
                help.refused = @fromBackingInt(event.tag);
                return;
            }
            // Nobody asked for what the mouse goes over.
            const is_told = !is_answer and !help.is_by_mouse;
            if (is_told) help.message = "The language server is busy: try again";
            if (is_answer) help.tries = 0;
            if (!is_answer or event.is_old == 1) return;
            // It is too late for it.
            if (event.tag == @backingInt(Asked.words) and !help.is_telling) return;
            if (event.tag == @backingInt(Asked.definition)) try help.read_definition(model, event.value);
            if (event.tag == @backingInt(Asked.words)) try help.read_words(event.value);
        }
    }

    /// A server that is still reading the libraries refuses what it is asked, and it goes well some
    /// moments later.
    fn is_worth_again(help: *Help, event: *const c.blk_lsp_event) bool {
        if (!is_busy(event)) return false;
        help.tries +|= 1;
        return help.tries <= tries_max;
    }

    /// rust-analyzer says null, and not a list without anything, while it is busy. Others may mean
    /// that there is nothing, so it is asked for a few seconds only.
    fn is_null_worth_again(help: *Help) bool {
        help.tries +|= 1;
        return help.tries <= tries_max / 4;
    }

    /// The server refused it because the text changed or it had something else to do.
    pub fn is_busy(event: *const c.blk_lsp_event) bool {
        return event.kind == c.BLK_LSP_FAILED and (event.code == content_modified or event.code == server_cancelled);
    }

    pub fn has_refused(help: *const Help) bool {
        return help.is_refused or help.refused != null;
    }

    pub fn ask_again(help: *Help, model: *Model) void {
        if (help.is_refused) help.ask_proposals(model);
        const tag = help.refused orelse return;
        help.refused = null;
        if (tag == .words and !help.is_telling) return;
        help.question = help.ask(help.name_method, help.name_place, tag, "");
    }

    fn read_definition(help: *Help, model: *Model, value: u32) !void {
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = help.server.?.link.lsp;
        from.value = value;
        var found: c.blk_reference = undefined;
        var count: u32 = 0;
        _ = c.blk_lsp_references_get(&from, &found, 1, &count);
        if (count == 0) {
            help.message = "Nothing defines it";
            return;
        }
        if (c.blk_lsp_document_find(from.lsp, found.file) != help.document) {
            const address = try gpa.dupe(u8, text_of(found.file));
            if (help.elsewhere) |old| gpa.free(old.address);
            help.elsewhere = .{
                .address = address,
                .line = found.line,
                .unit = found.unit,
                .encoding = c.blk_lsp_encoding(from.lsp),
            };
            return;
        }
        var place: u64 = 0;
        const position: c.blk_position = .{ .line = found.line, .column = found.unit };
        const text = c.blk_document_text(model.document);
        _ = c.blk_text_position_find(text, position, c.blk_lsp_encoding(from.lsp), &place);
        _ = model.run(c.BLK_DO_MOVE_TO, .{ .place = place });
    }

    /// Markdown as plain lines, in its own place: without what starts a title, the lines around code,
    /// the rules, the marks around a name, and where a link goes. Gives how long it is.
    fn without_marks(words: []u8) usize {
        var size: usize = 0;
        var is_code = false;
        var at: usize = 0;
        while (at < words.len) {
            const end = std.mem.findScalarPos(u8, words, at, '\n') orelse words.len;
            var line = words[at..end];
            at = end + 1;
            if (std.mem.startsWith(u8, line, "```")) {
                is_code = !is_code;
                continue;
            }
            if (!is_code) {
                if (std.mem.eql(u8, line, "---")) continue;
                const title = std.mem.findNone(u8, line, "#") orelse line.len;
                if (title > 0) line = line[@min(title + 1, line.len)..];
            }
            var next: usize = 0;
            while (next < line.len) {
                const letter = line[next];
                next += 1;
                if (!is_code) {
                    if (letter == '`') continue;
                    if (letter == '[' and std.mem.findPos(u8, line, next, "](") != null) continue;
                    if (letter == ']' and next < line.len and line[next] == '(') {
                        if (std.mem.findScalarPos(u8, line, next, ')')) |last| {
                            next = last + 1;
                            continue;
                        }
                    }
                    const is_mark = letter == '\\' and next < line.len and std.ascii.isPunctuation(line[next]);
                    if (is_mark) {
                        words[size] = line[next];
                        size += 1;
                        next += 1;
                        continue;
                    }
                }
                words[size] = letter;
                size += 1;
            }
            // What is read is always ahead of what is written.
            if (at <= words.len) {
                words[size] = '\n';
                size += 1;
            }
        }
        return size;
    }

    test without_marks {
        var words = "### function `f`\n\n---\nIt is `#1` a\\_b\n[f on x](http://x)!\n```c\n#define `[](\n```".*;
        const size = without_marks(&words);
        const wanted = "function f\n\nIt is #1 a_b\nf on x!\n#define `[](\n";
        try std.testing.expectEqualStrings(wanted, words[0..size]);
    }

    fn read_words(help: *Help, value: u32) !void {
        var from = std.mem.zeroes(c.blk_lsp_answer);
        from.lsp = help.server.?.link.lsp;
        from.value = c.blk_lsp_value_of(from.lsp, value, "contents");
        var size: u32 = 0;
        var is_markdown: u32 = 0;
        // Without room it only says how much it needs.
        if (c.blk_lsp_words_get(&from, null, 0, &size, &is_markdown) == c.BLK_INVALID) return;
        const words = try help.words.addManyAsSlice(gpa, size);
        _ = c.blk_lsp_words_get(&from, words.ptr, size, &size, &is_markdown);
        help.words.shrinkRetainingCapacity(if (is_markdown == 1) without_marks(words) else words.len);
    }
};
