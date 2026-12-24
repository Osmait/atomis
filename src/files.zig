//! The open files, the project that they are of, and the servers that help with them.
const std = @import("std");
const gpuzi = @import("gpuzi");
const c = @import("blinky");
const file = @import("file.zig");
const model_zig = @import("model.zig");
const project = @import("project.zig");
const Model = model_zig.Model;
const Server = @import("server.zig").Server;
const Vim = @import("vim.zig").Vim;
const Work = @import("work.zig").Work;
const Io = std.Io;
const Dir = std.Io.Dir;

pub const servers_max = 4;
/// Places to go back to.
const trail_max = 64;

pub const File = struct {
    /// For people: from the folder of the project if it is in it.
    name: []const u8,
    /// The whole one.
    path: [:0]u8,
    model: Model = .{},
    /// The content of the document that is in the file.
    saved_content: u32 = 0,
    /// Of the file when it was read or written. Null if it is not there.
    stamp: ?Stamp = null,
    /// Somebody else wrote the file while this one had changes, and it was said.
    is_warned: bool = false,
    /// The file has bytes that are not UTF-8, which the text does not have, and nobody said it yet.
    is_replaced: bool = false,
    /// What was not saved the last time. If it was refused, it goes on waiting.
    restored: enum { no, yes, refused } = .no,
    /// Somebody closes the window without its changes.
    is_thrown: bool = false,

    pub fn is_changed(self: *const File) bool {
        return self.model.document_info().content != self.saved_content;
    }
};

const Stamp = struct { time: i96, size: u64 };

const Step = struct { path: [:0]const u8, place: u64 };

pub const Files = struct {
    gpa: std.mem.Allocator,
    io: Io,
    /// Of the project of the first file.
    folder: [:0]u8,
    list: std.ArrayList(*File) = .empty,
    at: usize = 0,
    languages: ?*c.blk_languages = null,
    servers: [servers_max]?*Server = @splat(null),
    /// What the thread of each server wakes the window with. Null in a test.
    ends: [servers_max]?gpuzi.ChannelEnd = @splat(null),
    has_servers: bool = true,
    /// What a server was asked to do.
    work: Work = .{},
    /// Instead of the server of each language, for a test.
    command: ?[:0]const u8 = null,
    /// How many files were opened up to now.
    opened: u32 = 0,
    trail: std.ArrayList(Step) = .empty,
    /// The names of `trail`, which live longer than their files.
    names: std.heap.ArenaAllocator,
    /// The folder for what is not saved when the window closes, which nobody can stop. Null for none.
    kept: ?[]const u8 = null,
    /// The keys of Vim, for all the files. Null for the usual ones.
    vim: ?Vim = null,
    /// What a person sets for Vim, a line for each `:`.
    vim_settings: []const u8 = "",

    pub fn init(gpa: std.mem.Allocator, io: Io, path: []const u8) !Files {
        var room: [Dir.max_path_bytes]u8 = undefined;
        const real = try whole(io, path, &room);
        return .{
            .gpa = gpa,
            .io = io,
            .folder = try gpa.dupeSentinel(u8, project.folder_of(io, real), 0),
            .names = .init(gpa),
        };
    }

    pub fn deinit(files: *Files) void {
        while (files.list.items.len > 0) files.remove(files.list.items.len - 1);
        if (files.vim) |*vim| vim.stop();
        files.work.deinit();
        for (files.servers) |server| if (server) |some| some.stop();
        for (files.ends) |end| if (end) |some| some.close();
        if (files.languages) |languages| c.blk_languages_destroy(languages);
        files.list.deinit(files.gpa);
        files.trail.deinit(files.gpa);
        files.names.deinit();
        files.gpa.free(files.folder);
        files.* = undefined;
    }

    pub fn current(files: *const Files) *File {
        return files.list.items[files.at];
    }

    /// The whole path of a file, also if it is not there yet.
    fn whole(io: Io, path: []const u8, room: *[Dir.max_path_bytes]u8) ![]const u8 {
        if (Dir.cwd().realPathFile(io, path, room)) |size| return room[0..size] else |failure| {
            if (failure != error.FileNotFound) return failure;
        }
        if (std.fs.path.isAbsolute(path)) return path;
        var here: [Dir.max_path_bytes]u8 = undefined;
        const size = try Dir.cwd().realPathFile(io, ".", &here);
        return std.fmt.bufPrint(room, "{s}/{s}", .{ here[0..size], path }) catch error.NameTooLong;
    }

    /// Opens a file, or goes to it if it is open. The name of a new one is of the folder where the
    /// program runs.
    pub fn open(files: *Files, path: []const u8) !void {
        var room: [Dir.max_path_bytes]u8 = undefined;
        const real = try whole(files.io, path, &room);
        for (files.list.items, 0..) |one, index| {
            if (!std.mem.eql(u8, one.path, real)) continue;
            files.at = index;
            return;
        }
        const stamp = files.stamp_of(real);
        const text = try file.read(files.io, files.gpa, real);
        defer files.gpa.free(text);
        try files.add(real, text);
        files.current().stamp = stamp;
        files.current().is_replaced = !std.unicode.utf8ValidateSlice(text);
        files.restore(files.current());
        files.help(files.current());
    }

    /// For people: from the folder of the project if the file is in it.
    pub fn name_of(files: *const Files, path: []const u8) []const u8 {
        const start = files.folder.len;
        const is_inside = std.mem.startsWith(u8, path, files.folder) and
            path.len > start + 1 and path[start] == '/';
        return if (is_inside) path[start + 1 ..] else path;
    }

    /// A file with a text that nobody read. It becomes the current one.
    pub fn add(files: *Files, path: []const u8, text: []const u8) !void {
        if (files.languages == null) files.languages = try model_zig.create_languages();
        try files.list.ensureUnusedCapacity(files.gpa, 1);
        const one = try files.gpa.create(File);
        errdefer files.gpa.destroy(one);
        const real = try files.gpa.dupeSentinel(u8, path, 0);
        errdefer files.gpa.free(real);
        one.* = .{ .name = files.name_of(real), .path = real };
        errdefer one.model.close();
        one.model.languages = files.languages;
        one.model.number = files.opened;
        files.opened += 1;
        try one.model.open(path, text);
        // Before any command: rows that are counted for another size would be the guess for this one.
        if (files.list.items.len > 0) one.model.resize_as(&files.current().model);
        one.saved_content = one.model.document_info().content;
        files.at = files.list.items.len;
        files.list.appendAssumeCapacity(one);
    }

    /// Without asking if it has changes. The window always has one file, so it never closes the
    /// last one.
    pub fn remove(files: *Files, index: usize) void {
        const one = files.list.orderedRemove(index);
        if (files.work.model == &one.model) files.work.cancel();
        if (files.at > index or files.at == files.list.items.len) files.at -|= 1;
        if (files.vim) |*vim| vim.forget(&one.model);
        one.model.close();
        files.gpa.free(one.path);
        files.gpa.destroy(one);
    }

    pub fn step(files: *Files, is_next: bool) void {
        const count = files.list.items.len;
        files.at = (files.at + if (is_next) 1 else count - 1) % count;
    }

    // Vim -----------------------------------------------------------------------------------------

    /// The keys of Vim, or the usual ones again. The first line of the settings that is wrong.
    pub fn flip_vim(files: *Files) !?u32 {
        if (files.vim) |*vim| {
            for (files.list.items) |one| vim.forget(&one.model);
            vim.stop();
            files.vim = null;
            return null;
        }
        files.vim = try .start();
        return files.vim.?.read_settings(&files.current().model, files.vim_settings);
    }

    // Disk ----------------------------------------------------------------------------------------

    pub fn stamp_of(files: *const Files, path: []const u8) ?Stamp {
        const found = Dir.cwd().statFile(files.io, path, .{}) catch return null;
        return .{ .time = found.mtime.nanoseconds, .size = found.size };
    }

    /// `error.Changed` if somebody else wrote the file, and `error.NotUtf8` if what it had would be
    /// lost. A second one writes over it.
    pub fn save(files: *Files) !void {
        const one = files.current();
        if (!one.is_warned and !std.meta.eql(files.stamp_of(one.path), one.stamp)) {
            one.is_warned = true;
            return error.Changed;
        }
        if (one.is_replaced) {
            one.is_replaced = false;
            return error.NotUtf8;
        }
        const info = one.model.document_info();
        try file.write(files.io, one.path, c.blk_document_text(one.model.document), &info);
        one.saved_content = info.content;
        one.stamp = files.stamp_of(one.path);
        one.is_warned = false;
        files.forget(one);
        one.model.help.saved();
    }

    /// How many were written. The first one that cannot be is left as the current one.
    pub fn save_all(files: *Files) !u32 {
        const seen = files.at;
        var count: u32 = 0;
        for (files.list.items, 0..) |one, index| {
            if (!one.is_changed()) continue;
            files.at = index;
            try files.save();
            count += 1;
        }
        files.at = seen;
        return count;
    }

    // What was not saved --------------------------------------------------------------------------

    /// Its name says nothing of the file, and is the same each time.
    fn kept_path(files: *const Files, one: *const File, room: *[Dir.max_path_bytes]u8) ?[]const u8 {
        const folder = files.kept orelse return null;
        var hash: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(one.path, &hash, .{});
        return std.fmt.bufPrint(room, "{s}/{x}", .{ folder, hash[0..16] }) catch null;
    }

    /// For when the window closes: how many files have changes that will be there the next time.
    pub fn keep_unsaved(files: *Files) u32 {
        var count: u32 = 0;
        for (files.list.items) |one| {
            if (!one.is_changed() or one.is_thrown) {
                files.forget(one);
                continue;
            }
            if (files.keep(one)) {
                count += 1;
            } else |failure| {
                std.debug.print("The changes of {s} are lost: {t}\n", .{ one.path, failure });
            }
        }
        return count;
    }

    fn keep(files: *Files, one: *const File) !void {
        var room: [Dir.max_path_bytes]u8 = undefined;
        const path = files.kept_path(one, &room) orelse return error.NoFolder;
        // Only for this person: the text may be of a file that nobody else reads.
        _ = try Dir.cwd().createDirPathStatus(files.io, files.kept.?, .fromMode(0o700));
        var info = one.model.document_info();
        info.newline = c.BLK_NEWLINE_LF;
        info.has_mark = 0;
        try file.write(files.io, path, c.blk_document_text(one.model.document), &info);
    }

    /// Puts it over what the file has, as one step of undo.
    fn restore(files: *Files, one: *File) void {
        var room: [Dir.max_path_bytes]u8 = undefined;
        const path = files.kept_path(one, &room) orelse return;
        const stamp = files.stamp_of(path) orelse return;
        const text = file.read(files.io, files.gpa, path) catch {
            one.restored = .refused;
            return;
        };
        defer files.gpa.free(text);
        one.restored = if (one.model.replace_text(text)) .yes else .refused;
        // Somebody wrote the file after it, and saving has to say so.
        if (one.stamp) |of_file| if (of_file.time > stamp.time) {
            one.stamp = null;
        };
    }

    /// Its changes were saved, or thrown away.
    pub fn forget(files: *const Files, one: *const File) void {
        if (one.restored == .refused) return;
        var room: [Dir.max_path_bytes]u8 = undefined;
        const path = files.kept_path(one, &room) orelse return;
        Dir.cwd().deleteFile(files.io, path) catch |failure| switch (failure) {
            error.FileNotFound => {},
            else => std.debug.print("Cannot delete {s}: {t}\n", .{ path, failure }),
        };
    }

    pub const News = enum { nothing, read, conflict };

    /// Whether somebody else wrote the current file. Without changes here it is read again, as one
    /// step of undo.
    pub fn look(files: *Files) News {
        const one = files.current();
        const stamp = files.stamp_of(one.path) orelse return .nothing;
        if (std.meta.eql(@as(?Stamp, stamp), one.stamp)) return .nothing;
        if (one.is_changed()) {
            defer one.is_warned = true;
            return if (one.is_warned) .nothing else .conflict;
        }
        const text = file.read(files.io, files.gpa, one.path) catch return .nothing;
        defer files.gpa.free(text);
        if (!one.model.replace_text(text)) return .conflict;
        one.stamp = stamp;
        one.saved_content = one.model.document_info().content;
        return .read;
    }

    // Servers -------------------------------------------------------------------------------------

    /// Gives a file to its server, which starts with the first file of its language. Without one
    /// the editor does the rest.
    fn help(files: *Files, one: *File) void {
        if (!files.has_servers) return;
        var kind = project.server_of(one.path) orelse return;
        if (files.command) |command| kind.command = command;
        for (&files.servers, &files.ends) |*slot, *end| {
            if (slot.*) |server| {
                if (!std.mem.eql(u8, server.command, kind.command)) continue;
                _ = server.attach(&one.model, one.path, kind.language);
                return;
            }
            const taken = end.*;
            const near = project.folder_with(files.io, one.path, kind.signs) orelse files.folder;
            var room: [Io.Dir.max_path_bytes]u8 = undefined;
            const folder = std.fmt.bufPrintSentinel(&room, "{s}", .{near}, 0) catch return;
            slot.* = Server.start(kind.command, folder, taken) orelse {
                std.log.warn("no language server: {s}", .{kind.command});
                return;
            };
            // Its thread closes it.
            end.* = null;
            _ = slot.*.?.attach(&one.model, one.path, kind.language);
            return;
        }
    }

    /// Reads what every server says.
    pub fn listen(files: *Files) void {
        for (files.servers) |server| if (server) |some| {
            _ = some.listen(files);
        };
    }

    // Places --------------------------------------------------------------------------------------

    /// Before going far away: the place where the cursor is.
    pub fn leave_mark(files: *Files) void {
        const one = files.current();
        const step_now: Step = .{
            .path = files.names.allocator().dupeSentinel(u8, one.path, 0) catch return,
            .place = one.model.selected()[0].cursor,
        };
        if (files.trail.items.len == trail_max) _ = files.trail.orderedRemove(0);
        files.trail.append(files.gpa, step_now) catch {};
    }

    /// False if there is nowhere to go back.
    pub fn go_back(files: *Files) bool {
        while (files.trail.pop()) |mark| {
            files.open(mark.path) catch continue;
            files.go_to(mark.place);
            return true;
        }
        return false;
    }

    pub fn go_to(files: *Files, place: u64) void {
        const model = &files.current().model;
        const end = c.blk_text_end(c.blk_document_text(model.document)).byte;
        _ = model.run(c.BLK_DO_MOVE_TO, .{ .place = @min(place, end) });
    }

    pub fn go_to_position(files: *Files, line: u64, column: u64, encoding: u32) void {
        const model = &files.current().model;
        var place: u64 = 0;
        const position: c.blk_position = .{ .line = line, .column = column };
        const text = c.blk_document_text(model.document);
        _ = c.blk_text_position_find(text, position, encoding, &place);
        files.go_to(place);
    }

    /// Where a server says that a name is, if it is in another file.
    pub fn follow_elsewhere(files: *Files) !bool {
        const asked = &files.current().model.help;
        const place = asked.elsewhere orelse return false;
        asked.elsewhere = null;
        defer asked.free_place(place);
        var room: [Dir.max_path_bytes]u8 = undefined;
        const path = project.path_of(place.address, &room) orelse return error.NotAFile;
        files.leave_mark();
        try files.open(path);
        files.go_to_position(place.line, place.unit, place.encoding);
        return true;
    }
};
