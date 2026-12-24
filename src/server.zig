//! A language server and the open files that it knows. Each `Help` is about one file, and what the
//! server says goes to all of them: each one takes what is its own.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const model_zig = @import("model.zig");
const Files = @import("files.zig").Files;
const Model = model_zig.Model;
const Wake = @import("wake.zig").Wake;
const check = model_zig.check;
const sized = model_zig.sized;
const gpa = std.heap.c_allocator;

pub fn piece_of(text: []const u8) c.blk_piece {
    return .{ .text = text.ptr, .text_bytes = text.len };
}

pub fn text_of(piece: c.blk_piece) []const u8 {
    return if (piece.text_bytes == 0) "" else piece.text[0..piece.text_bytes];
}

pub const Server = struct {
    link: c.server,
    wake: Wake = .{},
    command: [:0]const u8,
    is_lost: bool = false,
    /// The letters that open the proposals of this server, once it is ready.
    letters: std.ArrayList(u8) = .empty,
    /// The ones that open the arguments of a function, and the ones that only ask again.
    signature_letters: std.ArrayList(u8) = .empty,
    signature_again: std.ArrayList(u8) = .empty,
    models: std.ArrayList(*Model) = .empty,

    /// Both paths live longer. The thread says through `end` that there is something to read, and
    /// without it somebody calls `listen` from time to time. Null if it cannot run.
    pub fn start(command: [:0]const u8, folder: [:0]const u8, end: ?gpuzi.ChannelEnd) ?*Server {
        const server = gpa.create(Server) catch return null;
        server.* = .{ .link = std.mem.zeroes(c.server), .command = command };
        server.link.in = -1;
        server.link.out = -1;
        if (!c.server_start(&server.link, &model_zig.allocator, command, folder)) {
            gpa.destroy(server);
            return null;
        }
        server.link.edits_files = true;
        if (end) |some| server.wake.start(&server.link, some) catch {
            server.stop();
            return null;
        };
        return server;
    }

    /// After every file of it is closed.
    pub fn stop(server: *Server) void {
        std.debug.assert(server.models.items.len == 0);
        // The thread looks at files that the end of the server closes.
        server.wake.stop();
        c.server_end(&server.link);
        server.letters.deinit(gpa);
        server.signature_letters.deinit(gpa);
        server.signature_again.deinit(gpa);
        server.models.deinit(gpa);
        gpa.destroy(server);
    }

    /// The path is a whole one. False if the server does not take the file.
    pub fn attach(server: *Server, model: *Model, path: [:0]const u8, language: []const u8) bool {
        if (server.is_lost) return false;
        std.debug.assert(model.help.server == null);
        var room: [3 * std.Io.Dir.max_path_bytes]u8 = undefined;
        if (!c.server_address(path, &room, room.len)) return false;
        const address = std.mem.sliceTo(&room, 0);
        server.models.append(gpa, model) catch return false;
        const result = c.blk_lsp_document_open(
            server.link.lsp,
            model.document,
            piece_of(address),
            piece_of(language),
            &model.help.document,
        );
        if (result != c.BLK_OK) {
            _ = server.models.pop();
            model.help.document = 0;
            return false;
        }
        model.help.version = model.document_info().version;
        model.help.server = server;
        model.help.letters_set(server);
        server.again();
        return true;
    }

    pub fn detach(server: *Server, model: *Model) void {
        const at = std.mem.findScalar(*Model, server.models.items, model) orelse return;
        _ = server.models.orderedRemove(at);
        if (model.help.document != 0) c.blk_lsp_document_close(server.link.lsp, model.help.document);
        model.help.document = 0;
        model.help.server = null;
        server.again();
    }

    /// Everything that it said up to now, without waiting. True if something is new.
    pub fn listen(server: *Server, files: *Files) bool {
        var event: c.blk_lsp_event = undefined;
        var is_new = false;
        while (c.server_next(&server.link, &event)) {
            is_new = true;
            switch (event.kind) {
                c.BLK_LSP_READY => server.read_letters(event.value) catch {},
                c.BLK_LSP_LOST => server.is_lost = true,
                else => {},
            }
            // Without memory for an answer, it is as if nobody had asked.
            for (server.models.items) |model| model.help.hear(model, &event) catch {};
            files.work.hear(files, server, &event);
        }
        if (is_new) for (server.models.items) |model| model.help.ask_all(model);
        server.again();
        return is_new;
    }

    /// After anything that is said to the server, or read from it.
    pub fn again(server: *Server) void {
        server.wake.again(&server.link);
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
