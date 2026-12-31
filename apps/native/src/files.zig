//! The files that are open in tabs, over the ones of the session, and the language servers that help
//! with them. The text of a tab is of Blinky, and the session gets each change of it.
const std = @import("std");
const c = @import("blinky");
const net = @import("net.zig");
const wire = @import("wire.zig");
const paths = @import("paths.zig");
const run_zig = @import("run.zig");
const language_zig = @import("language.zig");
const model_zig = @import("model.zig");
const Client = @import("client.zig").Client;
const Language = language_zig.Language;
const Model = model_zig.Model;
const Server = @import("server.zig").Server;
const Vim = @import("vim.zig").Vim;
const Work = @import("work.zig").Work;
const Allocator = std.mem.Allocator;

/// Places to go back to.
const trail_max = 64;
/// A text up to here is sent with each key. To read all of a larger one takes longer, so it waits for
/// a pause.
const quick_bytes = 1 << 16;
const large_wait_ms = 40;

pub const File = struct {
    /// From the folder of the sources.
    path: [:0]u8,
    /// What the language servers call it.
    address: []u8 = &.{},
    model: Model = .{},
    /// The content of the document that the session has.
    sent_content: u32 = 0,
    /// What `session.File.outside` was when the text was taken.
    outside: u32 = 0,
    /// What `client.run.problems_news` was when its faults were marked.
    faults_seen: ?u32 = null,
    /// Of the language servers, or null if none knows it.
    language: ?Language = null,

    /// The name of its language, as the servers say it.
    pub fn id(one: *const File) []const u8 {
        return language_zig.id_of(one.path, one.language orelse return "plaintext");
    }

    pub fn is_unsent(one: *const File) bool {
        return one.model.document_info().content != one.sent_content;
    }
};

/// A place to come back to. The name is its own, as it may live longer than the file.
const Step = struct { path: []u8, place: u64 };

pub const Files = struct {
    gpa: Allocator,
    client: *Client,
    list: std.ArrayList(*File) = .empty,
    at: usize = 0,
    /// What is shown when no file is open.
    blank: *File,
    languages: model_zig.Languages = .{},
    copied: *model_zig.Copied,
    servers: std.EnumArray(Language, ?*Server) = .initFill(null),
    /// The ones that ended by themselves. They are not started again until another file is shown, as one
    /// that cannot start would be started for ever.
    gone: std.EnumSet(Language) = .empty,
    /// The file and the session of `gone`.
    gone_place: u64 = 0,
    /// What a server was asked to do.
    work: Work = .{},
    /// How many files were opened up to now.
    opened: u32 = 0,
    trail: std.ArrayList(Step) = .empty,
    /// The keys of Vim, for all the files. Null for the usual ones.
    vim: ?Vim = null,
    /// `client.sessions` when the files were taken, and which session it was.
    sessions: u32 = 0,
    session_id: []u8 = &.{},
    /// A large text waits until then to be sent.
    send_ms: ?u64 = null,
    /// It grows when the problems of a server may be others.
    news: u32 = 0,

    pub fn init(gpa: Allocator, client: *Client) !Files {
        const blank = try gpa.create(File);
        errdefer gpa.destroy(blank);
        blank.* = .{ .path = try gpa.dupeSentinel(u8, "", 0) };
        errdefer gpa.free(blank.path);
        const copied = try gpa.create(model_zig.Copied);
        errdefer gpa.destroy(copied);
        copied.* = .{};
        blank.model.copied = copied;
        errdefer blank.model.close();
        try blank.model.open("", "");
        return .{ .gpa = gpa, .client = client, .blank = blank, .copied = copied, .opened = 1 };
    }

    pub fn deinit(files: *Files) void {
        files.close_all();
        files.close_file(files.blank);
        if (files.vim) |*vim| vim.stop();
        files.work.deinit();
        files.languages.deinit();
        files.copied.deinit();
        files.gpa.destroy(files.copied);
        files.list.deinit(files.gpa);
        files.trail.deinit(files.gpa);
        files.gpa.free(files.session_id);
        files.* = undefined;
    }

    pub fn current(files: *const Files) *File {
        return if (files.list.items.len == 0) files.blank else files.list.items[files.at];
    }

    pub fn is_empty(files: *const Files) bool {
        return files.list.items.len == 0;
    }

    pub fn entry(files: *const Files) []const u8 {
        return if (files.client.session) |*session| session.entry else "";
    }

    pub fn find(files: *const Files, path: []const u8) ?usize {
        for (files.list.items, 0..) |one, index| if (std.mem.eql(u8, one.path, path)) return index;
        return null;
    }

    // Tabs ----------------------------------------------------------------------------------------

    /// Shows a file of the session, which gets a tab if it has none.
    pub fn open(files: *Files, path: []const u8) !void {
        if (files.find(path)) |index| {
            files.at = index;
        } else {
            const session = &(files.client.session orelse return error.NoSession);
            const own = session.find(path) orelse return error.FileNotFound;
            const one = try files.create(own.path, own.uri, own.source);
            one.outside = own.outside;
            errdefer files.close_file(one);
            try files.list.append(files.gpa, one);
            files.at = files.list.items.len - 1;
        }
        files.help();
        files.client.show_file(files.current().path);
    }

    fn create(files: *Files, path: []const u8, address: []const u8, text: []const u8) !*File {
        const one = try files.gpa.create(File);
        errdefer files.gpa.destroy(one);
        const real = try files.gpa.dupeSentinel(u8, path, 0);
        errdefer files.gpa.free(real);
        one.* = .{ .path = real, .address = try files.gpa.dupe(u8, address), .language = Language.of_server(path, files.client.language()) };
        errdefer files.gpa.free(one.address);
        errdefer one.model.close();
        one.model.name = one.path;
        one.model.languages = try files.languages.of_file(path, text);
        one.model.copied = files.copied;
        one.model.number = files.opened;
        files.opened += 1;
        try one.model.open(path, text);
        // Before any command: rows that are counted for another size would be the guess for this one.
        one.model.resize_as(&files.current().model);
        one.sent_content = one.model.document_info().content;
        return one;
    }

    /// The text of a view must be another one before this.
    pub fn close(files: *Files, index: usize) void {
        const one = files.list.orderedRemove(index);
        if (files.at > index or files.at == files.list.items.len) files.at -|= 1;
        files.close_file(one);
    }

    fn close_file(files: *Files, one: *File) void {
        files.work.forget(&one.model);
        if (one.model.help.server) |server| server.detach(&one.model);
        if (files.vim) |*vim| vim.forget(&one.model);
        one.model.close();
        files.gpa.free(one.path);
        files.gpa.free(one.address);
        files.gpa.destroy(one);
    }

    fn close_all(files: *Files) void {
        while (files.list.items.len > 0) files.close(files.list.items.len - 1);
        for (&files.servers.values) |*server| {
            if (server.*) |own| own.stop();
            server.* = null;
        }
        for (files.trail.items) |mark| files.gpa.free(mark.path);
        files.trail.clearRetainingCapacity();
    }

    pub fn step(files: *Files, is_next: bool) void {
        const count = files.list.items.len;
        if (count == 0) return;
        files.at = paths.tab_beside(count, files.at, is_next);
        files.help();
        files.client.show_file(files.current().path);
    }

    // The session ---------------------------------------------------------------------------------

    /// After the client heard something: the tabs follow the files of the session. The text of a view
    /// may be gone after this, so nobody keeps a model from before.
    pub fn follow(files: *Files) !void {
        const client = files.client;
        const session = &(client.session orelse return);
        if (files.sessions != client.sessions) {
            files.sessions = client.sessions;
            files.close_all();
            try files.keep_id(session.id());
            return files.open(session.entry);
        }
        if (!std.mem.eql(u8, files.session_id, session.id())) {
            // It came back with the same files, under other addresses.
            for (files.list.items) |one| if (one.model.help.server) |server| server.detach(&one.model);
            for (&files.servers.values) |*server| {
                if (server.*) |own| own.stop();
                server.* = null;
            }
            try files.keep_id(session.id());
        }
        var index = files.list.items.len;
        while (index > 0) {
            index -= 1;
            const one = files.list.items[index];
            const own = session.find(one.path) orelse {
                files.close(index);
                continue;
            };
            if (!std.mem.eql(u8, one.address, own.uri)) {
                const address = try files.gpa.dupe(u8, own.uri);
                files.gpa.free(one.address);
                one.address = address;
            }
            if (one.outside == own.outside) continue;
            one.outside = own.outside;
            if (!one.model.replace_text(own.source)) client.say_status("There is no memory for the new text of {s}", .{one.path});
            one.sent_content = one.model.document_info().content;
            one.model.help.follow(&one.model);
        }
        if (files.list.items.len == 0) try files.open(session.entry);
        // What is written while another workspace is on its way would be lost.
        for (files.list.items) |one| one.model.set_read_only(client.is_switching());
        files.help();
    }

    fn keep_id(files: *Files, id: []const u8) !void {
        const own = try files.gpa.dupe(u8, id);
        files.gpa.free(files.session_id);
        files.session_id = own;
    }

    /// Gives the session what was written. A large text waits for a pause, unless somebody needs it
    /// now, as a run does.
    pub fn send(files: *Files, is_now: bool) void {
        const time = files.client.now();
        const is_due = if (files.send_ms) |at| at <= time else false;
        var waits = false;
        for (files.list.items) |one| {
            if (!one.is_unsent()) continue;
            const size = c.blk_text_end(c.blk_document_text(one.model.document)).byte;
            if (!is_now and !is_due and size > quick_bytes) {
                waits = true;
                // Nothing from outside takes its place meanwhile.
                if (files.client.session) |*session| if (session.find(one.path)) |own| {
                    own.is_ahead = true;
                };
                continue;
            }
            const text = one.model.text_to_keep(files.gpa) catch return;
            defer files.gpa.free(text);
            files.client.edit(one.path, text) catch return;
            one.sent_content = one.model.document_info().content;
        }
        files.send_ms = if (!waits) null else files.send_ms orelse time + large_wait_ms;
        files.mark_faults();
        // A server that rested starts again with the next edit.
        files.help();
    }

    pub fn rename(files: *Files, path: []const u8, other: []const u8) !void {
        files.send(true);
        const session = &(files.client.session orelse return);
        try session.rename(path, other);
        files.client.flush();
        for (files.trail.items) |*mark| if (std.mem.eql(u8, mark.path, path)) {
            const own = try files.gpa.dupe(u8, other);
            files.gpa.free(mark.path);
            mark.path = own;
        };
        const index = files.find(path) orelse return;
        const own = session.find(other) orelse return;
        const same = files.list.items[index];
        if (try files.is_of_language(same, other, own.source)) return files.call_as(same, other, own.uri);
        // Of another language, it is another document.
        const one = try files.create(other, own.uri, own.source);
        one.outside = own.outside;
        const old = files.list.items[index];
        files.list.items[index] = one;
        files.close_file(old);
        files.help();
    }

    /// The server knows only files, so each one goes by itself.
    pub fn rename_folder(files: *Files, folder: []const u8, other: []const u8) !void {
        var arena: std.heap.ArenaAllocator = .init(files.gpa);
        defer arena.deinit();
        const session = &(files.client.session orelse return);
        for (try session.paths(arena.allocator())) |path| if (paths.is_of(path, folder)) {
            const own = try arena.allocator().dupe(u8, path);
            try files.rename(own, try paths.moved(arena.allocator(), own, folder, other));
        };
    }

    pub fn delete_folder(files: *Files, folder: []const u8) !void {
        const session = &(files.client.session orelse return);
        var index = session.files.items.len;
        while (index > 0) {
            index -= 1;
            const path = session.files.items[index].path;
            if (paths.is_of(path, folder)) try session.delete(path);
        }
        files.client.flush();
    }

    fn is_of_language(files: *Files, one: *const File, path: []const u8, text: []const u8) !bool {
        if (one.language != Language.of_server(path, files.client.language())) return false;
        return one.model.languages == try files.languages.of_file(path, text);
    }

    /// The same document under another name, with its undo and its cursors.
    fn call_as(files: *Files, one: *File, path: []const u8, address: []const u8) !void {
        const real = try files.gpa.dupeSentinel(u8, path, 0);
        errdefer files.gpa.free(real);
        const own = try files.gpa.dupe(u8, address);
        // The server knows it by its address, so it is opened there again.
        files.work.forget(&one.model);
        if (one.model.help.server) |server| server.detach(&one.model);
        one.model.help.forget_answers();
        files.gpa.free(one.path);
        files.gpa.free(one.address);
        one.path = real;
        one.address = own;
        one.model.name = real;
        if (files.vim) |*vim| vim.name_again(&one.model);
        one.model.extension_set(path);
        one.faults_seen = null;
        files.help();
    }

    // Texts for others ----------------------------------------------------------------------------

    /// The path of an address of a language server, or null if it is not of this session.
    pub fn path_of(files: *const Files, address: []const u8) ?[]const u8 {
        const session = &(files.client.session orelse return null);
        for (session.files.items) |*file| if (is_same_address(file.uri, address)) return file.path;
        return null;
    }

    /// Where a file or a folder of the session is on the disk, or the folder of them all with an empty
    /// path. The server is always one of this computer. The caller frees it.
    pub fn disk_path(files: *const Files, gpa: Allocator, path: []const u8) !?[]u8 {
        const session = &(files.client.session orelse return null);
        const folder = session.folder_address();
        const start = "file://";
        if (!std.mem.startsWith(u8, folder, start)) return null;
        var place: std.ArrayList(u8) = .empty;
        errdefer place.deinit(gpa);
        var at: usize = start.len;
        while (at < folder.len) try place.append(gpa, letter_of(folder, &at));
        try place.appendSlice(gpa, path);
        if (path.len == 0) place.shrinkRetainingCapacity(std.mem.trimEnd(u8, place.items, "/").len);
        return try place.toOwnedSlice(gpa);
    }

    /// The caller frees it.
    pub fn text_of(files: *const Files, gpa: Allocator, path: []const u8) ![]u8 {
        if (files.find(path)) |index| return files.list.items[index].model.whole_text(gpa);
        const session = &(files.client.session orelse return error.NoSession);
        return gpa.dupe(u8, (session.find(path) orelse return error.FileNotFound).source);
    }

    /// What the run and the language servers say is wrong.
    pub fn problems(files: *const Files, arena: Allocator) ![]run_zig.Problem {
        var all: std.ArrayList(run_zig.Problem) = .empty;
        const own_entry = files.entry();
        try all.appendSlice(arena, try files.client.run.all_problems(arena, own_entry));
        for (files.list.items) |one| {
            const server = one.model.help.server orelse continue;
            const text = c.blk_document_text(one.model.document);
            next: for (one.model.help.problems.items) |*problem| {
                const range = one.model.help.range_of(problem) orelse continue;
                var at: c.blk_position = undefined;
                if (c.blk_text_position_of(text, range.start, c.BLK_ENCODING_UTF16, &at) != c.BLK_OK) continue;
                const own = try arena.create(wire.Problem);
                own.* = .{
                    .message = problem.message,
                    .path = one.path,
                    .severity = switch (problem.severity) {
                        4 => .@"error",
                        3 => .warning,
                        2 => .information,
                        else => .hint,
                    },
                    .line = @intCast(at.line + 1),
                    .column = @intCast(at.column + 1),
                    .code = code_of(arena, problem.json),
                };
                for (all.items) |known| if (run_zig.is_same_problem(known.own, own, own_entry)) continue :next;
                // Its line is the one of now.
                try all.append(arena, .{ .owner = server.language.pack().server, .version = std.math.maxInt(u64), .own = own });
            }
        }
        return all.items;
    }

    /// How a part of the server counts the letters of a line, for Blinky.
    pub fn encoding_of(files: *const Files, path: []const u8, source: language_zig.Source) u32 {
        const own = Language.of_path(path) orelse files.client.run_language orelse files.client.language();
        return switch (language_zig.unit_of(own, source)) {
            .bytes => c.BLK_ENCODING_UTF8,
            .utf16 => c.BLK_ENCODING_UTF16,
            .code_points => c.BLK_ENCODING_UTF32,
        };
    }

    /// Where a problem starts now. Its line may have moved since the run that says it.
    pub fn place_of(files: *const Files, problem: *const run_zig.Problem) struct { path: []const u8, line: u32, column: u32, encoding: u32 } {
        const path = wire.path_of(problem.own.path, files.entry());
        const file = if (files.client.session) |*session| session.find(path) else null;
        const line = if (file) |one| one.moves.now_of(problem.version, problem.own.line) orelse problem.own.line else problem.own.line;
        return .{ .path = path, .line = line, .column = problem.own.column, .encoding = files.encoding_of(path, .{ .diagnostic = problem.owner }) };
    }

    /// A wave under what the compiler and the program say, in the files that are open.
    fn mark_faults(files: *Files) void {
        const run = &files.client.run;
        for (files.list.items) |one| {
            if (one.faults_seen == run.problems_news) continue;
            one.faults_seen = run.problems_news;
            const model = &one.model;
            model.help.forget_faults();
            const text = c.blk_document_text(model.document);
            for (run.problems.items) |*group| for (group.own.value.diagnostics) |*own| {
                const place = files.place_of(&.{ .owner = group.own.value.owner, .version = group.version, .own = own });
                if (!std.mem.eql(u8, place.path, one.path)) continue;
                const start = byte_at(text, place.line, place.column, place.encoding) orelse continue;
                const end = if (own.endColumn) |column| byte_at(text, place.line + (own.endLine orelse own.line) -| own.line, column, place.encoding) else null;
                model.help.add_fault(model, start, end, switch (own.severity) {
                    .@"error" => 4,
                    .warning => 3,
                    .information => 2,
                    .hint => 1,
                }) catch return;
            };
        }
    }

    /// The line and the column go from 1.
    fn byte_at(text: ?*const c.blk_text, line: u32, column: u32, encoding: u32) ?u64 {
        var place: u64 = 0;
        const position: c.blk_position = .{ .line = line -| 1, .column = column -| 1 };
        const result = c.blk_text_position_find(text, position, encoding, &place);
        return if (result == c.BLK_OK) place else null;
    }

    fn code_of(arena: Allocator, json: []const u8) ?std.json.Value {
        const Said = struct { code: ?std.json.Value = null };
        const said = std.json.parseFromSliceLeaky(Said, arena, json, .{ .ignore_unknown_fields = true }) catch return null;
        return said.code;
    }

    // Language servers ----------------------------------------------------------------------------

    /// The file on the screen gets the server of its language, which starts if it has to.
    pub fn help(files: *Files) void {
        for (&files.servers.values) |*slot| if (slot.*) |server| {
            if (!server.is_lost or (server.is_paused and !files.current().is_unsent() and !files.is_wanted(server))) continue;
            for (files.list.items) |one| if (one.model.help.server == server) server.detach(&one.model);
            files.work.forget_server(server);
            if (!server.is_paused) files.gone.insert(server.language);
            server.stop();
            slot.* = null;
        };
        if (files.is_empty() or files.client.connection != .open) {
            files.gone = .empty;
            return;
        }
        const one = files.current();
        const place = std.hash.Wyhash.hash(files.client.sessions, one.path);
        if (place != files.gone_place) files.gone = .empty;
        files.gone_place = place;
        if (one.model.help.server != null) return;
        const own = one.language orelse return;
        if (files.gone.contains(own)) return;
        const session = &files.client.session.?;
        if (session.made.value.has_no_server(own) != null) return;
        const server = files.servers.get(own) orelse blk: {
            const made = Server.start(files.client, own) orelse return;
            files.servers.set(own, made);
            break :blk made;
        };
        _ = server.attach(&one.model, one.address, one.id());
    }

    /// Somebody wrote in a file of a server that rests.
    fn is_wanted(files: *const Files, server: *const Server) bool {
        for (files.list.items) |one| {
            if (one.model.help.server == server and one.model.help.version != one.model.document_info().version) return true;
        }
        return false;
    }

    /// What `Client.hear_all` has no use for: the sockets of the language servers.
    pub fn hear_socket(files: *Files, news: *const net.News) void {
        for (files.servers.values) |slot| if (slot) |server| {
            if (!server.is_of(news.id)) continue;
            files.news += 1;
            server.hear(files, news);
            if (server.said.items.len > 0) files.client.say_status("{s}", .{server.said.items});
            server.said.clearRetainingCapacity();
            const name = server.language.pack().server;
            switch (server.news) {
                .none => return,
                .ready => files.client.say_status("{s} connected", .{name}),
                .lost => files.client.say_status("{s} disconnected", .{name}),
                .paused => files.client.say_status("{s} paused while idle; it resumes when you type", .{name}),
                .restarted => files.client.say_status("{s} restarting", .{name}),
            }
            server.news = .none;
            return;
        };
    }

    // Places --------------------------------------------------------------------------------------

    /// Where the cursor is, to come back.
    pub fn leave_mark(files: *Files) void {
        if (files.is_empty()) return;
        const one = files.current();
        const step_now: Step = .{
            .path = files.gpa.dupe(u8, one.path) catch return,
            .place = one.model.selected()[0].cursor,
        };
        if (files.trail.items.len == trail_max) files.gpa.free(files.trail.orderedRemove(0).path);
        files.trail.append(files.gpa, step_now) catch files.gpa.free(step_now.path);
    }

    /// False if there is no place to go back to.
    pub fn go_back(files: *Files) bool {
        while (files.trail.pop()) |mark| {
            defer files.gpa.free(mark.path);
            files.open(mark.path) catch continue;
            files.go_to(mark.place);
            return true;
        }
        return false;
    }

    pub fn go_to(files: *Files, place: u64) void {
        _ = files.current().model.run(c.BLK_DO_MOVE_TO, .{ .place = place });
    }

    pub fn go_to_position(files: *Files, line: u64, column: u64, encoding: u32) void {
        const model = &files.current().model;
        var place: u64 = 0;
        const position: c.blk_position = .{ .line = line, .column = column };
        _ = c.blk_text_position_find(c.blk_document_text(model.document), position, encoding, &place);
        files.go_to(place);
    }

    /// A definition, in this file or in another one. True if it went there: an answer that comes when
    /// the person is in another place moves nobody.
    pub fn follow_elsewhere(files: *Files) !bool {
        for (files.list.items) |one| if (one != files.current()) {
            if (one.model.help.elsewhere) |late| one.model.help.free_place(late);
            one.model.help.elsewhere = null;
        };
        const asked = &files.current().model.help;
        const place = asked.elsewhere orelse return false;
        asked.elsewhere = null;
        defer asked.free_place(place);
        if (files.current().model.selected()[0].cursor != asked.asked_cursor) return false;
        // The library of a language is not of the session, and there is nothing to show.
        const path = files.path_of(place.address) orelse return error.OutOfTheSession;
        files.leave_mark();
        try files.open(path);
        files.go_to_position(place.line, place.unit, place.encoding);
        return true;
    }

    pub fn flip_vim(files: *Files) !void {
        if (files.vim) |*vim| {
            for (files.list.items) |one| vim.forget(&one.model);
            vim.forget(&files.blank.model);
            vim.stop();
            files.vim = null;
        } else files.vim = try .start();
    }
};

/// A server may write an address with other escapes than the ones that it was given.
fn is_same_address(left: []const u8, right: []const u8) bool {
    if (std.mem.eql(u8, left, right)) return true;
    var at: [2]usize = .{ 0, 0 };
    while (at[0] < left.len and at[1] < right.len) {
        if (letter_of(left, &at[0]) != letter_of(right, &at[1])) return false;
    }
    return at[0] == left.len and at[1] == right.len;
}

fn letter_of(address: []const u8, at: *usize) u8 {
    const letter = address[at.*];
    at.* += 1;
    if (letter != '%' or at.* + 2 > address.len) return letter;
    const value = std.fmt.parseInt(u8, address[at.*..][0..2], 16) catch return letter;
    at.* += 2;
    return value;
}

test "one address with other escapes" {
    try std.testing.expect(is_same_address("file:///tmp/a b/c.rs", "file:///tmp/a%20b/c.rs"));
    try std.testing.expect(is_same_address("file:///a/%C3%b1.c", "file:///a/\u{f1}.c"));
    try std.testing.expect(!is_same_address("file:///a/b.c", "file:///a/b.cc"));
    try std.testing.expect(!is_same_address("file:///a/b%2", "file:///a/b2"));
}
