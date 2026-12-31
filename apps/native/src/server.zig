//! A language server and the open files that it knows. Each `Help` is about one file, and what the
//! server says goes to all of them: each one takes what is its own. The process is of the server of
//! Atomis, and here is only a socket where each message is one object of JSON.
const std = @import("std");
const c = @import("blinky");
const model_zig = @import("model.zig");
const net = @import("net.zig");
const Client = @import("client.zig").Client;
const Files = @import("files.zig").Files;
const Language = @import("language.zig").Language;
const Model = model_zig.Model;
const check = model_zig.check;
const sized = model_zig.sized;
const gpa = std.heap.c_allocator;

/// The server of Atomis stopped it because nobody used it.
const code_idle = 4000;

pub fn piece_of(text: []const u8) c.blk_piece {
    return .{ .text = text.ptr, .text_bytes = text.len };
}

pub fn text_of(piece: c.blk_piece) []const u8 {
    return if (piece.text_bytes == 0) "" else piece.text[0..piece.text_bytes];
}

/// The protocol has the size of each message before it, and a socket already has messages. This is
/// the part that takes the sizes away, and puts them back.
pub const Framing = struct {
    out: std.ArrayList(u8) = .empty,

    const sign = "Content-Length: ";
    const end_of_head = "\r\n\r\n";

    /// The next whole message of `out`, from a place on, and where the one after it starts.
    fn next(framing: *const Framing, at: usize) ?struct { []const u8, usize } {
        const rest = framing.out.items[at..];
        const head = std.mem.find(u8, rest, end_of_head) orelse return null;
        const number = std.mem.find(u8, rest[0..head], sign) orelse return null;
        const digits = std.mem.sliceTo(rest[number + sign.len .. head], '\r');
        const size = std.fmt.parseInt(usize, digits, 10) catch return null;
        const start = head + end_of_head.len;
        if (rest.len < start + size) return null;
        return .{ rest[start..][0..size], at + start + size };
    }

    fn take(framing: *Framing, count: usize) void {
        std.mem.copyForwards(u8, framing.out.items[0 .. framing.out.items.len - count], framing.out.items[count..]);
        framing.out.items.len -= count;
    }

    test Framing {
        var framing: Framing = .{};
        defer framing.out.deinit(std.testing.allocator);
        try framing.out.appendSlice(std.testing.allocator, "Content-Length: 2\r\n\r\n{}Content-Length: 4\r\nOther: 1\r\n\r\n[1");
        const first = framing.next(0).?;
        try std.testing.expectEqualStrings("{}", first[0]);
        try std.testing.expectEqual(null, framing.next(first[1]));
        framing.take(first[1]);
        try framing.out.appendSlice(std.testing.allocator, "2]");
        try std.testing.expectEqualStrings("[12]", framing.next(0).?[0]);
    }
};

pub const Link = struct {
    lsp: ?*c.blk_lsp = null,
    socket: ?*net.Socket = null,
    is_ready: bool = false,
};

pub const Server = struct {
    link: Link = .{},
    language: Language,
    folder: []u8,
    framing: Framing = .{},
    is_lost: bool = false,
    /// It was stopped for being idle, and the next edit starts another one.
    is_paused: bool = false,
    /// What `client.say_status` says of it once.
    news: enum { none, ready, lost, paused, restarted } = .none,
    /// The letters that open the proposals of this server, once it is ready.
    letters: std.ArrayList(u8) = .empty,
    /// What it wants somebody to read, for the line of the state.
    said: std.ArrayList(u8) = .empty,
    /// The ones that open the arguments of a function, and the ones that only ask again.
    signature_letters: std.ArrayList(u8) = .empty,
    signature_again: std.ArrayList(u8) = .empty,
    models: std.ArrayList(*Model) = .empty,

    /// Of the session that is open. Null if it cannot be.
    pub fn start(client: *Client, language: Language) ?*Server {
        const session = if (client.session) |*one| one else return null;
        const main = session.made.value.documentUri;
        const folder = main[0 .. std.mem.findScalarLast(u8, main, '/') orelse return null];
        const server = gpa.create(Server) catch return null;
        server.* = .{ .language = language, .folder = gpa.dupe(u8, folder) catch &.{} };
        const path = std.fmt.allocPrint(gpa, "/ws/lsp?sessionId={s}&token={s}&lang={t}", .{
            session.id(), session.made.value.authToken, language,
        }) catch return server.give_up();
        defer gpa.free(path);
        if (!server.open_client()) return server.give_up();
        server.link.socket = net.Socket.open(&client.inbox, client.next_socket(), client.port, path) catch return server.give_up();
        return server;
    }

    fn give_up(server: *Server) ?*Server {
        server.stop();
        return null;
    }

    /// The part of Blinky, which is another one each time that the server starts again.
    pub fn open_client(server: *Server) bool {
        var options = sized(c.blk_lsp_options);
        options.allocator = model_zig.allocator;
        if (c.blk_lsp_create(&options, &server.link.lsp) != c.BLK_OK) return false;
        var start_of = sized(c.blk_lsp_start);
        start_of.name = piece_of("Atomis");
        start_of.version = piece_of("0.1.0");
        start_of.folder = piece_of(server.folder);
        start_of.folder_name = piece_of("Atomis session");
        return c.blk_lsp_start_server(server.link.lsp, &start_of) == c.BLK_OK;
    }

    /// After every file of it is closed.
    pub fn stop(server: *Server) void {
        std.debug.assert(server.models.items.len == 0);
        if (server.link.socket) |socket| socket.close();
        if (server.link.lsp) |lsp| c.blk_lsp_destroy(lsp);
        server.framing.out.deinit(gpa);
        server.letters.deinit(gpa);
        server.said.deinit(gpa);
        server.signature_letters.deinit(gpa);
        server.signature_again.deinit(gpa);
        server.models.deinit(gpa);
        gpa.free(server.folder);
        gpa.destroy(server);
    }

    /// The address is the one that the session has for the file. False if the server does not take it.
    pub fn attach(server: *Server, model: *Model, address: []const u8, name: []const u8) bool {
        if (server.is_lost) return false;
        std.debug.assert(model.help.server == null);
        server.models.append(gpa, model) catch return false;
        if (!server.open_document(model, address, name)) {
            _ = server.models.pop();
            return false;
        }
        model.help.server = server;
        model.help.letters_set(server);
        server.again();
        return true;
    }

    fn open_document(server: *Server, model: *Model, address: []const u8, name: []const u8) bool {
        const result = c.blk_lsp_document_open(server.link.lsp, model.document, piece_of(address), piece_of(name), &model.help.document);
        if (result != c.BLK_OK) model.help.document = 0;
        model.help.version = model.document_info().version;
        return result == c.BLK_OK;
    }

    pub fn detach(server: *Server, model: *Model) void {
        const at = std.mem.findScalar(*Model, server.models.items, model) orelse return;
        _ = server.models.orderedRemove(at);
        if (model.help.document != 0) c.blk_lsp_document_close(server.link.lsp, model.help.document);
        model.help.document = 0;
        model.help.server = null;
        server.again();
    }

    pub fn is_of(server: *const Server, socket_id: u32) bool {
        const socket = server.link.socket orelse return false;
        return socket.id == socket_id;
    }

    /// Something of its socket. The files may be edited, or others opened.
    pub fn hear(server: *Server, files: *Files, news: *const net.News) void {
        switch (news.kind) {
            .opened => {},
            .message => {
                // The process ended and there is another one, which knows nothing yet.
                if (std.mem.find(u8, news.bytes[0..@min(news.bytes.len, 256)], "\"atomis/lspRestarted\"") != null) {
                    server.start_again(files);
                    // The first thing that the new one has to hear.
                    return server.again();
                }
                // It ended again and there is no other one, but the socket stays.
                const is_over = std.mem.find(u8, news.bytes[0..@min(news.bytes.len, 256)], "Language server stopped twice") != null;
                defer if (is_over) {
                    server.news = .lost;
                    server.is_lost = true;
                    server.link.is_ready = false;
                };
                var room: [64]u8 = undefined;
                const head = std.fmt.bufPrint(&room, "Content-Length: {d}\r\n\r\n", .{news.bytes.len}) catch unreachable;
                server.read(files, head);
                server.read(files, news.bytes);
                for (server.models.items) |model| model.help.ask_all(model);
            },
            .closed => {
                server.is_paused = news.code == code_idle;
                server.news = if (server.is_paused) .paused else .lost;
                c.blk_lsp_lose(server.link.lsp);
                server.read(files, "");
                server.is_lost = true;
                server.link.is_ready = false;
            },
            else => {},
        }
        server.again();
    }

    fn start_again(server: *Server, files: *Files) void {
        server.news = .restarted;
        files.work.forget_server(server);
        for (server.models.items) |model| {
            if (model.help.document != 0) c.blk_lsp_document_close(server.link.lsp, model.help.document);
            model.help.document = 0;
            model.help.forget_answers();
        }
        c.blk_lsp_destroy(server.link.lsp);
        server.link.lsp = null;
        server.link.is_ready = false;
        server.framing.out.clearRetainingCapacity();
        if (!server.open_client()) {
            server.is_lost = true;
            return;
        }
        for (files.list.items) |one| {
            if (one.model.help.server != server) continue;
            _ = server.open_document(&one.model, one.address, one.id());
        }
    }

    pub fn read(server: *Server, files: *Files, whole: []const u8) void {
        var rest = whole;
        while (true) {
            var taken: u64 = 0;
            var event = sized(c.blk_lsp_event);
            if (c.blk_lsp_read(server.link.lsp, rest.ptr, rest.len, &taken, &event) != c.BLK_OK) return;
            rest = rest[taken..];
            if (event.kind == c.BLK_LSP_MORE) return;
            server.take(files, &event);
            // The last thing that it says, as many times as it is asked.
            if (event.kind == c.BLK_LSP_LOST or event.kind == c.BLK_LSP_STOPPED) return;
        }
    }

    fn take(server: *Server, files: *Files, event: *const c.blk_lsp_event) void {
        // The hints of a server that was still reading the code are few, or none.
        if (event.kind != c.BLK_LSP_ANSWERED and server.has_other_hints(event)) {
            for (server.models.items) |model| model.help.hints.version = null;
        }
        switch (event.kind) {
            c.BLK_LSP_READY => {
                server.link.is_ready = true;
                server.news = .ready;
                server.read_letters(event.value) catch {};
            },
            c.BLK_LSP_TOLD => if (event.method == c.BLK_LSP_WINDOW_SHOW_MESSAGE) {
                var message = sized(c.blk_lsp_value);
                const lsp = server.link.lsp;
                if (c.blk_lsp_value_get(lsp, c.blk_lsp_value_of(lsp, event.value, "message"), &message) != c.BLK_OK) return;
                server.said.clearRetainingCapacity();
                server.said.appendSlice(gpa, text_of(message.text)) catch {};
                return;
            },
            c.BLK_LSP_ASKED => if (event.method != c.BLK_LSP_WORKSPACE_APPLY_EDIT) return server.answer(event),
            else => {},
        }
        // Without memory for an answer, it is as if nobody had asked.
        for (server.models.items) |model| model.help.hear(model, event) catch {};
        files.work.hear(files, server, event);
    }

    /// It says so, or it ended some work. Not every server says it.
    fn has_other_hints(server: *const Server, event: *const c.blk_lsp_event) bool {
        if (event.method == c.BLK_LSP_WORKSPACE_INLAY_HINT_REFRESH) return true;
        if (event.method != c.BLK_LSP_PROGRESS) return false;
        const lsp = server.link.lsp;
        var kind = sized(c.blk_lsp_value);
        const value = c.blk_lsp_value_of(lsp, c.blk_lsp_value_of(lsp, event.value, "value"), "kind");
        return c.blk_lsp_value_get(lsp, value, &kind) == c.BLK_OK and std.mem.eql(u8, text_of(kind.text), "end");
    }

    /// What a server may ask any app: its settings, which this one does not have, and little more.
    fn answer(server: *Server, event: *const c.blk_lsp_event) void {
        var room: [1024]u8 = undefined;
        var out: std.Io.Writer = .fixed(&room);
        if (event.method == c.BLK_LSP_WORKSPACE_CONFIGURATION) {
            var items = sized(c.blk_lsp_value);
            _ = c.blk_lsp_value_get(server.link.lsp, c.blk_lsp_value_of(server.link.lsp, event.value, "items"), &items);
            out.writeByte('[') catch unreachable;
            for (0..@min(items.count, 200)) |index| out.writeAll(if (index == 0) "null" else ",null") catch unreachable;
            out.writeByte(']') catch unreachable;
        } else out.writeAll("null") catch unreachable;
        _ = c.blk_lsp_reply(server.link.lsp, event.request, 0, piece_of(out.buffered()));
    }

    /// After anything that is said to the server, or read from it: sends what waits.
    pub fn again(server: *Server) void {
        const socket = server.link.socket orelse return;
        if (server.is_lost) return;
        while (true) {
            var count: u32 = 0;
            const bytes = c.blk_lsp_pending(server.link.lsp, &count);
            if (count == 0) break;
            server.framing.out.appendSlice(gpa, bytes[0..count]) catch return;
            if (c.blk_lsp_sent(server.link.lsp, count) != c.BLK_OK) return;
        }
        var at: usize = 0;
        while (server.framing.next(at)) |found| {
            socket.say(found[0]) catch return;
            at = found[1];
        }
        server.framing.take(at);
    }

    fn read_letters(server: *Server, value: u32) !void {
        const lsp = server.link.lsp;
        const offers = c.blk_lsp_value_of(lsp, value, "capabilities");
        const proposals = c.blk_lsp_value_of(lsp, offers, "completionProvider");
        const signatures = c.blk_lsp_value_of(lsp, offers, "signatureHelpProvider");
        try server.read_list(proposals, "triggerCharacters", &server.letters);
        try server.read_list(signatures, "triggerCharacters", &server.signature_letters);
        try server.read_list(signatures, "retriggerCharacters", &server.signature_again);
        for (server.models.items) |model| model.help.letters_set(server);
    }

    /// The letters of a list, one after another.
    fn read_list(server: *Server, offer: u32, key: [*:0]const u8, letters: *std.ArrayList(u8)) !void {
        const lsp = server.link.lsp;
        letters.clearRetainingCapacity();
        var list = sized(c.blk_lsp_value);
        if (c.blk_lsp_value_get(lsp, c.blk_lsp_value_of(lsp, offer, key), &list) != c.BLK_OK) return;
        if (list.kind != c.BLK_LSP_KIND_LIST) return;
        var next = list.first;
        for (0..list.count) |_| {
            var letter = sized(c.blk_lsp_value);
            try check(c.blk_lsp_value_get(lsp, next, &letter));
            try letters.appendSlice(gpa, text_of(letter.text));
            next = letter.next;
        }
    }
};

test {
    _ = Framing;
}

test "a server that is lost says it once, and the window goes on" {
    const gpa_test = std.testing.allocator;
    var names = try std.testing.environ.createMap(gpa_test);
    defer names.deinit();
    const client: *Client = try .create(gpa_test, std.testing.io, &names, .{ .server = .{ .path = "none" } });
    defer client.destroy();
    var files: Files = try .init(gpa_test, client);
    defer files.deinit();
    var server: Server = .{ .language = .rust, .folder = &.{} };
    try std.testing.expect(server.open_client());
    defer c.blk_lsp_destroy(server.link.lsp);
    defer server.framing.out.deinit(gpa_test);
    c.blk_lsp_lose(server.link.lsp);
    server.read(&files, "");
}

test "what a server wants somebody to read" {
    const gpa_test = std.testing.allocator;
    var names = try std.testing.environ.createMap(gpa_test);
    defer names.deinit();
    const client: *Client = try .create(gpa_test, std.testing.io, &names, .{ .server = .{ .path = "none" } });
    defer client.destroy();
    var files: Files = try .init(gpa_test, client);
    defer files.deinit();
    var server: Server = .{ .language = .rust, .folder = &.{} };
    try std.testing.expect(server.open_client());
    defer c.blk_lsp_destroy(server.link.lsp);
    defer server.framing.out.deinit(gpa_test);
    defer server.said.deinit(gpa);
    const body =
        \\{"jsonrpc":"2.0","method":"window/showMessage","params":{"type":1,"message":"No toolchain"}}
    ;
    var room: [200]u8 = undefined;
    server.read(&files, try std.fmt.bufPrint(&room, "Content-Length: {d}\r\n\r\n{s}", .{ body.len, body }));
    try std.testing.expectEqualStrings("No toolchain", server.said.items);
}
