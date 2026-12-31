//! The files of a session as this window has them, and what the server did not confirm of them yet. The
//! text on the screen is the good one: when the connection comes back, it goes again with new versions.
const std = @import("std");
const wire = @import("wire.zig");
const run_zig = @import("run.zig");
const Allocator = std.mem.Allocator;

pub const source_max = 1 << 20;

pub const File = struct {
    path: []u8,
    /// What a language server calls it.
    uri: []u8,
    source: []u8,
    moves: run_zig.Moves = .{},
    /// How many times something other than the editor changed the text.
    outside: u32 = 0,
    /// The server does not have this text: it was refused, or it is too large.
    is_kept_back: bool = false,
    /// The window has a newer text, which is on its way here.
    is_ahead: bool = false,
    /// The revision that its text comes from, when another device changed the file later.
    base: ?u64 = null,
    /// The version of the session when `base` was set. The ones after it say it.
    base_version: u64 = 0,
    /// The text that the server has, when the file has work of here that it does not take.
    theirs: ?[]u8 = null,

    fn deinit(file: *File, gpa: Allocator) void {
        file.forget_theirs(gpa);
        gpa.free(file.path);
        gpa.free(file.uri);
        gpa.free(file.source);
        file.moves.deinit(gpa);
    }

    fn forget_theirs(file: *File, gpa: Allocator) void {
        if (file.theirs) |text| gpa.free(text);
        file.theirs = null;
    }

    fn keep_theirs(file: *File, gpa: Allocator, text: []const u8) !void {
        const own = try gpa.dupe(u8, text);
        file.forget_theirs(gpa);
        file.theirs = own;
    }
};

const Pending = struct {
    version: u64,
    kind: enum { edit, create, rename, delete, reset },
    path: []u8,
    /// The new name of a rename.
    other: []u8 = &.{},

    fn deinit(one: *const Pending, gpa: Allocator) void {
        gpa.free(one.path);
        gpa.free(one.other);
    }
};

pub const Session = struct {
    gpa: Allocator,
    made: wire.Parsed(wire.Session),
    entry: []const u8,
    files: std.ArrayList(File) = .empty,
    version: u64 = 1,
    /// Of the workspace, if others can have it open.
    revision: ?u64 = null,
    pending: std.ArrayList(Pending) = .empty,
    /// A file that another device changed at the same time.
    conflict: ?[]u8 = null,
    peers: u32 = 1,
    /// Messages for the server, in their order.
    out: std.ArrayList([]u8) = .empty,
    /// The files are others, or in another order.
    lists: u32 = 0,
    /// What is done now can go to the server.
    is_online: bool = false,

    /// Takes what the server answered. The entry is the file that it names.
    pub fn init(gpa: Allocator, made: wire.Parsed(wire.Session)) !Session {
        var session: Session = .{ .gpa = gpa, .made = made, .entry = "" };
        errdefer {
            // `made` is of the caller until this returns.
            for (session.files.items) |*file| file.deinit(gpa);
            session.files.deinit(gpa);
        }
        for (made.value.files) |file| try session.add_file(file.path, file.uri, file.source);
        for (made.value.files) |file| {
            if (std.mem.eql(u8, file.uri, made.value.documentUri)) session.entry = file.path;
        }
        if (session.entry.len == 0 and made.value.files.len > 0) session.entry = made.value.files[0].path;
        return session;
    }

    pub fn deinit(session: *Session) void {
        const gpa = session.gpa;
        for (session.files.items) |*file| file.deinit(gpa);
        session.files.deinit(gpa);
        for (session.pending.items) |*one| one.deinit(gpa);
        session.pending.deinit(gpa);
        for (session.out.items) |text| gpa.free(text);
        session.out.deinit(gpa);
        if (session.conflict) |path| gpa.free(path);
        session.made.deinit();
    }

    pub fn id(session: *const Session) []const u8 {
        return session.made.value.sessionId;
    }

    fn add_file(session: *Session, path: []const u8, uri: []const u8, source: []const u8) !void {
        const gpa = session.gpa;
        const own_path = try gpa.dupe(u8, path);
        errdefer gpa.free(own_path);
        const own_uri = if (uri.len > 0) try gpa.dupe(u8, uri) else try session.uri_of(path);
        errdefer gpa.free(own_uri);
        const own_source = try gpa.dupe(u8, source);
        errdefer gpa.free(own_source);
        try session.files.append(gpa, .{ .path = own_path, .uri = own_uri, .source = own_source });
        session.lists += 1;
    }

    /// The address beside the one of the entry.
    fn uri_of(session: *const Session, path: []const u8) ![]u8 {
        return std.mem.concat(session.gpa, u8, &.{ session.folder_address(), path });
    }

    /// Of the folder of the files, with its last sign.
    pub fn folder_address(session: *const Session) []const u8 {
        const main = session.made.value.documentUri;
        return main[0..main.len -| session.entry.len];
    }

    pub fn find(session: *const Session, path: []const u8) ?*File {
        for (session.files.items) |*file| if (std.mem.eql(u8, file.path, path)) return file;
        return null;
    }

    pub fn paths(session: *const Session, arena: Allocator) ![]const []const u8 {
        const list = try arena.alloc([]const u8, session.files.items.len);
        for (list, session.files.items) |*path, *file| path.* = file.path;
        return list;
    }

    /// The server did not say yet that it has the text of the file.
    pub fn is_dirty(session: *const Session, path: []const u8) bool {
        for (session.pending.items) |one| {
            if (one.kind != .delete and std.mem.eql(u8, one.path, path)) return true;
            if (one.kind == .rename and std.mem.eql(u8, one.other, path)) return true;
        }
        const file = session.find(path) orelse return false;
        return file.is_kept_back or file.is_ahead;
    }

    /// Something here would be lost if the session went away.
    pub fn has_work(session: *const Session) bool {
        if (session.pending.items.len > 0) return true;
        for (session.files.items) |file| if (file.is_kept_back or file.is_ahead) return true;
        return false;
    }

    fn say(session: *Session, message: anytype) !void {
        const text = try wire.write(session.gpa, message);
        errdefer session.gpa.free(text);
        try session.out.append(session.gpa, text);
    }

    fn wait_for(session: *Session, kind: @FieldType(Pending, "kind"), path: []const u8, other: []const u8) !void {
        const gpa = session.gpa;
        const own = try gpa.dupe(u8, path);
        errdefer gpa.free(own);
        const own_other = try gpa.dupe(u8, other);
        errdefer gpa.free(own_other);
        // One edit of a file is enough: its text is the last one anyway.
        if (kind == .edit) {
            var index = session.pending.items.len;
            while (index > 0) {
                index -= 1;
                const one = session.pending.items[index];
                if (one.kind != .edit) break;
                if (session.is_online or !std.mem.eql(u8, one.path, path)) continue;
                _ = session.pending.orderedRemove(index);
                one.deinit(gpa);
            }
        }
        try session.pending.append(gpa, .{ .version = session.version, .kind = kind, .path = own, .other = own_other });
    }

    // What somebody does here --------------------------------------------------------------------

    pub const Edit = enum { same, sent, too_large };

    pub fn edit(session: *Session, path: []const u8, source: []const u8) !Edit {
        const file = session.find(path) orelse return .same;
        file.is_ahead = false;
        if (std.mem.eql(u8, file.source, source)) return .same;
        const own = try session.gpa.dupe(u8, source);
        errdefer session.gpa.free(own);
        try file.moves.add(session.gpa, session.version + 1, file.source, source);
        session.gpa.free(file.source);
        file.source = own;
        if (source.len > source_max) {
            // It takes no version: the server would never hear of it.
            file.is_kept_back = true;
            return .too_large;
        }
        try session.send_text(file);
        return .sent;
    }

    fn send_text(session: *Session, file: *File) !void {
        session.version += 1;
        try session.wait_for(.edit, file.path, "");
        file.is_kept_back = false;
        if (!session.is_online) return;
        try session.say(.{
            .type = "document.update",
            .sessionId = session.id(),
            .version = session.version,
            .path = file.path,
            .source = file.source,
            .baseRevision = file.base orelse session.revision,
        });
    }

    pub fn create(session: *Session, path: []const u8, source: []const u8) !void {
        try session.add_file(path, "", source);
        session.version += 1;
        try session.wait_for(.create, path, "");
        if (session.is_online) try session.say(.{
            .type = "file.create",
            .sessionId = session.id(),
            .version = session.version,
            .path = path,
            .source = source,
            .baseRevision = session.revision,
        });
    }

    pub fn rename(session: *Session, path: []const u8, other: []const u8) !void {
        const file = session.find(path) orelse return;
        const gpa = session.gpa;
        const own = try gpa.dupe(u8, other);
        errdefer gpa.free(own);
        const uri = try session.uri_of(other);
        errdefer gpa.free(uri);
        session.version += 1;
        try session.wait_for(.rename, path, other);
        if (session.is_online) try session.say(.{
            .type = "file.rename",
            .sessionId = session.id(),
            .version = session.version,
            .path = path,
            .newPath = other,
            .baseRevision = session.revision,
        });
        try session.follow_edits(path, other);
        gpa.free(file.path);
        gpa.free(file.uri);
        file.path = own;
        file.uri = uri;
        session.lists += 1;
    }

    /// An edit that waits is of the text, which has another name now.
    fn follow_edits(session: *Session, path: []const u8, other: []const u8) !void {
        for (session.pending.items) |*one| {
            if (one.kind != .edit or !std.mem.eql(u8, one.path, path)) continue;
            const name = try session.gpa.dupe(u8, other);
            session.gpa.free(one.path);
            one.path = name;
        }
    }

    /// Whether there was any.
    fn drop_edits(session: *Session, path: []const u8) bool {
        var had_any = false;
        var index = session.pending.items.len;
        while (index > 0) {
            index -= 1;
            const one = session.pending.items[index];
            if (one.kind != .edit or !std.mem.eql(u8, one.path, path)) continue;
            _ = session.pending.orderedRemove(index);
            one.deinit(session.gpa);
            had_any = true;
        }
        return had_any;
    }

    pub fn delete(session: *Session, path: []const u8) !void {
        const index = session.index_of(path) orelse return;
        session.version += 1;
        try session.wait_for(.delete, path, "");
        if (session.is_online) try session.say(.{
            .type = "file.delete",
            .sessionId = session.id(),
            .version = session.version,
            .path = path,
            .baseRevision = session.revision,
        });
        var gone = session.files.orderedRemove(index);
        gone.deinit(session.gpa);
        session.lists += 1;
    }

    /// Everything goes away, and the files of a scaffold come from the server.
    pub fn reset(session: *Session, scaffold: []const u8) !void {
        session.version += 1;
        try session.wait_for(.reset, scaffold, "");
        if (session.is_online) try session.say(.{
            .type = "workspace.reset",
            .sessionId = session.id(),
            .version = session.version,
            .scaffold = scaffold,
            .baseRevision = session.revision,
        });
    }

    fn index_of(session: *const Session, path: []const u8) ?usize {
        for (session.files.items, 0..) |file, index| if (std.mem.eql(u8, file.path, path)) return index;
        return null;
    }

    // The connection -----------------------------------------------------------------------------

    /// The connection is there. What the server did not confirm goes again, with new versions: it takes
    /// each version only once, and what it took already is refused without harm.
    pub fn connected(session: *Session) !void {
        const gpa = session.gpa;
        session.is_online = true;
        var old = session.pending;
        session.pending = .empty;
        defer {
            for (old.items) |one| one.deinit(gpa);
            old.deinit(gpa);
        }
        for (old.items) |one| {
            const head = .{ .sessionId = session.id() };
            if (one.kind == .edit) continue;
            session.version += 1;
            const version = session.version;
            const base = session.revision;
            switch (one.kind) {
                .create => {
                    // Its text is the one of now, under the name that it has now.
                    const file = session.find(session.last_name(old.items, one));
                    const source = if (file) |found| found.source else "";
                    try session.say(.{ .type = "file.create", .sessionId = head.sessionId, .version = version, .path = one.path, .source = source, .baseRevision = base });
                },
                .rename => try session.say(.{ .type = "file.rename", .sessionId = head.sessionId, .version = version, .path = one.path, .newPath = one.other, .baseRevision = base }),
                .delete => try session.say(.{ .type = "file.delete", .sessionId = head.sessionId, .version = version, .path = one.path, .baseRevision = base }),
                .reset => try session.say(.{ .type = "workspace.reset", .sessionId = head.sessionId, .version = version, .scaffold = one.path, .baseRevision = base }),
                .edit => unreachable,
            }
            try session.wait_for(one.kind, one.path, one.other);
        }
        for (session.files.items) |*file| {
            const was_edited = for (old.items) |one| {
                if (one.kind == .edit and std.mem.eql(u8, one.path, file.path)) break true;
            } else file.is_kept_back and file.source.len <= source_max and file.base == null;
            if (was_edited) try session.send_text(file);
        }
    }

    fn last_name(session: *const Session, list: []const Pending, made: Pending) []const u8 {
        _ = session;
        var name: []const u8 = made.path;
        for (list) |one| {
            if (one.version > made.version and one.kind == .rename and std.mem.eql(u8, one.path, name)) name = one.other;
        }
        return name;
    }

    pub fn disconnected(session: *Session) void {
        session.is_online = false;
        for (session.out.items) |text| session.gpa.free(text);
        session.out.clearRetainingCapacity();
    }

    /// Another session starts with the files as they are now.
    pub fn forget_pending(session: *Session) void {
        for (session.pending.items) |one| one.deinit(session.gpa);
        session.pending.clearRetainingCapacity();
    }

    /// The first session of these files is gone, and this one takes its place. The files that the other
    /// one did not confirm stay as they are on the screen.
    pub fn take_work_of(session: *Session, old: *Session) !void {
        const gpa = session.gpa;
        for (old.pending.items) |one| {
            switch (one.kind) {
                .delete => if (session.index_of(one.path)) |index| {
                    var gone = session.files.orderedRemove(index);
                    gone.deinit(gpa);
                },
                .rename => if (session.index_of(one.path)) |index| {
                    var gone = session.files.orderedRemove(index);
                    gone.deinit(gpa);
                },
                else => {},
            }
        }
        for (old.files.items) |*file| {
            if (!old.is_dirty(file.path)) continue;
            if (session.find(file.path)) |own| {
                const source = try gpa.dupe(u8, file.source);
                // What came with this session is the text of the server.
                own.forget_theirs(gpa);
                own.theirs = own.source;
                own.source = source;
            } else try session.add_file(file.path, "", file.source);
            const own = session.find(file.path).?;
            own.is_kept_back = file.is_kept_back;
            own.is_ahead = file.is_ahead;
            own.base = file.base;
            own.base_version = session.version;
        }
        // Who shows a file knows it by this number, and looks again only if the text is another one.
        for (session.files.items) |*own| {
            const before = old.find(own.path) orelse continue;
            own.outside = before.outside +% @intFromBool(!std.mem.eql(u8, own.source, before.source));
        }
        std.mem.swap(std.ArrayList(Pending), &session.pending, &old.pending);
        std.mem.swap(?[]u8, &session.conflict, &old.conflict);
        session.revision = old.revision;
        session.lists += 1;
    }

    // What the server says -----------------------------------------------------------------------

    /// True if it was an event of these.
    pub fn hear(session: *Session, head: *const wire.Head, bytes: []const u8) !bool {
        const gpa = session.gpa;
        const Kind = enum {
            @"document.saved",
            @"document.refused",
            @"document.changed",
            @"document.conflict",
            @"project.files",
            @"project.changed",
            @"workspace.peers",
        };
        switch (std.meta.stringToEnum(Kind, head.type) orelse return false) {
            .@"document.saved" => session.confirm(head.documentVersion orelse 0),
            .@"document.refused" => {
                const event = try wire.parse(wire.Files, gpa, bytes);
                defer event.deinit();
                try session.refuse(head.documentVersion orelse 0, event.value.files);
            },
            .@"document.changed" => {
                const event = try wire.parse(wire.Changed, gpa, bytes);
                defer event.deinit();
                try session.change(&event.value);
            },
            .@"document.conflict" => {
                const event = try wire.parse(wire.Changed, gpa, bytes);
                defer event.deinit();
                const before = session.revision orelse 0;
                session.revision = event.value.revision;
                if (event.value.path.len == 0) return true;
                if (session.find(event.value.path)) |file| {
                    // Somebody took the other text while the last edit was on its way.
                    if (!session.is_dirty(file.path)) return true;
                    session.keep_base(file, before);
                }
                try session.set_conflict(event.value.path);
            },
            .@"project.files" => {
                if (head.documentVersion != session.version) return true;
                const event = try wire.parse(wire.Files, gpa, bytes);
                defer event.deinit();
                try session.merge(event.value.files orelse return true);
            },
            .@"project.changed" => {
                const event = try wire.parse(wire.Files, gpa, bytes);
                defer event.deinit();
                const revision = event.value.revision orelse 0;
                if (revision < session.revision orelse 0) return true;
                session.revision = revision;
                try session.merge(event.value.files orelse return true);
            },
            .@"workspace.peers" => session.peers = head.count orelse 1,
        }
        return true;
    }

    fn confirm(session: *Session, version: u64) void {
        const at = for (session.pending.items, 0..) |one, index| {
            if (one.version == version) break index;
        } else return;
        const accepted = session.pending.orderedRemove(at);
        defer accepted.deinit(session.gpa);
        if (accepted.kind != .edit) return;
        // The server took a text that comes from there, so nothing newer was under it.
        if (session.find(accepted.path)) |file| if (version > file.base_version) {
            file.base = null;
            file.forget_theirs(session.gpa);
        };
        var index = at;
        while (index > 0) {
            index -= 1;
            const one = session.pending.items[index];
            if (one.kind != .edit or !std.mem.eql(u8, one.path, accepted.path)) continue;
            _ = session.pending.orderedRemove(index);
            one.deinit(session.gpa);
        }
    }

    fn refuse(session: *Session, version: u64, files: ?[]const wire.File) !void {
        const at = for (session.pending.items, 0..) |one, index| {
            if (one.version == version) break index;
        } else return;
        const refused = session.pending.orderedRemove(at);
        defer refused.deinit(session.gpa);
        switch (refused.kind) {
            // The text stays here, and goes again with the next edit.
            .edit => if (session.find(refused.path)) |file| {
                file.is_kept_back = true;
            },
            .rename => {
                const list = files orelse return;
                const is_there = for (list) |file| {
                    if (std.mem.eql(u8, file.path, refused.path)) break true;
                } else false;
                // The name goes back, with the text that somebody wrote under the other one.
                if (is_there and session.index_of(refused.path) == null) if (session.find(refused.other)) |file| {
                    const path = try session.gpa.dupe(u8, refused.path);
                    errdefer session.gpa.free(path);
                    const uri = try session.uri_of(path);
                    session.gpa.free(file.path);
                    session.gpa.free(file.uri);
                    file.path = path;
                    file.uri = uri;
                    session.lists += 1;
                    // The server refuses the edits that went after the new name too: it has no such file.
                    if (session.drop_edits(refused.other)) try session.send_text(file);
                };
                try session.merge(list);
            },
            .create, .delete, .reset => try session.merge(files orelse return),
        }
    }

    /// Takes the files of the server, but for the text that it does not have.
    fn merge(session: *Session, files: []const wire.File) !void {
        const gpa = session.gpa;
        var index = session.files.items.len;
        while (index > 0) {
            index -= 1;
            const own = &session.files.items[index];
            const is_there = for (files) |file| {
                if (std.mem.eql(u8, file.path, own.path)) break true;
            } else false;
            if (is_there or session.is_dirty(own.path)) continue;
            var gone = session.files.orderedRemove(index);
            gone.deinit(gpa);
            session.lists += 1;
        }
        for (files) |file| {
            if (session.find(file.path)) |own| {
                if (file.uri.len > 0 and !std.mem.eql(u8, own.uri, file.uri)) {
                    const uri = try gpa.dupe(u8, file.uri);
                    gpa.free(own.uri);
                    own.uri = uri;
                }
                if (session.is_dirty(file.path)) try own.keep_theirs(gpa, file.source) else try session.replace(own, file.source);
                continue;
            }
            // One that goes away here is still there until the server hears of it.
            const is_leaving = for (session.pending.items) |one| {
                if ((one.kind == .delete or one.kind == .rename) and std.mem.eql(u8, one.path, file.path)) break true;
            } else false;
            if (!is_leaving) try session.add_file(file.path, file.uri, file.source);
        }
        if (session.conflict) |path| {
            const file = session.find(path);
            if (file == null or !session.is_dirty(path)) session.forget_conflict();
        }
    }

    fn replace(session: *Session, file: *File, source: []const u8) !void {
        file.base = null;
        file.is_kept_back = false;
        file.forget_theirs(session.gpa);
        if (std.mem.eql(u8, file.source, source)) return;
        const own = try session.gpa.dupe(u8, source);
        errdefer session.gpa.free(own);
        // It is of this version as well: what the last run said is of the text of before.
        try file.moves.add(session.gpa, session.version + 1, file.source, source);
        session.gpa.free(file.source);
        file.source = own;
        file.outside +%= 1;
    }

    fn change(session: *Session, event: *const wire.Changed) !void {
        const before = session.revision orelse 0;
        if (event.revision < before) return;
        session.revision = event.revision;
        if (event.path.len == 0) return;
        const file = session.find(event.path) orelse return;
        if (!session.is_dirty(event.path)) return session.replace(file, event.source);
        session.keep_base(file, before);
        try file.keep_theirs(session.gpa, event.source);
        try session.set_conflict(event.path);
    }

    /// The next edit says what its text comes from, so that the server does not take it for a newer one.
    fn keep_base(session: *const Session, file: *File, before: u64) void {
        if (file.base != null) return;
        file.base = @min(before, session.revision.? -| 1);
        file.base_version = session.version;
    }

    fn set_conflict(session: *Session, path: []const u8) !void {
        const own = try session.gpa.dupe(u8, path);
        session.forget_conflict();
        session.conflict = own;
    }

    fn forget_conflict(session: *Session) void {
        if (session.conflict) |path| session.gpa.free(path);
        session.conflict = null;
    }

    /// The text of here goes over the one of the other device.
    pub fn keep_mine(session: *Session) !void {
        const path = session.conflict orelse return;
        if (session.find(path)) |file| {
            file.base = null;
            file.forget_theirs(session.gpa);
            try session.send_text(file);
        }
        session.forget_conflict();
    }

    /// Whether the text of the other device came already.
    pub fn has_theirs(session: *const Session) bool {
        const file = session.find(session.conflict orelse return false) orelse return false;
        return file.theirs != null;
    }

    /// The other way: the text of the other device takes the place of the one of here.
    pub fn take_theirs(session: *Session) !void {
        const file = session.find(session.conflict orelse return) orelse return;
        const text = file.theirs orelse return;
        file.theirs = null;
        defer session.gpa.free(text);
        _ = session.drop_edits(file.path);
        file.is_ahead = false;
        try session.replace(file, text);
        // The window may have a text that never came here.
        file.outside +%= 1;
        session.forget_conflict();
    }
};

const testing = std.testing;

fn session_of(files: []const u8) !Session {
    const gpa = testing.allocator;
    const text = try std.fmt.allocPrint(gpa, "{{\"sessionId\":\"s\",\"authToken\":\"t\",\"language\":\"py\",\"documentUri\":\"file:///w/src/main.py\",\"files\":[{s}]}}", .{files});
    defer gpa.free(text);
    const made = try wire.parse(wire.Session, gpa, text);
    errdefer made.deinit();
    return Session.init(gpa, made);
}

const two_files = "{\"path\":\"main.py\",\"uri\":\"file:///w/src/main.py\",\"source\":\"a\\n\"},{\"path\":\"b.py\",\"uri\":\"file:///w/src/b.py\",\"source\":\"b\\n\"}";

fn say(session: *Session, text: []const u8) !void {
    const head = try wire.parse(wire.Head, testing.allocator, text);
    defer head.deinit();
    try testing.expect(try session.hear(&head.value, text));
}

/// What goes to the server: the kind, the version and the path of each message.
fn expect_out(session: *Session, expected: []const u8) !void {
    const gpa = testing.allocator;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (session.out.items) |one| {
        const sent = try wire.parse(struct { type: []const u8, version: u64, path: []const u8 = "", newPath: []const u8 = "", source: []const u8 = "" }, gpa, one);
        defer sent.deinit();
        try text.print(gpa, "{s} {d} {s}{s} {s}|", .{ sent.value.type, sent.value.version, sent.value.path, sent.value.newPath, std.mem.trimEnd(u8, sent.value.source, "\n") });
        gpa.free(one);
    }
    session.out.clearRetainingCapacity();
    try testing.expectEqualStrings(expected, text.items);
}

test "edits take versions, and a confirmed one confirms the ones before" {
    var session = try session_of(two_files);
    defer session.deinit();
    try testing.expectEqualStrings("main.py", session.entry);
    try session.connected();
    try testing.expectEqual(.same, try session.edit("main.py", "a\n"));
    try testing.expectEqual(.sent, try session.edit("main.py", "aa\n"));
    _ = try session.edit("b.py", "bb\n");
    _ = try session.edit("main.py", "aaa\n");
    try expect_out(&session, "document.update 2 main.py aa|document.update 3 b.py bb|document.update 4 main.py aaa|");
    try testing.expect(session.is_dirty("main.py"));
    try say(&session, "{\"type\":\"document.saved\",\"documentVersion\":4}");
    try testing.expect(!session.is_dirty("main.py") and session.is_dirty("b.py"));
    try say(&session, "{\"type\":\"document.saved\",\"documentVersion\":3}");
    try testing.expect(!session.has_work());
    const large = try testing.allocator.alloc(u8, source_max + 1);
    defer testing.allocator.free(large);
    @memset(large, 'x');
    try testing.expectEqual(.too_large, try session.edit("b.py", large));
    try expect_out(&session, "");
    try testing.expect(session.has_work());
}

test "what is done without the connection goes when it is back" {
    var session = try session_of(two_files);
    defer session.deinit();
    try session.connected();
    _ = try session.edit("main.py", "lost?\n");
    session.disconnected();
    for (0..20) |index| {
        var room: [16]u8 = undefined;
        _ = try session.edit("b.py", try std.fmt.bufPrint(&room, "{d}\n", .{index}));
    }
    try testing.expectEqual(2, session.pending.items.len);
    try session.create("c.py", "");
    _ = try session.edit("c.py", "new\n");
    try session.rename("c.py", "d.py");
    try session.delete("b.py");
    try session.connected();
    try expect_out(&session, "file.create 27 c.py new|file.rename 28 c.pyd.py |file.delete 29 b.py |document.update 30 main.py lost?|document.update 31 d.py new|");
    // The answer of the server to a change of before does not bring back what went away.
    try say(&session, "{\"type\":\"project.files\",\"documentVersion\":31,\"files\":[" ++ two_files ++ "]}");
    try testing.expectEqual(null, session.find("b.py"));
    try testing.expectEqualStrings("lost?\n", session.find("main.py").?.source);
    try testing.expectEqualStrings("file:///w/src/d.py", session.find("d.py").?.uri);
}

test "what the server refuses is undone, but for the text" {
    var session = try session_of(two_files);
    defer session.deinit();
    try session.connected();
    try session.rename("b.py", "c.py");
    _ = try session.edit("c.py", "mine\n");
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":2,\"files\":[" ++ two_files ++ "]}");
    try testing.expectEqual(null, session.find("c.py"));
    try testing.expectEqual(2, session.files.items.len);
    try testing.expectEqualStrings("mine\n", session.find("b.py").?.source);
    try session.delete("main.py"); // After the text, which went again as the version 4.
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":5,\"files\":[" ++ two_files ++ "]}");
    try testing.expect(session.find("main.py") != null);
    try session.create("x.py", "");
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":6,\"files\":[" ++ two_files ++ "]}");
    try testing.expectEqual(null, session.find("x.py"));
}

test "what is written under a name that the server refuses goes to it under the name of before" {
    var session = try session_of(two_files);
    defer session.deinit();
    try session.connected();
    try session.rename("b.py", "c.py");
    _ = try session.edit("c.py", "mine\n");
    for (session.out.items) |text| testing.allocator.free(text);
    session.out.clearRetainingCapacity();
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":2,\"files\":[" ++ two_files ++ "]}");
    try testing.expectEqual(1, session.out.items.len);
    try testing.expect(std.mem.find(u8, session.out.items[0], "\"path\":\"b.py\"") != null);
    try testing.expect(std.mem.find(u8, session.out.items[0], "mine") != null);
    // The first one is refused too, and it is of nobody by then.
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":3}");
    try testing.expect(session.is_dirty("b.py"));
    try say(&session, "{\"type\":\"document.saved\",\"documentVersion\":4}");
    try testing.expect(!session.is_dirty("b.py"));
}

test "another device: its text comes, but for a file with work of here" {
    var session = try session_of(two_files);
    defer session.deinit();
    session.revision = 3;
    try session.connected();
    try say(&session, "{\"type\":\"document.changed\",\"path\":\"b.py\",\"source\":\"theirs\\n\",\"revision\":4}");
    try testing.expectEqualStrings("theirs\n", session.find("b.py").?.source);
    try testing.expectEqual(1, session.find("b.py").?.outside);
    _ = try session.edit("main.py", "mine\n");
    try say(&session, "{\"type\":\"document.changed\",\"path\":\"main.py\",\"source\":\"theirs\\n\",\"revision\":5}");
    try say(&session, "{\"type\":\"document.conflict\",\"path\":\"main.py\",\"revision\":5}");
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":2}");
    try testing.expectEqualStrings("mine\n", session.find("main.py").?.source);
    try testing.expectEqualStrings("main.py", session.conflict.?);
    session.disconnected();
    session.is_online = true;
    try session.keep_mine();
    try testing.expect(std.mem.indexOf(u8, session.out.items[0], "\"baseRevision\":5") != null);
    try testing.expectEqual(null, session.conflict);
}

test "another device: its text takes the place of the one of here" {
    var session = try session_of(two_files);
    defer session.deinit();
    session.revision = 3;
    try session.connected();
    _ = try session.edit("main.py", "mine\n");
    // The refusal may come before the text.
    try say(&session, "{\"type\":\"document.conflict\",\"path\":\"main.py\",\"revision\":5}");
    try testing.expect(!session.has_theirs());
    try session.take_theirs();
    try testing.expectEqualStrings("mine\n", session.find("main.py").?.source);
    try say(&session, "{\"type\":\"document.changed\",\"path\":\"main.py\",\"source\":\"theirs\\n\",\"revision\":5}");
    try testing.expect(session.has_theirs());
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":2}");
    // One more edit is on its way when somebody chooses.
    _ = try session.edit("main.py", "mine too\n");
    const outside = session.find("main.py").?.outside;
    try session.take_theirs();
    const file = session.find("main.py").?;
    try testing.expectEqualStrings("theirs\n", file.source);
    try testing.expect(file.outside != outside and !session.has_work());
    try testing.expectEqual(null, session.conflict);
    try say(&session, "{\"type\":\"document.conflict\",\"path\":\"main.py\",\"revision\":5}");
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":3}");
    try testing.expectEqual(null, session.conflict);
    // What is written then comes from that text.
    _ = try session.edit("main.py", "after\n");
    try testing.expect(std.mem.indexOf(u8, session.out.items[session.out.items.len - 1], "\"baseRevision\":5") != null);
}

test "a new session takes the work of the one that is gone" {
    var old = try session_of(two_files);
    defer old.deinit();
    try old.connected();
    old.disconnected();
    _ = try old.edit("main.py", "mine\n");
    try old.delete("b.py");
    try old.create("n.py", "n\n");
    var session = try session_of(two_files);
    defer session.deinit();
    try session.take_work_of(&old);
    try testing.expectEqualStrings("mine\n", session.find("main.py").?.source);
    try testing.expectEqual(null, session.find("b.py"));
    try session.connected();
    try expect_out(&session, "file.delete 2 b.py |file.create 3 n.py n|document.update 4 main.py mine|");
}

test "a new session: what others changed is seen, and what they changed under work of here is not lost" {
    var old = try session_of(two_files);
    defer old.deinit();
    old.revision = 4;
    old.find("b.py").?.outside = 7;
    try old.connected();
    old.disconnected();
    _ = try old.edit("main.py", "mine\n");
    const theirs = "{\"path\":\"main.py\",\"uri\":\"file:///w/src/main.py\",\"source\":\"theirs\\n\"},{\"path\":\"b.py\",\"uri\":\"file:///w/src/b.py\",\"source\":\"bb\\n\"}";
    var session = try session_of(theirs);
    defer session.deinit();
    try session.take_work_of(&old);
    // Who shows them has the text of `main.py` already, and not the one of `b.py`.
    try testing.expectEqual(0, session.find("main.py").?.outside);
    try testing.expectEqual(8, session.find("b.py").?.outside);
    try session.connected();
    try testing.expect(std.mem.indexOf(u8, session.out.items[0], "\"baseRevision\":4") != null);
    // What the server says: where it is now, and that the edit came from before that.
    try say(&session, "{\"type\":\"document.changed\",\"path\":\"\",\"source\":\"\",\"revision\":6}");
    try say(&session, "{\"type\":\"project.changed\",\"revision\":6,\"files\":[" ++ theirs ++ "]}");
    try say(&session, "{\"type\":\"document.conflict\",\"path\":\"main.py\",\"revision\":6}");
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":2}");
    try testing.expectEqualStrings("mine\n", session.find("main.py").?.source);
    // Somebody goes on writing without an answer, and that does not write over the other one.
    _ = try session.edit("main.py", "mine too\n");
    try testing.expect(std.mem.indexOf(u8, session.out.items[1], "\"baseRevision\":5") != null);
    try say(&session, "{\"type\":\"document.refused\",\"documentVersion\":3}");
    // The question goes with the work to one more session.
    var third = try session_of(theirs);
    defer third.deinit();
    try third.take_work_of(&session);
    try testing.expectEqualStrings("main.py", third.conflict.?);
    try testing.expectEqual(5, third.find("main.py").?.base);
    try testing.expectEqualStrings("theirs\n", third.find("main.py").?.theirs.?);
    third.is_online = true;
    try third.keep_mine();
    try testing.expect(std.mem.indexOf(u8, third.out.items[0], "\"baseRevision\":6") != null);
}

test "an edit that the server took ends the base of the file" {
    var session = try session_of(two_files);
    defer session.deinit();
    session.revision = 3;
    try session.connected();
    _ = try session.edit("b.py", "one\n");
    try say(&session, "{\"type\":\"document.changed\",\"path\":\"b.py\",\"source\":\"theirs\\n\",\"revision\":5}");
    // This one was sent before anybody here knew of the change, so it says nothing about it.
    try say(&session, "{\"type\":\"document.saved\",\"documentVersion\":2}");
    try testing.expectEqual(3, session.find("b.py").?.base);
    _ = try session.edit("b.py", "two\n");
    try say(&session, "{\"type\":\"document.saved\",\"documentVersion\":3}");
    try testing.expectEqual(null, session.find("b.py").?.base);
}

test "a text that the window did not give yet is not written over" {
    var session = try session_of(two_files);
    defer session.deinit();
    session.revision = 3;
    try session.connected();
    session.find("b.py").?.is_ahead = true;
    try say(&session, "{\"type\":\"document.changed\",\"path\":\"b.py\",\"source\":\"theirs\\n\",\"revision\":4}");
    try testing.expectEqual(0, session.find("b.py").?.outside);
    try testing.expectEqualStrings("b.py", session.conflict.?);
    _ = try session.edit("b.py", "large\n");
    try testing.expect(std.mem.indexOf(u8, session.out.items[0], "\"baseRevision\":3") != null);
}
